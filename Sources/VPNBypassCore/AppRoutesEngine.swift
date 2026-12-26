// AppRoutesEngine.swift
// Per-app routing by the Routes method: learns the servers the listed apps connect to from their
// sockets and routes each one around the VPN with a guarded host route through the helper.
// Design: docs/design/PER-APP-ROUTES-METHOD.md, sections B, C and E (L1, L2, L4, L5, L10 bind).
//
// A per-app route is an ordinary `ActiveRoute` whose source is "app:" and the rule's UUID
// (`AppRouteSource`), through the local gateway. Every apply path leaves it alone
// (`RouteManager.isLearnedRoute`); quit and Remove All Routes take it with the rest.
//
// What keeps it from leaking beyond the listed apps:
// - only the sockets of processes whose first matcher is Direct, never a declined team or our own;
// - the guard: public addresses only, never a gateway, a DNS server, a VPN Only range, a Custom
//   rule's non-Direct address or an address routed into a tunnel (`AppRoutesGuard`), checked here
//   and again in the helper, which also refuses any other program's host route;
// - an address already routed for anything else is never touched;
// - the learn limiter and an engine-wide cap;
// - expiry 10 minutes after the last use by a listed app with no open connection, 60 minutes at most;
// - teardown at once on switch off, method change, VPN down, gateway change, kill switch, VPN Only,
//   Pause and Remove All Routes. Every change of that kind bumps `engineEpoch`, and an add that
//   was in flight across one is taken out again as soon as it answers.
//
// Bookkeeping runs on the main actor; the libproc scans run off it and return value types.

import AppKit
import Combine
import Foundation
import VPNBypassPolicy

@MainActor
final class AppRoutesEngine: ObservableObject {
    static let scanInterval: TimeInterval = 5
    static let socketInterval: TimeInterval = 1
    static let maintenanceInterval: TimeInterval = 60
    /// No listed-app socket for this long and no established TCP connection from anyone: it goes.
    static let idleTTL: TimeInterval = 600
    /// No listed app used it for this long: it goes, whatever else is connected.
    static let unownedCap: TimeInterval = 3600
    static let directFailWindow: TimeInterval = 20
    static let directFailMinTicks = 3
    static let backoff: TimeInterval = 1800
    /// Live per-app routes, all rules together.
    static let maxRoutes = 1024
    /// The helper's limit per call.
    static let maxPerCall = 64
    static let ledgerSaveDelay: TimeInterval = 2
    static let teardownRetryDelay: TimeInterval = 5
    /// Refused addresses remembered per reason, for the counts.
    static let maxRefusedRemembered = 4096

    @Published private(set) var state: AppRoutesState = .off
    @Published private(set) var status = AppRoutesStatus(state: AppRoutesState.off.code, addresses: 0, runningApps: 0)

    private unowned let manager: RouteManager
    private let ledgerURL: URL
    /// The privileged helper's guarded calls; a fake in tests.
    var helper: AppRoutesHelper
    /// Rule id (an Apps list entry's or a process rule's UUID) -> address -> last use by that rule.
    private(set) var ledger: WildcardLedger

    // MARK: Seams (tests hand in their own)

    /// Every process but ours.
    var scan: () async -> [AppSocketSweep.ProcessRow]
    /// The connections of these process identities, classified against the physical interface's
    /// addresses. The sweep rechecks every identity before and after reading descriptors.
    var sockets: ([AppSocketSweep.ProcessRow], Set<UInt32>) async -> (rows: [AppSocketSweep.Connection], unreadable: Set<pid_t>)
    var physicalAddresses: (String?) async -> Set<UInt32>
    var identity: (String) async -> AppProcessIdentities.Identity
    /// Addresses with an ESTABLISHED TCP connection from anyone (netstat); nil when it failed.
    var openPeers: () async -> Set<String>?
    var kernelTable: () -> [RouteKernel.KernelRoute]? = RouteKernel.currentTable
    var now: () -> Date = Date.init
    var resolvers: () async -> [ScutilDNS.Resolver]
    var policyInput: () async -> FlowPolicyCompiler.Input
    var ownUID: uid_t = getuid()
    /// An apply waits for the reconnect to settle (design L5).
    var reconnectPending: () -> Bool
    /// Off in tests: the passes (and retries) are driven by hand.
    var timersEnabled = true

    // MARK: State

    /// True from launch, and from every Remove All Routes, until the next apply commits.
    private(set) var suspended = true
    /// Bumped on every teardown, every move away from `active`, a gateway change, a rule dropped
    /// and a new guard (design L2). An add captures it before its await.
    private(set) var engineEpoch: UInt64 = 0
    /// The ledger of the previous run was adopted or cleaned up (once, at the first apply).
    private(set) var launchLedgerHandled = false
    /// The policy of the last pass.
    private(set) var policy: FlowPolicy?
    private(set) var safetyGuard = WildcardSafetyGuard()
    private var physicalAddrs: Set<UInt32> = []
    private var limiter = WildcardLearnLimiter()

    struct Match: Equatable {
        var ruleID: String
        var uid: uid_t
        var start: UInt64 = 0
        var path: String = ""
    }
    /// The running processes whose first matcher is Direct, by pid.
    private(set) var matched: [pid_t: Match] = [:]
    private var socketUnreadablePIDs: Set<pid_t> = []

    private struct Watch {
        var installedAt: Date
        var synSentTicks = 0
        var established = false
    }
    /// Addresses in their first `directFailWindow` after install.
    private var directWatch: [String: Watch] = [:]
    private var backoffUntil: [String: Date] = [:]
    private var firstSeen: [String: Date] = [:]
    private var refusedIPs: [String: Set<String>] = [:]
    private var lastLearnedAt: Date?

    private struct SocketCounts: Equatable {
        var ipv6 = 0
        var unaddressed = 0
        var viaVPN = 0
        /// Every connection seen, whatever its kind; with `proxied`, for diagnostics only.
        var connections = 0
        var proxied = 0
    }
    private var socketCounts: [String: SocketCounts] = [:]

    private var scanTimer: Timer?
    private var socketTimer: Timer?
    private var maintenanceTimer: Timer?
    private var ledgerSaveTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var syncTask: Task<Void, Never>?
    private var syncAgain = false
    private var scanning = false
    private var ticking = false
    private var maintaining = false
    private var ledgerDirty = false
    private var subscriptions: Set<AnyCancellable> = []
    private var started = false

    init(manager: RouteManager, ledgerURL: URL, helper: AppRoutesHelper) {
        self.manager = manager
        self.ledgerURL = ledgerURL
        self.helper = helper
        ledger = WildcardLedger.load(from: ledgerURL)
        let scanner = ProcessScanner()
        scan = { await Task.detached(priority: .utility) { scanner.scan() }.value }
        sockets = { pids, addrs in
            await Task.detached(priority: .utility) { AppSocketSweep.connections(of: pids, physicalAddrs: addrs) }.value
        }
        physicalAddresses = { iface in
            await Task.detached(priority: .utility) { AppSocketSweep.physicalAddresses(interface: iface) }.value
        }
        identity = { path in await AppProcessIdentities.shared.identity(path: path) }
        openPeers = { [unowned manager] in
            guard let netstat = await manager.runProcessAsync("/usr/sbin/netstat", arguments: ["-an", "-p", "tcp"], timeout: 5),
                  netstat.exitCode == 0 else { return nil }
            return OpenTCPPeers.parse(netstat.output)
        }
        resolvers = { [unowned manager] in
            ScutilDNS.parse(await manager.runProcessAsync("/usr/sbin/scutil", arguments: ["--dns"], timeout: 3)?.output ?? "")
        }
        policyInput = { [unowned manager] in await manager.flowPolicyInput() }
        reconnectPending = { [unowned manager] in manager.pendingReconnectApply != nil }
    }

    // MARK: - Triggers

