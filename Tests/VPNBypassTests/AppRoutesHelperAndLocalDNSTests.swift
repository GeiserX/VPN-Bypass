// AppRoutesHelperAndLocalDNSTests.swift
// The helper's per-app route decisions and the loopback resolver path for wildcards (#297).
// Addresses are documentation ranges; nothing here touches the network or the routing table.

import XCTest
@testable import VPNBypassCore

final class AppRouteKernelDecisionTests: XCTestCase {
    private func route(flags: Int32, gateway: String?, prefix: Int? = nil) -> RouteKernel.KernelRoute {
        let address = RouteKernel.ipv4ToUInt32("203.0.113.10")!
        let gw = gateway.flatMap { RouteKernel.ipv4ToUInt32($0) }
        return RouteKernel.KernelRoute(destination: address, prefix: prefix, gatewayAddress: gw,
                                       gatewayInterfaceIndex: nil, flags: flags)
    }

    func testAppRouteStepIsConservative() {
        XCTAssertEqual(RouteKernel.appRouteInstallStep(current: nil, gateway: "192.168.1.1"), .add)
        let ours = route(flags: RTF_UP | RTF_HOST | RTF_PROTO1, gateway: "192.168.1.1")
        XCTAssertEqual(RouteKernel.appRouteInstallStep(current: ours, gateway: "192.168.1.1"), .alreadyInPlace)
        XCTAssertEqual(RouteKernel.appRouteInstallStep(current: ours, gateway: "192.168.1.2"), .refuse)
        let other = route(flags: RTF_UP | RTF_HOST, gateway: "192.168.1.1")
        XCTAssertEqual(RouteKernel.appRouteInstallStep(current: other, gateway: "192.168.1.1"), .refuse)
    }

    /// The guarded delete counts as a kernel write only when the helper would delete something:
    /// our host route, not a block, through the call's gateway. An unreadable table counts.
    func testAGuardedDeleteIsStampedOnlyWhenTheHelperWouldWrite() {
        let ip = "203.0.113.10"
        let ours = route(flags: RTF_UP | RTF_HOST | RTF_PROTO1, gateway: "192.168.1.1")
        XCTAssertTrue(RouteManager.anyOurHostRoute(at: [ip], gateway: "192.168.1.1", in: [ours]))
        XCTAssertFalse(RouteManager.anyOurHostRoute(at: [ip], gateway: "192.168.1.2", in: [ours]),
                       "a delete the helper refuses for another gateway was counted")
        let block = route(flags: RTF_UP | RTF_HOST | RTF_PROTO1 | RTF_REJECT, gateway: "192.168.1.1")
        XCTAssertFalse(RouteManager.anyOurHostRoute(at: [ip], gateway: "192.168.1.1", in: [block]),
                       "a block the helper keeps was counted")
        let other = route(flags: RTF_UP | RTF_HOST, gateway: "192.168.1.1")
        XCTAssertFalse(RouteManager.anyOurHostRoute(at: [ip], gateway: "192.168.1.1", in: [other]))
        XCTAssertFalse(RouteManager.anyOurHostRoute(at: ["203.0.113.11"], gateway: "192.168.1.1", in: [ours]))
        XCTAssertTrue(RouteManager.anyOurHostRoute(at: [ip], gateway: "192.168.1.1", in: nil))
    }

    /// The stamp goes back only when no address of the request was written: a kept one must be
    /// unwritten, and a removed one must have had no route of ours before the call (one moved onto
    /// the gateway since may have been deleted).
    func testAGuardedDeleteConfirmsNoWriteOnlyForTheWholeRequest() {
        let reply = AppRoutesRemoveReply(removed: ["203.0.113.2"], kept: ["203.0.113.1"], unwritten: ["203.0.113.1"])
        let ips = ["203.0.113.1", "203.0.113.2"]
        XCTAssertTrue(RouteManager.confirmsNoWrite(reply, ips: ips, oursBefore: ["203.0.113.1"]),
                      "an absent address reported removed was counted as a write")
        XCTAssertFalse(RouteManager.confirmsNoWrite(reply, ips: ips, oursBefore: ["203.0.113.1", "203.0.113.2"]),
                       "a route of ours reported removed (moved onto the gateway, then deleted) was taken as no write")
        let failed = AppRoutesRemoveReply(removed: [], kept: ["203.0.113.1"], unwritten: [])
        XCTAssertFalse(RouteManager.confirmsNoWrite(failed, ips: ["203.0.113.1"], oursBefore: ["203.0.113.1"]),
                       "a failed delete, which was written, was taken as no write")
    }

    func testBlocksAndNetworksCannotBeRemovedAsAppRoutes() {
        let block = route(flags: RTF_UP | RTF_HOST | RTF_PROTO1 | RTF_REJECT, gateway: "127.0.0.1")
        XCTAssertFalse(RouteKernel.appRouteMayGo(current: block, gateway: "127.0.0.1"))
        let network = route(flags: RTF_UP | RTF_PROTO1, gateway: "192.168.1.1", prefix: 24)
        XCTAssertFalse(RouteKernel.appRouteMayGo(current: network, gateway: "192.168.1.1"))
    }
}

