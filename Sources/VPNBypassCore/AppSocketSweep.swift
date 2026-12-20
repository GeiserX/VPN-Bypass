// AppSocketSweep.swift
// The Routes method's view of running processes and their sockets, read with libproc as the user
// the app runs as. No root: same-uid descriptor lists are readable, and the app is not sandboxed.
// Processes of other users or of the system are not readable and are counted as such.
// Design: docs/design/PER-APP-ROUTES-METHOD.md, B.2 and B.3. Loop pattern: TunnelOwnership.sweep.

import Darwin
import Foundation

struct AppSocketSweep {
    struct ProcessRow: Equatable, Sendable {
        var pid: pid_t
        /// The process's start time in microseconds, so a reused pid reads as another process.
        var start: UInt64
        var uid: uid_t
        var path: String
    }

    struct Connection: Equatable, Sendable {
        enum Proto: Equatable, Sendable {
            case tcp(state: Int32)
            case udp
        }

        var pid: pid_t
        var proto: Proto
        /// IPv4 dotted; nil for IPv6 or no address.
        var remote: String?
        var ipv6: Bool
        /// Connected, but the foreign address is 0: a flow-divert socket that carries no address
        /// (another transparent proxy). Nothing is routed for it.
        var unaddressed: Bool
        /// The local address is one of the physical interface's: the connection goes around the VPN.
        var direct: Bool
        /// Another app's transparent proxy carries it (flow divert): `proto` then reads as SYN_SENT
        /// while it connects and ESTABLISHED once connected, so it learns and keeps its route in use.
        /// The proxy dials the remote itself; a direct dial follows the routing table, so a route for
        /// the remote takes it around the VPN.
        var proxied = false
        /// Present on rows returned by the live libproc walk. Synthetic classifier rows may omit
        /// these fields; the engine's production seam always supplies them.
        var processStart: UInt64 = 0
        var processPath: String = ""

        /// A connection to this remote makes it worth a route: TCP SYN_SENT, SYN_RECEIVED,
        /// ESTABLISHED or CLOSE_WAIT, or connected UDP.
        var learns: Bool {
            switch proto {
            case .udp: return true
            case .tcp(let state): return (2...5).contains(state)
            }
        }

        /// For the direct-path check, which fails towards the VPN (design M1). A proxied socket still
        /// connecting counts as a dial that has not got through, so a server only proxied dials reach
        /// still goes back to the VPN when its direct path fails; a proxied socket that is connected
        /// never proves the path, since the other proxy may have opened the flow before its own dial.
        var isSynSent: Bool { proto == .tcp(state: AppSocketSweep.tcpSynSent) }
        var isEstablished: Bool { !proxied && proto == .tcp(state: AppSocketSweep.tcpEstablished) }
    }

    /// The fields `classify` reads, apart from `socket_fdinfo`, so the decision is plain data.
    struct RawSocket: Equatable, Sendable {
        enum Kind: Equatable, Sendable { case tcp(state: Int32), udp, other }
        var kind: Kind
        /// `INI_IPV4` / `INI_IPV6` bits of `insi_vflag`.
        var vflag: UInt8
        /// Host byte order; 0 when not IPv4 (or the IPv4 inside a v4-mapped IPv6 address).
        var foreign4: UInt32
        var local4: UInt32
        /// Foreign IPv6 address is not all zeros (meaningful only for native IPv6).
        var foreign6NonZero: Bool
        /// The foreign IPv6 address is v4-mapped (`::ffff:a.b.c.d`).
        var foreign6Mapped: Bool
        var local6Mapped: Bool
        /// Host byte order.
        var foreignPort: UInt16
        /// `soi_state`: the `SOI_S_*` bits of the socket's state.
        var soState: Int16 = 0
    }

    static let tcpSynSent: Int32 = 2
    static let tcpEstablished: Int32 = 4
    /// A public resolver is shared by every app: DNS and DNS over TLS are never routed.
    static let skippedPorts: Set<UInt16> = [53, 853]