    /// At launch, after the config is loaded: follows the switch and every input of the policy.
    func start(observing rm: RouteManager) {
        guard !started else { return }
        started = true
        let changes: [AnyPublisher<Void, Never>] = [
            rm.$config.map { _ in () }.eraseToAnyPublisher(),
            rm.$pauseState.map { _ in () }.eraseToAnyPublisher(),
            rm.$vpnKillSwitch.map { _ in () }.eraseToAnyPublisher(),
            rm.$localGateway.map { _ in () }.eraseToAnyPublisher(),
            rm.$vpnInterface.map { _ in () }.eraseToAnyPublisher(),
            rm.$isVPNConnected.map { _ in () }.eraseToAnyPublisher(),
            // The reconnect settle gate (design L5).
            rm.$pendingReconnectApply.map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(changes)
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { [weak self] in self?.requestSync() }
            .store(in: &subscriptions)
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            center.publisher(for: name)
                .sink { [weak self] _ in
                    Task { @MainActor in self?.scanSoon() }
                }
                .store(in: &subscriptions)
        }
        requestSync()
    }

    /// Runs `sync()` soon, once for a burst of calls. Passes never overlap.
    func requestSync() {
        guard syncTask == nil else {
            syncAgain = true
            return
        }
        syncTask = Task { [weak self] in
            guard let self else { return }
            repeat {
                self.syncAgain = false
                await self.sync()
            } while self.syncAgain && !self.manager.isShuttingDown
            self.syncTask = nil
        }
    }

    /// An apply committed: the routes are live again.
    func routesApplied() {
        // Paused, nothing applies; a commit that raced the pause must not start learning.
        guard !manager.isPaused else { return }
        suspended = false
        requestSync()
    }

    /// Remove All Routes, Pause, a mode or profile switch or quit took the routes (the `app:`
    /// entries with them): wait for the next apply.
    func routesCleared() async {
        suspended = true
        leaveActive()
        if launchLedgerHandled { forgetLedgerEntriesNotHeld(saveNow: true) }
        requestSync()
    }

    /// Remove All Routes, Pause, a mode or profile switch or quit: every route this method holds
    /// leaves through the guarded delete before `removeAllRoutes` clears the books, which never
    /// sends an `app:` route to the generic batch. A failed removal keeps its entry and is retried.
    func suspendForRemoveAll() {
        // Synchronous, so removeAllRoutes calls it before its first await. Until the next apply
        // nothing is learned, and an add in flight comes back stale and is taken out.
        suspended = true
        leaveActive()
    }

    /// The guarded release itself (see above).
    func releaseForRemoveAll() async {
        await teardown()
    }

    /// Every address the ledger holds, for the startup sweep to leave to the launch cleanup.
    func ledgerAllDestinations() -> Set<String> {
        Set(ledger.seen.values.flatMap { $0.keys })
    }

    /// The helper restarted or updated itself: read what it supports again and sync.
    func helperRestarted() {
        requestSync()
    }

    /// The ledger addresses the startup sweep keeps: those of a Direct matcher, seen within the
    /// unowned cap. Empty unless the Routes method is on.
    func ledgerDestinations(config: Config) -> [String] {
        guard config.flowEngine.wantsRoutes else { return [] }
        let input = FlowPolicyCompiler.Input(config: config, paused: false, killSwitchActive: false,
                                             physicalInterface: nil, tunnelOwnerTeams: [])
        let direct = Set(Self.reachableDirectMatchers(FlowPolicyCompiler.compile(input, generation: 0)).map(\.ruleID))
        let now = now()
        var result = Set<String>()
        for (rule, ips) in ledger.seen where direct.contains(rule) {
            for (ip, seen) in ips where now.timeIntervalSince(seen) <= Self.unownedCap { result.insert(ip) }
        }
        return result.sorted()
    }

    /// The learned routes, for `vpnb engine.routes`.
    func entries() -> [AppRouteEntry] {
        manager.activeRoutes.compactMap { route -> AppRouteEntry? in
            guard let rule = AppRouteSource.ruleID(of: route.source) else { return nil }
            let last = ledger.seen[rule]?[route.destination] ?? route.timestamp
            // An open peer can keep this route past the idle threshold. This synchronous listing
            // cannot establish whether that exception applies, so omit the conditional expiry.
            return AppRouteEntry(address: route.destination, ruleId: rule, gateway: route.gateway,
                                 firstSeen: firstSeen[Self.key(rule, route.destination)] ?? route.timestamp,
                                 lastSeen: last)
        }.sorted { ($0.address, $0.ruleId) < ($1.address, $1.ruleId) }
    }

    /// Addresses routed around the VPN for one Apps list entry or process rule.
    func routedCount(ruleID: String) -> Int {
        let source = AppRouteSource.source(for: ruleID)
        return Set(manager.activeRoutes.filter { $0.source == source }.map(\.destination)).count
    }

    /// Whether a process rule or Apps list entry has a matched process running now.
    func isRunning(ruleID: String) -> Bool { matched.values.contains { $0.ruleID == ruleID } }

    // MARK: - Passes for tests

    func syncForTests() async { await sync() }
    func scanForTests() async { await scanProcesses() }
    func tickForTests() async { await socketTick() }
    func maintenanceForTests() async { await maintenance() }
    func saveLedgerForTests() { saveLedger() }
    var heldForTests: [RouteManager.ActiveRoute] { heldRoutes() }
    /// A route the last run recorded, with the launch cleanup not run yet.
    func recordLastRunForTests(_ ip: String, rule: String, at date: Date) {
        ledger.record(ip, suffix: rule, at: date)
        launchLedgerHandled = false
    }
    func restoreLaunchLedgerForTests(handled: Bool, forgetting ips: [(ip: String, rule: String)]) {
        for entry in ips { ledger.remove(entry.ip, suffix: entry.rule) }
        launchLedgerHandled = handled
    }

    // MARK: - The state machine (design E.2)

    private func sync() async {
        guard !manager.isShuttingDown else { return }
        let config = manager.config
        guard config.flowEngine.wantsRoutes else {
            await stand(.off)
            return
        }
        guard helper.isReadyForAppRoutes, helper.supportsAppRoutes else {
            // Nothing can be added or removed without it. What is held stays tracked, so quit and
            // the next pass still take it out; there is never a fallback to addRoutesBatch.
            leaveActive()
            setState(.waitingForHelper)
            publishStatus()
            return
        }
        let input = await policyInput()
        guard !manager.isShuttingDown else { return }
        // Turned off while the input was read: off now, not on the next change.
        guard manager.config.flowEngine.wantsRoutes else { return await stand(.off) }
        let compiled = FlowPolicyCompiler.compile(input, generation: 0)
        if let previous = policy, Self.effectivePolicyChanged(previous, compiled) {
            // A policy refresh must invalidate both completed matches and scans already waiting
            // on libproc or signature reads. Identical refreshes retain the cache.
            engineEpoch &+= 1
            matched = [:]
            socketUnreadablePIDs = []
            socketCounts = [:]
            updateSocketTimer()
        }
        policy = compiled

        if input.paused { return await stand(.paused(.pause)) }
        if input.killSwitchActive { return await stand(.paused(.killSwitch)) }
        if input.mode == .vpnOnly { return await stand(.paused(.vpnOnly)) }
        if !manager.isVPNConnected { return await stand(.waitingForVPN) }
        guard let gateway = manager.localGateway, !gateway.isEmpty else { return await stand(.noNetwork) }
        if suspended || reconnectPending() { return await stand(.waitingForRoutes) }

        // The router changed: what is held points at the old one. Take it out through the old
        // gateway (ESRCH counts as removed) and learn again through the new one.
        if heldRoutes().contains(where: { $0.gateway != gateway }) {
            manager.log(.info, "Per-app routing (Routes): the local gateway changed, so its routes are taken out and learned again")
            await teardown()
        }

        // Only the Direct rules some process can still match first: one an earlier rule covers
        // entirely routes nothing.
        let direct = Self.reachableDirectMatchers(compiled)
        guard !direct.isEmpty else {
            await stand(.noApps(Self.noAppsCause(config: config, mode: input.mode)))
            return
        }

        // Rules that are no longer Direct (an app removed or turned off, a Custom change, another
        // profile), or that an earlier rule now wins for every process: their routes go now.
        let directIDs = Set(direct.map(\.ruleID))
        let dropped = heldRoutes().filter { !directIDs.contains(AppRouteSource.ruleID(of: $0.source) ?? "") }
        if !dropped.isEmpty {
            engineEpoch &+= 1
            if !(await removeEntries(dropped)).isEmpty { scheduleRetry() }
        }
        // A route whose removal failed is still in the kernel: its ledger entry stays with it, so
        // a crash before the retry still finds it at the next launch.
        let stillHeldRules = Set(heldRoutes().compactMap { AppRouteSource.ruleID(of: $0.source) })
        let keptRules = directIDs.union(stillHeldRules).union(launchLedgerHandled ? [] : Set(ledger.seen.keys))
        // A row an add still waiting for the helper wrote ahead stays with its rule's: the route
        // may land, and `install` or the maintenance forgets the row once it is not needed.
        for (rule, ips) in ledger.seen where !keptRules.contains(rule) {
            for ip in ips.keys where manager.pendingAppKernelAdds[ip] == nil {
                ledger.remove(ip, suffix: rule)
                ledgerDirty = true
            }
        }
        limiter.keep(only: Set(directIDs.map { AppRouteSource.source(for: $0) }))
        matched = matched.filter { directIDs.contains($0.value.ruleID) }

        // The guard, rebuilt on each pass: an address it now refuses goes now.
        let resolvers = await resolvers()
        physicalAddrs = await physicalAddresses(input.physicalInterface)
        guard !manager.isShuttingDown else { return }
        let rebuilt = AppRoutesGuard.safetyGuard(config: manager.config, localGateway: manager.localGateway,
                                                 vpnGateway: manager.vpnGateway,
                                                 otherGateways: manager.protectedVPNGateways, detectedDNS: manager.detectedDNSServerDisplay,
                                                 resolvers: resolvers,
                                                 activeRoutes: manager.activeRoutes + manager.ruleBlocks + manager.blockedRoutes)
        if rebuilt != safetyGuard {
            safetyGuard = rebuilt
            engineEpoch &+= 1
        }
        let refused = heldRoutes().filter { safetyGuard.refusal(for: $0.destination) != nil }
        if !refused.isEmpty {
            manager.log(.info, "Per-app routing (Routes): \(Set(refused.map(\.destination)).count) route(s) taken out, the guard refuses them now")
            if !(await removeEntries(refused)).isEmpty { scheduleRetry() }
        }
        // A direct-path failure whose removal failed: tried again here, on the retry's pass.
        let now = now()
        let backedOff = heldRoutes().filter { backoffUntil[$0.destination].map { $0 > now } ?? false }
        if !backedOff.isEmpty, !(await removeEntries(backedOff)).isEmpty { scheduleRetry() }

        await handleLaunchLedgerIfNeeded(wanted: directIDs, gateway: gateway)

        // A pass that waited may find another state now; the next pass decides.
        guard mayStayActive(gateway: gateway) else {
            requestSync()
            return
        }
        setState(.active)
        startTimers()
        publishStatus()
        scanSoon()
    }

