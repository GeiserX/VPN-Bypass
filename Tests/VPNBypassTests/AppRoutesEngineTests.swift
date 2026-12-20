// AppRoutesEngineTests.swift
// The Routes method of per-app routing (issue #297, design B, C, E and L): what it learns, what
// its guard refuses, how routes expire, every teardown, the race with a teardown in the middle of
// an add, adoption and cleanup of the last run's routes, and the state machine. Driven by hand
// through the engine's seams, with a fake helper that keeps its own routing table.

import Darwin
import XCTest
@testable import VPNBypassCore
import VPNBypassPolicy

/// A helper with an in-memory table: our host routes (address -> gateway) and other programs'
/// host routes, judged as `RouteKernel.appRouteInstallStep` does.
@MainActor
final class FakeAppRoutesHelper: AppRoutesHelper {
    var supportsAppRoutes = true
    var isReadyForAppRoutes = true
    var ours: [String: String] = [:]
    var others: [String: String] = [:]
    var adds: [[String]] = []
    var removes: [(ips: [String], gateway: String)] = []
    var answerAdds = true
    var answerRemoves = true
    /// Our routes whose delete fails: kept, and still ours in the table.
    var stuck: Set<String> = []
    /// Kept on the first delete only, still ours (a wildcard's record that waits for a drain).
    var keepOnce: Set<String> = []
    /// Runs inside the add, before the answer (a teardown racing the call).
    var duringAdd: (@MainActor () async -> Void)?
    /// Runs inside the remove, before the answer (a learning tick racing the delete).
    var duringRemove: (@MainActor () async -> Void)?

    func addAppRoutes(_ ips: [String], gateway: String, guard g: WildcardSafetyGuard) async -> AppRoutesInstallReply? {
        adds.append(ips)
        var installed: [String] = []
        var refused: [String: String] = [:]
        for ip in ips {
            if let r = g.refusal(for: ip) {
                refused[ip] = r.rawValue
            } else if others[ip] != nil {
                refused[ip] = "routedOtherwise"
            } else if let gw = ours[ip] {
                if gw == gateway { installed.append(ip) } else { refused[ip] = "routedOtherwise" }
            } else {
                ours[ip] = gateway
                installed.append(ip)
            }
        }
        if let duringAdd { await duringAdd() }
        return answerAdds ? AppRoutesInstallReply(installed: installed, refused: refused) : nil
    }

    func removeAppRoutes(_ ips: [String], gateway: String) async -> AppRoutesRemoveReply? {
        removes.append((ips, gateway))
        if let duringRemove { self.duringRemove = nil; await duringRemove() }
        guard answerRemoves else { return nil }
        var removed: [String] = []
        var kept: [String] = []
        var unwritten: [String] = []
        for ip in ips {
            if keepOnce.remove(ip) != nil {
                kept.append(ip)
                unwritten.append(ip)
                continue
            }
            if others[ip] != nil || (ours[ip] != nil && ours[ip] != gateway) {
                kept.append(ip)
                unwritten.append(ip)
            } else if stuck.contains(ip) {
                // A failed delete: written, then kept.
                kept.append(ip)
            } else {
                ours[ip] = nil
                removed.append(ip)
            }
        }
        return AppRoutesRemoveReply(removed: removed, kept: kept, unwritten: unwritten)
    }

    var removedIPs: [String] { removes.flatMap(\.ips) }

    var table: [RouteKernel.KernelRoute] {
        ours.map { ip, gw in
            RouteKernel.KernelRoute(destination: WildcardIPv4.parse(ip)!, prefix: nil, gatewayAddress: WildcardIPv4.parse(gw),
                                    gatewayInterfaceIndex: nil, flags: Int32(RTF_UP | RTF_STATIC | RTF_HOST | RTF_GATEWAY | RTF_PROTO1))
        } + others.map { ip, gw in
            RouteKernel.KernelRoute(destination: WildcardIPv4.parse(ip)!, prefix: nil, gatewayAddress: WildcardIPv4.parse(gw),
                                    gatewayInterfaceIndex: nil, flags: Int32(RTF_UP | RTF_STATIC | RTF_HOST | RTF_GATEWAY))
        }
    }
}

@MainActor
final class AppRoutesEngineTests: XCTestCase {
    private let rm = RouteManager.shared
    private var saved: (config: Config, routes: [RouteManager.ActiveRoute], vpn: Bool, gw: String?, vpnGW: String?,
                        kill: VPNKillSwitch?, pending: Set<String>, pendingApp: [String: String])!
    private var helper: FakeAppRoutesHelper!
    private var engine: AppRoutesEngine!
    private var ledgerURL: URL!

    private var processes: [AppSocketSweep.ProcessRow] = []
    private var connections: [AppSocketSweep.Connection] = []
    private var identities: [String: AppProcessIdentities.Identity] = [:]
    private var peers: Set<String>? = []
    private var scutil: [ScutilDNS.Resolver] = []
    private var tunnelTeams: [String] = []
    private var clock = Date(timeIntervalSince1970: 2_000_000_000)
    private var tableReadable = true
    private var reconnecting = false
    private var netstatRuns = 0

    private let gw = "192.168.1.254"
    private let iinaID = UUID()
    private let vlcID = UUID()
    private let me: uid_t = 501
    private let iinaPath = "/Applications/IINA.app/Contents/MacOS/IINA"
    private let vlcPath = "/Applications/VLC.app/Contents/MacOS/VLC"

    override func setUp() async throws {
        saved = (rm.config, rm.activeRoutes, rm.isVPNConnected, rm.localGateway, rm.vpnGateway, rm.vpnKillSwitch,
                 rm.pendingKernelAdds, rm.pendingAppKernelAdds)
        rm.setPauseStateForTests(nil)
        var c = Config()
        c.routingMode = .bypass
        c.bypassApps = [BypassApp(id: iinaID, pattern: "com.colliderli.iina", name: "IINA"),
                        BypassApp(id: vlcID, pattern: "org.videolan.vlc", name: "VLC")]
        c.flowEngine.method = .routes
        c.flowEngine.routesEnabled = true
        c.fallbackDNS = ["1.1.1.1", "https://dns.example/dns-query"]
        rm.config = c
        rm.activeRoutes = []
        rm.isVPNConnected = true
        rm.localGateway = gw
        rm.vpnGateway = "185.10.10.10"
        rm.vpnKillSwitch = nil
        rm.pendingKernelAdds = []
        rm.pendingAppKernelAdds = [:]

        processes = [.init(pid: 100, start: 1, uid: me, path: iinaPath)]
        identities = [iinaPath: .init(signingID: "com.colliderli.iina", team: "67CQ77V27R"),
                      vlcPath: .init(signingID: "org.videolan.vlc", team: "75GAHG3SZQ")]
        connections = []
        peers = []
        scutil = [ScutilDNS.Resolver(domain: nil, nameservers: ["9.9.9.9", "10.8.0.1"], interface: "utun4")]
        tunnelTeams = []
        clock = Date(timeIntervalSince1970: 2_000_000_000)
        tableReadable = true
        reconnecting = false
        netstatRuns = 0
        ledgerURL = FileManager.default.temporaryDirectory.appendingPathComponent("app-routes-\(UUID().uuidString).json")
        helper = FakeAppRoutesHelper()
        engine = makeEngine()
    }

    override func tearDown() async throws {
        rm.config = saved.config
        rm.activeRoutes = saved.routes
        rm.isVPNConnected = saved.vpn
        rm.localGateway = saved.gw
        rm.vpnGateway = saved.vpnGW
        rm.vpnKillSwitch = saved.kill
        rm.pendingKernelAdds = saved.pending
        rm.pendingAppKernelAdds = saved.pendingApp
        rm.setPauseStateForTests(nil)
        rm.reconcileTableForTests = nil
        rm.recentAppDeletes = [:]
        if rm.isApplyingRoutes { rm.releaseRouteOperationForTests() }
        rm.addRoutesBatchOverrideForTests = nil
        rm.removeRoutesBatchOverrideForTests = nil
        try? FileManager.default.removeItem(at: ledgerURL)
    }

    private func makeEngine() -> AppRoutesEngine {
        let e = AppRoutesEngine(manager: rm, ledgerURL: ledgerURL, helper: helper)
        e.timersEnabled = false
        e.ownUID = me
        e.scan = { [unowned self] in self.processes }
        e.sockets = { [unowned self] processes, _ in
            (self.connections.filter { c in processes.contains { $0.pid == c.pid } }, [])
        }
        e.physicalAddresses = { _ in [] }
        e.identity = { [unowned self] path in self.identities[path] ?? .unreadableIdentity }
        e.openPeers = { [unowned self] in
            self.netstatRuns += 1
            return self.peers
        }
        e.reconnectPending = { [unowned self] in self.reconnecting }
        e.kernelTable = { [unowned self] in self.tableReadable ? self.helper.table : nil }
        e.now = { [unowned self] in self.clock }
        e.resolvers = { [unowned self] in self.scutil }
        e.policyInput = { [unowned self] in
            FlowPolicyCompiler.Input(config: self.rm.config, paused: self.rm.isPaused,
                                     killSwitchActive: self.rm.vpnKillSwitch != nil,
                                     physicalInterface: "en0", tunnelOwnerTeams: self.tunnelTeams)
        }
        return e
    }

    private func conn(_ ip: String, pid: pid_t = 100, state: Int32 = 4, direct: Bool = false) -> AppSocketSweep.Connection {
        .init(pid: pid, proto: .tcp(state: state), remote: ip, ipv6: false, unaddressed: false, direct: direct)
    }

    /// Applied, synced, scanned: active with the processes matched.
    private func activate() async {
        engine.routesApplied()
        await engine.syncForTests()
        await engine.scanForTests()
    }

    private func appRoutes() -> [RouteManager.ActiveRoute] {
        rm.activeRoutes.filter { AppRouteSource.isAppRoute($0.source) }
    }

    private func source(_ id: UUID) -> String { AppRouteSource.source(for: id.uuidString) }

    // MARK: - Learning

    func testAListedAppsServerIsRoutedThroughTheGuardedAdd() async {
        await activate()
        XCTAssertEqual(engine.state, .active)
        connections = [conn("151.101.1.1")]
        await engine.tickForTests()
        XCTAssertEqual(helper.adds, [["151.101.1.1"]])
        XCTAssertEqual(appRoutes().map(\.destination), ["151.101.1.1"])
        XCTAssertEqual(appRoutes().first?.gateway, gw)
        XCTAssertEqual(appRoutes().first?.source, source(iinaID))
        XCTAssertNotNil(engine.ledger.seen[iinaID.uuidString]?["151.101.1.1"])
        XCTAssertTrue(rm.pendingAppKernelAdds.isEmpty, "tracked, so no longer pending")
        XCTAssertFalse(rm.pendingKernelAdds.contains("151.101.1.1"), "never in the unguarded sweep set (L1)")
        XCTAssertEqual(engine.status.addresses, 1)
        XCTAssertEqual(engine.status.runningApps, 1)
        XCTAssertEqual(engine.status.viaVPN, 1, "the connection that taught it went through the tunnel")
        XCTAssertEqual(engine.routedCount(ruleID: iinaID.uuidString), 1)
        XCTAssertEqual(engine.entries().map(\.address), ["151.101.1.1"])
        XCTAssertNil(engine.entries().first?.expiresAt, "the idle threshold is conditional while an open peer may keep the route")

        // Seen again: no second add.
        await engine.tickForTests()
        XCTAssertEqual(helper.adds.count, 1)
    }

