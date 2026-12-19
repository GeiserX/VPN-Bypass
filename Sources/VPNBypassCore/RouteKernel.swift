// RouteKernel.swift
// Pure construction and parsing of routing-socket (PF_ROUTE) messages, shared between the app
// and the privileged helper, and unit-tested from the app test target.
//
// WHY THIS EXISTS — the traced root cause of the VPN instability this app used to trigger was
// not route *writes* in steady state (the corporate client debounces those and demonstrably
// tolerates hundreds); it was starving the client's periodic gateway-route *read*, whose
// timeout the client misreads as "my gateway route was removed" and tears the tunnel down.
// That starvation has two forms, both closed here:
//   1. SUBPROCESS CONTENTION (v3): every `/sbin/route` invocation is a fork+exec that opens
//      its own routing socket and blocks with no timeout; stacked invocations starved other
//      processes' route operations. Fixed by writing rt_msghdr structs to one owned socket —
//      no forks, one in-flight request, errno straight from write(2).
//   2. RECEIVE-BUFFER OVERFLOW (v4.6 follow-up): every RTM write, failed ones included, is
//      broadcast to every open routing socket, and the kernel silently DROPS messages for a
//      socket whose small receive buffer is full. An uninterrupted several-hundred-message
//      batch can therefore swallow the reply of a concurrent `route -n get` request/reply
//      exchange — observed live as the VPN client's read timing out seconds after our batch,
//      exactly while it was re-checking its gateway after a restore. Fixed by WritePacer
//      (end of this file): a short pause every few dozen writes bounds any listener's
//      backlog to well under one buffer.
//
// Layout notes that differ from other BSDs (the classic porting traps):
//   - sockaddr alignment inside a routing message is FOUR bytes on macOS, not sizeof(long).
//   - the netmask sockaddr is TRIMMED: sa_len covers only up to the last non-zero byte
//     (255.255.255.0 → sa_len 7), and host routes omit the netmask entirely and set RTF_HOST.
//   - sockaddrs follow the header positionally in RTA bit order: DST, GATEWAY, NETMASK.
// All struct layouts and constants come from the SDK via `import Darwin` — nothing is
// hand-computed.

import Foundation
import Darwin

public enum RouteKernel {

    // MARK: - Specs

    /// Where a route sends traffic.
    public enum Gateway: Equatable, Sendable {
        /// Next hop by IPv4 address ("192.168.1.1").
        case address(String)
        /// Direct interface route (`route add -interface`), by kernel interface index.
        case interfaceIndex(UInt16)
    }

    /// One route to install or remove, already validated by the caller.
    public struct Spec: Equatable, Sendable {
        public let destination: String   // "1.2.3.4" or "10.0.0.0/8" when isNetwork
        public let gateway: Gateway
        public let isNetwork: Bool
        /// A block (`RTF_REJECT`): a packet to the destination fails at once with "no route to
        /// host" instead of leaving. VPN Only holds its listed addresses this way while the VPN
        /// is down (`blockSpec`).
        public let reject: Bool
        /// The interface index an interface-scoped route (`route add -ifscope`) is bound to,
        /// nil for an ordinary route. Sets `RTF_IFSCOPE` and `rtm_index`; a delete names it too,
        /// so it takes the scoped route and leaves the unscoped one with the same destination.
        public let ifscope: UInt16?

        public init(destination: String, gateway: Gateway, isNetwork: Bool, reject: Bool = false, ifscope: UInt16? = nil) {
            self.destination = destination
            self.gateway = gateway
            self.isNetwork = isNetwork
            self.reject = reject
            self.ifscope = ifscope
        }
    }

    /// The default route scoped to one interface: what `route -n add -ifscope <iface> default
    /// <gateway>` writes. Per-app routing's scoped default (R12, `ScopedDefaultRoute`).
    public static func scopedDefaultSpec(interfaceIndex: UInt16, gateway: String) -> Spec {
        Spec(destination: "0.0.0.0/0", gateway: .address(gateway), isNetwork: true, ifscope: interfaceIndex)
    }

    /// The block for `destination`: a reject route to 127.0.0.1, which is what
    /// `route add -host <dest> 127.0.0.1 -reject` writes (flags UGHRS). A network form takes
    /// the same "/32 is a host" reading as the helper's delete.
    public static func blockSpec(destination: String) -> Spec {
        let isNetwork = destination.contains("/") && !destination.hasSuffix("/32")
        return Spec(destination: destination, gateway: .address("127.0.0.1"), isNetwork: isNetwork, reject: true)
    }