    /// Any state but `active`: nothing is held (except while the helper is away).
    private func stand(_ next: AppRoutesState) async {
        leaveActive()
        setState(next)
        await teardown()
        // Routes off, rule gone, VPN down: the previous run's leftovers are cleaned up all the same,
        // also before the first apply. Only while waiting for that apply are they kept: with the
        // VPN up and Routes on, the apply's pass may adopt them.
        await handleLaunchLedgerIfNeeded(wanted: [], gateway: nil, evenSuspended: next != .waitingForRoutes)
        publishStatus()
    }

    /// Everything `sync()` checked before its awaits still holds.
    private func mayStayActive(gateway: String) -> Bool {
        !manager.isShuttingDown && manager.config.flowEngine.wantsRoutes
            && helper.isReadyForAppRoutes && helper.supportsAppRoutes
            && manager.localGateway == gateway && manager.isVPNConnected && !manager.isPaused
            && manager.vpnKillSwitch == nil && manager.config.routingMode != .vpnOnly
            && !suspended && !reconnectPending()
    }

    private func setState(_ next: AppRoutesState) {
        if state == .active && next != .active { leaveActive() }
        if state != next {
            manager.log(.info, "Per-app routing (Routes): \(next.code)\(next.reasonCode.map { " (\($0))" } ?? "")")
            state = next
        }
    }

    /// Stops learning: timers off, the running set forgotten, and every add in flight made stale.
    private func leaveActive() {
        engineEpoch &+= 1
        stopTimers()
        matched = [:]
        socketUnreadablePIDs = []
        socketCounts = [:]
        directWatch = [:]
    }

    static func directMatchers(_ policy: FlowPolicy) -> [AppMatcher] {
        policy.matchers.filter { if case .direct = $0.egress { return true }; return false }
    }

    private static func effectivePolicyChanged(_ old: FlowPolicy, _ new: FlowPolicy) -> Bool {
        old.matchers != new.matchers || Set(old.declinedTeams) != Set(new.declinedTeams)
    }

    /// The Direct matchers some process can still match first. One that an earlier matcher covers
    /// entirely (the same pattern of the same kind, or a bundle id under an earlier bundle id) never
    /// wins `AppMatcher.firstMatch`, so a route it holds serves no listed app. A partial overlap (an
    /// executable name beside a bundle id) is per process: the scan finds the winner, and a route
    /// no winner uses expires.
    static func reachableDirectMatchers(_ policy: FlowPolicy) -> [AppMatcher] {
        var earlier: [AppMatcher] = []
        var result: [AppMatcher] = []
        for m in policy.matchers where !m.pattern.isEmpty {
            let covered = earlier.contains { e in
                e.kind == m.kind && (e.pattern == m.pattern || (m.kind == .bundleID && m.pattern.hasPrefix(e.pattern + ".")))
            }
            if !covered, case .direct = m.egress { result.append(m) }
            earlier.append(m)
        }
        return result
    }

    static func noAppsCause(config: Config, mode: FlowPolicyCompiler.Mode) -> AppRoutesState.NoAppsCause {
        if mode == .custom { return .noDirectRule }
        return config.bypassApps.isEmpty ? .emptyList : .allOff
    }

    // MARK: - Teardown and removal

    private func heldRoutes() -> [RouteManager.ActiveRoute] {
        manager.activeRoutes.filter { AppRouteSource.isAppRoute($0.source) }
    }

    /// Takes every per-app route out through the guarded delete. Needs no route-operation lock
    /// (design L2): it touches only `app:` entries, and an address another entry holds stays in the
    /// kernel. A removal that fails keeps its entry and is tried again shortly.
    private func teardown() async {
        engineEpoch &+= 1
        directWatch = [:]
        let held = heldRoutes()
        if !held.isEmpty {
            let failed = await removeEntries(held)
            if !failed.isEmpty { scheduleRetry() }
            manager.log(.info, "Per-app routing (Routes): \(Set(held.map(\.destination)).count - failed.count) route(s) removed"
                        + (failed.isEmpty ? "" : ", \(failed.count) kept until the helper can remove them"))
        }
        // Adds whose answer never came, or whose stray removal failed: taken out with the rest.
        if !(await sweepPendingAppAdds()) { scheduleRetry() }
        if launchLedgerHandled { forgetLedgerEntriesNotHeld(saveNow: true) }
    }

    /// The guarded sweep of `pendingAppKernelAdds` (design L1). True when nothing is left.
    @discardableResult
    private func sweepPendingAppAdds() async -> Bool {
        guard !manager.pendingAppKernelAdds.isEmpty else { return true }
        await manager.sweepPendingAppKernelAdds(engine: self)
        return manager.pendingAppKernelAdds.isEmpty
    }

    /// A retry pass is due (tests read it; with the timers off no pass is started).
    private(set) var retryScheduled = false

    /// Addresses whose guarded delete is waiting for the helper, with how many removals wait.
    private(set) var removing: [String: Int] = [:]

