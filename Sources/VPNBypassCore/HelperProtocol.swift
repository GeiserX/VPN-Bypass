// HelperProtocol.swift
// XPC Protocol shared between main app and privileged helper.

import Darwin
import Foundation
import Security

/// The bundle ID for the privileged helper tool
let kHelperToolMachServiceName = "com.geiserx.vpnbypass.helper"

/// Protocol for the helper tool - defines what privileged operations it can perform
@objc(HelperProtocol)
protocol HelperProtocol {
    
    /// Add a route to bypass VPN
    /// - Parameters:
    ///   - destination: IP address or CIDR range
    ///   - gateway: Gateway to route through
    ///   - isNetwork: Whether destination is a network (CIDR) or host
    ///   - reply: Callback with success status and optional error message
    func addRoute(
        destination: String,
        gateway: String,
        isNetwork: Bool,
        withReply reply: @escaping (Bool, String?) -> Void
    )
    
    /// Remove a route
    /// - Parameters:
    ///   - destination: IP address or CIDR range to remove
    ///   - reply: Callback with success status and optional error message
    func removeRoute(
        destination: String,
        withReply reply: @escaping (Bool, String?) -> Void
    )
    
    /// Add multiple routes in batch (faster for startup/VPN connect)
    /// - Parameters:
    ///   - routes: Array of dictionaries with "destination", "gateway", and "isNetwork" keys
    ///   - reply: Callback with success count, failure count, failed destinations, and optional error message
    func addRoutesBatch(
        routes: [[String: Any]],
        withReply reply: @escaping (Int, Int, [String], String?) -> Void
    )

    /// Remove multiple routes in batch (faster for cleanup/VPN disconnect)
    /// - Parameters:
    ///   - destinations: Array of IP addresses or CIDR ranges to remove
    ///   - reply: Callback with success count, failure count, failed destinations, and optional error message
    func removeRoutesBatch(
        destinations: [String],
        withReply reply: @escaping (Int, Int, [String], String?) -> Void
    )
    
    /// Replace each destination's route with a block (a reject route, `RouteKernel.blockSpec`),
    /// for VPN Only's listed addresses while the VPN is down. The routes are taken out with
    /// `removeRoutesBatch`, and an install over a block replaces it.
    /// - Parameters:
    ///   - destinations: IP addresses or CIDR ranges the app routed into the VPN
    ///   - reply: Callback with success count, failure count, failed destinations, and optional error message
    func addBlockRoutesBatch(
        destinations: [String],
        withReply reply: @escaping (Int, Int, [String], String?) -> Void
    )

    /// Update the hosts file with VPN bypass entries
    /// - Parameters:
    ///   - entries: Array of dictionaries with "domain" and "ip" keys
    ///   - reply: Callback with success status and optional error message
    func updateHostsFile(
        entries: [[String: String]],
        withReply reply: @escaping (Bool, String?) -> Void
    )
    
    /// Flush DNS cache after hosts file changes
    /// - Parameter reply: Callback with success status
    func flushDNSCache(withReply reply: @escaping (Bool) -> Void)
    
    /// Get the installed helper version
    /// - Parameter reply: Callback with version string
    func getVersion(withReply reply: @escaping (String) -> Void)

    /// Every `utun` on the machine with the process that created it, as plist dictionaries.
    ///
    /// Read-only and privileged for one reason: the descriptor lists of root-owned VPN daemons
    /// are unreadable to the app, which runs as the user. Measured on two machines, an
    /// unprivileged sweep sees only Apple's own tunnels and never Tailscale, GlobalProtect or a
    /// mesh VPN — the exact ones we need to name.
    /// - Parameter reply: `(true, rows)` when the sweep ran — `rows` may legitimately be empty
    ///   on a machine with no tunnels. The flag exists so a caller can tell that apart from
    ///   "could not ask", which matters because utun numbers are recycled: keeping a stale map
    ///   would paint a departed tunnel's label onto whatever claims its number next.
    func listTunnelOwners(withReply reply: @escaping (Bool, [[String: String]]) -> Void)

    /// Starts the opt-in DNS Lookups capture (a root tcpdump reading outgoing DNS queries), or
    /// renews the lease of one already running. The arguments are fixed in the helper.
    /// - Parameter reply: `(true, nil)` when it runs, `(false, reason)` when it could not start.
    func startDNSCapture(withReply reply: @escaping (Bool, String?) -> Void)

    /// Stops the capture and forgets every name not yet drained.
    func stopDNSCapture(withReply reply: @escaping () -> Void)

    /// The queried names since the last drain, oldest first. Renews the lease; without a drain
    /// for a minute the helper stops the capture by itself.
    /// - Parameter reply: whether the capture is still running, and the names.
    func drainDNSQueries(withReply reply: @escaping (Bool, [String]) -> Void)

    /// Sets the wildcard domains the helper serves (`WildcardSpec.dictionary` each). For every
    /// one it writes `/etc/resolver/<suffix>` pointing at its forwarder on 127.0.0.1:53530 and
    /// runs the forwarder; an empty list stops it and removes every resolver file it wrote. A
    /// call renews the lease like a drain does.
    /// - Parameters:
    ///   - context: `WildcardSafetyGuard.dictionary`, the addresses no wildcard may learn.
    ///   - reply: `(true, unserved, nil)` when the list is in place; `unserved` holds the
    ///     suffixes whose resolver file belongs to someone else and was left alone.
    ///     `(false, [], reason)` when nothing could be served.
    func setWildcards(
        specs: [[String: String]],
        context: [String: String],
        withReply reply: @escaping (Bool, [String], String?) -> Void
    )

