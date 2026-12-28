// ImportApplyTests.swift
// An imported configuration reaches the routes, also when another route operation is running, the
// app is paused, or the VPN drops before the import's turn comes.

import XCTest
@testable import VPNBypassCore

@MainActor
final class ImportApplyTests: XCTestCase {

    private var rm: RouteManager { RouteManager.shared }
    private var saved: (config: RouteManager.Config, connected: Bool, iface: String?, gateway: String?, vpnGateway: String?,
                        type: VPNType?, loading: Bool, helper: HelperState, update: Date?, refresh: Date?)!
    private var kernel: FakeKernel!
    private var startedAt = Date()
    /// While true, a lookup waits: the apply that asked for it keeps the route gate.
    private var lookupsHeld = false
    private var lookupsWaiting = 0
    private let old = "198.51.100.20"
    private let new = "198.51.100.21"
    private let router = "192.0.2.1"
    private let catchAlls: Set<String> = ["0.0.0.0/2", "64.0.0.0/2", "128.0.0.0/2", "192.0.0.0/2"]

    override func setUp() async throws {
        saved = (rm.config, rm.isVPNConnected, rm.vpnInterface, rm.localGateway, rm.vpnGateway, rm.vpnType,
                 rm.isLoading, HelperManager.shared.helperState, rm.lastUpdate, rm.lastDNSRefresh)
        rm.config = settings("old.example.com")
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
        let answers = ["old.example.com": [old], "new.example.com": [new]]
        kernel.dns = answers
        lookupsHeld = false
        lookupsWaiting = 0
        DNSResolver.resolveOverrideForTests = { [weak self] name in
            await self?.lookupTurn()
            return answers[name]
        }
        rm.setDNSDiskCacheForTests(answers)
        rm.detectLocalGatewayOverrideForTests = { [router] in router }
        vpn(up: true)
        startedAt = Date()
    }

    override func tearDown() async throws {
        lookupsHeld = false
        try await waitUntil { !rm.isApplyingRoutes && !rm.isLoading }
        await rm.waitForBackgroundRefreshForTests()
        await rm.cancelConfigFollowUps()
        if rm.isPaused { rm.endPause(reason: "test over", apply: false) }
        DNSResolver.resolveOverrideForTests = nil
        rm.settleDelayOverrideForTests = nil
        rm.detectVPNInterfaceOverrideForTests = nil
        rm.detectLocalGatewayOverrideForTests = nil
        rm.setMissedApplyForTests(nil)
        rm.setDNSDiskCacheForTests([:])
        FakeKernel.detach(from: rm)
        rm.activeRoutes = []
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

    private func settings(_ name: String, mode: RouteManager.RoutingMode = .bypass) -> RouteManager.Config {
        var c = RouteManager.Config()
        c.routingMode = mode
        c.manageHostsFile = false
        c.autoApplyOnVPN = true
        c.services = []
        c.domains = mode == .bypass ? [DomainEntry(domain: name)] : []
        c.inverseDomains = mode == .vpnOnly ? [DomainEntry(domain: name)] : []
        return c
    }

    private func lookupTurn() async {
        guard lookupsHeld else { return }
        lookupsWaiting += 1
        while lookupsHeld { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    private func vpn(up: Bool) {
        rm.detectVPNInterfaceOverrideForTests = { (up, up ? "utun99" : nil, up ? .wireGuard : nil) }
    }

    private var trail: String {
        rm.recentLogs.filter { $0.timestamp >= startedAt }.map(\.message).joined(separator: " | ")
    }

    private func waitUntil(_ timeout: TimeInterval = 15, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), "timed out: " + trail, line: line)
    }

    /// Waits until every apply and refresh has ended and stayed ended.
    private func settled() async throws {
        for _ in 0..<3 {
            try await Task.sleep(nanoseconds: 150_000_000)
            try await waitUntil { !rm.isApplyingRoutes && !rm.isLoading && rm.pendingReconnectApply == nil }
            await rm.waitForBackgroundRefreshForTests()
        }
    }

    private func connectWithTheOldRoutes() async throws {
        await rm.checkVPNStatus()
        try await waitUntil { rm.lastUpdate != nil }
        try await settled()
        XCTAssertEqual(kernel.installed, [old], "precondition: " + trail)
    }

    private func importSettings(_ c: RouteManager.Config) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try JSONEncoder().encode(RouteManager.ExportData(version: "test", exportDate: Date(), config: c)).write(to: file)
        XCTAssertTrue(rm.importConfig(from: file), trail)
    }