    // MARK: - Processes

    struct PathKey: Hashable, Sendable {
        var pid: pid_t
        var start: UInt64
    }

    /// Every process but our own, with its uid, start time and executable path. The path is read
    /// on every scan. A process can exec a different binary without changing either pid or start.
    static func processes(cache: [PathKey: String] = [:]) -> (rows: [ProcessRow], cache: [PathKey: String]) {
        let byteCount = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard byteCount > 0 else { return ([], cache) }
        let capacity = Int(byteCount) / MemoryLayout<pid_t>.size + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let filled = pids.withUnsafeMutableBufferPointer { buf in
            proc_listpids(UInt32(PROC_ALL_PIDS), 0, buf.baseAddress, Int32(capacity * MemoryLayout<pid_t>.size))
        }
        guard filled > 0 else { return ([], cache) }
        let count = min(Int(filled) / MemoryLayout<pid_t>.size, capacity)
        let own = getpid()
        var rows: [ProcessRow] = []
        var next: [PathKey: String] = [:]
        rows.reserveCapacity(count)
        for index in 0..<count {
            let pid = pids[index]
            guard pid > 0, pid != own else { continue }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { continue }
            let start = UInt64(info.pbi_start_tvsec) &* 1_000_000 &+ UInt64(info.pbi_start_tvusec)
            let key = PathKey(pid: pid, start: start)
            let path = executablePath(of: pid)
            next[key] = path
            rows.append(ProcessRow(pid: pid, start: start, uid: info.pbi_uid, path: path))
        }
        return (rows, next)
    }

    private static func executablePath(of pid: pid_t) -> String {
        // PROC_PIDPATHINFO_MAXSIZE is a macro Swift does not import; 4×PATH_MAX is its value.
        var buffer = [CChar](repeating: 0, count: 4 * Int(PATH_MAX))
        let written = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return written > 0 ? String(cString: buffer) : ""
    }

    // MARK: - Sockets