    // MARK: - Message construction

    /// Routing-socket sockaddr alignment on macOS. Four bytes — NOT sizeof(long); copying the
    /// 8-byte ROUNDUP from FreeBSD/OpenBSD examples silently misaligns every sockaddr.
    public static func roundup(_ n: Int) -> Int {
        n > 0 ? (n + 3) & ~3 : 4
    }

    /// Builds a complete RTM_ADD / RTM_DELETE / RTM_CHANGE message for `spec`.
    ///
    /// Every route this app creates is tagged `RTF_PROTO1` — the ownership marker that lets a
    /// startup sweep identify OUR routes in a plain table dump with no journal, and lets any
    /// third party attribute them. (`RTF_PROTO3` must never be used: it is the kernel's own
    /// `RTPRF_OURS` garbage-collection marker and inviting the kernel to expire our routes.)
    ///
    /// Returns nil only for an unparseable destination/gateway (caller validated, so this is
    /// defense in depth).
    public static func message(type: Int32, seq: Int32, spec: Spec) -> Data? {
        let (dstIP, prefix): (UInt32, Int?)
        if spec.isNetwork {
            guard let cidr = RouteCIDR.parse(spec.destination),
                  let net = ipv4ToUInt32(cidr.network) else { return nil }
            (dstIP, prefix) = (net, cidr.prefixLength)
        } else {
            // Accept an accidental "/32" spelling of a host.
            let bare = spec.destination.hasSuffix("/32")
                ? String(spec.destination.dropLast(3)) : spec.destination
            guard let host = ipv4ToUInt32(bare) else { return nil }
            (dstIP, prefix) = (host, nil)
        }

        var flags: Int32 = RTF_UP | RTF_STATIC | RTF_PROTO1
        if spec.reject { flags |= RTF_REJECT }
        if spec.ifscope != nil { flags |= RTF_IFSCOPE }
        var addrs: Int32 = RTA_DST | RTA_GATEWAY
        var gatewayData: Data

        switch spec.gateway {
        case .address(let ip):
            guard let gw = ipv4ToUInt32(ip) else { return nil }
            flags |= RTF_GATEWAY
            gatewayData = sockaddrInData(gw)
        case .interfaceIndex(let index):
            // Direct interface route: gateway is an AF_LINK sockaddr naming the interface,
            // and RTF_GATEWAY must NOT be set.
            gatewayData = sockaddrDLData(index: index)
        }

        var maskData: Data? = nil
        if let prefix {
            addrs |= RTA_NETMASK
            maskData = trimmedMaskData(prefix: prefix)
        } else {
            flags |= RTF_HOST
        }

        // RTM_DELETE identifies the route by destination (+mask); a gateway is unnecessary and
        // a mismatched one can make the delete miss.
        if type == RTM_DELETE {
            addrs &= ~RTA_GATEWAY
            gatewayData = Data()
        }

        var hdr = rt_msghdr()
        hdr.rtm_version = u_char(RTM_VERSION)
        hdr.rtm_type = u_char(type)
        hdr.rtm_flags = flags
        hdr.rtm_addrs = addrs
        hdr.rtm_seq = seq
        // rtm_pid is stamped by the kernel; rtm_index only matters for RTF_IFSCOPE, where it
        // names the interface the route is scoped to.
        if let ifscope = spec.ifscope { hdr.rtm_index = u_short(ifscope) }

        var body = Data()
        body.append(paddedSockaddr(sockaddrInData(dstIP)))
        if !gatewayData.isEmpty { body.append(paddedSockaddr(gatewayData)) }
        if let maskData { body.append(paddedSockaddr(maskData)) }

        hdr.rtm_msglen = u_short(MemoryLayout<rt_msghdr>.size + body.count)
        var out = withUnsafeBytes(of: &hdr) { Data($0) }
        out.append(body)
        return out
    }

    // MARK: - Table parsing (NET_RT_DUMP)

    /// One route as read back from the kernel.
    public struct KernelRoute: Equatable, Sendable {
        public let destination: UInt32       // network byte order host value (big-endian semantics)
        public let prefix: Int?              // nil = host route
        public let gatewayAddress: UInt32?   // set when the gateway is an AF_INET next hop
        public let gatewayInterfaceIndex: UInt16?  // set when the gateway is AF_LINK
        public let flags: Int32
        /// `rtm_index`: the interface the route leaves on, and for an `RTF_IFSCOPE` route the
        /// interface it is scoped to. 0 when unknown.
        public var interfaceIndex: UInt16 = 0