    /// #297 round 5: under Proxifier every socket of the app reads CLOSED; 6.7.0 saw none of them.
    func testAServerAnotherProxyCarriesIsRoutedAndCounted() async {
        await activate()
        var carried = conn("80.249.99.148", state: AppSocketSweep.tcpEstablished)
        carried.proxied = true
        var dialling = conn("80.249.99.149", state: AppSocketSweep.tcpSynSent)
        dialling.proxied = true
        connections = [carried, dialling, conn("151.101.1.1")]
        await engine.tickForTests()
        XCTAssertEqual(helper.adds.flatMap { $0 }.sorted(), ["151.101.1.1", "80.249.99.148", "80.249.99.149"])
        XCTAssertEqual(engine.status.addresses, 3)
        XCTAssertEqual(engine.status.processes, 1)
        XCTAssertEqual(engine.status.connections, 3)
        XCTAssertEqual(engine.status.proxied, 2)
        let iina = engine.status.rules?.first { $0.ruleId == iinaID.uuidString }
        XCTAssertEqual(iina?.processes, 1)
        XCTAssertEqual(iina?.connections, 3)
        XCTAssertEqual(iina?.proxied, 2)
        let vlc = engine.status.rules?.first { $0.ruleId == vlcID.uuidString }
        XCTAssertNil(vlc?.processes, "not running: no process count")
        XCTAssertNil(vlc?.connections)
    }

    /// The counts that tell an idle app from connections the reader could not see.
    func testAnIdleAppShowsItsProcessesAndNoConnections() async {
        processes.append(.init(pid: 101, start: 1, uid: me, path: iinaPath))
        await activate()
        connections = []
        await engine.tickForTests()
        XCTAssertEqual(engine.status.processes, 2)
        XCTAssertEqual(engine.status.connections, 0)
        XCTAssertEqual(engine.status.proxied, 0)
        XCTAssertEqual(engine.status.rules?.first { $0.ruleId == iinaID.uuidString }?.connections, 0)
    }

    func testTheCountsOfAnAppThatQuitAreDropped() async {
        await activate()
        connections = [conn("151.101.1.1")]
        await engine.tickForTests()
        XCTAssertEqual(engine.status.connections, 1)
        processes = []
        await engine.scanForTests()
        XCTAssertEqual(engine.status.processes, 0)
        XCTAssertEqual(engine.status.connections, 0)
        XCTAssertEqual(engine.status.viaVPN, 0, "the quit app's connections are not shown as still in the VPN")
    }

    /// A proxied dial that never connects sends the server back to the VPN, as a SYN_SENT does: the
    /// check fails towards the VPN (with a proxy rule the route did nothing for the app anyway).
    func testAProxiedDialThatNeverConnectsFailsTheDirectPath() async {
        await learnOne()
        var dialling = conn("151.101.1.1", state: AppSocketSweep.tcpSynSent, direct: true)
        dialling.proxied = true
        connections = [dialling]
        for _ in 0..<3 {
            clock = clock.addingTimeInterval(5)
            await engine.tickForTests()
        }
        clock = clock.addingTimeInterval(10)
        await engine.tickForTests()
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertEqual(engine.status.directFailed, 1)
    }

    /// A carried connection never proves the path: the kernel's own SYN_SENT beside it still fails.
    func testAProxiedConnectionDoesNotMaskARealDirectFailure() async {
        await learnOne()
        var carried = conn("151.101.1.1", state: AppSocketSweep.tcpEstablished, direct: true)
        carried.proxied = true
        connections = [carried, conn("151.101.1.1", state: 2, direct: true)]
        for _ in 0..<3 {
            clock = clock.addingTimeInterval(5)
            await engine.tickForTests()
        }
        clock = clock.addingTimeInterval(10)
        await engine.tickForTests()
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertEqual(engine.status.directFailed, 1)
    }

    /// A carried connection keeps its route in use, as an ESTABLISHED one does.
    func testAProxiedConnectionKeepsItsRouteInUse() async {
        await learnOne()
        let learnedAt = engine.ledger.seen[iinaID.uuidString]?["151.101.1.1"]
        var carried = conn("151.101.1.1", state: AppSocketSweep.tcpEstablished, direct: true)
        carried.proxied = true
        connections = [carried]
        clock = clock.addingTimeInterval(300)
        await engine.tickForTests()
        XCTAssertNotEqual(engine.ledger.seen[iinaID.uuidString]?["151.101.1.1"], learnedAt, "seen again now")
    }

    /// Counts stay only while a process the tick reads still runs.
    func testCountsGoWhenOnlyAnotherUsersProcessIsLeft() async {
        processes.append(.init(pid: 200, start: 1, uid: 502, path: iinaPath))
        await activate()
        connections = [conn("151.101.1.1")]
        await engine.tickForTests()
        XCTAssertEqual(engine.status.connections, 1)
        processes = [.init(pid: 200, start: 1, uid: 502, path: iinaPath)]
        await engine.scanForTests()
        XCTAssertEqual(engine.status.runningApps, 1, "still running, as another user")
        XCTAssertEqual(engine.status.connections, 0, "no stale count from the process that quit")
        XCTAssertEqual(engine.status.unreadable, 1)
    }

    func testClosedListenersTimeWaitIPv6AndNoAddressAreNeverRouted() async {
        await activate()
        connections = [conn("151.101.1.2", state: 6),   // FIN_WAIT_1: in use, never learned
                       .init(pid: 100, proto: .tcp(state: 4), remote: nil, ipv6: true, unaddressed: false, direct: false),
                       .init(pid: 100, proto: .tcp(state: 4), remote: nil, ipv6: false, unaddressed: true, direct: false)]
        await engine.tickForTests()
        XCTAssertTrue(helper.adds.isEmpty)
        XCTAssertEqual(engine.status.ipv6, 1)
        XCTAssertEqual(engine.status.unaddressed, 1)
    }

    func testEveryGuardRefusalKeepsTheAddressInTheVPN() async {
        var c = rm.config
        c.inverseDomains = [DomainEntry(domain: "52.0.0.0/8", isCIDR: true)]
        rm.config = c
        rm.activeRoutes = [RouteManager.ActiveRoute(destination: "34.1.1.1", gateway: "10.8.0.1", source: "corp.example", timestamp: clock)]
        await activate()
        connections = [
            conn("10.1.2.3"),        // private
            conn("198.18.0.5"),      // a proxy's fake address
            conn("185.10.10.10"),    // the VPN server
            conn("9.9.9.9"),         // a DNS server in scutil --dns
            conn("1.1.1.1"),         // Fallback DNS
            conn("52.4.4.4"),        // inside a VPN Only range
            conn("34.1.1.1"),        // routed into the tunnel by a user route
        ]
        await engine.tickForTests()
        XCTAssertTrue(helper.adds.isEmpty, "nothing reached the helper")
        XCTAssertTrue(appRoutes().isEmpty)
        let refused = engine.status.refused ?? [:]
        XCTAssertEqual(refused["notPublic"], 2)
        XCTAssertEqual(refused["excludedHost"], 4, "VPN server, scutil DNS, fallback DNS, a plain address routed into a tunnel (L4)")
        XCTAssertEqual(refused["insideExcludedRange"], 1)
    }

    func testTheGuardTakesCustomRulesThatAreNotDirect() {
        var c = Config()
        c.schemaVersion = 2
        c.routingMode = .custom
        let vpn = Route(name: "VPN", egress: .vpnDefault)
        let direct = Route(name: "Direct", egress: .direct)
        c.routes = [vpn, direct]
        c.rules = [Rule(matchType: .ip, pattern: "44.2.2.2", routeId: vpn.id, order: 0),
                   Rule(matchType: .cidr, pattern: "45.0.0.0/16", routeId: vpn.id, order: 1),
                   Rule(matchType: .ip, pattern: "46.6.6.6", routeId: direct.id, order: 2)]
        let g = AppRoutesGuard.safetyGuard(config: c, localGateway: gw, vpnGateway: "iface:utun4", detectedDNS: "192.168.1.1",
                                           resolvers: [], activeRoutes: [])
        XCTAssertEqual(g.refusal(for: "44.2.2.2"), .excludedHost, "a plain address rule goes to the hosts (L4)")
        XCTAssertEqual(g.refusal(for: "45.0.9.9"), .insideExcludedRange)
        XCTAssertNil(g.refusal(for: "46.6.6.6"), "a Direct rule's address is not excluded")
        XCTAssertNil(g.refusal(for: "8.8.4.4"))
    }

    func testAnAddressRoutedForAnythingElseIsLeftAlone() async {
        rm.activeRoutes = [RouteManager.ActiveRoute(destination: "151.101.1.1", gateway: gw, source: "example.com", timestamp: clock)]
        rm.pendingKernelAdds = ["151.101.1.9"]
        await activate()
        connections = [conn("151.101.1.1"), conn("151.101.1.9")]
        await engine.tickForTests()
        XCTAssertTrue(helper.adds.isEmpty)
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertEqual(engine.status.refused?["alreadyRouted"], 2)
    }

    func testTheLimiterAndTheCapBoundWhatIsLearned() async {
        await activate()
        // 120 new addresses a minute per rule.
        connections = (0..<200).map { conn("151.\(100 + $0 / 250).\($0 % 250).1") }
        for _ in 0..<5 { await engine.tickForTests() }
        XCTAssertEqual(appRoutes().count, WildcardLearnLimiter.maxNewPerMinute)
        XCTAssertGreaterThan(engine.status.refused?["limit"] ?? 0, 0)
        XCTAssertTrue(helper.adds.allSatisfy { $0.count <= AppRoutesEngine.maxPerCall })

        // The engine-wide cap.
        connections = (0..<1200).map { conn("152.\($0 / 250).\($0 % 250).1") }
        for _ in 0..<60 {
            clock = clock.addingTimeInterval(61)
            peers = Set(connections.compactMap(\.remote))
            await engine.tickForTests()
        }
        XCTAssertEqual(Set(appRoutes().map(\.destination)).count, AppRoutesEngine.maxRoutes)
    }

    // MARK: - Matching

    func testAVPNRuleBeforeTheDirectRuleRoutesNothing() async {
        var c = Config()
        c.schemaVersion = 2
        c.routingMode = .custom
        c.flowEngine = rm.config.flowEngine
        let vpn = Route(name: "VPN", egress: .vpnDefault)
        let direct = Route(name: "Direct", egress: .direct)
        c.routes = [vpn, direct]
        c.rules = [Rule(matchType: .process, pattern: "com.colliderli", routeId: vpn.id, order: 0),
                   Rule(matchType: .process, pattern: "com.colliderli.iina", routeId: direct.id, order: 1)]
        rm.config = c
        await activate()
        XCTAssertEqual(engine.state, .noApps(.noDirectRule), "the VPN rule covers the Direct one entirely")
        XCTAssertTrue(engine.matched.isEmpty, "the first match is the VPN rule")
        connections = [conn("151.101.1.1")]
        await engine.tickForTests()
        XCTAssertTrue(helper.adds.isEmpty)
    }

    func testDeclinedProcessesAreNeverMatched() {
        let policy = FlowPolicyCompiler.compile(.init(mode: .bypass, bypassApps: [
            .init(id: "a", pattern: "com.example.App"), .init(id: "b", pattern: "com.apple.mDNSResponder"),
            .init(id: "c", pattern: "com.geiserx.vpn-bypass"), .init(id: "d", pattern: "curl"),
        ], tunnelOwnerTeams: ["LIVETEAM01"]), generation: 0)
        typealias Id = AppProcessIdentities.Identity
        XCTAssertEqual(AppRoutesEngine.match(Id(signingID: "com.example.App", team: "AAAAAAAAAA"), path: "/x/App", policy: policy), "a")
        XCTAssertNil(AppRoutesEngine.match(Id(signingID: "com.example.App", team: "NXELXU5YLW"), path: "/x/App", policy: policy),
                     "a protected team (Proxifier)")
        XCTAssertNil(AppRoutesEngine.match(Id(signingID: "com.example.App", team: "LIVETEAM01"), path: "/x/App", policy: policy),
                     "a live tunnel owner's team")
        XCTAssertNil(AppRoutesEngine.match(Id(signingID: "com.apple.mDNSResponder", team: nil), path: "/usr/sbin/mDNSResponder", policy: policy))
        XCTAssertNil(AppRoutesEngine.match(Id(signingID: "com.geiserx.vpn-bypass", team: nil), path: "/x/VPN Bypass", policy: policy))
        XCTAssertNil(AppRoutesEngine.match(.unreadableIdentity, path: "/x/App", policy: policy), "an unreadable signature (L9)")
        XCTAssertEqual(AppRoutesEngine.match(Id(signingID: nil, team: nil), path: "/usr/bin/curl", policy: policy), "d",
                       "an unsigned binary by its executable name")
    }

