// HelperTool.swift
// Privileged helper tool implementation that runs as root.

import Foundation
import os.log

/// Structured logging for the privileged helper. Until now the helper logged nothing at all, so a
/// root daemon that owns the routing table left no record of which routes it wrote or which callers
/// it rejected. Read with:
///   log stream --predicate 'subsystem == "com.geiserx.vpnbypass.helper"' --info
/// Destinations/gateways are route data the caller already supplied; no credentials pass through here.
let helperLog = Logger(subsystem: "com.geiserx.vpnbypass.helper", category: "routes")

// MARK: - XPC Listener Delegate

class HelperToolDelegate: NSObject, NSXPCListenerDelegate {

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        // Verify the connecting process is the real VPN Bypass app (by kernel audit token — race-free).
        guard verifyCaller(newConnection) else {
            return false
        }

        newConnection.exportedInterface = NSXPCInterface(with: HelperProtocol.self)
        newConnection.exportedObject = HelperTool()

        newConnection.invalidationHandler = {
            // Connection was invalidated
        }

        newConnection.interruptionHandler = {
            // Connection was interrupted
        }

        newConnection.resume()
        return true
    }

    /// Verify the calling process is the real VPN Bypass app.
    ///
    /// Prefer the connection's kernel-issued AUDIT TOKEN (`kSecGuestAttributeAudit`): it names the
    /// exact process on the other end and cannot be reused mid-connection. Validating by PID
    /// instead is subject to a PID-reuse race — a local process can grab the app's recycled PID in
    /// the window between exit and this check, so the helper's "who is PID X?" question is answered
    /// by the wrong process, which then passes the signature check. The audit token closes that race.
    ///
    /// Anti-brick: if no usable audit token is present (it always is on a live XPC connection) we
    /// fall back to the previous PID check, so a missing/removed private API can never lock out the
    /// real app. See Helper/NSXPCConnection+AuditToken.h.
    private func verifyCaller(_ connection: NSXPCConnection) -> Bool {
        var token = connection.auditToken
        let tokenIsZero = withUnsafeBytes(of: token) { $0.allSatisfy { $0 == 0 } }
        if !tokenIsZero {
            let tokenData = Data(bytes: &token, count: MemoryLayout<audit_token_t>.size)
            return verifyCallerCode(attribute: kSecGuestAttributeAudit, value: tokenData as CFData)
        }
        return verifyCallerCode(attribute: kSecGuestAttributePid, value: connection.processIdentifier as CFNumber)
    }

    /// Build the caller's `SecCode` from a guest attribute (audit token or PID) and check it against
    /// `HelperAuthPolicy.callerRequirement`: the app's identifier, signed by our Developer ID team.
    /// Apple issues that certificate to the team alone, so a local binary that copies the identifier
    /// (`codesign -s - -i com.geiserx.vpn-bypass /tmp/evil`) cannot satisfy it.
    private func verifyCallerCode(attribute: CFString, value: CFTypeRef) -> Bool {
        var code: SecCode?
        let attrs = [attribute: value] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess,
              let callerCode = code else {
            return false
        }

        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(HelperAuthPolicy.callerRequirement as CFString, [], &requirement) == errSecSuccess,
              let req = requirement else {
            return false
        }

        return SecCodeCheckValidity(callerCode, [], req) == errSecSuccess
    }
}

// MARK: - Helper Tool Implementation

class HelperTool: NSObject, HelperProtocol {

    /// Serialises every route/hosts mutation across ALL XPC connections. `HelperToolDelegate`
    /// creates a fresh `HelperTool` per connection, and the app drops and recreates its connection
    /// on an XPC deadline, so without this two handlers could mutate the routing table at the same
    /// time — the condition behind the concurrent `/sbin/route` processes seen in #65.
    /// Deliberately NOT used by `getVersion`: that is the app's liveness probe, and queueing it
    /// behind a long batch would time it out and trigger a spurious helper reinstall.
    static let routeQueue = DispatchQueue(label: "com.geiserx.vpnbypass.helper.routes")

    /// Wildcard route installs, run between two writes of a batch instead of after it. The
    /// batch loops below call `drain()` on every step.
    static let priorityLane = RouteKernel.PriorityLane()

    // MARK: - Route Management

    func addRoute(destination: String, gateway: String, isNetwork: Bool, withReply reply: @escaping (Bool, String?) -> Void) {
        // Validate inputs
        guard allowsInstall(destination), isValidGateway(gateway) else {
            reply(false, "Invalid destination or gateway format")
            return
        }

        Self.routeQueue.async {
            let result = self.installRoute(destination: destination, gateway: gateway, isNetwork: isNetwork, snapshot: self.kernelSnapshot())
            reply(result.success, result.error)
        }
    }

    func removeRoute(destination: String, withReply reply: @escaping (Bool, String?) -> Void) {
        guard isValidDestination(destination) else {
            reply(false, "Invalid destination format")
            return
        }

        Self.routeQueue.async {
            let result = self.deleteRoute(destination: destination)
            if result.success {
                helperLog.info("delete \(destination, privacy: .public): removed")
            } else {
                helperLog.info("delete \(destination, privacy: .public) failed: \(result.error ?? "unknown", privacy: .public)")
            }
            reply(result.success, result.error)
        }
    }
    
