// TailscaleReadingTests.swift
// One detection pass must judge every address from one Tailscale reading. The mark "this is
// Tailscale's tunnel" and the check "is this a VPN address" used to ask separately, so a first
// query that failed and a second that answered made an active exit node eligible as the VPN.

import XCTest
@testable import VPNBypassCore

@MainActor
final class TailscaleReadingTests: XCTestCase {

    private var manager: RouteManager { RouteManager.shared }
    private var savedInterface: String?
    private var savedConnected = false
    private var savedPin: String?
    private var savedOwners: [String: TunnelOwner] = [:]
    /// The answer of each status query in turn; the last one repeats.
    private var answers: [[String: Any]?] = []
    private var queries = 0

    private let exitNode: [String: Any] = [
        "Self": ["TailscaleIPs": ["100.101.102.103"]],
        "ExitNodeStatus": ["Online": true],
    ]
    private let tailscaleTunnel = "utun4: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1280\n"
        + "\tinet 100.101.102.103 --> 100.101.102.103 netmask 0xffffffff\n"
    private let zscalerTunnel = "utun6: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n"
        + "\tinet 100.64.0.7 --> 100.64.0.7 netmask 0xffffffff\n"
    private let corporateTunnel = "utun9: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1400\n"
        + "\tinet 10.20.30.40 --> 10.20.30.40 netmask 0xffffffff\n"

    override func setUp() async throws {
        savedInterface = manager.vpnInterface
        savedConnected = manager.isVPNConnected
        savedPin = manager.config.pinnedVPNInterface
        savedOwners = manager.tunnelOwnersByInterface
        manager.vpnInterface = nil
        manager.isVPNConnected = false
        manager.config.pinnedVPNInterface = nil
        manager.setTunnelOwnersForTests([:])
        queries = 0
    }

    override func tearDown() async throws {
        manager.runProcessOverrideForTests = nil
        manager.tailscaleStatusOverrideForTests = nil
        manager.vpnInterface = savedInterface
        manager.isVPNConnected = savedConnected
        manager.config.pinnedVPNInterface = savedPin
        manager.setTunnelOwnersForTests(savedOwners, current: false)
    }

    private func arrange(ifconfig: String, status: [[String: Any]?], tailscaleRunning: Bool = true) {
        answers = status
        manager.runProcessOverrideForTests = { path, _ in
            switch path {
            case "/sbin/ifconfig": return (ifconfig, 0)
            case "/bin/ps": return (tailscaleRunning ? "/sbin/launchd\ntailscaled\n" : "/sbin/launchd\n", 0)
            default: return nil
            }
        }
        manager.tailscaleStatusOverrideForTests = { [weak self] in
            guard let self else { return nil }
            defer { self.queries += 1 }
            return self.answers[min(self.queries, self.answers.count - 1)]
        }
    }

    // MARK: - Choosing the VPN

    /// The bug: the first query fails and the next ones answer.
    func testAnExitNodeIsNotTheVPNWhenOnlyTheFirstQueryFails() async {
        arrange(ifconfig: tailscaleTunnel, status: [nil, exitNode])
        let found = await manager.detectVPNViaIfconfig(runningClients: [])
        XCTAssertNil(found.interface)
        XCTAssertFalse(found.connected)
    }

    func testTheCorporateTunnelWinsWhenOnlyTheFirstQueryFails() async {
        arrange(ifconfig: tailscaleTunnel + corporateTunnel, status: [nil, exitNode])
        manager.vpnInterface = "utun4"   // the strongest pull toward the wrong one: hysteresis
        let found = await manager.detectVPNViaIfconfig(runningClients: [])
        XCTAssertEqual(found.interface, "utun9")
    }

    func testAnExitNodeIsNotTheVPNWhateverTheQueriesAnswer() async {
        for status in [[exitNode], [nil], [exitNode, nil], [nil, nil, exitNode]] as [[[String: Any]?]] {
            queries = 0
            arrange(ifconfig: tailscaleTunnel, status: status)
            let found = await manager.detectVPNViaIfconfig(runningClients: [])
            XCTAssertNil(found.interface, "answers: \(status.map { $0 == nil ? "failed" : "answered" })")
        }
    }