    /// The routes wildcards learned since the last drain (`LearnedWildcardRoute.dictionary`
    /// each, no names). Renews the lease; without a drain or a set for two minutes the helper
    /// stops the forwarder and removes its resolver files by itself.
    /// - Parameter reply: whether the forwarder is running, and the routes.
    func drainWildcardRoutes(withReply reply: @escaping (Bool, [[String: String]]) -> Void)

    /// The drain with receipts: forgets the routes `instance`/`last` confirm (the receipt of the
    /// app's previous drain; another helper run's confirms nothing) and hands out every learned
    /// route the app has not confirmed, so a reply the app never got comes again. Until its
    /// receipt, a route keeps a per-app release off it (`removeAppRoutes`). Renews the lease
    /// like `drainWildcardRoutes`. Since 2.12.0.
    /// - Parameter reply: whether the forwarder is running, the routes, and the receipt to send
    ///   with the next drain (this helper run's instance and the last record handed out).
    func drainWildcardRoutes(acknowledging instance: String, through last: Int,
                             withReply reply: @escaping (Bool, [[String: String]], String, Int) -> Void)

    /// Replaces this helper with the one at `path` (the copy inside the calling app's bundle),
    /// then exits so launchd starts the new one. Takes no password: the helper is already root.
    /// The helper copies the file into its own root-only folder first and installs that copy
    /// only when it is signed by our team as the helper (`HelperSelfUpdate.candidateRequirement`)
    /// and carries a newer version than its own. Since 2.8.0.
    /// - Parameter reply: `(true, nil)` when the new helper is in place and this one is about
    ///   to exit, `(false, reason)` when nothing changed.
    func updateHelper(fromPath path: String, withReply reply: @escaping (Bool, String?) -> Void)

    /// Per-app routing's scoped default route on the physical interface (R12,
    /// `ScopedDefaultRoute`): `route -n add -ifscope <interface> default <gateway>`, added only
    /// when the interface has no scoped default and carries its unscoped default through that
    /// gateway. An empty interface removes ours. The helper tracks what it added and removes it
    /// by itself when no call renews it for `ScopedDefaultKeeper.leaseSeconds`, at start and on
    /// SIGTERM. Never touches the unscoped default or a VPN's routes. Since 2.9.0.
    /// - Parameters:
    ///   - interface: a physical interface (`en` and digits), or "" to remove ours.
    ///   - gateway: its router, a dotted IPv4 address ("" with an empty interface).
    ///   - reply: `(true, ScopedDefaultOutcome raw value)`, or `(false, reason)` for arguments
    ///     the helper refused.
    func setScopedDefaultRoute(interface: String, gateway: String, withReply reply: @escaping (Bool, String) -> Void)

    /// Sets the blocklist section of `/etc/hosts` (`HostsBlockSection`): one `0.0.0.0 name` line
    /// per name, built by the helper; an empty list removes the section. A name another line of
    /// the file maps is skipped. Flushes the resolver caches after a write; a call that changes
    /// nothing writes and flushes nothing. The helper removes the section when it stops (SIGTERM).
    /// Since 2.11.0.
    /// - Parameters:
    ///   - names: host names; more than `HostsBlockSection.maxNames`, or any name
    ///     `HostsBlockSection.isValidName` refuses, refuses the whole call.
    ///   - reply: `(true, nil)` when the section says `names`, `(false, reason)` when nothing
    ///     was written.
    func setBlockedHosts(names: [String], withReply reply: @escaping (Bool, String?) -> Void)

    // MARK: Since 2.12.0

    /// Routes for the servers per-app routing's Routes method found the listed apps connected to.
    /// Each address must pass `WildcardSafetyGuard(dictionary: context)` (around the VPN: public only,
    /// no excluded host or range), then `RouteKernel.appRouteInstallStep` over one silent table read
    /// (clones ignored): added (RTF_PROTO1 host route to `gateway`) only where nothing comparable is
    /// there; already in place when our host route to `gateway` is; refused otherwise (another
    /// program's host route, our route through another gateway, a block). EEXIST on the add refuses,
    /// never rewrites. Runs on `routeQueue` through `priorityLane`. At most 64 addresses. Since 2.12.0.
    /// - reply: addresses that now have the route; refused ones -> reason code
    ///   (notPublic, protected, excludedHost, insideExcludedRange, routedOtherwise, invalid, failed).
    func addAppRoutes(ips: [String], gateway: String, context: [String: String],
                      withReply reply: @escaping ([String], [String: String]) -> Void)

    /// Removes the host routes at `ips` that are ours (RTF_PROTO1), not blocks, and go to `gateway`;
    /// leaves every other route alone. An absent route counts as removed. On `routeQueue`, one table
    /// read. At most 64. Since 2.12.0.
    /// - reply: removed; kept (not ours, another gateway, a block, or the delete failed).
    func removeAppRoutes(ips: [String], gateway: String,
                         withReply reply: @escaping ([String], [String]) -> Void)
}

// MARK: - Helper Constants

