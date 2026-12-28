// LeftoverRouteTests.swift
// Routes that stayed missing or wrong until the next hourly refresh: a second VPN a Custom route
// is pinned to, a VPN Only address whose route could not be added, a router read wrong because the
// network in use answered slowly, and routes bound to a network port that is no longer in use.

import XCTest
@testable import VPNBypassCore

@MainActor
final class LeftoverRouteTests: XCTestCase {

    private var rm: RouteManager { RouteManager.shared }
    private var saved: (config: RouteManager.Config, connected: Bool, iface: String?, gateway: String?, vpnGateway: String?,
                        defaultGateway: String?, type: VPNType?, loading: Bool, helper: HelperState, update: Date?, refresh: Date?)!
    private var kernel: FakeKernel!
    private var refused: Set<String> = []
    private var blocks: [String] = []
    /// The blocks in the kernel. As in the helper, an add takes one out first, also when it then fails.
    private var blocked: Set<String> = []
    private var batches: [[String]] = []
    private var startedAt = Date()
    private let a = "198.51.100.20"
    private let b = "198.51.100.21"
    private let home = "192.0.2.1"
    private let office = "192.0.2.129"
    private let catchAlls = ["0.0.0.0/2", "64.0.0.0/2", "128.0.0.0/2", "192.0.0.0/2"]

    override func setUp() async throws {
        saved = (rm.config, rm.isVPNConnected, rm.vpnInterface, rm.localGateway, rm.vpnGateway, rm.defaultRouteGateway,
                 rm.vpnType, rm.isLoading, HelperManager.shared.helperState, rm.lastUpdate, rm.lastDNSRefresh)
        var cfg = RouteManager.Config()
        cfg.routingMode = .vpnOnly
        cfg.manageHostsFile = false
        cfg.autoApplyOnVPN = true
        cfg.blockListedWhenVPNDown = true
        cfg.services = []
        cfg.domains = []
        cfg.inverseDomains = [DomainEntry(domain: "listed.example.com")]
        rm.config = cfg
        rm.resetShutdownStateForTests()
        rm.resetSettleStateForTests()
        rm.resetRerouteStateForTests()
        rm.setMissedApplyForTests(nil)
        rm.pendingKernelAdds = []
        rm.activeRoutes = []
        rm.blockedRoutes = []
        rm.isVPNConnected = false
        rm.vpnInterface = nil
        rm.vpnGateway = nil
        rm.defaultRouteGateway = nil
        rm.localGateway = nil
        rm.isLoading = false
        rm.lastUpdate = nil
        rm.lastDNSRefresh = nil
        HelperManager.shared.helperState = .ready
        rm.settleDelayOverrideForTests = 0.05
        rm.rerouteCooldownOverrideForTests = 0
        rm.routerConfirmDelayOverrideForTests = 0.2
        kernel = FakeKernel(installed: [])
        kernel.attach(to: rm)
        refused = []
        blocks = []
        blocked = []
        batches = []
        rm.addRoutesBatchOverrideForTests = { [unowned self] routes in
            self.batches.append(routes.map(\.destination))
            self.blocked.subtract(routes.map(\.destination))
            let ok = routes.filter { !self.refused.contains($0.destination) }
            _ = self.kernel.add(ok)
            let failed = routes.map(\.destination).filter(self.refused.contains)
            return (ok.count, failed.count, failed, failed.isEmpty ? nil : "refused")
        }
        rm.addBlockRoutesBatchOverrideForTests = { [unowned self] destinations in
            self.blocks += destinations
            self.blocked.formUnion(destinations)
            return (destinations.count, 0, [], nil)
        }
        rm.detectLocalGatewayOverrideForTests = { [home] in home }
        rm.detectVPNInterfaceOverrideForTests = { (true, "utun99", .wireGuard) }
        let answer = [a, b]
        DNSResolver.resolveOverrideForTests = { _ in answer }
        rm.setDNSDiskCacheForTests(["listed.example.com": answer])
        startedAt = Date()
    }

    override func tearDown() async throws {
        // The pass a changed pin asked for must not run into the next test.
        try await Task.sleep(nanoseconds: 400_000_000)
        try await waitUntil(20) { !rm.vpnStatusCheckInFlight }
        rm.setMissedApplyForTests(nil)
        await rm.waitForBackgroundRefreshForTests()
        DNSResolver.resolveOverrideForTests = nil
        rm.settleDelayOverrideForTests = nil
        rm.rerouteCooldownOverrideForTests = nil
        rm.routerConfirmDelayOverrideForTests = nil
        rm.addBlockRoutesBatchOverrideForTests = nil
        rm.detectVPNInterfaceOverrideForTests = nil
        rm.detectLocalGatewayOverrideForTests = nil
        rm.listVPNLinksOverrideForTests = nil
        rm.runProcessOverrideForTests = nil
        rm.reconcileTableForTests = nil
        rm.defaultRoutesTableForTests = nil
        rm.interfaceIsLiveOverrideForTests = nil
        rm.routerInterfaceOverrideForTests = nil
        rm.setDNSDiskCacheForTests([:])
        FakeKernel.detach(from: rm)
        rm.activeRoutes = []
        rm.blockedRoutes = []
        rm.pendingKernelAdds = []
        rm.config = saved.config
        rm.isVPNConnected = saved.connected
        rm.vpnInterface = saved.iface
        rm.localGateway = saved.gateway
        rm.vpnGateway = saved.vpnGateway
        rm.defaultRouteGateway = saved.defaultGateway
        rm.vpnType = saved.type
        rm.isLoading = saved.loading
        rm.lastUpdate = saved.update
        rm.lastDNSRefresh = saved.refresh
        HelperManager.shared.helperState = saved.helper
        rm.resetRerouteStateForTests()
        rm.resetSettleStateForTests()
        rm.resetShutdownStateForTests()
    }

    private var trail: String {
        rm.recentLogs.filter { $0.timestamp >= startedAt }.map(\.message).joined(separator: " | ")
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
    }

    /// Connects, lets the first apply and its background refresh end, and the tunnel settle.
    private func connect() async throws {
        await rm.checkVPNStatus()
        try await waitUntil { rm.lastUpdate != nil && !rm.isLoading && !rm.isApplyingRoutes }
        await rm.waitForBackgroundRefreshForTests()
        try await Task.sleep(nanoseconds: 100_000_000)
    }

    private var tracked: Set<String> { Set(rm.activeRoutes.map(\.destination)) }

    // MARK: - VPN Only: a listed address whose route could not be added

    func testAFailedVPNOnlyAddressIsBlockedThenRouted() async throws {
        refused = [b]
        rm.addRouteOverrideForTests = { [unowned self] destination, gateway, _ in
            !self.refused.contains(destination) && self.kernel.add(destination, gateway: gateway)
        }
        try await connect()
        XCTAssertTrue(kernel.installed.isSuperset(of: catchAlls + [a]), trail)
        XCTAssertEqual(rm.blockedDestinations, [b], "the catch-alls send it outside the VPN: " + trail)
        await rm.checkVPNStatus()
        XCTAssertEqual(rm.blockedDestinations, [b], "released while its route is still missing: " + trail)

        refused = []
        rm.resetUnroutedRetryForTests()
        await rm.checkVPNStatus()
        XCTAssertTrue(tracked.contains(b), trail)
        XCTAssertEqual(kernel.gateways[b], rm.vpnGateway)
        XCTAssertEqual(rm.blockedDestinations, [])
    }

