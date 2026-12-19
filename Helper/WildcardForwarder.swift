// WildcardForwarder.swift
// Always-on wildcard domains: the DNS forwarder on 127.0.0.1:53530 and the resolver files that
// send lookups to it. Design: docs/research/wildcards-and-network-extension.md, option B.
//
// For each wildcard the app sets, `/etc/resolver/<suffix>` names this forwarder, so macOS sends
// every lookup under the suffix here. A lookup goes to the DNS server the wildcard's route
// would have used anyway (`WildcardSpec.upstream`, over a socket bound to `interface`); the
// IPv4 addresses in the answer pass the safety guard and the limiter, get their host route on
// `HelperTool.routeQueue` through the same install path and pacer as every other route, and
// only then does the answer go back, without any address that missed its route (a busy route
// queue around the VPN aside, see `WildcardLookup.withheldAddresses`). An address that already
// has our route is answered at once. A CNAME chain is folded onto the asked name, so the client
// never asks for a name outside the wildcard through the normal resolver. AAAA gets an
// empty answer and HTTPS loses its `ipv6hint`, because the routes are IPv4 only. The decision
// itself is `WildcardLookup.reply`, tested from the app target; this file is its sockets.
//
// Runs only while the app has at least one wildcard set, and on a lease like DNSCapture: with
// no set or drain for `leaseSeconds` (the app quit, crashed or hung) it stops and removes its
// files, so lookups go back to the normal resolver instead of to a port nobody answers. At
// helper start, and on SIGTERM (`launchctl bootout` for an upgrade or an uninstall), the files
// are removed for the same reason.
//
// Names stay in memory for the length of one lookup and are never logged or kept.

import Darwin
import Foundation

final class WildcardForwarder {
    static let shared = WildcardForwarder()

    static let leaseSeconds: TimeInterval = 120
    /// Matched answers live at most this long in caches, so a name in use is asked again and
    /// its route's "last seen" keeps moving.
    static let ttlCap: UInt32 = 300
    static let upstreamTimeout: TimeInterval = 2
    /// The longest one lookup asks upstreams, every server and both transports together. Past
    /// it the client gets SERVFAIL, before its own resolver gives up on us: a lookup that never
    /// answers stalls every name under the suffix, a quick failure does not.
    static let upstreamBudget: TimeInterval = 4
    /// The longest a reply waits for its routes. Past it their install is called off if it has
    /// not started, and the addresses go out without a route around the VPN, or not at all
    /// into a tunnel (`WildcardLookup.withheldAddresses`).
    static let routeWait: TimeInterval = 1.5
    static let maxInFlight = 64
    static let maxTCPConnections = 16

    private let queue = DispatchQueue(label: "com.geiserx.vpnbypass.helper.wildcards")
    private let ioQueue = DispatchQueue(label: "com.geiserx.vpnbypass.helper.wildcards.io")
    private let workQueue = DispatchQueue(label: "com.geiserx.vpnbypass.helper.wildcards.work", attributes: .concurrent)
    private let inFlight = DispatchSemaphore(value: WildcardForwarder.maxInFlight)
    private let tcpSlots = DispatchSemaphore(value: WildcardForwarder.maxTCPConnections)
    /// Resolver cache flushes run here, off `queue`: each one can take seconds, and lookups
    /// and drains wait on `queue`.
    private static let flushQueue = DispatchQueue(label: "com.geiserx.vpnbypass.helper.wildcards.flush")
    /// Its own routing socket; the writes still go one at a time through `routeQueue` and the
    /// shared pacer.
    private let routeWriter = HelperTool()

    // State below is only touched on `queue`.
    private var specs: [WildcardSpec] = []
    /// `specs` by suffix, rebuilt whenever they change, for the lookup of every query.
    private var specIndex = WildcardSpecIndex([])
    private var safetyGuard = WildcardSafetyGuard()
    private var limiter = WildcardLearnLimiter()
    /// Learned routes kept until the app's receipt confirms it has them (`LearnedHandover`).
    private var handover = LearnedHandover()
    private var lastRenew = DispatchTime.now()
    /// Moves on every stop and every change of the served list. A lookup that started under an
    /// older one installs nothing: the app has already stopped listening for its routes.
    private var generation: UInt64 = 0
    private var lastLimitLog: UInt64 = 0
    private var localInFlight: [String: Int] = [:]
    private var localInFlightTotal = 0
    private var leaseTimer: DispatchSourceTimer?
    private var udpListener: UDPListener?
    private var tcpFD: Int32 = -1
    private var udpSource: DispatchSourceRead?
    private var tcpSource: DispatchSourceRead?

