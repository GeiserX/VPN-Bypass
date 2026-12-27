// MissedApplyTests.swift
// Three ways the listed sites could stay on the wrong path with the VPN up:
//  - VPN Only sent them to whatever tunnel held the default route, not to the chosen one;
//  - a router that could not be read at launch or connect lost that apply for good;
//  - a reconnect within 5 s of the teardown was skipped as a duplicate apply.
// The last two run through the real launch and status passes against FakeKernel.

import XCTest
@testable import VPNBypassCore

@MainActor
final class MissedApplyTests: XCTestCase {

    private var rm: RouteManager { RouteManager.shared }
    private var saved: (config: RouteManager.Config, connected: Bool, iface: String?, gateway: String?,
                        vpnGateway: String?, defaultGateway: String?, type: VPNType?, network: NetworkIdentity?, loading: Bool, helper: HelperState, update: Date?, refresh: Date?)!
    private var kernel: FakeKernel!
    private var startedAt = Date()
    private let a = "198.51.100.20"
    private let router = "192.0.2.1"

    override func setUp() async throws {
        saved = (rm.config, rm.isVPNConnected, rm.vpnInterface, rm.localGateway, rm.vpnGateway,
                 rm.defaultRouteGateway, rm.vpnType, rm.currentNetwork, rm.isLoading,
                 HelperManager.shared.helperState, rm.lastUpdate, rm.lastDNSRefresh)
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
        rm.resetRerouteStateForTests()
        rm.pendingKernelAdds = []
        rm.activeRoutes = []
        rm.setMissedApplyForTests(nil)
        rm.isVPNConnected = false
        rm.vpnInterface = nil
        rm.vpnGateway = nil
        rm.defaultRouteGateway = nil
        rm.localGateway = nil
        rm.isLoading = false
        rm.lastUpdate = nil
        rm.lastDNSRefresh = nil
        HelperManager.shared.helperState = .ready
        rm.settleDelayOverrideForTests = 0.2
        kernel = FakeKernel(installed: [])
        kernel.attach(to: rm)
        kernel.dns = ["listed.example.com": [a]]
        DNSResolver.resolveOverrideForTests = { [a] _ in [a] }
        rm.setDNSDiskCacheForTests(["listed.example.com": [a]])
        startedAt = Date()
    }

    override func tearDown() async throws {
        rm.setMissedApplyForTests(nil)
        await rm.waitForBackgroundRefreshForTests()
        DNSResolver.resolveOverrideForTests = nil
        rm.settleDelayOverrideForTests = nil
        rm.detectVPNInterfaceOverrideForTests = nil
        rm.detectLocalGatewayOverrideForTests = nil
        rm.detectNetworkIdentityOverrideForTests = nil
        rm.resetRerouteStateForTests()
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
        rm.currentNetwork = saved.network
        rm.isLoading = saved.loading
        rm.lastUpdate = saved.update
        rm.lastDNSRefresh = saved.refresh
        HelperManager.shared.helperState = saved.helper
        rm.resetSettleStateForTests()
        rm.resetShutdownStateForTests()
    }