    func testWithTheBlockSettingOffAFailedAddressIsOnlyTriedAgain() async throws {
        rm.config.blockListedWhenVPNDown = false
        refused = [b]
        rm.addRouteOverrideForTests = { _, _, _ in false }
        try await connect()
        XCTAssertEqual(blocks, [])
        refused = []
        rm.resetUnroutedRetryForTests()
        await rm.checkVPNStatus()
        XCTAssertTrue(tracked.contains(b), trail)
    }

    func testAMissingCatchAllIsTriedAgainAndNeverBlocked() async throws {
        refused = [catchAlls[2]]
        try await connect()
        XCTAssertFalse(tracked.contains(catchAlls[2]))
        XCTAssertEqual(blocks, [])
        refused = []
        rm.resetUnroutedRetryForTests()
        await rm.checkVPNStatus()
        XCTAssertEqual(kernel.gateways[catchAlls[2]], home, trail)
    }

    func testTheRetriesGetRarer() async throws {
        refused = [b]
        rm.addRouteOverrideForTests = { _, _, _ in false }
        try await connect()
        rm.resetUnroutedRetryForTests()
        batches = []
        for _ in 0..<5 { await rm.checkVPNStatus() }
        XCTAssertEqual(batches, [[b]], "a write each pass reaches every VPN client's routing socket")
    }

    func testTheVPNsOwnGatewayIsNeitherTriedNorBlocked() async throws {
        rm.setDNSDiskCacheForTests(["listed.example.com": [a]])
        DNSResolver.resolveOverrideForTests = { [a] _ in [a] }
        try await connect()
        rm.setDNSDiskCacheForTests(["listed.example.com": [a, b]])
        rm.vpnGateway = "198.51.100.1"
        rm.defaultRouteGateway = b
        batches = []
        await rm.retryUnroutedAddresses()
        XCTAssertEqual(batches, [], trail)
        XCTAssertEqual(blocks, [])
    }

    func testNothingComesBackAfterRemoveAllRoutes() async throws {
        try await connect()
        kernel.installed = []
        await rm.removeAllRoutes(releasingBlocklist: true)
        batches = []
        for _ in 0..<2 { await rm.checkVPNStatus() }
        XCTAssertEqual(batches, [], trail)
        XCTAssertEqual(rm.blockedDestinations, [])
    }

    func testAWorkingSetIsNotWrittenAgain() async throws {
        try await connect()
        batches = []
        for _ in 0..<3 { await rm.checkVPNStatus() }
        XCTAssertEqual(batches, [], trail)
    }

    func testABlockTheHelperTookOutForTheRetryIsPutBack() async throws {
        refused = [b]
        rm.addRouteOverrideForTests = { _, _, _ in false }
        try await connect()
        for _ in 0..<2 {
            rm.resetUnroutedRetryForTests()
            await rm.checkVPNStatus()
            XCTAssertEqual(batches.last, [b])
            XCTAssertEqual(blocked, [b], "the app says it is blocked: " + trail)
        }
        XCTAssertEqual(rm.blockedRoutes.count, 1)
    }

    func testABlockThatCouldNotBePutBackIsNotShownAsOne() async throws {
        refused = [b]
        rm.addRouteOverrideForTests = { _, _, _ in false }
        try await connect()
        XCTAssertEqual(rm.blockedDestinations, [b])
        rm.addBlockRoutesBatchOverrideForTests = { (0, $0.count, $0, "refused") }
        rm.reconcileTableForTests = { [] }
        rm.resetUnroutedRetryForTests()
        await rm.checkVPNStatus()
        XCTAssertEqual(rm.blockedDestinations, [], trail)
        rm.addBlockRoutesBatchOverrideForTests = { ($0.count, 0, [], nil) }
        await rm.checkVPNStatus()
        XCTAssertEqual(rm.blockedDestinations, [b], "outside the VPN until the next retry: " + trail)
    }

    /// A DNS refresh put the route in over the block, and then the block setting goes off.
    func testReleasingABlockLeavesTheRouteThatReplacedIt() async throws {
        refused = [b]
        rm.addRouteOverrideForTests = { _, _, _ in false }
        try await connect()
        XCTAssertEqual(rm.blockedDestinations, [b])
        _ = kernel.add(b, gateway: "iface:utun99")
        rm.activeRoutes.append(.init(destination: b, gateway: "iface:utun99", source: "listed.example.com", timestamp: Date()))
        rm.config.blockListedWhenVPNDown = false
        await rm.releaseBlocksIfUnwanted()
        XCTAssertEqual(rm.blockedDestinations, [])
        XCTAssertTrue(kernel.installed.contains(b), "deleted a working route: " + trail)
    }

    func testANewFailureDoesNotWaitForTheOthers() async throws {
        let c = "198.51.100.22"
        refused = [b, c]
        rm.addRouteOverrideForTests = { _, _, _ in false }
        try await connect()
        await rm.checkVPNStatus()
        rm.setDNSDiskCacheForTests(["listed.example.com": [a, b, c]])
        batches = []
        for _ in 0..<3 { await rm.checkVPNStatus() }
        XCTAssertEqual(batches, [[c]], trail)
        XCTAssertEqual(rm.blockedDestinations, [b, c])
    }

    /// Bypass keeps its routes over a drop, so they say nothing about the mode chosen meanwhile.
    func testAModeChosenWhileDisconnectedIsNotAppliedByTheRetry() async throws {
        rm.config.routingMode = .bypass
        rm.config.domains = [DomainEntry(domain: "listed.example.com")]
        try await connect()
        XCTAssertEqual(tracked, [a, b], trail)
        rm.detectVPNInterfaceOverrideForTests = { (false, nil, nil) }
        for _ in 0..<2 { await rm.checkVPNStatus() }
        try await waitUntil { !rm.isVPNConnected }
        XCTAssertFalse(rm.isVPNConnected)
        rm.config.autoApplyOnVPN = false
        rm.config.routingMode = .vpnOnly
        batches = []
        rm.detectVPNInterfaceOverrideForTests = { (true, "utun99", .wireGuard) }
        await rm.checkVPNStatus()
        try await Task.sleep(nanoseconds: 100_000_000)
        for _ in 0..<2 { await rm.checkVPNStatus() }
        XCTAssertTrue(rm.isVPNConnected)
        XCTAssertEqual(batches, [], "auto-apply is off: " + trail)
        XCTAssertEqual(blocks, [])
    }

    func testTheHostsFileGetsASiteWhoseRouteCameLater() async throws {
        rm.config.manageHostsFile = true
        var lines: [(domain: String, ip: String)] = []
        rm.updateHostsFileOverrideForTests = { lines = $0; return (true, nil) }
        defer { rm.updateHostsFileOverrideForTests = nil }
        refused = [a, b]
        rm.addRouteOverrideForTests = { _, _, _ in false }
        try await connect()
        XCTAssertEqual(lines.map(\.domain), [])
        refused = []
        rm.resetUnroutedRetryForTests()
        await rm.checkVPNStatus()
        XCTAssertEqual(lines.map(\.domain), ["listed.example.com"], trail)
    }