        public var isOurs: Bool { flags & RTF_PROTO1 != 0 }
        /// A default route (0.0.0.0/0), scoped or not. A default can come back from the dump
        /// with no netmask sockaddr, which the parser reads as a host, so the host flag decides.
        public var isDefault: Bool { destination == 0 && flags & RTF_HOST == 0 && (prefix ?? 0) == 0 }
        public var isScoped: Bool { flags & RTF_IFSCOPE != 0 }
        public var isHost: Bool { prefix == nil }
        /// One of our VPN Only blocks (`blockSpec`): tagged by us and rejecting.
        public var isOurBlock: Bool { isOurs && flags & RTF_REJECT != 0 }

        /// Dotted-quad plus optional /prefix, matching the app's destination strings.
        public var destinationString: String {
            let d = dotted(destination)
            if let prefix { return "\(d)/\(prefix)" }
            return d
        }
    }

    /// Parses the raw bytes of a `sysctl NET_RT_DUMP` (AF_INET) into routes.
    ///
    /// This read is SILENT — it broadcasts nothing to routing-socket listeners and forks
    /// nothing, unlike `route -n get`, which does both once per destination. One dump replaces
    /// hundreds of per-route reads.
    public static func parseTable(_ data: Data) -> [KernelRoute] {
        var routes: [KernelRoute] = []
        var offset = 0
        let hdrSize = MemoryLayout<rt_msghdr>.size

        while offset + hdrSize <= data.count {
            let hdr: rt_msghdr = data.withUnsafeBytes { raw in
                raw.loadUnaligned(fromByteOffset: offset, as: rt_msghdr.self)
            }
            let msglen = Int(hdr.rtm_msglen)
            guard msglen >= hdrSize, offset + msglen <= data.count else { break }
            defer { offset += msglen }

            guard hdr.rtm_version == u_char(RTM_VERSION) else { continue }

            var cursor = offset + hdrSize
            let end = offset + msglen
            var dst: UInt32? = nil
            var gwAddr: UInt32? = nil
            var gwIndex: UInt16? = nil
            var maskPrefix: Int? = nil
            var sawMask = false

            // Sockaddrs are positional in RTA bit order.
            for bit in 0..<31 {
                let rta = Int32(1) << bit
                guard hdr.rtm_addrs & rta != 0 else { continue }
                guard cursor < end else { break }
                let saLen = Int(data[cursor])
                let family = cursor + 1 < end ? data[cursor + 1] : 0
                let advance = roundup(saLen)

                switch rta {
                case RTA_DST:
                    dst = readIPv4(data, at: cursor, saLen: saLen)
                case RTA_GATEWAY:
                    if family == u_char(AF_INET) {
                        gwAddr = readIPv4(data, at: cursor, saLen: saLen)
                    } else if family == u_char(AF_LINK), saLen >= 4 {
                        // sockaddr_dl: sdl_index at offset 2 (little-endian in memory).
                        gwIndex = UInt16(data[cursor + 2]) | (UInt16(data[cursor + 3]) << 8)
                    }
                case RTA_NETMASK:
                    sawMask = true
                    maskPrefix = prefixFromTrimmedMask(data, at: cursor, saLen: saLen)
                default:
                    break
                }
                cursor += advance
            }

            guard let dst else { continue }
            let isHost = hdr.rtm_flags & RTF_HOST != 0 || !sawMask
            routes.append(KernelRoute(
                destination: dst,
                prefix: isHost ? nil : maskPrefix,
                gatewayAddress: gwAddr,
                gatewayInterfaceIndex: gwIndex,
                flags: hdr.rtm_flags,
                interfaceIndex: UInt16(hdr.rtm_index)
            ))
        }
        return routes
    }