    // MARK: - Batch Route Management (for startup/stop performance)
    
    func addRoutesBatch(routes: [[String: Any]], withReply reply: @escaping (Int, Int, [String], String?) -> Void) {
        Self.routeQueue.async {
            var successCount = 0
            var failureCount = 0
            var failedDestinations: [String] = []
            var lastError: String?

            // ONE silent table read for the whole batch — replaces a forked, event-emitting
            // `route -n get` per destination. Read again only after a wildcard install ran in
            // between, so "already correct" is never decided on a route it has just changed.
            var snapshot = self.kernelSnapshot()

            for route in routes {
                if Self.priorityLane.drain() { snapshot = self.kernelSnapshot() }
                guard let destination = route["destination"] as? String,
                      let gateway = route["gateway"] as? String else {
                    failureCount += 1
                    continue
                }

                let isNetwork = route["isNetwork"] as? Bool ?? false

                // Validate inputs
                guard self.allowsInstall(destination), self.isValidGateway(gateway) else {
                    failureCount += 1
                    failedDestinations.append(destination)
                    continue
                }

                let result = self.installRoute(destination: destination, gateway: gateway, isNetwork: isNetwork, snapshot: snapshot)
                if result.success {
                    successCount += 1
                } else {
                    failureCount += 1
                    failedDestinations.append(destination)
                    lastError = result.error
                }
            }

            helperLog.info("addRoutesBatch: \(routes.count, privacy: .public) requested, \(successCount, privacy: .public) ok, \(failureCount, privacy: .public) failed")
            reply(successCount, failureCount, failedDestinations, lastError)
        }
    }

    func removeRoutesBatch(destinations: [String], withReply reply: @escaping (Int, Int, [String], String?) -> Void) {
        Self.routeQueue.async {
            var successCount = 0
            var failureCount = 0
            var failedDestinations: [String] = []
            var lastError: String?

            for destination in destinations {
                Self.priorityLane.drain()
                guard self.isValidDestination(destination) else {
                    failureCount += 1
                    failedDestinations.append(destination)
                    continue
                }

                let result = self.deleteRoute(destination: destination)
                if result.success {
                    successCount += 1
                } else {
                    failureCount += 1
                    failedDestinations.append(destination)
                    lastError = result.error
                }
            }

            helperLog.info("removeRoutesBatch: \(destinations.count, privacy: .public) requested, \(successCount, privacy: .public) removed, \(failureCount, privacy: .public) failed")
            reply(successCount, failureCount, failedDestinations, lastError)
        }
    }

    // MARK: - Routing-socket engine
    //
    // Every route mutation goes through ONE owned PF_ROUTE socket instead of forking
    // /sbin/route per operation. The fork/exec design was the traced root cause of the VPN
    // instability this helper used to trigger: each exec opens its own routing socket and
    // blocks with no timeout, and stacked execs starved other processes' route operations —
    // including the corporate VPN client's own periodic gateway-route READ, whose timeout it
    // misreads as "my gateway route was removed" and tears the tunnel down. A single socket
    // with one in-flight request makes that starvation structurally impossible: no processes,
    // errno straight from write(2), and reads replaced by a silent NET_RT_DUMP snapshot.

    private var routeSocketFD: Int32 = -1
    private var routeSeq: Int32 = 0
    /// Paces write bursts so other processes' routing sockets never overflow mid request/reply
    /// (a lost reply is what the corporate VPN client misreads as "gateway route removed" — see
    /// RouteKernel.WritePacer). STATIC like `routeQueue` and for the same reason: a fresh
    /// `HelperTool` is created per XPC connection, and a per-instance pacer would give each
    /// connection its own budget — alternating writes from two connections could then exceed a
    /// chunk with no pause. One shared pacer, only ever touched on `routeQueue`.
    private static var writePacer = RouteKernel.WritePacer()

    /// Writes one routing message; returns nil on success or the errno on failure.
    private func routeSocketPerform(type: Int32, spec: RouteKernel.Spec) -> Int32? {
        if routeSocketFD < 0 {
            routeSocketFD = socket(PF_ROUTE, SOCK_RAW, 0)
            guard routeSocketFD >= 0 else { return errno }
            // Outcomes come from write(2)'s errno — nothing is ever read from this socket, and
            // an unread receive buffer on a long-lived routing socket would otherwise fill with
            // every other process's routing chatter.
            shutdown(routeSocketFD, SHUT_RD)
        }
        routeSeq &+= 1
        guard let msg = RouteKernel.message(type: type, seq: routeSeq, spec: spec) else {
            return EINVAL
        }
        let written = msg.withUnsafeBytes { raw in
            write(routeSocketFD, raw.baseAddress, raw.count)
        }
        // Failed writes are broadcast to listeners exactly like successful ones, so every
        // attempt counts toward the pacing budget.
        if Self.writePacer.recordWrite(nowNS: DispatchTime.now().uptimeNanoseconds) {
            usleep(Self.writePacer.pauseMicroseconds)
        }
        if written == msg.count { return nil }
        let err = errno
        if err == EBADF || err == EPIPE {
            // Socket itself is broken — reopen on the next call.
            close(routeSocketFD)
            routeSocketFD = -1
        }
        return err
    }