    func testEveryListedSiteOfAnAddressOwnsIt() async throws {
        rm.config.inverseDomains.append(DomainEntry(domain: "also.example.com"))
        rm.setDNSDiskCacheForTests(["listed.example.com": [a, b], "also.example.com": [a, b]])
        let both = ["also.example.com", "listed.example.com"]
        refused = [b]
        rm.addRouteOverrideForTests = { _, _, _ in false }
        try await connect()
        XCTAssertEqual(rm.blockedRoutes.filter { $0.destination == b }.map(\.source).sorted(), both, trail)
        refused = []
        rm.resetUnroutedRetryForTests()
        await rm.checkVPNStatus()
        XCTAssertEqual(rm.activeRoutes.filter { $0.destination == b }.map(\.source).sorted(), both, trail)
    }

    /// Two sites share the address, and one goes while the retry is being written.
    func testASiteRemovedDuringTheRetryOwnsNoRoute() async throws {
        rm.config.inverseDomains.append(DomainEntry(domain: "also.example.com"))
        rm.setDNSDiskCacheForTests(["listed.example.com": [a, b], "also.example.com": [a, b]])
        refused = [b]
        rm.addRouteOverrideForTests = { _, _, _ in false }
        try await connect()
        refused = []
        rm.resetUnroutedRetryForTests()
        let write = rm.addRoutesBatchOverrideForTests!
        rm.addRoutesBatchOverrideForTests = { [rm] routes in
            rm.config.inverseDomains.removeAll { $0.domain == "also.example.com" }
            return await write(routes)
        }
        await rm.checkVPNStatus()
        rm.addRoutesBatchOverrideForTests = write
        XCTAssertEqual(rm.activeRoutes.filter { $0.destination == b }.map(\.source), ["listed.example.com"], trail)
    }

    /// An imported list has another site on the same address.
    func testASiteReplacedDuringTheRetryLeavesTheRouteToTheNewOne() async throws {
        rm.setDNSDiskCacheForTests(["listed.example.com": [a, b], "also.example.com": [a, b]])
        refused = [b]
        rm.addRouteOverrideForTests = { _, _, _ in false }
        try await connect()
        refused = []
        rm.resetUnroutedRetryForTests()
        let write = rm.addRoutesBatchOverrideForTests!
        rm.addRoutesBatchOverrideForTests = { [rm] routes in
            rm.config.inverseDomains = [DomainEntry(domain: "also.example.com")]
            return await write(routes)
        }
        await rm.checkVPNStatus()
        rm.addRoutesBatchOverrideForTests = write
        XCTAssertTrue(kernel.installed.contains(b), trail)
        XCTAssertEqual(rm.activeRoutes.filter { $0.destination == b }.map(\.source), ["also.example.com"], trail)
    }

    /// A DNS refresh put the route in over the block, the VPN drops, and the new block fails.
    func testADropTakesOutARouteThatReplacedABlock() async throws {
        refused = [b]
        rm.addRouteOverrideForTests = { _, _, _ in false }
        try await connect()
        _ = kernel.add(b, gateway: "iface:utun99")
        rm.activeRoutes.append(.init(destination: b, gateway: "iface:utun99", source: "listed.example.com", timestamp: Date()))
        rm.addBlockRoutesBatchOverrideForTests = { (0, $0.count, $0, "refused") }
        await rm.blockListedAddresses()
        await rm.removeAllRoutes(keepingBlocked: true)
        XCTAssertFalse(kernel.installed.contains(b), "left in the kernel: " + trail)
        XCTAssertEqual(rm.blockedDestinations, [], "shown as blocked")
    }

    /// The retries got rare with the block setting off, and then it goes on.
    func testTurningTheBlocksOnDoesNotWaitForTheRetry() async throws {
        rm.config.blockListedWhenVPNDown = false
        refused = [b]
        rm.addRouteOverrideForTests = { _, _, _ in false }
        try await connect()
        await rm.checkVPNStatus()
        batches = []
        await rm.checkVPNStatus()
        XCTAssertEqual(batches, [], "the retries must be waiting for this test")
        rm.config.blockListedWhenVPNDown = true
        await rm.checkVPNStatus()
        XCTAssertEqual(rm.blockedDestinations, [b], trail)
    }

    /// Neither the route nor the block went in, and the table cannot say whether the old one is there.
    func testALostBlockIsTriedAgainWithoutTheTable() async throws {
        refused = [b]
        rm.addRouteOverrideForTests = { _, _, _ in false }
        try await connect()
        let block = rm.addBlockRoutesBatchOverrideForTests!
        rm.addBlockRoutesBatchOverrideForTests = { (0, $0.count, $0, "refused") }
        rm.reconcileTableForTests = { nil }
        rm.resetUnroutedRetryForTests()
        await rm.checkVPNStatus()
        XCTAssertEqual(rm.blockedDestinations, [b], "still on record, so that it can be taken out")
        rm.addBlockRoutesBatchOverrideForTests = block
        blocks = []
        await rm.checkVPNStatus()
        XCTAssertEqual(blocks, [b], trail)
    }

    /// A DNS refresh put the route in over the block, and Remove All comes before the next check.
    func testRemoveAllTakesOutARouteThatReplacedABlock() async throws {
        refused = [b]
        rm.addRouteOverrideForTests = { _, _, _ in false }
        try await connect()
        _ = kernel.add(b, gateway: "iface:utun99")
        rm.activeRoutes.append(.init(destination: b, gateway: "iface:utun99", source: "listed.example.com", timestamp: Date()))
        await rm.removeAllRoutes()
        XCTAssertFalse(kernel.installed.contains(b), "left in the kernel: " + trail)
        XCTAssertEqual(tracked.union(rm.blockedDestinations), [])
    }

    func testARouterThatCannotBeReadLetsNoBlockGo() async throws {
        refused = [b]
        rm.addRouteOverrideForTests = { _, _, _ in false }
        try await connect()
        rm.detectLocalGatewayOverrideForTests = { nil }
        await rm.checkVPNStatus()
        XCTAssertNil(rm.localGateway)
        XCTAssertEqual(rm.blockedDestinations, [b], trail)
        // Nor does an apply that waits for the router, reported or not.
        rm.setMissedApplyForTests(.init(automatic: true, since: Date(timeIntervalSinceNow: -60), reported: true))
        await rm.checkVPNStatus()
        XCTAssertEqual(rm.blockedDestinations, [b], trail)
    }

    func testWhatTheHelperNeverInstallsIsNotTriedAgain() async throws {
        rm.config.inverseDomains.append(DomainEntry(domain: "100.64.0.0/10", isCIDR: true))
        refused = ["100.64.0.0/10"]
        try await connect()
        rm.resetUnroutedRetryForTests()
        batches = []
        await rm.checkVPNStatus()
        XCTAssertEqual(batches, [], trail)
        XCTAssertEqual(blocks, [])
    }

