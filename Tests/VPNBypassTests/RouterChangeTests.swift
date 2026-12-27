// RouterChangeTests.swift
// The Mac moves to another network (another Wi-Fi, a dock): the routes that go direct must follow
// the router. Run through the real status passes against FakeKernel.

import XCTest
@testable import VPNBypassCore

@MainActor
final class RouterChangeTests: XCTestCase {

    private var rm: RouteManager { RouteManager.shared }
    private var saved: (config: RouteManager.Config, connected: Bool, iface: String?, gateway: String?, vpnGateway: String?,
                        defaultGateway: String?, type: VPNType?, loading: Bool, helper: HelperState, update: Date?, refresh: Date?)!
    private var kernel: FakeKernel!
    private var startedAt = Date()
    private var batches = 0
    private let a = "198.51.100.20"
    private let home = "192.0.2.1"
    private let office = "192.0.2.129"
    private let catchAlls = ["0.0.0.0/2", "64.0.0.0/2", "128.0.0.0/2", "192.0.0.0/2"]

    override func setUp() async throws {
        saved = (rm.config, rm.isVPNConnected, rm.vpnInterface, rm.localGateway, rm.vpnGateway, rm.defaultRouteGateway,
                 rm.vpnType, rm.isLoading, HelperManager.shared.helperState, rm.lastUpdate, rm.lastDNSRefresh)
        var cfg = RouteManager.Config()
        cfg.routingMode = .bypass
        cfg.manageHostsFile = false
        cfg.autoApplyOnVPN = true
        cfg.services = []
        cfg.domains = [DomainEntry(domain: "listed.example.com")]
        cfg.inverseDomains = [DomainEntry(domain: "listed.example.com")]
        rm.config = cfg
        rm.resetShutdownStateForTests()
        rm.resetSettleStateForTests()
        rm.pendingKernelAdds = []
        rm.activeRoutes = []
        rm.setMissedApplyForTests(nil)
        rm.isVPNConnected = false
        rm.vpnInterface = nil
        rm.vpnGateway = nil
        rm.defaultRouteGateway = nil
        rm.localGateway = nil
        rm.resetRerouteStateForTests()
        rm.isLoading = false
        rm.lastUpdate = nil
        rm.lastDNSRefresh = nil
        HelperManager.shared.helperState = .ready
        rm.settleDelayOverrideForTests = 0.1
        rm.rerouteCooldownOverrideForTests = 0
        rm.routerConfirmDelayOverrideForTests = 0.3
        kernel = FakeKernel(installed: [])
        kernel.attach(to: rm)
        batches = 0
        rm.addRoutesBatchOverrideForTests = { [unowned self] in self.batches += 1; return self.kernel.add($0) }
        DNSResolver.resolveOverrideForTests = { [a] _ in [a] }
        rm.setDNSDiskCacheForTests(["listed.example.com": [a]])
        startedAt = Date()
    }

    override func tearDown() async throws {
        // The pass a new router asked for must not run into the next test.
        try await Task.sleep(nanoseconds: 500_000_000)
        rm.setMissedApplyForTests(nil)
        await rm.waitForBackgroundRefreshForTests()
        DNSResolver.resolveOverrideForTests = nil
        rm.settleDelayOverrideForTests = nil
        rm.rerouteCooldownOverrideForTests = nil
        rm.routerConfirmDelayOverrideForTests = nil
        rm.reconcileTableForTests = nil
        rm.detectVPNInterfaceOverrideForTests = nil
        rm.detectLocalGatewayOverrideForTests = nil
        rm.setDNSDiskCacheForTests([:])
        FakeKernel.detach(from: rm)
        rm.activeRoutes = []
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
        while !condition() && Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
    }

    private func router(_ address: String?) { rm.detectLocalGatewayOverrideForTests = { address } }

    private func vpn(_ interface: String?) {
        rm.detectVPNInterfaceOverrideForTests = { (interface != nil, interface, interface == nil ? nil : .wireGuard) }
    }