    private func errnoString(_ err: Int32) -> String {
        String(cString: strerror(err)) + " (errno \(err))"
    }

    /// Resolves the wire-format spec for a request. `iface:<name>` gateways become interface
    /// indices here — if the interface vanished, that is a normal failure, not a crash.
    private func specFor(destination: String, gateway: String, isNetwork: Bool) -> RouteKernel.Spec? {
        if gateway.hasPrefix("iface:") {
            let name = String(gateway.dropFirst(6))
            let index = if_nametoindex(name)
            guard index != 0 else { return nil }
            return RouteKernel.Spec(destination: destination,
                                    gateway: .interfaceIndex(UInt16(index)),
                                    isNetwork: isNetwork)
        }
        return RouteKernel.Spec(destination: destination,
                                gateway: .address(gateway),
                                isNetwork: isNetwork)
    }

    /// Snapshot of the live table, indexed by destination string (`RouteKernel.installIndex`):
    /// entries that could be "the route we would install", not kernel clones and not other
    /// programs' reject/blackhole placeholders, plus our own VPN Only blocks, which an install
    /// must replace. One silent sysctl replaces a `route -n get` fork — which also BROADCASTS a
    /// routing message to every listener — per destination.
    private func kernelSnapshot() -> [String: RouteKernel.KernelRoute] {
        guard let table = RouteKernel.currentTable() else { return [:] }
        return RouteKernel.installIndex(table)
    }

    /// The snapshot key a spec's destination corresponds to.
    private func snapshotKey(destination: String, isNetwork: Bool) -> String {
        guard isNetwork, let (network, prefix) = RouteCIDR.parse(destination) else {
            return destination.hasSuffix("/32") ? String(destination.dropLast(3)) : destination
        }
        return "\(network)/\(prefix)"
    }


    /// Install one route via the routing socket, never opening a window where the destination
    /// has no route:
    ///   1. no-op — the snapshot says the kernel already has exactly this route (ZERO events;
    ///      this is what makes a restart against an already-correct kernel completely silent).
    ///   2. RTM_CHANGE — a different route exists for the destination: rewrite in place.
    ///   3. RTM_ADD — nothing exists for it.
    ///   4. cross-retry for the race in between: ADD refused with EEXIST → CHANGE.
    private func installRoute(destination: String, gateway: String, isNetwork: Bool,
                              snapshot: [String: RouteKernel.KernelRoute]) -> (success: Bool, error: String?) {
        guard let spec = specFor(destination: destination, gateway: gateway, isNetwork: isNetwork) else {
            return (false, "cannot resolve gateway \(gateway)")
        }
        let key = snapshotKey(destination: destination, isNetwork: isNetwork)
        switch RouteKernel.installStep(current: snapshot[key], spec: spec) {
        case .alreadyCorrect:
            helperLog.debug("install \(destination, privacy: .public): already correct, no mutation")
            return (true, nil)
        case .change:
            // Route exists with a different egress — rewrite in place (one event, no gap).
            if routeSocketPerform(type: RTM_CHANGE, spec: spec) == nil {
                helperLog.info("install \(destination, privacy: .public): changed in place")
                return (true, nil)
            }
        case .replaceBlock:
            // Our VPN Only block. RTM_CHANGE keeps RTF_REJECT, so it goes, then the add below.
            let removed = deleteRoute(destination: destination)
            if !removed.success { return (false, removed.error) }
        case .add:
            break
        }
        var err = routeSocketPerform(type: RTM_ADD, spec: spec)
        if err == nil {
            helperLog.info("install \(destination, privacy: .public): added")
            return (true, nil)
        }
        if err == EEXIST {
            // A route landed between the snapshot and the add — converge with a change.
            err = routeSocketPerform(type: RTM_CHANGE, spec: spec)
            if err == nil {
                helperLog.info("install \(destination, privacy: .public): raced, changed in place")
                return (true, nil)
            }
        }
        let message = errnoString(err ?? EINVAL)
        helperLog.error("install \(destination, privacy: .public) failed: \(message, privacy: .public)")
        return (false, message)
    }

    /// Remove one route. "Not in table" (ESRCH) is SUCCESS — the goal state is "absent", and
    /// treating an already-gone route as a failure made teardown retain phantom records.
    private func deleteRoute(destination: String) -> (success: Bool, error: String?) {
        let isNetwork = destination.contains("/") && !destination.hasSuffix("/32")
        let spec = RouteKernel.Spec(destination: destination, gateway: .address("0.0.0.0"),
                                    isNetwork: isNetwork)
        let err = routeSocketPerform(type: RTM_DELETE, spec: spec)
        if err == nil {
            helperLog.info("delete \(destination, privacy: .public): removed")
            return (true, nil)
        }
        if err == ESRCH {
            helperLog.info("delete \(destination, privacy: .public): already absent")
            return (true, nil)
        }
        let message = errnoString(err!)
        helperLog.error("delete \(destination, privacy: .public) failed: \(message, privacy: .public)")
        return (false, message)
    }