    func testAnotherUsersProcessIsUnreadableAndItsSocketsAreNeverRead() async {
        processes = [.init(pid: 200, start: 1, uid: 0, path: iinaPath)]
        var askedFor: [[pid_t]] = []
        engine.sockets = { processes, _ in askedFor.append(processes.map(\.pid)); return ([], []) }
        await activate()
        await engine.tickForTests()
        XCTAssertTrue(askedFor.isEmpty)
        XCTAssertEqual(engine.status.unreadable, 1)
        XCTAssertEqual(engine.status.rules?.first { $0.ruleId == iinaID.uuidString }?.unreadable, true)
    }

    func testAStaleSocketIdentityCannotTeachAListedRoute() async {
        await activate()
        engine.sockets = { processes, _ in
            let stale = processes.map { process in
                AppSocketSweep.Connection(pid: process.pid, proto: .tcp(state: 4), remote: "151.101.1.1",
                                           ipv6: false, unaddressed: false, direct: false,
                                           processStart: process.start &+ 1, processPath: process.path)
            }
            return (stale, [])
        }
        await engine.tickForTests()
        XCTAssertTrue(self.helper.adds.isEmpty)
        XCTAssertTrue(self.appRoutes().isEmpty)
    }

    // MARK: - Expiry

    private func learnOne(_ ip: String = "151.101.1.1") async {
        await activate()
        connections = [conn(ip)]
        await engine.tickForTests()
        XCTAssertEqual(appRoutes().count, 1)
        connections = []
    }

    /// A crash right after the add must leave the route recorded: the ledger row is on disk
    /// before the helper is asked, and a row whose route did not stay goes again.
    func testTheLedgerRowIsSavedBeforeTheAddAndForgottenWhenTheRouteDoesNotStay() async {
        await activate()
        var onDiskDuringAdd: [String: Date]?
        helper.duringAdd = { [unowned self] in
            onDiskDuringAdd = WildcardLedger.load(from: self.ledgerURL).seen[self.iinaID.uuidString]
        }
        connections = [conn("151.101.1.1")]
        await engine.tickForTests()
        XCTAssertNotNil(onDiskDuringAdd?["151.101.1.1"], "the row was not on disk when the helper added the route")
        XCTAssertNotNil(engine.ledger.seen[iinaID.uuidString]?["151.101.1.1"])

        // No answer: the stray removal takes the route out again, and its row goes with it.
        helper.duringAdd = nil
        helper.answerAdds = false
        connections = [conn("151.101.1.2")]
        await engine.tickForTests()
        XCTAssertTrue(helper.adds.joined().contains("151.101.1.2"))
        XCTAssertNil(helper.ours["151.101.1.2"])
        XCTAssertFalse(appRoutes().contains { $0.destination == "151.101.1.2" })
        XCTAssertNil(engine.ledger.seen[iinaID.uuidString]?["151.101.1.2"], "a route that did not stay kept its written-ahead row")
        XCTAssertNotNil(engine.ledger.seen[iinaID.uuidString]?["151.101.1.1"])
    }

    /// The launch cleanup can run while an add waits for the helper, before the kernel shows its
    /// route: it must leave that add's written-ahead row, or a crash then leaves the route with
    /// no record.
    func testTheLaunchCleanupLeavesTheRowOfAnAddStillInFlight() async {
        await activate()
        var rowDuringAdd: Date?
        var handledDuringAdd = false
        helper.duringAdd = { [unowned self] in
            let installed = self.helper.ours.removeValue(forKey: "151.101.1.1")
            self.engine.recordLastRunForTests("151.101.9.9", rule: self.iinaID.uuidString, at: self.clock)
            await self.engine.syncForTests()
            handledDuringAdd = self.engine.launchLedgerHandled
            rowDuringAdd = WildcardLedger.load(from: self.ledgerURL).seen[self.iinaID.uuidString]?["151.101.1.1"]
            self.helper.ours["151.101.1.1"] = installed
        }
        connections = [conn("151.101.1.1")]
        await engine.tickForTests()
        XCTAssertTrue(handledDuringAdd, "the launch cleanup ran during the add")
        XCTAssertNotNil(rowDuringAdd, "the launch cleanup dropped the row of an add still in flight")
        XCTAssertEqual(appRoutes().map(\.destination), ["151.101.1.1"])
        XCTAssertNil(engine.ledger.seen[iinaID.uuidString]?["151.101.9.9"])
    }

    /// The launch cleanup's delete waits for the helper; an add that starts at the same address
    /// meanwhile owns the row then, so the cleanup must not drop it when the delete returns.
    func testTheLaunchCleanupKeepsTheRowOfAnAddThatStartedDuringItsDelete() async throws {
        helper.ours = ["151.101.1.2": "192.168.1.1"]
        try seedLedger([(iinaID.uuidString, "151.101.1.2", clock)])
        helper.duringRemove = { [unowned self] in self.rm.pendingAppKernelAdds["151.101.1.2"] = self.gw }
        await activate()
        for _ in 0..<20 where helper.removes.isEmpty || !engine.launchLedgerHandled { await Task.yield() }
        XCTAssertFalse(helper.removes.isEmpty, "the launch cleanup deleted the last run's route")
        XCTAssertNotNil(engine.ledger.seen[iinaID.uuidString]?["151.101.1.2"],
                        "the cleanup dropped the row of an add that started during its delete")
        rm.pendingAppKernelAdds = [:]
    }

    /// A written-ahead row whose route did not stay, with its removal pending when the add
    /// returned, goes once the pending sweep has removed the route.
    func testARowLeftByAPendingRemovalGoesAtTheNextMaintenance() async {
        await activate()
        helper.answerAdds = false
        helper.answerRemoves = false
        connections = [conn("151.101.1.3")]
        await engine.tickForTests()
        XCTAssertEqual(rm.pendingAppKernelAdds["151.101.1.3"], gw)
        XCTAssertNotNil(engine.ledger.seen[iinaID.uuidString]?["151.101.1.3"], "kept while its route may be in")

        helper.answerRemoves = true
        connections = []
        await engine.maintenanceForTests()
        XCTAssertNil(rm.pendingAppKernelAdds["151.101.1.3"])
        XCTAssertNil(engine.ledger.seen[iinaID.uuidString]?["151.101.1.3"], "a row nothing needs stayed")
    }

    /// A listed add still waiting for the helper is no owner yet: if it fails, nothing would
    /// remove our route. The per-app entry stays until that add has finished.
    func testAListedAddStillInFlightDoesNotTakeOverAPerAppRoute() async {
        await learnOne()
        rm.pendingKernelAdds = ["151.101.1.1"]
        rm.isVPNConnected = false
        await engine.syncForTests()
        XCTAssertTrue(helper.removes.isEmpty, "no delete under an add in flight")
        XCTAssertEqual(appRoutes().map(\.destination), ["151.101.1.1"], "the entry was dropped for an add that may fail")
        XCTAssertNotNil(engine.ledger.seen[iinaID.uuidString]?["151.101.1.1"])
        XCTAssertTrue(engine.retryScheduled)

        // The listed add failed and left the route alone: now ours goes.
        rm.pendingKernelAdds = []
        await engine.syncForTests()
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertNil(helper.ours["151.101.1.1"])
        XCTAssertNil(engine.ledger.seen[iinaID.uuidString]?["151.101.1.1"])
    }

    /// An app turned off while its add waits for the helper: the policy pass must not prune the
    /// row that add wrote ahead.
    func testTurningAnAppOffDuringItsAddKeepsTheWrittenAheadRow() async {
        processes = [.init(pid: 100, start: 1, uid: me, path: iinaPath), .init(pid: 101, start: 1, uid: me, path: vlcPath)]
        await activate()
        var rowAfterSync: Date?
        helper.duringAdd = { [unowned self] in
            self.rm.config.bypassApps[0].enabled = false
            await self.engine.syncForTests()
            rowAfterSync = self.engine.ledger.seen[self.iinaID.uuidString]?["151.101.1.1"]
        }
        connections = [conn("151.101.1.1", pid: 100)]
        await engine.tickForTests()
        XCTAssertNotNil(rowAfterSync, "the pass pruned the row of an add still in flight")
        XCTAssertNil(helper.ours["151.101.1.1"], "the stale add's route was taken out")
        XCTAssertNil(engine.ledger.seen[iinaID.uuidString]?["151.101.1.1"], "and its row went with it")
    }

    func testAnIdleRouteWithNoOpenConnectionGoesAfterTenMinutes() async {
        await learnOne()
        clock = clock.addingTimeInterval(AppRoutesEngine.idleTTL - 1)
        await engine.maintenanceForTests()
        XCTAssertEqual(appRoutes().count, 1)
        clock = clock.addingTimeInterval(2)
        await engine.maintenanceForTests()
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertEqual(helper.removedIPs, ["151.101.1.1"])
        XCTAssertNil(helper.ours["151.101.1.1"])
        XCTAssertNil(engine.ledger.seen[iinaID.uuidString]?["151.101.1.1"])
    }

    func testAnOpenConnectionKeepsItUntilTheUnownedCap() async {
        await learnOne()
        peers = ["151.101.1.1"]
        clock = clock.addingTimeInterval(AppRoutesEngine.idleTTL + 60)
        await engine.maintenanceForTests()
        XCTAssertEqual(appRoutes().count, 1, "someone is still connected")
        clock = clock.addingTimeInterval(AppRoutesEngine.unownedCap)
        await engine.maintenanceForTests()
        XCTAssertTrue(appRoutes().isEmpty, "no listed app used it for an hour")
    }

    func testWithoutTheConnectionListOnlyTheCapExpires() async {
        await learnOne()
        peers = nil
        clock = clock.addingTimeInterval(AppRoutesEngine.idleTTL + 60)
        await engine.maintenanceForTests()
        XCTAssertEqual(appRoutes().count, 1)
        clock = clock.addingTimeInterval(AppRoutesEngine.unownedCap)
        await engine.maintenanceForTests()
        XCTAssertTrue(appRoutes().isEmpty)
    }

    func testUseByTheListedAppKeepsItAlive() async {
        await learnOne()
        connections = [conn("151.101.1.1", state: 7)]   // still in use, not learning
        for _ in 0..<8 {
            clock = clock.addingTimeInterval(500)
            await engine.tickForTests()
            await engine.maintenanceForTests()
        }
        XCTAssertEqual(appRoutes().count, 1)
    }

    func testARouteThatLeftTheKernelIsForgottenWithoutADelete() async {
        await learnOne()
        helper.ours = [:]
        await engine.maintenanceForTests()
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertTrue(helper.removes.isEmpty)
    }

    // MARK: - Direct path