    /// The VPN connects at home, the routes go in, and the tunnel has settled.
    private func connectedAtHome() async throws {
        router(home)
        vpn("utun99")
        await rm.checkVPNStatus()
        try await waitUntil { kernel.installed.contains(a) && !rm.isLoading }
        await rm.waitForBackgroundRefreshForTests()
        XCTAssertTrue(kernel.installed.contains(a), trail)
        try await Task.sleep(nanoseconds: 200_000_000)
        batches = 0
    }

    // MARK: - The VPN stays up

    func testTheListedSitesFollowTheRouter() async throws {
        try await connectedAtHome()
        router(office)
        await rm.checkVPNStatus()
        XCTAssertEqual(kernel.gateways[a], home, "moved on one reading")
        // The first pass asks for the second itself.
        try await waitUntil { kernel.gateways[a] == office }
        XCTAssertEqual(kernel.gateways[a], office, trail)
        try await waitUntil { !rm.isApplyingRoutes }
        XCTAssertEqual(rm.activeRoutes.map(\.gateway), [office])
        // Done once: the next passes write nothing.
        await rm.waitForBackgroundRefreshForTests()
        batches = 0
        for _ in 0..<3 { await rm.checkVPNStatus() }
        XCTAssertEqual(batches, 0, trail)
    }

    func testVPNOnlysCatchAllsFollowTheRouterAndTheListedSitesStayInTheTunnel() async throws {
        rm.config.routingMode = .vpnOnly
        try await connectedAtHome()
        XCTAssertTrue(catchAlls.allSatisfy { kernel.gateways[$0] == home }, trail)
        router(office)
        await rm.checkVPNStatus()
        try await waitUntil { catchAlls.allSatisfy { kernel.gateways[$0] == office } }
        XCTAssertTrue(catchAlls.allSatisfy { kernel.gateways[$0] == office }, trail)
        XCTAssertEqual(kernel.gateways[a], "iface:utun99", trail)
    }

    /// One pass reads another service's router, because a query was slow.
    func testOneOddReadingMovesNothing() async throws {
        try await connectedAtHome()
        router(office)
        await rm.checkVPNStatus()
        router(home)
        try await Task.sleep(nanoseconds: 700_000_000)
        await rm.checkVPNStatus()
        // Another odd one later counts from zero.
        router(office)
        await rm.checkVPNStatus()
        XCTAssertEqual(kernel.gateways[a], home)
        XCTAssertEqual(batches, 0, trail)
        router(home)
        await rm.checkVPNStatus()
    }

    /// Two connected services whose answers take turns. One move and back is quick, or the listed
    /// sites would not load for a minute; from the third on, the new router must hold longer.
    func testAlternatingRoutersDoNotRewriteTheRoutesEachTime() async throws {
        try await connectedAtHome()
        router(office)
        await rm.checkVPNStatus()
        try await waitUntil { kernel.gateways[a] == office }
        await rm.waitForBackgroundRefreshForTests()
        router(home)
        await rm.checkVPNStatus()
        try await waitUntil { kernel.gateways[a] == home }
        XCTAssertEqual(kernel.gateways[a], home, "the way back waited: " + trail)
        await rm.waitForBackgroundRefreshForTests()
        batches = 0
        router(office)
        for _ in 0..<3 {
            await rm.checkVPNStatus()
            try await Task.sleep(nanoseconds: 400_000_000)
        }
        XCTAssertEqual(kernel.gateways[a], home, trail)
        XCTAssertEqual(batches, 0, trail)
    }

    /// A tunnel that has just come up is left alone; the pass after that moves the routes.
    func testAFreshTunnelIsLeftToSettle() async throws {
        try await connectedAtHome()
        rm.settleDelayOverrideForTests = 60
        router(office)
        await rm.checkVPNStatus()
        try await Task.sleep(nanoseconds: 700_000_000)
        await rm.checkVPNStatus()
        XCTAssertEqual(batches, 0, trail)
        rm.settleDelayOverrideForTests = 0.1
        await rm.checkVPNStatus()
        try await waitUntil { kernel.gateways[a] == office }
        XCTAssertEqual(kernel.gateways[a], office, trail)
    }