final class LocalDNSUpstreamTests: XCTestCase {
    func testLocalSpecRoundTripsAndRejectsTunnelAndPublicMix() {
        let local = WildcardSpec(suffix: "example.com", gateway: "192.168.1.1", upstream: ["127.0.0.54"], interface: "en0", localUpstream: true)
        XCTAssertEqual(WildcardSpec(dictionary: local.dictionary), local)
        var mixed = local.dictionary
        mixed["upstream"] = "127.0.0.54,1.1.1.1"
        XCTAssertNil(WildcardSpec(dictionary: mixed))
        mixed = local.dictionary
        mixed["tunnel"] = "1"
        XCTAssertNil(WildcardSpec(dictionary: mixed))
    }

    func testScopedLoopbackIsChosenAfterFallback() {
        let resolver = ScutilDNS.Resolver(domain: nil, nameservers: ["127.0.0.54"], interface: "en0", port: 53, order: 1, scoped: true)
        XCTAssertEqual(WildcardPlanner.physicalUpstream(interface: "en0", resolvers: [resolver], fallback: []).servers, ["127.0.0.54"])
        XCTAssertTrue(WildcardPlanner.physicalUpstream(interface: "en0", resolvers: [resolver], fallback: []).local)
        XCTAssertFalse(WildcardPlanner.physicalUpstream(interface: "en0", resolvers: [resolver], fallback: ["1.1.1.1"]).local)
    }

    func testLocalUpstreamGateCapsIdenticalQuestions() {
        XCTAssertTrue(LocalUpstreamGate.admit(name: "a.example", type: 1, inFlight: [:]))
        XCTAssertFalse(LocalUpstreamGate.admit(name: "a.example", type: 1, inFlight: ["a.example:1": 4]))
        XCTAssertTrue(LocalUpstreamGate.admit(name: "a.example", type: 28, inFlight: ["a.example:1": 4]))
    }

    func testLocalUpstreamGateHasASeparateGlobalCap() {
        let busy = (0..<LocalUpstreamGate.maxInFlight).reduce(into: [String: Int]()) {
            $0["q\($1).example:1"] = 1
        }
        XCTAssertFalse(LocalUpstreamGate.admit(name: "new.example", type: 1, inFlight: busy))
    }

    private let env = WildcardPlanner.Environment(
        localGateway: "192.168.10.1", physicalInterface: "en0", physicalDNS: [],
        physicalUpstream: WildcardPlanner.PhysicalUpstream(servers: ["127.0.0.54"], local: true),
        vpnGateway: "10.20.0.1", vpnInterface: "utun4", vpnDNS: ["10.20.0.53"])

    private func bypass(_ wildcard: String) -> Config {
        var c = Config()
        c.routingMode = .bypass
        c.domains = [DomainEntry(domain: wildcard)]
        return c
    }

    func testABypassWildcardAsksTheScopedLoopbackResolverUnbound() {
        let plan = WildcardPlanner.plan(bypass("*.cdn.example.com"), env: env)
        XCTAssertEqual(plan.specs, [WildcardSpec(suffix: "cdn.example.com", gateway: "192.168.10.1", upstream: ["127.0.0.54"],
                                                 interface: "en0", localUpstream: true)])
        XCTAssertEqual(plan.specs.first?.dictionary["local"], "1")
        XCTAssertTrue(plan.skipped.isEmpty)
    }

    func testAnOlderHelperSkipsTheLocalResolverAndSaysWhy() {
        var old = env
        old.localUpstreamSupported = false
        let plan = WildcardPlanner.plan(bypass("*.cdn.example.com"), env: old)
        XCTAssertTrue(plan.specs.isEmpty)
        XCTAssertEqual(plan.skipped["cdn.example.com"], "en0's only DNS server is on this Mac; the helper needs an update to ask it")
    }

    func testNoServerAtAllNamesFallbackDNS() {
        var none = env
        none.physicalUpstream = WildcardPlanner.PhysicalUpstream(servers: [], local: false)
        let plan = WildcardPlanner.plan(bypass("*.cdn.example.com"), env: none)
        XCTAssertEqual(plan.skipped["cdn.example.com"],
                       "no DNS server is known for en0, and Fallback DNS has no IPv4 server (DoH and DoT entries can't serve wildcards)")
    }

    func testOnlyTheInterfacesOwnScopedResolverCounts() {
        let unscoped = ScutilDNS.Resolver(domain: nil, nameservers: ["127.0.0.54"], interface: nil, port: 53, order: 1, scoped: false)
        let otherInterface = ScutilDNS.Resolver(domain: nil, nameservers: ["127.0.0.54"], interface: "en7", port: 53, order: 1, scoped: true)
        let forwarder = ScutilDNS.Resolver(domain: nil, nameservers: ["127.0.0.1"], interface: "en0", port: 53530, order: 1, scoped: true)
        let choice = WildcardPlanner.physicalUpstream(interface: "en0", resolvers: [unscoped, otherInterface, forwarder], fallback: [])
        XCTAssertEqual(choice, WildcardPlanner.PhysicalUpstream(servers: [], local: false))
    }

    func testALocalSpecNeverRidesATunnelOrABareBlackhole() {
        XCTAssertNil(WildcardSpec(dictionary: ["suffix": "ads.example.com", "block": "1", "local": "1"]))
        XCTAssertNil(WildcardSpec(dictionary: ["suffix": "example.com", "gateway": "192.168.1.1", "upstream": "127.0.0.0",
                                               "interface": "en0", "local": "1"]))
        let block = WildcardSpec(suffix: "ads.example.com", gateway: "192.168.1.1", upstream: ["127.0.0.54"], interface: "en0",
                                 block: true, localUpstream: true)
        XCTAssertEqual(WildcardSpec(dictionary: block.dictionary), block, "a block that carries a local upstream is fine (L3)")
    }
}