    // MARK: - VPN Only blocks

    func addBlockRoutesBatch(destinations: [String], withReply reply: @escaping (Int, Int, [String], String?) -> Void) {
        Self.routeQueue.async {
            var successCount = 0
            var failedDestinations: [String] = []
            var lastError: String?

            for destination in destinations {
                Self.priorityLane.drain()
                guard self.allowsInstall(destination) else {
                    failedDestinations.append(destination)
                    continue
                }
                let result = self.installBlock(destination: destination)
                if result.success {
                    successCount += 1
                } else {
                    failedDestinations.append(destination)
                    lastError = result.error
                }
            }

            helperLog.info("addBlockRoutesBatch: \(destinations.count, privacy: .public) requested, \(successCount, privacy: .public) blocked, \(failedDestinations.count, privacy: .public) failed")
            reply(successCount, failedDestinations.count, failedDestinations, lastError)
        }
    }

    /// Puts a block in place of our route at the destination. An add that finds a route there
    /// deletes it and adds again (RTM_CHANGE cannot set RTF_REJECT), unless that route is not
    /// ours (`RouteKernel.blockMayReplace`): then the block is refused.
    private func installBlock(destination: String) -> (success: Bool, error: String?) {
        let spec = RouteKernel.blockSpec(destination: destination)
        var err = routeSocketPerform(type: RTM_ADD, spec: spec)
        if err == EEXIST {
            let key = snapshotKey(destination: destination, isNetwork: spec.isNetwork)
            // An unreadable table proves nothing about the owner, so it refuses too.
            guard let table = RouteKernel.currentTable(), RouteKernel.blockMayReplace(table: table, key: key) else {
                helperLog.info("block \(destination, privacy: .public): refused, its route is not ours or the table is unreadable")
                return (false, "another program owns the route, or the table could not be read")
            }
            let removed = deleteRoute(destination: destination)
            guard removed.success else { return removed }
            err = routeSocketPerform(type: RTM_ADD, spec: spec)
        }
        if err == nil {
            helperLog.info("block \(destination, privacy: .public): in place")
            return (true, nil)
        }
        let message = errnoString(err ?? EINVAL)
        helperLog.error("block \(destination, privacy: .public) failed: \(message, privacy: .public)")
        return (false, message)
    }

    /// The addresses among `ips` that already carry our host route to `gateway`, from one
    /// silent table read. Safe off `routeQueue`: it writes nothing.
    static func learnedRoutesInPlace(_ ips: [String], gateway: String) -> Set<String> {
        guard !ips.isEmpty, let table = RouteKernel.currentTable() else { return [] }
        return WildcardLookup.alreadyRouted(ips, gateway: gateway, table: table) { name in
            let index = if_nametoindex(name)
            return index == 0 || index > UInt32(UInt16.max) ? nil : UInt16(index)
        }
    }

    /// Installs the routes a wildcard learned, for `WildcardForwarder`. Call it on `routeQueue`.
    ///
    /// The same validation and install path as `addRoutesBatch`, with one more refusal: an
    /// address that already has a static host route someone else wrote (no `RTF_PROTO1`). That
    /// is how a VPN client pins its own server to the physical interface, and a zone that
    /// answers with the VPN server's address must not get to move it.
    /// - Returns: the addresses that now have the route.
    func installLearnedRoutes(_ ips: [String], gateway: String) -> [String] {
        guard isValidGateway(gateway) else { return [] }
        let snapshot = kernelSnapshot()
        var installed: [String] = []
        for ip in ips {
            if let current = snapshot[ip], current.isHost, !current.isOurs {
                helperLog.info("wildcard: refusing \(ip, privacy: .public), another program owns its host route")
                continue
            }
            guard allowsInstall(ip) else { continue }
            if installRoute(destination: ip, gateway: gateway, isNetwork: false, snapshot: snapshot).success {
                installed.append(ip)
            }
        }
        return installed
    }

    // MARK: - Hosts File Management
    
    func updateHostsFile(entries: [[String: String]], withReply reply: @escaping (Bool, String?) -> Void) {
        // Serialised alongside route mutations on the same queue. This is a read-modify-write of
        // /etc/hosts, so without it two concurrent XPC connections could read the same content and
        // the later write would silently discard the earlier update.
        Self.routeQueue.async {
            let result = self.performHostsUpdate(entries: entries)
            reply(result.success, result.error)
        }
    }

    /// The /etc/hosts read-modify-write itself. Always call it on `routeQueue`.
    private func performHostsUpdate(entries: [[String: String]]) -> (success: Bool, error: String?) {
        guard let currentContent = try? String(contentsOfFile: "/etc/hosts", encoding: .utf8) else {
            return (false, "Could not read /etc/hosts")
        }
        let pairs = entries.compactMap { entry -> (domain: String, ip: String)? in
            guard let domain = entry["domain"], let ip = entry["ip"] else { return nil }
            return (domain, ip)
        }
        // Written only on a change: with a large blocklist section in the file, every write stalls
        // every lookup on the Mac for seconds while mDNSResponder reads it again (3.5 to 4.7 s for a
        // small write at 100,000 names, docs/research/hosts-scale.md). The app calls this on every
        // DNS refresh, mostly with the same pins.
        guard let newContent = HostsPinSection.rewritten(currentContent, entries: pairs,
                                                         isValid: { isValidIP($1) && isValidDomain($0) }) else {
            return Self.hostsUnchanged()
        }
        return Self.writeHostsFile(newContent)
    }

