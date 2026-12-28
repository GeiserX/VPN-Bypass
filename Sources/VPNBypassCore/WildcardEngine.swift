// WildcardEngine.swift
// Drives always-on wildcard domains from the app: tells the helper which wildcards to serve,
// drains the routes its forwarder learned into `activeRoutes`, keeps the ledger, and expires
// what has not been looked up for a day. Design: docs/research/wildcards-and-network-extension.md.
//
// The engine runs only while routes are live: it starts after an apply commits and stops when
// Remove All Routes, a mode switch or quit clears them, exactly as the listed domains do. With
// no wildcard it costs nothing: no timer, no forwarder, no resolver file.
//
// A learned route is an ordinary `ActiveRoute` whose source is the wildcard (`*.example.com`).
// That puts it in the startup sweep, in `reconcileMissingRoutes` and in teardown with no extra
// code; the apply paths only have to leave it alone (`RouteManager.isLearnedWildcardRoute`).

import Foundation

@MainActor
final class WildcardEngine {
    static let drainInterval: TimeInterval = 5
    static let maintenanceInterval: TimeInterval = 60

    private unowned let manager: RouteManager
    private let ledgerURL: URL
    private(set) var ledger: WildcardLedger

    /// True from launch, and from every Remove All Routes, until the next apply commits.
    private(set) var suspended = true
    /// What the helper was last asked to serve. Nil when unknown: the next pass sets it again.
    private var sentSpecs: [WildcardSpec]?
    /// The part of `sentSpecs` the helper actually serves: a suffix whose resolver file is
    /// another program's is left out. Reset with `sentSpecs`.
    private var servedSpecs: [WildcardSpec]?
    /// The wildcards configured at the last pass, to tell when one is added. Nil after launch
    /// and after Remove All Routes: the next pass only takes note.
    private var lastConfigured: Set<String>?
    private var sentGuard: WildcardSafetyGuard?
    private var lastSkipped: [String: String] = [:]
    private var warnedShadows: [String: [String]] = [:]
    private var adoptedLedger = false
    private var ledgerDirty = false
    private var lastMaintenance = Date()
    private var timer: Timer?
    private var syncTask: Task<Void, Never>?
    private var syncAgain = false
    private var draining = false
    /// Moves at every Remove All. A tick's drain reply that comes back after one is not adopted
    /// (Remove All took its routes, and the policy may have changed since): its routes are
    /// taken out like those of a drain while suspended.
    private var drainGeneration = 0
    /// Remove Alls still running. No tick drains meanwhile: what the helper learned before the
    /// stop is Remove All's to take out, even once an apply has resumed the engine.
    private var clearing = 0
    /// Addresses waiting to be taken out as strays (`removeStrays`), each with the gateway its
    /// route was learned through, and the task doing it.
    private var pendingStrays: [String: String] = [:]
    /// Stray addresses whose delete is out now.
    private var strayInFlight: Set<String> = []
    /// Stray addresses given up after `strayAttempts` failed deletes, with their gateway: still
    /// installed, as far as the app knows, until the next launch's sweep.
    private var strayExhausted: [String: String] = [:]
    private var strayRemoval: Task<Void, Never>?
    /// The wildcards each stray was learned for (two can share an address and gateway), with
    /// the gateway they were learned through, while it is queued, in flight or given up.
    private var straySuffixes: [String: (gateway: String, suffixes: Set<String>)] = [:]
    /// The wildcards the engine serves now, with their gateways: the helper's acknowledged list
    /// from the last pass while the engine was running, empty while it is suspended. A stray
    /// that this list would learn the same way (same wildcard, same gateway) is a successor's
    /// route, or one it would install itself on the next lookup: it is adopted, never deleted.
    private var plannedSpecs: [WildcardSpec] = []
    /// The guard planned with them: an adopted route must still pass it.
    private var plannedGuard = WildcardSafetyGuard()
    /// A pass has set the plan since the engine last suspended. A resumed engine without one
    /// decides no stray: what its plan would learn is not known yet.
    private var planReady = false
    /// Stray selections made, for tests.
    private(set) var strayPassesForTests = 0
    /// Failed deletes per stray address: retried up to `strayAttempts` times in all.
    private var strayFailures: [String: Int] = [:]
    static let strayAttempts = 3
    /// The tick running now, and whether its drain reply is still out, so the quit can wait
    /// for that reply (and only for it: the rest of a tick may delete for minutes).
    private var tickTask: Task<Void, Never>?
    private var tickDrainOut = false
    /// The kernel table adoption reads; tests hand in their own.
    var kernelTable: () -> [RouteKernel.KernelRoute]? = RouteKernel.currentTable

    init(manager: RouteManager, ledgerURL: URL) {
        self.manager = manager
        self.ledgerURL = ledgerURL
        ledger = WildcardLedger.load(from: ledgerURL)
    }

    var isServing: Bool { !(servedSpecs ?? []).isEmpty }
    var dnsFacts: WildcardDNSFacts {
        let selection = WildcardPlanner.selection(manager.config)
        let configured = selection.items
        // A wildcard the selection leaves out is still configured (its skip reason counts too).
        return WildcardDNSFacts(configured: Set(configured.map(\.suffix)).union(selection.leftOut.keys).count,
                                served: served.count,
                                skipped: Self.currentSkipped(lastSkipped, configured: configured, leftOut: selection.leftOut),
                                usesLocalServer: served.contains(where: { $0.localUpstream }))
    }

    /// The skip reasons of the wildcards still configured. `lastSkipped` keeps a removed one until
    /// the next plan (it also holds the warnings back), and Diagnostics must not count it.
    /// A wildcard the selection leaves out (too many names under it go to earlier rules) is still
    /// configured, so its reason counts too.
    static func currentSkipped(_ skipped: [String: String], configured: [WildcardPlanner.Configured],
                               leftOut: [String: String] = [:]) -> [String: String] {
        // The selection's own reasons are current; they win over the last plan's, which may be
        // missing (no wildcard left to plan) or stale.
        let suffixes = Set(configured.map(\.suffix)).union(leftOut.keys)
        return skipped.filter { suffixes.contains($0.key) }.merging(leftOut) { _, current in current }
    }
    /// The wildcards the helper's forwarder serves now, and the guard it was sent, so `vpnb why`
    /// can ask of a name what the forwarder asks.
    var served: [WildcardSpec] { servedSpecs ?? [] }
    var safetyGuard: WildcardSafetyGuard { sentGuard ?? WildcardSafetyGuard() }