    /// So is one that was gone for a moment, too short for the app to report a drop.
    func testATunnelBackWithinAPassIsLeftToSettle() async throws {
        try await connectedAtHome()
        rm.resetSettleStateForTests()
        rm.settleDelayOverrideForTests = 60
        var reads = 0
        rm.detectVPNInterfaceOverrideForTests = {
            reads += 1
            return reads == 1 ? (false, nil, nil) : (true, "utun99", .wireGuard)
        }
        router(office)
        await rm.checkVPNStatus()
        XCTAssertTrue(trail.contains("VPN flap suppressed"), trail)
        try await Task.sleep(nanoseconds: 700_000_000)
        await rm.checkVPNStatus()
        XCTAssertEqual(batches, 0, trail)
        rm.settleDelayOverrideForTests = 0.1
        await rm.checkVPNStatus()
        try await waitUntil { kernel.gateways[a] == office }
        XCTAssertEqual(kernel.gateways[a], office, trail)
    }

    /// Between networks no router is read; the change still counts afterwards.
    func testAnUnreadRouterInBetweenDoesNotHideTheChange() async throws {
        try await connectedAtHome()
        router(nil)
        await rm.checkVPNStatus()
        XCTAssertEqual(kernel.gateways[a], home)
        router(office)
        await rm.checkVPNStatus()
        try await waitUntil { kernel.gateways[a] == office }
        XCTAssertEqual(kernel.gateways[a], office, trail)
    }

    /// Another operation holds the routes when the change is confirmed.
    func testABusyPassDoesNotLoseTheChange() async throws {
        try await connectedAtHome()
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        router(office)
        await rm.checkVPNStatus()
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(kernel.gateways[a], home)
        rm.releaseRouteOperationForTests()
        await rm.checkVPNStatus()
        try await waitUntil { kernel.gateways[a] == office }
        XCTAssertEqual(kernel.gateways[a], office, trail)
    }

    /// Both networks are connected, and the default route still goes through the old one.
    func testTheOldRouterMayStillHoldTheDefaultRoute() async throws {
        try await connectedAtHome()
        rm.defaultRouteGateway = home
        XCTAssertEqual(rm.vpnGateway, "iface:utun99")
        router(office)
        await rm.checkVPNStatus()
        rm.defaultRouteGateway = home
        try await waitUntil { kernel.gateways[a] == office }
        XCTAssertEqual(kernel.gateways[a], office, trail)
    }

    /// A Custom route through the VPN's address. The tunnel is named by that address on one pass
    /// and by its interface on the next; neither is a router the Mac left.
    func testACustomRouteThroughTheVPNStays() async throws {
        try await connectedAtHome()
        rm.config.schemaVersion = 2
        rm.config.routingMode = .custom
        rm.activeRoutes = [.init(destination: "198.51.100.77", gateway: "10.8.0.1", source: "rule", timestamp: Date())]
        for gateway in ["10.8.0.1", "iface:utun99"] {
            rm.vpnGateway = gateway
            await rm.checkVPNStatus()
            try await Task.sleep(nanoseconds: 400_000_000)
        }
        XCTAssertEqual(batches, 0, trail)
    }

