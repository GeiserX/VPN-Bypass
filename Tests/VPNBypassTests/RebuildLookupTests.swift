// RebuildLookupTests.swift
// New lists: their names are looked up while the old routes are still in, and only then are the routes
// replaced. Where the old routes must not stay, they go first.

import XCTest
@testable import VPNBypassCore

@MainActor
final class RebuildLookupTests: XCTestCase {

    private var rm: RouteManager { RouteManager.shared }
    private var saved: (config: RouteManager.Config, connected: Bool, iface: String?, gateway: String?, vpnGateway: String?,
                        type: VPNType?, loading: Bool, helper: HelperState, update: Date?, refresh: Date?)!
    private var kernel: FakeKernel!
    private var startedAt = Date()
    /// While true, a lookup waits, as a slow DNS server makes it.
    private var lookupsHeld = false
    private var lookupsWaiting = 0
    private var removed: [String] = []
    /// Lookups made while no route was in: each of them lengthens the gap.
    private var lookupsInTheGap = 0
    private let kept = "198.51.100.20"
    private let gone = "198.51.100.21"
    private let added = "198.51.100.22"
    private let router = "192.0.2.1"
    private let catchAlls: Set<String> = ["0.0.0.0/2", "64.0.0.0/2", "128.0.0.0/2", "192.0.0.0/2"]
    private let before = ["kept.example.com", "gone.example.com"]
    private let after = ["kept.example.com", "added.example.com"]

    override func setUp() async throws {
        saved = (rm.config, rm.isVPNConnected, rm.vpnInterface, rm.localGateway, rm.vpnGateway, rm.vpnType,
                 rm.isLoading, HelperManager.shared.helperState, rm.lastUpdate, rm.lastDNSRefresh)
        rm.resetShutdownStateForTests()
        rm.resetSettleStateForTests()
        rm.resetRerouteStateForTests()
        rm.setMissedApplyForTests(nil)
        rm.pendingKernelAdds = []
        rm.activeRoutes = []
        rm.blockedRoutes = []
        rm.ruleBlocks = []
        rm.listsSwitchedSinceCommit = false
        rm.isVPNConnected = false
        rm.vpnInterface = nil
        rm.vpnGateway = nil
        rm.localGateway = nil
        rm.isLoading = false
        rm.lastUpdate = nil
        rm.lastDNSRefresh = nil
        HelperManager.shared.helperState = .ready
        rm.settleDelayOverrideForTests = 0.05
        kernel = FakeKernel(installed: [])
        kernel.attach(to: rm)
        removed = []
        lookupsInTheGap = 0
        rm.removeRoutesBatchOverrideForTests = { [unowned self] in self.removed += $0; return self.kernel.remove($0) }
        rm.addBlockRoutesBatchOverrideForTests = { ($0.count, 0, [], nil) }
        let answers = ["kept.example.com": [kept], "gone.example.com": [gone], "added.example.com": [added]]
        kernel.dns = answers
        lookupsHeld = false
        lookupsWaiting = 0
        DNSResolver.resolveOverrideForTests = { [weak self] name in
            await self?.lookupTurn()
            return answers[name]
        }
        rm.setDNSDiskCacheForTests(answers)
        rm.detectLocalGatewayOverrideForTests = { [router] in router }
        rm.detectVPNInterfaceOverrideForTests = { (true, "utun99", .wireGuard) }
        startedAt = Date()
    }

    override func tearDown() async throws {
        lookupsHeld = false
        try await waitUntil { !rm.isApplyingRoutes && !rm.isLoading }
        await rm.waitForBackgroundRefreshForTests()
        await rm.cancelConfigFollowUps()
        rm.cancelAllRetries()
        DNSResolver.resolveOverrideForTests = nil
        rm.settleDelayOverrideForTests = nil
        rm.detectVPNInterfaceOverrideForTests = nil
        rm.detectLocalGatewayOverrideForTests = nil
        rm.addBlockRoutesBatchOverrideForTests = nil
        rm.setMissedApplyForTests(nil)
        rm.setDNSDiskCacheForTests([:])
        FakeKernel.detach(from: rm)
        rm.activeRoutes = []
        rm.blockedRoutes = []
        rm.ruleBlocks = []
        rm.pendingKernelAdds = []
        rm.listsSwitchedSinceCommit = false
        rm.config = saved.config
        rm.isVPNConnected = saved.connected
        rm.vpnInterface = saved.iface
        rm.localGateway = saved.gateway
        rm.vpnGateway = saved.vpnGateway
        rm.vpnType = saved.type
        rm.isLoading = saved.loading
        rm.lastUpdate = saved.update
        rm.lastDNSRefresh = saved.refresh
        HelperManager.shared.helperState = saved.helper
        rm.resetRerouteStateForTests()
        rm.resetSettleStateForTests()
        rm.resetShutdownStateForTests()
    }