    /// Whether a table entry may be compared against a route we are about to install.
    ///
    /// Every exclusion here is a way the snapshot could otherwise answer "already correct"
    /// about a DIFFERENT route than the one being installed — which silently skips a needed
    /// write and leaves the bypass not working, with no error anywhere.
    ///
    /// - `RTF_WASCLONED`: kernel-minted clone of a parent route, expires on its own.
    /// - `RTF_LLINFO`: an ARP entry, not a route. It carries an AF_LINK gateway and shares a
    ///   destination with real routes, so it can shadow one in a destination-keyed index.
    /// - `RTF_IFSCOPE`: bound to one interface, so it does NOT serve ordinary unbound traffic
    ///   and is invisible to the lookups our routes must win. It shares the destination string
    ///   with the unscoped route (this machine carries a scoped default alongside the real
    ///   one), so without this it would overwrite the entry we actually needed to compare.
    /// - `RTF_REJECT` / `RTF_BLACKHOLE`: placeholders that drop traffic rather than carry it.
    /// - not `RTF_UP`: a down route carries nothing.
    public static func isComparableEntry(_ flags: Int32) -> Bool {
        flags & RTF_UP != 0
            && flags & RTF_WASCLONED == 0
            && flags & RTF_LLINFO == 0
            && flags & RTF_IFSCOPE == 0
            && flags & RTF_REJECT == 0
            && flags & RTF_BLACKHOLE == 0
    }

    /// The helper's index of the live table by destination string, for deciding how to install
    /// a route (`installStep`): every comparable entry, plus our own blocks.
    ///
    /// The blocks have to be in it. `isComparableEntry` leaves reject routes out, so a block was
    /// invisible here and an install over it went ADD, got EEXIST, and fell back to RTM_CHANGE.
    /// XNU's RTM_CHANGE rewrites the gateway and keeps the flags: measured on macOS 26.6 with
    /// `route add -reject` then `route change`, the entry read UGHRS with the new gateway and
    /// still refused every packet. The VPN Only routes put back when the VPN returns would
    /// then have stayed blocked, with the apply reporting success.
    public static func installIndex(_ table: [KernelRoute]) -> [String: KernelRoute] {
        var index: [String: KernelRoute] = [:]
        for route in table where isComparableEntry(route.flags) {
            index[route.destinationString] = route
        }
        for route in table where route.isOurBlock && route.flags & RTF_WASCLONED == 0
            && route.flags & RTF_IFSCOPE == 0 && index[route.destinationString] == nil {
            index[route.destinationString] = route
        }
        return index
    }

    /// The unscoped, uncloned entry a block at `key` would collide with (an RTM_ADD that got
    /// EEXIST), and whether the block may take its place: only when the entry is ours. A host
    /// route someone else wrote is how a VPN client pins its own server to the physical
    /// interface; replacing that with a block would stop the VPN from ever coming back.
    public static func blockMayReplace(table: [KernelRoute], key: String) -> Bool {
        guard let current = table.first(where: {
            $0.destinationString == key && $0.flags & RTF_WASCLONED == 0 && $0.flags & RTF_IFSCOPE == 0
        }) else { return true }
        return current.isOurs
    }

    /// What one install has to write, given the index entry for its destination.
    public enum InstallStep: Equatable, Sendable {
        /// The kernel already has exactly this route: write nothing.
        case alreadyCorrect
        /// Another route is there: rewrite it in place, with no gap.
        case change
        /// Nothing is there.
        case add
        /// Our block is there. RTM_CHANGE would keep its reject flag, so delete it, then add.
        case replaceBlock
    }

    public static func installStep(current: KernelRoute?, spec: Spec) -> InstallStep {
        guard let current else { return .add }
        if current.isOurBlock { return .replaceBlock }
        return routeMatches(current, spec: spec) ? .alreadyCorrect : .change
    }

    /// The deliberately conservative decision used by the Routes method. Per-app installs
    /// never rewrite an existing route because a VPN client may be pinning its own server.
    public enum AppRouteStep: Equatable, Sendable {
        case add
        case alreadyInPlace
        case refuse
    }

    public static func appRouteInstallStep(current: KernelRoute?, gateway: String) -> AppRouteStep {
        guard let current else { return .add }
        if appRouteMayGo(current: current, gateway: gateway) { return .alreadyInPlace }
        return .refuse
    }

    /// True only for one of our unscoped, non-blocking host routes through this gateway.
    public static func appRouteMayGo(current: KernelRoute?, gateway: String) -> Bool {
        guard let current,
              current.isOurs,
              current.isHost,
              !current.isOurBlock,
              let address = current.gatewayAddress else { return false }
        return dotted(address) == gateway
    }