    /// The reply for a hosts update that found the file already saying it: nothing written and
    /// nothing to flush (`HelperConstants.hostsUnchanged` tells the app to skip its flush). The
    /// mode is still put right, as a write would: a file the resolver cannot read is ignored whole.
    /// When it had to be put right the reply is a plain success, so the caches are flushed as after
    /// a write: the resolver was ignoring the file and must read it again.
    static func hostsUnchanged() -> (success: Bool, error: String?) {
        var info = stat()
        if stat("/etc/hosts", &info) == 0, info.st_mode & 0o777 != 0o644 {
            if chmod("/etc/hosts", 0o644) != 0 {
                let err = String(cString: strerror(errno))
                return (false, "Hosts file is unchanged but could not be made readable by the resolver (chmod 644: \(err))")
            }
            return (true, nil)
        }
        return (true, HelperConstants.hostsUnchanged)
    }

    /// Writes /etc/hosts atomically and makes it readable by the resolver. Always on `routeQueue`.
    static func writeHostsFile(_ newContent: String) -> (success: Bool, error: String?) {
        let hostsPath = "/etc/hosts"
        do {
            try newContent.write(toFile: hostsPath, atomically: true, encoding: .utf8)
        } catch {
            return (false, "Failed to write hosts file: \(error.localizedDescription)")
        }

        // The atomic write keeps whatever mode the file had. Another tool can leave /etc/hosts
        // at 0440 (seen on 2026-10-05: `cp /dev/stdin tmp && mv tmp /etc/hosts` from a pipe
        // creates 0440). mDNSResponder runs as `_mdnsresponder`, which is not in wheel, so it
        // cannot open such a file and every entry in it is ignored, ours included. The
        // resolver needs 0644, so set it every time rather than trust what we found.
        if chmod(hostsPath, 0o644) != 0 {
            let err = String(cString: strerror(errno))
            helperLog.error("hosts file written but chmod 644 failed: \(err, privacy: .public)")
            return (false, "Hosts file written but could not be made readable by the resolver (chmod 644: \(err))")
        }
        return (true, nil)
    }

    /// Set by SIGTERM before it removes the blocklist section; read and written on `routeQueue`
    /// only. A call queued behind the removal would otherwise write the section back just before
    /// `exit(0)`, and it would outlive the uninstall.
    private static var stopping = false

    /// The blocklist section (`HostsBlockSection`): replaced with `names`, or removed when there
    /// are none, and left alone when it already says so. Serialised with the route and pinned-name
    /// mutations, as `updateHostsFile` is.
    func setBlockedHosts(names: [String], withReply reply: @escaping (Bool, String?) -> Void) {
        Self.routeQueue.async {
            let result = Self.performBlockedHostsUpdate(names: names)
            reply(result.success, result.error)
        }
    }

    /// Always call it on `routeQueue`. Flushes the resolver caches after a real write only:
    /// without the flush a new section took seconds to a minute to take effect (an Apple silicon
    /// Mac on macOS 26.6.1: 1.9 s at 50,000 names, 60.8 s at 500,000).
    static func performBlockedHostsUpdate(names: [String]) -> (success: Bool, error: String?) {
        if stopping && !names.isEmpty { return (false, "helper stopping") }
        guard let current = try? String(contentsOfFile: "/etc/hosts", encoding: .utf8) else {
            return (false, "Could not read /etc/hosts")
        }
        let updated: String?
        do {
            updated = try HostsBlockSection.rewritten(current, names: names)
        } catch let refusal as HostsBlockSection.Refusal {
            helperLog.error("blocked hosts refused: \(refusal.message, privacy: .public)")
            return (false, refusal.message)
        } catch {
            return (false, error.localizedDescription)
        }
        // Nothing to write when the section already says this.
        guard let updated else {
            let unchanged = hostsUnchanged()
            // Only the mode was put right: the resolver must read the file again.
            if unchanged.success && unchanged.error == nil { flushResolverCaches() }
            return unchanged
        }
        let written = writeHostsFile(updated)
        if written.success {
            flushResolverCaches()
            helperLog.info("blocked hosts: section \(names.isEmpty ? "removed" : "written for \(names.count) names", privacy: .public)")
        }
        return written
    }

    /// Removes the blocklist section when the helper stops (SIGTERM: `launchctl bootout` on an
    /// upgrade or an uninstall, and at shutdown), so a helper that is gone leaves no block behind.
    /// Not at start: after a crash the section is still correct, and the app does not send it again
    /// after a restart.
    static func removeBlockedHostsSection() {
        routeQueue.sync {
            stopping = true
            let result = performBlockedHostsUpdate(names: [])
            if !result.success {
                helperLog.error("blocked hosts: could not remove the section: \(result.error ?? "?", privacy: .public)")
            }
        }
    }