    func testACustomRetryUsesTheRouterOfNow() async throws {
        custom { [] }
        rm.config.rules[0].routeId = rm.config.routes[0].id
        refused = [a, b]
        rm.addRouteOverrideForTests = { _, _, _ in false }
        try await connect()
        XCTAssertEqual(tracked, [], trail)
        refused = []
        rm.detectLocalGatewayOverrideForTests = { [office] in office }
        rm.resetUnroutedRetryForTests()
        await rm.checkVPNStatus()
        XCTAssertEqual(kernel.gateways[a], office, trail)
    }

    /// The rule goes while the retry of its address is being written, or before it.
    func testARemovedRulesRouteIsNotPutInByTheRetry() async throws {
        for during in [true, false] {
            custom { [] }
            rm.resetRerouteStateForTests()
            rm.config.rules[0].routeId = rm.config.routes[0].id
            refused = [a, b]
            rm.addRouteOverrideForTests = { _, _, _ in false }
            await rm.applyAllRoutes()
            try await connect()
            XCTAssertEqual(tracked, [], trail)
            refused = []
            rm.resetUnroutedRetryForTests()
            batches = []
            let write = rm.addRoutesBatchOverrideForTests!
            rm.addRoutesBatchOverrideForTests = { [rm] routes in
                rm.config.rules = []
                return await write(routes)
            }
            if !during { rm.config.rules = [] }
            await rm.checkVPNStatus()
            rm.addRoutesBatchOverrideForTests = write
            XCTAssertEqual(batches.isEmpty, !during, trail)
            XCTAssertEqual(tracked, [], trail)
            XCTAssertTrue(kernel.installed.isDisjoint(with: [a, b]), "left in the kernel: " + trail)
        }
    }

    // MARK: - Custom: a route pinned to a second VPN

    private func custom(_ links: @escaping () -> [RouteManager.VPNLink]) {
        let direct = Route(name: "Direct", egress: .direct)
        let pinned = Route(name: "Office", egress: .vpnDefault,
                           vpnSelector: VPNSelector(kind: .interface, interfaceName: "utun11", productHint: "WireGuard"))
        rm.config.routingMode = .custom
        rm.config.schemaVersion = 2
        rm.config.routes = [direct, pinned]
        rm.config.rules = [Rule(matchType: .domain, pattern: "listed.example.com", routeId: pinned.id, order: 0)]
        rm.config.defaultRouteId = direct.id
        rm.listVPNLinksOverrideForTests = links
    }

    private func link(_ interface: String, _ label: String) -> RouteManager.VPNLink {
        .init(interface: interface, addresses: ["198.18.0.2"], label: label, isTailscale: false)
    }

    func testAPinnedRouteFollowsItsVPNDownAndUp() async throws {
        let main = link("utun99", "NetBird")
        var links = [main, link("utun11", "WireGuard")]
        custom { links }
        try await connect()
        XCTAssertEqual(kernel.gateways[a], "iface:utun11", trail)

        links = [main]
        await rm.checkVPNStatus()
        XCTAssertTrue(tracked.contains(a), "changed on one reading")
        try await waitUntil { !tracked.contains(a) }
        XCTAssertFalse(tracked.contains(a), "still says it goes through a VPN that is down: " + trail)
        try await waitUntil { !rm.isLoading && !rm.isApplyingRoutes }

        links = [main, link("utun12", "WireGuard")]
        await rm.checkVPNStatus()
        try await waitUntil { kernel.gateways[a] == "iface:utun12" }
        XCTAssertEqual(kernel.gateways[a], "iface:utun12", trail)
        try await waitUntil { !rm.isLoading && !rm.isApplyingRoutes }
        await rm.waitForBackgroundRefreshForTests()

        batches = []
        for _ in 0..<3 { await rm.checkVPNStatus() }
        XCTAssertEqual(batches, [], "nothing changed: " + trail)
    }

    func testOneMissedReadingOfTheTunnelsChangesNothing() async throws {
        let up = [link("utun99", "NetBird"), link("utun11", "WireGuard")]
        var links = up
        custom { links }
        try await connect()
        batches = []
        for reading in [[], [up[0]]] {
            links = reading
            await rm.checkVPNStatus()
            links = up
            await rm.checkVPNStatus()
            try await Task.sleep(nanoseconds: 350_000_000)
        }
        XCTAssertEqual(batches, [], trail)
        XCTAssertEqual(kernel.gateways[a], "iface:utun11")
    }

    /// The VPN is up, so an empty list of tunnels is a failed reading, however often it repeats.
    func testAnEmptyListOfTunnelsMovesNoPinnedRoute() async throws {
        var links = [link("utun99", "NetBird"), link("utun11", "WireGuard")]
        custom { links }
        try await connect()
        batches = []
        links = []
        for _ in 0..<3 {
            await rm.checkVPNStatus()
            try await Task.sleep(nanoseconds: 350_000_000)
        }
        XCTAssertTrue(rm.isVPNConnected)
        XCTAssertEqual(batches, [], trail)
        XCTAssertEqual(kernel.gateways[a], "iface:utun11")
    }

    /// The tunnels could be read for the check but not for the apply that follows it.
    func testAnApplyThatCannotReadTheTunnelsKeepsThePinnedRoutes() async throws {
        var links = [link("utun99", "NetBird"), link("utun11", "WireGuard")]
        custom { links }
        try await connect()
        links = []
        await rm.applyAllRoutes()
        XCTAssertEqual(kernel.gateways[a], "iface:utun11", trail)
        XCTAssertTrue(tracked.isSuperset(of: [a, b]), trail)
    }

    /// The only pinned route is changed to follow the main VPN: no tunnel is read, and that is right.
    func testAPinChangedToTheMainVPNLetsItsRoutesGo() async throws {
        let links = [link("utun99", "NetBird"), link("utun11", "WireGuard")]
        custom { links }
        try await connect()
        XCTAssertTrue(tracked.contains(a), trail)
        rm.config.routes[1].vpnSelector = nil
        await rm.applyAllRoutes()
        XCTAssertEqual(tracked, [], "still on the second VPN: " + trail)
        XCTAssertFalse(kernel.installed.contains(a), trail)
    }

    /// The same with another pin left, while the tunnels cannot be read.
    func testAPinChangedToTheMainVPNLetsItsRoutesGoWithoutAReading() async throws {
        let other = "198.51.100.77"
        var links = [link("utun99", "NetBird"), link("utun11", "WireGuard"), link("utun12", "ZeroTier")]
        custom { links }
        let third = Route(name: "Third", egress: .vpnDefault, vpnSelector: VPNSelector(kind: .interface, interfaceName: "utun12"))
        rm.config.routes.append(third)
        rm.config.rules.append(Rule(matchType: .ip, pattern: other, routeId: third.id, order: 1))
        try await connect()
        XCTAssertEqual(tracked, [a, b, other], trail)
        rm.config.routes[1].vpnSelector = nil
        links = []
        await rm.applyAllRoutes()
        XCTAssertEqual(tracked, [other], trail)
    }