    func testAFailedDirectPathRemovesTheRouteAndBacksOff() async {
        await learnOne()
        connections = [conn("151.101.1.1", state: 2, direct: true)]
        for _ in 0..<3 {
            clock = clock.addingTimeInterval(5)
            await engine.tickForTests()
        }
        XCTAssertEqual(appRoutes().count, 1, "the window has not passed")
        clock = clock.addingTimeInterval(10)
        await engine.tickForTests()
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertEqual(engine.status.directFailed, 1)
        // Seen again within the backoff: refused, nothing added.
        helper.adds = []
        connections = [conn("151.101.1.1")]
        await engine.tickForTests()
        XCTAssertTrue(helper.adds.isEmpty)
        XCTAssertEqual(engine.status.refused?["backoff"], 1)
    }

    func testAWorkingDirectPathKeepsTheRoute() async {
        await learnOne()
        connections = [conn("151.101.1.1", state: 2, direct: true), conn("151.101.1.1", state: 4, direct: true)]
        for _ in 0..<5 {
            clock = clock.addingTimeInterval(5)
            await engine.tickForTests()
        }
        XCTAssertEqual(appRoutes().count, 1)
    }

    // MARK: - Teardown

    private func assertTornDown(_ expected: AppRoutesState, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(engine.state, expected, file: file, line: line)
        XCTAssertTrue(appRoutes().isEmpty, file: file, line: line)
        XCTAssertNil(helper.ours["151.101.1.1"], "the kernel route went", file: file, line: line)
        XCTAssertTrue(engine.matched.isEmpty, file: file, line: line)
    }

    func testVPNDownTearsDown() async {
        await learnOne()
        rm.isVPNConnected = false
        await engine.syncForTests()
        assertTornDown(.waitingForVPN)
    }

    func testAGatewayChangeTearsDownThroughTheOldGateway() async {
        await learnOne()
        rm.localGateway = "192.168.1.1"
        await engine.syncForTests()
        XCTAssertEqual(engine.state, .active)
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertEqual(helper.removes.first?.gateway, gw)
        XCTAssertNil(helper.ours["151.101.1.1"])
    }

    func testAKillSwitchTearsDown() async {
        await learnOne()
        rm.vpnKillSwitch = VPNKillSwitch(name: "Proton", includeAllNetworks: true, enforceRoutes: false, excludeLocalNetworks: false)
        await engine.syncForTests()
        assertTornDown(.paused(.killSwitch))
    }

    func testVPNOnlyTearsDown() async {
        await learnOne()
        rm.config.routingMode = .vpnOnly
        await engine.syncForTests()
        assertTornDown(.paused(.vpnOnly))
    }

    func testTheSwitchOffTearsDownAndClearsTheLedger() async {
        await learnOne()
        rm.config.flowEngine = rm.config.flowEngine.switched(false)
        await engine.syncForTests()
        assertTornDown(.off)
        XCTAssertTrue(engine.ledger.seen.isEmpty)
    }

    func testAMethodChangeTearsDown() async {
        await learnOne()
        rm.config.flowEngine = rm.config.flowEngine.with(method: .systemExtension)
        await engine.syncForTests()
        assertTornDown(.off)
    }

    /// The 6.7.1 reading of carried sockets is the Routes method's only: with the System extension
    /// method the engine stays off, reads no socket and adds no route, as in 6.7.0.
    func testTheSystemExtensionMethodNeverReadsCarriedSockets() async {
        rm.config.flowEngine = rm.config.flowEngine.with(method: .systemExtension)
        var socketReads = 0
        engine.sockets = { _, _ in
            socketReads += 1
            var carried = AppSocketSweep.Connection(pid: 100, proto: .tcp(state: AppSocketSweep.tcpEstablished),
                                                    remote: "80.249.99.148", ipv6: false, unaddressed: false, direct: false)
            carried.proxied = true
            return ([carried], [])
        }
        await activate()
        await engine.tickForTests()
        XCTAssertEqual(engine.state, .off)
        XCTAssertEqual(socketReads, 0)
        XCTAssertTrue(helper.adds.isEmpty)
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertNil(engine.status.connections)
    }

    func testNoNetworkTearsDown() async {
        await learnOne()
        rm.localGateway = nil
        await engine.syncForTests()
        assertTornDown(.noNetwork)
    }

    func testAFailedRemovalKeepsTheEntry() async {
        await learnOne()
        helper.answerRemoves = false
        rm.isVPNConnected = false
        await engine.syncForTests()
        XCTAssertEqual(appRoutes().count, 1, "still in the kernel, so still tracked")
        helper.answerRemoves = true
        await engine.syncForTests()
        XCTAssertTrue(appRoutes().isEmpty)
    }

    func testARuleTurnedOffLosesItsRoutesAndASharedAddressStaysInTheKernel() async {
        processes = [.init(pid: 100, start: 1, uid: me, path: iinaPath), .init(pid: 101, start: 1, uid: me, path: vlcPath)]
        await activate()
        connections = [conn("151.101.1.1", pid: 100)]
        await engine.tickForTests()
        connections = [conn("151.101.1.1", pid: 101)]
        await engine.tickForTests()
        XCTAssertEqual(Set(appRoutes().map(\.source)), [source(iinaID), source(vlcID)])
        XCTAssertEqual(helper.adds.count, 1, "the second rule shares the route in the books only")

        rm.config.bypassApps[1].enabled = false
        await engine.syncForTests()
        XCTAssertEqual(appRoutes().map(\.source), [source(iinaID)])
        XCTAssertTrue(helper.removes.isEmpty, "IINA still holds the address")
        XCTAssertEqual(helper.ours["151.101.1.1"], gw)

        rm.config.bypassApps[0].enabled = false
        await engine.syncForTests()
        XCTAssertEqual(engine.state, .noApps(.allOff))
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertNil(helper.ours["151.101.1.1"])
    }

    /// Another rule meets an address whose last owner's delete is waiting for the helper: it must
    /// not join that entry (its entry would outlive the kernel route); a later tick installs anew.
    func testAnAddressBeingRemovedIsNotSharedAndIsLearnedAgainAfterwards() async {
        processes = [.init(pid: 100, start: 1, uid: me, path: iinaPath), .init(pid: 101, start: 1, uid: me, path: vlcPath)]
        await activate()
        connections = [conn("151.101.1.1", pid: 100)]
        await engine.tickForTests()
        XCTAssertEqual(appRoutes().map(\.source), [source(iinaID)])

        helper.duringRemove = { [unowned self] in
            await self.engine.scanForTests()
            self.connections = [self.conn("151.101.1.1", pid: 101)]
            await self.engine.tickForTests()
        }
        rm.config.bypassApps[0].enabled = false
        await engine.syncForTests()
        XCTAssertNil(helper.ours["151.101.1.1"])
        XCTAssertTrue(appRoutes().isEmpty, "a rule joined an address whose kernel route was being deleted")

        await engine.scanForTests()
        await engine.tickForTests()
        XCTAssertEqual(appRoutes().map(\.source), [source(vlcID)])
        XCTAssertEqual(helper.ours["151.101.1.1"], gw, "learned again through a fresh guarded add")
    }

    /// Teardown takes no route lock (L2): a listed route that starts using the address while the
    /// guarded delete is out loses its kernel route, so it is put back at once (design R18).
    func testAListedRouteAddedDuringTheDeleteIsRestored() async {
        await learnOne()
        var added: [String] = []
        rm.reconcileTableForTests = { [unowned self] in self.helper.table }
        rm.addRoutesBatchOverrideForTests = { batch in
            added += batch.map { "\($0.destination) via \($0.gateway)" }
            return (batch.count, 0, [], nil)
        }
        helper.duringRemove = { [unowned self] in
            self.rm.activeRoutes.append(RouteManager.ActiveRoute(destination: "151.101.1.1", gateway: self.gw,
                                                                 source: "cdn.example", timestamp: self.clock))
        }
        rm.isVPNConnected = false
        await engine.syncForTests()
        await rm.appDeleteRestore?.value
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertEqual(rm.activeRoutes.map(\.source), ["cdn.example"])
        XCTAssertNil(helper.ours["151.101.1.1"], "the guarded delete did take the kernel route")
        XCTAssertEqual(added, ["151.101.1.1 via \(gw)"], "the listed route's kernel route was not put back")
    }

    func testAnUncontestedDeleteRestoresNothing() async {
        await learnOne()
        var added = 0
        rm.reconcileTableForTests = { [unowned self] in self.helper.table }
        rm.addRoutesBatchOverrideForTests = { batch in added += batch.count; return (batch.count, 0, [], nil) }
        rm.isVPNConnected = false
        await engine.syncForTests()
        await rm.appDeleteRestore?.value
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertEqual(added, 0)
    }

    /// A wildcard drain (or an apply) whose helper call overlapped the delete can commit its
    /// owner only after the delete returned: the route it relies on is gone, so it is put back at
    /// once, not after up to 30 seconds through the VPN.
    func testAnOwnerThatJoinsJustAfterTheDeleteIsRestored() async {
        await learnOne()
        var added: [String] = []
        rm.reconcileTableForTests = { [unowned self] in self.helper.table }
        rm.addRoutesBatchOverrideForTests = { batch in
            added += batch.map { "\($0.destination) via \($0.gateway)" }
            return (batch.count, 0, [], nil)
        }
        rm.isVPNConnected = false
        await engine.syncForTests()
        await rm.appDeleteRestore?.value
        XCTAssertNil(helper.ours["151.101.1.1"], "the guarded delete took the kernel route")
        XCTAssertTrue(added.isEmpty, "nothing relied on the address when the delete returned")

        rm.activeRoutes.append(RouteManager.ActiveRoute(destination: "151.101.1.1", gateway: gw,
                                                        source: "*.cdn.example", timestamp: clock))
        for _ in 0..<50 where added.isEmpty {
            await Task.yield()
            await rm.appDeleteRestore?.value
        }
        XCTAssertEqual(added, ["151.101.1.1 via \(gw)"], "the late owner's route was not put back")
        XCTAssertNil(rm.recentAppDeletes["151.101.1.1"], "the address stays watched after its restore")
    }

    /// The owner commits while another route operation holds the gate: the restore cannot run
    /// then, so the watch stays and the release of the gate runs it.
    func testALateOwnersRestoreWaitsForABusyRouteGate() async {
        await learnOne()
        var added: [String] = []
        rm.reconcileTableForTests = { [unowned self] in self.helper.table }
        rm.addRoutesBatchOverrideForTests = { batch in
            added += batch.map { "\($0.destination) via \($0.gateway)" }
            return (batch.count, 0, [], nil)
        }
        rm.isVPNConnected = false
        await engine.syncForTests()
        await rm.appDeleteRestore?.value
        XCTAssertNil(helper.ours["151.101.1.1"])

        XCTAssertTrue(rm.acquireRouteOperation(), "the gate was free")
        rm.activeRoutes.append(RouteManager.ActiveRoute(destination: "151.101.1.1", gateway: gw,
                                                        source: "*.cdn.example", timestamp: clock))
        for _ in 0..<20 { await Task.yield() }
        await rm.appDeleteRestore?.value
        XCTAssertTrue(added.isEmpty, "a restore ran under another operation's gate")
        XCTAssertNotNil(rm.recentAppDeletes["151.101.1.1"], "the watch went before any restore ran")

        rm.releaseRouteOperationForTests()
        for _ in 0..<50 where added.isEmpty {
            await Task.yield()
            await rm.appDeleteRestore?.value
        }
        XCTAssertEqual(added, ["151.101.1.1 via \(gw)"], "the gate's release did not run the restore")
        XCTAssertNil(rm.recentAppDeletes["151.101.1.1"])
        XCTAssertFalse(rm.isApplyingRoutes)
    }