    func flushDNSCache(withReply reply: @escaping (Bool) -> Void) {
        Self.flushResolverCaches()
        // Hosts write already succeeded; the app ignores this Bool. A
        // nonzero killall (no matching process) must not fail the update.
        reply(true)
    }

    /// `dscacheutil -flushcache` and `killall -HUP mDNSResponder`, each bounded. Shared with the
    /// wildcard forwarder, which flushes when its resolver files change so cached answers are
    /// asked again through the new path.
    static func flushResolverCaches() {
        // Best-effort: the app ignores this Bool and already recorded the hosts
        // write as success. A wedged child must not park this XPC thread.
        let dscache = Process()
        dscache.executableURL = URL(fileURLWithPath: "/usr/bin/dscacheutil")
        dscache.arguments = ["-flushcache"]
        dscache.standardOutput = FileHandle.nullDevice
        dscache.standardError = FileHandle.nullDevice
        logFlushOutcome("dscacheutil -flushcache", ProcessDeadline.run(dscache))

        let mdns = Process()
        mdns.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        mdns.arguments = ["-HUP", "mDNSResponder"]
        mdns.standardOutput = FileHandle.nullDevice
        mdns.standardError = FileHandle.nullDevice
        logFlushOutcome("killall -HUP mDNSResponder", ProcessDeadline.run(mdns))
    }
    
    // MARK: - Version
    
    func getVersion(withReply reply: @escaping (String) -> Void) {
        reply(HelperConstants.helperVersion)
    }

    func listTunnelOwners(withReply reply: @escaping (Bool, [[String: String]]) -> Void) {
        // Pure read of process/socket metadata — it changes nothing, so there is no gateway or
        // destination to validate here, unlike every mutating method on this protocol.
        reply(true, TunnelOwnership.sweep().map(\.asDictionary))
    }

    // MARK: - DNS Lookups

    // Off unless the user turns the DNS Lookups page on. Nothing from the caller reaches the
    // tcpdump command line; see DNSCapture.

    func startDNSCapture(withReply reply: @escaping (Bool, String?) -> Void) {
        let (ok, error) = DNSCapture.shared.start()
        reply(ok, error)
    }

    func stopDNSCapture(withReply reply: @escaping () -> Void) {
        DNSCapture.shared.stop()
        reply()
    }

    func drainDNSQueries(withReply reply: @escaping (Bool, [String]) -> Void) {
        let (running, names) = DNSCapture.shared.drain()
        reply(running, names)
    }

    // MARK: - Wildcard domains

    // Each spec is re-validated here (WildcardSpec.init?(dictionary:)); one the helper may not
    // act on is dropped, never half-applied. See WildcardForwarder.

    func setWildcards(specs: [[String: String]], context: [String: String],
                      withReply reply: @escaping (Bool, [String], String?) -> Void) {
        // Checked here too, at the privileged boundary: each spec becomes a root-written resolver file.
        guard specs.count <= WildcardSpec.maxSpecs else {
            helperLog.error("wildcard: refused \(specs.count, privacy: .public) specs, the limit is \(WildcardSpec.maxSpecs, privacy: .public)")
            reply(false, [], "Too many wildcards (\(specs.count)); the limit is \(WildcardSpec.maxSpecs)")
            return
        }
        let parsed = specs.compactMap(WildcardSpec.init(dictionary:))
        if parsed.count != specs.count {
            helperLog.error("wildcard: refused \(specs.count - parsed.count, privacy: .public) invalid spec(s)")
        }
        let result = WildcardForwarder.shared.configure(parsed, guard: WildcardSafetyGuard(dictionary: context))
        reply(result.ok, result.unserved, result.error)
    }

    func drainWildcardRoutes(withReply reply: @escaping (Bool, [[String: String]]) -> Void) {
        let (running, routes) = WildcardForwarder.shared.drain()
        reply(running, routes.map(\.dictionary))
    }

    func drainWildcardRoutes(acknowledging instance: String, through last: Int,
                             withReply reply: @escaping (Bool, [[String: String]], String, Int) -> Void) {
        let ack = instance.isEmpty ? nil : WildcardDrainAck(instance: instance, last: last)
        let (running, routes, receipt) = WildcardForwarder.shared.drain(acknowledging: ack)
        reply(running, routes.map(\.dictionary), receipt.instance, receipt.last)
    }

    // MARK: - Per-app routing's scoped default (R12)

    func setScopedDefaultRoute(interface: String, gateway: String, withReply reply: @escaping (Bool, String) -> Void) {
        let request: ScopedDefaultRequest?
        if interface.isEmpty && gateway.isEmpty {
            request = nil
        } else {
            // The same checks as the app's, again at the privileged boundary: a physical `en`
            // interface and a unicast IPv4 router, nothing else.
            guard ScopedDefaultRoute.isValidInterface(interface), ScopedDefaultRoute.isValidGateway(gateway) else {
                helperLog.error("scoped default: refused invalid interface or gateway")
                reply(false, "Invalid interface or gateway")
                return
            }
            request = ScopedDefaultRequest(interface: interface, gateway: gateway)
        }
        Self.routeQueue.async {
            reply(true, ScopedDefaultKeeper.shared.set(request).rawValue)
        }
    }