    private func scheduleRetry() {
        retryScheduled = true
        guard timersEnabled, retryTask == nil else { return }
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.teardownRetryDelay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.retryTask = nil
            self.retryScheduled = false
            self.requestSync()
        }
    }

    /// Removes these entries: their kernel route through the guarded delete unless another entry
    /// (listed, wildcard, another app rule) or an in-flight listed add still needs the address,
    /// then the entries themselves. Returns the addresses whose removal failed; their entries stay.
    @discardableResult
    private func removeEntries(_ doomed: [RouteManager.ActiveRoute]) async -> Set<String> {
        guard !doomed.isEmpty else { return [] }
        let doomedIDs = Set(doomed.map(\.id))
        let stillNeeded = Set(manager.activeRoutes.filter { !doomedIDs.contains($0.id) }.map(\.destination))
        // A listed add still waiting for the helper is no owner yet: if it fails without taking
        // the route over, nothing would remove ours. Its entry stays and is tried again once that
        // add has committed (then the entry goes without a delete) or failed (then it is deleted).
        let waiting = manager.pendingKernelAdds.subtracting(stillNeeded)
        var failed = Set(doomed.map(\.destination)).intersection(waiting)
        let deleting = doomed.filter { !stillNeeded.contains($0.destination) && !waiting.contains($0.destination) }
        // While these deletes wait for the helper, no other rule may start sharing one of these
        // addresses (`addCandidates`): its entry would outlive the kernel route.
        for ip in Set(deleting.map(\.destination)) { removing[ip, default: 0] += 1 }
        defer {
            for ip in Set(deleting.map(\.destination)) {
                removing[ip, default: 1] -= 1
                if removing[ip] == 0 { removing[ip] = nil }
            }
        }
        let byGateway = Dictionary(grouping: deleting, by: \.gateway)
        for (gateway, routes) in byGateway.sorted(by: { $0.key < $1.key }) {
            let ips = Array(Set(routes.map(\.destination))).sorted()
            for start in stride(from: 0, to: ips.count, by: Self.maxPerCall) {
                let chunk = Array(ips[start..<min(start + Self.maxPerCall, ips.count)])
                guard let reply = await manager.removeAppRoutesTracked(chunk, gateway: gateway, via: helper) else {
                    failed.formUnion(chunk)
                    continue
                }
                // A teardown takes no route lock (design L2), so a listed or wildcard route may
                // have started relying on one of these kernel routes while the delete was out.
                // Restored per call, so the next call does not hold the repair up (R18).
                manager.restoreAfterAppDelete(Set(reply.removed))
                failed.formUnion(stillOurs(reply.kept, gateway: gateway))
            }
        }
        let gone = doomed.filter { !failed.contains($0.destination) }
        let goneIDs = Set(gone.map(\.id))
        manager.activeRoutes.removeAll { goneIDs.contains($0.id) }
        for route in gone {
            guard let rule = AppRouteSource.ruleID(of: route.source) else { continue }
            ledger.remove(route.destination, suffix: rule)
            firstSeen[Self.key(rule, route.destination)] = nil
        }
        let heldNow = Set(heldRoutes().map(\.destination))
        for route in gone where !heldNow.contains(route.destination) { directWatch[route.destination] = nil }
        if !gone.isEmpty { ledgerDirty = true }
        return failed
    }

    /// Of the addresses the helper kept, those still our host route through `gateway`: the delete
    /// failed. The rest are not ours (any more), so their entries go without a delete; one still
    /// there with our tag through another gateway was changed in place by another program and is
    /// recorded as relinquished first (`noteTakeovers`). Unknown when the table cannot be read:
    /// all of them count as failed and are tried again.
    func stillOurs(_ kept: [String], gateway: String) -> Set<String> {
        guard !kept.isEmpty else { return [] }
        guard let table = kernelTable() else { return Set(kept) }
        let ours = Self.ourHostRoutes(table)
        let failed = Set(kept.filter { ours[$0].map { Self.gatewayString($0) == gateway } ?? false })
        noteTakeovers(kept.filter { !failed.contains($0) }, ours: ours)
        return failed
    }

    /// Records each of `ips` whose route is still there with our tag (through a gateway other
    /// than the one we used) as relinquished, with that gateway, so the startup sweep and a later
    /// add leave it alone. Not when an entry of ours goes through that gateway at the address: then
    /// this app moved it (a listed route's install changes a route in place). An add still out
    /// does not stop it: if a per-app add commits, its row clears the record (`recordRow`). A
    /// listed or wildcard install that moved it and commits later leaves the record: the tag
    /// cannot tell that route from another program's, so it is kept (by the startup sweep) until
    /// it goes, never deleted as an orphan.
    private func noteTakeovers(_ ips: [String], ours: [String: RouteKernel.KernelRoute]) {
        var changed = false
        for ip in Set(ips) {
            guard let kernel = ours[ip] else { continue }
            let moved = Self.relinquishedGateway(kernel)
            guard !manager.activeRoutes.contains(where: { $0.destination == ip && $0.gateway == moved }) else { continue }
            relinquish(ip, gateway: moved)
            changed = true
        }
        if changed {
            ledgerDirty = true
            scheduleLedgerSave()
        }
    }

    /// Our host routes, not blocks, by address.
    static func ourHostRoutes(_ table: [RouteKernel.KernelRoute]) -> [String: RouteKernel.KernelRoute] {
        Dictionary(table.filter { $0.isOurs && $0.isHost && !$0.isOurBlock }.map { ($0.destinationString, $0) },
                   uniquingKeysWith: { first, _ in first })
    }

    /// An address, or `iface:<name>` for an interface route (another program may change ours to
    /// one); nil only when the interface index no longer resolves.
    static func gatewayString(_ route: RouteKernel.KernelRoute) -> String? {
        WildcardEngine.gatewayString(route)
    }

    /// The gateway to record for a relinquished route: an unresolvable one still counts.
    private static func relinquishedGateway(_ route: RouteKernel.KernelRoute) -> String {
        gatewayString(route) ?? "unknown"
    }

    /// Addresses an add installed that nothing may keep: removed at once through the guarded
    /// delete (design L2), unless another entry or an in-flight listed add holds them. One whose
    /// removal is not confirmed is (again) in `pendingAppKernelAdds` for the next sweep: a
    /// teardown's sweep may have cleared it while the add was still out.
    private func removeStrays(_ ips: [String], gateway: String) async {
        let held = Set(manager.activeRoutes.map(\.destination))
        for ip in ips where held.contains(ip) && manager.pendingAppKernelAdds[ip] == gateway {
            manager.pendingAppKernelAdds[ip] = nil
        }
        // A listed add still waiting for the helper is no owner yet: the address stays pending,
        // and the sweep decides once that add has committed or failed.
        let waiting = Set(ips).intersection(manager.pendingKernelAdds).subtracting(held)
        for ip in waiting { manager.pendingAppKernelAdds[ip] = gateway }
        let strays = Array(Set(ips).subtracting(held).subtracting(waiting)).sorted()
        guard !strays.isEmpty else { return }
        var confirmed = 0
        var pending = 0
        for start in stride(from: 0, to: strays.count, by: Self.maxPerCall) {
            let chunk = Array(strays[start..<min(start + Self.maxPerCall, strays.count)])
            guard let reply = await manager.removeAppRoutesTracked(chunk, gateway: gateway, via: helper) else {
                for ip in chunk { manager.pendingAppKernelAdds[ip] = gateway }
                pending += chunk.count
                continue
            }
            manager.restoreAfterAppDelete(Set(reply.removed))
            let failed = stillOurs(reply.kept, gateway: gateway)
            for ip in chunk {
                if failed.contains(ip) {
                    manager.pendingAppKernelAdds[ip] = gateway
                    pending += 1
                } else if manager.pendingAppKernelAdds[ip] == gateway {
                    manager.pendingAppKernelAdds[ip] = nil
                    confirmed += 1
                } else {
                    confirmed += 1
                }
            }
        }
        manager.log(.info, "Per-app routing (Routes): \(confirmed) route(s) added while it stopped were removed"
                    + (pending == 0 ? "" : ", \(pending) pending cleanup"))
    }

    // MARK: - Launch: adopt or clean up the previous run's routes (design C.4)

    /// Once, at the first pass after an apply committed. A ledger address still in the kernel as
    /// our host route through the current gateway, for a rule still Direct, seen within the
    /// unowned cap and allowed by the guard, is tracked again. Any other one is removed through
    /// the guarded delete when nothing else holds it. A ledger entry goes only once its route is
    /// confirmed gone, so a crash or a helper that cannot answer leaves it for the next try:
    /// cleanup waits for a ready helper, and any failure leaves the flag down and retries.
    private func handleLaunchLedgerIfNeeded(wanted: Set<String>, gateway: String?, evenSuspended: Bool = false) async {
        guard !launchLedgerHandled, !suspended || evenSuspended else { return }
        guard !ledger.seen.isEmpty else {
            launchLedgerHandled = true
            return
        }
        // Without the helper nothing can be removed; its restart syncs again.
        guard helper.isReadyForAppRoutes, helper.supportsAppRoutes else { return }
        guard let table = kernelTable() else {
            scheduleRetry()
            return
        }
        let ours = Self.ourHostRoutes(table)
        let now = now()
        var adopted = 0
        // Gateway -> address -> the rules whose ledger entries wait for its removal.
        var cleanup: [String: [String: Set<String>]] = [:]
        for (rule, ips) in ledger.seen {
            let source = AppRouteSource.source(for: rule)
            for (ip, seen) in ips {
                // An add still waiting for the helper wrote this row ahead (`install`): it is that
                // add's to keep or forget, and the kernel may not show its route yet.
                if manager.pendingAppKernelAdds[ip] != nil { continue }
                guard let kernel = ours[ip] else {
                    // Not ours in the kernel: nothing to remove.
                    ledger.remove(ip, suffix: rule)
                    ledgerDirty = true
                    continue
                }
                // Ours by tag through a gateway that no longer resolves (an interface gone): not
                // the route we installed through an address. Left alone, as below.
                guard let kernelGateway = Self.gatewayString(kernel) else {
                    ledger.remove(ip, suffix: rule)
                    relinquish(ip, gateway: Self.relinquishedGateway(kernel))
                    ledgerDirty = true
                    continue
                }
                // Another program changed our route in place (another gateway, our tag kept): it
                // is that program's route now, a VPN client's server pin say. Never deleted here.
                // The gateways we put it in through: confirmed, or an add a crash cut short.
                let ownGateways = [ledger.gateways?[ip], ledger.pendingGateways?[ip]].compactMap { $0 }
                if !ownGateways.isEmpty, !ownGateways.contains(kernelGateway) {
                    ledger.remove(ip, suffix: rule)
                    relinquish(ip, gateway: kernelGateway)
                    ledgerDirty = true
                    continue
                }
                if wanted.contains(rule), kernelGateway == gateway, now.timeIntervalSince(seen) <= Self.unownedCap,
                   safetyGuard.refusal(for: ip) == nil {
                    if !manager.activeRoutes.contains(where: { $0.destination == ip && $0.source == source }) {
                        WildcardLedger.update(&ledger.gateways, ip, to: kernelGateway)
                        WildcardLedger.update(&ledger.pendingGateways, ip, to: nil)
                        manager.activeRoutes.append(RouteManager.ActiveRoute(destination: ip, gateway: kernelGateway,
                                                                             source: source, timestamp: seen))
                        firstSeen[Self.key(rule, ip)] = seen
                        adopted += 1
                    }
                    continue
                }
                cleanup[kernelGateway, default: [:]][ip, default: []].insert(rule)
            }
        }
        if adopted > 0 {
            ledgerDirty = true
            manager.log(.info, "Per-app routing (Routes): \(adopted) route(s) from the last run tracked again")
        }

        var failed = false
        var removed = 0
        for (gw, byIP) in cleanup.sorted(by: { $0.key < $1.key }) {
            let list = byIP.keys.sorted()
            for start in stride(from: 0, to: list.count, by: Self.maxPerCall) {
                let chunk = Array(list[start..<min(start + Self.maxPerCall, list.count)])
                // After the apply commit a listed route (or a route adopted for another rule) at
                // the same address is in activeRoutes: the kernel route is its now, and stays.
                let held = Set(manager.activeRoutes.map(\.destination))
                // An add that started during this cleanup owns its address and its row now.
                let inFlight = Set(chunk.filter { manager.pendingAppKernelAdds[$0] != nil })
                // A listed add still waiting for the helper is no owner yet: the row stays and the
                // cleanup is tried again once that add has committed or failed.
                let waiting = Set(chunk.filter { manager.pendingKernelAdds.contains($0) && !held.contains($0) })
                if !waiting.isEmpty { failed = true }
                var confirmed = Set(chunk.filter { held.contains($0) })
                let free = chunk.filter { !held.contains($0) && !inFlight.contains($0) && !waiting.contains($0) }
                if !free.isEmpty {
                    if let reply = await manager.removeAppRoutesTracked(free, gateway: gw, via: helper) {
                        let stuck = stillOurs(reply.kept, gateway: gw)
                        removed += reply.removed.count
                        manager.restoreAfterAppDelete(Set(reply.removed))
                        confirmed.formUnion(free.filter { !stuck.contains($0) })
                        if !stuck.isEmpty { failed = true }
                    } else {
                        failed = true
                    }
                }
                // Read after the await: an add may have started meanwhile, and its row (written
                // ahead, or this last-run row at its address) must stay.
                for ip in confirmed {
                    for rule in byIP[ip] ?? [] where !rowNeeded(ip, rule: rule) {
                        ledger.remove(ip, suffix: rule)
                        ledgerDirty = true
                    }
                }
            }
        }
        if removed > 0 { manager.log(.info, "Per-app routing (Routes): \(removed) route(s) left by the last run removed") }
        if ledgerDirty { saveLedger() }
        if failed {
            manager.log(.warning, "Per-app routing (Routes): some routes left by the last run could not be removed yet; trying again")
            scheduleRetry()
        } else {
            launchLedgerHandled = true
        }
    }

    /// A ledger row is still needed while an entry holds its address for its rule, or while an
    /// add at its address waits for the helper (`install` wrote the row ahead).
    private func rowNeeded(_ ip: String, rule: String) -> Bool {
        if manager.pendingAppKernelAdds[ip] != nil { return true }
        let source = AppRouteSource.source(for: rule)
        return manager.activeRoutes.contains { $0.destination == ip && $0.source == source }
    }

    private func forgetLedgerEntriesNotHeld(saveNow: Bool) {
        var held: [String: Set<String>] = [:]
        for route in heldRoutes() {
            if let rule = AppRouteSource.ruleID(of: route.source) { held[rule, default: []].insert(route.destination) }
        }
        var changed = false
        for (rule, ips) in ledger.seen {
            // A row an add still in flight wrote ahead stays: the route may land.
            for ip in ips.keys where !(held[rule]?.contains(ip) ?? false) && manager.pendingAppKernelAdds[ip] == nil {
                ledger.remove(ip, suffix: rule)
                changed = true
            }
        }
        if changed { ledgerDirty = true }
        if saveNow && ledgerDirty { saveLedger() }
    }

    // MARK: - Timers

    private func startTimers() {
        guard timersEnabled else { return }
        if scanTimer == nil {
            scanTimer = Timer.scheduledInCommonModes(withTimeInterval: Self.scanInterval, repeats: true) { [weak self] _ in
                Task { @MainActor in await self?.scanProcesses() }
            }
        }
        if maintenanceTimer == nil {
            maintenanceTimer = Timer.scheduledInCommonModes(withTimeInterval: Self.maintenanceInterval, repeats: true) { [weak self] _ in
                Task { @MainActor in await self?.maintenance() }
            }
        }
        updateSocketTimer()
    }

    /// The 1 s socket tick runs only while active with a matched process of ours running.
    private func updateSocketTimer() {
        let wanted = timersEnabled && state == .active && matched.values.contains { $0.uid == ownUID }
        if wanted, socketTimer == nil {
            let timer = Timer(timeInterval: Self.socketInterval, repeats: true) { [weak self] _ in
                Task { @MainActor in await self?.socketTick() }
            }
            timer.tolerance = 0.2
            RunLoop.main.add(timer, forMode: .common)
            socketTimer = timer
        } else if !wanted, let timer = socketTimer {
            timer.invalidate()
            socketTimer = nil
        }
    }

    private func stopTimers() {
        scanTimer?.invalidate()
        scanTimer = nil
        socketTimer?.invalidate()
        socketTimer = nil
        maintenanceTimer?.invalidate()
        maintenanceTimer = nil
    }

    private func scanSoon() {
        guard state == .active else { return }
        Task { [weak self] in await self?.scanProcesses() }
    }

    // MARK: - Process scan (5 s, and on app launch / quit)

    private func scanProcesses() async {
        guard state == .active, !scanning, let policy else { return }
        scanning = true
        defer { scanning = false }
        let epoch = engineEpoch
        let rows = await scan()
        guard epoch == engineEpoch, state == .active else { return }
        var next: [pid_t: Match] = [:]
        var byPath: [String: AppProcessIdentities.Identity] = [:]
        for row in rows {
            let id: AppProcessIdentities.Identity
            if let hit = byPath[row.path] {
                id = hit
            } else {
                id = await identity(row.path)
                byPath[row.path] = id
            }
            guard let rule = Self.match(id, path: row.path, policy: policy) else { continue }
            next[row.pid] = Match(ruleID: rule, uid: row.uid, start: row.start, path: row.path)
        }
        guard epoch == engineEpoch, state == .active else { return }
        matched = next
        socketUnreadablePIDs = socketUnreadablePIDs.intersection(next.keys)
        // The counts of an app whose readable processes quit are not shown as if it still held
        // those connections: the tick that would replace them runs only for our own processes.
        let readRules = Set(next.values.filter { $0.uid == ownUID }.map(\.ruleID))
        socketCounts = socketCounts.filter { readRules.contains($0.key) }
        updateSocketTimer()
        publishStatus()
    }

    /// The rule a process counts for: its first matcher, when that is Direct, and only past the
    /// extension's own declines (our processes, the system's, VPN clients' teams, an unreadable
    /// signature). Design B.2 and L9.
    static func match(_ id: AppProcessIdentities.Identity, path: String, policy: FlowPolicy) -> String? {
        guard !id.unreadable else { return nil }
        let signingID = id.signingID ?? ""
        if FlowDecider.ownIdentifiers.contains(signingID) || FlowDecider.systemIdentifiers.contains(signingID) { return nil }
        guard let m = AppMatcher.firstMatch(policy.matchers, signingIdentifier: signingID, executablePath: { path }),
              case .direct = m.egress else { return nil }
        if let team = id.team, FlowDecider.protectedTeams.contains(team) || policy.declinedTeams.contains(team) { return nil }
        return m.ruleID
    }

    // MARK: - Socket tick (1 s)

    private func socketTick() async {
        guard state == .active, !ticking, let gateway = manager.localGateway else { return }
        let processes = matched.compactMap { pid, match -> AppSocketSweep.ProcessRow? in
            guard match.uid == ownUID else { return nil }
            return AppSocketSweep.ProcessRow(pid: pid, start: match.start, uid: match.uid, path: match.path)
        }.sorted { $0.pid < $1.pid }
        guard !processes.isEmpty else {
            updateSocketTimer()
            return
        }
        ticking = true
        defer { ticking = false }
        let epoch = engineEpoch
        let result = await sockets(processes, physicalAddrs)
        guard epoch == engineEpoch, state == .active, manager.localGateway == gateway else { return }
        let now = now()
        socketUnreadablePIDs = result.unreadable

        let held = heldRoutes()
        var heldByRule: [String: Set<String>] = [:]
        for route in held {
            if let rule = AppRouteSource.ruleID(of: route.source) { heldByRule[rule, default: []].insert(route.destination) }
        }
        var counts: [String: SocketCounts] = [:]
        var candidates: [(ip: String, rule: String)] = []
        var seenCandidates: Set<String> = []
        var synSentThisTick: Set<String> = []
        var used = false
        for c in result.rows {
            guard let match = matched[c.pid],
                  ((c.processStart == 0 && c.processPath.isEmpty)
                   || (c.processStart == match.start && c.processPath == match.path)) else { continue }
            let rule = match.ruleID
            counts[rule, default: .init()].connections += 1
            if c.proxied { counts[rule, default: .init()].proxied += 1 }
            if c.ipv6 { counts[rule, default: .init()].ipv6 += 1; continue }
            if c.unaddressed { counts[rule, default: .init()].unaddressed += 1; continue }
            guard let ip = c.remote else { continue }
            if c.learns && !c.direct { counts[rule, default: .init()].viaVPN += 1 }
            if heldByRule[rule]?.contains(ip) == true {
                ledger.record(ip, suffix: rule, at: now)
                used = true
            }
            if directWatch[ip] != nil, c.direct {
                if c.isSynSent { synSentThisTick.insert(ip) }
                if c.isEstablished { directWatch[ip]?.established = true }
            }
            if c.learns, heldByRule[rule]?.contains(ip) != true, seenCandidates.insert(Self.key(rule, ip)).inserted {
                candidates.append((ip, rule))
            }
        }
        for ip in synSentThisTick { directWatch[ip]?.synSentTicks += 1 }
        if used { ledgerDirty = true }
        socketCounts = counts

        await checkDirectPaths(now: now)
        guard epoch == engineEpoch, state == .active else { return }
        await learn(candidates, gateway: gateway, now: now)
        publishStatus()
    }

    /// The direct-path check (design C.3, L10): once `directFailWindow` has passed since install,
    /// a route whose sockets sat in SYN_SENT on the physical interface for 3 ticks or more and
    /// never got ESTABLISHED there goes, and its address is refused for `backoff`.
    private func checkDirectPaths(now: Date) async {
        var failedIPs: [String] = []
        for (ip, watch) in directWatch where now.timeIntervalSince(watch.installedAt) >= Self.directFailWindow {
            if watch.synSentTicks >= Self.directFailMinTicks && !watch.established { failedIPs.append(ip) }
            directWatch[ip] = nil
        }
        guard !failedIPs.isEmpty else { return }
        let failed = Set(failedIPs)
        for ip in failed { backoffUntil[ip] = now.addingTimeInterval(Self.backoff) }
        manager.log(.warning, "Per-app routing (Routes): the direct path failed for \(failed.count) server(s); they use the VPN again for 30 minutes")
        // A failed removal is tried again by the retry's pass (sync removes a backed-off route).
        if !(await removeEntries(heldRoutes().filter { failed.contains($0.destination) })).isEmpty { scheduleRetry() }
    }

    /// Guards the new remotes and adds the ones that pass, at most `maxPerCall` per tick.
    private func learn(_ candidates: [(ip: String, rule: String)], gateway: String, now: Date) async {
        guard !candidates.isEmpty else { return }
        let nowNS = UInt64(max(0, now.timeIntervalSinceReferenceDate) * 1_000_000_000)
        let held = heldRoutes()
        var heldAddresses = Set(held.map(\.destination))
        // Addresses another listed app holds through this gateway, and every routed address.
        var appHeld = Set(held.filter { $0.gateway == gateway }.map(\.destination))
        var heldKeys = Set(held.map { $0.source + "|" + $0.destination })
        let routed = Set(manager.activeRoutes.map(\.destination))
        var batch: [(ip: String, rule: String)] = []
        var shared = false
        // Read once, when a candidate is a relinquished address; nil inside when unreadable.
        var relinquishedTable: [String: RouteKernel.KernelRoute]??
        for (ip, rule) in candidates {
            if let refusal = safetyGuard.refusal(for: ip) {
                noteRefused(ip, reason: refusal.rawValue)
                continue
            }
            // Another listed app's route to the same address, through this gateway: shared in the
            // books only, so each rule's count and expiry are its own.
            let source = AppRouteSource.source(for: rule)
            if appHeld.contains(ip) {
                // Its last owner's delete is waiting for the helper: try again on a later tick,
                // when the address is either still held or free for a fresh guarded install.
                if removing[ip] != nil { continue }
                if heldKeys.insert(source + "|" + ip).inserted {
                    manager.activeRoutes.append(RouteManager.ActiveRoute(destination: ip, gateway: gateway, source: source, timestamp: now))
                    recordRow(ip, rule: rule, gateway: gateway, at: now)
                    firstSeen[Self.key(rule, ip)] = now
                    shared = true
                }
                continue
            }
            // Routed for anything else (a listed name, a wildcard, a rule into a tunnel) or about
            // to be: never touched.
            if routed.contains(ip) || manager.pendingKernelAdds.contains(ip) || manager.pendingAppKernelAdds[ip] != nil {
                noteRefused(ip, reason: "alreadyRouted")
                continue
            }
            if let until = backoffUntil[ip], until > now {
                noteRefused(ip, reason: "backoff")
                continue
            }
            // A route another program changed in place (`relinquished`) is its route while it is
            // there, whatever gateway it goes through now: an add would find it in place and claim
            // it without installing anything, and turning Routes off would then delete it. Once it
            // has gone, the address is forgotten and a fresh install may go ahead. Unreadable
            // table: not now.
            if ledger.relinquished?[ip] != nil {
                if relinquishedTable == nil { relinquishedTable = .some(kernelTable().map(Self.ourHostRoutes)) }
                guard let ours = relinquishedTable ?? nil, ours[ip] == nil else {
                    noteRefused(ip, reason: "routedOtherwise")
                    continue
                }
                WildcardLedger.update(&ledger.relinquished, ip, to: nil)
                ledgerDirty = true
            }
            guard !batch.contains(where: { $0.ip == ip }) else { continue }
            guard heldAddresses.count < Self.maxRoutes,
                  limiter.admit(ip, suffix: source, nowNS: nowNS) else {
                noteRefused(ip, reason: "limit")
                continue
            }
            heldAddresses.insert(ip)
            appHeld.remove(ip)
            batch.append((ip, rule))
            if batch.count == Self.maxPerCall { break }
        }
        if shared { ledgerDirty = true }
        if ledgerDirty { scheduleLedgerSave() }
        guard !batch.isEmpty else { return }
        await install(batch, gateway: gateway)
    }

    private func noteRefused(_ ip: String, reason: String) {
        var set = refusedIPs[reason, default: []]
        guard !set.contains(ip), set.count < Self.maxRefusedRemembered else { return }
        set.insert(ip)
        refusedIPs[reason] = set
    }

    /// One guarded add (design C.5, L1, L2). Skipped when another route operation runs: the next
    /// tick tries again.
    private func install(_ batch: [(ip: String, rule: String)], gateway: String) async {
        guard manager.acquireRouteOperation() else { return }
        defer { manager.releaseRouteOperation() }
        let epoch = engineEpoch
        let routeEpoch = manager.routeEpoch
        let addGuard = safetyGuard
        let ips = batch.map(\.ip)
        // Written ahead and saved before the add: a crash right after it leaves each route with
        // a row in app-routes.json, which the next launch's cleanup removes through the guarded
        // delete and `engine.off` counts until then. With the usual delayed save a crash could
        // leave a route nothing records (design R10). No add when the save fails.
        // The add's gateway is saved apart from the confirmed one (`pendingGateways`), for every
        // address whose row does not name it yet: a crash before the confirmation's save then
        // leaves a route the launch cleanup still knows as ours.
        let writtenAhead = batch.filter { ledger.seen[$0.rule]?[$0.ip] == nil }
        let newGateway = Array(Set(ips.filter { ledger.gateways?[$0] != gateway }))
        let pendingBefore = ledger.pendingGateways
        for entry in writtenAhead { ledger.record(entry.ip, suffix: entry.rule, at: now()) }
        for ip in newGateway { WildcardLedger.update(&ledger.pendingGateways, ip, to: gateway) }
        installing.formUnion(ips)
        if !writtenAhead.isEmpty || !newGateway.isEmpty {
            ledgerDirty = true
            saveLedger()
            guard !ledgerDirty else {
                for entry in writtenAhead { ledger.remove(entry.ip, suffix: entry.rule) }
                ledger.pendingGateways = pendingBefore
                installing.subtract(ips)
                return
            }
        }
        defer {
            installing.subtract(ips)
            forgetWrittenAhead(writtenAhead)
        }
        guard let reply = await manager.addAppRoutesTracked(ips, gateway: gateway, guard: addGuard, via: helper) else {
            // No answer: the routes may or may not be in. Nothing may keep them.
            await removeStrays(ips, gateway: gateway)
            return
        }
        for (ip, reason) in reply.refused { noteRefused(ip, reason: reason) }
        let stale = epoch != engineEpoch || routeEpoch != manager.routeEpoch || state != .active || suspended
            || manager.isPaused || manager.isShuttingDown || manager.localGateway != gateway
        let wanted = Set(ips)
        let installed = reply.installed.filter { wanted.contains($0) }
        // Taken out at once: an add that crossed a teardown, or one the current guard refuses.
        var strays = stale ? installed : installed.filter { safetyGuard.refusal(for: $0) != nil }
        // An address another entry took meanwhile (a listed apply that found our route in place)
        // is shared in the books, as at learn time.
        if !stale {
            let rules = Dictionary(batch.map { ($0.ip, $0.rule) }, uniquingKeysWith: { first, _ in first })
            let now = now()
            for ip in installed where !strays.contains(ip) {
                guard let rule = rules[ip], directRuleIDs.contains(rule) else {
                    strays.append(ip)
                    continue
                }
                let source = AppRouteSource.source(for: rule)
                if !manager.activeRoutes.contains(where: { $0.destination == ip && $0.source == source }) {
                    manager.activeRoutes.append(RouteManager.ActiveRoute(destination: ip, gateway: gateway, source: source, timestamp: now))
                }
                if manager.pendingAppKernelAdds[ip] == gateway { manager.pendingAppKernelAdds[ip] = nil }
                recordRow(ip, rule: rule, gateway: gateway, at: now)
                firstSeen[Self.key(rule, ip)] = now
                directWatch[ip] = Watch(installedAt: now)
                lastLearnedAt = now
            }
            let added = installed.count - strays.count
            if added > 0 {
                ledgerDirty = true
                scheduleLedgerSave()
                manager.log(.info, "Per-app routing (Routes): \(added) server(s) routed around the VPN")
            }
        }
        if !strays.isEmpty { await removeStrays(strays, gateway: gateway) }
    }

    /// The written-ahead rows of an add whose route did not stay: no entry holds it and no
    /// removal is pending for it. A row whose route may still be in the kernel stays.
    private func forgetWrittenAhead(_ entries: [(ip: String, rule: String)]) {
        var forgot = false
        for entry in entries {
            let source = AppRouteSource.source(for: entry.rule)
            let held = manager.activeRoutes.contains { $0.destination == entry.ip && $0.source == source }
            guard !held, manager.pendingAppKernelAdds[entry.ip] == nil else { continue }
            ledger.remove(entry.ip, suffix: entry.rule)
            forgot = true
        }
        if forgot {
            ledgerDirty = true
            scheduleLedgerSave()
        }
    }

    private var directRuleIDs: Set<String> {
        Set(policy.map(Self.reachableDirectMatchers)?.map(\.ruleID) ?? [])
    }

    // MARK: - Maintenance (60 s)

    private func maintenance() async {
        guard state == .active, !maintaining else { return }
        maintaining = true
        defer { maintaining = false }
        let epoch = engineEpoch
        // The connection list only serves the idle expiry: no netstat with nothing held.
        let peers = heldRoutes().isEmpty ? nil : await openPeers()
        guard epoch == engineEpoch, state == .active else { return }
        let now = now()
        // An add whose answer never came (or whose stray removal failed) stays in the pending
        // set; it is swept here, never while an add is out (both hold the route-operation lock).
        if !manager.pendingAppKernelAdds.isEmpty, manager.acquireRouteOperation() {
            // What is left is tried again on the next maintenance, or by the next teardown.
            await sweepPendingAppAdds()
            manager.releaseRouteOperation()
            guard epoch == engineEpoch, state == .active else { return }
        }
        await checkDirectPaths(now: now)
        guard epoch == engineEpoch, state == .active else { return }
        await expire(at: now, openPeers: peers)
        forgetVanished()
        backoffUntil = backoffUntil.filter { $0.value > now }
        // Rows nothing needs any more: an add whose route did not stay but whose removal was
        // pending when it returned, or a last-run row the launch cleanup left for an add.
        if launchLedgerHandled { forgetLedgerEntriesNotHeld(saveNow: false) }
        if ledgerDirty { saveLedger() }
        publishStatus()
    }

    /// Idle: no listed-app socket for `idleTTL` and no established TCP connection to it from
    /// anyone; without the connection list nothing goes on this count. Unowned: no listed app for
    /// `unownedCap`, whatever else is connected. Design C.3.
    private func expire(at now: Date, openPeers peers: Set<String>?) async {
        var expired = Set(ledger.expired(at: now, maxAge: Self.unownedCap, openPeers: []).map { Self.key($0.suffix, $0.ip) })
        if let peers {
            expired.formUnion(ledger.expired(at: now, maxAge: Self.idleTTL, openPeers: peers).map { Self.key($0.suffix, $0.ip) })
        }
        guard !expired.isEmpty else { return }
        let doomed = heldRoutes().filter { route in
            AppRouteSource.ruleID(of: route.source).map { expired.contains(Self.key($0, route.destination)) } ?? false
        }
        guard !doomed.isEmpty else { return }
        // Not a teardown: it waits for any running apply, as the wildcard expiry does.
        guard manager.acquireRouteOperation() else { return }
        defer { manager.releaseRouteOperation() }
        let failed = await removeEntries(doomed)
        let gone = Set(doomed.map(\.destination)).subtracting(failed).count
        if gone > 0 { manager.log(.info, "Per-app routing (Routes): \(gone) route(s) expired unused") }
    }

    /// An entry whose route left the kernel (the network changed under it) is forgotten without
    /// a delete; the next sighting learns it again through the guarded add. One whose route is
    /// still there with our tag through another gateway was changed in place by another program:
    /// relinquished, as at launch, so the startup sweep and a later add leave it alone.
    private func forgetVanished() {
        let held = heldRoutes()
        guard !held.isEmpty, let table = kernelTable() else { return }
        let ours = Self.ourHostRoutes(table)
        let vanished = held.filter { route in
            guard let kernel = ours[route.destination] else { return true }
            return Self.gatewayString(kernel) != route.gateway
        }
        guard !vanished.isEmpty else { return }
        let ids = Set(vanished.map(\.id))
        manager.activeRoutes.removeAll { ids.contains($0.id) }
        for route in vanished {
            guard let rule = AppRouteSource.ruleID(of: route.source) else { continue }
            ledger.remove(route.destination, suffix: rule)
            firstSeen[Self.key(rule, route.destination)] = nil
        }
        // After the rows go (a row clears the record).
        noteTakeovers(vanished.map(\.destination), ours: ours)
        ledgerDirty = true
        manager.log(.info, "Per-app routing (Routes): \(Set(vanished.map(\.destination)).count) route(s) no longer in the routing table, forgotten")
    }

    // MARK: - Ledger

    private func scheduleLedgerSave() {
        guard ledgerSaveTask == nil else { return }
        ledgerSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.ledgerSaveDelay * 1_000_000_000))
            guard let self else { return }
            self.ledgerSaveTask = nil
            if self.ledgerDirty { self.saveLedger() }
        }
    }

    /// A ledger row for a route that is ours through `gateway` (`WildcardLedger.gateways`): no
    /// add pending through another gateway, and no longer another program's.
    private func recordRow(_ ip: String, rule: String, gateway: String, at date: Date) {
        ledger.record(ip, suffix: rule, at: date)
        WildcardLedger.update(&ledger.gateways, ip, to: gateway)
        WildcardLedger.update(&ledger.pendingGateways, ip, to: nil)
        WildcardLedger.update(&ledger.relinquished, ip, to: nil)
    }

    /// Never evicted by count: an address leaves only once no route of ours by tag is there any
    /// more (`sweepKeeps`), so a live exemption never goes. The map stays no larger than the
    /// tagged host routes in the kernel, plus what one launch cleanup forgets.
    private func relinquish(_ ip: String, gateway: String) {
        WildcardLedger.update(&ledger.relinquished, ip, to: gateway)
    }

    /// The addresses of the adds between their write-ahead save and their return.
    private var installing: Set<String> = []

    /// What the startup sweep must leave: every ledger address (the launch cleanup's to adopt or
    /// remove through the guarded delete), and each relinquished one while a route with our tag is
    /// still there, through whatever gateway: the tag alone does not prove it ours, so a route
    /// another program moved on again (G2 to G3) stays exempt. Only once it has gone is it
    /// forgotten; a new row for the address (our own route again) clears it earlier.
    func sweepKeeps(table: [RouteKernel.KernelRoute]) -> Set<String> {
        var keep = ledgerAllDestinations()
        guard let relinquished = ledger.relinquished else { return keep }
        let ours = Self.ourHostRoutes(table)
        var changed = false
        for (ip, gw) in relinquished {
            if let kernel = ours[ip] {
                keep.insert(ip)
                if let now = Self.gatewayString(kernel), now != gw {
                    WildcardLedger.update(&ledger.relinquished, ip, to: now)
                    changed = true
                }
            } else {
                WildcardLedger.update(&ledger.relinquished, ip, to: nil)
                changed = true
            }
        }
        if changed {
            ledgerDirty = true
            saveLedger()
        }
        return keep
    }

    private func saveLedger() {
        // A gateway goes with the last row of its address.
        let rows = Set(ledger.seen.values.flatMap(\.keys))
        if let gateways = ledger.gateways {
            let kept = gateways.filter { rows.contains($0.key) }
            ledger.gateways = kept.isEmpty ? nil : kept
        }
        // A pending gateway goes once its add is over and nothing may still put the route in:
        // not before the launch cleanup, which needs the last run's.
        if launchLedgerHandled, let pending = ledger.pendingGateways {
            let kept = pending.filter { ip, _ in
                rows.contains(ip) && (installing.contains(ip) || manager.pendingAppKernelAdds[ip] != nil)
            }
            ledger.pendingGateways = kept.isEmpty ? nil : kept
        }
        do {
            try ledger.save(to: ledgerURL)
            ledgerDirty = false
        } catch {
            manager.log(.warning, "Could not save the per-app route ledger: \(error.localizedDescription)")
        }
    }

    // MARK: - Status

    private func publishStatus() {
        let next = buildStatus()
        if next != status { status = next }
    }

    func buildStatus() -> AppRoutesStatus {
        let held = heldRoutes()
        let running = Set(matched.values.map(\.ruleID))
        let foreign = Set(matched.filter { $0.value.uid != ownUID || socketUnreadablePIDs.contains($0.key) }.map(\.value.ruleID))
        var perRule: [String: Int] = [:]
        for route in held {
            if let rule = AppRouteSource.ruleID(of: route.source) { perRule[rule, default: 0] += 1 }
        }
        var processes: [String: Int] = [:]
        for match in matched.values { processes[match.ruleID, default: 0] += 1 }
        let rules = policy.map(Self.directMatchers)?.map { m -> AppRoutesRuleCount in
            let c = socketCounts[m.ruleID]
            let isRunning = running.contains(m.ruleID)
            return AppRoutesRuleCount(ruleId: m.ruleID, running: isRunning, addresses: perRule[m.ruleID] ?? 0,
                                      ipv6: c.map(\.ipv6).flatMap { $0 > 0 ? $0 : nil },
                                      unaddressed: c.map(\.unaddressed).flatMap { $0 > 0 ? $0 : nil },
                                      viaVPN: c.map(\.viaVPN).flatMap { $0 > 0 ? $0 : nil },
                                      unreadable: foreign.contains(m.ruleID) ? true : nil,
                                      processes: isRunning ? processes[m.ruleID] : nil,
                                      connections: isRunning ? (c?.connections ?? 0) : nil,
                                      proxied: c.map(\.proxied).flatMap { $0 > 0 ? $0 : nil })
        }
        let total = socketCounts.values.reduce(into: SocketCounts()) {
            $0.ipv6 += $1.ipv6
            $0.unaddressed += $1.unaddressed
            $0.viaVPN += $1.viaVPN
            $0.connections += $1.connections
            $0.proxied += $1.proxied
        }
        let refused = refusedIPs.mapValues(\.count).filter { $0.value > 0 }
        let now = now()
        let failing = backoffUntil.values.filter { $0 > now }.count
        return AppRoutesStatus(state: state.code, reason: state.reasonCode,
                               addresses: Set(held.map(\.destination)).count,
                               runningApps: running.count,
                               rules: state == .active ? rules : nil,
                               refused: refused.isEmpty ? nil : refused,
                               ipv6: total.ipv6, unaddressed: total.unaddressed, viaVPN: total.viaVPN,
                               unreadable: foreign.count, directFailed: failing,
                               lastLearnedAt: lastLearnedAt,
                               processes: state == .active ? matched.count : nil,
                               connections: state == .active ? total.connections : nil,
                               proxied: state == .active ? total.proxied : nil)
    }

    private static func key(_ rule: String, _ ip: String) -> String { rule + "|" + ip }
}

/// The process scan with its pid -> path cache, off the main actor.
final class ProcessScanner: @unchecked Sendable {
    private let lock = NSLock()
    private var cache: [AppSocketSweep.PathKey: String] = [:]

    func scan() -> [AppSocketSweep.ProcessRow] {
        lock.lock()
        defer { lock.unlock() }
        let result = AppSocketSweep.processes(cache: cache)
        cache = result.cache
        return result.rows
    }
}