    /// Whether the kernel entry already IS the route we want: same kind, same egress, and not
    /// a block.
    public static func routeMatches(_ kernel: KernelRoute, spec: Spec) -> Bool {
        guard kernel.isHost == !spec.isNetwork, kernel.flags & RTF_REJECT == 0 else { return false }
        switch spec.gateway {
        case .address(let ip):
            return kernel.gatewayAddress.map(dotted) == ip
        case .interfaceIndex(let index):
            return kernel.gatewayInterfaceIndex == index
        }
    }

    /// Reads the live IPv4 routing table via sysctl — silent and unprivileged.
    public static func currentTable() -> [KernelRoute]? {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_DUMP, 0]
        var needed = 0
        guard sysctl(&mib, u_int(mib.count), nil, &needed, nil, 0) == 0, needed > 0 else { return nil }
        // The table can grow between the size probe and the read — retry with headroom.
        for slack in [0, needed / 2, needed] {
            var size = needed + slack
            var buf = Data(count: size)
            let ok = buf.withUnsafeMutableBytes { raw -> Bool in
                sysctl(&mib, u_int(mib.count), raw.baseAddress, &size, nil, 0) == 0
            }
            if ok {
                return parseTable(buf.prefix(size))
            }
        }
        return nil
    }

    // MARK: - Sockaddr builders (internal for tests)

    static func sockaddrInData(_ ip: UInt32) -> Data {
        var sin = sockaddr_in()
        sin.sin_len = u_char(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_addr = in_addr(s_addr: ip.bigEndian)
        return withUnsafeBytes(of: &sin) { Data($0) }
    }

    /// The trimmed netmask sockaddr: sa_len reaches only the last non-zero byte.
    /// 255.255.255.0 → sa_len 7 · 255.255.0.0 → 6 · 255.0.0.0 → 5 · 128.0.0.0 → 5.
    static func trimmedMaskData(prefix: Int) -> Data {
        let mask: UInt32 = prefix == 0 ? 0 : ~UInt32(0) << (32 - prefix)
        var bytes: [UInt8] = [0, u_char(AF_INET), 0, 0,
                              UInt8((mask >> 24) & 0xff), UInt8((mask >> 16) & 0xff),
                              UInt8((mask >> 8) & 0xff), UInt8(mask & 0xff)]
        var last = 0
        for i in 1..<bytes.count where bytes[i] != 0 { last = i }
        let saLen = last + 1
        bytes[0] = UInt8(saLen)
        return Data(bytes.prefix(saLen))
    }

    static func sockaddrDLData(index: UInt16) -> Data {
        var sdl = sockaddr_dl()
        sdl.sdl_len = u_char(MemoryLayout<sockaddr_dl>.size)
        sdl.sdl_family = sa_family_t(AF_LINK)
        sdl.sdl_index = index
        return withUnsafeBytes(of: &sdl) { Data($0) }
    }

    static func paddedSockaddr(_ sa: Data) -> Data {
        let target = roundup(sa.count)
        guard sa.count < target else { return sa }
        return sa + Data(count: target - sa.count)
    }

    // MARK: - Small helpers

    static func ipv4ToUInt32(_ s: String) -> UInt32? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for p in parts {
            guard let b = UInt8(p) else { return nil }
            value = (value << 8) | UInt32(b)
        }
        return value
    }

    /// The tunnel that owns the 0.0.0.0/1 + 128.0.0.0/1 full-tunnel pair, if any.
    ///
    /// wg-quick and OpenVPN's redirect-gateway def1 capture traffic by installing that pair and
    /// leaving `default` on the physical link, so `route get default` — selection's usual ground
    /// truth — keeps naming the physical interface while every packet actually enters the tunnel.
    /// By longest-prefix match the /1 owner IS the traffic carrier. Our own routes are excluded
    /// by their RTF_PROTO1 mark (and are /2s besides). Only interface-gatewayed (AF_LINK) rows
    /// are attributable — an OpenVPN-style /1 via an AF_INET next hop carries no interface index
    /// in the dump, and returning nil there falls back to today's behaviour.
    public static func slashOneTunnelOwnerIndex(_ table: [KernelRoute]) -> UInt16? {
        for route in table where !route.isOurs && route.prefix == 1 {
            guard route.destination == 0 || route.destination == 0x8000_0000 else { continue }
            if let index = route.gatewayInterfaceIndex { return index }
        }
        return nil
    }

    /// `slashOneTunnelOwnerIndex` resolved to a name, kept only when it names a tunnel-class
    /// interface — a /1 pinned to a physical link is not a VPN and must not steer selection.
    public static func slashOneTunnelOwner(_ table: [KernelRoute]) -> String? {
        slashOneTunnelOwnerIndex(table).flatMap(tunnelName)
    }

    /// The interface that holds both halves, 0.0.0.0/1 and 128.0.0.0/1, as live unscoped routes,
    /// nil when either is missing or they are on different interfaces. Only then does one tunnel carry everything
    /// the default route would, which is what the Status page says (selection, above, settles
    /// for one half).
    public static func slashOnePairOwnerIndex(_ table: [KernelRoute]) -> UInt16? {
        func owner(_ destination: UInt32) -> UInt16? {
            // Only a route ordinary traffic takes counts: not scoped, cloned, down or a reject.
            // An interface gateway names its interface; an address gateway (OpenVPN's
            // `redirect-gateway def1`) leaves by `rtm_index`.
            table.lazy.filter { !$0.isOurs && isComparableEntry($0.flags) && $0.prefix == 1 && $0.destination == destination }
                .compactMap { $0.gatewayInterfaceIndex ?? ($0.interfaceIndex != 0 ? $0.interfaceIndex : nil) }.first
        }
        guard let low = owner(0), let high = owner(0x8000_0000), low == high else { return nil }
        return low
    }

    /// `slashOnePairOwnerIndex` resolved to a tunnel-class interface name.
    public static func slashOnePairOwner(_ table: [KernelRoute]) -> String? {
        slashOnePairOwnerIndex(table).flatMap(tunnelName)
    }

    private static func tunnelName(_ index: UInt16) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(IFNAMSIZ) + 1)
        guard if_indextoname(UInt32(index), &buffer) != nil else { return nil }
        let name = String(cString: buffer)
        let tunnelPrefixes = ["utun", "tun", "tap", "ppp", "ipsec"]
        return tunnelPrefixes.contains(where: { name.hasPrefix($0) }) ? name : nil
    }

    static func dotted(_ ip: UInt32) -> String {
        "\((ip >> 24) & 0xff).\((ip >> 16) & 0xff).\((ip >> 8) & 0xff).\(ip & 0xff)"
    }

    static func readIPv4(_ data: Data, at cursor: Int, saLen: Int) -> UInt32? {
        // sockaddr_in: sin_addr at offset 4. A trimmed sockaddr may end early — missing
        // trailing bytes are zero by definition.
        var value: UInt32 = 0
        for i in 0..<4 {
            let idx = cursor + 4 + i
            let byte: UInt8 = (i + 4) < saLen && idx < data.count ? data[idx] : 0
            value = (value << 8) | UInt32(byte)
        }
        return value
    }

    static func prefixFromTrimmedMask(_ data: Data, at cursor: Int, saLen: Int) -> Int {
        var mask: UInt32 = 0
        for i in 0..<4 {
            let idx = cursor + 4 + i
            let byte: UInt8 = (i + 4) < saLen && idx < data.count ? data[idx] : 0
            mask = (mask << 8) | UInt32(byte)
        }
        return mask.nonzeroBitCount
    }
}