    // MARK: - Per-app routes (Routes method)

    /// The complete unscoped table, including other programs' reject routes. The ordinary
    /// batch index intentionally omits those, while the per-app guard must refuse them.
    private func appRouteSnapshot() -> [String: RouteKernel.KernelRoute]? {
        guard let table = RouteKernel.currentTable() else { return nil }
        var result: [String: RouteKernel.KernelRoute] = [:]
        for route in table where route.flags & RTF_UP != 0
            && route.flags & RTF_WASCLONED == 0
            && route.flags & RTF_IFSCOPE == 0 {
            result[route.destinationString] = route
        }
        return result
    }

    private func appRouteRefusal(_ refusal: WildcardSafetyGuard.Refusal) -> String {
        switch refusal {
        case .notPublic: return "notPublic"
        case .protected: return "protected"
        case .excludedHost: return "excludedHost"
        case .insideExcludedRange, .connectedNetwork: return "insideExcludedRange"
        }
    }

    private static func appRouteRefusals(_ ips: [String], reason: String) -> [String: String] {
        ips.reduce(into: [:]) { $0[$1] = reason }
    }

    func addAppRoutes(ips: [String], gateway: String, context: [String: String],
                      withReply reply: @escaping ([String], [String: String]) -> Void) {
        guard ips.count <= 64, isValidGateway(gateway) else {
            reply([], Self.appRouteRefusals(ips, reason: "invalid"))
            return
        }
        let guardContext = WildcardSafetyGuard(dictionary: context)
        Self.priorityLane.submit(on: Self.routeQueue) { [weak self] in
            guard let self else { reply([], Self.appRouteRefusals(ips, reason: "failed")); return }
            guard let snapshot = self.appRouteSnapshot() else {
                reply([], Self.appRouteRefusals(ips, reason: "failed"))
                return
            }
            var installed: [String] = []
            var refused: [String: String] = [:]
            var seen = Set<String>()
            // Each address once: a repeat would read the stale snapshot, try a second
            // RTM_ADD and come back EEXIST, refusing a route this call just installed.
            for ip in ips where seen.insert(ip).inserted {
                guard isValidIP(ip) else { refused[ip] = "invalid"; continue }
                if let reason = guardContext.refusal(for: ip) {
                    refused[ip] = self.appRouteRefusal(reason)
                    continue
                }
                switch RouteKernel.appRouteInstallStep(current: snapshot[ip], gateway: gateway) {
                case .alreadyInPlace:
                    installed.append(ip)
                case .refuse:
                    refused[ip] = "routedOtherwise"
                case .add:
                    guard let spec = self.specFor(destination: ip, gateway: gateway, isNetwork: false) else {
                        refused[ip] = "invalid"
                        continue
                    }
                    let err = self.routeSocketPerform(type: RTM_ADD, spec: spec)
                    if err == nil {
                        installed.append(ip)
                    } else {
                        // EEXIST is intentionally a refusal. It must never become RTM_CHANGE.
                        refused[ip] = err == EEXIST ? "routedOtherwise" : "failed"
                    }
                }
            }
            reply(installed, refused)
        }
    }

    func removeAppRoutes(ips: [String], gateway: String,
                         withReply reply: @escaping ([String], [String]) -> Void) {
        guard ips.count <= 64, isValidGateway(gateway) else {
            reply([], ips)
            return
        }
        Self.priorityLane.submit(on: Self.routeQueue) { [weak self] in
            guard let self else { reply([], ips); return }
            var removed: [String] = []
            var kept: [String] = []
            var seen = Set<String>()
            for ip in ips where seen.insert(ip).inserted {
                guard isValidIP(ip) else { kept.append(ip); continue }
                // The route table can change while this paced batch is running. Re-read ownership
                // immediately before each delete so a replacement by another program is kept.
                guard let snapshot = self.appRouteSnapshot() else { kept.append(ip); continue }
                guard let current = snapshot[ip] else {
                    removed.append(ip)
                    continue
                }
                guard RouteKernel.appRouteMayGo(current: current, gateway: gateway) else {
                    kept.append(ip)
                    continue
                }
                // A wildcard answered with this route and its record waits for the app's next
                // drain: the route is the wildcard's too. Kept; the app retries, and once the
                // drain lists the wildcard as an owner it drops its own entry without a delete.
                if WildcardForwarder.shared.learnedSinceDrain(ip: ip, gateway: gateway) {
                    kept.append(ip)
                    continue
                }
                let result = self.deleteRoute(destination: ip)
                result.success ? removed.append(ip) : kept.append(ip)
            }
            reply(removed, kept)
        }
    }

    /// Writes one message for a default route scoped to `interfaceIndex`. Nil on success, else
    /// the errno. Call it on `routeQueue`; only `ScopedDefaultKeeper` does.
    func writeScopedDefault(type: Int32, interfaceIndex: UInt16, gateway: String) -> Int32? {
        routeSocketPerform(type: type, spec: RouteKernel.scopedDefaultSpec(interfaceIndex: interfaceIndex, gateway: gateway))
    }

    // MARK: - Self-update

    private static let selfUpdateLock = NSLock()
    private static var selfUpdateInstalled = false