    // MARK: - Triggers

    /// Run a pass soon. Passes never overlap: one asked for while another runs follows it.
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

    /// An apply committed: routes are live again.
    func routesApplied() {
        // Paused, nothing applies; a commit that raced the pause must not start learning.
        guard !manager.isPaused else { return }
        if suspended {
            suspended = false
            adoptedLedger = false
        }
        requestSync()
    }

    /// Remove All began. Before its first await, so before it takes its list of routes to
    /// delete: a tick's drain reply from now on is not adopted (it would join the model after
    /// that list, and Remove All would forget it while the route stayed), and no tick drains
    /// until it ends; `routesCleared` takes those records out.
    func beginRemoveAll() {
        suspended = true
        plannedSpecs = []
        planReady = false
        drainGeneration &+= 1
        clearing += 1
        stopTimer()
    }

    /// Remove All ended (`beginRemoveAll`).
    func endRemoveAll() {
        clearing -= 1
    }

    /// Addresses the helper learned that are still waiting for their delete or whose delete is
    /// out now, for the report of a Remove All.
    var pendingStrayCount: Int { Set(pendingStrays.keys).union(strayInFlight).count }
    /// Addresses whose stray delete was given up: left for the next launch. One that an owner
    /// has taken over since is that owner's now, and is forgotten here.
    var exhaustedStrayCount: Int {
        guard !strayExhausted.isEmpty else { return 0 }
        let owners = committedStrayOwners()
        for ip in strayExhausted.keys where owners.contains(ip) { strayExhausted[ip] = nil }
        return strayExhausted.count
    }

    /// Remove All Routes ran (the button, a mode switch, VPN Only losing its VPN, quit). Its
    /// learned routes went with the rest; stop the forwarder and forget the ledger, as the
    /// listed domains forget theirs.
    func routesCleared() async {
        suspended = true
        plannedSpecs = []
        planReady = false
        drainGeneration &+= 1
        clearing += 1
        defer { clearing -= 1 }
        lastConfigured = nil
        stopTimer()
        if !ledger.seen.isEmpty {
            ledger = WildcardLedger()
            saveLedger()
        }
        guard HelperManager.shared.isHelperInstalled else { return }
        // A lookup that finished just before the stop may have added a route the app has not
        // drained yet, so the stop is followed by a drain whatever its outcome (its reply lost,
        // or nothing believed served): the helper's undrained routes are in the kernel either
        // way. Their routes are taken out as strays, never adopted directly, even when an apply
        // resumed the engine while the drain was out; a stray the resumed engine's plan would
        // learn the same way is its own (it may be the successor's, whose record this drain
        // took), and `takeStrays` adopts it instead of deleting it. The drain also renews the forwarder's lease, so one it finds
        // still running (the stop failed, or the app had lost track of it) is stopped once more
        // and drained again, rather than left serving routes no drain would collect. Not at
        // quit: a second round could double the wait on a slow helper, and the lease stops it.
        // At quit with nothing believed served, no drain either: the wait would only delay the
        // quit, and the next launch's startup sweep takes out what the helper learned.
        if manager.isShuttingDown && sentSpecs == [] { return }
        for attempt in 0..<(manager.isShuttingDown ? 1 : 2) {
            if attempt > 0 || sentSpecs != [] {
                let result = await HelperManager.shared.setWildcards([], guard: WildcardSafetyGuard())
                sentSpecs = result.ok ? [] : nil
                servedSpecs = sentSpecs
                if !suspended {
                    // An apply resumed the engine during the stop, and its pass may have kept the
                    // old list as already sent: the helper has stopped, so send the list again.
                    sentSpecs = nil
                    servedSpecs = nil
                    requestSync()
                }
            }
            guard let drained = await HelperManager.shared.drainWildcardRoutes() else { return }
            removeStrays(drained.routes)
            // An apply that resumed the engine meanwhile owns the forwarder now.
            guard drained.running, suspended, !manager.isShuttingDown else { return }
        }
        manager.log(.warning, "Wildcards: the helper's DNS forwarder did not stop; it stops by itself within about two minutes")
    }

    /// A new helper started (an update landed) without the old one's wildcard list, and the old
    /// one removed its resolver files when it stopped: send the list again now, not at the next
    /// drain. Also the first pass after an update from a helper that had no wildcards.
    func helperRestarted() {
        sentSpecs = nil
        servedSpecs = nil
        requestSync()
    }

    /// Ledger addresses the startup sweep must keep: a previous run learned them for a
    /// wildcard that is still configured.
    func ledgerDestinations(config: Config) -> Set<String> {
        ledger.addresses(for: Set(WildcardPlanner.configuredSuffixes(config)))
    }

    // MARK: - One pass

    /// One pass, awaited, for tests.
    func syncForTests() async { await sync() }

    /// Resumes the engine with `planned` as its plan, without a pass, for tests.
    /// Nil: resumed, with no pass yet to set the plan.
    func resumeForTests(planned: [WildcardSpec]?, guard g: WildcardSafetyGuard = WildcardSafetyGuard()) {
        suspended = false
        plannedSpecs = planned ?? []
        plannedGuard = g
        planReady = planned != nil
    }