// MARK: - Route lookup (RTM_GET, in-process)

extension RouteKernel {

    /// The kernel's answer to "how would a packet to X leave?" — the question `route -n get X`
    /// asks, minus the fork, the exec and the text parse.
    public struct RouteLookup: Equatable, Sendable {
        /// AF_INET next hop; nil for a direct or link-level route (an ARP entry, `link#N`).
        public let gatewayAddress: String?
        /// "en0", "utun5" — the RTA_IFP the kernel fills in when asked for it.
        public let interfaceName: String?
        public let interfaceIndex: UInt16?
        public let flags: Int32

        public init(gatewayAddress: String?, interfaceName: String?, interfaceIndex: UInt16?, flags: Int32) {
            self.gatewayAddress = gatewayAddress
            self.interfaceName = interfaceName
            self.interfaceIndex = interfaceIndex
            self.flags = flags
        }
    }

    /// The RTM_GET request `route -n get` sends: DST plus an empty IFP the kernel fills with the
    /// outgoing interface. "default" adds an all-zero netmask, which asks for the exact 0.0.0.0/0
    /// entry (the unscoped default) instead of a longest-prefix match on 0.0.0.0 — the same
    /// distinction route(8) makes, so the answer is identical to its output.
    public static func getMessage(destination: String, seq: Int32) -> Data? {
        let isDefault = destination == "default"
        let dst: UInt32
        if isDefault {
            dst = 0
        } else {
            guard let ip = ipv4ToUInt32(destination) else { return nil }
            dst = ip
        }
        var hdr = rt_msghdr()
        hdr.rtm_version = u_char(RTM_VERSION)
        hdr.rtm_type = u_char(RTM_GET)
        hdr.rtm_flags = RTF_UP
        hdr.rtm_addrs = RTA_DST | RTA_IFP | (isDefault ? RTA_NETMASK : 0)
        hdr.rtm_seq = seq

        var body = Data()
        body.append(paddedSockaddr(sockaddrInData(dst)))
        if isDefault { body.append(paddedSockaddr(sockaddrInData(0))) }
        body.append(paddedSockaddr(sockaddrDLData(index: 0)))

        hdr.rtm_msglen = u_short(MemoryLayout<rt_msghdr>.size + body.count)
        var out = withUnsafeBytes(of: &hdr) { Data($0) }
        out.append(body)
        return out
    }