    /// Control: nothing else runs.
    func testAnImportReplacesTheRoutes() async throws {
        try await connectWithTheOldRoutes()
        try importSettings(settings("new.example.com"))
        try await settled()
        XCTAssertEqual(kernel.installed, [new], trail)
    }

    /// An apply for the old lists is looking names up when the file is imported.
    func testAnImportDuringAnApplyReplacesTheRoutes() async throws {
        try await connectWithTheOldRoutes()
        lookupsHeld = true
        let running = Task { await rm.applyAllRoutes() }
        try await waitUntil { lookupsWaiting > 0 }
        XCTAssertTrue(rm.isApplyingRoutes, "precondition: the apply is running")
        try importSettings(settings("new.example.com"))
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(kernel.installed, [old], "the import did not wait for its turn")
        lookupsHeld = false
        await running.value
        try await settled()
        XCTAssertEqual(kernel.installed, [new], "the import was saved, not applied: " + trail)
        XCTAssertEqual(Set(rm.activeRoutes.map(\.destination)), [new])
    }

    /// The file also changes the mode.
    func testAnImportOfVPNOnlyDuringAnOperationIsApplied() async throws {
        try await connectWithTheOldRoutes()
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        try importSettings(settings("new.example.com", mode: .vpnOnly))
        rm.releaseRouteOperationForTests()
        try await settled()
        XCTAssertEqual(kernel.installed, catchAlls.union([new]), trail)
        XCTAssertEqual(kernel.gateways["0.0.0.0/2"], router)
        XCTAssertNotEqual(kernel.gateways[new], router, "the listed site goes through the VPN")
    }

    /// The import ends the pause, so its own apply is what puts routes back.
    func testAnImportWhilePausedAndBusyPutsRoutesBack() async throws {
        try await connectWithTheOldRoutes()
        await rm.pause(for: .untilResume)
        XCTAssertTrue(rm.isPaused)
        XCTAssertEqual(kernel.installed, [], "precondition: paused")
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        try importSettings(settings("new.example.com"))
        XCTAssertFalse(rm.isPaused)
        rm.releaseRouteOperationForTests()
        try await settled()
        XCTAssertEqual(kernel.installed, [new], "the pause ended with no routes: " + trail)
    }

    /// The VPN drops while the import waits, and the apply for the old lists ends after it. The
    /// routes then look fresh, and a reconnect in Bypass writes nothing when they are.
    func testAnImportThatWaitedThroughADropIsAppliedOnTheReconnect() async throws {
        try await connectWithTheOldRoutes()
        lookupsHeld = true
        let running = Task { await rm.applyAllRoutes() }
        try await waitUntil { lookupsWaiting > 0 }
        XCTAssertTrue(rm.isApplyingRoutes, "precondition: the apply is running")
        try importSettings(settings("new.example.com"))
        vpn(up: false)
        await rm.checkVPNStatus()
        XCTAssertFalse(rm.isVPNConnected, "precondition: the VPN is down")
        lookupsHeld = false
        await running.value
        XCTAssertEqual(kernel.installed, [old], "precondition: the old apply kept its route: " + trail)
        vpn(up: true)
        await rm.checkVPNStatus()
        try await settled()
        XCTAssertEqual(kernel.installed, [new], "the old routes stayed after the reconnect: " + trail)
    }

    /// The same, when the operation committed the old lists after the import and before the drop:
    /// that commit used up the mark that keeps the old routes from being kept as rotated ones.
    func testAnImportWhoseMarkWasUsedUpBeforeTheDropStillTakesTheOldRoutesOut() async throws {
        try await connectWithTheOldRoutes()
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        try importSettings(settings("new.example.com"))
        XCTAssertTrue(rm.listsSwitchedSinceCommit, "precondition: the import sets the mark")
        rm.listsSwitchedSinceCommit = false   // the running operation's commit
        vpn(up: false)
        await rm.checkVPNStatus()
        rm.releaseRouteOperationForTests()
        vpn(up: true)
        await rm.checkVPNStatus()
        try await settled()
        XCTAssertEqual(kernel.installed, [new], trail)
    }