struct HelperConstants {
    // 1.6.0: helper pins the installing app's cdhash (Helper/HelperTool.swift) so a
    // locally forged binary that merely claims our identifier under ad-hoc signing can
    // no longer drive the root helper. Bumped from 1.5.0 so installed helpers update.
    // 1.7.0: helper verifies XPC callers by the kernel AUDIT TOKEN instead of the reusable,
    // race-prone PID (closes a PID-reuse window where a forged process could momentarily
    // impersonate the app). This code shipped in app 3.1.0 but helperVersion was NOT bumped,
    // so installed 1.6.0 helpers never reinstalled and never received it; bumping to 1.7.0
    // makes existing installs detect the mismatch, reinstall, and actually get the hardening.
    // 1.8.0: helper is FAIL-CLOSED on the cdhash pin — it REJECTS every caller when the
    // pin is absent/malformed instead of falling back to the (forgeable under ad-hoc
    // signing) identifier-only requirement. To keep that from bricking the real app, the
    // installer now GUARANTEES the pin (modern path verifies it and falls back to the
    // atomic legacy install; legacy fails rather than install pin-less), and readiness
    // self-heals a missing/stale pin by reinstalling. Bumped from 1.7.0 so existing
    // (possibly pin-less, identifier-only) helpers detect the mismatch and reinstall to
    // the fail-closed + guaranteed-pin build.
    // 1.11.0: fixes a way the 1.10.0 read-before-write check could skip a route it should have
    // written. It ignored `flags:` entirely, so a kernel-CLONED route (the default route carries
    // PRCLONING, so macOS mints ephemeral host routes inheriting the parent's gateway) echoed back
    // our exact destination with a matching gateway and was accepted as "already correct" — we
    // skipped the write, recorded the route as applied, and the clone then expired. Silent. It now
    // rejects WASCLONED/REJECT/BLACKHOLE and requires the matched route to be the KIND being
    // installed. Network routes are no longer excluded from the check either (they were, so VPN
    // Only rewrote both catch-alls on every apply). Also bounds the wait on every `route`
    // subprocess — since 1.9.0 one wedged child would block the whole serial mutation queue for the
    // life of the daemon — and rejects /0 at the privileged boundary, which the app already did.
    // 1.10.0: the helper now READS before it writes (#65). Callers re-apply the same route set
    // constantly (DNS refresh, failed-domain retries, status passes); 1.9.0 still issued a
    // `route change` for every one of those, and every write is a kernel route-change event that
    // other VPN clients react to by re-validating their tunnel. installRoute now asks
    // `route -n get` first and returns success WITHOUT writing when the route is already correct,
    // so steady state costs zero mutations. Every mutation path also logs now — 1.9.0 logged only
    // batches and failures, which hid per-route churn completely.
    // 1.9.0: the helper no longer issues a blind `route delete` before every `route add` (#65).
    // That cost two kernel mutations per route even when the route was already correct, and it
    // briefly REMOVED the route — every mutation raises a kernel route-change event, and
    // GlobalProtect re-validates its gateway route on each one, tearing down its tunnel when the
    // lookup transiently fails. It now changes-in-place, adds only when nothing was there, and
    // replaces only as a last resort. Route/hosts mutations are also serialised across XPC
    // connections (concurrent handlers were producing simultaneous /sbin/route processes), and the
    // helper finally emits os_log records. Bumped from 1.8.0 so installed helpers pick this up.
    // 2.1.0: kernel writes are PACED (RouteKernel.WritePacer). Every RTM write is broadcast to
    // every open routing socket and the kernel silently drops messages for a full receive
    // buffer, so an uninterrupted several-hundred-message batch could swallow the reply of a
    // concurrent `route -n get` — observed as GlobalProtect's gateway-route read timing out
    // seconds after our batch and tearing the tunnel down. A 200ms pause every 32 writes keeps
    // any listener's backlog under one buffer. Bumped so installed helpers pick this up.
    // 2.1.1: flushDNSCache bounds dscacheutil / killall -HUP mDNSResponder (3s each) instead
    // of waitUntilExit() with no deadline. A wedged child used to park the XPC thread for
    // the life of the daemon after the app had already dropped the 30s hosts-update
    // connection. Bumped so installed 2.1.0 helpers reinstall and pick this up.
    // 2.2.1: ADD/CHANGE refuses prefix <= 1 (`0.0.0.0/1`, `128.0.0.0/1`, and any other
    // /0 or /1). Those collide with wg-quick / OpenVPN `redirect-gateway def1`. DELETE
    // of the same destinations stays allowed so leftover pre-4.8.0 catch-alls can be
    // cleaned up. Bumped so installed 2.2.0 helpers reinstall and pick this up.
    // 2.3.0: releases are signed with our Developer ID, so the helper accepts a caller by the
    // app's identifier signed by our team (HelperAuthPolicy.callerRequirement) and the cdhash pin
    // is gone. A 2.2.1 helper rejects the signed app (its pin holds the old ad-hoc cdhash), and
    // that rejection is what sends the app to reinstall it.
    // 2.3.1: every hosts write ends with chmod 644. The atomic write kept the mode it found, and
    // a 0440 /etc/hosts left by another tool is unreadable to mDNSResponder (not in wheel), so
    // every entry was silently ignored. Bumped so installed 2.3.0 helpers reinstall and pick this up.
    // 2.4.0: the opt-in DNS Lookups capture (#176): start/stop/drain of one fixed-argument
    // tcpdump. Bumped so installed 2.3.1 helpers, which have no such methods, reinstall.
    // 2.5.0: always-on wildcard domains: a DNS forwarder on 127.0.0.1:53530, the resolver files
    // that point at it, and set/drain calls for them. Bumped so installed 2.4.0 helpers reinstall.
    // 2.6.0: VPN Only blocks (addBlockRoutesBatch): reject routes for the listed addresses
    // while the VPN is down, and an install over one of them deletes it first, because
    // RTM_CHANGE keeps RTF_REJECT. Bumped so installed 2.5.0 helpers, which have neither,
    // reinstall.
    // 2.7.0: the wildcard forwarder asks the resolver that serves a name under another
    // program's domain (spec `delegated`: Tailscale's MagicDNS, a VPN's split DNS) and learns
    // no route from it (6.0.7). That code and 6.0.3/6.0.4's edits to WildcardDNS.swift and
    // TunnelOwnership.swift shipped with 2.6.0 unchanged, so installed helpers kept the old
    // forwarder and tailnet names under *.ts.net stayed NXDOMAIN. Bumped so installed 2.6.0
    // helpers reinstall; scripts/check-helper-version.py now fails CI on a missed bump.
    // 2.8.0: updateHelper(fromPath:) — the running helper installs the copy from a newer app's
    // bundle over itself and restarts, so a helper update needs no administrator password
    // (HelperSelfUpdate). The binary now embeds its Info.plist, which carries the version the
    // next helper checks. Updating TO 2.8.0 still asks for the password once: older helpers
    // do not have the call.
    // 2.9.0: setScopedDefaultRoute — per-app routing's scoped default on the physical
    // interface (R12, ScopedDefaultRoute / Helper/ScopedDefaultKeeper.swift), so listed apps get
    // around a VPN that covers the internet with 0/1 + 128/1 on their first connect. A 2.8.0
    // helper installs this one itself (updateHelper), with no password.
    // 2.10.0: a wildcard can block its names (WildcardSpec.block, the Block route): the
    // forwarder answers NXDOMAIN without asking an upstream (WildcardLookup.reply, WildcardDNS.swift).
    // A 2.9.0 helper refuses such a spec (it has no gateway) and serves the others; the app holds
    // the Block wildcards back until the helper is 2.10.0. A 2.8.0 or later helper installs this
    // one itself (updateHelper), with no password.
    // 2.11.0: setBlockedHosts — the blocklist section of /etc/hosts (HostsBlockSection), one
    // `0.0.0.0 name` line per name, apart from the pinned names, removed on SIGTERM. The pin
    // writer no longer counts the blocklist's names as another tool's, and drops the blocklist
    // row of a name it pins, so the pin wins. Neither hosts writer writes or flushes when the
    // file would not change; both then reply `hostsUnchanged`. A 2.8.0 or later helper installs
    // this one itself (updateHelper), with no password.
    // 2.11.1: the wildcard forwarder gives up on its upstreams after 4 s in all and answers
    // SERVFAIL; a TCP connect to a server the bound interface cannot reach no longer blocks
    // for minutes.
    // 2.12.0: addAppRoutes/removeAppRoutes (per-app routing by routes: guarded add, refuse on
    // another program's route, guarded delete); a wildcard around the VPN may ask a DNS server on
    // this Mac (spec "local": loopback upstream, socket not bound) (#297). A 2.8.0 or later helper
    // installs this one itself.
    static let helperVersion = "2.12.0"
    static let bundleID = "com.geiserx.vpnbypass.helper"
    static let hostMarkerStart = "# VPN-BYPASS-MANAGED - START"
    static let hostMarkerEnd = "# VPN-BYPASS-MANAGED - END"
    /// The text a 2.11.0 or later helper puts in a successful hosts reply (`updateHostsFile`,
    /// `setBlockedHosts`) when the file already said it: nothing was written, so there is
    /// nothing to flush. An older helper replies nil and always wrote.
    static let hostsUnchanged = "unchanged"