    /// A route that left DNS and cannot be deleted is tried again alone, not with every route.
    func testAFailedRemovalDoesNotMoveEverythingAgain() async throws {
        try await connectedAtHome()
        let rotated = "198.51.100.99"
        _ = kernel.add(rotated, gateway: home)
        rm.activeRoutes.append(.init(destination: rotated, gateway: home, source: "listed.example.com", timestamp: Date()))
        rm.removeRoutesBatchOverrideForTests = { (0, $0.count, $0, nil) }
        router(office)
        await rm.checkVPNStatus()
        try await waitUntil { kernel.gateways[a] == office && !rm.isApplyingRoutes }
        await rm.waitForBackgroundRefreshForTests()
        batches = 0
        for _ in 0..<3 {
            await rm.checkVPNStatus()
            try await Task.sleep(nanoseconds: 400_000_000)
        }
        XCTAssertEqual(batches, 0, "every route was written again: " + trail)
        rm.removeRoutesBatchOverrideForTests = { [unowned self] in self.kernel.remove($0) }
        await rm.checkVPNStatus()
        XCTAssertEqual(kernel.installed, [a], trail)
        XCTAssertEqual(rm.activeRoutes.map(\.destination), [a])
    }

    /// A vanished route is not put back through a router that is gone.
    func testAVanishedRouteIsNotRestoredThroughTheOldRouter() async throws {
        try await connectedAtHome()
        rm.reconcileTableForTests = { [] }
        rm.localGateway = office
        await rm.reconcileMissingRoutes()
        XCTAssertEqual(batches, 0, trail)
        rm.localGateway = home
        await rm.reconcileMissingRoutes()
        XCTAssertEqual(batches, 1, trail)
    }

    // MARK: - The VPN is down on the way

    func testAReconnectOnAnotherNetworkMovesTheKeptRoutes() async throws {
        try await connectedAtHome()
        vpn(nil)
        await rm.checkVPNStatus()
        XCTAssertEqual(kernel.gateways[a], home, "Bypass keeps its routes at a drop")
        rm.lastUpdate = Date().addingTimeInterval(-60)
        router(office)
        vpn("utun99")
        await rm.checkVPNStatus()
        XCTAssertFalse(trail.contains("nothing to re-apply"), trail)
        try await waitUntil { kernel.gateways[a] == office }
        XCTAssertEqual(kernel.gateways[a], office, trail)
    }

    /// The pass that sees the VPN connect reads another service's router: the kept routes were
    /// right, so nothing is written into the new tunnel, not even a DNS refresh.
    func testOneOddReadingAtAReconnectWritesNothing() async throws {
        try await connectedAtHome()
        vpn(nil)
        await rm.checkVPNStatus()
        rm.lastUpdate = Date().addingTimeInterval(-60)
        rm.settleDelayOverrideForTests = 0.6
        rm.routerConfirmDelayOverrideForTests = 30
        startedAt = Date()
        router(office)
        vpn("utun99")
        await rm.checkVPNStatus()
        XCTAssertNotNil(rm.pendingReconnectApply, trail)
        router(home)
        await rm.checkVPNStatus()
        try await waitUntil { rm.pendingReconnectApply == nil }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNil(rm.pendingReconnectApply)
        XCTAssertEqual(batches, 0, trail)
        XCTAssertFalse(trail.contains("refreshing DNS"), trail)
        XCTAssertEqual(kernel.gateways[a], home)
    }

    /// With auto-apply off no connect puts the routes back, so they are not taken out.
    func testKeptRoutesStayWithAutoApplyOff() async throws {
        try await connectedAtHome()
        rm.config.autoApplyOnVPN = false
        vpn(nil)
        await rm.checkVPNStatus()
        router(office)
        await rm.checkVPNStatus()
        try await Task.sleep(nanoseconds: 700_000_000)
        await rm.checkVPNStatus()
        XCTAssertEqual(kernel.gateways[a], home, "nothing would put it back: " + trail)
        vpn("utun99")
        await rm.checkVPNStatus()
        try await Task.sleep(nanoseconds: 200_000_000)
        await rm.checkVPNStatus()
        try await waitUntil { kernel.gateways[a] == office }
        XCTAssertEqual(kernel.gateways[a], office, trail)
    }