    private func sync() async {
        guard !manager.isShuttingDown else { return }
        // A pass that began before a Remove All plans for the policy before it: not recorded.
        let generation = drainGeneration
        // The policy may have changed (that is why a pass runs): no stray is decided under the
        // last plan until this pass has made its own.
        planReady = false
        let config = manager.config
        // One planner pass for the whole sync: the rows read its refusals, and the plan its wildcards.
        let selection = WildcardPlanner.selection(config)
        if manager.wildcardRefusals != selection.refused {
            manager.wildcardRefusals = selection.refused
            let rules = Dictionary(config.rules.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for (id, refusal) in selection.refused.sorted(by: { (rules[$0.key]?.order ?? 0) < (rules[$1.key]?.order ?? 0) }) {
                guard let rule = rules[id] else { continue }
                switch refusal {
                case .overTotal(let count, let limit):
                    manager.log(.warning, "Rule \(rule.pattern) is left out: its \(count) wildcard(s) would take all rules past the limit of \(limit)")
                case .tooManyExcluded(let count):
                    manager.log(.warning, "Rule \(rule.pattern): \(count) wildcard(s) left out, each has more than \(WildcardSpec.maxExcluded) names under it that earlier rules take")
                }
            }
        }
        let configured = Set(selection.items.filter { $0.via != .block }.map(\.suffix))
        // Every wildcard the list serves, a blackhole included, for noticing one that was added.
        let served = Set(selection.items.map(\.suffix))
        // A wildcard added while routes are live works at once, as a listed name does, even
        // when no apply has run since launch (auto-apply off) or since Remove All Routes.
        // Not while paused: a wildcard added then is saved, and Resume starts it.
        if suspended, !manager.isPaused, manager.isVPNConnected, let before = lastConfigured, !served.subtracting(before).isEmpty {
            suspended = false
            adoptedLedger = false
        }
        lastConfigured = served
        await dropLearnedRoutes(notIn: configured)
        // Whatever the helper serves: the startup sweep kept these routes for a wildcard that
        // is still configured, and only a tracked route is taken out by teardown and expiry.
        if !suspended { adoptLedgerIfNeeded(suffixes: configured) }
        dropRoutesToVPNGateways()

        guard HelperManager.shared.isHelperInstalled else {
            sentSpecs = nil
            servedSpecs = nil
            stopTimer()
            return
        }

        var specs: [WildcardSpec] = []
        var safetyGuard = WildcardSafetyGuard()
        var resolvers: [ScutilDNS.Resolver] = []
        if !suspended, manager.isVPNConnected, !configured.isEmpty {
            resolvers = ScutilDNS.parse(await manager.runProcessAsync("/usr/sbin/scutil", arguments: ["--dns"], timeout: 3)?.output ?? "")
            let env = await environment(config: config, resolvers: resolvers)
            let planned = WildcardPlanner.plan(config, env: env, selection: selection)
            specs = planned.specs
            safetyGuard = WildcardPlanner.safetyGuard(config, env: env, specs: specs)
            if planned.skipped != lastSkipped {
                for (suffix, reason) in planned.skipped.sorted(by: { $0.key < $1.key }) {
                    manager.log(.warning, "Wildcard *.\(suffix) is not routed yet: \(reason)")
                }
                lastSkipped = planned.skipped
            }
        }
        // With no wildcard at all there is nothing to stop: the helper removes its files at start
        // and when its lease runs out. Asking anyway would cost a call per pass, and an error per
        // pass from a helper older than 2.5.0 until it is replaced.
        if configured.isEmpty && sentSpecs == nil {
            sentSpecs = []
            servedSpecs = []
            sentGuard = safetyGuard
        }

        if specs != sentSpecs || safetyGuard != sentGuard {
            let result = await HelperManager.shared.setWildcards(specs, guard: safetyGuard)
            guard !manager.isShuttingDown else { return }
            if result.ok {
                logDelegations(specs: specs, before: sentSpecs ?? [])
                sentSpecs = specs
                servedSpecs = specs.filter { !result.unserved.contains($0.suffix) }
                sentGuard = safetyGuard
                if !specs.isEmpty {
                    manager.log(.info, "Wildcards: \(specs.count - result.unserved.count) served by the helper's DNS forwarder")
                }
                for suffix in result.unserved {
                    manager.log(.warning, "Wildcard *.\(suffix) is not routed: /etc/resolver/\(suffix) belongs to another program, and the helper leaves it alone")
                }
            } else {
                sentSpecs = nil
                servedSpecs = nil
                manager.log(.error, "Wildcards could not be served: \(result.error ?? "the helper did not answer")")
            }
        }

        // The plan strays are decided by: what the helper acknowledged serving, once it has
        // answered (until then they wait). Not from a pass that began before a Remove All (its
        // list is the old policy's), and not after a failed send (what serves is unknown).
        if generation == drainGeneration, !suspended, let served = servedSpecs, specs == sentSpecs {
            plannedSpecs = served
            plannedGuard = sentGuard ?? safetyGuard
            planReady = true
        }

        // The list was read before the helper wrote its files, so the suffixes it serves are
        // passed as ours: on a VPN connect the list has none of them yet.
        warnAboutShadowing(specs: specs, served: Set((servedSpecs ?? []).map(\.suffix)), resolvers: resolvers)
        if isServing, let served = servedSpecs {
            await moveLearnedRoutes(to: served)
            startTimer()
        } else {
            stopTimer()
        }
    }

    private func environment(config: Config, resolvers: [ScutilDNS.Resolver]) async -> WildcardPlanner.Environment {
        let physicalInterface = await manager.detectPhysicalInterface()
        let physicalUpstream = WildcardPlanner.physicalUpstream(interface: physicalInterface, resolvers: resolvers, fallback: config.fallbackDNS)
        let physicalDNS = physicalUpstream.local ? [] : physicalUpstream.servers
        let vpnInterface = manager.vpnInterface
        var vpnDNS = vpnInterface.map { ScutilDNS.nameservers(forInterface: $0, in: resolvers) } ?? []
        if vpnDNS.isEmpty, let iface = vpnInterface {
            // Some clients publish their servers as the default resolver with no interface.
            vpnDNS = resolvers.first(where: { !$0.scoped && $0.domain == nil && ($0.interface == nil || $0.interface == iface) })?
                .nameservers.filter { WildcardIPv4.parse($0) != nil } ?? []
        }

        let needsLinks = WildcardPlanner.configured(config).contains { if case .pinned = $0.via { return true }; return false }
        let links = needsLinks ? await manager.listVPNLinks() : []
        let manager = self.manager
        return WildcardPlanner.Environment(
            localGateway: manager.localGateway,
            physicalInterface: physicalInterface,
            physicalDNS: physicalDNS,
            physicalUpstream: physicalUpstream,
            vpnGateway: manager.vpnGateway,
            otherGateways: manager.protectedVPNGateways,
            vpnInterface: vpnInterface,
            vpnDNS: vpnDNS,
            pinnedGateway: { manager.ifaceGateway(for: $0, links: links) },
            dnsForInterface: { ScutilDNS.nameservers(forInterface: $0, in: resolvers) },
            resolvers: resolvers,
            blockSupported: HelperManager.shared.supportsBlockedNames,
            localUpstreamSupported: HelperManager.shared.supportsLocalUpstream
        )
    }

    /// Names under a wildcard that another resolver serves are answered by it and not routed;
    /// say so once per change. Count only, as for the shadow warning: the domains are another
    /// program's (Tailscale's tailnet, a VPN's split DNS), not the user's own entries.
    private func logDelegations(specs: [WildcardSpec], before: [WildcardSpec]) {
        let old = Dictionary(before.map { ($0.suffix, $0.delegated.map(\.domain)) }, uniquingKeysWith: { first, _ in first })
        for spec in specs where !spec.delegated.isEmpty && old[spec.suffix] != spec.delegated.map(\.domain) {
            manager.log(.info, "Wildcard *.\(spec.suffix): \(spec.delegated.count) domain(s) answered by their own resolver, not routed")
        }
    }

    /// A more specific resolver hides part of a wildcard; say so once per change.
    private func warnAboutShadowing(specs: [WildcardSpec], served: Set<String>, resolvers: [ScutilDNS.Resolver]) {
        let pass = Self.shadowWarnings(specs: specs, served: served, resolvers: resolvers, warned: warnedShadows)
        // Count only: the hiding domains are another resolver's (a VPN's split DNS, say), not
        // the user's own entries, so they stay out of the log.
        for (suffix, hidden) in pass.log {
            manager.log(.warning, "Wildcard *.\(suffix): \(hidden.count) more specific resolver(s) answer part of it, and names there are not routed")
        }
        warnedShadows = pass.warned
    }

    /// One pass of the shadow check: the wildcards to warn about (new or changed since
    /// `warned`), sorted, and what to remember for the next pass. A pass with no wildcard and
    /// no resolver list (VPN down) keeps `warned`, so a reconnect does not repeat a warning.
    nonisolated static func shadowWarnings(specs: [WildcardSpec], served: Set<String>, resolvers: [ScutilDNS.Resolver],
                                           warned: [String: [String]]) -> (log: [(suffix: String, hidden: [String])], warned: [String: [String]]) {
        var now: [String: [String]] = [:]
        let index = ScutilDNS.ShadowIndex(resolvers, served: served)
        for spec in specs {
            let hidden = index.shadowing(spec.suffix)
            if !hidden.isEmpty { now[spec.suffix] = hidden }
        }
        let log = now.sorted(by: { $0.key < $1.key }).filter { warned[$0.key] != $0.value }.map { (suffix: $0.key, hidden: $0.value) }
        return (log, specs.isEmpty && resolvers.isEmpty ? warned : now)
    }

    // MARK: - Draining

    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledInCommonModes(withTimeInterval: Self.drainInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.startTick() }
        }
    }

    private func startTick() {
        guard tickTask == nil else { return }
        tickTask = Task { [weak self] in
            await self?.tick()
            self?.tickTask = nil
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() async {
        // Suspended or during a Remove All, the helper's records are Remove All's to take out
        // (a timer task queued just before it stopped the timer lands here).
        guard !draining, !suspended, clearing == 0, !manager.isShuttingDown else { return }
        draining = true
        defer { draining = false }
        let generation = drainGeneration
        tickDrainOut = true
        let reply = await HelperManager.shared.drainWildcardRoutes()
        tickDrainOut = false
        guard let drained = reply else { return }
        guard generation == drainGeneration else {
            removeStrays(drained.routes)
            return
        }
        if !drained.running && isServing {
            // The helper restarted and lost its list (and removed its files): set it again.
            helperRestarted()
        }
        record(drained.routes)
        // A table read that failed at the last pass is tried again here, not only at the next
        // change that starts a pass.
        if !suspended && !adoptedLedger {
            adoptLedgerIfNeeded(suffixes: Set(WildcardPlanner.configuredSuffixes(manager.config)))
        }

        if Date().timeIntervalSince(lastMaintenance) >= Self.maintenanceInterval {
            lastMaintenance = Date()
            await expire()
            if ledgerDirty { saveLedger() }
        }
    }

    /// Learned routes join `activeRoutes` under their wildcard. After a Remove All Routes they
    /// are taken out again instead: the helper may have added them before it heard.
    func record(_ routes: [LearnedWildcardRoute]) {
        guard !routes.isEmpty else { return }
        if suspended {
            removeStrays(routes)
            return
        }
        let now = Date()
        for route in routes {
            // A route given up as a stray is this wildcard's now.
            strayExhausted[route.ip] = nil
            ledger.record(route.ip, suffix: route.suffix, at: now)
            let source = WildcardDomain.entry(for: route.suffix)
            if let i = manager.activeRoutes.firstIndex(where: { $0.destination == route.ip && $0.source == source }) {
                if manager.activeRoutes[i].gateway != route.gateway {
                    manager.activeRoutes[i] = RouteManager.ActiveRoute(destination: route.ip, gateway: route.gateway, source: source, timestamp: now)
                }
            } else {
                manager.activeRoutes.append(RouteManager.ActiveRoute(destination: route.ip, gateway: route.gateway, source: source, timestamp: now))
            }
        }
        ledgerDirty = true
    }

    /// The addresses something other than a stray holds: a tracked route (listed, per-app or
    /// learned), an add still out, or a block (a delete by destination would open it).
    private func strayOwners() -> Set<String> {
        committedStrayOwners()
            .union(manager.pendingKernelAdds)
            .union(manager.pendingAppKernelAdds.keys)
    }

    /// The owners that hold an address for good: a tracked route or a block. An add still out
    /// may fail and leave the route ours again, so only these clear a stray that was given up.
    private func committedStrayOwners() -> Set<String> {
        Set(manager.activeRoutes.map(\.destination))
            .union(manager.ruleBlocks.map(\.destination))
            .union(manager.blockedDestinations)
    }

    /// The next stray batch, at most `limit` addresses, marked in flight. An address an owner
    /// holds now leaves the queue for good, and so does one whose route of ours now goes through
    /// another gateway than the one it was learned through: a successor installed it (a tunnel
    /// wildcard, say), and a delete by destination would take that route instead. Nil when the
    /// table cannot be read: the strays wait for a read (given up, and reported, after
    /// `strayUnreadableLimit` in a row). At quit, with no successor, the delete goes ahead.
    private func takeStrays(limit: Int) -> [String: String]? {
        strayPassesForTests += 1
        let owners = strayOwners()
        let table = kernelTable()
        // Unreadable, no gateway can be checked: wait for a read, rather than delete a
        // successor's route blind, except at quit (no successor then).
        if table == nil && !manager.isShuttingDown {
            strayUnreadableTables += 1
            guard strayUnreadableTables >= Self.strayUnreadableLimit else { return nil }
            strayUnreadableTables = 0
            // An add still out protects an address from a delete but may fail: such an address
            // stays reported until its add commits (`exhaustedStrayCount`).
            let committed = committedStrayOwners()
            let left = pendingStrays.filter { !committed.contains($0.key) }
            for ip in pendingStrays.keys { strayFailures[ip] = nil }
            pendingStrays = [:]
            if !left.isEmpty {
                manager.log(.warning, "Wildcards: \(left.count) route(s) learned before Remove All were not removed: the routing table could not be read; the next launch removes them")
                strayExhausted.merge(left) { _, new in new }
            }
            return [:]
        }
        strayUnreadableTables = 0
        // At quit with no table, nothing can show that a route is still ours: only the guarded
        // delete, which re-reads the table itself, goes ahead. A stray that would go by
        // destination (`iface:`, an older helper) could take a route another program installed
        // there since; it is left to the next launch's sweep.
        if table == nil {
            let blind = pendingStrays.filter { !guardedDelete(gateway: $0.value) }
            if !blind.isEmpty {
                for ip in blind.keys {
                    pendingStrays[ip] = nil
                    strayFailures[ip] = nil
                }
                strayExhausted.merge(blind) { _, new in new }
                manager.log(.warning, "Wildcards: \(blind.count) route(s) learned before Remove All were left for the next launch: the routing table could not be read at quit")
            }
        }
        let hosts = table.map { Dictionary($0.filter(\.isHost).map { ($0.destinationString, $0) },
                                           uniquingKeysWith: { first, second in first.isOurs ? first : second }) } ?? [:]
        let committed = committedStrayOwners()
        straySuffixes = straySuffixes.filter {
            pendingStrays[$0.key] != nil || strayInFlight.contains($0.key) || strayExhausted[$0.key] != nil
        }
        var waiting: Set<String> = []
        var givenUp = 0
        var givenUpShared = 0
        // One more round in a row for a stray that cannot go yet; after `strayWaitLimit` it is
        // given up and reported, as after failed deletes, rather than polled for good.
        func wait(_ ip: String, gateway: String, counted: Bool = true, shared: Bool = false) {
            guard counted else {
                waiting.insert(ip)
                return
            }
            let rounds = strayWaits[ip, default: 0] + 1
            guard rounds >= Self.strayWaitLimit else {
                strayWaits[ip] = rounds
                waiting.insert(ip)
                return
            }
            pendingStrays[ip] = nil
            strayFailures[ip] = nil
            strayWaits[ip] = nil
            strayExhausted[ip] = gateway
            if shared { givenUpShared += 1 } else { givenUp += 1 }
        }
        var adopted: [LearnedWildcardRoute] = []
        let blocks = Set(manager.ruleBlocks.map(\.destination)).union(manager.blockedDestinations)
        // Every wildcard the address was learned for that the plan still learns it for.
        func learners(_ ip: String, _ gateway: String) -> [String] {
            let learned = straySuffixes[ip].flatMap { $0.gateway == gateway ? $0.suffixes : nil } ?? []
            return learned.filter { successorLearns(ip: ip, suffix: $0, gateway: gateway) }.sorted()
        }
        for (ip, gateway) in pendingStrays {
            let route = hosts[ip]
            // Another program's host route there (untagged) replaced ours: not ours to delete.
            // Ours through another gateway: a successor's.
            let replaced = route.map { !$0.isOurs || Self.gatewayString($0) != gateway } ?? false
            if replaced {
                forgetStray(ip)
                continue
            }
            // A tracked route or a block: its owner's. A tracked route may be one wildcard's that
            // another one sharing the address also learned (a tick committed it for one of
            // them): it is recorded under every other wildcard still served too, so removing the
            // first one later does not take the route the other one answered with. Not for a
            // block, and not while a Remove All is still running (which would forget it) or
            // before a resumed engine has its plan: those wait.
            if committed.contains(ip) {
                if !blocks.contains(ip), route != nil {
                    if !suspended && !planReady && !manager.isShuttingDown {
                        wait(ip, gateway: gateway)
                        continue
                    }
                    let also = learners(ip, gateway)
                    if !also.isEmpty {
                        if clearing > 0 {
                            wait(ip, gateway: gateway, counted: false)
                            continue
                        }
                        adopted += also.map { LearnedWildcardRoute(ip: ip, suffix: $0, gateway: gateway) }
                    }
                }
                forgetStray(ip)
                continue
            }
            // An add still out protects the address from a delete, but it may fail and leave the
            // route ours: the stray waits until the add has committed or failed.
            if owners.contains(ip) {
                wait(ip, gateway: gateway)
                continue
            }
            // The wildcards the engine serves now would learn this route the same way: it is the
            // successor's (a drain that ran after it answered took its record), or one it would
            // install on the next lookup. Adopted, not deleted, so no gateway or helper version
            // can make this delete take a successor's route (in VPN Only a tunnel route, whose
            // traffic would then leave the tunnel). Not while a Remove All is still running,
            // which would forget it; nor at quit, when nothing serves.
            // A resumed engine whose plan no pass has set yet: unknown, so nothing is decided.
            if !suspended && !planReady && !manager.isShuttingDown {
                wait(ip, gateway: gateway)
                continue
            }
            // Every wildcard the address was learned for that the plan still learns it for: one
            // is enough to keep it, and each one records it.
            let keep = learners(ip, gateway)
            if !keep.isEmpty {
                // Remove All ends by itself: this wait is not counted toward giving up.
                if clearing > 0 {
                    wait(ip, gateway: gateway, counted: false)
                    continue
                }
                if route != nil {
                    adopted += keep.map { LearnedWildcardRoute(ip: ip, suffix: $0, gateway: gateway) }
                }
                forgetStray(ip)
                continue
            }
            // A delete by destination (`iface:`, an older helper) would take the route whatever
            // its owner. Another wildcard served now through the same gateway can answer from it
            // at any moment (the forwarder reuses a route by address and gateway), before a drain
            // shows it as an owner: in VPN Only its traffic would then leave the tunnel. So it is
            // not deleted while such a wildcard is served: it waits (a drain that records the
            // wildcard makes it owned, kept above; a plan without that gateway lets it go), and
            // after `strayWaitLimit` rounds it is given up and reported, and the quit, when the
            // forwarder stops, gives it its last delete. The guarded delete needs no wait: the
            // helper keeps what was answered since the last drain.
            // A readable table with no host route there: nothing left to delete. A delete now could
            // only take a route installed since the read (a served wildcard's new one, say).
            if table != nil, route == nil {
                forgetStray(ip)
                continue
            }
            if !guardedDelete(gateway: gateway), sharesGateway(ip: ip, gateway: gateway) {
                wait(ip, gateway: gateway, shared: true)
            }
        }
        for ip in pendingStrays.keys where !waiting.contains(ip) { strayWaits[ip] = nil }
        if givenUp > 0 {
            manager.log(.warning, "Wildcards: \(givenUp) route(s) learned before Remove All were not removed: an add for the address stayed out; the next launch removes them")
        }
        if givenUpShared > 0 {
            manager.log(.warning, "Wildcards: \(givenUpShared) route(s) learned before Remove All were left until quit: a wildcard served now through the same gateway may answer with them, and only a delete by destination could remove them")
        }
        if !adopted.isEmpty {
            record(adopted)
            manager.log(.info, "Wildcards: \(Set(adopted.map(\.ip)).count) route(s) learned before Remove All kept for the wildcards now served")
        }
        var batch: [String: String] = [:]
        for ip in pendingStrays.keys.filter({ !waiting.contains($0) }).sorted().prefix(limit) {
            batch[ip] = pendingStrays.removeValue(forKey: ip)
        }
        strayInFlight.formUnion(batch.keys)
        return batch
    }

    /// A stray that leaves the queue for good: owned, replaced, or adopted.
    private func forgetStray(_ ip: String) {
        pendingStrays[ip] = nil
        strayFailures[ip] = nil
        strayExhausted[ip] = nil
        straySuffixes[ip] = nil
        strayWaits[ip] = nil
    }

    /// The engine runs and its plan learns `ip` under `suffix` through `gateway`
    /// (`plannedSpecs`), the planned guard accepting the address for that wildcard.
    private func successorLearns(ip: String, suffix: String, gateway: String) -> Bool {
        guard !suspended, planReady, !manager.isShuttingDown,
              let spec = plannedSpecs.first(where: { $0.suffix == suffix && $0.gateway == gateway }), !spec.block
        else { return false }
        return plannedGuard.refusal(for: ip, spec: spec) == nil
    }

    /// The engine runs and serves a wildcard through `gateway` (not a block) whose planned guard
    /// accepts `ip`: that wildcard may answer from the route, whatever wildcard learned it.
    private func sharesGateway(ip: String, gateway: String) -> Bool {
        guard !suspended, planReady, !manager.isShuttingDown else { return false }
        return plannedSpecs.contains { $0.gateway == gateway && !$0.block && plannedGuard.refusal(for: ip, spec: $0) == nil }
    }

    /// Unreadable routing tables in a row while strays wait, and how many give them up.
    private var strayUnreadableTables = 0
    static var strayUnreadableLimit = 30
    /// Rounds in a row each stray has waited (an add still out, a Remove All still running), and
    /// how many give it up.
    private var strayWaits: [String: Int] = [:]
    static var strayWaitLimit = 30

    /// Deletes a batch from `takeStrays`. The failed ones (all of them on an error with no list:
    /// a deadline may or may not have run, and deleting a missing route is harmless) go back in
    /// the queue, up to `strayAttempts` tries in all; then they are reported as left
    /// (`exhaustedStrayCount`) for the next launch's sweep. Returns whether any are queued again.
    private func sendStrays(_ batch: [String: String]) async -> Bool {
        let ips = batch.keys.sorted()
        let failed = await deleteStrays(batch)
        strayInFlight.subtract(ips)
        var retried = false
        var givenUp = 0
        for ip in ips {
            guard failed.contains(ip) else {
                strayFailures[ip] = nil
                strayExhausted[ip] = nil
                continue
            }
            let count = strayFailures[ip, default: 0] + 1
            strayFailures[ip] = nil
            if count < Self.strayAttempts {
                strayFailures[ip] = count
                // A newer handover of the same address keeps its own gateway.
                if pendingStrays[ip] == nil { pendingStrays[ip] = batch[ip] }
                retried = true
            } else {
                strayExhausted[ip] = batch[ip]
                givenUp += 1
            }
        }
        if givenUp > 0 {
            manager.log(.warning, "Wildcards: \(givenUp) route(s) learned before Remove All could not be removed; the next launch removes them")
        }
        return retried
    }

    /// Deletes strays, returning the ones not confirmed gone. Through the helper's guarded
    /// per-app delete where it can: it deletes only our host route through the stray's gateway,
    /// re-read just before each delete, and keeps one a running wildcard answered with since its
    /// last drain (`learnedSinceDrain`), which the app does not see as an owner yet. A kept one is
    /// tried again; once the drain records the wildcard, it is owned and leaves the queue. A guarded
    /// call with no answer is tried again too, never followed by a delete by destination, which
    /// would ignore what it may have kept. A route through an interface (`iface:`), which the
    /// guarded delete does not handle, and a helper older than the guarded calls, fall back to
    /// the delete by destination.
    /// Whether a stray through `gateway` goes through the guarded delete (else by destination).
    private func guardedDelete(gateway: String) -> Bool {
        let helper = manager.appRoutes.helper
        return helper.supportsAppRoutes && helper.isReadyForAppRoutes && !gateway.hasPrefix("iface:")
    }

    private func deleteStrays(_ batch: [String: String]) async -> Set<String> {
        let manager = self.manager
        let helper = manager.appRoutes.helper
        var byDestination: [String] = []
        var guardedCalls: [Task<Set<String>, Never>] = []
        let byGateway = Dictionary(grouping: batch.keys.sorted(), by: { batch[$0] ?? "" })
        // Every call is sent before any reply is awaited: at quit the helper finishes a call it
        // has received even once the app is gone, so a call that waited for the one before it
        // could be cut off by the quit deadline.
        for gateway in byGateway.keys.sorted() {
            let ips = byGateway[gateway] ?? []
            guard guardedDelete(gateway: gateway) else {
                byDestination += ips
                continue
            }
            for start in stride(from: 0, to: ips.count, by: AppRoutesEngine.maxPerCall) {
                let chunk = Array(ips[start..<min(start + AppRoutesEngine.maxPerCall, ips.count)])
                guardedCalls.append(Task {
                    guard let reply = await manager.removeAppRoutesTracked(chunk, gateway: gateway, via: helper) else {
                        return Set(chunk)
                    }
                    return Set(chunk).subtracting(reply.removed)
                })
            }
        }
        let destinationCall: Task<Set<String>, Never>? = byDestination.isEmpty ? nil : Task { [byDestination] in
            let result = await manager.removeRoutesBatchVia(byDestination)
            return Set(result.error != nil && result.failedDestinations.isEmpty ? byDestination : result.failedDestinations)
        }
        var failed: Set<String> = []
        for call in guardedCalls { failed.formUnion(await call.value) }
        if let call = destinationCall { failed.formUnion(await call.value) }
        return failed
    }

    /// Addresses per stray delete, the route-operation gate held for each.
    static let strayChunk = 32

    /// Takes out learned routes no entry tracks, as after a Remove All. Which ones is decided
    /// under the route-operation gate, which every listed apply and per-app add holds, so no
    /// add is out between that check and the delete; an address an entry tracks, or an add
    /// from before the gate (in the pending sets) is still out for, stays (`takeStrays`). At
    /// quit the gate is refused to everyone, so nothing new can start and the delete goes ahead
    /// without it. An entry that starts tracking an address while the delete is out (a learned
    /// wildcard route, say) gets its route back (`RouteManager.restoreAfterAppDelete`, R18).
    /// The gate is held for one chunk (`strayChunk`) at a time, so a slow helper delays an
    /// apply by one call, not by a whole drain's worth of deletes. At quit, with no gate, one
    /// call takes all.
    private func removeStrays(_ routes: [LearnedWildcardRoute]) {
        guard !routes.isEmpty else { return }
        for route in routes {
            // A handover through another gateway replaces the earlier one (queued, in flight or
            // given up), its wildcards too.
            pendingStrays[route.ip] = route.gateway
            if let earlier = straySuffixes[route.ip], earlier.gateway == route.gateway {
                straySuffixes[route.ip] = (route.gateway, earlier.suffixes.union([route.suffix]))
            } else {
                straySuffixes[route.ip] = (route.gateway, [route.suffix])
            }
        }
        guard strayRemoval == nil else { return }
        strayRemoval = Task { [weak self] in
            guard let self else { return }
            let manager = self.manager
            while !self.pendingStrays.isEmpty {
                let gated = manager.acquireRouteOperation()
                if !gated && !manager.isShuttingDown {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    continue
                }
                // Ungated (at quit) everything left goes in one call, as the helper finishes a
                // call it has received even once the app is gone; later chunks would never go.
                guard let batch = self.takeStrays(limit: gated ? Self.strayChunk : Int.max) else {
                    // The table could not be read: try again in a second.
                    if gated { manager.releaseRouteOperation() }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    continue
                }
                // Every stray left waits (an add still out, a Remove All still running): try again in
                // a second. At quit the quit's own sweep takes over.
                if batch.isEmpty {
                    if gated { manager.releaseRouteOperation() }
                    if manager.isShuttingDown { break }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    continue
                }
                let retrying = await self.sendStrays(batch)
                if gated { manager.releaseRouteOperation() }
                // Every address is watched, a failed one too: a delete that timed out may have run.
                manager.restoreAfterAppDelete(Set(batch.keys))
                // Lets an apply waiting for the gate take it before the next chunk; a failed
                // delete waits a second before its next try.
                if retrying && !manager.isShuttingDown {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                } else {
                    await Task.yield()
                }
            }
            self.strayRemoval = nil
        }
    }

    /// At quit: takes out every stray still waiting, in one call, and waits for it. Quit does
    /// not wait for the stray task, so a wait for the gate or a later chunk would never go;
    /// what that task has already sent is no longer waiting, and it finds nothing left after.
    /// A tick still running is waited for first, since its drain reply may add strays, and so
    /// is the stray worker, whose batch in flight is no longer queued.
    func removeStraysForQuit() async {
        guard manager.isShuttingDown else { return }
        // A tick whose drain was out when the quit began hands its routes over as strays when
        // the reply comes (Remove All moved the generation), then ends: wait for it, which the
        // drain's deadline bounds, then sweep. A tick past its drain adds no stray: not waited.
        if tickDrainOut, let tick = tickTask { await tick.value }
        // The worker's batch in flight is no longer queued, and its failures are tried again
        // only by the worker: wait for it. While shutting down it neither waits for the gate
        // nor sleeps between tries, and sends everything left in one call.
        if let worker = strayRemoval { await worker.value }
        // Strays given up earlier (failed deletes, an unreadable table) get a last try: no
        // successor exists at quit, and otherwise they stay until the next launch.
        if !strayExhausted.isEmpty {
            let committed = committedStrayOwners()
            for (ip, gateway) in strayExhausted where !committed.contains(ip) && pendingStrays[ip] == nil {
                pendingStrays[ip] = gateway
            }
            strayExhausted = [:]
        }
        // A failed one is tried again at once while attempts are left: the app is going away.
        while !pendingStrays.isEmpty {
            // Never nil here: at quit an unreadable table deletes by destination.
            guard let batch = takeStrays(limit: Int.max), !batch.isEmpty, await sendStrays(batch) else { return }
        }
    }

    /// The stray removal running now, for tests to wait on.
    var strayRemovalForTests: Task<Void, Never>? { strayRemoval }
    /// The strays waiting, with their gateways, for tests.
    var pendingStraysForTests: [String: String] { pendingStrays }

    // MARK: - Keeping learned routes right

    /// After a restart: ledger addresses still in the kernel as ours are tracked again; the
    /// rest went with the reboot or the sweep and are forgotten.
    private func adoptLedgerIfNeeded(suffixes: Set<String>) {
        guard !adoptedLedger else { return }
        guard !ledger.seen.isEmpty else {
            adoptedLedger = true
            return
        }
        // A failed read leaves the flag down, so the next pass tries again.
        guard let table = kernelTable() else { return }
        adoptedLedger = true
        let ours = Dictionary(table.filter { $0.isOurs && $0.isHost }.map { ($0.destinationString, $0) },
                              uniquingKeysWith: { first, _ in first })
        for (suffix, ips) in ledger.seen {
            guard suffixes.contains(suffix) else { continue }
            let source = WildcardDomain.entry(for: suffix)
            for (ip, seen) in ips {
                guard let kernel = ours[ip], let gateway = Self.gatewayString(kernel) else {
                    ledger.remove(ip, suffix: suffix)
                    ledgerDirty = true
                    continue
                }
                if !manager.activeRoutes.contains(where: { $0.destination == ip && $0.source == source }) {
                    manager.activeRoutes.append(RouteManager.ActiveRoute(destination: ip, gateway: gateway, source: source, timestamp: seen))
                }
            }
        }
    }

    /// A kernel route's gateway as the helper names it: an address, or `iface:<name>`.
    nonisolated static func gatewayString(_ route: RouteKernel.KernelRoute) -> String? {
        if let address = route.gatewayAddress { return WildcardIPv4.dotted(address) }
        if let index = route.gatewayInterfaceIndex {
            var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
            guard if_indextoname(UInt32(index), &name) != nil else { return nil }
            return "iface:" + String(cString: name)
        }
        return nil
    }

    /// The gateway of a wildcard moved (a new network, another tunnel): its learned routes move
    /// with it now, rather than at their next lookup.
    private func moveLearnedRoutes(to specs: [WildcardSpec]) async {
        let gateways = Dictionary(specs.map { (WildcardDomain.entry(for: $0.suffix), $0.gateway) }, uniquingKeysWith: { first, _ in first })
        let stale = manager.activeRoutes.filter { route in
            guard let gateway = gateways[route.source] else { return false }
            return route.gateway != gateway
        }
        guard !stale.isEmpty, manager.acquireRouteOperation() else { return }
        defer { manager.releaseRouteOperation() }
        let epoch = manager.routeEpoch
        let batch = stale.compactMap { route in gateways[route.source].map { (destination: route.destination, gateway: $0, isNetwork: false) } }
        let result = await manager.addRoutesBatchTracked(routes: batch)
        guard manager.routeEpoch == epoch else { return }
        let failed = Set(result.failedDestinations)
        let now = Date()
        for route in stale where !failed.contains(route.destination) {
            guard let gateway = gateways[route.source],
                  let i = manager.activeRoutes.firstIndex(where: { $0.destination == route.destination && $0.source == route.source })
            else { continue }
            manager.activeRoutes[i] = RouteManager.ActiveRoute(destination: route.destination, gateway: gateway, source: route.source, timestamp: now)
        }
        manager.log(.info, "Wildcards: moved \(batch.count - failed.count) learned route(s) to the new gateway")
    }

    /// Takes out the learned routes of wildcards no longer configured (removed, switched off,
    /// another mode).
    private func dropLearnedRoutes(notIn configured: Set<String>) async {
        if ledger.keep(only: configured) { ledgerDirty = true }
        let sources = Set(configured.map(WildcardDomain.entry(for:)))
        await removeLearned { !sources.contains($0.source) }
    }

    /// Takes out a learned route whose address is now a VPN's own gateway: it would send the
    /// tunnel's traffic past the tunnel. As a stray, so only a route that is still ours goes.
    private func dropRoutesToVPNGateways() {
        let gateways = Set(manager.protectedVPNGateways)
        let covered = manager.activeRoutes.filter { RouteManager.isLearnedWildcardRoute($0) && gateways.contains($0.destination) }
        guard !covered.isEmpty else { return }
        let ids = Set(covered.map(\.id))
        manager.activeRoutes.removeAll { ids.contains($0.id) }
        let strays = covered.compactMap { route in
            WildcardDomain.suffix(of: route.source).map { LearnedWildcardRoute(ip: route.destination, suffix: $0, gateway: route.gateway) }
        }
        for stray in strays { ledger.remove(stray.ip, suffix: stray.suffix) }
        ledgerDirty = true
        removeStrays(strays)
    }

    /// Takes out a day-old learned route nobody is connected to.
    func expire(at now: Date = Date()) async {
        let netstat = await manager.runProcessAsync("/usr/sbin/netstat", arguments: ["-an", "-p", "tcp"], timeout: 5)
        // Without the connection list nothing expires: a route in use must never go.
        guard let netstat, netstat.exitCode == 0 else { return }
        let expired = ledger.expired(at: now, openPeers: OpenTCPPeers.parse(netstat.output))
        guard !expired.isEmpty else { return }
        let key: (String, String) -> String = { "\($0)|\($1)" }
        let keys = Set(expired.map { key(WildcardDomain.entry(for: $0.suffix), $0.ip) })
        let removed = await removeLearned { keys.contains(key($0.source, $0.destination)) }
        guard removed else { return }
        // A route whose kernel removal failed keeps its entry, and so its ledger line: the
        // next pass tries again.
        let left = Set(manager.activeRoutes.map { key($0.source, $0.destination) })
        let gone = expired.filter { !left.contains(key(WildcardDomain.entry(for: $0.suffix), $0.ip)) }
        guard !gone.isEmpty else { return }
        for entry in gone { ledger.remove(entry.ip, suffix: entry.suffix) }
        ledgerDirty = true
        manager.log(.info, "Wildcards: \(gone.count) learned route(s) expired after a day unused")
    }

    private var removalWaitsForTheLock = false

    /// The route lock is free: a removal that found it busy runs now.
    func routeLockReleased() {
        guard removalWaitsForTheLock else { return }
        removalWaitsForTheLock = false
        requestSync()
    }

    /// Removes the learned entries `matches` picks, and their kernel routes unless another
    /// entry still needs the address. False when the route lock was busy; its release retries.
    @discardableResult
    private func removeLearned(_ matches: (RouteManager.ActiveRoute) -> Bool) async -> Bool {
        let doomed = manager.activeRoutes.filter { RouteManager.isLearnedWildcardRoute($0) && matches($0) }
        guard !doomed.isEmpty else { return true }
        guard manager.acquireRouteOperation() else {
            removalWaitsForTheLock = true
            return false
        }
        defer { manager.releaseRouteOperation() }
        let doomedIDs = Set(doomed.map(\.id))
        let stillNeeded = Set(manager.activeRoutes.filter { !doomedIDs.contains($0.id) }.map(\.destination))
        let kernel = Array(Set(doomed.map(\.destination)).subtracting(stillNeeded))
        var failed: Set<String> = []
        if !kernel.isEmpty {
            failed = Set(await manager.removeRoutesBatchVia(kernel).failedDestinations)
        }
        // A failed removal keeps its entry, as everywhere else: the route is still installed.
        manager.activeRoutes.removeAll { doomedIDs.contains($0.id) && !failed.contains($0.destination) }
        return true
    }

    private func saveLedger() {
        do {
            try ledger.save(to: ledgerURL)
            ledgerDirty = false
        } catch {
            manager.log(.warning, "Could not save the wildcard route ledger: \(error.localizedDescription)")
        }
    }
}