    /// The main app's code-signing identifier.
    static let appSigningIdentifier = "com.geiserx.vpn-bypass"

    /// The Developer ID team that signs releases. It is the OU of the signing certificate and
    /// appears in every signed binary (`codesign -dv` prints it as TeamIdentifier).
    static let teamIdentifier = "624WUVM8B4"

    /// Where helpers 1.6.0 to 2.2.1 kept the installing app's cdhash. The app checks for it to
    /// spot such a helper, which refuses a signed app, and the installer deletes it.
    static let legacyCDHashPinPath = "/Library/PrivilegedHelperTools/com.geiserx.vpnbypass.helper.cdhash"
}

// MARK: - Helper Authorization Policy (pure, testable seam)

/// Pure authorization-policy decisions for the privileged helper. Lives in this file on
/// purpose: `HelperProtocol.swift` is the ONE source file compiled BOTH into the standalone
/// helper binary (`make build-helper` uses an explicit file list) AND into the VPNBypassCore
/// module, so the helper can enforce these decisions and the test target can exercise them
/// without duplicating logic or touching the helper build's file list.
enum HelperAuthPolicy {

    /// The code-signing requirement the helper enforces on every XPC caller: the app's
    /// identifier, on a certificate Apple issued to our team. The identifier alone is forgeable
    /// by any local binary (`codesign -s - -i com.geiserx.vpn-bypass`); the team is not, since
    /// only Apple can issue a certificate with our team in its OU. An ad-hoc build of the app,
    /// such as a local `swift build`, does not satisfy it.
    static let callerRequirement =
        "anchor apple generic and identifier \"\(HelperConstants.appSigningIdentifier)\" "
        + "and certificate leaf[subject.OU] = \"\(HelperConstants.teamIdentifier)\""
}

