import XCTest
@testable import VPNBypassCore

final class LaneARouteDecisionTests: XCTestCase {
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

    func testBlocksAndNetworksCannotBeRemovedAsAppRoutes() {
        let block = route(flags: RTF_UP | RTF_HOST | RTF_PROTO1 | RTF_REJECT, gateway: "127.0.0.1")
        XCTAssertFalse(RouteKernel.appRouteMayGo(current: block, gateway: "127.0.0.1"))
        let network = route(flags: RTF_UP | RTF_PROTO1, gateway: "192.168.1.1", prefix: 24)
        XCTAssertFalse(RouteKernel.appRouteMayGo(current: network, gateway: "192.168.1.1"))
    }
}

final class LaneALocalDNSRulesTests: XCTestCase {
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
}