    /// A second owner joins while the first one's restore waits for the helper: it is checked
    /// once that restore is done, not left to the 30-second pass.
    func testAnOwnerThatJoinsDuringARestoreIsRestoredToo() async {
        await activate()
        connections = [conn("151.101.1.1"), conn("151.101.1.2")]
        await engine.tickForTests()
        XCTAssertEqual(Set(appRoutes().map(\.destination)), ["151.101.1.1", "151.101.1.2"])
        connections = []
        var added: [String] = []
        rm.reconcileTableForTests = { [unowned self] in self.helper.table }
        rm.isVPNConnected = false
        await engine.syncForTests()
        await rm.appDeleteRestore?.value
        XCTAssertNil(helper.ours["151.101.1.1"])
        XCTAssertNil(helper.ours["151.101.1.2"])

        rm.addRoutesBatchOverrideForTests = { [unowned self] batch in
            added += batch.map(\.destination)
            for r in batch { self.helper.ours[r.destination] = r.gateway }
            if added == ["151.101.1.1"] {
                self.rm.activeRoutes.append(RouteManager.ActiveRoute(destination: "151.101.1.2", gateway: self.gw,
                                                                     source: "*.other.example", timestamp: self.clock))
                for _ in 0..<5 { await Task.yield() }
            }
            return (batch.count, 0, [], nil)
        }
        rm.activeRoutes.append(RouteManager.ActiveRoute(destination: "151.101.1.1", gateway: gw,
                                                        source: "*.cdn.example", timestamp: clock))
        for _ in 0..<100 where added.count < 2 {
            await Task.yield()
            await rm.appDeleteRestore?.value
        }
        XCTAssertEqual(added, ["151.101.1.1", "151.101.1.2"], "the owner that joined during the restore was left out")
        XCTAssertTrue(rm.recentAppDeletes.isEmpty)
    }

    /// An owner that joins long after the delete is a new route like any other: no restore.
    func testAnOwnerThatJoinsAfterTheWatchRestoresNothing() async {
        var added = 0
        rm.reconcileTableForTests = { [] }
        rm.addRoutesBatchOverrideForTests = { batch in added += batch.count; return (batch.count, 0, [], nil) }
        rm.recentAppDeletes = ["151.101.1.1": Date().addingTimeInterval(-RouteManager.joinedOwnerWatch - 1)]
        rm.activeRoutes.append(RouteManager.ActiveRoute(destination: "151.101.1.1", gateway: gw,
                                                        source: "*.cdn.example", timestamp: clock))
        rm.checkJoinedOwners()
        await rm.appDeleteRestore?.value
        XCTAssertEqual(added, 0)
        XCTAssertTrue(rm.recentAppDeletes.isEmpty, "an expired watch was kept")
    }

    /// A restore that starts while Remove All runs would capture Remove All's epoch, put back a
    /// route Remove All has just deleted, and Remove All would then forget it: stranded.
    func testNoRestoreStartsWhileRemoveAllRuns() async {
        rm.config.manageHostsFile = false
        rm.activeRoutes = [RouteManager.ActiveRoute(destination: "9.9.9.9", gateway: gw, source: "dns.example", timestamp: clock)]
        var added = 0
        rm.reconcileTableForTests = { [] }
        rm.addRoutesBatchOverrideForTests = { batch in added += batch.count; return (batch.count, 0, [], nil) }
        rm.removeRoutesBatchOverrideForTests = { [unowned self] dests in
            await self.rm.reconcileMissingRoutes()
            return (dests.count, 0, [], nil)
        }
        await rm.removeAllRoutes(keepingBlocked: true)
        XCTAssertEqual(added, 0, "a restore put a route back during Remove All")
        XCTAssertTrue(rm.activeRoutes.isEmpty)
    }

    /// A service apply that began during Remove All can commit after it: the watch outlives
    /// Remove All, and a check during it waits for its end.
    func testTheDeleteWatchOutlivesRemoveAll() async {
        rm.config.manageHostsFile = false
        rm.activeRoutes = [RouteManager.ActiveRoute(destination: "9.9.9.9", gateway: gw, source: "dns.example", timestamp: clock)]
        rm.recentAppDeletes = ["151.101.1.1": Date()]
        var added: [String] = []
        rm.reconcileTableForTests = { [] }
        rm.addRoutesBatchOverrideForTests = { batch in added += batch.map(\.destination); return (batch.count, 0, [], nil) }
        rm.removeRoutesBatchOverrideForTests = { [unowned self] dests in
            self.rm.activeRoutes.append(RouteManager.ActiveRoute(destination: "151.101.1.1", gateway: self.gw,
                                                                 source: "svc.example", timestamp: self.clock))
            self.rm.checkJoinedOwners()
            return (dests.count, 0, [], nil)
        }
        await rm.removeAllRoutes(keepingBlocked: true)
        await rm.appDeleteRestore?.value
        XCTAssertTrue(added.isEmpty, "a restore ran during Remove All")
        XCTAssertNotNil(rm.recentAppDeletes["151.101.1.1"], "Remove All dropped the watch")

        rm.removeRoutesBatchOverrideForTests = nil
        rm.activeRoutes.append(RouteManager.ActiveRoute(destination: "151.101.1.1", gateway: gw,
                                                        source: "svc.example", timestamp: clock))
        for _ in 0..<50 where added.isEmpty {
            await Task.yield()
            await rm.appDeleteRestore?.value
        }
        XCTAssertEqual(added, ["151.101.1.1"], "the owner that committed after Remove All was not restored")
    }

    /// An address an entry already tracked when the delete returned is restored once a busy
    /// route gate is released.
    func testAnOwnedAddressesRestoreWaitsForABusyRouteGate() async {
        rm.activeRoutes = [RouteManager.ActiveRoute(destination: "151.101.1.1", gateway: gw, source: "cdn.example", timestamp: clock)]
        var added: [String] = []
        rm.reconcileTableForTests = { [] }
        rm.addRoutesBatchOverrideForTests = { batch in added += batch.map(\.destination); return (batch.count, 0, [], nil) }
        XCTAssertTrue(rm.acquireRouteOperation())
        rm.restoreAfterAppDelete(["151.101.1.1"])
        for _ in 0..<10 { await Task.yield() }
        XCTAssertTrue(added.isEmpty, "a restore ran under another operation's gate")
        rm.releaseRouteOperationForTests()
        for _ in 0..<50 where added.isEmpty {
            await Task.yield()
            await rm.appDeleteRestore?.value
        }
        XCTAssertEqual(added, ["151.101.1.1"])
        XCTAssertTrue(rm.recentAppDeletes.isEmpty)
    }

    func testAListedRouteAtTheSameAddressKeepsTheKernelRoute() async {
        await learnOne()
        rm.activeRoutes.append(RouteManager.ActiveRoute(destination: "151.101.1.1", gateway: gw, source: "cdn.example", timestamp: clock))
        rm.isVPNConnected = false
        await engine.syncForTests()
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertTrue(helper.removes.isEmpty)
        XCTAssertEqual(rm.activeRoutes.map(\.source), ["cdn.example"])
    }

    func testAnAddressTheNewGuardRefusesGoesNow() async {
        await learnOne("34.1.1.1")
        rm.activeRoutes.append(RouteManager.ActiveRoute(destination: "34.0.0.0/8", gateway: "10.8.0.1", source: "corp", timestamp: clock))
        await engine.syncForTests()
        XCTAssertFalse(appRoutes().contains { $0.destination == "34.1.1.1" })
        XCTAssertNil(helper.ours["34.1.1.1"])
    }

    // MARK: - Races (L1, L2)

    func testATeardownDuringTheAddRemovesWhatItInstalled() async {
        await activate()
        connections = [conn("151.101.1.1")]
        var pendingDuringAdd: [String: String] = [:]
        var unguardedDuringAdd: Set<String> = []
        helper.duringAdd = { [unowned self] in
            pendingDuringAdd = self.rm.pendingAppKernelAdds
            unguardedDuringAdd = self.rm.pendingKernelAdds
            self.rm.isVPNConnected = false
            await self.engine.syncForTests()
        }
        await engine.tickForTests()
        XCTAssertEqual(pendingDuringAdd, ["151.101.1.1": gw])
        XCTAssertFalse(unguardedDuringAdd.contains("151.101.1.1"), "never in the set the unguarded delete sweeps")
        XCTAssertEqual(engine.state, .waitingForVPN)
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertNil(helper.ours["151.101.1.1"], "the stray went through the guarded delete")
        // The teardown's pending sweep and the stale answer's stray removal: both guarded deletes.
        XCTAssertEqual(Set(helper.removedIPs), ["151.101.1.1"])
        XCTAssertTrue(rm.pendingAppKernelAdds.isEmpty)
    }

    func testRemoveAllRoutesDuringTheAddRemovesWhatItInstalled() async {
        await activate()
        connections = [conn("151.101.1.1")]
        helper.duringAdd = { [unowned self] in await self.engine.routesCleared() }
        await engine.tickForTests()
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertNil(helper.ours["151.101.1.1"])
        await engine.syncForTests()
        XCTAssertEqual(engine.state, .waitingForRoutes)
    }

    func testAnAddWithNoAnswerIsTakenOutAgain() async {
        await activate()
        connections = [conn("151.101.1.1")]
        helper.answerAdds = false
        await engine.tickForTests()
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertNil(helper.ours["151.101.1.1"])
        XCTAssertTrue(rm.pendingAppKernelAdds.isEmpty)
    }

    func testAnAddWithNoAnswerAndNoRemovalStaysPendingForTheGuardedSweep() async {
        await activate()
        connections = [conn("151.101.1.1")]
        helper.answerAdds = false
        helper.answerRemoves = false
        await engine.tickForTests()
        XCTAssertEqual(rm.pendingAppKernelAdds, ["151.101.1.1": gw])
        XCTAssertFalse(rm.pendingKernelAdds.contains("151.101.1.1"))
    }

    func testABusyRouteOperationSkipsTheTick() async {
        await activate()
        connections = [conn("151.101.1.1")]
        XCTAssertTrue(rm.tryAcquireRouteOperationForTests())
        await engine.tickForTests()
        rm.releaseRouteOperationForTests()
        XCTAssertTrue(helper.adds.isEmpty)
        await engine.tickForTests()
        XCTAssertEqual(helper.adds.count, 1)
    }

    func testTheHelperRefusingAnotherProgramsRouteLeavesIt() async {
        helper.others["151.101.1.1"] = "192.168.1.254"
        await activate()
        connections = [conn("151.101.1.1")]
        await engine.tickForTests()
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertEqual(helper.others["151.101.1.1"], "192.168.1.254")
        XCTAssertEqual(engine.status.refused?["routedOtherwise"], 1)
    }

    // MARK: - Suspension, helper, states

    func testOnceRemoveAllRoutesStartsNothingMoreIsLearned() async {
        await activate()
        engine.suspendForRemoveAll()
        connections = [conn("151.101.1.1")]
        await engine.tickForTests()
        XCTAssertTrue(helper.adds.isEmpty)
        await engine.syncForTests()
        XCTAssertEqual(engine.state, .waitingForRoutes)
        XCTAssertTrue(helper.adds.isEmpty)
    }

    func testAfterRemoveAllRoutesItWaitsForTheNextApply() async {
        await learnOne()
        await engine.routesCleared()
        await engine.syncForTests()
        XCTAssertEqual(engine.state, .waitingForRoutes)
        engine.routesApplied()
        await engine.syncForTests()
        XCTAssertEqual(engine.state, .active)
    }

    func testBeforeTheFirstApplyItWaitsForRoutes() async {
        await engine.syncForTests()
        XCTAssertEqual(engine.state, .waitingForRoutes)
    }

    func testAnOlderHelperWaitsAndNeverAdds() async {
        helper.supportsAppRoutes = false
        await activate()
        XCTAssertEqual(engine.state, .waitingForHelper)
        XCTAssertEqual(engine.status.state, AppRoutesState.waitingForHelper.code)
        connections = [conn("151.101.1.1")]
        await engine.tickForTests()
        XCTAssertTrue(helper.adds.isEmpty)
        helper.supportsAppRoutes = true
        helper.isReadyForAppRoutes = false
        await engine.syncForTests()
        XCTAssertEqual(engine.state, .waitingForHelper)
    }