    /// With no VPN the listed sites would go to a router that is gone.
    func testKeptRoutesGoWhenTheNetworkChangesWithNoVPN() async throws {
        try await connectedAtHome()
        // What a wildcard learned goes too.
        let learned = "198.51.100.50"
        _ = kernel.add(learned, gateway: home)
        rm.activeRoutes.append(.init(destination: learned, gateway: home, source: "*.example.org", timestamp: Date()))
        vpn(nil)
        await rm.checkVPNStatus()
        XCTAssertEqual(kernel.installed, [a, learned])
        router(office)
        await rm.checkVPNStatus()
        XCTAssertEqual(kernel.installed, [a, learned], "removed on one reading")
        try await waitUntil { kernel.installed.isEmpty }
        XCTAssertTrue(kernel.installed.isEmpty, trail)
        XCTAssertTrue(rm.activeRoutes.isEmpty)
        // One that is left must not make the next connect look warm.
        rm.activeRoutes = [.init(destination: "198.51.100.51", gateway: office, source: "*.example.org", timestamp: Date())]
        // The next connect puts them back through the new one.
        vpn("utun99")
        await rm.checkVPNStatus()
        try await waitUntil { kernel.gateways[a] == office }
        XCTAssertEqual(kernel.gateways[a], office, trail)
    }

    /// An address that left DNS keeps its route for a while after a reconnect, not one that
    /// names the old router.
    func testNoGraceForARouteThroughTheOldRouter() async throws {
        try await connectedAtHome()
        let rotated = "198.51.100.99"
        _ = kernel.add(rotated, gateway: home)
        rm.activeRoutes.append(.init(destination: rotated, gateway: home, source: "listed.example.com", timestamp: Date()))
        vpn(nil)
        await rm.checkVPNStatus()
        rm.lastUpdate = Date().addingTimeInterval(-60)
        router(office)
        vpn("utun99")
        await rm.checkVPNStatus()
        try await waitUntil { kernel.gateways[a] == office && !rm.isLoading }
        XCTAssertEqual(kernel.installed, [a], trail)
    }

    // MARK: - Remove All Routes and Refresh

    /// Whatever waits for its turn when the user removes every route must not put them back.
    func testRemoveAllRoutesStopsEveryApplyThatWaits() async throws {
        // The apply after a connect.
        router(home)
        vpn("utun99")
        rm.settleDelayOverrideForTests = 0.4
        await rm.checkVPNStatus()
        XCTAssertNotNil(rm.pendingReconnectApply)
        await rm.removeAllRoutes(releasingBlocklist: true)
        XCTAssertNil(rm.pendingReconnectApply)
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertTrue(kernel.installed.isEmpty, "the connect's apply undid it: " + trail)

        // A mode switch and a re-route held back by a running operation.
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        rm.config.routingMode = .vpnOnly
        rm.setRoutingMode(.bypass)
        rm.pendingReroute = true
        await rm.removeAllRoutes(releasingBlocklist: true)
        rm.releaseRouteOperationForTests()
        await rm.checkVPNStatus()
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertTrue(kernel.installed.isEmpty, "a waiting operation undid it: " + trail)
    }

    /// The user removes every route while an apply waits for a refresh to wind down.
    func testRemoveAllRoutesStopsAnApplyThatWaitsForTheRefresh() async throws {
        try await connectedAtHome()
        var release: CheckedContinuation<Void, Never>?
        rm.setBackgroundRefreshForTests(Task { await withCheckedContinuation { release = $0 } })
        try await waitUntil { release != nil }
        let reroute = Task { await rm.performReroute() }
        try await Task.sleep(nanoseconds: 100_000_000)
        await rm.removeAllRoutes(releasingBlocklist: true)
        release?.resume()
        await reroute.value
        XCTAssertTrue(kernel.installed.isEmpty, "the re-route undid it: " + trail)
    }