// MARK: - Helper self-update (shared by the helper and the tests)

/// How a running helper replaces itself with the copy shipped in a newer app, with no
/// administrator password. Before 2.8.0 every helper update went through the password prompt,
/// even though the old helper, running as root, could do the copy itself. Lives here so the
/// helper runs this exact code and the test target can exercise it.
///
/// What keeps it safe: the helper installs only a file that is signed by our Developer ID team
/// with the helper's own identifier, and only a newer version than itself, so a caller cannot
/// swap in an unsigned binary or roll the helper back to an older signed one. The check runs on
/// a copy in `/Library/PrivilegedHelperTools`, which only root can write, so the file cannot
/// change between the check and the rename. The installed file stays root-owned, as before.
enum HelperSelfUpdate {

    /// Where the helper and its launchd plist are installed.
    static let installedHelperPath = "/Library/PrivilegedHelperTools/\(HelperConstants.bundleID)"
    static let installedPlistPath = "/Library/LaunchDaemons/\(HelperConstants.bundleID).plist"

    /// The code requirement a replacement must meet: the helper's identifier, on a certificate
    /// Apple issued to our team (the same shape as `HelperAuthPolicy.callerRequirement`).
    static let candidateRequirement =
        "anchor apple generic and identifier \"\(HelperConstants.bundleID)\" "
        + "and certificate leaf[subject.OU] = \"\(HelperConstants.teamIdentifier)\""

    /// The helper is a few MB; anything far larger is not ours, and is not read into memory.
    static let maxCandidateBytes = 64 << 20

    /// The status the helper exits with after replacing itself. Not 0: the launchd plist has
    /// `KeepAlive` `SuccessfulExit` false, so launchd starts the new file at once.
    static let restartExitStatus: Int32 = 75   // EX_TEMPFAIL

    enum Failure: Error, Equatable {
        case unreadable(String)
        case notARegularFile
        case tooLarge(Int)
        case badSignature(Int32)
        case noVersion
        case notNewer(candidate: String, running: String)
        case writeFailed(String)

        var message: String {
            switch self {
            case .unreadable(let why): return "cannot read the new helper: \(why)"
            case .notARegularFile: return "the new helper is not a regular file"
            case .tooLarge(let bytes): return "the new helper is \(bytes) bytes, too large to be ours"
            case .badSignature(let status): return "the new helper is not signed by our team as the helper (OSStatus \(status))"
            case .noVersion: return "the new helper carries no version in its signed Info.plist"
            case .notNewer(let candidate, let running): return "the new helper is v\(candidate), not newer than the running v\(running)"
            case .writeFailed(let why): return "cannot install the new helper: \(why)"
            }
        }
    }

    /// Whether dotted version `candidate` is strictly newer than `running` (numeric parts,
    /// missing parts count as 0, so 2.8 equals 2.8.0). A part that is not a number (`0-rc`,
    /// an empty part) makes it not newer: the helper's versions are plain numbers.
    static func isNewer(_ candidate: String, than running: String) -> Bool {
        func parts(_ v: String) -> [Int]? {
            let p = v.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
            return p.contains(where: { $0 == nil || $0! < 0 }) ? nil : p.compactMap { $0 }
        }
        guard let a = parts(candidate), let b = parts(running) else { return false }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// Checks the signature of the file at `path` against `requirement` (every architecture,
    /// strict) and returns the version from its signed Info.plist.
    static func verifiedVersion(at path: String, requirement: String = candidateRequirement) -> Result<String, Failure> {
        var staticCode: SecStaticCode?
        var status = SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &staticCode)
        guard status == errSecSuccess, let code = staticCode else { return .failure(.badSignature(status)) }
        var secRequirement: SecRequirement?
        status = SecRequirementCreateWithString(requirement as CFString, [], &secRequirement)
        guard status == errSecSuccess, let req = secRequirement else { return .failure(.badSignature(status)) }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        status = SecStaticCodeCheckValidity(code, flags, req)
        guard status == errSecSuccess else { return .failure(.badSignature(status)) }
        var info: CFDictionary?
        status = SecCodeCopySigningInformation(code, [], &info)
        guard status == errSecSuccess,
              let plist = (info as? [String: Any])?[kSecCodeInfoPList as String] as? [String: Any],
              let version = plist["CFBundleShortVersionString"] as? String, !version.isEmpty else {
            return .failure(.noVersion)
        }
        return .success(version)
    }