    /// Tailscale took the pin's number, and then the tunnels cannot be read for an apply with a new address.
    func testAFailedReadingForgetsNoDoubt() async throws {
        let main = link("utun99", "NetBird"), new = "198.51.100.79"
        var links = [main, link("utun11", "WireGuard")]
        custom { links }
        rm.config.routes[1].vpnSelector?.productHint = nil
        try await connect()
        links = [main, link("utun11", "Tailscale")]
        await rm.checkVPNStatus()
        rm.config.rules.append(Rule(matchType: .ip, pattern: new, routeId: rm.config.routes[1].id, order: 1))
        links = []
        batches = []
        await rm.applyAllRoutes()
        XCTAssertFalse(batches.joined().contains(new), "written into Tailscale: " + trail)
        XCTAssertTrue(tracked.contains(a) && !tracked.contains(new), trail)
    }

    /// After Remove All there is nothing to keep, so an apply without a reading writes no pin.
    func testAFailedReadingAfterRemoveAllWritesNoPin() async throws {
        var links = [link("utun99", "NetBird"), link("utun11", "WireGuard")]
        custom { links }
        try await connect()
        await rm.removeAllRoutes()
        links = []
        batches = []
        await rm.applyAllRoutes()
        XCTAssertEqual(batches.joined().sorted(), [], trail)
        XCTAssertEqual(tracked, [], trail)
    }

    func testARouteThatIsOffFollowsNothing() async throws {
        let main = link("utun99", "NetBird")
        var links = [main, link("utun11", "WireGuard")]
        custom { links }
        rm.config.routes[1].enabled = false
        try await connect()
        links = [main]
        batches = []
        let applied = rm.lastUpdate
        await rm.checkVPNStatus()
        try await Task.sleep(nanoseconds: 350_000_000)
        await rm.checkVPNStatus()
        try await waitUntil { !rm.vpnStatusCheckInFlight }
        XCTAssertEqual(rm.lastUpdate, applied, "applied for a route that is off: " + trail)
        XCTAssertEqual(batches, [])
    }

    /// A reading from before an apply does not confirm one after it.
    func testAnApplyForgetsTheReadingBeforeIt() async throws {
        let up = [link("utun99", "NetBird"), link("utun11", "WireGuard")]
        var links = up
        custom { links }
        try await connect()
        links = [up[0]]
        await rm.checkVPNStatus()
        links = up
        await rm.applyAllRoutes()
        await rm.waitForBackgroundRefreshForTests()
        try await Task.sleep(nanoseconds: 350_000_000)
        links = [up[0]]
        await rm.checkVPNStatus()
        links = up
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertTrue(tracked.contains(a), trail)
        XCTAssertEqual(kernel.gateways[a], "iface:utun11", "moved on one reading: " + trail)
    }

    /// After one or two such drops, a write that can wait gives the tunnel longer to settle.
    func testAfterDropsThatFollowedOurWritesTheTunnelSettlesLonger() async throws {
        try await connect()
        rm.settleDelayOverrideForTests = 100
        let soon = Date().addingTimeInterval(150), later = Date().addingTimeInterval(500)
        XCTAssertTrue(rm.tunnelHasSettled(now: soon))
        rm.setApplyKillsForTests(1)
        XCTAssertFalse(rm.tunnelHasSettled(now: soon))
        XCTAssertTrue(rm.tunnelHasSettled(now: later))
    }