    /// Installs the helper from the app's bundle over this one (signature and version checked in
    /// `HelperSelfUpdate.install`), then exits so launchd starts the new file. The exit waits on
    /// the mutation queue, so a route batch already running finishes first; the app applies its
    /// routes again once the new helper answers.
    func updateHelper(fromPath path: String, withReply reply: @escaping (Bool, String?) -> Void) {
        // One update at a time across connections: two installs would share the staging file.
        HelperTool.selfUpdateLock.lock()
        defer { HelperTool.selfUpdateLock.unlock() }
        guard !HelperTool.selfUpdateInstalled else {
            reply(false, "an update is already installed; the helper is restarting")
            return
        }
        let running = HelperConstants.helperVersion
        switch HelperSelfUpdate.install(from: path, over: HelperSelfUpdate.installedHelperPath, running: running) {
        case .success(let version):
            helperLog.notice("self-update: installed v\(version, privacy: .public) over v\(running, privacy: .public); restarting")
            HelperTool.selfUpdateInstalled = true
            reply(true, nil)
            HelperTool.routeQueue.asyncAfter(deadline: .now() + 0.5) {
                WildcardForwarder.shared.shutdown()
                _ = ScopedDefaultKeeper.shared.set(nil, reason: "helper updating")
                exit(HelperSelfUpdate.restartExitStatus)
            }
        case .failure(let failure):
            helperLog.error("self-update refused: \(failure.message, privacy: .public)")
            reply(false, failure.message)
        }
    }

    private static func logFlushOutcome(_ name: String, _ outcome: ProcessDeadline.Outcome) {
        switch outcome {
        case .failedToStart:
            helperLog.error("\(name, privacy: .public) failed to start")
        case .timedOut:
            helperLog.error("\(name, privacy: .public) did not finish in time; killed")
        case .exited(let code) where code != 0:
            helperLog.error("\(name, privacy: .public) exited \(code, privacy: .public)")
        case .exited:
            break
        }
    }
    
    // MARK: - Validation
    
    private func isValidGateway(_ gateway: String) -> Bool {
        if gateway.hasPrefix("iface:") {
            return isValidInterfaceName(String(gateway.dropFirst(6)))
        }
        return isValidIP(gateway)
    }

    private func isValidInterfaceName(_ name: String) -> Bool {
        let validPrefixes = ["utun", "ipsec", "ppp", "gpd", "tun", "tap", "feth", "zt"]
        guard validPrefixes.contains(where: { name.hasPrefix($0) }) else { return false }
        return name.allSatisfy { $0.isLetter || $0.isNumber } && name.count <= 16
    }

    /// Build `route(8)` arguments for `verb` ("add" or "change"). Both take an identical argument
    /// shape, so `installRoute` can try an in-place change before falling back to an add.
    private func isValidIP(_ string: String) -> Bool {
        let parts = string.components(separatedBy: ".")
        guard parts.count == 4 else { return false }
        return parts.allSatisfy {
            guard let num = Int($0), num >= 0, num <= 255 else { return false }
            // Reject leading zeros (e.g., "010") — route interprets them as octal
            return String(num) == $0
        }
    }
    
    /// ADD/CHANGE only. DELETE still uses `isValidDestination` so leftover `/1`
    /// catch-alls from before 4.8.0 can be removed.
    private func allowsInstall(_ string: String) -> Bool {
        guard isValidDestination(string) else { return false }
        if DestinationInstallPolicy.refusesInstall(string) {
            helperLog.error("refusing install of \(string, privacy: .public) — /0 and /1 collide with full-tunnel VPN catch-alls")
            return false
        }
        return true
    }

    private func isValidDestination(_ string: String) -> Bool {
        // Refuse destinations owned by other networking software on this machine — Tailscale's
        // tailnet range and MagicDNS — plus kernel-reserved space. Enforced HERE, at the privileged
        // boundary, so the root daemon is the strictest layer rather than the most permissive; the
        // same reasoning that makes it reject /0.
        //
        // Without this, a VPN Only entry of exactly 100.64.0.0/10 reached `route change -net`,
        // matched on destination, and silently repointed Tailscale's own route into the corporate
        // tunnel — and teardown would then delete it outright. Mesh networking would break with
        // nothing indicating this app was responsible.
        if ProtectedDestinations.isProtected(string) {
            helperLog.error("refusing protected destination \(string, privacy: .public) — it belongs to another network service")
            return false
        }

        // Can be IP or CIDR notation
        if string.contains("/") {
            let parts = string.components(separatedBy: "/")
            guard parts.count == 2,
                  isValidIP(parts[0]),
                  let mask = Int(parts[1]),
                  mask >= 1 && mask <= 32 else {
            // /0 is the entire default route. The app-side validator already rejects it; the root
            // daemon must never be the MORE permissive layer, or a caller that slipped past the app
            // could hand the kernel a route that captures everything.
                return false
            }
            return true
        }
        return isValidIP(string)
    }
    
    private func isValidDomain(_ string: String) -> Bool {
        // Basic domain validation
        let domainRegex = #"^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?)*$"#
        return string.range(of: domainRegex, options: .regularExpression) != nil
    }
}