    /// Parses one RTM_GET reply. Sockaddrs are positional in RTA bit order, like the dump; the
    /// interface comes from RTA_IFP's `sockaddr_dl` (name at `sdl_data`, length `sdl_nlen`),
    /// falling back to the header's `rtm_index` when the kernel left the name empty.
    public static func parseGetReply(_ data: Data) -> RouteLookup? {
        let hdrSize = MemoryLayout<rt_msghdr>.size
        guard data.count >= hdrSize else { return nil }
        let hdr: rt_msghdr = data.withUnsafeBytes { $0.loadUnaligned(as: rt_msghdr.self) }
        guard hdr.rtm_version == u_char(RTM_VERSION), hdr.rtm_type == u_char(RTM_GET) else { return nil }
        let end = min(Int(hdr.rtm_msglen), data.count)
        var cursor = hdrSize
        var gateway: String? = nil
        var ifName: String? = nil
        var ifIndex: UInt16? = nil

        for bit in 0..<31 {
            let rta = Int32(1) << bit
            guard hdr.rtm_addrs & rta != 0 else { continue }
            guard cursor < end else { break }
            let saLen = Int(data[cursor])
            let family = cursor + 1 < end ? data[cursor + 1] : 0
            switch rta {
            case RTA_GATEWAY:
                if family == u_char(AF_INET), let ip = readIPv4(data, at: cursor, saLen: saLen) {
                    gateway = dotted(ip)
                }
            case RTA_IFP:
                if family == u_char(AF_LINK), saLen >= 8 {
                    ifIndex = UInt16(data[cursor + 2]) | (UInt16(data[cursor + 3]) << 8)
                    let nameLen = Int(data[cursor + 5])
                    let start = cursor + 8
                    if nameLen > 0, start + nameLen <= end {
                        ifName = String(decoding: data[start..<(start + nameLen)], as: UTF8.self)
                    }
                }
            default:
                break
            }
            cursor += roundup(saLen)
        }

        if ifIndex == nil, hdr.rtm_index != 0 { ifIndex = hdr.rtm_index }
        if ifName == nil, let index = ifIndex {
            var buf = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
            if if_indextoname(UInt32(index), &buf) != nil { ifName = String(cString: buf) }
        }
        return RouteLookup(gatewayAddress: gateway, interfaceName: ifName, interfaceIndex: ifIndex, flags: hdr.rtm_flags)
    }

    /// Asks the kernel over a routing socket. Unprivileged, no child process, a few hundred
    /// microseconds. A write error (ESRCH — "not in table") or no matching reply within
    /// `timeout` yields nil, exactly the cases where `route -n get` printed nothing useful.
    /// The socket is opened per call so it never sits accumulating everyone else's broadcasts
    /// between calls; the reply is matched by sequence AND pid because every routing socket
    /// sees every message.
    public static func lookup(_ destination: String, timeout: TimeInterval = 3) -> RouteLookup? {
        let seq = Int32.random(in: 1...Int32.max)
        guard let request = getMessage(destination: destination, seq: seq) else { return nil }
        let fd = socket(PF_ROUTE, SOCK_RAW, AF_INET)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var rcvbuf: Int32 = 256 * 1024
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvbuf, socklen_t(MemoryLayout<Int32>.size))

        let written = request.withUnsafeBytes { raw -> Int in
            write(fd, raw.baseAddress, request.count)
        }
        guard written == request.count else { return nil }