    /// The network changes while Remove All Routes is taking the routes out.
    func testRemoveAllRoutesIsNotUndoneByANewRouter() async throws {
        try await connectedAtHome()
        router(office)
        await rm.checkVPNStatus()
        var release: CheckedContinuation<Void, Never>?
        rm.removeRoutesBatchOverrideForTests = { [unowned self] destinations in
            if release == nil { await withCheckedContinuation { release = $0 } }
            return self.kernel.remove(destinations)
        }
        let removal = Task { await rm.removeAllRoutes(releasingBlocklist: true) }
        try await waitUntil { release != nil }
        // Past the second reading, so only the running removal holds the move back.
        try await Task.sleep(nanoseconds: 500_000_000)
        await rm.checkVPNStatus()
        XCTAssertEqual(batches, 0, "moved while Remove All Routes ran: " + trail)
        release?.resume()
        await removal.value
        await rm.checkVPNStatus()
        XCTAssertTrue(kernel.installed.isEmpty, trail)
    }

    /// One route could not be taken out: it is tried again on the next network, and the ones the
    /// user removed stay out.
    func testAFailedRemoveAllDoesNotBringTheRestBack() async throws {
        try await connectedAtHome()
        let other = "198.51.100.99"
        _ = kernel.add(other, gateway: home)
        // A wildcard learned the same address.
        for source in ["listed.example.com", "*.example.org"] {
            rm.activeRoutes.append(.init(destination: other, gateway: home, source: source, timestamp: Date()))
        }
        rm.removeRoutesBatchOverrideForTests = { [unowned self] destinations in
            let result = self.kernel.remove(destinations.filter { $0 != other })
            return (result.successCount, 1, [other], nil)
        }
        await rm.removeAllRoutes(releasingBlocklist: true)
        XCTAssertEqual(kernel.installed, [other], trail)
        router(office)
        for _ in 0..<3 {
            await rm.checkVPNStatus()
            try await Task.sleep(nanoseconds: 400_000_000)
        }
        XCTAssertEqual(batches, 0, "the removed routes came back: " + trail)
        rm.removeRoutesBatchOverrideForTests = { [unowned self] in self.kernel.remove($0) }
        await rm.checkVPNStatus()
        XCTAssertTrue(kernel.installed.isEmpty, trail)
    }

    /// An address left over from a failed removal that an entry has taken over since: its new
    /// route is not deleted.
    func testALeftoverAnEntryTookOverIsNotDeleted() async throws {
        try await connectedAtHome()
        let rotated = "198.51.100.99"
        _ = kernel.add(rotated, gateway: home)
        rm.activeRoutes.append(.init(destination: rotated, gateway: home, source: "listed.example.com", timestamp: Date()))
        rm.removeRoutesBatchOverrideForTests = { (0, $0.count, $0, nil) }
        router(office)
        await rm.checkVPNStatus()
        try await waitUntil { kernel.gateways[a] == office && !rm.isApplyingRoutes }
        await rm.waitForBackgroundRefreshForTests()
        // Gone from the kernel meanwhile, it is not put back through the old router.
        rm.reconcileTableForTests = { [] }
        kernel.gateways[rotated] = nil
        await rm.reconcileMissingRoutes()
        XCTAssertNil(kernel.gateways[rotated], trail)
        rm.reconcileTableForTests = nil
        // The add of a domain that resolves to it.
        rm.config.domains.append(DomainEntry(domain: "new.example.com"))
        rm.setDNSDiskCacheForTests(["listed.example.com": [a], "new.example.com": [rotated]])
        DNSResolver.resolveOverrideForTests = { [a] in $0 == "new.example.com" ? [rotated] : [a] }
        _ = kernel.add(rotated, gateway: office)
        rm.activeRoutes.append(.init(destination: rotated, gateway: office, source: "new.example.com", timestamp: Date()))
        var removed: [String] = []
        rm.removeRoutesBatchOverrideForTests = { [unowned self] in removed += $0; return self.kernel.remove($0) }
        for _ in 0..<3 {
            await rm.checkVPNStatus()
            try await Task.sleep(nanoseconds: 400_000_000)
        }
        await rm.waitForBackgroundRefreshForTests()
        XCTAssertEqual(removed, [], trail)
        XCTAssertEqual(kernel.gateways[rotated], office)
    }