    private func settings(_ names: [String], mode: RouteManager.RoutingMode = .bypass) -> RouteManager.Config {
        var c = RouteManager.Config()
        c.routingMode = mode
        c.manageHostsFile = false
        c.autoApplyOnVPN = true
        c.services = []
        c.domains = mode == .bypass ? names.map { DomainEntry(domain: $0) } : []
        c.inverseDomains = mode == .vpnOnly ? names.map { DomainEntry(domain: $0) } : []
        return c
    }

    private func customSettings(_ names: [String], blocking blocked: String) -> RouteManager.Config {
        var c = settings([], mode: .custom)
        c.schemaVersion = 2
        let direct = Route(name: "Direct", egress: .direct), block = Route(name: "Block", egress: .block)
        c.routes = [direct, block]
        c.rules = [Rule(matchType: .ip, pattern: blocked, routeId: block.id, order: 0)]
            + names.enumerated().map { Rule(matchType: .domain, pattern: $1, routeId: direct.id, order: $0 + 1) }
        return c
    }

    private func lookupTurn() async {
        if kernel.installed.isEmpty { lookupsInTheGap += 1 }
        guard lookupsHeld else { return }
        lookupsWaiting += 1
        while lookupsHeld { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    private var trail: String {
        rm.recentLogs.filter { $0.timestamp >= startedAt }.map(\.message).joined(separator: " | ")
    }

    private func waitUntil(_ timeout: TimeInterval = 15, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), "timed out: " + trail, line: line)
    }

    private func settled() async throws {
        for _ in 0..<3 {
            try await Task.sleep(nanoseconds: 150_000_000)
            try await waitUntil { !rm.isApplyingRoutes && !rm.isLoading && rm.pendingReconnectApply == nil }
            await rm.waitForBackgroundRefreshForTests()
        }
    }

    private func connect(with c: RouteManager.Config, expecting routes: Set<String>) async throws {
        rm.config = c
        await rm.checkVPNStatus()
        try await waitUntil { rm.lastUpdate != nil }
        try await settled()
        XCTAssertEqual(kernel.installed, routes, "precondition: " + trail)
        removed = []
        lookupsInTheGap = 0
    }