    /// Replaces `destination` with the file at `source` when that file passes
    /// `verifiedVersion` and is newer than `running`. Copies first, checks the copy, then renames
    /// it over `destination`, so a running helper keeps its own file until the rename and a
    /// failure leaves `destination` untouched. Returns the installed version. Root only in the
    /// helper; the tests point it at temporary files.
    static func install(from source: String, over destination: String, running: String,
                        requirement: String = candidateRequirement) -> Result<String, Failure> {
        // One descriptor for the type check, the size check and the read, so the path cannot be
        // swapped for a FIFO or a device between them (a FIFO would hang the helper). No-follow
        // on the last component; non-blocking so opening a FIFO returns at once.
        let sourceFD = open(source, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard sourceFD >= 0 else { return .failure(.unreadable("open \(source): \(String(cString: strerror(errno)))")) }
        defer { close(sourceFD) }
        var info = stat()
        guard fstat(sourceFD, &info) == 0 else { return .failure(.unreadable(String(cString: strerror(errno)))) }
        guard info.st_mode & S_IFMT == S_IFREG else { return .failure(.notARegularFile) }
        guard info.st_size <= maxCandidateBytes else { return .failure(.tooLarge(Int(info.st_size))) }
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 1 << 16)
        while data.count <= maxCandidateBytes {
            let n = chunk.withUnsafeMutableBytes { read(sourceFD, $0.baseAddress, $0.count) }
            if n < 0 { return .failure(.unreadable("read \(source): \(String(cString: strerror(errno)))")) }
            if n == 0 { break }
            data.append(contentsOf: chunk[0..<n])
        }
        guard data.count <= maxCandidateBytes else { return .failure(.tooLarge(data.count)) }

        let staging = destination + ".update"
        unlink(staging)
        let fd = open(staging, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o544)
        guard fd >= 0 else { return .failure(.writeFailed("open \(staging): \(String(cString: strerror(errno)))")) }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        let synced = fsync(fd) == 0
        close(fd)
        guard written == data.count, synced else {
            unlink(staging)
            return .failure(.writeFailed("write \(staging) failed"))
        }
        // open() applied the umask; the helper is 0544 as the password installer leaves it.
        chmod(staging, 0o544)

        switch verifiedVersion(at: staging, requirement: requirement) {
        case .failure(let failure):
            unlink(staging)
            return .failure(failure)
        case .success(let version):
            guard isNewer(version, than: running) else {
                unlink(staging)
                return .failure(.notNewer(candidate: version, running: running))
            }
            guard rename(staging, destination) == 0 else {
                let why = String(cString: strerror(errno))
                unlink(staging)
                return .failure(.writeFailed("rename onto \(destination): \(why)"))
            }
            return .success(version)
        }
    }
}

/// CIDR helpers shared by the app and the privileged helper.
///
/// These live here, rather than in `HelperTool.swift`, specifically so they are testable: the helper
/// target is a root LaunchDaemon that is never linked into the test bundle, whereas this file is
/// compiled into both. The helper's `routeAlreadyCorrect` depends on getting these exactly right —
/// a wrong netmask makes it skip a route write that was genuinely needed, which is silent.
public enum RouteCIDR {
    /// Split `"10.0.0.0/8"` into `("10.0.0.0", 8)`. Returns nil for anything that is not a
    /// well-formed IPv4 CIDR with a canonical, in-range prefix.
    public static func parse(_ cidr: String) -> (network: String, prefixLength: Int)? {
        let parts = cidr.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let network = String(parts[0])
        let prefixText = String(parts[1])
        // Reject non-canonical forms ("08", "+8") so they can never round-trip to a different value
        // than the one the caller believes it asked for.
        guard let prefix = Int(prefixText), String(prefix) == prefixText, (0...32).contains(prefix) else { return nil }
        let octets = network.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return nil }
        for octet in octets {
            guard let value = Int(octet), String(value) == octet, (0...255).contains(value) else { return nil }
        }
        return (network, prefix)
    }

    /// Expand a prefix length into the dotted netmask `route(8)` prints, e.g. 1 -> "128.0.0.0",
    /// 8 -> "255.0.0.0", 24 -> "255.255.255.0". A /0 is reported by `route` as "default", not
    /// "0.0.0.0", so it is returned as such to match what we would be comparing against.
    public static func netmaskString(prefixLength: Int) -> String {
        guard (1...32).contains(prefixLength) else { return "default" }
        let mask = UInt32.max << (32 - UInt32(prefixLength))
        return "\((mask >> 24) & 0xFF).\((mask >> 16) & 0xFF).\((mask >> 8) & 0xFF).\(mask & 0xFF)"
    }
}

/// Destinations the privileged helper must not ADD or CHANGE.
///
/// A `/0` or `/1` covers half or all of IPv4. WireGuard (`wg-quick`) and OpenVPN
/// `redirect-gateway def1` already own `0.0.0.0/1` + `128.0.0.0/1`. An ADD/CHANGE
/// of those (or of `10.0.0.0/1`, which the kernel stores as `0.0.0.0/1`) rewrites
/// the VPN's own catch-alls; teardown then deletes them. DELETE stays allowed so
/// leftover pre-4.8.0 `/1`s can still be removed. Lives here so the helper, the
/// app, and tests share one decision (same reason `HelperAuthPolicy` lives here).
public enum DestinationInstallPolicy {
    public static func refusesInstall(_ destination: String) -> Bool {
        let d = destination.trimmingCharacters(in: .whitespaces)
        guard let (_, prefix) = RouteCIDR.parse(d) else { return false }
        return prefix <= 1
    }
}