    /// The router changes again just before the apply after a reconnect: it is confirmed first.
    func testTheApplyAfterAReconnectWaitsForAConfirmedRouter() async throws {
        // Fresh routes, and routes old enough for a full apply.
        for age in [60.0, 100_000] {
            if age > 60 { try await tearDown(); try await setUp() }
            try await connectedAtHome()
            vpn(nil)
            await rm.checkVPNStatus()
            rm.lastUpdate = Date().addingTimeInterval(-age)
            rm.lastDNSRefresh = nil
            rm.routerConfirmDelayOverrideForTests = 30
            router(office)
            vpn("utun99")
            await rm.checkVPNStatus()
            router("192.0.2.65")
            await rm.checkVPNStatus()
            try await Task.sleep(nanoseconds: 600_000_000)
            XCTAssertEqual(kernel.gateways[a], home, "written through a router read once: " + trail)
            rm.routerConfirmDelayOverrideForTests = 0.3
            router(office)
            await rm.checkVPNStatus()
            try await waitUntil { kernel.gateways[a] == office }
            XCTAssertEqual(kernel.gateways[a], office, trail)
            await rm.waitForBackgroundRefreshForTests()
        }
    }

    /// The moves an apply after a reconnect makes count too: the third in a row waits longer.
    func testAMoveAtAReconnectCounts() async throws {
        try await connectedAtHome()
        for next in [office, home] {
            vpn(nil)
            await rm.checkVPNStatus()
            rm.lastUpdate = Date().addingTimeInterval(-60)
            router(next)
            vpn("utun99")
            await rm.checkVPNStatus()
            try await waitUntil { kernel.gateways[a] == next && rm.pendingReconnectApply == nil && !rm.isLoading }
            XCTAssertEqual(kernel.gateways[a], next, trail)
            await rm.waitForBackgroundRefreshForTests()
        }
        router(office)
        for _ in 0..<3 {
            await rm.checkVPNStatus()
            try await Task.sleep(nanoseconds: 400_000_000)
        }
        XCTAssertEqual(kernel.gateways[a], home, trail)
    }

    /// An apply that Remove All Routes stopped could not take its own route back out: no reason
    /// to rebuild the list on the next network either.
    func testAnApplyStoppedByRemoveAllDoesNotBringTheRestBack() async throws {
        try await connectedAtHome()
        let late = "198.51.100.99"
        rm.config.domains.append(DomainEntry(domain: "late.example.com"))
        DNSResolver.resolveOverrideForTests = { [a] in $0 == "late.example.com" ? [late] : [a] }
        var release: CheckedContinuation<Void, Never>?
        rm.addRoutesBatchOverrideForTests = { [unowned self] routes in
            let result = self.kernel.add(routes)
            await withCheckedContinuation { release = $0 }
            return result
        }
        let apply = Task { await rm.applyAllRoutes(forceReassert: true) }
        try await waitUntil { release != nil }
        rm.removeRoutesBatchOverrideForTests = { [unowned self] destinations in
            let result = self.kernel.remove(destinations.filter { $0 != late })
            return (result.successCount, 1, [late], nil)
        }
        await rm.removeAllRoutes(releasingBlocklist: true)
        rm.activeRoutes = []
        rm.addRoutesBatchOverrideForTests = { [unowned self] in self.batches += 1; return self.kernel.add($0) }
        batches = 0
        release?.resume()
        await apply.value
        XCTAssertEqual(rm.activeRoutes.map(\.destination), [late], trail)
        batches = 0
        router(office)
        for _ in 0..<3 {
            await rm.checkVPNStatus()
            try await Task.sleep(nanoseconds: 400_000_000)
        }
        XCTAssertEqual(batches, 0, "the removed routes came back: " + trail)
    }