    func testTheStateOrder() async {
        engine.routesApplied()
        rm.config.flowEngine = rm.config.flowEngine.switched(false)
        await engine.syncForTests()
        XCTAssertEqual(engine.state, .off)
        rm.config.flowEngine = rm.config.flowEngine.switched(true)

        helper.isReadyForAppRoutes = false
        rm.isVPNConnected = false
        await engine.syncForTests()
        XCTAssertEqual(engine.state, .waitingForHelper, "the helper comes before everything else")
        helper.isReadyForAppRoutes = true

        rm.setPauseStateForTests(PauseState(length: .minutes(15), since: clock, mode: .bypass))
        rm.vpnKillSwitch = VPNKillSwitch(name: nil, includeAllNetworks: true, enforceRoutes: false, excludeLocalNetworks: false)
        await engine.syncForTests()
        XCTAssertEqual(engine.state, .paused(.pause), "Pause before the kill switch")
        rm.setPauseStateForTests(nil)
        await engine.syncForTests()
        XCTAssertEqual(engine.state, .paused(.killSwitch))
        rm.vpnKillSwitch = nil

        await engine.syncForTests()
        XCTAssertEqual(engine.state, .waitingForVPN)
        rm.isVPNConnected = true
        rm.localGateway = nil
        await engine.syncForTests()
        XCTAssertEqual(engine.state, .noNetwork)
        rm.localGateway = gw

        rm.config.bypassApps = []
        await engine.syncForTests()
        XCTAssertEqual(engine.state, .noApps(.emptyList))
    }

    func testACustomRuleThatNowWinsFirstTakesTheShadowedRulesRoutes() async {
        var c = Config()
        c.schemaVersion = 2
        c.routingMode = .custom
        c.flowEngine = rm.config.flowEngine
        let direct = Route(name: "Direct", egress: .direct)
        let vpn = Route(name: "VPN", egress: .vpnDefault)
        c.routes = [direct, vpn]
        let directRule = Rule(matchType: .process, pattern: "com.colliderli.iina", routeId: direct.id, order: 1)
        c.rules = [directRule]
        rm.config = c
        await learnOne()
        XCTAssertEqual(appRoutes().map(\.source), [AppRouteSource.source(for: directRule.id.uuidString)])
        // A VPN rule for the same app, ahead of the Direct one: IINA's flows follow the VPN now.
        rm.config.rules = [Rule(matchType: .process, pattern: "com.colliderli.iina", routeId: vpn.id, order: 0), directRule]
        await engine.syncForTests()
        XCTAssertTrue(appRoutes().isEmpty, "a shadowed rule's route goes at once, not after the idle expiry")
        XCTAssertEqual(helper.removedIPs, ["151.101.1.1"])
    }

    func testReachableDirectMatchersLeaveOutAFullyShadowedRule() {
        let m = { (id: String, kind: AppMatcher.Kind, pattern: String, direct: Bool) in
            AppMatcher(ruleID: id, kind: kind, pattern: pattern, egress: direct ? .direct(interface: nil) : .vpnDefault)
        }
        let policy = FlowPolicy(generation: 1, matchers: [
            m("vpnApp", .bundleID, "com.example", false),
            m("child", .bundleID, "com.example.player", true),      // under an earlier bundle id
            m("same", .bundleID, "com.example", true),              // the same pattern
            m("name", .executableName, "player", true),             // another kind: per process
            m("other", .bundleID, "org.other", true),
        ])
        XCTAssertEqual(AppRoutesEngine.reachableDirectMatchers(policy).map(\.ruleID), ["name", "other"])
    }

    func testCustomWithNoDirectRuleIsNoApps() async {
        var c = Config()
        c.schemaVersion = 2
        c.routingMode = .custom
        c.flowEngine = rm.config.flowEngine
        let vpn = Route(name: "VPN", egress: .vpnDefault)
        c.routes = [vpn]
        c.rules = [Rule(matchType: .process, pattern: "com.colliderli.iina", routeId: vpn.id, order: 0)]
        rm.config = c
        engine.routesApplied()
        await engine.syncForTests()
        XCTAssertEqual(engine.state, .noApps(.noDirectRule))
    }

    func testServingStates() {
        XCTAssertEqual(AppRoutesState.off.servingState, .off)
        XCTAssertEqual(AppRoutesState.waitingForHelper.servingState, .starting)
        XCTAssertEqual(AppRoutesState.noNetwork.servingState, .starting)
        XCTAssertEqual(AppRoutesState.waitingForRoutes.servingState, .starting)
        XCTAssertEqual(AppRoutesState.waitingForVPN.servingState, .active)
        XCTAssertEqual(AppRoutesState.noApps(.allOff).servingState, .active)
        XCTAssertEqual(AppRoutesState.active.servingState, .active)
        XCTAssertEqual(AppRoutesState.paused(.killSwitch).servingState, .paused(.killSwitch))
    }

    /// The guarded delete's apply-kill stamp: set at submission when the helper may write (our
    /// route through the gateway, or an add still out that may install it after the read), taken
    /// back when the reply kept every route it could have deleted, never set for a no-op.
    func testTheGuardedDeleteIsStampedOnlyWhenItMayWrite() async {
        defer {
            rm.appDeleteTableForTests = nil
            rm.pendingAppKernelAdds["151.101.9.2"] = nil
            rm.lastKernelBurstAtForTests = nil
        }
        rm.appDeleteTableForTests = { [helper] in helper!.table }
        helper.ours = ["151.101.9.1": gw]
        helper.keepOnce = ["151.101.9.1"]
        rm.lastKernelBurstAtForTests = nil
        // Stamped before the reply (a drop seen during the call counts); kept without a write (a
        // wildcard answered from it since its last drain): the stamp goes back.
        var stampedDuring: Date?
        helper.duringRemove = { [unowned self] in stampedDuring = self.rm.lastKernelBurstAtForTests }
        _ = await rm.removeAppRoutesTracked(["151.101.9.1"], gateway: gw, via: helper)
        XCTAssertNotNil(stampedDuring, "a possible write was not stamped before the reply")
        XCTAssertNil(rm.lastKernelBurstAtForTests, "a delete the helper kept counted as a write")
        // Removed: a write, stamped before the reply.
        stampedDuring = nil
        helper.duringRemove = { [unowned self] in stampedDuring = self.rm.lastKernelBurstAtForTests }
        _ = await rm.removeAppRoutesTracked(["151.101.9.1"], gateway: gw, via: helper)
        XCTAssertNotNil(stampedDuring)
        XCTAssertNotNil(rm.lastKernelBurstAtForTests)
        // A failed delete was written: the stamp stays.
        rm.lastKernelBurstAtForTests = nil
        helper.ours["151.101.9.1"] = gw
        helper.stuck = ["151.101.9.1"]
        _ = await rm.removeAppRoutesTracked(["151.101.9.1"], gateway: gw, via: helper)
        XCTAssertNotNil(rm.lastKernelBurstAtForTests, "a failed delete, which was written, was not counted")
        helper.stuck = []
        helper.ours["151.101.9.1"] = nil
        // No route of ours now and nothing in flight: no write.
        rm.lastKernelBurstAtForTests = nil
        _ = await rm.removeAppRoutesTracked(["151.101.9.1"], gateway: gw, via: helper)
        XCTAssertNil(rm.lastKernelBurstAtForTests)
        // An add still out for the address may install it after the read: stamped, and kept.
        rm.pendingAppKernelAdds["151.101.9.2"] = gw
        helper.duringRemove = { [helper, gw] in helper!.ours["151.101.9.2"] = gw }
        _ = await rm.removeAppRoutesTracked(["151.101.9.2"], gateway: gw, via: helper)
        XCTAssertNotNil(rm.lastKernelBurstAtForTests, "a delete racing an add in flight was not counted")
    }

    /// Two overlapping guarded deletes the helper both keeps: neither leaves a stamp, whichever
    /// reply comes first (the second must not go back to the first one's withdrawn stamp).
    func testOverlappingNoOpGuardedDeletesLeaveNoStamp() async {
        defer {
            rm.appDeleteTableForTests = nil
            rm.lastKernelBurstAtForTests = nil
            helper.keepOnce = []
        }
        rm.appDeleteTableForTests = { [helper] in helper!.table }
        helper.ours = ["151.101.9.3": gw]
        helper.keepOnce = ["151.101.9.3"]
        rm.lastKernelBurstAtForTests = nil
        var release = false
        var secondIn = false
        var second: Task<Void, Never>?
        helper.duringRemove = { [unowned self] in
            // The first call is out: a second starts and stays out past the first reply.
            self.helper.duringRemove = { secondIn = true; while !release { await Task.yield() } }
            second = Task { @MainActor in _ = await self.rm.removeAppRoutesTracked(["151.101.9.3"], gateway: self.gw, via: self.helper) }
            while !secondIn { await Task.yield() }
        }
        _ = await rm.removeAppRoutesTracked(["151.101.9.3"], gateway: gw, via: helper)
        // The second is kept without a write too.
        helper.keepOnce = ["151.101.9.3"]
        release = true
        await second?.value
        XCTAssertNil(rm.lastKernelBurstAtForTests, "an overlapping no-op went back to a withdrawn stamp")
    }

    // MARK: - Ledger: launch adoption and cleanup

    private func seedLedger(_ entries: [(rule: String, ip: String, seen: Date)],
                            gateways: [String: String]? = nil, pending: [String: String]? = nil) throws {
        var ledger = WildcardLedger()
        for e in entries { ledger.record(e.ip, suffix: e.rule, at: e.seen) }
        ledger.gateways = gateways
        ledger.pendingGateways = pending
        try ledger.save(to: ledgerURL)
        engine = makeEngine()
    }

    func testTheLastRunsRouteThroughTheCurrentGatewayIsAdopted() async throws {
        helper.ours = ["151.101.1.1": gw, "151.101.1.2": "192.168.1.1"]
        try seedLedger([(iinaID.uuidString, "151.101.1.1", clock), (iinaID.uuidString, "151.101.1.2", clock)])
        await activate()
        XCTAssertEqual(appRoutes().map(\.destination), ["151.101.1.1"])
        // The other gateway's is cleaned up by the guarded delete through its own gateway.
        for _ in 0..<20 where helper.ours["151.101.1.2"] != nil { await Task.yield() }
        XCTAssertNil(helper.ours["151.101.1.2"])
        XCTAssertEqual(helper.removes.first?.gateway, "192.168.1.1")
        XCTAssertTrue(engine.launchLedgerHandled)
    }

