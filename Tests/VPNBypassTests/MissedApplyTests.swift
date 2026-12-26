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
                        vpnGateway: String?, loading: Bool, helper: HelperState, update: Date?, refresh: Date?)!
    private var kernel: FakeKernel!
    private var startedAt = Date()
    private let a = "198.51.100.20"
    private let router = "192.0.2.1"

    override func setUp() async throws {
        saved = (rm.config, rm.isVPNConnected, rm.vpnInterface, rm.localGateway, rm.vpnGateway, rm.isLoading,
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
        rm.isVPNConnected = false
        rm.vpnInterface = nil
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
        await rm.waitForBackgroundRefreshForTests()
        DNSResolver.resolveOverrideForTests = nil
        rm.settleDelayOverrideForTests = nil
        rm.detectVPNInterfaceOverrideForTests = nil
        rm.detectLocalGatewayOverrideForTests = nil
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
    private func router(answers: [String?]) {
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
        XCTAssertEqual(gateway("utun9", via: "utun4", nil), "iface:utun9")
        XCTAssertEqual(gateway("utun9", via: "utun4", "10.8.0.1"), "iface:utun9")
    }

    /// Two networks with different routers, or the local router not read: the physical default's
    /// gateway is a router, not the VPN.
    func testAPhysicalDefaultRouteIsNotTheVPNGateway() {
        XCTAssertEqual(gateway("utun9", via: "en0", "198.51.100.1"), "iface:utun9")
        XCTAssertEqual(gateway("utun9", via: "en0", "192.0.2.1", local: nil), "iface:utun9")
    }

    /// Unchanged: one VPN with the default route, with and without a next-hop address, a lookup
    /// from before the VPN, and one that failed.
    func testTheChosenTunnelsOwnGateway() {
        XCTAssertEqual(gateway("utun9", via: "utun9", "10.20.0.1"), "10.20.0.1")
        XCTAssertEqual(gateway("utun9", via: "utun9", nil), "iface:utun9")
        XCTAssertEqual(gateway("utun9", via: "en0", "192.0.2.1"), "iface:utun9")
        XCTAssertEqual(gateway("utun9", via: nil, nil), "iface:utun9")
    }

    func testNoVPNHasNoGateway() {
        XCTAssertNil(gateway(nil, via: "utun4", nil))
        XCTAssertNil(gateway(nil, via: "en0", "198.51.100.1"))
    }

    // MARK: - The router could not be read

    func testAConnectThatCannotReadTheRouterAppliesOnceItCan() async throws {
        router(answers: [nil])
        vpn("utun9")
        await rm.checkVPNStatus()
        try await waitUntil(5) { rm.pendingReroute }
        XCTAssertTrue(rm.pendingReroute, "the apply was lost: " + trail)
        XCTAssertTrue(kernel.installed.isEmpty)

        router(answers: [router])
        try await waitUntil(8) { kernel.installed.contains(a) }
        XCTAssertEqual(kernel.gateways[a], router, trail)
        XCTAssertFalse(rm.pendingReroute)
        XCTAssertFalse(rm.isLoading)
    }

    func testALaunchThatCannotReadTheRouterAppliesOnceItCan() async throws {
        router(answers: [nil, router])
        vpn("utun9")
        await rm.detectAndApplyRoutesAsync()
        XCTAssertFalse(rm.isLoading)
        try await waitUntil(8) { kernel.installed.contains(a) }
        XCTAssertEqual(kernel.gateways[a], router, trail)
        XCTAssertFalse(rm.pendingReroute)
    }

    /// The way out of the wait: the VPN drops before the router is read.
    func testADropWhileWaitingForTheRouterAppliesNothing() async throws {
        router(answers: [nil])
        vpn("utun9")
        await rm.checkVPNStatus()
        try await waitUntil(5) { rm.pendingReroute }
        vpn(nil)
        await rm.checkVPNStatus()
        XCTAssertFalse(rm.pendingReroute)
        router(answers: [router])
        try await Task.sleep(nanoseconds: 3_000_000_000)
        XCTAssertTrue(kernel.installed.isEmpty, trail)
    }

    // MARK: - A reconnect right after the teardown

    func testAQuickReconnectInVPNOnlyPutsTheRoutesBack() async throws {
        rm.config.routingMode = .vpnOnly
        router(answers: [router])
        vpn("utun9")
        await rm.checkVPNStatus()
        try await waitUntil(5) { kernel.installed.contains(a) && !rm.isLoading }
        XCTAssertEqual(kernel.gateways[a], "iface:utun9", trail)
        await rm.waitForBackgroundRefreshForTests()

        vpn(nil)
        await rm.checkVPNStatus()
        XCTAssertTrue(kernel.installed.isEmpty, "the drop did not tear down: " + trail)

        vpn("utun9")
        await rm.checkVPNStatus()
        try await waitUntil(5) { kernel.installed.contains(a) }
        XCTAssertEqual(kernel.gateways[a], "iface:utun9", "skipped as a duplicate: " + trail)
    }

    /// The skip still does its job when the last update was an apply.
    func testAConnectRightAfterAnApplyIsStillSkipped() async throws {
        router(answers: [router])
        rm.lastUpdate = Date()
        vpn("utun9")
        await rm.checkVPNStatus()
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertTrue(kernel.installed.isEmpty, trail)
        XCTAssertTrue(trail.contains("Skipping duplicate route application"), trail)
    }
}
