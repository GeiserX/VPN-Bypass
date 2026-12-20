// AppSocketSweepTests.swift
// The Routes method's socket classifier (issue #297, design B.3), over synthetic `socket_fdinfo`:
// which TCP states learn, connected UDP, IPv4-mapped IPv6, native IPv6, no-address sockets, DNS
// ports, and the direct vs via-VPN split by local address. Plus a live smoke test of the libproc
// walk on this process's own sockets, gated by VPNB_LIVE_NETWORK.

import Darwin
import XCTest
@testable import VPNBypassCore

final class AppSocketSweepTests: XCTestCase {
    private let physical: Set<UInt32> = [WildcardIPv4.parse("192.168.1.20")!]

    private func v4(_ s: String) -> UInt32 { WildcardIPv4.parse(s)! }

    private func mapped(_ s: String) -> in6_addr {
        var a = in6_addr()
        let bytes: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF] + {
            let v = WildcardIPv4.parse(s)!
            return [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]
        }()
        withUnsafeMutableBytes(of: &a) { raw in for (i, b) in bytes.enumerated() { raw[i] = b } }
        return a
    }

    private func native6(_ last: UInt8) -> in6_addr {
        var a = in6_addr()
        withUnsafeMutableBytes(of: &a) { raw in
            raw[0] = 0x26; raw[1] = 0x06; raw[15] = last
        }
        return a
    }

    private enum Family { case v4(String, String), mapped(String, String), v6(in6_addr) }

    private func ini(_ family: Family, port: UInt16) -> in_sockinfo {
        var ini = in_sockinfo()
        ini.insi_fport = Int32(port.bigEndian)
        switch family {
        case .v4(let f, let l):
            ini.insi_vflag = UInt8(INI_IPV4)
            ini.insi_faddr.ina_46.i46a_addr4.s_addr = v4(f).bigEndian
            ini.insi_laddr.ina_46.i46a_addr4.s_addr = v4(l).bigEndian
        case .mapped(let f, let l):
            ini.insi_vflag = UInt8(INI_IPV6)
            ini.insi_faddr.ina_6 = mapped(f)
            ini.insi_laddr.ina_6 = mapped(l)
        case .v6(let f):
            ini.insi_vflag = UInt8(INI_IPV6)
            ini.insi_faddr.ina_6 = f
        }
        return ini
    }

    private func tcp(_ state: Int32, _ family: Family, port: UInt16 = 443, soState: Int16 = 0) -> socket_fdinfo {
        var info = socket_fdinfo()
        info.psi.soi_kind = Int32(SOCKINFO_TCP)
        info.psi.soi_protocol = IPPROTO_TCP
        info.psi.soi_state = soState
        info.psi.soi_proto.pri_tcp.tcpsi_state = state
        info.psi.soi_proto.pri_tcp.tcpsi_ini = ini(family, port: port)
        return info
    }

    private func udp(_ family: Family, port: UInt16 = 443) -> socket_fdinfo {
        var info = socket_fdinfo()
        info.psi.soi_kind = Int32(SOCKINFO_IN)
        info.psi.soi_protocol = IPPROTO_UDP
        info.psi.soi_proto.pri_in = ini(family, port: port)
        return info
    }

    private func classify(_ info: socket_fdinfo) -> AppSocketSweep.Connection? {
        AppSocketSweep.classify(info, pid: 42, physicalAddrs: physical)
    }

    // MARK: - TCP states

    func testTCPStatesLearnInUseOrAreDropped() {
        let path = Family.v4("151.101.1.1", "10.8.0.2")
        for state: Int32 in 2...5 {
            let c = classify(tcp(state, path))
            XCTAssertEqual(c?.remote, "151.101.1.1", "state \(state)")
            XCTAssertEqual(c?.learns, true, "state \(state) learns")
        }
        for state: Int32 in 6...9 {
            let c = classify(tcp(state, path))
            XCTAssertEqual(c?.remote, "151.101.1.1", "state \(state) keeps the route in use")
            XCTAssertEqual(c?.learns, false, "state \(state) does not learn")
        }
        XCTAssertNil(classify(tcp(0, path)), "CLOSED")
        XCTAssertNil(classify(tcp(1, path)), "LISTEN")
        XCTAssertNil(classify(tcp(10, path)), "TIME_WAIT")
    }

    // MARK: - Connections another transparent proxy carries (#297, design M1)

    /// `soi_state` of a flow-divert socket as read live on macOS 26 under a transparent proxy:
    /// non-blocking and connecting, non-blocking and connected, and after the flow closed.
    private let divertConnecting: Int16 = 0x104
    private let divertConnected: Int16 = 0x102
    private let closedForGood: Int16 = 0x2130

    func testAConnectedSocketAnotherProxyCarriesIsReadAsEstablished() {
        let c = classify(tcp(0, .v4("80.249.99.148", "10.8.0.2"), port: 80, soState: divertConnected))
        XCTAssertEqual(c?.remote, "80.249.99.148")
        XCTAssertEqual(c?.proxied, true)
        XCTAssertEqual(c?.learns, true, "its server is learned, as an ESTABLISHED one is")
        XCTAssertEqual(c?.proto, .tcp(state: AppSocketSweep.tcpEstablished), "in use, as ESTABLISHED")
        XCTAssertEqual(c?.isEstablished, false, "never evidence for the direct-path check")
        XCTAssertEqual(c?.isSynSent, false)
        XCTAssertEqual(c?.direct, false, "the local address the routing table gave it is a tunnel's")
        let routed = classify(tcp(0, .v4("80.249.99.148", "192.168.1.20"), port: 80, soState: divertConnected))
        XCTAssertEqual(routed?.direct, true, "once its route is in, the lookup gives the physical address")
    }

    func testAConnectingSocketAnotherProxyCarriesIsReadAsSynSent() {
        let c = classify(tcp(0, .v4("80.249.99.148", "192.168.1.20"), port: 80, soState: divertConnecting))
        XCTAssertEqual(c?.remote, "80.249.99.148")
        XCTAssertEqual(c?.proxied, true)
        XCTAssertEqual(c?.learns, true)
        XCTAssertEqual(c?.proto, .tcp(state: AppSocketSweep.tcpSynSent))
        XCTAssertEqual(c?.isSynSent, false, "the other proxy may be waiting on its proxy server, not on this path")
        XCTAssertEqual(c?.isEstablished, false)
    }

    func testAClosedSocketStaysDroppedWhatEverItsAddress() {
        let path = Family.v4("80.249.99.148", "192.168.1.20")
        XCTAssertNil(classify(tcp(0, path, soState: closedForGood)), "disconnected after the flow ended")
        XCTAssertNil(classify(tcp(0, path, soState: 0x100)), "neither connecting nor connected")
        XCTAssertNil(classify(tcp(0, path, soState: divertConnected | Int16(SOI_S_ISDISCONNECTED))),
                     "disconnected wins over a connected bit")
        XCTAssertNil(classify(tcp(1, path, soState: divertConnected)), "a listener is never a carried flow")
        XCTAssertNil(classify(tcp(10, path, soState: divertConnected)), "nor TIME_WAIT")
    }

    func testTheOtherRulesStillApplyToACarriedSocket() {
        XCTAssertNil(classify(tcp(0, .v4("1.1.1.1", "192.168.1.20"), port: 853, soState: divertConnected)), "DNS over TLS")
        let noAddress = classify(tcp(0, .v4("0.0.0.0", "192.168.1.20"), soState: divertConnected))
        XCTAssertEqual(noAddress?.unaddressed, true)
        XCTAssertEqual(noAddress?.proxied, true)
        XCTAssertNil(noAddress?.remote)
        let v6 = classify(tcp(0, .v6(native6(7)), soState: divertConnected))
        XCTAssertEqual(v6?.ipv6, true, "native IPv6 is counted, never routed")
        XCTAssertNil(v6?.remote)
        let mapped = classify(tcp(0, .mapped("151.101.1.1", "192.168.1.20"), soState: divertConnected))
        XCTAssertEqual(mapped?.remote, "151.101.1.1")
        XCTAssertEqual(mapped?.proxied, true)
    }

    func testTheKernelsOwnTCPIsNeverFlaggedProxied() {
        for state: Int32 in 2...9 {
            let c = classify(tcp(state, .v4("151.101.1.1", "192.168.1.20"), soState: divertConnected))
            XCTAssertEqual(c?.proxied, false, "state \(state)")
            XCTAssertEqual(c?.proto, .tcp(state: state), "state \(state) is kept as the kernel reports it")
        }
        var u = udp(.v4("142.250.1.1", "192.168.1.20"))
        u.psi.soi_state = divertConnected
        XCTAssertEqual(classify(u)?.proxied, false)
    }

    func testRawReadsTheSocketState() {
        XCTAssertEqual(AppSocketSweep.raw(tcp(0, .v4("80.249.99.148", "192.168.1.20"), soState: divertConnecting)).soState, divertConnecting)
        XCTAssertEqual(AppSocketSweep.proxiedState(divertConnected), AppSocketSweep.tcpEstablished)
        XCTAssertEqual(AppSocketSweep.proxiedState(divertConnecting), AppSocketSweep.tcpSynSent)
        XCTAssertNil(AppSocketSweep.proxiedState(closedForGood))
        XCTAssertNil(AppSocketSweep.proxiedState(0))
    }

    // MARK: - UDP

    func testConnectedUDPLearnsAndUnconnectedUDPIsDropped() {
        let quic = classify(udp(.v4("142.250.1.1", "192.168.1.20")))
        XCTAssertEqual(quic?.remote, "142.250.1.1")
        XCTAssertEqual(quic?.learns, true)
        XCTAssertEqual(quic?.direct, true)
        XCTAssertNil(classify(udp(.v4("0.0.0.0", "0.0.0.0"), port: 0)), "an unconnected socket has no peer")
    }

    // MARK: - Families

    func testAV4MappedAddressIsIPv4() {
        let c = classify(tcp(4, .mapped("151.101.1.1", "192.168.1.20")))
        XCTAssertEqual(c?.remote, "151.101.1.1")
        XCTAssertEqual(c?.ipv6, false)
        XCTAssertEqual(c?.direct, true)
    }

    func testNativeIPv6IsCountedAndNeverRouted() {
        let c = classify(tcp(4, .v6(native6(1))))
        XCTAssertEqual(c?.ipv6, true)
        XCTAssertNil(c?.remote)
        XCTAssertEqual(c?.unaddressed, false)
    }

    func testAConnectedSocketWithNoForeignAddressIsUnaddressed() {
        let c = classify(tcp(4, .v4("0.0.0.0", "192.168.1.20")))
        XCTAssertEqual(c?.unaddressed, true)
        XCTAssertNil(c?.remote)
        let udp6 = classify(udp(.v6(in6_addr()), port: 443))
        XCTAssertEqual(udp6?.unaddressed, true)
    }

    // MARK: - Ports and paths

    func testDNSAndDNSOverTLSAreSkipped() {
        XCTAssertNil(classify(udp(.v4("1.1.1.1", "192.168.1.20"), port: 53)))
        XCTAssertNil(classify(tcp(4, .v4("1.1.1.1", "192.168.1.20"), port: 53)))
        XCTAssertNil(classify(tcp(4, .v4("1.1.1.1", "192.168.1.20"), port: 853)))
        XCTAssertNotNil(classify(tcp(4, .v4("1.1.1.1", "192.168.1.20"), port: 443)))
    }

    func testTheLocalAddressTellsDirectFromViaVPN() {
        XCTAssertEqual(classify(tcp(4, .v4("151.101.1.1", "192.168.1.20")))?.direct, true)
        XCTAssertEqual(classify(tcp(4, .v4("151.101.1.1", "10.8.0.2")))?.direct, false, "opened through the tunnel before its route")
    }

    func testOtherSocketKindsAreIgnored() {
        var info = socket_fdinfo()
        info.psi.soi_kind = Int32(SOCKINFO_UN)
        XCTAssertNil(classify(info))
        var raw = udp(.v4("151.101.1.1", "192.168.1.20"))
        raw.psi.soi_protocol = IPPROTO_ICMP
        XCTAssertNil(classify(raw))
    }

    func testSynSentAndEstablishedFlags() {
        let syn = classify(tcp(2, .v4("151.101.1.1", "192.168.1.20")))
        XCTAssertEqual(syn?.isSynSent, true)
        XCTAssertEqual(syn?.isEstablished, false)
        XCTAssertEqual(classify(tcp(4, .v4("151.101.1.1", "192.168.1.20")))?.isEstablished, true)
    }

    // MARK: - Identities

    func testAnAppleBinarysIdentityIsReadAndAMissingFileIsUnreadable() async {
        let identities = AppProcessIdentities()
        let id = await identities.identity(path: "/usr/bin/true")
        XCTAssertFalse(id.unreadable)
        XCTAssertEqual(id.signingID, "com.apple.true")
        XCTAssertNil(id.team)
        let missing = await identities.identity(path: "/nonexistent/\(UUID().uuidString)")
        XCTAssertTrue(missing.unreadable)
    }

    func testTheIdentityIsCachedUnderPathModificationAndInode() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ids-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("tool")
        try Data("a".utf8).write(to: file)
        let counter = Counter()
        let identities = AppProcessIdentities(read: { _ in counter.bump(); return .init(signingID: "x", team: nil) })
        _ = await identities.identity(path: file.path)
        _ = await identities.identity(path: file.path)
        XCTAssertEqual(counter.value, 1, "same path, mtime and inode: cached")

        // Touched: a new modification time, same inode.
        let inode = try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int
        let fixed = Date(timeIntervalSince1970: 1_800_000_000)   // whole seconds: copied exactly below
        try FileManager.default.setAttributes([.modificationDate: fixed], ofItemAtPath: file.path)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int, inode)
        _ = await identities.identity(path: file.path)
        XCTAssertEqual(counter.value, 2, "a new mtime is read again")

        // Replaced: another inode at the same path, with the same modification time.
        let other = dir.appendingPathComponent("tool.new")
        try Data("b".utf8).write(to: other)
        try FileManager.default.setAttributes([.modificationDate: fixed], ofItemAtPath: other.path)
        _ = rename(other.path, file.path)
        XCTAssertNotEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int, inode)
        _ = await identities.identity(path: file.path)
        XCTAssertEqual(counter.value, 3, "a new inode is read again")
        _ = await identities.identity(path: file.path)
        XCTAssertEqual(counter.value, 3)
    }

    // MARK: - Live (S5)

    /// This process connects to a listener of its own on loopback, and the sweep must see the
    /// connection. Prints the median time of a process scan and of a socket walk.
    func testLiveSweepSeesOwnConnection() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VPNB_LIVE_NETWORK"] != nil, "set VPNB_LIVE_NETWORK=1")
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listener, 0)
        defer { close(listener) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        XCTAssertEqual(withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, len) } }, 0)
        XCTAssertEqual(Darwin.listen(listener, 4), 0)
        XCTAssertEqual(withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &len) } }, 0)
        let client = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(client) }
        XCTAssertEqual(withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(client, $0, len) } }, 0)
        let accepted = Darwin.accept(listener, nil, nil)
        defer { close(accepted) }

        let own = AppSocketSweep.connections(of: [getpid()], physicalAddrs: [])
        XCTAssertTrue(own.unreadable.isEmpty)
        XCTAssertTrue(own.rows.contains { $0.remote == "127.0.0.1" && $0.isEstablished }, "own loopback connection seen")

        var scans: [Double] = []
        var walks: [Double] = []
        var cache: [AppSocketSweep.PathKey: String] = [:]
        var rows: [AppSocketSweep.ProcessRow] = []
        for _ in 0..<15 {
            let t0 = DispatchTime.now().uptimeNanoseconds
            let r = AppSocketSweep.processes(cache: cache)
            cache = r.cache
            rows = r.rows
            let t1 = DispatchTime.now().uptimeNanoseconds
            _ = AppSocketSweep.connections(of: rows.filter { $0.uid == getuid() }.map(\.pid).prefix(20).map { $0 }, physicalAddrs: [])
            let t2 = DispatchTime.now().uptimeNanoseconds
            scans.append(Double(t1 - t0) / 1e6)
            walks.append(Double(t2 - t1) / 1e6)
        }
        XCTAssertFalse(rows.contains { $0.pid == getpid() }, "our own pid is skipped")
        XCTAssertGreaterThan(rows.count, 10)
        scans.sort()
        walks.sort()
        print("S5: \(rows.count) processes; median scan \(String(format: "%.2f", scans[scans.count / 2])) ms, "
              + "median socket walk of 20 same-uid pids \(String(format: "%.2f", walks[walks.count / 2])) ms")
    }

    /// Design M1, live: the real libproc walk over a process whose connection another transparent
    /// proxy carries. Set VPNB_LIVE_PROXIED_PID to such a process (for example the NE spike's
    /// `spike-fetch --download` with its policy pushed) and VPNB_LIVE_PROXIED_IP to its server.
    func testLiveSweepSeesAConnectionAnotherProxyCarries() throws {
        let env = ProcessInfo.processInfo.environment
        guard let pidText = env["VPNB_LIVE_PROXIED_PID"], let pid = pid_t(pidText), let ip = env["VPNB_LIVE_PROXIED_IP"] else {
            throw XCTSkip("set VPNB_LIVE_PROXIED_PID and VPNB_LIVE_PROXIED_IP")
        }
        let seen = AppSocketSweep.connections(of: [pid], physicalAddrs: AppSocketSweep.physicalAddresses(interface: nil))
        XCTAssertTrue(seen.unreadable.isEmpty)
        let carried = seen.rows.filter { $0.remote == ip }
        print("M1: \(carried.count) connection(s) to \(ip): \(carried.map { "proxied \($0.proxied) \($0.proto) direct \($0.direct)" })")
        XCTAssertTrue(carried.contains { $0.proxied && $0.learns }, "the carried connection is seen and learns")
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    func bump() { lock.lock(); n += 1; lock.unlock() }
}