/// Parses `networksetup -listnetworkserviceorder` into the ordered list of enabled service names.
///
/// Lives here (compiled into both targets) so it is unit-testable.
///
/// Why this exists: gateway detection used to try a HARDCODED list of service names — "Wi-Fi",
/// "Ethernet", "USB 10/100/1000 LAN", "Thunderbolt Ethernet", "USB-C LAN". Any Mac whose active
/// link is named something else (docks in particular: "USB3.0 5K Graphic Docking", "Dell Universal
/// Dock D6000") matched nothing, so detection fell through to `route -n get default` — which, once
/// a VPN is connected, returns the VPN's OWN tunnel gateway. Every "bypass" route was then
/// installed pointing INTO the tunnel, and every VPN state change moved the gateway and triggered a
/// full re-apply. Enumerating the real services removes the guesswork.
public enum NetworkServiceOrder {
    /// Service names in the order macOS will use them. Disabled services (prefixed `*`) are skipped.
    ///
    /// Expected input lines look like:
    ///   `(1) Wi-Fi`
    ///   `(Hardware Port: Wi-Fi, Device: en0)`
    ///   `(*2) Thunderbolt Bridge`      <- disabled
    public static func parse(_ output: String) -> [String] {
        var services: [String] = []
        for rawLine in output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            // Only the numbered heading lines name a service; the "(Hardware Port: …)" lines do not.
            guard line.hasPrefix("("), let close = line.firstIndex(of: ")") else { continue }
            let tag = String(line[line.index(after: line.startIndex)..<close])
            // Skip disabled services, which macOS marks with a leading asterisk.
            guard !tag.hasPrefix("*"), Int(tag) != nil else { continue }
            let name = String(line[line.index(after: close)...]).trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { services.append(name) }
        }
        return services
    }
}

/// Destinations this app must NEVER install, change, or delete, because they belong to other
/// networking software sharing the machine — or to the kernel itself.
///
/// Enforced at the privileged boundary (the root daemon), deliberately: the helper must be the
/// strictest layer, never the most permissive. Whatever the app asks for, these are refused.
///
/// The motivating case is Tailscale. It runs alongside this app in mesh mode, owns `100.64.0.0/10`
/// and answers DNS on `100.100.100.100`. Nothing previously stopped a route for either from being
/// written: a user CIDR of exactly `100.64.0.0/10` in VPN Only would reach `route change -net`,
/// match on destination, and silently repoint Tailscale's own route into the corporate tunnel —
/// and teardown would then delete it outright. Mesh networking would break with no indication that
/// this app was responsible.
///
/// Note this is the UNCONDITIONAL list only. Individual host routes that merely fall inside CGNAT
/// are a policy question for the app layer, which knows whether Tailscale is actually running;
/// blocking them here would break legitimate Zscaler/WARP setups that share the same range.
public enum ProtectedDestinations {
    /// Tailscale's CGNAT range. A destination equal to it, or covering it, is refused.
    public static let tailscaleCGNAT = (network: "100.64.0.0", prefix: 10)
    /// Tailscale MagicDNS.
    public static let magicDNS = "100.100.100.100"

    public static func isProtected(_ destination: String) -> Bool {
        let d = destination.trimmingCharacters(in: .whitespaces)

        // MagicDNS, in host or /32 form.
        if d == magicDNS || d == "\(magicDNS)/32" { return true }

        if let (network, prefix) = RouteCIDR.parse(d) {
            // The tailnet range itself, or any prefix that COVERS it — a shorter prefix on the same
            // network wins longest-prefix match against Tailscale's own route just as surely.
            if network == tailscaleCGNAT.network && prefix <= tailscaleCGNAT.prefix { return true }
            // Kernel-reserved space nothing here should ever route.
            if network == "127.0.0.0" { return true }
            if network == "169.254.0.0" { return true }
            if network == "224.0.0.0" { return true }
        }

        // Host forms of the same reserved space.
        if d.hasPrefix("127.") || d.hasPrefix("169.254.") { return true }
        if d == "255.255.255.255" { return true }

        return false
    }
}

// MARK: - VPN interface selection

/// One tunnel considered as "the VPN", with everything the choice depends on already resolved.
public struct VPNCandidate: Equatable, Sendable {
    public let interface: String
    public let isUp: Bool
    public let isTunnel: Bool
    /// The address looks like a corporate VPN address (see `isCorporateVPNIP`).
    public let isCorporateAddress: Bool
    /// This is Tailscale's own utun.
    public let isTailscale: Bool

    public init(interface: String, isUp: Bool, isTunnel: Bool,
                isCorporateAddress: Bool, isTailscale: Bool) {
        self.interface = interface
        self.isUp = isUp
        self.isTunnel = isTunnel
        self.isCorporateAddress = isCorporateAddress
        self.isTailscale = isTailscale
    }
}

/// Chooses which tunnel is "the VPN" when several are up at once.
///
/// This has to be deliberate because more than one tunnel is the normal case, not the exception:
/// a corporate client and Tailscale routinely run together, and a Mac can easily show nine utun
/// interfaces. Selection used to be "first match in `ifconfig` order", which is neither
/// deterministic nor related to which tunnel carries traffic — and since Tailscale's utun usually
/// sorts BEFORE a corporate client's, Tailscale won that race whenever an exit node made it look
/// like a VPN. The consequence in VPN Only mode is a leak: the catch-alls are installed to escape
/// the tunnel the app selected, sending the OTHER tunnel's corporate traffic direct.
public enum VPNInterfaceSelector {