    /// Another program changed our route in place (another gateway, our tag kept): the row says
    /// which gateway we installed, so the launch cleanup forgets the row and leaves the route.
    func testALastRunsRouteAnotherProgramMovedToAnotherGatewayIsLeftAlone() async throws {
        helper.ours = ["151.101.1.2": "192.168.1.1"]
        try seedLedger([(iinaID.uuidString, "151.101.1.2", clock)], gateways: ["151.101.1.2": gw])
        await activate()
        for _ in 0..<20 where !engine.launchLedgerHandled { await Task.yield() }
        XCTAssertTrue(engine.launchLedgerHandled)
        XCTAssertTrue(helper.removes.isEmpty, "the cleanup deleted a route another program changed")
        XCTAssertEqual(helper.ours["151.101.1.2"], "192.168.1.1")
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertNil(engine.ledger.seen[iinaID.uuidString]?["151.101.1.2"])
        XCTAssertNil(WildcardLedger.load(from: ledgerURL).gateways, "the gateway outlived its row")

        // The startup sweep of a later launch keeps it while it still goes there.
        XCTAssertEqual(WildcardLedger.load(from: ledgerURL).relinquished, ["151.101.1.2": "192.168.1.1"])
        XCTAssertTrue(engine.sweepKeeps(table: helper.table).contains("151.101.1.2"),
                      "the startup sweep would delete another program's route")
        // Moved again (G2 to G3), tag kept: still not ours, still kept, the gateway followed.
        helper.ours["151.101.1.2"] = "192.168.1.7"
        XCTAssertTrue(engine.sweepKeeps(table: helper.table).contains("151.101.1.2"),
                      "a second move made the startup sweep delete another program's route")
        XCTAssertEqual(WildcardLedger.load(from: ledgerURL).relinquished, ["151.101.1.2": "192.168.1.7"])
        // Gone: no longer kept, and forgotten.
        helper.ours["151.101.1.2"] = nil
        XCTAssertFalse(engine.sweepKeeps(table: helper.table).contains("151.101.1.2"))
        XCTAssertNil(WildcardLedger.load(from: ledgerURL).relinquished)
    }

    /// Another program changes a live per-app route in place (another gateway, our tag kept): the
    /// maintenance forgets the entry without a delete and records the address as relinquished, so
    /// the next launch's startup sweep keeps it. One that simply went is not recorded.
    func testALiveRouteAnotherProgramMovedIsRelinquished() async {
        await activate()
        connections = [conn("151.101.1.1"), conn("151.101.1.4")]
        await engine.tickForTests()
        XCTAssertEqual(appRoutes().count, 2)
        connections = []
        helper.ours["151.101.1.1"] = "192.168.1.7"
        helper.ours["151.101.1.4"] = nil
        await engine.maintenanceForTests()
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertTrue(helper.removes.isEmpty, "a route another program changed was deleted")
        XCTAssertEqual(engine.ledger.relinquished, ["151.101.1.1": "192.168.1.7"], "a gone route was recorded, or a moved one was not")
        XCTAssertTrue(engine.sweepKeeps(table: helper.table).contains("151.101.1.1"))
    }

    /// A teardown whose guarded delete the helper keeps because another program moved the route
    /// (our tag, another gateway): the entry goes without a delete, and the address is recorded as
    /// relinquished first, so the next launch's startup sweep keeps the route.
    func testATeardownThatFindsAMovedRouteRelinquishesIt() async {
        await learnOne()
        helper.ours["151.101.1.1"] = "192.168.1.7"
        rm.isVPNConnected = false
        await engine.syncForTests()
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertEqual(helper.ours["151.101.1.1"], "192.168.1.7", "another program's route was deleted")
        XCTAssertEqual(engine.ledger.relinquished, ["151.101.1.1": "192.168.1.7"])
        XCTAssertTrue(engine.sweepKeeps(table: helper.table).contains("151.101.1.1"))
    }

    /// An add still out for the address does not stop the record: if it fails, the startup sweep
    /// still keeps the other program's route.
    func testAMovedRouteIsRelinquishedWithAnAddStillOut() async {
        await learnOne()
        helper.ours["151.101.1.1"] = "192.168.1.7"
        rm.pendingKernelAdds = ["151.101.1.1"]
        defer { rm.pendingKernelAdds = [] }
        await engine.maintenanceForTests()
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertTrue(helper.removes.isEmpty)
        XCTAssertEqual(engine.ledger.relinquished, ["151.101.1.1": "192.168.1.7"])
        // The add fails: nothing clears the record, and the sweep keeps the route.
        rm.pendingKernelAdds = []
        XCTAssertTrue(engine.sweepKeeps(table: helper.table).contains("151.101.1.1"))
    }

    /// A listed entry of ours at the address through the recorded gateway does not clear the
    /// record: the tag cannot tell our route from another program's, so the startup sweep keeps it
    /// (an error toward leaving a route, never toward deleting another program's).
    func testARelinquishedRouteIsKeptEvenWithAListedEntryThroughTheSameGateway() async {
        await learnOne()
        helper.ours["151.101.1.1"] = "192.168.1.7"
        await engine.maintenanceForTests()
        XCTAssertEqual(engine.ledger.relinquished, ["151.101.1.1": "192.168.1.7"])
        rm.activeRoutes.append(RouteManager.ActiveRoute(destination: "151.101.1.1", gateway: "192.168.1.7",
                                                        source: "listed.example.org", timestamp: clock))
        defer { rm.activeRoutes.removeAll { $0.source == "listed.example.org" } }
        await engine.maintenanceForTests()
        XCTAssertEqual(engine.ledger.relinquished, ["151.101.1.1": "192.168.1.7"], "a stale listed entry cleared the protection")
        XCTAssertTrue(engine.sweepKeeps(table: helper.table).contains("151.101.1.1"))
    }

    /// Moved onto an interface route (a VPN client's link gateway), our tag kept: relinquished
    /// with that interface, so the startup sweep keeps it too.
    func testALiveRouteMovedOntoAnInterfaceIsRelinquished() async {
        await learnOne("151.101.1.5")
        helper.ours["151.101.1.5"] = nil
        let link = RouteKernel.KernelRoute(destination: WildcardIPv4.parse("151.101.1.5")!, prefix: nil, gatewayAddress: nil,
                                           gatewayInterfaceIndex: UInt16(if_nametoindex("lo0")),
                                           flags: Int32(RTF_UP | RTF_STATIC | RTF_HOST | RTF_PROTO1))
        engine.kernelTable = { [helper] in helper!.table + [link] }
        await engine.maintenanceForTests()
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertTrue(helper.removes.isEmpty)
        XCTAssertEqual(engine.ledger.relinquished, ["151.101.1.5": "iface:lo0"])
        XCTAssertTrue(engine.sweepKeeps(table: helper.table + [link]).contains("151.101.1.5"),
                      "the startup sweep would delete a route moved onto an interface")
    }

    /// A relinquished route moved on to the current gateway: a listed app's connection to it does
    /// not claim it (an add would find it in place), so turning Routes off cannot delete it. Once
    /// it has gone, a fresh install goes ahead and the address is ours again.
    func testARelinquishedRouteIsNotClaimedByALaterConnection() async throws {
        helper.ours = ["151.101.1.1": gw]
        try seedLedger([(iinaID.uuidString, "151.101.1.1", clock)], gateways: ["151.101.1.1": "192.168.1.9"])
        await activate()
        for _ in 0..<20 where !engine.launchLedgerHandled { await Task.yield() }
        XCTAssertEqual(engine.ledger.relinquished, ["151.101.1.1": gw])
        connections = [conn("151.101.1.1")]
        await engine.tickForTests()
        XCTAssertTrue(helper.adds.isEmpty, "an add claimed another program's route in place")
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertEqual(engine.ledger.relinquished, ["151.101.1.1": gw])
        // Gone: learned afresh, ours again.
        helper.ours["151.101.1.1"] = nil
        await engine.tickForTests()
        XCTAssertEqual(helper.adds, [["151.101.1.1"]])
        XCTAssertEqual(appRoutes().map(\.destination), ["151.101.1.1"])
        XCTAssertNil(engine.ledger.relinquished)
    }

    /// Many relinquished addresses whose routes are all still there: none is evicted, so the
    /// startup sweep keeps every one; the ones whose route has gone are the only ones forgotten.
    func testRelinquishedAddressesAreNeverEvictedWhileTheirRoutesRemain() async throws {
        let ips = (0..<1100).map { "151.\(101 + $0 / 250).\($0 % 250).9" }
        for ip in ips { helper.ours[ip] = "192.168.1.1" }
        try seedLedger(ips.map { (iinaID.uuidString, $0, clock) },
                       gateways: Dictionary(uniqueKeysWithValues: ips.map { ($0, gw) }))
        await activate()
        for _ in 0..<200 where !engine.launchLedgerHandled { await Task.yield() }
        XCTAssertTrue(engine.launchLedgerHandled)
        XCTAssertTrue(helper.removes.isEmpty)
        XCTAssertEqual(WildcardLedger.load(from: ledgerURL).relinquished?.count, ips.count, "a live exemption was evicted")
        helper.ours[ips[0]] = nil
        let keep = engine.sweepKeeps(table: helper.table)
        XCTAssertTrue(Set(ips.dropFirst()).isSubset(of: keep), "the startup sweep would delete another program's route")
        XCTAssertFalse(keep.contains(ips[0]))
        XCTAssertEqual(WildcardLedger.load(from: ledgerURL).relinquished?.count, ips.count - 1)
    }

    /// A crash after the add but before the confirmation's save: the row names the old gateway
    /// and the add's own is pending. The route through the pending gateway is still ours.
    func testALastRunsRouteThroughItsPendingGatewayIsCleanedUp() async throws {
        helper.ours = ["151.101.1.2": "192.168.1.1"]
        try seedLedger([(iinaID.uuidString, "151.101.1.2", clock)], gateways: ["151.101.1.2": "192.168.1.9"],
                       pending: ["151.101.1.2": "192.168.1.1"])
        await activate()
        for _ in 0..<20 where helper.ours["151.101.1.2"] != nil { await Task.yield() }
        XCTAssertNil(helper.ours["151.101.1.2"], "the cleanup left our own route")
        XCTAssertEqual(helper.removes.first?.gateway, "192.168.1.1")
        XCTAssertNil(engine.ledger.relinquished)
    }

    /// The add's gateway is on disk before the add, apart from the confirmed one, and becomes
    /// the confirmed one when the add succeeds.
    func testAnInstallSavesItsPendingGatewayBeforeTheAdd() async {
        var onDiskDuringAdd: WildcardLedger?
        helper.duringAdd = { [unowned self] in onDiskDuringAdd = WildcardLedger.load(from: self.ledgerURL) }
        await learnOne()
        XCTAssertEqual(onDiskDuringAdd?.pendingGateways?["151.101.1.1"], gw)
        XCTAssertNil(onDiskDuringAdd?.gateways?["151.101.1.1"], "the add's gateway was recorded as confirmed before the add")
        XCTAssertEqual(engine.ledger.gateways?["151.101.1.1"], gw)
        XCTAssertNil(engine.ledger.pendingGateways?["151.101.1.1"])
    }

    func testTheLastRunsRoutesAreCleanedUpWhenRoutesIsOff() async throws {
        helper.ours = ["151.101.1.1": gw]
        try seedLedger([(iinaID.uuidString, "151.101.1.1", clock)])
        rm.config.flowEngine = rm.config.flowEngine.switched(false)
        engine.routesApplied()
        await engine.syncForTests()
        for _ in 0..<20 where helper.ours["151.101.1.1"] != nil { await Task.yield() }
        XCTAssertNil(helper.ours["151.101.1.1"])
        XCTAssertTrue(engine.ledger.seen.isEmpty)
    }

    func testTheLastRunsRoutesAreCleanedUpAtLaunchWithNoVPNBeforeAnyApply() async throws {
        helper.ours = ["151.101.1.1": gw]
        try seedLedger([(iinaID.uuidString, "151.101.1.1", clock)])
        rm.isVPNConnected = false
        // No routesApplied(): a launch with no VPN applies nothing.
        await engine.syncForTests()
        XCTAssertEqual(engine.state, .waitingForVPN)
        XCTAssertNil(helper.ours["151.101.1.1"], "the guarded delete took the leftover")
        XCTAssertTrue(engine.ledger.seen.isEmpty)
    }

    func testBeforeTheFirstApplyWithTheVPNUpTheLastRunsRoutesWaitToBeAdopted() async throws {
        helper.ours = ["151.101.1.1": gw]
        try seedLedger([(iinaID.uuidString, "151.101.1.1", clock)])
        await engine.syncForTests()
        XCTAssertEqual(engine.state, .waitingForRoutes)
        XCTAssertEqual(helper.ours["151.101.1.1"], gw, "kept for the apply's pass")
        await activate()
        XCTAssertEqual(appRoutes().map(\.destination), ["151.101.1.1"])
    }