    /// A Refresh while another operation runs, with nothing else waiting.
    func testABusyRefreshIsNotLost() async throws {
        try await connectedAtHome()
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        await rm.detectAndApplyRoutesAsync(sendNotification: true)
        XCTAssertEqual(rm.missedApply?.forceReassert, true, trail)
        XCTAssertEqual(batches, 0)
        rm.releaseRouteOperationForTests()
        await rm.checkVPNStatus()
        try await waitUntil { batches > 0 }
        XCTAssertEqual(batches, 1, trail)
        XCTAssertNil(rm.missedApply)
    }

    /// Remove All Routes while a Refresh still reads the network, with and without another operation.
    func testARefreshOlderThanRemoveAllIsDropped() async throws {
        for busy in [true, false] {
            if !busy { try await tearDown(); try await setUp() }
            try await connectedAtHome()
            if busy { XCTAssertTrue(rm.tryAcquireRouteOperationForTests()) }
            var release: CheckedContinuation<Void, Never>?
            rm.detectLocalGatewayOverrideForTests = { [home] in
                await withCheckedContinuation { release = $0 }
                return home
            }
            let refresh = Task { await rm.detectAndApplyRoutesAsync(sendNotification: true) }
            try await waitUntil { release != nil }
            await rm.removeAllRoutes(releasingBlocklist: true)
            router(home)
            release?.resume()
            await refresh.value
            XCTAssertNil(rm.missedApply, trail)
            XCTAssertFalse(rm.isLoading)
            if busy { rm.releaseRouteOperationForTests() }
            await rm.checkVPNStatus()
            try await Task.sleep(nanoseconds: 300_000_000)
            await rm.waitForBackgroundRefreshForTests()
            XCTAssertTrue(kernel.installed.isEmpty, "the Refresh undid it: " + trail)
        }
    }

    /// Time alone confirms no router: the apply after a reconnect needs the second reading.
    func testTheApplyAfterAReconnectNeedsASecondReading() async throws {
        try await connectedAtHome()
        vpn(nil)
        await rm.checkVPNStatus()
        rm.lastUpdate = Date().addingTimeInterval(-60)
        // The recheck pass is half a minute away.
        rm.routerConfirmDelayOverrideForTests = 30
        router(office)
        vpn("utun99")
        await rm.checkVPNStatus()
        rm.routerConfirmDelayOverrideForTests = 0.3
        try await Task.sleep(nanoseconds: 900_000_000)
        XCTAssertEqual(kernel.gateways[a], home, "moved after one reading: " + trail)
        await rm.checkVPNStatus()
        try await waitUntil { kernel.gateways[a] == office }
        XCTAssertEqual(kernel.gateways[a], office, trail)
    }

    /// A Refresh while another operation runs: what waits is then the user's request, and writes
    /// every route again.
    func testABusyRefreshTakesOverTheMissedApply() async throws {
        router(nil)
        vpn("utun99")
        await rm.checkVPNStatus()
        try await waitUntil { rm.missedApply != nil }
        XCTAssertEqual(rm.missedApply?.automatic, true, trail)
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        router(home)
        await rm.detectAndApplyRoutesAsync(sendNotification: true)
        await rm.waitForBackgroundRefreshForTests()
        XCTAssertEqual(rm.missedApply?.automatic, false)
        XCTAssertEqual(rm.missedApply?.forceReassert, true)
        rm.releaseRouteOperationForTests()
        rm.config.autoApplyOnVPN = false
        rm.activeRoutes = [.init(destination: a, gateway: home, source: "listed.example.com", timestamp: Date())]
        batches = 0
        await rm.checkVPNStatus()
        try await waitUntil { kernel.gateways[a] == home }
        XCTAssertEqual(kernel.gateways[a], home, "skipped as already in place: " + trail)
    }
}