    /// The TCP and UDP connections of the listed process identities. A process whose pid, start
    /// time, uid or executable path changes during the walk is dropped in full, so a reused pid
    /// can never contribute sockets to the old rule.
    static func connections(of processes: [ProcessRow], physicalAddrs: Set<UInt32>) -> (rows: [Connection], unreadable: Set<pid_t>) {
        var rows: [Connection] = []
        var unreadable: Set<pid_t> = []
        for process in processes {
            let pid = process.pid
            guard processIdentityMatches(process) else { continue }
            let fdSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard fdSize > 0 else {
                // Still running (or not ours to signal): it is there, but its list is not readable.
                if kill(pid, 0) == 0 || errno == EPERM { unreadable.insert(pid) }
                continue
            }
            let fdCapacity = Int(fdSize) + MemoryLayout<proc_fdinfo>.size * 32
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: fdCapacity / MemoryLayout<proc_fdinfo>.size)
            let fdFilled = fds.withUnsafeMutableBufferPointer { buf in
                proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buf.baseAddress, Int32(fdCapacity))
            }
            guard fdFilled > 0 else {
                if kill(pid, 0) == 0 || errno == EPERM { unreadable.insert(pid) }
                continue
            }
            let fdCount = min(Int(fdFilled) / MemoryLayout<proc_fdinfo>.size, fds.count)
            var processRows: [Connection] = []
            for fdIndex in 0..<fdCount where fds[fdIndex].proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
                var info = socket_fdinfo()
                let size = Int32(MemoryLayout<socket_fdinfo>.size)
                guard proc_pidfdinfo(pid, fds[fdIndex].proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size else { continue }
                if var row = classify(info, pid: pid, physicalAddrs: physicalAddrs) {
                    row.processStart = process.start
                    row.processPath = process.path
                    processRows.append(row)
                }
            }
            guard processIdentityMatches(process) else { continue }
            rows += processRows
        }
        return (rows, unreadable)
    }

    /// Compatibility overload for callers that only need a best-effort live walk. The Routes
    /// engine uses the identity-carrying overload above.
    static func connections(of pids: [pid_t], physicalAddrs: Set<UInt32>) -> (rows: [Connection], unreadable: Set<pid_t>) {
        let processes = pids.compactMap { processRow(of: $0) }
        return connections(of: processes, physicalAddrs: physicalAddrs)
    }

    private static func processRow(of pid: pid_t) -> ProcessRow? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        let start = UInt64(info.pbi_start_tvsec) &* 1_000_000 &+ UInt64(info.pbi_start_tvusec)
        return ProcessRow(pid: pid, start: start, uid: info.pbi_uid, path: executablePath(of: pid))
    }

    private static func processIdentityMatches(_ expected: ProcessRow) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(expected.pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
        let start = UInt64(info.pbi_start_tvsec) &* 1_000_000 &+ UInt64(info.pbi_start_tvusec)
        guard start == expected.start, info.pbi_uid == expected.uid else { return false }
        return executablePath(of: expected.pid) == expected.path
    }

    /// One socket, as the Routes method sees it; nil for one it ignores (not TCP or UDP, a TCP
    /// listener, closed or in TIME_WAIT, unconnected UDP, DNS).
    static func classify(_ info: socket_fdinfo, pid: pid_t, physicalAddrs: Set<UInt32>) -> Connection? {
        classify(raw(info), pid: pid, physicalAddrs: physicalAddrs)
    }

    static func raw(_ info: socket_fdinfo) -> RawSocket {
        let psi = info.psi
        let kind: RawSocket.Kind
        let ini: in_sockinfo
        if psi.soi_kind == Int32(SOCKINFO_TCP) {
            kind = .tcp(state: psi.soi_proto.pri_tcp.tcpsi_state)
            ini = psi.soi_proto.pri_tcp.tcpsi_ini
        } else if psi.soi_kind == Int32(SOCKINFO_IN), psi.soi_protocol == IPPROTO_UDP {
            kind = .udp
            ini = psi.soi_proto.pri_in
        } else {
            return RawSocket(kind: .other, vflag: 0, foreign4: 0, local4: 0, foreign6NonZero: false,
                             foreign6Mapped: false, local6Mapped: false, foreignPort: 0, soState: psi.soi_state)
        }
        let f6 = bytes(ini.insi_faddr.ina_6)
        let l6 = bytes(ini.insi_laddr.ina_6)
        let f6Mapped = isV4Mapped(f6)
        let l6Mapped = isV4Mapped(l6)
        let isV4 = ini.insi_vflag & UInt8(INI_IPV4) != 0
        let foreign4 = isV4 ? UInt32(bigEndian: ini.insi_faddr.ina_46.i46a_addr4.s_addr)
            : (f6Mapped ? v4(fromMapped: f6) : 0)
        let local4 = isV4 ? UInt32(bigEndian: ini.insi_laddr.ina_46.i46a_addr4.s_addr)
            : (l6Mapped ? v4(fromMapped: l6) : 0)
        return RawSocket(kind: kind, vflag: ini.insi_vflag, foreign4: foreign4, local4: local4,
                         foreign6NonZero: f6.contains { $0 != 0 }, foreign6Mapped: f6Mapped, local6Mapped: l6Mapped,
                         foreignPort: UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_fport)),
                         soState: psi.soi_state)
    }

    /// The pure decision of B.3.
    static func classify(_ s: RawSocket, pid: pid_t, physicalAddrs: Set<UInt32>) -> Connection? {
        let proto: Connection.Proto
        var proxied = false
        switch s.kind {
        case .other:
            return nil
        case .tcp(let state):
            if state == 0, let carried = proxiedState(s.soState) {
                // Another transparent proxy (Proxifier, say) took the flow: the kernel's TCP never
                // runs for it, so its state stays CLOSED while the socket connects and carries data.
                proto = .tcp(state: carried)
                proxied = true
            } else {
                // LISTEN (1), CLOSED (0), TIME_WAIT (10): no peer in use.
                guard (2...9).contains(state) else { return nil }
                proto = .tcp(state: state)
            }
        case .udp:
            proto = .udp
        }
        if Self.skippedPorts.contains(s.foreignPort) { return nil }
        let isV4 = s.vflag & UInt8(INI_IPV4) != 0
        let isV6 = !isV4 && s.vflag & UInt8(INI_IPV6) != 0
        guard isV4 || isV6 else { return nil }
        let mapped = isV6 && s.foreign6Mapped
        if isV4 || mapped {
            if s.foreign4 == 0 {
                // Unconnected UDP has no peer at all; a connected socket with no address is a
                // flow-divert socket.
                if case .udp = proto, s.foreignPort == 0 { return nil }
                return Connection(pid: pid, proto: proto, remote: nil, ipv6: false, unaddressed: true, direct: false, proxied: proxied)
            }
            return Connection(pid: pid, proto: proto, remote: WildcardIPv4.dotted(s.foreign4), ipv6: false,
                              unaddressed: false, direct: physicalAddrs.contains(s.local4), proxied: proxied)
        }
        // Native IPv6: counted, never routed.
        if !s.foreign6NonZero {
            if case .udp = proto, s.foreignPort == 0 { return nil }
            return Connection(pid: pid, proto: proto, remote: nil, ipv6: false, unaddressed: true, direct: false, proxied: proxied)
        }
        return Connection(pid: pid, proto: proto, remote: nil, ipv6: true, unaddressed: false, direct: false, proxied: proxied)
    }

    /// The TCP state a CLOSED socket stands for when another transparent proxy carries it: SYN_SENT
    /// while it connects, ESTABLISHED once connected. nil for a socket that is really closed (its
    /// `so_state` says disconnected, or neither connecting nor connected). Seen live on macOS 26
    /// under a `NETransparentProxyProvider`: 0x104 connecting, 0x102 connected, 0x2130 after close.
    static func proxiedState(_ soState: Int16) -> Int32? {
        guard soState & Int16(SOI_S_ISDISCONNECTED) == 0 else { return nil }
        if soState & Int16(SOI_S_ISCONNECTED) != 0 { return tcpEstablished }
        if soState & Int16(SOI_S_ISCONNECTING) != 0 { return tcpSynSent }
        return nil
    }

    private static func bytes(_ a: in6_addr) -> [UInt8] {
        withUnsafeBytes(of: a) { Array($0) }
    }

    private static func isV4Mapped(_ b: [UInt8]) -> Bool {
        b.count == 16 && b[0..<10].allSatisfy { $0 == 0 } && b[10] == 0xFF && b[11] == 0xFF
    }

    private static func v4(fromMapped b: [UInt8]) -> UInt32 {
        UInt32(b[12]) << 24 | UInt32(b[13]) << 16 | UInt32(b[14]) << 8 | UInt32(b[15])
    }

    // MARK: - The physical interface's addresses

    /// The IPv4 addresses of `interface` (host byte order). With no interface known, those of
    /// every interface that is not a tunnel or loopback.
    static func physicalAddresses(interface: String?) -> Set<UInt32> {
        var result: Set<UInt32> = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return result }
        defer { freeifaddrs(head) }
        let tunnelPrefixes = ["utun", "ipsec", "ppp", "lo", "tun", "tap", "gif", "stf", "awdl", "llw", "bridge", "anpi"]
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let sa = entry.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            if let interface {
                guard name == interface else { continue }
            } else if tunnelPrefixes.contains(where: { name.hasPrefix($0) }) {
                continue
            }
            let addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            result.insert(UInt32(bigEndian: addr))
        }
        return result
    }
}