    /// With the VPN down the import has nothing to apply yet. The next connect takes the old
    /// routes out at once instead of keeping them as addresses that DNS rotated.
    func testAnImportWithTheVPNDownTakesTheOldRoutesOutOnConnect() async throws {
        try await connectWithTheOldRoutes()
        vpn(up: false)
        await rm.checkVPNStatus()
        XCTAssertEqual(kernel.installed, [old], "precondition: Bypass keeps its routes: " + trail)
        try importSettings(settings("new.example.com"))
        vpn(up: true)
        await rm.checkVPNStatus()
        try await settled()
        XCTAssertEqual(kernel.installed, [new], trail)
    }

    /// The VPN drops first, then the file is imported, then the apply for the old lists ends: its
    /// routes are newer than the import.
    func testAnImportAfterADropButBeforeTheOldApplyEndsIsApplied() async throws {
        try await connectWithTheOldRoutes()
        lookupsHeld = true
        let running = Task { await rm.applyAllRoutes() }
        try await waitUntil { lookupsWaiting > 0 }
        XCTAssertTrue(rm.isApplyingRoutes, "precondition: the apply is running")
        vpn(up: false)
        await rm.checkVPNStatus()
        try importSettings(settings("new.example.com"))
        let imported = Date()
        lookupsHeld = false
        await running.value
        XCTAssertGreaterThan(try XCTUnwrap(rm.lastUpdate), imported, "precondition: the old apply ended last")
        XCTAssertEqual(kernel.installed, [old], "precondition: " + trail)
        vpn(up: true)
        await rm.checkVPNStatus()
        try await settled()
        XCTAssertEqual(kernel.installed, [new], trail)
    }