    private var trail: String {
        rm.recentLogs.filter { $0.timestamp >= startedAt }.map(\.message).joined(separator: " | ")
    }

    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
    }

    /// The router's readings in turn; the last one repeats.
    private func routerReads(_ answers: [String?]) {
        var left = answers
        rm.detectLocalGatewayOverrideForTests = { left.count > 1 ? left.removeFirst() : left[0] }
    }

    private func vpn(_ interface: String?) {
        HelperManager.shared.helperState = .ready
        rm.detectVPNInterfaceOverrideForTests = { (interface != nil, interface, interface == nil ? nil : .wireGuard) }
    }

    // MARK: - VPN Only's gateway

    private func gateway(_ chosen: String?, via interface: String?, _ next: String?, local: String? = "192.0.2.1") -> String? {
        RouteManager.vpnGateway(chosen: chosen, defaultInterface: interface, defaultGateway: next, localGateway: local)
    }

    /// A Tailscale exit node, or a tunnel the pin passed over, holds the default route.
    func testAnotherTunnelsDefaultRouteIsNotTheVPNGateway() {
        XCTAssertEqual(gateway("utun99", via: "utun4", nil), "iface:utun99")
        XCTAssertEqual(gateway("utun99", via: "utun4", "10.8.0.1"), "iface:utun99")
    }

    /// Two networks with different routers, or the local router not read: the physical default's
    /// gateway is a router, not the VPN.
    func testAPhysicalDefaultRouteIsNotTheVPNGateway() {
        XCTAssertEqual(gateway("utun99", via: "en0", "198.51.100.1"), "iface:utun99")
        XCTAssertEqual(gateway("utun99", via: "en0", "192.0.2.1", local: nil), "iface:utun99")
    }

    /// Unchanged: one VPN with the default route, with and without a next-hop address, a lookup
    /// from before the VPN, and one that failed.
    func testTheChosenTunnelsOwnGateway() {
        XCTAssertEqual(gateway("utun99", via: "utun99", "10.20.0.1"), "10.20.0.1")
        XCTAssertEqual(gateway("utun99", via: "utun99", nil), "iface:utun99")
        XCTAssertEqual(gateway("utun99", via: "en0", "192.0.2.1"), "iface:utun99")
        XCTAssertEqual(gateway("utun99", via: nil, nil), "iface:utun99")
    }

    func testNoVPNHasNoGateway() {
        XCTAssertNil(gateway(nil, via: "utun4", nil))
        XCTAssertNil(gateway(nil, via: "en0", "198.51.100.1"))
    }

    /// Another tunnel's gateway carries none of the listed sites, but nothing may cover it either.
    func testAnotherTunnelsGatewayStaysProtected() async {
        rm.vpnGateway = "iface:utun99"
        rm.defaultRouteGateway = "10.8.0.1"
        XCTAssertEqual(rm.protectedVPNGateways, ["10.8.0.1"])
        let result = await rm.addRoutesBatchTracked(routes: [("10.8.0.1", router, false), (a, router, false)])
        XCTAssertEqual(result.failedDestinations, ["10.8.0.1"])
        XCTAssertEqual(kernel.installed, [a])

        // One entry at a time goes through another add.
        rm.isVPNConnected = true
        rm.localGateway = router
        routerReads([router])
        kernel.dns["one.example.com"] = ["10.8.0.1", "198.51.100.30"]
        rm.addDomain("one.example.com")
        try? await waitUntil(5) { kernel.installed.contains("198.51.100.30") && !rm.isApplyingRoutes }
        XCTAssertEqual(kernel.installed, [a, "198.51.100.30"], trail)
        XCTAssertFalse(rm.activeRoutes.contains { $0.destination == "10.8.0.1" })
        rm.vpnGateway = nil
        XCTAssertEqual(rm.protectedVPNGateways, [], "a gone VPN's gateway is still protected")
    }

    // MARK: - The router could not be read

    /// A connect whose apply could not run for want of the router.
    private func connectWithNoRouter(installed: Set<String> = []) async throws {
        routerReads([nil])
        vpn("utun99")
        await rm.checkVPNStatus()
        try await waitUntil(5) { rm.missedApply != nil }
        XCTAssertEqual(rm.missedApply?.automatic, true, "the apply was lost: " + trail)
        XCTAssertEqual(kernel.installed, installed)
    }

    /// The next status pass reads the router; then time for an apply that must not come.
    private func passThatReadsTheRouter(andWait wait: Bool = false) async throws {
        routerReads([router])
        await rm.checkVPNStatus()
        if wait { try await Task.sleep(nanoseconds: 700_000_000) }
    }

    private func routesAreIn() async throws {
        try await waitUntil(5) { kernel.installed.contains(a) && !rm.isLoading }
        XCTAssertEqual(kernel.gateways[a], router, trail)
        XCTAssertNil(rm.missedApply)
        XCTAssertFalse(rm.isLoading)
    }

    func testAConnectThatCannotReadTheRouterAppliesOnceItCan() async throws {
        try await connectWithNoRouter()
        try await passThatReadsTheRouter()
        try await routesAreIn()
    }

    /// The launch, Refresh and a config change.
    func testALaunchThatCannotReadTheRouterAppliesOnceItCan() async throws {
        routerReads([nil])
        vpn("utun99")
        await rm.detectAndApplyRoutesAsync()
        XCTAssertEqual(rm.missedApply?.automatic, false, "the apply was lost: " + trail)
        XCTAssertFalse(rm.isLoading)
        try await passThatReadsTheRouter()
        try await routesAreIn()
    }

    /// The network is known only once its router is: its profile goes in, not the last one's.
    func testTheMissedApplyUsesThisNetworksProfile() async throws {
        let office = NetworkIdentity(gateway: router, routerMAC: "a4:91:b1:0a:0b:0c", kind: .wifi)
        let home = NetworkIdentity(gateway: "192.0.2.254", routerMAC: "3c:84:6a:01:02:03", kind: .wifi)
        let other = "198.51.100.99"
        var c = NetworkProfiles.creatingProfile(named: "Office", for: office, in: rm.config)
        let officeID = c.activeProfileId
        c = NetworkProfiles.creatingProfile(named: "Home", for: home, in: c)
        c.domains = [DomainEntry(domain: "home.example.com")]
        rm.config = c
        rm.setDNSDiskCacheForTests(["listed.example.com": [a], "home.example.com": [other]])
        kernel.dns["home.example.com"] = [other]
        DNSResolver.resolveOverrideForTests = { [a] host in host == "home.example.com" ? [other] : [a] }
        var added: Set<String> = []
        rm.addRoutesBatchOverrideForTests = { [unowned self] routes in
            added.formUnion(routes.map(\.destination))
            return self.kernel.add(routes)
        }
        rm.detectNetworkIdentityOverrideForTests = { [unowned self] in self.rm.localGateway == nil ? nil : office }
        try await connectWithNoRouter()
        try await passThatReadsTheRouter()
        try await routesAreIn()
        XCTAssertEqual(rm.config.activeProfileId, officeID)
        XCTAssertEqual(added, [a], "the other network's list went in: " + trail)
    }

    /// Another operation holds the routes when the router is read: the apply waits for a later pass.
    func testABusyPassKeepsTheMissedApply() async throws {
        try await connectWithNoRouter()
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        try await passThatReadsTheRouter(andWait: true)
        XCTAssertNotNil(rm.missedApply, "the apply was lost: " + trail)
        rm.releaseRouteOperationForTests()
        await rm.checkVPNStatus()
        try await routesAreIn()
    }

    /// VPN Only's catch-alls are in, the mode goes to Bypass and the router is unread: they go
    /// with the missed apply, not after the grace a reconnect gives rotated addresses. A
    /// post-connect apply that runs in between, router read or not, keeps to that.
    func testAModeChangeThatMissedTheRouterStillRemovesTheCatchAlls() async throws {
        for catchAll in RouteCompiler.catchAllDestinations {
            _ = kernel.add(catchAll, gateway: router)
            rm.activeRoutes.append(.init(destination: catchAll, gateway: router, source: "bypass-all", timestamp: Date()))
        }
        try await connectWithNoRouter(installed: Set(RouteCompiler.catchAllDestinations))
        await rm.detectAndApplyRoutesAsync()
        XCTAssertEqual(rm.missedApply?.automatic, false)
        await rm.checkVPNStatus()   // still unread
        XCTAssertEqual(rm.missedApply?.automatic, false)
        try await passThatReadsTheRouter()
        try await routesAreIn()
        XCTAssertEqual(kernel.installed, [a], trail)
    }

    /// The user's request is noted while a connect's settle wait runs, and that apply then misses
    /// the router too: the request keeps its say.
    func testALaterAutomaticMissDoesNotReplaceTheUsersRequest() async throws {
        rm.settleDelayOverrideForTests = 1
        routerReads([nil])
        vpn("utun99")
        await rm.checkVPNStatus()
        XCTAssertNil(rm.missedApply, "the settle wait was already over: " + trail)
        await rm.detectAndApplyRoutesAsync()
        XCTAssertEqual(rm.missedApply?.automatic, false)
        try await waitUntil(5) { rm.pendingReconnectApply == nil }
        XCTAssertNil(rm.pendingReconnectApply, "the settled apply never ran: " + trail)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(rm.missedApply?.automatic, false)
        rm.config.autoApplyOnVPN = false   // cancels an automatic apply only
        try await passThatReadsTheRouter()
        try await routesAreIn()
    }

    /// A mode switch takes the routes out first, so its own apply missing the router leaves none.
    func testAModeSwitchThatMissesTheRouterAppliesOnceItCan() async throws {
        rm.config.routingMode = .vpnOnly
        rm.isVPNConnected = true
        rm.vpnInterface = "utun99"
        routerReads([nil])
        vpn("utun99")
        rm.setRoutingMode(.bypass)
        try await waitUntil(5) { rm.missedApply != nil }
        XCTAssertEqual(rm.missedApply?.automatic, false, "the apply was lost: " + trail)
        try await waitUntil(5) { !rm.isApplyingRoutes }
        try await passThatReadsTheRouter()
        try await routesAreIn()
    }

    /// Remove All Routes after the pass scheduled the apply, before it runs.
    func testRemoveAllRoutesStopsAScheduledMissedApply() async throws {
        try await connectWithNoRouter()
        routerReads([router])
        await rm.checkVPNStatus()
        await rm.removeAllRoutes(releasingBlocklist: true)
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertTrue(kernel.installed.isEmpty, trail)
    }

    /// Quiet at first, told once later, and from then on VPN Only's blocks stop waiting.
    func testARouterThatStaysUnreadIsReportedOnce() async throws {
        try await connectWithNoRouter()
        await rm.checkVPNStatus()
        XCTAssertEqual(rm.missedApply?.reported, false, "told too soon")
        rm.setMissedApplyForTests(.init(automatic: true, since: Date().addingTimeInterval(-60)))
        await rm.checkVPNStatus()
        await rm.checkVPNStatus()
        XCTAssertEqual(rm.missedApply?.reported, true)
        let told = rm.recentLogs.filter { $0.timestamp >= startedAt && $0.message.contains("still not detected") }
        XCTAssertEqual(told.count, 1, trail)
        try await passThatReadsTheRouter()
        try await routesAreIn()
    }

    /// A Refresh that finds another operation at work applies nothing, so it settles nothing.
    func testARefreshThatFindsTheGateTakenKeepsTheMissedApply() async throws {
        try await connectWithNoRouter()
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        routerReads([router])
        await rm.detectAndApplyRoutesAsync()
        await rm.waitForBackgroundRefreshForTests()
        XCTAssertTrue(kernel.installed.isEmpty, trail)
        XCTAssertNotNil(rm.missedApply, "the apply was lost: " + trail)
        rm.releaseRouteOperationForTests()
        await rm.checkVPNStatus()
        try await routesAreIn()
    }

    /// Deleting the profile in use is the user's request, whatever auto-apply says later.
    func testAProfileDeletedWhileWaitingIsAppliedWithAutoApplyOff() async throws {
        let home = NetworkIdentity(gateway: "192.0.2.254", routerMAC: "3c:84:6a:01:02:03", kind: .wifi)
        var c = NetworkProfiles.creatingProfile(named: "Home", for: home, in: rm.config)
        c.domains = [DomainEntry(domain: "home.example.com")]
        rm.config = c
        rm.detectNetworkIdentityOverrideForTests = { nil }
        try await connectWithNoRouter()
        rm.deleteProfile(try XCTUnwrap(c.activeProfileId))
        XCTAssertEqual(rm.missedApply?.automatic, false)
        rm.config.autoApplyOnVPN = false
        try await passThatReadsTheRouter()
        try await routesAreIn()
    }

    // The ways out: each leaves nothing to apply.

    /// The mode switch is already on its way when the user removes every route.
    func testRemoveAllRoutesStopsAModeSwitchOnItsWay() async throws {
        for reading in [nil, router] {
            rm.config.routingMode = .vpnOnly
            rm.isVPNConnected = true
            rm.vpnInterface = "utun99"
            rm.localGateway = reading
            routerReads([reading])
            vpn("utun99")
            rm.setRoutingMode(.bypass)
            await rm.removeAllRoutes(releasingBlocklist: true)
            try await waitUntil(5) { !rm.isApplyingRoutes }
            XCTAssertFalse(rm.isApplyingRoutes)
            XCTAssertNil(rm.missedApply, "Remove All Routes was undone later: " + trail)
            XCTAssertTrue(kernel.installed.isEmpty, "Remove All Routes was undone: " + trail)
        }
    }

    func testADropForgetsTheMissedApply() async throws {
        try await connectWithNoRouter()
        vpn(nil)
        await rm.checkVPNStatus()
        XCTAssertNil(rm.missedApply)
        XCTAssertTrue(kernel.installed.isEmpty, trail)
    }

    func testRemoveAllRoutesForgetsTheMissedApply() async throws {
        try await connectWithNoRouter()
        await rm.removeAllRoutes(releasingBlocklist: true)
        XCTAssertNil(rm.missedApply)
        try await passThatReadsTheRouter(andWait: true)
        XCTAssertTrue(kernel.installed.isEmpty, "Remove All Routes was undone: " + trail)
    }

    func testAutoApplyTurnedOffForgetsTheMissedApply() async throws {
        try await connectWithNoRouter()
        rm.config.autoApplyOnVPN = false
        try await passThatReadsTheRouter(andWait: true)
        XCTAssertNil(rm.missedApply)
        XCTAssertTrue(kernel.installed.isEmpty, trail)
    }

    func testARefreshRunsTheMissedApplyItself() async throws {
        try await connectWithNoRouter()
        routerReads([router])
        await rm.detectAndApplyRoutesAsync()
        try await routesAreIn()
    }

    // MARK: - A reconnect right after the teardown

    func testAQuickReconnectInVPNOnlyPutsTheRoutesBack() async throws {
        rm.config.routingMode = .vpnOnly
        routerReads([router])
        vpn("utun99")
        await rm.checkVPNStatus()
        try await waitUntil(5) { kernel.installed.contains(a) && !rm.isLoading }
        XCTAssertEqual(kernel.gateways[a], "iface:utun99", trail)
        await rm.waitForBackgroundRefreshForTests()

        vpn(nil)
        await rm.checkVPNStatus()
        XCTAssertTrue(kernel.installed.isEmpty, "the drop did not tear down: " + trail)

        vpn("utun99")
        await rm.checkVPNStatus()
        try await waitUntil(5) { kernel.installed.contains(a) && !rm.isLoading }
        XCTAssertEqual(kernel.gateways[a], "iface:utun99", "skipped as a duplicate: " + trail)
    }

    /// The skip still does its job when the last update was an apply.
    func testAConnectRightAfterAnApplyIsStillSkipped() async throws {
        routerReads([router])
        rm.lastUpdate = Date()
        vpn("utun99")
        await rm.checkVPNStatus()
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertTrue(kernel.installed.isEmpty, trail)
        XCTAssertTrue(trail.contains("Skipping duplicate route application"), trail)
    }
}