    // MARK: - App calls

    struct ConfigureResult {
        let ok: Bool
        let unserved: [String]
        let error: String?
    }

    /// Serves exactly `specs`: starts or stops the listeners, writes and removes resolver files.
    func configure(_ specs: [WildcardSpec], guard newGuard: WildcardSafetyGuard) -> ConfigureResult {
        queue.sync {
            lastRenew = .now()
            // A failed read keeps the networks known so far rather than none.
            let known = safetyGuard.connectedNetworks
            safetyGuard = newGuard
            safetyGuard.connectedNetworks = Self.connectedNetworks() ?? known
            limiter.keep(only: Set(specs.map(\.suffix)))
            guard !specs.isEmpty else {
                if stopLocked(reason: "no wildcard left") { Self.flushLater() }
                return ConfigureResult(ok: true, unserved: [], error: nil)
            }
            // Listeners first: a resolver file pointing at a port nobody answers would break
            // every lookup under its suffix.
            if udpListener == nil {
                if let error = startListenersLocked() {
                    if stopLocked(reason: "listener failed") { Self.flushLater() }
                    return ConfigureResult(ok: false, unserved: [], error: error)
                }
            }
            let result = Self.syncResolverFiles(wanted: Set(specs.map(\.suffix)))
            // A suffix whose file is someone else's is not ours to answer.
            let served = specs.filter { !result.foreign.contains($0.suffix) }
            // A suffix can change what it does with its resolver file untouched (Direct to Block, say,
            // with another wildcard keeping the files in place), and a cached answer would keep
            // the old behaviour until it expired, so a change of what is served flushes too.
            let specsChanged = served != self.specs
            if specsChanged { generation &+= 1 }
            self.specs = served
            self.specIndex = WildcardSpecIndex(served)
            var changed = result.changed
            if self.specs.isEmpty {
                changed = stopLocked(reason: "every resolver file belongs to someone else") || changed
            } else {
                armLease()
            }
            if changed || specsChanged { Self.flushLater() }
            helperLog.info("wildcard: serving \(self.specs.count, privacy: .public), \(result.foreign.count, privacy: .public) left to another resolver file")
            return ConfigureResult(ok: true, unserved: result.foreign.sorted(), error: nil)
        }
    }

    /// Stops serving and removes the resolver files, for SIGTERM. Flushes before it returns,
    /// because the process exits next.
    func shutdown() {
        let changed = queue.sync { stopLocked(reason: "stopped: the helper is quitting") }
        if changed { HelperTool.flushResolverCaches() }
    }

    /// Whether a wildcard learned this route and the app has not confirmed it yet: the app may
    /// not know that a wildcard relies on it, so a per-app release must leave it
    /// (`removeAppRoutes`). Only while the forwarder runs: a stopped one serves no wildcard, and
    /// its records wait for a drain that may never come, so they must not keep a per-app route
    /// for ever.
    func learnedSinceDrain(ip: String, gateway: String) -> Bool {
        queue.sync { udpListener != nil && handover.holds(ip: ip, gateway: gateway) }
    }

    /// An app without receipts (before 6.7.0): every learned route, forgotten as handed out,
    /// and whether the forwarder runs. Renews the lease.
    func drain() -> (Bool, [LearnedWildcardRoute]) {
        queue.sync {
            lastRenew = .now()
            return (udpListener != nil, handover.handAll())
        }
    }