        let pid = getpid()
        let deadline = Date().addingTimeInterval(timeout)
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return nil }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, Int32(remaining * 1000))
            if ready < 0 { if errno == EINTR { continue }; return nil }
            if ready == 0 { return nil }
            let n = read(fd, &buf, buf.count)
            guard n >= MemoryLayout<rt_msghdr>.size else { if n <= 0 { return nil }; continue }
            let data = Data(buf.prefix(n))
            let hdr: rt_msghdr = data.withUnsafeBytes { $0.loadUnaligned(as: rt_msghdr.self) }
            guard hdr.rtm_type == u_char(RTM_GET), hdr.rtm_seq == seq, hdr.rtm_pid == pid else { continue }
            guard hdr.rtm_errno == 0 else { return nil }
            return parseGetReply(data)
        }
    }
}

// MARK: - Write pacing

extension RouteKernel {
    /// Work that must not wait behind a whole batch on the helper's route queue: a wildcard
    /// lookup holds its DNS answer until its route is in, and one `addRoutesBatch` of a thousand
    /// routes holds the queue for several seconds at the pacer's rate. `submit` queues the work
    /// on the route queue as usual, and a long job on that queue calls `drain()` between two
    /// writes, so the work runs there instead of after the whole batch. Either way it runs on
    /// the route queue, through the same socket rules and the same pacer, and exactly once.
    public final class PriorityLane: @unchecked Sendable {
        private let lock = NSLock()
        private var pending: [() -> Void] = []

        public init() {}

        public func submit(on queue: DispatchQueue, _ work: @escaping () -> Void) {
            lock.lock()
            pending.append(work)
            lock.unlock()
            queue.async { self.drain() }
        }

        /// Runs everything submitted so far, in order. Call it only on the route queue.
        /// - Returns: whether anything ran, so a batch knows its table read may be out of date.
        @discardableResult
        public func drain() -> Bool {
            var ran = false
            while true {
                lock.lock()
                guard !pending.isEmpty else {
                    lock.unlock()
                    return ran
                }
                let work = pending.removeFirst()
                lock.unlock()
                work()
                ran = true
            }
        }
    }

    /// Paces bursts of routing-socket writes so concurrent readers never lose messages.
    ///
    /// Every RTM write is broadcast to every open routing socket on the system, and a routing
    /// socket's receive buffer is small (8 KB by default — roughly fifty messages). When a
    /// socket's buffer is full the kernel silently drops further messages for it, which breaks
    /// any process mid request/reply on its own routing socket: most critically the corporate
    /// VPN client's forked gateway-route read, whose lost reply it misreads as "my gateway
    /// route was removed" and tears the tunnel down (the #65 failure, resurfacing via bursts
    /// instead of forks). Pausing after every `chunkSize` writes keeps any listener's backlog
    /// well under one buffer and gives readers a drain window. Single interactive operations
    /// never reach the chunk boundary, so they stay instant; a burst separated by more than
    /// `idleResetNanoseconds` from the previous write starts a fresh chunk count.
    ///
    /// Pure value type — the caller supplies monotonic timestamps and performs the actual
    /// sleep, so the pacing decision is unit-testable.
    public struct WritePacer {
        public let chunkSize: Int
        public let pauseMicroseconds: UInt32
        public let idleResetNanoseconds: UInt64
        private var burstCount = 0
        private var lastWriteNS: UInt64 = 0

        public init(chunkSize: Int = 32,
                    pauseMicroseconds: UInt32 = 200_000,
                    idleResetNanoseconds: UInt64 = 1_000_000_000) {
            // recordWrite computes `burstCount % chunkSize` — a non-positive chunk would trap
            // (or never pause); this is a programmer-error boundary, not runtime input.
            precondition(chunkSize > 0, "WritePacer chunkSize must be positive")
            self.chunkSize = chunkSize
            self.pauseMicroseconds = pauseMicroseconds
            self.idleResetNanoseconds = idleResetNanoseconds
        }

        /// Record one write occurring at `nowNS` (monotonic clock). Returns true when the
        /// caller should pause for `pauseMicroseconds` before issuing the next write.
        public mutating func recordWrite(nowNS: UInt64) -> Bool {
            if lastWriteNS != 0 && nowNS &- lastWriteNS > idleResetNanoseconds {
                burstCount = 0
            }
            lastWriteNS = nowNS
            burstCount += 1
            return burstCount % chunkSize == 0
        }
    }
}