    /// After three drops that followed our writes, what can wait waits, for both kinds.
    func testATunnelOurWritesKnockDownGetsNoRetryAndNoPinMove() async throws {
        let main = link("utun99", "NetBird")
        var links = [main, link("utun11", "WireGuard")]
        custom { links }
        refused = [b]
        try await connect()
        rm.resetUnroutedRetryForTests()
        // The settle wait alone is over: 0.001 s, four times doubled.
        rm.settleDelayOverrideForTests = 0.001
        rm.setApplyKillsForTests(3)
        batches = []
        await rm.checkVPNStatus()
        XCTAssertEqual(batches, [], "a retry: " + trail)
        links = [main]
        for _ in 0..<2 {
            await rm.checkVPNStatus()
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        XCTAssertTrue(tracked.contains(a), "the pin moved: " + trail)
        rm.setApplyKillsForTests(0)
        await rm.checkVPNStatus()
        try await waitUntil { !tracked.contains(a) }
        XCTAssertFalse(tracked.contains(a), "never moves: " + trail)
    }

    /// Tailscale takes the number of a VPN that went away, while its status does not answer.
    func testAPinIsNotMovedIntoTailscale() async throws {
        let main = link("utun99", "NetBird")
        var links = [main, link("utun11", "WireGuard")]
        custom { links }
        rm.config.routes[1].vpnSelector?.productHint = nil
        refused = [b]
        try await connect()
        refused = []
        kernel.installed = []
        rm.reconcileTableForTests = { [] }
        links = [main, link("utun11", "Tailscale")]
        // The pin still reads "iface:utun11": what changes is a pin that had no tunnel at the apply.
        links = [main]
        await rm.checkVPNStatus()
        try await waitUntil { !tracked.contains(a) }
        try await waitUntil { !rm.isLoading && !rm.isApplyingRoutes }
        await rm.waitForBackgroundRefreshForTests()
        batches = []
        let applied = rm.lastUpdate
        links = [main, link("utun11", "Tailscale")]
        for _ in 0..<2 {
            await rm.checkVPNStatus()
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        try await waitUntil { !rm.vpnStatusCheckInFlight }
        XCTAssertEqual(rm.lastUpdate, applied, "wrote the other routes again for nothing: " + trail)
        XCTAssertEqual(batches, [], trail)
        links = [main, link("utun11", "WireGuard")]
        await rm.checkVPNStatus()
        try await waitUntil { kernel.gateways[a] == "iface:utun11" && tracked.contains(a) }
        XCTAssertTrue(tracked.contains(a), "the real one came back: " + trail)
    }

    /// One pin in doubt does not stop the others' routes.
    func testAPinInDoubtDoesNotStopTheOthers() async throws {
        let main = link("utun99", "NetBird"), second = link("utun11", "WireGuard")
        var links = [main, second]
        custom { links }
        let third = Route(name: "Third", egress: .vpnDefault, vpnSelector: VPNSelector(kind: .interface, interfaceName: "utun12"))
        rm.config.routes.append(third)
        rm.config.rules.append(Rule(matchType: .ip, pattern: "198.51.100.77", routeId: third.id, order: 1))
        try await connect()
        links = [main, second, link("utun12", "Tailscale")]
        rm.reconcileTableForTests = { [] }
        batches = []
        await rm.checkVPNStatus()
        await rm.reconcileMissingRoutes()
        XCTAssertEqual(batches, [[a, b]], trail)
    }

    /// Tailscale takes one pin's number while its status does not answer, and another pin moves.
    func testAPinMovesAlthoughTailscaleTookTheNumberOfAnother() async throws {
        let main = link("utun99", "NetBird"), other = "198.51.100.77"
        var links = [main, link("utun11", "WireGuard")]
        custom { links }
        let third = Route(name: "Third", egress: .vpnDefault, vpnSelector: VPNSelector(kind: .interface, interfaceName: "utun12"))
        rm.config.routes.append(third)
        rm.config.rules.append(Rule(matchType: .ip, pattern: other, routeId: third.id, order: 1))
        for taken in [false, true] {
            // Not up at the apply, then up and in use.
            links = [main, link("utun11", "WireGuard")] + (taken ? [link("utun12", "ZeroTier")] : [])
            rm.resetRerouteStateForTests()
            await rm.applyAllRoutes()
            try await connect()
            XCTAssertEqual(tracked.contains(other), taken, trail)
            batches = []
            links = [main, link("utun14", "WireGuard"), link("utun12", "Tailscale")]
            await rm.checkVPNStatus()
            try await waitUntil { kernel.gateways[a] == "iface:utun14" }
            try await waitUntil { !rm.isLoading && !rm.isApplyingRoutes }
            XCTAssertEqual(kernel.gateways[a], "iface:utun14", trail)
            XCTAssertFalse(batches.joined().contains(other), "written into Tailscale: " + trail)
            XCTAssertEqual(tracked.contains(other), taken, "the doubt decided about it: " + trail)
        }
    }

    /// The same, with an address of the pin in doubt that has no route yet.
    func testAnAddressWithoutARouteIsNotWrittenIntoTailscaleWithAnotherPinsMove() async throws {
        let main = link("utun99", "NetBird"), in_ = "198.51.100.77", out = "198.51.100.78"
        var links = [main, link("utun11", "WireGuard"), link("utun12", "ZeroTier")]
        custom { links }
        let third = Route(name: "Third", egress: .vpnDefault, vpnSelector: VPNSelector(kind: .interface, interfaceName: "utun12"))
        rm.config.routes.append(third)
        rm.config.rules += [in_, out].enumerated().map { Rule(matchType: .ip, pattern: $1, routeId: third.id, order: $0 + 1) }
        refused = [out]
        try await connect()
        XCTAssertTrue(tracked.contains(in_) && !tracked.contains(out), trail)
        refused = []
        batches = []
        links = [main, link("utun14", "WireGuard"), link("utun12", "Tailscale")]
        await rm.checkVPNStatus()
        try await waitUntil { kernel.gateways[a] == "iface:utun14" }
        try await waitUntil { !rm.isLoading && !rm.isApplyingRoutes }
        await rm.waitForBackgroundRefreshForTests()
        XCTAssertTrue(Set(batches.joined()).isDisjoint(with: [in_, out]), "written into Tailscale: " + trail)
        XCTAssertTrue(tracked.contains(in_) && !tracked.contains(out), trail)

        links = [main, link("utun14", "WireGuard"), link("utun12", "ZeroTier")]
        rm.resetUnroutedRetryForTests()
        await rm.checkVPNStatus()
        XCTAssertEqual(kernel.gateways[out], "iface:utun12", "the doubt is gone: " + trail)
    }

    /// Tailscale has the number a pin already used: the name is the same, the tunnel is not.
    func testNothingIsPutBackIntoTailscaleUnderTheSameNumber() async throws {
        let main = link("utun99", "NetBird")
        var links = [main, link("utun11", "WireGuard")]
        custom { links }
        rm.config.routes[1].vpnSelector?.productHint = nil
        refused = [b]
        try await connect()
        refused = []
        rm.resetUnroutedRetryForTests()
        links = [main, link("utun11", "Tailscale")]
        rm.reconcileTableForTests = { [] }
        batches = []
        await rm.checkVPNStatus()
        await rm.reconcileMissingRoutes()
        XCTAssertEqual(batches, [], trail)
    }

    /// The number of a tunnel that just changed can be another VPN's.
    func testNothingIsWrittenIntoAPinThatJustChanged() async throws {
        let main = link("utun99", "NetBird")
        var links = [main, link("utun11", "WireGuard")]
        custom { links }
        refused = [b]
        try await connect()
        rm.resetUnroutedRetryForTests()
        refused = []
        links = [main, link("utun11", "ZeroTier")]
        rm.routerConfirmDelayOverrideForTests = 30
        rm.reconcileTableForTests = { [] }
        batches = []
        await rm.checkVPNStatus()
        await rm.reconcileMissingRoutes()
        XCTAssertEqual(batches, [], trail)
    }

    func testRemoveAllDuringTheTunnelReadingStands() async throws {
        let main = link("utun99", "NetBird")
        var links = [main, link("utun11", "WireGuard")]
        custom { links }
        try await connect()
        links = [main, link("utun12", "WireGuard")]
        rm.routerConfirmDelayOverrideForTests = 0
        await rm.checkVPNStatus()
        rm.listVPNLinksOverrideForTests = { [rm] in
            await rm.removeAllRoutes(releasingBlocklist: true)
            return links
        }
        batches = []
        await rm.checkVPNStatus()
        rm.listVPNLinksOverrideForTests = { links }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(batches, [], trail)
    }

    func testAPinnedRouteThatFailedIsTriedAgain() async throws {
        let links = [link("utun99", "NetBird"), link("utun11", "WireGuard")]
        custom { links }
        refused = [b]
        try await connect()
        XCTAssertFalse(tracked.contains(b))
        XCTAssertEqual(blocks, [], "blocks are VPN Only's")
        refused = []
        rm.resetUnroutedRetryForTests()
        await rm.checkVPNStatus()
        XCTAssertEqual(kernel.gateways[b], "iface:utun11", trail)
        XCTAssertTrue(tracked.contains(b))
    }

    // MARK: - The router, when the network in use answers slowly

    private func defaultRoute(_ gateway: String, ours: Bool = false) -> RouteKernel.KernelRoute {
        .init(destination: 0, prefix: 0, gatewayAddress: RouteKernel.ipv4ToUInt32(gateway), gatewayInterfaceIndex: nil,
              flags: RTF_UP | RTF_GATEWAY | (ours ? RTF_PROTO1 | RTF_IFSCOPE : 0), interfaceIndex: 4)
    }

    /// Ethernet has the router at home and Wi-Fi another one. `ethernet` nil: it does not answer.
    private func services(ethernet: String?, listing: Bool = true) {
        rm.detectLocalGatewayOverrideForTests = nil
        rm.runProcessOverrideForTests = { path, arguments in
            guard path == "/usr/sbin/networksetup" else { return nil }
            if arguments.first == "-listnetworkserviceorder" {
                return listing ? ("(1) Ethernet\n(Hardware Port: Ethernet, Device: en0)\n\n(2) Wi-Fi\n(Hardware Port: Wi-Fi, Device: en1)\n", 0) : nil
            }
            return arguments.last == "Ethernet" ? ethernet.map { ("Router: \($0)\n", 0) } : ("Router: 192.0.2.129\n", 0)
        }
    }

    private func routerRead(last: String?, defaults: [RouteKernel.KernelRoute]) async -> String? {
        rm.localGateway = last
        rm.defaultRoutesTableForTests = { defaults }
        await rm.checkVPNStatus()
        return rm.localGateway
    }

    func testASlowAnswerKeepsTheRouterThatIsStillThere() async {
        services(ethernet: nil)
        var read = await routerRead(last: home, defaults: [defaultRoute(home), defaultRoute(office)])
        XCTAssertEqual(read, home)
        // The Mac left that network: the other router is the right one.
        read = await routerRead(last: home, defaults: [defaultRoute(office)])
        XCTAssertEqual(read, office)
        // Our own scoped default does not prove the network is there.
        read = await routerRead(last: home, defaults: [defaultRoute(home, ours: true), defaultRoute(office)])
        XCTAssertEqual(read, office)
        // Nothing read before.
        read = await routerRead(last: nil, defaults: [defaultRoute(home), defaultRoute(office)])
        XCTAssertEqual(read, office)
    }

    func testAnAnswerIsBelievedWhateverTheTableHolds() async {
        services(ethernet: "none")
        let read = await routerRead(last: home, defaults: [defaultRoute(home), defaultRoute(office)])
        XCTAssertEqual(read, office)
    }

    func testAListOfNetworksThatCannotBeReadKeepsTheRouterToo() async {
        services(ethernet: nil, listing: false)
        let read = await routerRead(last: home, defaults: [defaultRoute(home)])
        XCTAssertEqual(read, home)
    }

    // MARK: - Another network whose router has the same address

    private func row(_ destination: String, through gateway: String, on index: UInt16, ours: Bool = true) -> RouteKernel.KernelRoute {
        .init(destination: RouteKernel.ipv4ToUInt32(destination)!, prefix: nil, gatewayAddress: RouteKernel.ipv4ToUInt32(gateway),
              gatewayInterfaceIndex: nil, flags: RTF_UP | RTF_GATEWAY | RTF_HOST | (ours ? RTF_PROTO1 : 0), interfaceIndex: index)
    }

    private func reconcile(rows: [RouteKernel.KernelRoute], live: Set<UInt16>, router: UInt16?, connected: Bool = true, removalFails: Bool = false) async -> (removed: [String], added: [String]) {
        rm.isVPNConnected = connected
        rm.localGateway = home
        rm.activeRoutes = [a, b].map { .init(destination: $0, gateway: home, source: "listed.example.com", timestamp: Date()) }
        rm.config.routingMode = .bypass
        var removed: [String] = []
        rm.removeRoutesBatchOverrideForTests = { removed += $0; return removalFails ? (0, $0.count, $0, "refused") : ($0.count, 0, [], nil) }
        rm.reconcileTableForTests = { rows }
        rm.interfaceIsLiveOverrideForTests = { live.contains($0) }
        rm.routerInterfaceOverrideForTests = { router }
        batches = []
        await rm.reconcileMissingRoutes()
        return (removed, batches.flatMap { $0 })
    }

    func testRoutesOnAPortNoLongerInUseAreWrittenAgain() async {
        let done = await reconcile(rows: [row(a, through: home, on: 7), row(b, through: home, on: 4)], live: [4], router: 4)
        XCTAssertEqual(done.removed, [a])
        XCTAssertEqual(done.added, [a])
    }

    func testAFailedRemovalIsTriedAgain() async {
        let rows = [row(a, through: home, on: 7), row(b, through: home, on: 4)]
        for _ in 0..<2 {
            let done = await reconcile(rows: rows, live: [4], router: 4, removalFails: true)
            XCTAssertEqual(done.removed, [a])
        }
    }

    /// Were the kernel to bind them to the same port again, each pass would write them.
    func testTheyAreWrittenAgainOnlyOnce() async {
        let rows = [row(a, through: home, on: 7), row(b, through: home, on: 4)]
        _ = await reconcile(rows: rows, live: [4], router: 4)
        var done = await reconcile(rows: rows, live: [4], router: 4)
        XCTAssertEqual(done.removed + done.added, [])
        // All well in between: the next time counts.
        _ = await reconcile(rows: [row(a, through: home, on: 4), row(b, through: home, on: 4)], live: [4], router: 4)
        done = await reconcile(rows: rows, live: [4], router: 4)
        XCTAssertEqual(done.added, [a])
    }

    func testWritingThemWithNoVPNUpIsNoReasonForTheNextDrop() async {
        let before = rm.lastKernelBurstForTests
        let done = await reconcile(rows: [row(a, through: home, on: 7), row(b, through: home, on: 4)], live: [4], router: 4, connected: false)
        XCTAssertEqual(done.added, [a])
        XCTAssertEqual(rm.lastKernelBurstForTests, before)
    }

    func testTheyWaitForTheTunnelToSettle() async {
        rm.settleDelayOverrideForTests = 60
        try? await connect()
        let done = await reconcile(rows: [row(a, through: home, on: 7), row(b, through: home, on: 4)], live: [4], router: 4)
        XCTAssertEqual(done.removed + done.added, [], trail)
    }

    func testATeardownDuringTheLookupStands() async {
        _ = await reconcile(rows: [], live: [], router: nil)
        rm.activeRoutes = [a, b].map { .init(destination: $0, gateway: home, source: "listed.example.com", timestamp: Date()) }
        let rows = [row(a, through: home, on: 7), row(b, through: home, on: 4)]
        rm.reconcileTableForTests = { rows }
        rm.interfaceIsLiveOverrideForTests = { $0 == 4 }
        rm.routerInterfaceOverrideForTests = { [rm] in
            await rm.removeAllRoutes()
            return 4
        }
        batches = []
        await rm.reconcileMissingRoutes()
        XCTAssertEqual(batches, [], "put back with nothing left to take them out: " + trail)
        XCTAssertEqual(tracked, [])
    }

    func testRoutesAreLeftAloneWhenRewritingWouldNotHelp() async {
        let rows = [row(a, through: home, on: 7), row(b, through: home, on: 7)]
        // Both ports in use, the router not reached yet, or reached only through the dead one.
        for (live, router) in [([4, 7], 4), ([4], nil), ([4], 7), ([], 4)] as [(Set<UInt16>, UInt16?)] {
            let done = await reconcile(rows: rows, live: live, router: router)
            XCTAssertEqual(done.removed + done.added, [], "live \(live), router \(String(describing: router))")
        }
        // Another program's route to the same address.
        let done = await reconcile(rows: [row(a, through: home, on: 7, ours: false), row(b, through: home, on: 4)], live: [4], router: 4)
        XCTAssertEqual(done.removed + done.added, [])
    }

    // MARK: - Drops that followed our own writes

    func testAMoveWaitsLongerAfterThoseDrops() {
        XCTAssertEqual(ReconnectSettle.delay(deferrals: 0, hasInstalledRoutes: true, killStrikes: 2, warm: 1), 4)
        XCTAssertEqual(ReconnectSettle.delay(deferrals: 0, hasInstalledRoutes: true), 20)
    }
}

/// Whose a 100.64/10 tunnel is while Tailscale does not answer.
@MainActor
final class SilentTailscaleOwnerTests: XCTestCase {

    private var rm: RouteManager { RouteManager.shared }
    private var saved: (interface: String?, connected: Bool, pin: String?, owners: [String: TunnelOwner])!

    override func setUp() async throws {
        saved = (rm.vpnInterface, rm.isVPNConnected, rm.config.pinnedVPNInterface, rm.tunnelOwnersByInterface)
        rm.vpnInterface = nil
        rm.isVPNConnected = false
        rm.config.pinnedVPNInterface = nil
        rm.setTunnelOwnersForTests([:])
        rm.tailscaleStatusOverrideForTests = { nil }
        rm.runProcessOverrideForTests = { path, _ in
            switch path {
            case "/sbin/ifconfig":
                return ("utun6: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n"
                        + "\tinet 100.64.0.7 --> 100.64.0.7 netmask 0xffffffff\n", 0)
            case "/bin/ps": return ("/sbin/launchd\ntailscaled\n", 0)
            default: return nil
            }
        }
    }

    override func tearDown() async throws {
        rm.runProcessOverrideForTests = nil
        rm.tailscaleStatusOverrideForTests = nil
        rm.tunnelOwnersOverrideForTests = nil
        rm.vpnInterface = saved.interface
        rm.isVPNConnected = saved.connected
        rm.config.pinnedVPNInterface = saved.pin
        rm.setTunnelOwnersForTests(saved.owners)
    }

    private func owner(_ name: String, _ path: String, on interface: String = "utun6", pid: Int32 = 543) -> TunnelOwner {
        TunnelOwner(interface: interface, pid: pid, processName: name, executablePath: path)
    }

    private func chosen(_ owners: [TunnelOwner]?) async -> String? {
        rm.tunnelOwnersOverrideForTests = { owners }
        return await rm.detectVPNViaIfconfig(runningClients: []).interface
    }

    func testAKnownVPNKeepsItsTunnel() async {
        for known in [owner("ZscalerTunnel", "/Applications/Zscaler/Zscaler.app/Contents/PlugIns/ZscalerTunnel"),
                      owner("warp-svc", "/Applications/Cloudflare WARP.app/Contents/Resources/CloudflareWARP"),
                      owner("netbird", "/usr/local/bin/netbird")] {
            let found = await chosen([known])
            XCTAssertEqual(found, "utun6", known.processName)
        }
    }

    func testTailscaleAndAnyDoubtAreStillLeftOut() async {
        let doubts: [[TunnelOwner]?] = [
            [owner("tailscaled", "/usr/local/bin/tailscaled")],
            [owner("io.tailscale.ipn.macsys.network-extension", "")],
            [owner("nesessionmanager", "/usr/libexec/nesessionmanager")],
            [owner("neagent", "/Applications/Zscaler/neagent")],
            [owner("acme-tunneld", "/opt/acme/acme-tunneld")],
            [owner("ZscalerTunnel", "/Applications/Zscaler/x", on: "utun9")],
            [], nil,
        ]
        for owners in doubts {
            let found = await chosen(owners)
            XCTAssertNil(found, "\(String(describing: owners))")
        }
    }

    /// Zscaler ended during the sweep, and Tailscale got its number.
    func testATunnelThatChangedDuringTheSweepIsLeftOut() async {
        let first = rm.runProcessOverrideForTests!
        var readings = 0
        rm.runProcessOverrideForTests = { path, arguments in
            guard path == "/sbin/ifconfig", let result = await first(path, arguments) else { return await first(path, arguments) }
            readings += 1
            return (readings == 1 ? result.0 : result.0.replacingOccurrences(of: "100.64.0.7", with: "100.101.102.103"), 0)
        }
        let found = await chosen([owner("ZscalerTunnel", "/Applications/Zscaler/x")])
        XCTAssertNil(found)
        XCTAssertEqual(readings, 2)
    }

    func testATunnelThatWentDownDuringTheSweepIsLeftOut() async {
        let first = rm.runProcessOverrideForTests!
        var readings = 0
        rm.runProcessOverrideForTests = { path, arguments in
            guard path == "/sbin/ifconfig", let result = await first(path, arguments) else { return await first(path, arguments) }
            readings += 1
            return (readings == 1 ? result.0 : result.0.replacingOccurrences(of: "<UP,", with: "<"), 0)
        }
        let found = await chosen([owner("ZscalerTunnel", "/Applications/Zscaler/x")])
        XCTAssertNil(found)
    }

    func testAHelperThatDidNotAnswerIsNotAskedTwice() async {
        var asked = 0
        rm.tunnelOwnersOverrideForTests = { asked += 1; return nil }
        _ = await rm.detectVPNViaIfconfig(runningClients: [], askOwners: false)
        XCTAssertEqual(asked, 0)
    }

    /// The pinned VPN came back under another number, and another product has the old one.
    func testAPinFollowsItsProduct() async {
        let hint = rm.config.pinnedVPNProductHint
        defer { rm.config.pinnedVPNProductHint = hint; rm.listVPNLinksOverrideForTests = nil }
        rm.config.pinnedVPNInterface = "utun6"
        rm.config.pinnedVPNProductHint = "WireGuard"
        rm.runProcessOverrideForTests = { path, _ in
            guard path == "/sbin/ifconfig" else { return nil }
            return (["utun6", "utun7"].enumerated().map {
                "\($1): flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n\tinet 10.0.\($0).2 --> 10.0.\($0).1 netmask 0xffffffff\n"
            }.joined(), 0)
        }
        rm.setTunnelOwnersForTests(["utun6": owner("netbird", "/usr/local/bin/netbird"),
                                    "utun7": owner("wireguard-go", "/usr/local/bin/wireguard-go", on: "utun7")])
        rm.listVPNLinksOverrideForTests = {
            [.init(interface: "utun6", addresses: ["10.0.0.2"], label: "NetBird", isTailscale: false),
             .init(interface: "utun7", addresses: ["10.0.1.2"], label: "WireGuard", isTailscale: false)]
        }
        let found = await rm.detectVPNViaIfconfig(runningClients: []).interface
        XCTAssertEqual(found, "utun7")
    }

    /// A tunnel number is reused, so only a sweep made for the question answers it.
    func testAnOldSweepDecidesNothing() async {
        rm.setTunnelOwnersForTests(["utun6": owner("ZscalerTunnel", "", pid: getpid())])
        let found = await chosen(nil)
        XCTAssertNil(found)
        XCTAssertNotNil(rm.tunnelOwnersByInterface["utun6"], "an owner that still runs stays on record")
    }

    // MARK: - Old labels

    func testAFailedSweepForgetsOwnersThatEnded() {
        let known = ["utun2": owner("a", "/a", on: "utun2", pid: 1), "utun3": owner("b", "/b", on: "utun3", pid: 2)]
        let merged = RouteManager.mergedTunnelOwners(previous: known, fetched: nil) { $0.pid == 1 }
        XCTAssertEqual(Set(merged.keys), ["utun2"])
    }

    func testWhetherAnOwnerRuns() {
        var path = [CChar](repeating: 0, count: 4096)
        XCTAssertGreaterThan(proc_pidpath(getpid(), &path, 4096), 0)
        XCTAssertTrue(owner("me", String(cString: path), pid: getpid()).isRunning)
        XCTAssertFalse(owner("other", "/usr/sbin/another", pid: getpid()).isRunning, "the pid was reused")
        XCTAssertTrue(owner("launchd", "/sbin/launchd", pid: 1).isRunning, "root's processes count")
        XCTAssertFalse(owner("gone", "/gone", pid: Int32.max - 1).isRunning)
    }

    func testAnOwnerWhoseTunnelIsGoneIsForgotten() async {
        rm.setTunnelOwnersForTests(["utun6": owner("x", "/x"), "utun8": owner("y", "/y", on: "utun8")])
        rm.tailscaleStatusOverrideForTests = { ["Self": ["TailscaleIPs": ["100.64.0.7"]]] }
        _ = await rm.detectVPNViaIfconfig(runningClients: [])
        XCTAssertEqual(Set(rm.tunnelOwnersByInterface.keys), ["utun6"])
    }
}