    public static func select(candidates: [VPNCandidate],
                              defaultRouteInterface: String?,
                              current: String?,
                              pinnedInterface: String? = nil) -> String? {
        // Tailscale is excluded outright. In mesh mode it is not a VPN at all, and as an exit node
        // it has its own egress route type — it must never become the tunnel whose traffic the app
        // reroutes, because doing so silently changes what a corporate VPN policy applies to.
        let eligible = candidates.filter {
            $0.isUp && $0.isTunnel && $0.isCorporateAddress && !$0.isTailscale
        }
        guard !eligible.isEmpty else { return nil }

        // 0. A user pin CONSTRAINS the choice — it never invents one. If the pinned tunnel is
        //    eligible right now, it wins outright; if it is absent or ineligible, selection
        //    falls through to the automatic rules below (the caller logs the disagreement).
        //    Failing open here is deliberate: a stale pin must degrade to today's automatic
        //    behaviour, not silently disable the app.
        if let pinnedInterface,
           let pinned = eligible.first(where: { $0.interface == pinnedInterface }) {
            return pinned.interface
        }

        // 1. Ground truth. The tunnel carrying the default route is the one actually moving
        //    traffic; no heuristic beats observing it. A change here is a real change worth acting
        //    on, so this deliberately outranks hysteresis.
        if let defaultRouteInterface,
           eligible.contains(where: { $0.interface == defaultRouteInterface }) {
            return defaultRouteInterface
        }

        // 2. Hysteresis. With the default route on neither tunnel (split tunnel — the common case
        //    for GlobalProtect), several candidates stay equally valid indefinitely. Keeping the
        //    existing choice is what stops the selection oscillating, and an oscillating selection
        //    is not cosmetic: every flip is read as an interface change and re-issues the entire
        //    route set, which is the feedback loop that destabilises the tunnel.
        if let current, eligible.contains(where: { $0.interface == current }) {
            return current
        }

        // 3. Deterministic tie-break, so two machines in the same state make the same choice and a
        //    restart does not silently pick differently.
        return eligible.map(\.interface).min(by: interfaceOrdersBefore)
    }

    /// Orders interfaces by NUMERIC suffix, not lexically — "utun10" must sort after "utun9",
    /// which plain string comparison gets backwards.
    static func interfaceOrdersBefore(_ a: String, _ b: String) -> Bool {
        let sa = numericSuffix(a), sb = numericSuffix(b)
        if let sa, let sb, sa != sb { return sa < sb }
        let pa = a.prefix(while: { !$0.isNumber }), pb = b.prefix(while: { !$0.isNumber })
        if pa != pb { return pa < pb }
        return a < b
    }

    static func numericSuffix(_ s: String) -> Int? {
        let digits = s.drop(while: { !$0.isNumber })
        return digits.isEmpty ? nil : Int(digits)
    }

    /// The interface the default route exits through, from `route -n get default` output.
    /// Pure so it can be tested without a routing table.
    public static func parseDefaultRouteInterface(_ routeOutput: String) -> String? {
        for line in routeOutput.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("interface:") {
                let v = t.dropFirst("interface:".count).trimmingCharacters(in: .whitespaces)
                return v.isEmpty ? nil : v
            }
        }
        return nil
    }
}

// MARK: - Process deadline (pure, testable seam)

/// Bounded wait around `Foundation.Process`. Lives in this file so the helper
/// binary (`make build-helper` compiles this source) and the test target share
/// one implementation (same reason as `HelperAuthPolicy` / `RouteCIDR`).
///
/// The app already bounds every subprocess via `DNSResolver.runProcessSyncSafe`.
/// The privileged helper's DNS flush still used unbounded `waitUntilExit()`.
enum ProcessDeadline {
    /// Long enough for `dscacheutil -flushcache` / `killall -HUP mDNSResponder`
    /// on a healthy box; short enough that two sequential flushes stay well
    /// under the app's 30s hosts-update XPC deadline.
    static let defaultSeconds: TimeInterval = 3

    /// How `run` finished. Distinguishes a timely exit (with status) from a
    /// start failure or a kill, so the helper can log nonzero exits.
    enum Outcome: Equatable {
        case failedToStart
        case timedOut
        case exited(Int32)
    }

    /// Launch `process` and wait up to `seconds`. Deadlines use `DispatchTime`
    /// (monotonic) so a wall-clock step backward cannot stretch the wait.
    @discardableResult
    static func run(_ process: Process, seconds: TimeInterval = defaultSeconds) -> Outcome {
        do {
            try process.run()
        } catch {
            return .failedToStart
        }
        // Same 10ms poll as `DNSResolver.runProcessSyncSafe`: a nested GCD
        // semaphore on the helper's XPC thread has deadlocked this process
        // runner before; a deadline loop does not.
        waitUntilNotRunning(process, seconds: seconds)
        if process.isRunning {
            process.terminate()
            waitUntilNotRunning(process, seconds: 1)
            if process.isRunning {
                // SIGTERM is ignorable. A wedged dscacheutil that ignored it
                // would recreate the original hang on waitUntilExit.
                kill(process.processIdentifier, SIGKILL)
                waitUntilNotRunning(process, seconds: 0.5)
            }
            return .timedOut
        }
        return .exited(process.terminationStatus)
    }

    @discardableResult
    static func run(path: String, arguments: [String] = [], seconds: TimeInterval = defaultSeconds) -> Outcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return run(process, seconds: seconds)
    }

    /// Poll `isRunning` until the child exits or `seconds` of monotonic
    /// time elapse. Never uses `Date()`, which can move backward.
    private static func waitUntilNotRunning(_ process: Process, seconds: TimeInterval) {
        let ns = max(0, seconds) * 1_000_000_000
        let deadline = DispatchTime.now() + .nanoseconds(Int(ns.rounded()))
        while process.isRunning && DispatchTime.now() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
    }
}