    /// The VPN dropped and came back while a change waited behind an operation. With `auto` off no
    /// connect applies by itself. `duringThePass`: the operation ends while the status pass that
    /// finds the VPN back is still reading the router.
    private func changeThroughAReconnect(auto: Bool, duringThePass: Bool, _ change: () throws -> Void) async throws {
        try await connectWithTheOldRoutes()
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        rm.config.autoApplyOnVPN = auto
        var adds = 0
        var wroteAt: Date?
        rm.addRoutesBatchOverrideForTests = { [unowned self] routes in
            if routes.contains(where: { $0.destination == self.new }) { adds += 1; wroteAt = wroteAt ?? Date() }
            return self.kernel.add(routes)
        }
        try change()
        vpn(up: false)
        await rm.checkVPNStatus()
        XCTAssertFalse(rm.isVPNConnected, "precondition: the VPN is down")
        rm.settleDelayOverrideForTests = 1.5
        let back = Date()
        vpn(up: true)
        rm.removeRoutesBatchOverrideForTests = { [unowned self] in
            if $0.contains(self.old) { wroteAt = wroteAt ?? Date() }
            return self.kernel.remove($0)
        }
        if duringThePass {
            var held = true
            rm.detectLocalGatewayOverrideForTests = { [rm, router] in
                if held { held = false; rm.releaseRouteOperationForTests() }
                return router
            }
        }
        await rm.checkVPNStatus()
        if !duringThePass { rm.releaseRouteOperationForTests() }
        try await Task.sleep(nanoseconds: 300_000_000)
        await rm.checkVPNStatus()   // another network change right after the connect
        try await waitUntil { kernel.installed.contains(new) }
        try await settled()
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(wroteAt).timeIntervalSince(back), 1.5,
                                    "written into a tunnel that had just come up: " + trail)
        XCTAssertEqual(adds, 1, "the change must be applied once: " + trail)
    }

    func testAnImportThatWaitedThroughAReconnectWaitsForTheTunnelToSettle() async throws {
        try await changeThroughAReconnect(auto: true, duringThePass: false) { try importSettings(settings("new.example.com")) }
        XCTAssertEqual(kernel.installed, [new], trail)
    }

    func testAnImportThatTurnsAutoApplyOffIsAppliedAfterAReconnect() async throws {
        var file = settings("new.example.com")
        file.autoApplyOnVPN = false
        try await changeThroughAReconnect(auto: false, duringThePass: false) { try importSettings(file) }
        XCTAssertEqual(kernel.installed, [new], trail)
    }

    /// Imported with the VPN down and auto-apply off: no connect applies it, also when an old
    /// operation ends only after the reconnect. With auto-apply on, the connect does.
    func testAnImportWithTheVPNDownFollowsAutoApply() async throws {
        // The third time it is turned off while the tunnel settles.
        for (auto, turnedOff) in [(false, false), (true, false), (true, true)] {
            rm.config = settings("old.example.com")
            rm.settleDelayOverrideForTests = 0.05
            await rm.removeAllRoutes(releasingBlocklist: true)
            vpn(up: false)
            await rm.checkVPNStatus()
            rm.resetSettleStateForTests()   // the last round's drop must not count as a strike
            vpn(up: true)
            try await connectWithTheOldRoutes()
            XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
            vpn(up: false)
            await rm.checkVPNStatus()
            var file = settings("new.example.com")
            file.autoApplyOnVPN = auto
            try importSettings(file)
            if turnedOff { rm.settleDelayOverrideForTests = 1 }
            vpn(up: true)
            await rm.checkVPNStatus()
            rm.releaseRouteOperationForTests()
            if turnedOff { rm.config.autoApplyOnVPN = false }
            // Longer than the settle wait, which the drop so soon after a write doubles.
            try await Task.sleep(nanoseconds: turnedOff ? 4_000_000_000 : 1_400_000_000)
            try await settled()
            XCTAssertEqual(kernel.installed, [auto && !turnedOff ? new : old],
                           "auto-apply \(auto), turned off \(turnedOff): " + trail)
        }
    }

    func testAnImportReleasedWhileTheReconnectIsReadWaitsToo() async throws {
        var file = settings("new.example.com")
        file.autoApplyOnVPN = false
        try await changeThroughAReconnect(auto: false, duringThePass: true) { try importSettings(file) }
        XCTAssertEqual(kernel.installed, [new], trail)
    }

    /// Leaving Custom mode the same way takes its block rules' reject routes out.
    func testALeftCustomModesBlocksGoAfterAReconnect() async throws {
        rm.ruleBlocks = [.init(destination: "203.0.113.9", gateway: "", source: "rule", timestamp: Date())]
        try await changeThroughAReconnect(auto: true, duringThePass: false) { try importSettings(settings("new.example.com")) }
        XCTAssertEqual(rm.ruleBlocks.map(\.destination), [], trail)
        XCTAssertEqual(kernel.installed, [new], trail)
    }

    /// The router cannot be read when the waiting change's turn comes: the blocks go all the same.
    func testALeftCustomModesBlocksGoWhenTheRouterIsUnread() async throws {
        rm.ruleBlocks = [.init(destination: "203.0.113.9", gateway: "", source: "rule", timestamp: Date())]
        try await connectWithTheOldRoutes()
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        try importSettings(settings("new.example.com"))
        vpn(up: false)
        await rm.checkVPNStatus()
        rm.detectLocalGatewayOverrideForTests = { nil }
        vpn(up: true)
        await rm.checkVPNStatus()
        rm.releaseRouteOperationForTests()
        try await waitUntil { rm.missedApply != nil }
        XCTAssertNotNil(rm.missedApply, "precondition: " + trail)
        rm.detectLocalGatewayOverrideForTests = { [router] in router }
        await rm.checkVPNStatus()
        try await waitUntil { kernel.installed.contains(new) }
        try await settled()
        XCTAssertEqual(kernel.installed, [new], trail)
        XCTAssertEqual(rm.ruleBlocks.map(\.destination), [], trail)
    }

    /// Remove All Routes while the waiting change is taking the blocks out.
    func testRemoveAllRoutesDuringTheBlocksCleanupWins() async throws {
        let block = "203.0.113.9"
        rm.ruleBlocks = [.init(destination: block, gateway: "", source: "rule", timestamp: Date())]
        try await connectWithTheOldRoutes()
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        try importSettings(settings("new.example.com"))
        vpn(up: false)
        await rm.checkVPNStatus()
        var cleared = false
        rm.removeRoutesBatchOverrideForTests = { [unowned self] destinations in
            if destinations == [block], !cleared {
                cleared = true
                await self.rm.removeAllRoutes(releasingBlocklist: true)
            }
            return self.kernel.remove(destinations)
        }
        vpn(up: true)
        await rm.checkVPNStatus()
        rm.releaseRouteOperationForTests()
        try await waitUntil { cleared }
        XCTAssertTrue(cleared, "precondition: " + trail)
        try await settled()
        XCTAssertEqual(kernel.installed, [], "Remove All Routes was undone: " + trail)
    }

    /// The VPN is away for one reading and back on the next: no drop, and no teardown.
    private func flap(_ type: VPNType) async {
        var readings = [false]
        rm.detectVPNInterfaceOverrideForTests = {
            let up = readings.isEmpty || readings.removeFirst()
            return (up, up ? "utun99" : nil, up ? type : nil)
        }
        await rm.checkVPNStatus()
        XCTAssertTrue(trail.contains("VPN flap suppressed"), "precondition: " + trail)
    }

    /// A site the DNS cache does not have: VPN Only's catch-alls, which send everything else past
    /// the VPN, must not go in before its own route does.
    func testAWaitingSwitchToVPNOnlyRoutesTheSitesBeforeTheCatchAlls() async throws {
        try await connectWithTheOldRoutes()
        rm.setDNSDiskCacheForTests(["old.example.com": [old]])
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        try importSettings(settings("new.example.com", mode: .vpnOnly))
        await flap(.wireGuard)
        var exposed = false
        rm.addRoutesBatchOverrideForTests = { [unowned self] routes in
            let result = self.kernel.add(routes)
            let now = self.kernel.installed
            if !now.isDisjoint(with: self.catchAlls), !now.contains(self.new) { exposed = true }
            return result
        }
        rm.releaseRouteOperationForTests()
        try await waitUntil { kernel.installed.contains(new) }
        try await settled()
        XCTAssertEqual(kernel.installed, catchAlls.union([new]), trail)
        XCTAssertFalse(exposed, "the listed site went past the VPN for a while: " + trail)
    }

    /// Leaving VPN Only with the router unread: its catch-alls go at once all the same.
    func testAWaitingSwitchOutOfVPNOnlyTakesTheCatchAllsOutWithNoRouter() async throws {
        rm.config = settings("old.example.com", mode: .vpnOnly)
        await rm.checkVPNStatus()
        try await waitUntil { rm.lastUpdate != nil }
        try await settled()
        XCTAssertEqual(kernel.installed, catchAlls.union([old]), "precondition: " + trail)
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        try importSettings(settings("new.example.com"))
        rm.detectLocalGatewayOverrideForTests = { nil }
        await flap(.wireGuard)
        rm.releaseRouteOperationForTests()
        try await waitUntil { kernel.installed.isEmpty }
        XCTAssertEqual(kernel.installed, [], "the catch-alls stayed: " + trail)
        rm.detectLocalGatewayOverrideForTests = { [router] in router }
        await rm.checkVPNStatus()
        try await waitUntil { kernel.installed.contains(new) }
        try await settled()
        XCTAssertEqual(kernel.installed, [new], trail)
    }

    /// The blocks put in for a drop stay until the new routes are in.
    func testTheDropsBlocksStayUntilTheWaitingChangeIsApplied() async throws {
        try await connectWithTheOldRoutes()
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        var file = settings("new.example.com", mode: .vpnOnly)
        file.blockListedWhenVPNDown = true
        file.autoApplyOnVPN = false   // no connect applies: only the waiting change will
        try importSettings(file)
        rm.settleDelayOverrideForTests = 1
        vpn(up: false)
        await rm.checkVPNStatus()
        rm.blockedRoutes = [.init(destination: new, gateway: "", source: "new.example.com", timestamp: Date())]
        vpn(up: true)
        await rm.checkVPNStatus()
        rm.blockedRoutes = [.init(destination: new, gateway: "", source: "new.example.com", timestamp: Date())]
        lookupsHeld = true
        lookupsWaiting = 0
        rm.releaseRouteOperationForTests()
        await rm.checkVPNStatus()   // a status pass while the change waits
        XCTAssertEqual(rm.blockedRoutes.map(\.destination), [new], "unblocked while the change waited: " + trail)
        try await waitUntil { lookupsWaiting > 0 }
        XCTAssertGreaterThan(lookupsWaiting, 0, "precondition: " + trail)
        XCTAssertEqual(rm.blockedRoutes.map(\.destination), [new], "unblocked before the route was in: " + trail)
        lookupsHeld = false
        try await waitUntil { kernel.installed.contains(new) }
        try await settled()
        XCTAssertEqual(kernel.installed, catchAlls.union([new]), trail)
        XCTAssertEqual(rm.blockedRoutes.map(\.destination), [], trail)
    }

    /// The same with no reconnect, for a block put in because the site's route failed.
    func testABlockStaysUntilAWaitingImportsRouteIsIn() async throws {
        rm.config = settings("new.example.com", mode: .vpnOnly)
        await rm.checkVPNStatus()
        try await waitUntil { rm.lastUpdate != nil }
        try await settled()
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        var file = settings("new.example.com", mode: .vpnOnly)
        file.blockListedWhenVPNDown = true
        try importSettings(file)
        rm.blockedRoutes = [.init(destination: new, gateway: "", source: "new.example.com", timestamp: Date())]
        lookupsHeld = true
        lookupsWaiting = 0
        rm.releaseRouteOperationForTests()
        try await waitUntil { lookupsWaiting > 0 }
        XCTAssertEqual(rm.blockedRoutes.map(\.destination), [new], "unblocked before the route was in: " + trail)
        lookupsHeld = false
        try await settled()
        XCTAssertEqual(kernel.installed, catchAlls.union([new]), trail)
    }

    /// Auto-apply off, and the reconnect is on a network with other lists: they are not what the
    /// user asked to apply.
    func testAWaitingImportDoesNotApplyAnotherNetworksLists() async throws {
        let network = rm.currentNetwork
        defer {
            rm.detectNetworkIdentityOverrideForTests = nil
            rm.currentNetwork = network
        }
        let home = NetworkIdentity(gateway: "192.0.2.254", routerMAC: "3c:84:6a:01:02:03", kind: .wifi)
        let away = NetworkIdentity(gateway: "192.0.2.1", routerMAC: "3c:84:6a:01:02:04", kind: .wifi)
        rm.detectNetworkIdentityOverrideForTests = { home }
        try await connectWithTheOldRoutes()
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        var base = settings("new.example.com")
        base.autoApplyOnVPN = false
        var file = NetworkProfiles.creatingProfile(named: "Home", for: home, in: base)
        file.domains = [DomainEntry(domain: "home.example.com")]
        try importSettings(file)
        vpn(up: false)
        await rm.checkVPNStatus()
        rm.detectNetworkIdentityOverrideForTests = { away }
        vpn(up: true)
        await rm.checkVPNStatus()
        XCTAssertEqual(rm.config.domains.map(\.domain), ["new.example.com"], "precondition: the other lists are in use: " + trail)
        rm.releaseRouteOperationForTests()
        try await Task.sleep(nanoseconds: 1_400_000_000)
        try await settled()
        XCTAssertEqual(kernel.installed, [old], trail)
    }

    /// Custom mode before and after, with the same Block rule: its address is never unblocked.
    func testABlockRuleKeptByTheWaitingImportStaysInForce() async throws {
        let blocked = "203.0.113.9"
        var file = settings("new.example.com")
        file.schemaVersion = 2
        file.routingMode = .custom
        let block = Route(name: "Block", egress: .block)
        file.routes = [block]
        file.rules = [Rule(matchType: .ip, pattern: blocked, routeId: block.id, order: 0)]
        rm.addBlockRoutesBatchOverrideForTests = { ($0.count, 0, [], nil) }
        defer { rm.addBlockRoutesBatchOverrideForTests = nil }
        rm.config = file
        await rm.checkVPNStatus()
        try await waitUntil { !rm.ruleBlocks.isEmpty }
        try await settled()
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        try importSettings(file)
        vpn(up: false)
        await rm.checkVPNStatus()
        var removed: [String] = []
        rm.removeRoutesBatchOverrideForTests = { [unowned self] in removed += $0; return self.kernel.remove($0) }
        let before = rm.lastUpdate
        vpn(up: true)
        await rm.checkVPNStatus()
        rm.releaseRouteOperationForTests()
        try await waitUntil { rm.lastUpdate != before }
        try await settled()
        XCTAssertEqual(rm.ruleBlocks.map(\.destination), [blocked], trail)
        XCTAssertFalse(removed.contains(blocked), "unblocked for a while: " + trail)
    }

    /// Three drops right after our own writes: what waits for a connect stays held back, as the
    /// post-connect apply does, though the tunnel has settled.
    func testAnImportWithTheVPNDownIsHeldBackAfterRepeatedDrops() async throws {
        try await connectWithTheOldRoutes()
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        vpn(up: false)
        await rm.checkVPNStatus()
        try importSettings(settings("new.example.com"))
        rm.setApplyKillsForTests(3)
        vpn(up: true)
        await rm.checkVPNStatus()
        rm.releaseRouteOperationForTests()
        try await waitUntil { rm.tunnelHasSettled() }
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertEqual(kernel.installed, [old], "written during the hold: " + trail)
        rm.setApplyKillsForTests(0)
        try await waitUntil { kernel.installed.contains(new) }
        try await settled()
        XCTAssertEqual(kernel.installed, [new], trail)
    }

    /// The newest request decides: a switch asked for with the VPN up, then an import with it down
    /// and auto-apply off.
    func testALaterImportWithTheVPNDownDecides() async throws {
        try await connectWithTheOldRoutes()
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        try importSettings(settings("new.example.com"))
        vpn(up: false)
        await rm.checkVPNStatus()
        var file = settings("new.example.com")
        file.autoApplyOnVPN = false
        try importSettings(file)
        vpn(up: true)
        await rm.checkVPNStatus()
        rm.releaseRouteOperationForTests()
        try await Task.sleep(nanoseconds: 1_400_000_000)
        try await settled()
        XCTAssertEqual(kernel.installed, [old], trail)
    }

    /// GlobalProtect, where VPN Only is refused, and a flap too short to count as a drop, so
    /// nothing took the old routes out: they go, and nothing replaces them.
    func testAWaitingSwitchToARefusedModeTakesTheOldRoutesOut() async throws {
        try await connectWithTheOldRoutes()
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        try importSettings(settings("new.example.com", mode: .vpnOnly))
        await flap(.globalProtect)
        XCTAssertEqual(kernel.installed, [old], "precondition: " + trail)
        rm.releaseRouteOperationForTests()
        try await waitUntil { kernel.installed.isEmpty }
        try await settled()
        XCTAssertEqual(kernel.installed, [], trail)
    }

    /// The VPN drops between the import and its rebuild: the blocks that VPN Only put in for the
    /// drop stay, and go when the imported settings do not want them.
    func testADropRightAfterAnImportKeepsTheBlocksTheSettingsWant() async throws {
        for wanted in [true, false] {
            vpn(up: true)
            rm.isVPNConnected = true
            rm.vpnInterface = "utun99"
            rm.localGateway = router
            var file = settings("new.example.com", mode: .vpnOnly)
            file.blockListedWhenVPNDown = wanted
            try importSettings(file)
            // The drop, before the rebuild's first step.
            vpn(up: false)
            rm.isVPNConnected = false
            rm.vpnInterface = nil
            rm.blockedRoutes = [.init(destination: new, gateway: "", source: "new.example.com", timestamp: Date())]
            rm.ruleBlocks = [.init(destination: "203.0.113.9", gateway: "", source: "rule", timestamp: Date())]
            try await settled()
            XCTAssertEqual(rm.ruleBlocks.map(\.destination), [], "Custom mode's block stayed: " + trail)
            XCTAssertEqual(rm.blockedRoutes.map(\.destination), wanted ? [new] : [], "wanted \(wanted): " + trail)
            rm.blockedRoutes = []
        }
    }

    /// Remove All Routes while the import waits: the import must not put routes back.
    func testRemoveAllRoutesStopsAnImportThatWaits() async throws {
        try await connectWithTheOldRoutes()
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        try importSettings(settings("new.example.com"))
        await rm.removeAllRoutes(releasingBlocklist: true)
        rm.releaseRouteOperationForTests()
        try await settled()
        XCTAssertEqual(kernel.installed, [], "Remove All Routes was undone: " + trail)
    }

    /// A pause taken while the import waits holds: nothing is written until Resume.
    func testAPauseWhileAnImportWaitsHolds() async throws {
        try await connectWithTheOldRoutes()
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        try importSettings(settings("new.example.com"))
        await rm.pause(for: .untilResume)
        XCTAssertTrue(rm.isPaused)
        rm.releaseRouteOperationForTests()
        try await settled()
        XCTAssertEqual(kernel.installed, [], "routes were written while paused: " + trail)
        XCTAssertTrue(rm.resume())
        try await waitUntil { !kernel.installed.isEmpty }
        try await settled()
        XCTAssertEqual(kernel.installed, [new], trail)
    }
}