    func testOnePassAsksTailscaleOnce() async {
        arrange(ifconfig: tailscaleTunnel + zscalerTunnel + corporateTunnel, status: [exitNode])
        _ = await manager.detectVPNViaIfconfig(runningClients: [])
        XCTAssertEqual(queries, 1)
    }

    /// Unchanged: another VPN in the shared range is chosen once Tailscale denies the address,
    /// or when no Tailscale runs here (#18, #99), and declined while nobody can tell (#61).
    func testAnotherVPNInTheSharedRange() async {
        arrange(ifconfig: tailscaleTunnel + zscalerTunnel, status: [exitNode])
        var found = await manager.detectVPNViaIfconfig(runningClients: [])
        XCTAssertEqual(found.interface, "utun6")

        arrange(ifconfig: zscalerTunnel, status: [nil], tailscaleRunning: false)
        found = await manager.detectVPNViaIfconfig(runningClients: [])
        XCTAssertEqual(found.interface, "utun6")

        arrange(ifconfig: zscalerTunnel, status: [nil])
        found = await manager.detectVPNViaIfconfig(runningClients: [])
        XCTAssertNil(found.interface)
    }

    /// An unread status says nothing about a tunnel outside the shared range.
    func testACorporateAddressNeedsNoTailscaleAnswer() async {
        arrange(ifconfig: corporateTunnel, status: [nil])
        let found = await manager.detectVPNViaIfconfig(runningClients: [])
        XCTAssertEqual(found.interface, "utun9")
    }

    // MARK: - Listing the tunnels a route can use

    private func owner(_ interface: String, _ name: String) -> TunnelOwner {
        TunnelOwner(interface: interface, pid: 543, processName: name, executablePath: "/x/\(name)")
    }

    /// Unflagged, Tailscale's tunnel is offered as a VPN and remembered in the config.
    func testAnUnreadStatusStillFlagsTheTunnelTailscaleOwns() async {
        arrange(ifconfig: tailscaleTunnel + zscalerTunnel, status: [nil])
        manager.setTunnelOwnersForTests(["utun4": owner("utun4", "io.tailscale.ipn.macsys.network"),
                                         "utun6": owner("utun6", "ZscalerTunnel")])
        let links = await manager.listVPNLinks()
        XCTAssertEqual(links.map(\.interface), ["utun4", "utun6"])
        XCTAssertEqual(links.map(\.isTailscale), [true, false])
    }

    /// With no owner known, a doubt does not take away a tunnel the user's own rule names.
    func testAnUnreadStatusWithNoOwnerKeepsTheTunnelForItsRule() async {
        arrange(ifconfig: zscalerTunnel, status: [nil])
        let links = await manager.listVPNLinks()
        XCTAssertEqual(links.map(\.isTailscale), [false])
        let route = Route(name: "Work", egress: .vpnDefault,
                          vpnSelector: VPNSelector(kind: .interface, interfaceName: "utun6"))
        XCTAssertEqual(manager.ifaceGateway(for: route, links: links), "iface:utun6")
    }

    /// Zscaler got the number Tailscale's tunnel had, and the helper could not be asked since.
    func testAnOwnerFromAnOlderSweepRulesNothingOut() async {
        arrange(ifconfig: zscalerTunnel, status: [nil])
        manager.setTunnelOwnersForTests(["utun6": owner("utun6", "tailscaled")], current: false)
        let links = await manager.listVPNLinks()
        XCTAssertEqual(links.map(\.isTailscale), [false])
    }

    /// An owner entry left from a tunnel that is gone never flags an address Tailscale cannot have.
    func testAStaleOwnerNeverFlagsACorporateAddress() async {
        arrange(ifconfig: corporateTunnel, status: [nil])
        manager.setTunnelOwnersForTests(["utun9": owner("utun9", "tailscaled")])
        let links = await manager.listVPNLinks()
        XCTAssertEqual(links.map(\.isTailscale), [false])
    }

    /// utun numbers are reused, so an old owner entry never overrules a status that answered.
    func testAStatusThatAnsweredOutranksTheOwner() async {
        arrange(ifconfig: zscalerTunnel, status: [exitNode])
        manager.setTunnelOwnersForTests(["utun6": owner("utun6", "tailscaled")])
        let links = await manager.listVPNLinks()
        XCTAssertEqual(links.map(\.isTailscale), [false])
    }
}