    /// Forgets what `ack` confirms and hands out every learned route the app has not confirmed,
    /// with the receipt for the next drain, and whether the forwarder runs. Renews the lease.
    func drain(acknowledging ack: WildcardDrainAck?) -> (Bool, [LearnedWildcardRoute], WildcardDrainAck) {
        queue.sync {
            lastRenew = .now()
            // Stopped: a record protects nothing now (`learnedSinceDrain`), so this drain hands
            // out the last ones and forgets them, as before receipts. Kept, they could come back
            // to a later run of the app long after their routes went.
            guard udpListener != nil else {
                let handed = handover.handAndForget()
                return (false, handed.routes, handed.ack)
            }
            let handed = handover.hand(acknowledging: ack)
            return (true, handed.routes, handed.ack)
        }
    }

    /// Removes every resolver file a previous run left. Called once at helper start: the
    /// forwarder they point at is not running yet, so each one would break its suffix.
    static func removeLeftoverResolverFiles() {
        let result = syncResolverFiles(wanted: [])
        if result.changed { HelperTool.flushResolverCaches() }
    }

    private static func flushLater() {
        flushQueue.async { HelperTool.flushResolverCaches() }
    }

    // MARK: - Lease

    private func armLease() {
        guard leaseTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 15, repeating: 15)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let idle = Double(DispatchTime.now().uptimeNanoseconds - self.lastRenew.uptimeNanoseconds) / 1_000_000_000
            if idle > Self.leaseSeconds, self.stopLocked(reason: "stopped: the app stopped asking") { Self.flushLater() }
        }
        leaseTimer = timer
        timer.resume()
    }

    /// Stops serving and removes our resolver files. Returns whether a file went, so the
    /// caller flushes the resolver caches, outside `queue`.
    @discardableResult
    private func stopLocked(reason: String) -> Bool {
        leaseTimer?.cancel()
        leaseTimer = nil
        let wasRunning = udpListener != nil || !specs.isEmpty
        specs = []
        specIndex = WildcardSpecIndex([])
        generation &+= 1
        udpSource?.cancel()
        tcpSource?.cancel()
        udpSource = nil
        tcpSource = nil
        udpListener = nil
        tcpFD = -1
        let result = Self.syncResolverFiles(wanted: [])
        if wasRunning { helperLog.info("wildcard forwarder \(reason, privacy: .public)") }
        return result.changed
    }

    // MARK: - Resolver files

    /// `WildcardResolverFile.sync` on /etc/resolver, with its errors logged.
    static func syncResolverFiles(wanted: Set<String>) -> WildcardResolverFile.SyncResult {
        let result = WildcardResolverFile.sync(wanted: wanted)
        for error in result.errors { helperLog.error("wildcard: \(error, privacy: .public)") }
        return result
    }

    /// The IPv4 network of every interface that is up, loopback aside. Nil when the
    /// interfaces cannot be read: an empty list would let a tunnel wildcard learn an address
    /// on the network this Mac is on.
    static func connectedNetworks() -> [(interface: String, network: UInt32, mask: UInt32)]? {
        var out: [(interface: String, network: UInt32, mask: UInt32)] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return nil }
        defer { freeifaddrs(head) }
        var cursor = head
        while let ifa = cursor {
            defer { cursor = ifa.pointee.ifa_next }
            let flags = Int32(ifa.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let addr = ifa.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET),
                  let netmask = ifa.pointee.ifa_netmask else { continue }
            let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let mask = netmask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            out.append((String(cString: ifa.pointee.ifa_name), ip & mask, mask))
        }
        return out
    }

    // MARK: - Listeners

    private func startListenersLocked() -> String? {
        let udp = Self.bindLoopback(type: SOCK_DGRAM)
        guard udp >= 0 else { return "the DNS forwarder could not listen on UDP port \(WildcardResolverFile.port)" }
        let tcp = Self.bindLoopback(type: SOCK_STREAM)
        guard tcp >= 0, listen(tcp, 16) == 0 else {
            close(udp)
            if tcp >= 0 { close(tcp) }
            return "the DNS forwarder could not listen on TCP port \(WildcardResolverFile.port)"
        }
        let listener = UDPListener(fd: udp)
        udpListener = listener
        tcpFD = tcp

        let us = DispatchSource.makeReadSource(fileDescriptor: udp, queue: ioQueue)
        us.setEventHandler { [weak self] in self?.readUDP(listener) }
        // On `ioQueue`, like every reply's `sendto`: a reply that comes later sees `closed`
        // and is dropped, never sent on a number the system has handed to another socket.
        us.setCancelHandler {
            listener.closed = true
            close(udp)
        }
        let ts = DispatchSource.makeReadSource(fileDescriptor: tcp, queue: ioQueue)
        ts.setEventHandler { [weak self] in self?.acceptTCP(tcp) }
        ts.setCancelHandler { close(tcp) }
        udpSource = us
        tcpSource = ts
        us.resume()
        ts.resume()
        helperLog.info("wildcard forwarder listening on 127.0.0.1:\(WildcardResolverFile.port, privacy: .public)")
        return nil
    }

    private static func bindLoopback(type: Int32) -> Int32 {
        let fd = socket(AF_INET, type, 0)
        guard fd >= 0 else { return -1 }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = WildcardResolverFile.port.bigEndian
        addr.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else {
            close(fd)
            return -1
        }
        return fd
    }

    /// The UDP socket and whether it has been closed. Only touched on `ioQueue`.
    private final class UDPListener {
        let fd: Int32
        var closed = false
        init(fd: Int32) { self.fd = fd }
    }

    private func readUDP(_ listener: UDPListener) {
        let fd = listener.fd
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            var from = sockaddr_storage()
            var fromLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = withUnsafeMutablePointer(to: &from) { sp in
                sp.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &fromLen) }
            }
            guard n > 0 else { return }
            let query = Array(buffer[0..<n])
            // Over the cap the query is dropped; the client retries in a second.
            guard inFlight.wait(timeout: .now()) == .success else { continue }
            workQueue.async { [weak self, ioQueue] in
                defer { self?.inFlight.signal() }
                guard let self, let reply = self.answer(query, overTCP: false) else { return }
                ioQueue.async {
                    guard !listener.closed else { return }
                    var to = from
                    _ = withUnsafePointer(to: &to) { sp in
                        sp.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, reply, reply.count, 0, $0, fromLen) }
                    }
                }
            }
        }
    }

    private func acceptTCP(_ fd: Int32) {
        while true {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            guard tcpSlots.wait(timeout: .now()) == .success else { close(client); continue }
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
            Self.setTimeouts(client, seconds: 5)
            workQueue.async { [weak self] in
                defer {
                    close(client)
                    self?.tcpSlots.signal()
                }
                // One connection may carry several queries; it ends at EOF, an error or 5 s idle.
                while let self, let query = Self.readFramed(client),
                      let reply = self.answer(query, overTCP: true),
                      Self.writeFramed(client, reply) {}
            }
        }
    }

    // MARK: - One lookup

    /// The reply to one query, or nil to send nothing (a message that is not a query).
    func answer(_ bytes: [UInt8], overTCP: Bool) -> [UInt8]? {
        var (index, safetyGuard, generation) = queue.sync { (self.specIndex, self.safetyGuard, self.generation) }
        // The networks this Mac is on now, not when the list was set: a network joined since
        // must not be pulled into a tunnel. Only tunnel wildcards read them.
        // A failed read keeps the list in `safetyGuard`, the last one read.
        if index.hasTunnel, let networks = Self.connectedNetworks() {
            safetyGuard.connectedNetworks = networks
        }
        return WildcardLookup.reply(
            to: bytes, overTCP: overTCP, specs: index.specs, guard: safetyGuard, ttlCap: Self.ttlCap, index: index,
            forward: { query, spec in self.forward(bytes, query: query, spec: spec, overTCP: overTCP) },
            delegate: { query, owner in Self.forward(bytes, query: query, to: owner, overTCP: overTCP) },
            routed: { candidates, spec in
                // Already ours, to this gateway: answered now, and reported so the app's
                // "last seen" moves, without waiting on the route queue.
                let inPlace = HelperTool.learnedRoutesInPlace(candidates, gateway: spec.gateway)
                if !inPlace.isEmpty {
                    // Recorded now, not queued: from here a per-app release keeps the route
                    // (`learnedSinceDrain`) until the app's drain names the wildcard its owner.
                    self.queue.sync {
                        guard self.generation == generation else { return }
                        self.recordLocked(candidates.filter(inPlace.contains), suffix: spec.suffix, gateway: spec.gateway)
                    }
                }
                return inPlace
            },
            admit: { candidates, spec in
                let now = DispatchTime.now().uptimeNanoseconds
                return self.queue.sync {
                    let admitted = candidates.filter { self.limiter.admit($0, suffix: spec.suffix, nowNS: now) }
                    // Count only, at most once a minute: a zone at its cap refuses every lookup.
                    if admitted.count < candidates.count, now &- self.lastLimitLog > 60_000_000_000 {
                        self.lastLimitLog = now
                        helperLog.info("wildcard: the limiter refused \(candidates.count - admitted.count, privacy: .public) new address(es)")
                    }
                    return admitted
                }
            },
            install: { ips, spec in self.installRoutes(ips, spec: spec, generation: generation) }
        )
    }

    /// A local resolver may forward a question back to the system stub. Keep that recursion
    /// bounded and return SERVFAIL for the excess query so the client retries later.
    private func forward(_ bytes: [UInt8], query: DNSWire.Message, spec: WildcardSpec, overTCP: Bool) -> [UInt8]? {
        guard spec.localUpstream else { return Self.forward(bytes, query: query, spec: spec, overTCP: overTCP) }
        let name = query.questions.first?.name ?? ""
        let type = query.questions.first?.type ?? 0
        let key = "\(name.lowercased()):\(type)"
        let admitted = queue.sync { () -> Bool in
            guard LocalUpstreamGate.admit(name: name, type: type, inFlight: localInFlight,
                                          totalInFlight: localInFlightTotal) else { return false }
            localInFlight[key, default: 0] += 1
            localInFlightTotal += 1
            return true
        }
        guard admitted else { return nil }
        defer {
            queue.sync {
                localInFlight[key, default: 1] -= 1
                if localInFlight[key] == 0 { localInFlight.removeValue(forKey: key) }
                localInFlightTotal = max(0, localInFlightTotal - 1)
            }
        }
        return Self.forward(bytes, query: query, spec: spec, overTCP: overTCP)
    }

    /// One install handed to `routeQueue`. The lookup gives up on it after `routeWait`; if it
    /// has not started by then it never does.
    private final class PendingInstall {
        let lock = NSLock()
        var started = false
        var abandoned = false
        var installed: [String] = []
    }

    /// Adds the routes on `routeQueue`, ahead of the rest of any batch running there, and waits
    /// for them, at most `routeWait`.
    private func installRoutes(_ ips: [String], spec: WildcardSpec, generation: UInt64) -> WildcardLookup.Install {
        guard !ips.isEmpty else { return WildcardLookup.Install(installed: []) }
        let done = DispatchSemaphore(value: 0)
        let pending = PendingInstall()
        HelperTool.priorityLane.submit(on: HelperTool.routeQueue) { [routeWriter, weak self] in
            defer { done.signal() }
            guard let self else { return }
            pending.lock.lock()
            let go = !pending.abandoned
            pending.started = go
            pending.lock.unlock()
            guard go else { return }
            // The check and the write hold `queue`, where a stop or a new list happens, so
            // neither can land during the write: a stop or a new list since the lookup began
            // installs nothing, and whatever this write adds is in `handover` before either
            // runs, for the app's next drain.
            let result: [String] = self.queue.sync {
                guard self.generation == generation else { return [] }
                let installed = routeWriter.installLearnedRoutes(ips, gateway: spec.gateway)
                self.recordLocked(installed, suffix: spec.suffix, gateway: spec.gateway)
                return installed
            }
            pending.lock.lock()
            pending.installed = result
            pending.lock.unlock()
        }
        guard done.wait(timeout: .now() + Self.routeWait) == .success else {
            pending.lock.lock()
            let started = pending.started
            pending.abandoned = true
            pending.lock.unlock()
            // `WildcardLookup.withheldAddresses` decides by direction whether these still go out.
            helperLog.info("wildcard: \(ips.count, privacy: .public) address(es) still without a route after \(Self.routeWait, privacy: .public) s; the route queue was busy\(started ? "" : ", install called off", privacy: .public)")
            return WildcardLookup.Install(installed: [], timedOut: true)
        }
        pending.lock.lock()
        defer { pending.lock.unlock() }
        return WildcardLookup.Install(installed: pending.installed)
    }

    /// Records learned routes for the app's next drain. Call it on `queue`.
    private func recordLocked(_ ips: [String], suffix: String, gateway: String) {
        for ip in ips {
            let route = LearnedWildcardRoute(ip: ip, suffix: suffix, gateway: gateway)
            handover.record(route)
        }
    }

    // MARK: - Upstream

    /// The upstream's answer: each server in turn over UDP, and over TCP when the client asked
    /// over TCP or the UDP answer came back truncated.
    static func forward(_ bytes: [UInt8], query: DNSWire.Message, spec: WildcardSpec, overTCP: Bool) -> [UInt8]? {
        let index = if_nametoindex(spec.interface)
        guard spec.localUpstream || index != 0 else { return nil }
        return exchange(bytes, query: query, servers: spec.upstream, port: 53,
                        ifIndex: spec.localUpstream ? nil : index, overTCP: overTCP)
    }

    /// The answer of the resolver that serves the name: its servers, on its port, out of the
    /// interface it is scoped to (unbound when it names none, so the routing table picks the
    /// way as it does for macOS). Nil when that interface is gone, as for the upstream: the
    /// resolver went with it, and the query must not leave some other way.
    static func forward(_ bytes: [UInt8], query: DNSWire.Message, to owner: WildcardDelegation, overTCP: Bool) -> [UInt8]? {
        var index: UInt32?
        if let name = owner.interface {
            let i = if_nametoindex(name)
            guard i != 0 else { return nil }
            index = i
        }
        return exchange(bytes, query: query, servers: owner.servers, port: owner.port, ifIndex: index, overTCP: overTCP)
    }

    private static func exchange(_ bytes: [UInt8], query: DNSWire.Message, servers: [String], port: UInt16,
                                 ifIndex: UInt32?, overTCP: Bool) -> [UInt8]? {
        let deadline = DispatchTime.now() + upstreamBudget
        for (index, server) in servers.enumerated() {
            // Each server gets an equal share of what is left, so one that never answers cannot
            // spend the whole budget before the next is asked. A server that answers at once
            // still returns at once; a share it does not use goes to the servers after it.
            guard let left = secondsLeft(deadline) else { return nil }
            let serverDeadline = DispatchTime.now() + left / Double(servers.count - index)
            if !overTCP {
                // UDP takes half the share, so TCP to the same server still gets its turn.
                let udpDeadline = DispatchTime.now() + left / Double(servers.count - index) / 2
                if let reply = udpExchange(bytes, query: query, server: server, port: port, ifIndex: ifIndex, deadline: udpDeadline),
                   let parsed = DNSWire.parse(reply), !parsed.isTruncated {
                    return reply
                }
            }
            if let reply = tcpExchange(bytes, query: query, server: server, port: port, ifIndex: ifIndex, deadline: serverDeadline) {
                return reply
            }
        }
        return nil
    }

    /// Seconds left before `deadline`; nil when none are.
    static func secondsLeft(_ deadline: DispatchTime) -> TimeInterval? {
        let now = DispatchTime.now()
        guard now < deadline else { return nil }
        return Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
    }

    /// Seconds left before `deadline`, at most `upstreamTimeout`; nil when none are.
    private static func timeLeft(_ deadline: DispatchTime) -> TimeInterval? {
        let now = DispatchTime.now()
        guard now < deadline else { return nil }
        return min(upstreamTimeout, Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000)
    }

    private static func serverAddress(_ server: String, port: UInt16) -> sockaddr_in? {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, server, &addr.sin_addr) == 1 else { return nil }
        return addr
    }

    /// A socket that leaves by `ifIndex` whatever the routing table says: never through the
    /// forwarder again, and never into a tunnel the wildcard's route avoids. Nil leaves it to
    /// the routing table.
    private static func boundSocket(type: Int32, ifIndex: UInt32?) -> Int32 {
        let fd = socket(AF_INET, type, 0)
        guard fd >= 0, var index = ifIndex else { return fd }
        guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            close(fd)
            return -1
        }
        return fd
    }

    private static func setTimeouts(_ fd: Int32, seconds: TimeInterval) {
        // A zero timeval means "never time out".
        let seconds = max(seconds, 0.001)
        var tv = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - Double(Int(seconds))) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Connects within `timeout`. SO_SNDTIMEO does not bound a blocking TCP connect: to a
    /// server the bound interface cannot reach, the forwarder sat in connect() for minutes with
    /// the client long gone (2026-12-12), so the connect is non-blocking and polled.
    private static func connect(_ fd: Int32, to server: String, port: UInt16, timeout: TimeInterval) -> Bool {
        guard var addr = serverAddress(server, port: port) else { return false }
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return false }
        defer { _ = fcntl(fd, F_SETFL, flags) }
        let started = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 ? 0 : errno
            }
        }
        if started == 0 { return true }
        guard started == EINPROGRESS else { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, Int32(max(1, (timeout * 1000).rounded(.up)))) == 1 else { return false }
        var error: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0 && error == 0
    }

    static func udpExchange(_ bytes: [UInt8], query: DNSWire.Message, server: String, port: UInt16, ifIndex: UInt32?,
                            deadline lookupDeadline: DispatchTime) -> [UInt8]? {
        guard let timeout = timeLeft(lookupDeadline) else { return nil }
        let fd = boundSocket(type: SOCK_DGRAM, ifIndex: ifIndex)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        setTimeouts(fd, seconds: timeout)
        guard connect(fd, to: server, port: port, timeout: timeout), send(fd, bytes, bytes.count, 0) == bytes.count else { return nil }
        let deadline = DispatchTime.now() + timeout
        var buffer = [UInt8](repeating: 0, count: 65535)
        // Each wait is bounded by the time left, so stray datagrams cannot stretch the exchange.
        while let left = secondsLeft(deadline) {
            setTimeouts(fd, seconds: left)
            let n = recv(fd, &buffer, buffer.count, 0)
            guard n > 0 else { return nil }
            let reply = Array(buffer[0..<n])
            if let parsed = DNSWire.parse(reply), DNSWire.answers(parsed, query: query) { return reply }
        }
        return nil
    }

    static func tcpExchange(_ bytes: [UInt8], query: DNSWire.Message, server: String, port: UInt16, ifIndex: UInt32?,
                            deadline: DispatchTime) -> [UInt8]? {
        guard let timeout = timeLeft(deadline) else { return nil }
        let fd = boundSocket(type: SOCK_STREAM, ifIndex: ifIndex)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        setTimeouts(fd, seconds: timeout)
        guard connect(fd, to: server, port: port, timeout: timeout), writeFramed(fd, bytes, deadline: deadline),
              let reply = readFramed(fd, deadline: deadline),
              let parsed = DNSWire.parse(reply), DNSWire.answers(parsed, query: query) else { return nil }
        return reply
    }

    /// One message with its two-byte length (RFC 1035 4.2.2). With a `deadline`, every wait is
    /// bounded by the time left before it, so a server that trickles bytes cannot hold the
    /// lookup past its budget; without one, the socket's own timeouts apply.
    static func readFramed(_ fd: Int32, deadline: DispatchTime? = nil) -> [UInt8]? {
        guard let head = readExactly(fd, 2, deadline: deadline) else { return nil }
        let length = Int(head[0]) << 8 | Int(head[1])
        guard length >= 12 else { return nil }
        return readExactly(fd, length, deadline: deadline)
    }

    static func writeFramed(_ fd: Int32, _ bytes: [UInt8], deadline: DispatchTime? = nil) -> Bool {
        guard bytes.count <= 0xFFFF else { return false }
        let framed = [UInt8(bytes.count >> 8), UInt8(bytes.count & 0xFF)] + bytes
        var sent = 0
        while sent < framed.count {
            if let deadline {
                guard let left = secondsLeft(deadline) else { return false }
                setTimeouts(fd, seconds: left)
            }
            let n = framed[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            guard n > 0 else { return false }
            sent += n
        }
        return true
    }

    private static func readExactly(_ fd: Int32, _ count: Int, deadline: DispatchTime? = nil) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            if let deadline {
                guard let left = secondsLeft(deadline) else { return nil }
                setTimeouts(fd, seconds: left)
            }
            let n = out[got...].withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            guard n > 0 else { return nil }
            got += n
        }
        return out
    }
}