    private func importSettings(_ c: RouteManager.Config) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try JSONEncoder().encode(RouteManager.ExportData(version: "test", exportDate: Date(), config: c)).write(to: file)
        XCTAssertTrue(rm.importConfig(from: file), trail)
    }

    /// Runs `change` with the lookups held, and returns what is installed while they are.
    private func installedDuringTheLookups(_ change: () throws -> Void) async throws -> Set<String> {
        lookupsHeld = true
        try change()
        try await waitUntil { lookupsWaiting > 0 }
        let meanwhile = kernel.installed
        lookupsHeld = false
        try await settled()
        return meanwhile
    }

    func testAnImportInBypassKeepsTheRoutesDuringTheLookups() async throws {
        try await connect(with: settings(before), expecting: [kept, gone])
        let meanwhile = try await installedDuringTheLookups { try importSettings(settings(after)) }
        XCTAssertEqual(meanwhile, [kept, gone], "listed sites went through the VPN: " + trail)
        XCTAssertEqual(lookupsInTheGap, 0, trail)
        XCTAssertEqual(kernel.installed, [kept, added], trail)
        XCTAssertEqual(Set(rm.activeRoutes.map(\.destination)), [kept, added])
    }

    /// The catch-alls stay too: without them everything goes through the VPN.
    func testAnImportInVPNOnlyKeepsTheRoutesDuringTheLookups() async throws {
        try await connect(with: settings(before, mode: .vpnOnly), expecting: catchAlls.union([kept, gone]))
        let meanwhile = try await installedDuringTheLookups { try importSettings(settings(after, mode: .vpnOnly)) }
        XCTAssertEqual(meanwhile, catchAlls.union([kept, gone]), trail)
        XCTAssertEqual(lookupsInTheGap, 0, trail)
        XCTAssertEqual(kernel.installed, catchAlls.union([kept, added]), trail)
    }

    func testAnImportInCustomModeKeepsRoutesAndBlocksDuringTheLookups() async throws {
        let blocked = "203.0.113.9"
        try await connect(with: customSettings(before, blocking: blocked), expecting: [kept, gone])
        XCTAssertEqual(rm.ruleBlocks.map(\.destination), [blocked], "precondition: " + trail)
        lookupsHeld = true
        try importSettings(customSettings(after, blocking: blocked))
        try await waitUntil { lookupsWaiting > 0 }
        XCTAssertEqual(kernel.installed, [kept, gone], trail)
        XCTAssertFalse(removed.contains(blocked), "unblocked during the lookups: " + trail)
        lookupsHeld = false
        try await settled()
        XCTAssertEqual(lookupsInTheGap, 0, trail)
        XCTAssertEqual(kernel.installed, [kept, added], trail)
        XCTAssertEqual(rm.ruleBlocks.map(\.destination), [blocked], trail)
    }

    /// Nothing left to route: the old routes must still go.
    func testAnImportOfAnEmptyListTakesTheRoutesOut() async throws {
        try await connect(with: settings(before), expecting: [kept, gone])
        try importSettings(settings([]))
        try await settled()
        XCTAssertEqual(kernel.installed, [], trail)
        XCTAssertEqual(rm.activeRoutes.map(\.destination), [])
    }

    /// Leaving VPN Only, its catch-alls must not keep traffic out of the VPN during the lookups.
    func testLeavingVPNOnlyTakesItsRoutesOutFirst() async throws {
        try await connect(with: settings(before, mode: .vpnOnly), expecting: catchAlls.union([kept, gone]))
        let meanwhile = try await installedDuringTheLookups { try importSettings(settings(after)) }
        XCTAssertEqual(meanwhile, [], trail)
        XCTAssertEqual(kernel.installed, [kept, added], trail)
    }

    /// The old routes go through a router that is gone: until the lookups end the sites work
    /// only without them.
    func testRoutesThroughAnOldRouterGoFirst() async throws {
        try await connect(with: settings(before), expecting: [kept, gone])
        let next = "192.0.2.77"
        rm.detectLocalGatewayOverrideForTests = { next }
        rm.localGateway = next
        let meanwhile = try await installedDuringTheLookups { try importSettings(settings(after)) }
        XCTAssertEqual(meanwhile, [], trail)
        XCTAssertEqual(kernel.installed, [kept, added], trail)
        XCTAssertEqual(kernel.gateways[kept], next)
    }

    /// VPN Only, and the tunnel's own address moved: the listed sites' routes lead nowhere.
    func testVPNOnlyRoutesThroughAnOldTunnelAddressGoFirst() async throws {
        try await connect(with: settings(before, mode: .vpnOnly), expecting: catchAlls.union([kept, gone]))
        rm.activeRoutes = rm.activeRoutes.map {
            catchAlls.contains($0.destination) ? $0
                : .init(destination: $0.destination, gateway: "10.99.0.1", source: $0.source, timestamp: $0.timestamp)
        }
        let meanwhile = try await installedDuringTheLookups { try importSettings(settings(after, mode: .vpnOnly)) }
        XCTAssertEqual(meanwhile, [], trail)
        XCTAssertEqual(kernel.installed, catchAlls.union([kept, added]), trail)
    }

    /// Remove All Routes during the lookups wins over the import.
    func testRemoveAllRoutesDuringTheLookupsWins() async throws {
        try await connect(with: settings(before), expecting: [kept, gone])
        lookupsHeld = true
        try importSettings(settings(after))
        try await waitUntil { lookupsWaiting > 0 }
        await rm.removeAllRoutes(releasingBlocklist: true)
        lookupsHeld = false
        try await settled()
        XCTAssertEqual(kernel.installed, [], trail)
    }

    /// A retry for a name of the old lists does not outlive them.
    func testARetryOfTheOldListsIsCancelled() async throws {
        try await connect(with: settings(before), expecting: [kept, gone])
        rm.scheduleRetry(for: "gone.example.com")
        XCTAssertNotNil(rm.pendingRetryTasks["gone.example.com"], "precondition")
        try importSettings(settings(after))
        try await settled()
        XCTAssertNil(rm.pendingRetryTasks["gone.example.com"])
    }

    /// The mode left VPN Only while an apply of it ran: that apply commits after the switch.
    func testLeavingVPNOnlyDuringItsApplyTakesTheCatchAllsOutBeforeTheNextLookups() async throws {
        try await connect(with: settings(before, mode: .vpnOnly), expecting: catchAlls.union([kept, gone]))
        lookupsHeld = true
        let running = Task { await rm.applyAllRoutes() }
        try await waitUntil { lookupsWaiting > 0 }
        try importSettings(settings(after))
        var duringTheNextLookups: Set<String>?
        DNSResolver.resolveOverrideForTests = { [weak self] name in
            await MainActor.run {
                if name == "added.example.com" { duringTheNextLookups = self?.kernel.installed }
            }
            return self.map { s in ["kept.example.com": [s.kept], "added.example.com": [s.added]] }?[name]
        }
        lookupsHeld = false
        await running.value
        try await settled()
        XCTAssertEqual(duringTheNextLookups, [], trail)
        XCTAssertEqual(kernel.installed, [kept, added], trail)
    }

    /// A name that does not answer is asked once, not again with the routes out.
    func testANameWithoutAnAnswerIsNotAskedAgain() async throws {
        try await connect(with: settings(before), expecting: [kept, gone])
        try importSettings(settings(after + ["silent.example.com"]))
        try await settled()
        XCTAssertEqual(lookupsInTheGap, 0, trail)
        XCTAssertEqual(kernel.installed, [kept, added], trail)
    }

    /// The VPN drops and comes back during the lookups: nothing is written until the tunnel settled.
    func testAReconnectDuringTheLookupsWaitsForTheTunnelToSettle() async throws {
        try await connect(with: settings(before), expecting: [kept, gone])
        lookupsHeld = true
        try importSettings(settings(after))
        try await waitUntil { lookupsWaiting > 0 }
        rm.detectVPNInterfaceOverrideForTests = { (false, nil, nil) }
        await rm.checkVPNStatus()
        rm.settleDelayOverrideForTests = 1.5
        rm.detectVPNInterfaceOverrideForTests = { (true, "utun99", .wireGuard) }
        await rm.checkVPNStatus()
        let upAt = Date()
        lookupsHeld = false
        try await waitUntil { kernel.installed.contains(added) }
        XCTAssertGreaterThan(Date().timeIntervalSince(upAt), 1.4, trail)
        try await settled()
        XCTAssertEqual(kernel.installed, [kept, added], trail)
    }

    /// The VPN drops during the lookups and stays down: the next connect applies the new lists.
    func testADropDuringTheLookupsLeavesTheListsToTheNextConnect() async throws {
        try await connect(with: settings(before), expecting: [kept, gone])
        lookupsHeld = true
        try importSettings(settings(after))
        try await waitUntil { lookupsWaiting > 0 }
        rm.detectVPNInterfaceOverrideForTests = { (false, nil, nil) }
        await rm.checkVPNStatus()
        lookupsHeld = false
        try await settled()
        XCTAssertFalse(kernel.installed.contains(added), trail)
        rm.detectVPNInterfaceOverrideForTests = { (true, "utun99", .wireGuard) }
        await rm.checkVPNStatus()
        try await waitUntil { kernel.installed.contains(added) }
        try await settled()
        XCTAssertEqual(kernel.installed, [kept, added], trail)
    }

    /// A pause during the lookups holds.
    func testAPauseDuringTheLookupsHolds() async throws {
        try await connect(with: settings(before), expecting: [kept, gone])
        lookupsHeld = true
        try importSettings(settings(after))
        try await waitUntil { lookupsWaiting > 0 }
        await rm.pause(for: .untilResume)
        lookupsHeld = false
        try await settled()
        XCTAssertEqual(kernel.installed, [], trail)
        XCTAssertTrue(rm.resume())
        try await waitUntil { !kernel.installed.isEmpty }
        try await settled()
        XCTAssertEqual(kernel.installed, [kept, added], trail)
    }
}