    func testAShadowedOnlyDirectRuleIsNoApps() async {
        var c = Config()
        c.schemaVersion = 2
        c.routingMode = .custom
        c.flowEngine = rm.config.flowEngine
        let direct = Route(name: "Direct", egress: .direct)
        let vpn = Route(name: "VPN", egress: .vpnDefault)
        c.routes = [direct, vpn]
        c.rules = [Rule(matchType: .process, pattern: "com.colliderli", routeId: vpn.id, order: 0),
                   Rule(matchType: .process, pattern: "com.colliderli.iina", routeId: direct.id, order: 1)]
        rm.config = c
        engine.routesApplied()
        await engine.syncForTests()
        XCTAssertEqual(engine.state, .noApps(.noDirectRule))
        XCTAssertEqual(PerAppSwitch.appRules(config: c), 0)
        XCTAssertEqual(PerAppSwitch.noAppsCause(config: c), .noDirectRule)
    }

    func testCleanupLeavesAnAddressAListedRouteHolds() async throws {
        helper.ours = ["151.101.1.1": "192.168.1.1"]
        rm.activeRoutes = [RouteManager.ActiveRoute(destination: "151.101.1.1", gateway: gw, source: "cdn.example", timestamp: clock)]
        try seedLedger([(iinaID.uuidString, "151.101.1.1", clock)])
        await activate()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(helper.removes.isEmpty)
    }

    func testTooOldOrUnknownRulesAreNotAdopted() async throws {
        helper.ours = ["151.101.1.1": gw, "151.101.1.3": gw]
        try seedLedger([(iinaID.uuidString, "151.101.1.1", clock.addingTimeInterval(-AppRoutesEngine.unownedCap - 10)),
                        (UUID().uuidString, "151.101.1.3", clock)])
        await activate()
        XCTAssertTrue(appRoutes().isEmpty)
        for _ in 0..<20 where !helper.ours.isEmpty { await Task.yield() }
        XCTAssertTrue(helper.ours.isEmpty)
    }

    func testTheStartupSweepKeepsOnlyWantedRecentLedgerAddresses() throws {
        try seedLedger([(iinaID.uuidString, "151.101.1.1", clock),
                        (iinaID.uuidString, "151.101.1.2", clock.addingTimeInterval(-AppRoutesEngine.unownedCap - 10)),
                        (UUID().uuidString, "151.101.1.3", clock)])
        XCTAssertEqual(engine.ledgerDestinations(config: rm.config), ["151.101.1.1"])
        var off = rm.config
        off.flowEngine = off.flowEngine.switched(false)
        XCTAssertEqual(engine.ledgerDestinations(config: off), [])
    }

    func testTheLedgerIsSavedOwnerOnly() async throws {
        await learnOne()
        engine.saveLedgerForTests()
        let mode = try FileManager.default.attributesOfItem(atPath: ledgerURL.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertNotNil(WildcardLedger.load(from: ledgerURL).seen[iinaID.uuidString]?["151.101.1.1"])
    }

    // MARK: - Fix round: pending adds, launch cleanup, re-checks, retries

    func testATeardownSweepsAnAddWhoseAnswerAndRemovalBothFailed() async {
        await activate()
        connections = [conn("151.101.1.1")]
        helper.answerAdds = false
        helper.answerRemoves = false
        await engine.tickForTests()
        XCTAssertEqual(rm.pendingAppKernelAdds, ["151.101.1.1": gw])
        rm.isVPNConnected = false
        await engine.syncForTests()
        XCTAssertEqual(rm.pendingAppKernelAdds, ["151.101.1.1": gw], "still unanswered: kept for the next try")
        XCTAssertTrue(engine.retryScheduled)
        helper.answerRemoves = true
        await engine.syncForTests()
        XCTAssertTrue(rm.pendingAppKernelAdds.isEmpty)
        XCTAssertNil(helper.ours["151.101.1.1"], "taken out on the switch-off path, not only by Remove All Routes")
    }

    func testMaintenanceSweepsAStalePendingAddSoTheAddressIsLearnedAgain() async {
        await activate()
        connections = [conn("151.101.1.1")]
        helper.answerAdds = false
        helper.answerRemoves = false
        await engine.tickForTests()
        helper.answerAdds = true
        helper.answerRemoves = true
        helper.adds = []
        await engine.tickForTests()
        XCTAssertTrue(helper.adds.isEmpty, "pending: refused as already routed")
        await engine.maintenanceForTests()
        XCTAssertTrue(rm.pendingAppKernelAdds.isEmpty)
        clock = clock.addingTimeInterval(60)
        await engine.tickForTests()
        XCTAssertEqual(helper.adds, [["151.101.1.1"]], "learned again after the sweep")
    }

    func testThePendingSweepKeepsAnAddressWhoseDeleteFailed() async {
        await activate()
        connections = [conn("151.101.1.1")]
        helper.answerAdds = false
        helper.answerRemoves = false
        await engine.tickForTests()
        helper.answerRemoves = true
        helper.stuck = ["151.101.1.1"]
        rm.isVPNConnected = false
        await engine.syncForTests()
        XCTAssertEqual(rm.pendingAppKernelAdds, ["151.101.1.1": gw], "kept and still ours: tracking is not lost")
        helper.stuck = []
        await engine.syncForTests()
        XCTAssertTrue(rm.pendingAppKernelAdds.isEmpty)
    }

    func testLaunchCleanupWaitsForTheHelperAndKeepsTheLedgerUntilTheRouteIsGone() async throws {
        helper.ours = ["151.101.1.1": gw]
        try seedLedger([(iinaID.uuidString, "151.101.1.1", clock)])
        rm.config.flowEngine = rm.config.flowEngine.switched(false)
        helper.isReadyForAppRoutes = false
        engine.routesApplied()
        await engine.syncForTests()
        XCTAssertEqual(engine.state, .off)
        XCTAssertTrue(helper.removes.isEmpty, "no removal without a ready helper")
        XCTAssertFalse(engine.launchLedgerHandled)
        XCTAssertNotNil(WildcardLedger.load(from: ledgerURL).seen[iinaID.uuidString]?["151.101.1.1"], "the file keeps it")

        helper.isReadyForAppRoutes = true
        helper.answerRemoves = false
        await engine.syncForTests()
        XCTAssertEqual(helper.removes.count, 1)
        XCTAssertFalse(engine.launchLedgerHandled)
        XCTAssertTrue(engine.retryScheduled)
        XCTAssertNotNil(engine.ledger.seen[iinaID.uuidString]?["151.101.1.1"], "no answer: kept for the retry")

        helper.answerRemoves = true
        helper.stuck = ["151.101.1.1"]
        await engine.syncForTests()
        XCTAssertFalse(engine.launchLedgerHandled, "kept and still ours")
        XCTAssertNotNil(engine.ledger.seen[iinaID.uuidString]?["151.101.1.1"])

        helper.stuck = []
        await engine.syncForTests()
        XCTAssertTrue(engine.launchLedgerHandled)
        XCTAssertNil(helper.ours["151.101.1.1"])
        XCTAssertTrue(engine.ledger.seen.isEmpty)
        XCTAssertTrue(WildcardLedger.load(from: ledgerURL).seen.isEmpty)
    }

    func testRoutesTurnedOffDuringThePolicyReadStandsOff() async {
        await learnOne()
        engine.policyInput = { [unowned self] in
            self.rm.config.flowEngine = self.rm.config.flowEngine.switched(false)
            return FlowPolicyCompiler.Input(config: self.rm.config, paused: false, killSwitchActive: false,
                                            physicalInterface: "en0", tunnelOwnerTeams: [])
        }
        await engine.syncForTests()
        assertTornDown(.off)
    }

    func testAKillSwitchDuringThePassNeverGoesActive() async {
        engine.routesApplied()
        var once = true
        engine.resolvers = { [unowned self] in
            if once {
                once = false
                self.rm.vpnKillSwitch = VPNKillSwitch(name: nil, includeAllNetworks: true, enforceRoutes: false, excludeLocalNetworks: false)
            }
            return self.scutil
        }
        await engine.syncForTests()
        for _ in 0..<50 where engine.state != .paused(.killSwitch) { await Task.yield() }
        XCTAssertEqual(engine.state, .paused(.killSwitch))
        XCTAssertNotEqual(engine.state, .active)
    }

    func testRoutesTurnedOffDuringThePassNeverGoesActive() async {
        engine.routesApplied()
        var once = true
        engine.resolvers = { [unowned self] in
            if once {
                once = false
                self.rm.config.flowEngine = self.rm.config.flowEngine.switched(false)
            }
            return self.scutil
        }
        await engine.syncForTests()
        for _ in 0..<50 where engine.state != .off { await Task.yield() }
        XCTAssertEqual(engine.state, .off)
    }

    func testAPendingReconnectApplyWaitsForRoutes() async {
        await learnOne()
        reconnecting = true
        await engine.syncForTests()
        assertTornDown(.waitingForRoutes)
        reconnecting = false
        await engine.syncForTests()
        XCTAssertEqual(engine.state, .active)
    }

    func testADroppedRuleWhoseRemovalFailsKeepsItsLedgerEntryAndRetries() async {
        await learnOne()
        helper.answerRemoves = false
        rm.config.bypassApps[0].enabled = false
        rm.config.bypassApps[1].enabled = true
        await engine.syncForTests()
        XCTAssertEqual(appRoutes().map(\.destination), ["151.101.1.1"], "still in the kernel, still tracked")
        XCTAssertNotNil(engine.ledger.seen[iinaID.uuidString]?["151.101.1.1"], "the ledger keeps it for a crash")
        XCTAssertTrue(engine.retryScheduled)
        helper.answerRemoves = true
        await engine.syncForTests()
        XCTAssertTrue(appRoutes().isEmpty)
        XCTAssertNil(engine.ledger.seen[iinaID.uuidString]?["151.101.1.1"])
    }

    func testARefusedRouteWhoseRemovalFailsRetries() async {
        await learnOne("34.1.1.1")
        helper.answerRemoves = false
        rm.activeRoutes.append(RouteManager.ActiveRoute(destination: "34.0.0.0/8", gateway: "10.8.0.1", source: "corp", timestamp: clock))
        await engine.syncForTests()
        XCTAssertTrue(appRoutes().contains { $0.destination == "34.1.1.1" })
        XCTAssertTrue(engine.retryScheduled)
        helper.answerRemoves = true
        await engine.syncForTests()
        XCTAssertFalse(appRoutes().contains { $0.destination == "34.1.1.1" })
    }

    func testAFailedDirectPathWhoseRemovalFailsIsRemovedOnTheRetry() async {
        await learnOne()
        helper.answerRemoves = false
        connections = [conn("151.101.1.1", state: 2, direct: true)]
        for _ in 0..<5 {
            clock = clock.addingTimeInterval(5)
            await engine.tickForTests()
        }
        XCTAssertEqual(appRoutes().count, 1)
        XCTAssertTrue(engine.retryScheduled)
        helper.answerRemoves = true
        connections = []
        await engine.syncForTests()
        XCTAssertTrue(appRoutes().isEmpty, "the backed-off route goes on the retry's pass")
        XCTAssertNil(helper.ours["151.101.1.1"])
    }

    func testMaintenanceRunsNoNetstatWithNothingHeld() async {
        await activate()
        await engine.maintenanceForTests()
        XCTAssertEqual(netstatRuns, 0)
        connections = [conn("151.101.1.1")]
        await engine.tickForTests()
        await engine.maintenanceForTests()
        XCTAssertEqual(netstatRuns, 1)
    }
}
