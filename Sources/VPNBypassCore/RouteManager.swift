// RouteManager.swift
// Core routing logic - manages VPN detection, routes, and hosts entries.

import Foundation
import Network
import AppKit
import UniformTypeIdentifiers

@MainActor
final class RouteManager: ObservableObject {
    static let shared = RouteManager()
    
    // MARK: - Published State
    
    @Published var isVPNConnected = false {
        didSet { vpnStateKnown = true }
    }
    /// False until something sets `isVPNConnected`, the first detection at launch: until then
    /// its false means "not checked yet", not "no VPN".
    var vpnStateKnown = false
    /// What Pause may assume: connected, or not checked yet.
    var vpnMayBeConnected: Bool { isVPNConnected || !vpnStateKnown }
    @Published var vpnInterface: String?
    @Published var vpnType: VPNType?
    /// A connected VPN's setting that sends every connection into its tunnel above the routing
    /// table (Proton VPN's kill switch), so the routes installed here have no effect. Nil when
    /// none is on or it could not be read. Re-read with every VPN detection.
    @Published var vpnKillSwitch: VPNKillSwitch?
    @Published var localGateway: String? {
        didSet { if let localGateway { routersRead.insert(localGateway) } }
    }
    /// Every local router read since launch: a direct route through one that is not the current
    /// one was written on another network (`destinationsOnOldRouter`).
    private var routersRead: Set<String> = []
    /// A new router, and its first and last reading, while listed routes still go through an old one.
    private var newRouter: (address: String, since: Date, lastRead: Date)?
    private var routerRecheck: Task<Void, Never>?
    private var routerMoves: [Date] = []
    /// Routes through an old router that the last apply could not remove. Each pass tries those
    /// again; they are no reason to write every route again.
    private var leftoverRouteIDs: Set<UUID> = []
    /// The tunnel each pinned Custom route had at the last apply, by route, without the ones that
    /// had none. Nil before the first.
    private var appliedPins: [UUID: String]?
    /// Pins that differ from those, and when that was first read.
    private var newPins: (pins: [UUID: String], since: Date)?
    /// Gateways of tunnels that changed since then: the number may be another VPN's now, so no
    /// route is put back into them. The other pins' routes are.
    private var unsureGateways: Set<String> = []
    private var pinRecheck: Task<Void, Never>?
    /// Custom routes the last apply could not add (`unrouted`).
    private var customAddFailures: [ClassicRouteCompiler.Route] = []
    /// The local router those were written for.
    private var customFailuresGateway: String?
    /// The rules and routes those failures come from: after an edit they may no longer be wanted.
    private var customFailuresLists: (rules: [Rule], routes: [Route]) = ([], [])
    /// The mode the routes in place were applied in. With the VPN down or auto-apply off a switch
    /// applies nothing, and the new mode's routes are then not failures.
    private var appliedMode: RoutingMode?
    /// Addresses whose retry failed: they wait for the next one, a new failure does not.
    private var unroutedTried: Set<String> = []
    /// Network ports out of use whose routes were written again, so that happens once.
    private var rewrittenPorts: Set<UInt16> = []
    private var unroutedRetries = 0
    private var nextUnroutedRetry = Date.distantPast
    /// The network the Mac is on, as its router identifies it (`NetworkProfiles.swift`); nil
    /// until the router's ARP entry has been read.
    @Published var currentNetwork: NetworkIdentity?
    @Published var vpnGateway: String?
    /// The default route's own gateway when it is not the local one. It can belong to a tunnel
    /// the app did not choose, so it never carries VPN Only's sites, but it gets no route or
    /// block of its own from us either.
    var defaultRouteGateway: String?
    /// The gateway addresses, as far as they are known, that get no host route from us. A listed
    /// range that holds one still goes in: it is often the corporate 10.0.0.0/8 with the VPN's own
    /// gateway inside, and the tunnel's more specific route to its gateway wins over it.
    var protectedVPNGateways: [String] {
        guard let vpnGateway else { return [] }
        return Array(Set([vpnGateway, defaultRouteGateway].compactMap { $0 })).filter { !$0.hasPrefix("iface:") }.sorted()
    }
    @Published var activeRoutes: [ActiveRoute] = [] {
        // A "removed all routes" footer line is a claim about what is installed. Once the count
        // moves the line is gone for good; only hiding it let it come back, hours later, when
        // the app's own removal brought the count back to the same number.
        didSet {
            if case .removedAllRoutes(let left, let direct)? = lastOutsideChange?.kind,
               left != routedAddressCount || direct != everythingElseDirect {
                lastOutsideChange = nil
            }
            if !recentAppDeletes.isEmpty { scheduleJoinedOwnerCheck() }
        }
    }
    /// VPN Only's listed addresses held back by blocks (reject routes) while the VPN is down,
    /// with the entry each came from. Kept apart from `activeRoutes`: nothing routes through
    /// them, and every apply, count and check reads `activeRoutes` as "what is routed".
    @Published var blockedRoutes: [ActiveRoute] = []
    /// The addresses Custom mode's Block rules keep unreachable now (reject routes), by the rule that
    /// asked. Apart from `blockedRoutes`, which is VPN Only's and follows the VPN: these follow the
    /// rules, whether the VPN is up or not.
    @Published var ruleBlocks: [ActiveRoute] = []
    /// Bumped when the rule blocks are released, so an install that finishes after it can tell.
    var ruleBlockEpoch = 0
    /// How many times a block change asked the Routes engine for a pass (`requestAppRoutesSync`).
    var appRoutesSyncRequests = 0
    /// The Block routes `removeUnusedBlockRoutes` took out last, so Undo of their rule puts them back.
    var droppedBlockRoutes: [Route] = []
    /// The retry waiting after a failed list download, by list (GeoDataStore.swift).
    var geoRetryTasks: [GeoKind: Task<Void, Never>] = [:]
    /// The blocklist names the helper last confirmed in its /etc/hosts section, sorted;
    /// nil when not known (at launch, after a helper restart, after a pin of one of them went).
    /// The next sync sends the set when it differs, or when this is nil (HostsBlocklist.swift).
    var sentBlockedHosts: [String]?
    /// How many names each list rule added in the plan the helper last confirmed, and the URL
    /// they came from, beside `sentBlockedHosts`, and nil with it. A row says "blocked" only from
    /// this, never from the plan of the last sync, which may hold names the helper never wrote.
    @Published var confirmedBlockCounts: [UUID: ListConfirmation]?
    /// What the list rules do as of the last sync, for their rows and `vpnb rule.list`.
    @Published var hostsBlockPlan = HostsBlockPlanner.Plan()
    /// Why the last send of the blocklist failed; nil after one that worked.
    @Published var blockedHostsError: String?
    /// The running blocklist sync, and whether another was asked for while it ran.
    var blockedHostsSyncTask: Task<Void, Never>?
    var blockedHostsSyncAgain = false
    /// Bumped when what the helper holds is no longer known (`resendBlockedHosts`).
    var blockedHostsGeneration = 0
    /// The pins the last pinned-name write held, lowercase name to address: a pin that goes gives
    /// its blocklist row back, and a pin whose address is still routed keeps that address, so a
    /// resolver that answers the same addresses in another order does not rewrite /etc/hosts.
    var pinnedHostAddresses: [String: String] = [:]
    /// Whether `pinnedHostAddresses` was read from /etc/hosts this launch (HostsBlocklist.swift).
    var pinnedHostAddressesSeeded = false
    /// The retry waiting after a failed blocklist download.
    var blocklistRetryTask: Task<Void, Never>?
    /// The stored lists the planner reads, and their downloads. Replaced in tests.
    var listStore: ListStore = .shared
    /// The helper's `updateHostsFile` (the pinned names), for the tests. Nil in production.
    var updateHostsFileOverrideForTests: (([(domain: String, ip: String)]) async -> (success: Bool, error: String?))?
    /// The helper's `setBlockedHosts`, for the tests. Nil in production.
    var setBlockedHostsOverrideForTests: (([String]) async -> (success: Bool, error: String?))?
    /// What /etc/hosts holds, for the check at launch whether a blocklist section is left. Nil in
    /// production, which reads the file.
    var hostsFileOverrideForTests: (() -> String?)?
    var blockedDestinations: Set<String> { Set(blockedRoutes.map(\.destination)) }
    /// How many VPN Only entries have addresses blocked, for the dropdown line.
    var blockedSiteCount: Int { Set(blockedRoutes.map(\.source)).count }
    /// Unique kernel route count (activeRoutes may have multiple entries per destination for multi-source tracking)
    var uniqueRouteCount: Int { Set(activeRoutes.map { $0.destination }).count }
    /// The installed routes as the dropdown's card reads them.
    var installedRoutes: [RoutedBySource.InstalledRoute] {
        activeRoutes.map { .init(destination: $0.destination, source: $0.source) }
    }
    /// The address count every screen shows (`RoutedBySource.addressCount`): VPN Only's
    /// catch-alls are left out, as the card leaves them out. `uniqueRouteCount` stays the
    /// kernel count for logs and the control socket.
    var routedAddressCount: Int {
        RoutedBySource.addressCount(installedRoutes, vpnOnly: config.routingMode == .vpnOnly)
    }
    /// VPN Only's catch-alls are installed, so everything not listed goes direct.
    var everythingElseDirect: Bool {
        RoutedBySource.everythingElseDirect(installedRoutes, vpnOnly: config.routingMode == .vpnOnly)
    }
    @Published var lastUpdate: Date?
    @Published var config: Config = Config() {
        didSet { namesSeenThisSession.formUnion(Diagnostics.names(in: config)) }
    }
    /// Every name any config held since launch, so the diagnostics report can take out a name
    /// that a log line still mentions after it was removed. Memory only, like `recentLogs`.
    private(set) var namesSeenThisSession = Set<String>()
    @Published var recentLogs: [LogEntry] = []
    /// The rules the wildcard planner leaves out, and why, as of the last wildcard pass. Their rows say it.
    @Published var wildcardRefusals: [UUID: WildcardPlanner.Refusal] = [:]
    /// The last Verify Routes, or nil before the first one and after routes are removed.
    @Published var lastRouteCheck: RouteCheck.Run?
    /// Bumped when a check starts and when routes are removed, so a check still pinging then
    /// does not publish a card for routes that are gone.
    private var routeCheckGeneration = 0
    /// True while the current check is pinging, whether the menu or an apply started it. The
    /// menu's Verify icon shows a spinner and stays off meanwhile.
    @Published private(set) var isCheckingRoutes = false
    /// The last check's results by address, for the Info page.
    var routeVerificationResults: [String: RouteVerificationResult] {
        Dictionary((lastRouteCheck?.results ?? []).map { ($0.destination, $0) }, uniquingKeysWith: { first, _ in first })
    }
    @Published var isLoading = true
    @Published private(set) var isApplyingRoutes = false
    @Published var isConfigLoadFailed = false
    /// True once `loadConfig` has run. Before that `config` is the default, so a Shortcuts
    /// action that saved it would overwrite the user's config.json (ShortcutActions.run).
    var hasLoadedConfig = false

    /// Which process owns each `utun`, as the helper last reported it. It names tunnels and
    /// the client of the one acted on (`vpnType`). It decides which one gets routed in one case
    /// only: a 100.64/10 tunnel while Tailscale does not say which addresses are its own, and
    /// then from a sweep made for that question (`classifyCGNAT`). Empty when the helper cannot be asked, in which case naming falls back to the
    /// running processes and the interface prefix.
    private(set) var tunnelOwnersByInterface: [String: TunnelOwner] = [:]
    /// The helper has answered the owner sweep at least once, so a tunnel missing from the
    /// map really has no owner it can see. An older helper without the call never answers.
    private(set) var tunnelOwnersAnswered = false
    /// The last "Multiple tunnels up" line, so the 30-second status pass logs it on a change only.
    var multiTunnelNotice = MultiTunnelNotice()

    /// True once shutdown has begun. Checked by the operation gate (so no new route
    /// operation can start) and by the tracked batch-add wrapper (so an operation
    /// already past the gate cannot push more routes into the kernel mid-teardown).
    private(set) var isShuttingDown = false

    /// Kernel-visible destinations that may not (yet, or ever) be recorded in
    /// `activeRoutes`. Recorded BEFORE every batch add, so quit teardown can remove
    /// routes the in-memory model never got to track: the epoch guard deliberately
    /// skips the model append after preemption, which once left 93 kernel routes
    /// with no record anywhere (2026-08-07).
    var pendingKernelAdds: Set<String> = []
    /// The Routes method's in-flight adds, address -> gateway (design L1). Apart from
    /// `pendingKernelAdds` on purpose: that set is swept with the unguarded delete, which would take
    /// out another program's host route (a VPN client's server pin) that `addAppRoutes` is about to
    /// refuse. These go only through the guarded `removeAppRoutes`.
    var pendingAppKernelAdds: [String: String] = [:]

    /// Handle for the fire-and-forget background DNS refresh, so shutdown can cancel it.
    private var backgroundRefreshTask: Task<Void, Never>?
    /// The route gate is held by `backgroundDNSRefresh`, which a post-connect apply may stop.
    private var backgroundRefreshHoldsGate = false
    /// The refresh holding the gate took it in Custom mode, where it is a full apply that runs
    /// to the end. Recorded when it takes the gate: the mode may change while it runs.
    private var backgroundRefreshIsCustomApply = false
    /// The gate is held by a refresh a re-route may stop at once: not one that started in Custom
    /// mode (see performReroute).
    private var refreshYieldsToReroute: Bool {
        backgroundRefreshHoldsGate && !backgroundRefreshIsCustomApply
    }
    @Published var lastDNSRefresh: Date?
    @Published var nextDNSRefresh: Date?
    @Published var isTestingProxy = false
    @Published var proxyTestResult: ProxyTestResult?
    
    struct ProxyTestResult {
        let success: Bool
        let message: String
    }

    /// What the last full apply or Remove All Routes did, for the dropdown's result line.
    /// Written only where an apply commits and where `removeAllRoutes` finishes; nothing reads
    /// it to decide routing.
    @Published var lastRouteChange: RouteChangeOutcome?

    /// The names the last lookup for each entry got no answer for, by the entry's route source
    /// (a domain, or a service's name). An entry with no address that is in here did not
    /// resolve, which Status > Problems and the dropdown's Show say instead of the vaguer "No
    /// address is routed for it.": the last apply may not name the failure, when it came from
    /// the DNS cache, found the routes already current, or added one entry. A live full apply
    /// replaces it; an entry's own apply updates that entry.
    @Published private(set) var unresolvedLookups: [String: Set<String>] = [:]

    /// Records one entry's lookups: the names of `source` that got no answer, none when all did.
    func noteLookups(for source: String, unresolved names: Set<String>) {
        if names.isEmpty {
            if unresolvedLookups[source] != nil { unresolvedLookups[source] = nil }
        } else if unresolvedLookups[source] != names {
            unresolvedLookups[source] = names
        }
    }

    /// The lookup record after a pass that looked up every enabled entry of the mode (a full
    /// apply or a DNS refresh): the names that got no answer, by entry. It replaces the last one.
    nonisolated static func lookupRecord(unresolved names: [(domain: String, source: String)]) -> [String: Set<String>] {
        Dictionary(grouping: names, by: \.source).mapValues { Set($0.map(\.domain)) }
    }

    /// `lookupRecord` after a DNS refresh: each looked-up name with no address in `answers`
    /// (no answer, or an empty one) did not resolve.
    nonisolated static func lookupRecord(looked: [(domain: String, source: String)],
                                         answers: [String: [String]]) -> [String: Set<String>] {
        lookupRecord(unresolved: looked.filter { answers[$0.domain]?.isEmpty ?? true })
    }

    /// Every DNS failure known for the entries now listed: the names the last lookups got no
    /// answer for, then the listed domains a refresh found no address for (StaleEntries), each
    /// entry once. A problem row's reason reads these before saying no address is routed.
    nonisolated static func dnsFailures(lookups: [String: Set<String>], domains: [DomainEntry]) -> [RouteFailure] {
        var names: [(domain: String, source: String)] = lookups.keys.sorted().flatMap { source in
            lookups[source, default: []].sorted().map { (domain: $0, source: source) }
        }
        let known = Set(names.map(\.source))
        for entry in domains where entry.enabled && entry.resolveFailures != nil && !known.contains(entry.domain) {
            names.append((domain: entry.domain, source: entry.domain))
        }
        return RouteFailure.unresolved(names)
    }

    /// `dnsFailures` for the config and lookups now held, from the list the mode routes: an
    /// entry on the other list keeps the stale count from when its list was in use.
    var currentDNSFailures: [RouteFailure] {
        let listed: [DomainEntry]
        switch config.routingMode {
        case .bypass: listed = config.domains
        case .vpnOnly: listed = config.inverseDomains
        case .custom: listed = []
        }
        return Self.dnsFailures(lookups: unresolvedLookups, domains: listed)
    }

    /// The last settings change a control-socket request made, for the dropdown footer. A
    /// save made outside a socket request (the app's own controls) clears it, so the footer
    /// never names a change that a later one in the app has replaced.
    @Published var lastOutsideChange: OutsideChange?
    /// Saves made outside a socket request. A request that sees this move while it runs does
    /// not name itself in the footer: an app save in between may be the later change, or may
    /// sit in the request's before/after comparison.
    private(set) var appSaveCount = 0

    struct RouteChangeOutcome: Equatable {
        enum Kind: Equatable {
            /// A full apply committed (live, from the DNS cache, or Custom mode).
            case applied
            /// `removeAllRoutes` ran with routes installed.
            case removedAll
        }
        let kind: Kind
        let at: Date
        /// Addresses routed after the change (`routedAddressCount`, so VPN Only's catch-alls
        /// are not in it): what the apply put in, or what a removal could not take out.
        let routeCount: Int
        /// `.applied`: routes the kernel refused, plus domains that resolved to nothing when the
        /// apply resolved live (an apply from the DNS cache skips uncached domains uncounted);
        /// the same number the "routes applied" notification reports. `.removedAll`: routes
        /// that could not be removed.
        var failedCount: Int
        /// The failures behind `failedCount`, each with its entry and reason, for Status >
        /// Problems. It can hold fewer than `failedCount`: the page counts the rest.
        var failures: [RouteFailure] = []

        /// This outcome without the addresses it failed to route that are routed now (a DNS
        /// retry or a later add put them in), so the dropdown's count, its Show and Problems
        /// all leave them out. The kernel route is per address, so any entry's route counts.
        func outstanding(routedNow: Set<String>) -> RouteChangeOutcome {
            let fixed = failures.filter { $0.kind == .notRouted && routedNow.contains($0.target) }
            guard !fixed.isEmpty else { return self }
            var out = self
            out.failures = failures.filter { !($0.kind == .notRouted && routedNow.contains($0.target)) }
            out.failedCount = max(0, failedCount - fixed.count)
            return out
        }
    }

    /// One failure an apply or a removal counted: an address the helper did not route or did
    /// not remove, or a name that did not resolve. Read by Status > Problems only.
    struct RouteFailure: Equatable, Identifiable {
        enum Kind: Equatable {
            case notRouted, notResolved, notRemoved
        }
        let kind: Kind
        /// The address, or for `notResolved` the name.
        let target: String
        /// The service, domain or rule it was routed for.
        let entry: String
        /// What the helper or the lookup said.
        let reason: String

        var id: String { "\(kind)|\(target)|\(entry)" }

        /// The failures for the addresses a helper batch did not route or remove. Each takes
        /// the first entry it was routed for, and the batch's error, which the helper gives
        /// once per batch, not per address. The VPN's own gateway, which the app refuses
        /// before the helper sees the batch, gets that reason instead.
        static func batch(_ kind: Kind, failed: some Collection<String>,
                          sources: [(destination: String, source: String)], error: String?,
                          vpnGateway: String? = nil, otherGateways: [String] = []) -> [RouteFailure] {
            var entryFor: [String: String] = [:]
            for item in sources where entryFor[item.destination] == nil {
                entryFor[item.destination] = item.source
            }
            let reason = error.flatMap { $0.isEmpty ? nil : $0 } ?? (kind == .notRemoved
                ? String(localized: "the system did not remove it")
                : String(localized: "the system refused the route"))
            let gateways = ([vpnGateway].compactMap { $0 } + otherGateways).filter { !$0.hasPrefix("iface:") }
            return failed.sorted().map {
                let isGateway = kind == .notRouted && gateways.contains($0.hasSuffix("/32") ? String($0.dropLast(3)) : $0)
                return RouteFailure(kind: kind, target: $0, entry: entryFor[$0] ?? "",
                                    reason: isGateway ? String(localized: "it is the VPN's own gateway, which is never rerouted")
                                                      : reason)
            }
        }

        /// The names that resolved to nothing and had no cached answer.
        static func unresolved(_ names: [(domain: String, source: String)]) -> [RouteFailure] {
            var seen: Set<String> = []
            return names.filter { seen.insert("\($0.domain)|\($0.source)").inserted }.map {
                RouteFailure(kind: .notResolved, target: $0.domain, entry: $0.source,
                             reason: String(localized: "no answer from DNS"))
            }
        }
    }

    /// The post-reconnect apply the settle gate is holding, for the dropdown's WAITING and
    /// HELD BACK states. Nil when none is pending. Mirrors `reconnectSettleTask` and never
    /// feeds back into routing.
    @Published private(set) var pendingReconnectApply: PendingReconnectApply?

    /// The pause in progress, nil when not paused (see Pause.swift). Never saved: a quit
    /// removes the routes as every quit does, and the next launch starts unpaused.
    @Published private(set) var pauseState: PauseState?
    var isPaused: Bool { pauseState != nil }
    /// Ends a timed pause.
    private var pauseTimerTask: Task<Void, Never>?
    /// The apply Resume runs when no settle wait applies.
    private var resumeApplyTask: Task<Void, Never>?
    /// A pause's removal is running; Resume's apply waits for it, or its later batch could
    /// delete what the apply just put back.
    private var pauseRemovalRunning = false

    struct PendingReconnectApply: Equatable {
        enum Reason: Equatable {
            /// The normal settle wait (10 to 240 s, see `ReconnectSettle.delay`).
            case settling
            /// Withheld after this many apply-kill strikes, until they decay
            /// (`ReconnectSettle.withheldDelay`).
            case heldBack(strikes: Int)
        }
        let reason: Reason
        /// When the VPN (re)connected, which is when the wait started.
        let connectedAt: Date
        /// When the settle task fires the apply, unless the VPN drops first.
        let appliesAt: Date
    }
    
    // MARK: - Private
    
    private(set) var dnsRefreshTimer: Timer?
    private var detectedDNSServer: String?  // User's real DNS (pre-VPN), detected at startup
    private var dnsCache: [String: String] = [:]  // Cache: domain -> first resolved IP (for hosts file)
    private var dnsDiskCache: [String: [String]] = [:]  // Persistent cache: domain -> all resolved IPs
    private var orphanedServiceDomains: [String: [String]] = [:]  // Deleted service name -> its domains (for hosts reconstruction)
    private(set) var routeEpoch: UInt64 = 0  // Incremented by removeAllRoutes — lets in-flight applies detect preemption
    /// How many `removeAllRoutes` run now; no restore starts while one does.
    private var removingAll = 0
    /// When `localGateway` was last detected; set by tests to stand in for a fresh detection.
    var gatewayDetectedAt: Date?
    private var lastInterfaceReroute: Date?
    /// The `lastUpdate` a `removeAllRoutes` wrote, which is no apply (see the duplicate check
    /// in checkVPNStatus).
    private var lastTeardownAt: Date?
    /// A re-route (interface change or Tailscale profile change) that was NEEDED but
    /// couldn't run when it was detected — the route-operation gate was held (e.g. by a
    /// concurrent DNS refresh), the 10s cooldown was active, or no gateway/helper was
    /// ready yet. Latched here so the re-route is NEVER lost: once vpnInterface /
    /// lastTailscaleSelfFingerprint advance in checkVPNStatus the change condition can
    /// never re-fire, so this flag is the only thing that carries the need forward and
    /// closes the silent-leak window. Decided by the pure RerouteDecider; drained by
    /// scheduleRerouteRetry(). Cleared on a successful re-route and on VPN disconnect.
    var pendingReroute = false
    var pendingRerouteReason: String?
    private var lastTailscaleSelfFingerprint: String?
    /// Reconnect settle gate. The moment a VPN tunnel (re)appears is exactly when its client is
    /// most fragile — GlobalProtect re-checks its gateway route repeatedly for the first half
    /// minute after a restore, and a full apply fired into that window (hundreds of broadcast
    /// route events) knocked the tunnel straight back down, turning one external drop into a
    /// minutes-long flap loop (three drops in as many minutes, each seconds after our batch).
    /// Bypass routes are KEPT across a drop, so there is no urgency to re-apply: wait for the
    /// tunnel to hold before touching the kernel. A drop during the wait cancels the pending
    /// apply and counts a deferral, so a flap storm coalesces into ONE apply once things hold;
    /// after `ReconnectSettle.maxDeferrals` the delay shortens so we can never starve — unless
    /// apply-kill strikes are on the board (below), which override the collapse on purpose.
    private var reconnectSettleTask: Task<Void, Never>? {
        // The dropdown's WAITING / HELD BACK state lives exactly as long as the task does.
        didSet { if reconnectSettleTask == nil { pendingReconnectApply = nil } }
    }
    private var reconnectDeferrals = 0
    /// An apply that could not run because the router could not be read with the VPN up. No later
    /// status pass would bring it back by itself (each sees "was connected, still is"), so the
    /// first one that reads the router runs it again (`runMissedApply`).
    struct MissedApply: Equatable {
        /// False once the user asked for it (launch, Refresh, a config change): auto-apply off
        /// does not cancel it, and what the lists no longer want goes at once.
        var automatic: Bool
        var since: Date
        /// The user was told. VPN Only's blocks stop waiting for this apply then.
        var reported = false
        /// A Refresh: every route is written again, also one the app believes is in place.
        var forceReassert = false
    }
    private(set) var missedApply: MissedApply?
    /// Counts Remove All Routes. A rebuild takes the routes out before it applies, so
    /// `routeEpoch` moves by its own hand; this tells it that the user cleared them meanwhile.
    private var routeClears: UInt64 = 0
    /// How long a missed apply stays quiet: a router that answers on the next pass is no news.
    static let missedApplyReportDelay: TimeInterval = 25
    /// Whether the missed apply still has to run: turning auto-apply off cancels a connect's.
    private var missedApplyStands: Bool {
        guard let missedApply else { return false }
        return !missedApply.automatic || config.autoApplyOnVPN
    }
    /// Apply-kill backoff (the resonance breaker). `lastKernelBurstAt` is stamped by the two
    /// batch funnels and the guarded per-app calls every kernel write goes through; a VPN drop detected within
    /// `ReconnectSettle.killWindow` of it counts a strike, and each strike doubles the next
    /// settle delay. Deferrals count drops DURING the wait (apply is the victim); strikes
    /// count drops AFTER the apply (apply is the suspected cause) — opposite responses.
    private var applyKillStrikes = 0
    private var lastApplyKillAt: Date?
    private var lastKernelBurstAt: Date?
    /// When the VPN last went from disconnected to connected. The periodic DNS refresh keeps
    /// clear of the `ReconnectSettle.refreshCalmWindow` that follows it.
    private var lastVPNConnectAt: Date?
    /// When the tunnel last came back within one pass, so that the drop was not reported. As
    /// fragile as a new one, but no reconnect for the DNS refresh or the strikes.
    private var tunnelReturnedAt: Date?
    /// When the config was last saved while the VPN was down. Such an edit (a domain toggled
    /// off, a new one added) has not reached the kernel yet, so the next reconnect must run
    /// the full apply even though the installed routes look fresh. A save made while the VPN
    /// is up does not move it: that edit is applied by its own path, one entry at a time, and
    /// forcing a full re-apply on the next reconnect as well would bring back the burst of
    /// route writes the warm reconnect exists to avoid.
    private(set) var configChangedAt: Date?
    /// One-shot retry armed when the periodic refresh was deferred (see performDNSRefresh).
    private var dnsRefreshRetryTask: Task<Void, Never>?
    /// First-seen timestamps for routes that dropped out of the desired set during an
    /// auto-triggered apply (DNS rotation, mostly). See `orphanGraceDecision`.
    private var orphanFirstSeen: [String: Date] = [:]
    /// Set by a profile switch (`NetworkProfiles.swift`) or an import and cleared by the next
    /// commit: the old routes did not rotate out of DNS, the switch took them off the list, so
    /// that commit deletes them at once instead of keeping them under orphan grace.
    var listsSwitchedSinceCommit = false
    
    
    /// Set once in init from the SAME directory as `configURL`, so it follows the under-test
    /// redirect. It used to be a computed property that always resolved to the real Application
    /// Support path, which meant every `swift test` run read — and via saveDNSCache could write —
    /// the developer's live DNS cache. `configURL` was already fixed for exactly this reason; this
    /// was the same hole in a sibling property that never got the same treatment.
    private let dnsCacheURL: URL

    /// The wildcard route ledger's file, beside the config (and redirected under tests with it).
    let wildcardLedgerURL: URL
    /// The Routes method's ledger of per-app routes, beside the config (and redirected under tests
    /// with it). Never exported and never in a profile.
    let appRoutesLedgerURL: URL
    /// The entries the leading-dot migration rewrote that Status still lists, beside the config.
    /// Its own file, so an exported config never carries the note.
    let convertedEntriesURL: URL
    /// Entries the leading-dot migration rewrote and the user has not dismissed yet. Status
    /// shows them in one line, and `vpnb status` carries them.
    @Published private(set) var convertedEntries: [ConvertedEntry] = []
    /// Sends the one notification for a launch that rewrote entries; tests count the calls.
    var notifyConvertedEntries: @MainActor ([ConvertedEntry]) -> Void = {
        NotificationManager.shared.notifyEntriesConverted($0)
    }
    /// Always-on wildcard domains (see WildcardEngine).
    private(set) lazy var wildcards = WildcardEngine(manager: self, ledgerURL: wildcardLedgerURL)
    /// Per-app routing by the Routes method (see AppRoutesEngine).
    private(set) lazy var appRoutes = AppRoutesEngine(manager: self, ledgerURL: appRoutesLedgerURL,
                                                      helper: HelperManager.shared)
    
    /// Public accessor for UI to display detected DNS server
    var detectedDNSServerDisplay: String? {
        detectedDNSServer
    }
    
    // MARK: - Types (config model)
    // Config / RoutingMode / VPNType / ProxyConfig / DomainEntry / ServiceEntry now live at top
    // level in ConfigModel.swift (decoupled from this @MainActor class). These aliases preserve
    // the historical `RouteManager.X` spelling used across the codebase.
    typealias Config = VPNBypassCore.Config
    typealias RoutingMode = VPNBypassCore.RoutingMode
    typealias VPNType = VPNBypassCore.VPNType
    typealias ProxyConfig = VPNBypassCore.ProxyConfig
    typealias DomainEntry = VPNBypassCore.DomainEntry
    typealias ServiceEntry = VPNBypassCore.ServiceEntry
    
    struct ActiveRoute: Identifiable {
        let id = UUID()
        let destination: String
        let gateway: String
        let source: String // domain name or service name, or "*.suffix" for a learned route
        let timestamp: Date
    }

    /// A route the helper's forwarder learned for a wildcard. The apply paths compare the routes
    /// they want against `activeRoutes`, and none of them knows these addresses; each leaves them
    /// to WildcardEngine instead of taking them for stale ones.
    nonisolated static func isLearnedWildcardRoute(_ route: ActiveRoute) -> Bool {
        WildcardDomain.isWildcard(route.source)
    }

    /// A learned route: a wildcard's (`*.suffix`) or the Routes method's (`app:<uuid>`). The apply
    /// paths compare the routes they want against `activeRoutes` and none of them knows these
    /// addresses, so each leaves them to their engine instead of taking them for stale ones.
    nonisolated static func isLearnedRoute(_ route: ActiveRoute) -> Bool {
        isLearnedWildcardRoute(route) || AppRouteSource.isAppRoute(route.source)
    }

    /// `activeRoutes` without the learned routes: what an apply compares against.
    var listedRoutes: [ActiveRoute] { activeRoutes.filter { !Self.isLearnedRoute($0) } }
    
    struct LogEntry: Identifiable {
        let id = UUID()
        let timestamp: Date
        let level: LogLevel
        let message: String
        /// The control socket's lines say so on the Logs page (proposal 15 of #119).
        var source: LogSource = .app
        
        enum LogLevel: String {
            case info = "INFO"
            case success = "SUCCESS"
            case warning = "WARNING"
            case error = "ERROR"
        }
    }
    
    // MARK: - Private
    
    let configURL: URL
    private var refreshTimer: Timer?
    
    private init() {
        // Isolate the test suite from the user's real config: under XCTest, point at a
        // throwaway temp dir so saveConfig() (reached via setRoutingMode / the control
        // surface in tests) can never clobber ~/Library/.../VPNBypass/config.json.
        // NSClassFromString("XCTestCase") is the reliable signal under `swift test`
        // (the XCTest framework is linked into the test binary but not the app); the
        // env var is Xcode-only, so it's just a belt-and-suspenders fallback.
        let appDir: URL
        let underTests = NSClassFromString("XCTestCase") != nil
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        if underTests {
            appDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("VPNBypassTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            appDir = appSupport.appendingPathComponent("VPNBypass", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        configURL = appDir.appendingPathComponent("config.json")
        dnsCacheURL = appDir.appendingPathComponent("dns-cache.json")
        wildcardLedgerURL = appDir.appendingPathComponent("wildcard-routes.json")
        appRoutesLedgerURL = appDir.appendingPathComponent("app-routes.json")
        convertedEntriesURL = appDir.appendingPathComponent("converted-entries.json")
    }
    
    // MARK: - Public API
    
    func loadConfig() {
        hasLoadedConfig = true
        // Load DNS cache for faster startup / fallback
        loadDNSCache()
        loadConvertedEntries()
        // A catalogue file CI should have refused; its other services still load.
        for problem in ServiceCatalogue.problems {
            log(.error, "Service catalogue: \(problem)")
        }
        
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            isConfigLoadFailed = false
            log(.info, "Config file absent, using default config")
            config = Config()
            // Config's DECODER is the only place that derives the Direct and primary-VPN
            // system routes, so a brand-new install — which never decodes anything — had an
            // empty Rules route picker for its whole first session and only healed on the
            // next launch. Seed the same two routes here.
            seedSystemRoutesIfEmpty()
            ensurePrimaryVPNRoute()
            return
        }

        do {
            let data = try Data(contentsOf: configURL)
            let loaded = try JSONDecoder().decode(Config.self, from: data)
            let migration = loaded.migratingLeadingDotEntries()
            config = migration.config
            isConfigLoadFailed = false
            seedSystemRoutesIfEmpty()
            ensurePrimaryVPNRoute()
            mergeBuiltInServices()
            log(.info, "Config loaded")
            if !migration.migrated.isEmpty {
                // Listed before the config is saved, so a quit between the two cannot lose the
                // note; a name already listed is not returned again, so it is notified once.
                let changes = recordConvertedEntries(migration.migrated)
                // Saved at once, so the next load finds nothing to change and this logs once.
                saveConfig()
                log(.info, "Changed \(migration.migrated.joined(separator: ", ")) to the *.name form, which covers the name and every name under it")
                if !changes.isEmpty { notifyConvertedEntries(changes) }
            }
        } catch {
            isConfigLoadFailed = true
            log(.error, "Failed to load config from \(configURL.path): \(error.localizedDescription). Preserving file on disk.")
            // The latch below blocks every save and every route application, so without this
            // the menu bar shows a healthy app that quietly enforces nothing — the same trap
            // the helper-not-ready notification exists to close.
            NotificationManager.shared.notifyEnforcementFailed(
                reason: String(localized: "Your configuration file could not be read, so no routes are being enforced. It has been left untouched at ~/Library/Application Support/VPNBypass/config.json — repair it, or import a saved configuration from Settings.")
            )
        }
    }
    
    /// Merge built-in service definitions with the user's saved config.
    /// Preserves the user's enabled/disabled state while updating domains,
    /// ipRanges, and names from the latest source code definitions.
    /// Also adds any new built-in services that didn't exist when the user last saved.
    /// The domains the user added to a built-in service (`builtInServiceExtras`) follow the
    /// shipped ones, so they survive this reset; the shipped list stays authoritative for its
    /// own entries.
    private func mergeBuiltInServices(autoSave: Bool = true) {
        let defaults = Config.defaultServices
        let savedById = Dictionary(uniqueKeysWithValues: config.services.map { ($0.id, $0) })
        let defaultById = Dictionary(uniqueKeysWithValues: defaults.map { ($0.id, $0) })
        
        var merged: [ServiceEntry] = []
        var updated = 0
        var added = 0
        
        // Walk the default list to preserve ordering from source code
        for builtIn in defaults {
            let domains = Self.domains(of: builtIn, extras: config.builtInServiceExtras[builtIn.id])
            if let saved = savedById[builtIn.id] {
                let domainsChanged = Set(saved.domains) != Set(domains)
                let ipRangesChanged = Set(saved.ipRanges) != Set(builtIn.ipRanges)
                if domainsChanged || ipRangesChanged || saved.name != builtIn.name {
                    updated += 1
                }
                merged.append(ServiceEntry(
                    id: builtIn.id,
                    name: builtIn.name,
                    enabled: saved.enabled,
                    domains: domains,
                    ipRanges: builtIn.ipRanges
                ))
            } else {
                added += 1
                var fresh = builtIn
                fresh.domains = domains
                merged.append(fresh)
            }
        }
        
        // Keep any services from the saved config that aren't in defaults (future-proofing)
        for saved in config.services where defaultById[saved.id] == nil {
            merged.append(saved)
        }

        // A built-in service this version added or renamed can have the name of one of the
        // user's custom services. Both would route under that one name, so the built-in one
        // stays off until the custom one is renamed; the custom one keeps its name and routes.
        var switchedOff = 0
        for i in merged.indices where merged[i].enabled {
            guard let custom = ServiceNameClash.customServiceHolding(nameOf: merged[i], in: merged) else { continue }
            merged[i].enabled = false
            switchedOff += 1
            log(.warning, "\(merged[i].name) turned off: your custom service \(custom.name) has the same name. Rename it to turn \(merged[i].name) on.")
        }

        if updated > 0 || added > 0 || switchedOff > 0 {
            config.services = merged
            if autoSave {
                saveConfig()
            }
            if updated > 0 { log(.info, "Updated \(updated) built-in service(s) with latest definitions") }
            if added > 0 { log(.info, "Added \(added) new built-in service(s)") }
        } else if config.services.count != merged.count {
            config.services = merged
            if autoSave {
                saveConfig()
            }
        }
    }
    
    /// The local-hop secret every proxy listener demands, minted and persisted on first
    /// use so the listener and the generated exports agree on it across restarts.
    @discardableResult
    func ensureLocalProxySecret() -> String {
        if let existing = config.localProxySecret, !existing.isEmpty { return existing }
        let minted = Config.makeLocalProxySecret()
        config.localProxySecret = minted
        saveConfig()
        return minted
    }

    func saveConfig() {
        guard !isConfigLoadFailed else {
            log(.warning, "Config save blocked: config.json failed to load and is preserved on disk")
            return
        }
        do {
            try saveConfigThrowing()
        } catch {
            log(.error, "Failed to save configuration: \(error.localizedDescription)")
        }
        // A wildcard added, removed or switched, or the mode changed: the helper's list follows.
        wildcards.requestSync()
        // A list rule added, removed or moved, the mode or the pinning setting changed: the
        // blocklist section follows, and is not written when it would not change.
        requestBlockedHostsSync()
        endPauseIfConfigForbidsIt()
        // A Country or Site rule that has no list yet (added from the CLI, imported) gets it now.
        refreshGeoDataIfNeeded()
    }

    /// - Parameter recoveringFromLoadFailure: set only by `importConfig`, which is replacing an
    ///   unreadable config.json. It bypasses the save block WITHOUT clearing the latch, so the
    ///   daily backup — which copies FROM the on-disk config.json — still skips itself and does
    ///   not overwrite the last known-good `config.json.bak` with the corruption being escaped.
    /// - Parameter isBookkeeping: the app noting what it saw (a name's failed refreshes), not a
    ///   settings change: it leaves the outside-change footer and the reconnect re-apply alone.
    func saveConfigThrowing(recoveringFromLoadFailure: Bool = false, isBookkeeping: Bool = false) throws {
        guard recoveringFromLoadFailure || !isConfigLoadFailed else {
            log(.warning, "Config save blocked: config.json failed to load and is preserved on disk")
            throw NSError(domain: "VPNBypass", code: 1001, userInfo: [NSLocalizedDescriptionKey: "Configuration save blocked due to load failure"])
        }

        // Daily backup - overwrite if older than 24 hours. Best-effort on purpose: the
        // backup is a convenience, and letting it fail the save would lose the user's
        // actual change over a stale copy.
        do {
            try createDailyBackupIfNeededThrowing()
        } catch {
            log(.warning, "Daily config backup skipped: \(error.localizedDescription)")
        }

        let encoder = JSONEncoder()
        let data = try encoder.encode(config)

        let dir = configURL.deletingLastPathComponent()
        let tempURL = dir.appendingPathComponent("config.json.tmp-\(UUID().uuidString)")
        // Every throw below leaves the temp behind otherwise, and these accumulate in
        // ~/Library/Application Support/VPNBypass/ forever.
        defer { try? FileManager.default.removeItem(at: tempURL) }

        // Create the temp file 0600 in one step. Writing first and chmod'ing after leaves a
        // window where a file holding localProxySecret and proxy passwords is umask-default
        // 0644 inside a 0755 directory. `replaceItemAt` then keeps the DESTINATION's mode,
        // not the source's, so the mode that matters is the one set after the replace.
        guard FileManager.default.createFile(
            atPath: tempURL.path, contents: data, attributes: [.posixPermissions: 0o600]
        ) else {
            throw NSError(domain: "VPNBypass", code: 1002,
                          userInfo: [NSLocalizedDescriptionKey: "Could not create the temporary config file"])
        }

        if FileManager.default.fileExists(atPath: configURL.path) {
            _ = try FileManager.default.replaceItemAt(configURL, withItemAt: tempURL)
        } else {
            try FileManager.default.moveItem(at: tempURL, to: configURL)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
        if isBookkeeping {
            log(.info, "Config saved")
            return
        }
        if !isVPNConnected { configChangedAt = Date() }
        if !ControlOrigin.isControlSocket {
            lastOutsideChange = nil
            appSaveCount &+= 1
        }

        log(.info, "Config saved")
    }

    /// Ensure Rules has a real, persisted route for the primary VPN, the way `Config.derive()`
    /// already does for every config that has been decoded from disk. A nil selector is the
    /// legacy representation of the same thing, so an existing "Corporate VPN" counts.
    ///
    /// Called only from `loadConfig()`. It used to run from the VPN-status path, which the
    /// 30s refresh timer drives (VPNBypassApp.swift:289) — so a user who deleted this route
    /// got it back, plus a config.json write, every half minute with no way to decline.
    @discardableResult
    func ensurePrimaryVPNRoute() -> Bool {
        guard !isConfigLoadFailed else { return false }
        let hasPrimaryVPN = config.routes.contains {
            $0.egress == .vpnDefault
                && ($0.vpnSelector == nil || $0.vpnSelector?.kind == .primary)
        }
        guard !hasPrimaryVPN else { return false }

        config.routes.append(Route(
            name: "Primary VPN",
            egress: .vpnDefault,
            vpnSelector: VPNSelector(kind: .primary)
        ))
        saveConfig()
        return true
    }

    /// Populate the two auto-created system routes (Direct + the primary VPN) when a config
    /// has none. Mirrors `Config.derive()`, which only ever runs inside `Config.init(from:)`.
    private func seedSystemRoutesIfEmpty() {
        guard config.routes.isEmpty else { return }
        let derived = Config.derive(
            domains: config.domains, services: config.services, mode: config.routingMode,
            inverseDomains: config.inverseDomains, proxy: config.proxyConfig, apps: config.bypassApps
        )
        config.routes = derived.routes
        config.rules = derived.rules
        config.defaultRouteId = derived.defaultRouteId
        config.proxyConfig.routeId = derived.routes.first { $0.egress == .proxySOCKS5 }?.id
    }
    
    private func createDailyBackupIfNeededThrowing() throws {
        guard !isConfigLoadFailed else { return }
        let backupURL = configURL.deletingLastPathComponent().appendingPathComponent("config.json.bak")
        
        // Check if backup exists and is less than 24 hours old
        if let attrs = try? FileManager.default.attributesOfItem(atPath: backupURL.path),
           let modDate = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(modDate) < 86400 {
            return // Backup is recent enough
        }
        
        // Create/overwrite backup safely
        if FileManager.default.fileExists(atPath: configURL.path) {
            let dir = configURL.deletingLastPathComponent()
            let tempBackupURL = dir.appendingPathComponent("config.json.bak.tmp-\(UUID().uuidString)")
            
            try FileManager.default.copyItem(at: configURL, to: tempBackupURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempBackupURL.path)
            
            let attrs = try FileManager.default.attributesOfItem(atPath: tempBackupURL.path)
            guard let permissions = attrs[.posixPermissions] as? NSNumber, permissions.uint16Value == 0o600 else {
                try? FileManager.default.removeItem(at: tempBackupURL)
                throw NSError(domain: "VPNBypass", code: 1003, userInfo: [NSLocalizedDescriptionKey: "Failed to verify 0600 permissions on temporary backup file"])
            }

            if FileManager.default.fileExists(atPath: backupURL.path) {
                _ = try FileManager.default.replaceItemAt(backupURL, withItemAt: tempBackupURL)
            } else {
                try FileManager.default.moveItem(at: tempBackupURL, to: backupURL)
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
            log(.info, "Daily config backup created")
        }
    }
    
    // MARK: - DNS Disk Cache
    
    private func loadDNSCache() {
        // A missing cache is normal (first run) — stay silent. A present-but-corrupt
        // cache should surface, otherwise the fast-start / preserve-cached-IPs safety
        // nets that read it silently degrade with no way to notice.
        guard FileManager.default.fileExists(atPath: dnsCacheURL.path) else { return }
        do {
            let data = try Data(contentsOf: dnsCacheURL)
            dnsDiskCache = try JSONDecoder().decode([String: [String]].self, from: data)
        } catch {
            log(.warning, "DNS cache unreadable/corrupt, ignoring: \(error.localizedDescription)")
        }
    }

    private func saveDNSCache() {
        do {
            let data = try JSONEncoder().encode(dnsDiskCache)
            try data.write(to: dnsCacheURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dnsCacheURL.path)
        } catch {
            log(.error, "Failed to persist DNS cache: \(error.localizedDescription)")
        }
    }
    
    // MARK: - Import/Export Config
    
    func exportConfig() -> URL? {
        // Never write credentials into the shareable export (see sanitizedForExport).
        let exportData = ExportData(
            version: "2.0",
            exportDate: Date(),
            config: config.sanitizedForExport()
        )
        
        guard let data = try? JSONEncoder().encode(exportData) else {
            log(.error, "Failed to encode config for export")
            return nil
        }
        
        let tempDir = FileManager.default.temporaryDirectory
        let exportURL = tempDir.appendingPathComponent("VPNBypass-Config-\(formattedDate()).json")
        
        do {
            try data.write(to: exportURL)
            log(.success, "Config exported successfully")
            return exportURL
        } catch {
            log(.error, "Failed to write export file: \(error.localizedDescription)")
            return nil
        }
    }
    
    /// Why the last `importConfig` saved nothing, when the app can say it in the user's words;
    /// nil after an import that worked or failed for a reason with no such line.
    private(set) var lastImportRefusal: String?

    func importConfig(from url: URL) -> Bool {
        lastImportRefusal = nil
        do {
            let data = try Data(contentsOf: url)
            let exportData = try JSONDecoder().decode(ExportData.self, from: data)
            // Old ".example.com" entries become "*.example.com" first, so the clash check
            // below sees the names the routes will carry.
            let migration = exportData.config.migratingLeadingDotEntries()

            // A custom service sharing its name with another service or a Bypass list entry
            // would share its routes too (see ServiceNameClash). Refuse the file whole, before
            // anything changes, rather than load it and guess which one to rename.
            if let found = ServiceNameClash.firstInImport(migration.config) {
                let refusal = found.clash.importMessage(service: found.service)
                lastImportRefusal = refusal
                log(.error, "Config not imported: \(refusal)")
                return false
            }

            // Save previous state for transactional rollback
            let previousConfig = config
            let previousLoadFailed = isConfigLoadFailed
            let previousDiskData: Data?
            let previousDiskPermissions: UInt16?
            if FileManager.default.fileExists(atPath: configURL.path) {
                previousDiskData = try Data(contentsOf: configURL)
                let attributes = try FileManager.default.attributesOfItem(atPath: configURL.path)
                previousDiskPermissions = (attributes[.posixPermissions] as? NSNumber)?.uint16Value
            } else {
                previousDiskData = nil
                previousDiskPermissions = nil
            }

            config = migration.config
            mergeBuiltInServices(autoSave: false)
            if !migration.migrated.isEmpty {
                log(.info, "Changed \(migration.migrated.joined(separator: ", ")) to the *.name form, which covers the name and every name under it")
            }

            // Keep the latch SET across the write. Clearing it here to get past the save guard
            // also defeated the backup guard, so recovering from a corrupt config.json copied
            // that corruption over config.json.bak — destroying the user's only other copy with
            // the one action they take to recover. The latch is cleared once the write lands.
            do {
                try saveConfigThrowing(recoveringFromLoadFailure: true)
                isConfigLoadFailed = false
            } catch {
                // Rollback in-memory state
                config = previousConfig
                isConfigLoadFailed = previousLoadFailed

                // Roll back on-disk state, including restoring a previously missing file.
                do {
                    try restoreConfigOnDisk(data: previousDiskData, permissions: previousDiskPermissions)
                } catch {
                    log(.error, "Failed to restore previous config.json on disk: \(error.localizedDescription)")
                }

                log(.error, "Failed to persist imported config: \(error.localizedDescription)")
                return false
            }
            // Listed only once the import is saved: a rejected import leaves the note as it was.
            recordConvertedEntries(migration.migrated)
            // An import can bring a GeoIP or GeoSite rule whose list is not on this Mac: fetch it now,
            // as saveConfig does for any other change (an import saves without it).
            refreshGeoDataIfNeeded()
            // The list rules it brings or takes away, as saveConfig does too.
            requestBlockedHostsSync()

            // An import replaces what a pause was taken on; the apply below is its own.
            if isPaused { endPause(reason: "a configuration was imported", apply: false) }

            log(.success, "Config imported: \(exportData.config.domains.count) domains, \(exportData.config.services.filter { $0.enabled }.count) services enabled")

            // The imported lists replace the old ones, so the next commit deletes the old routes
            // at once. A rebuild that must wait for the running operation is not dropped.
            listsSwitchedSinceCommit = true
            if !isVPNConnected { Task { await releaseBlocksIfUnwanted() } }
            applyRoutingModeChange()
            DNSLookupsMonitor.shared.followConfig()

            return true
        } catch {
            log(.error, "Failed to import config: \(error.localizedDescription)")
            return false
        }
    }

    private func restoreConfigOnDisk(data: Data?, permissions: UInt16?) throws {
        let fileManager = FileManager.default

        guard let data else {
            if fileManager.fileExists(atPath: configURL.path) {
                try fileManager.removeItem(at: configURL)
            }
            return
        }

        let directory = configURL.deletingLastPathComponent()
        let rollbackURL = directory.appendingPathComponent("config.json.rollback-\(UUID().uuidString)")
        // Never restore a looser mode than we enforce. A config that was somehow 0644 must
        // come back 0600, the same way every save tightens it (GHSA-gm4h-95p9-9w7v).
        let restoredPermissions: UInt16 = min(permissions ?? 0o600, 0o600)

        try data.write(to: rollbackURL, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: restoredPermissions], ofItemAtPath: rollbackURL.path)

        let attributes = try fileManager.attributesOfItem(atPath: rollbackURL.path)
        guard let actualPermissions = (attributes[.posixPermissions] as? NSNumber)?.uint16Value,
              actualPermissions == restoredPermissions else {
            throw NSError(
                domain: "VPNBypass",
                code: 1004,
                userInfo: [NSLocalizedDescriptionKey: "Failed to verify restored config file permissions"]
            )
        }

        if fileManager.fileExists(atPath: configURL.path) {
            _ = try fileManager.replaceItemAt(configURL, withItemAt: rollbackURL)
        } else {
            try fileManager.moveItem(at: rollbackURL, to: configURL)
        }
        try fileManager.setAttributes([.posixPermissions: restoredPermissions], ofItemAtPath: configURL.path)
    }
    
    struct ExportData: Codable {
        let version: String
        let exportDate: Date
        let config: Config
    }
    
    private func formattedDate() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        return formatter.string(from: Date())
    }
    
    // MARK: - Process Helper
    
    /// Runs a process asynchronously on a background thread with timeout to prevent UI freezing
    /// `route -n get <destination>` without the child process: the same RTM_GET, answered by
    /// the kernel over a routing socket (see RouteKernel.lookup). Off the main actor because
    /// the reply wait can block up to its timeout.
    private func routeLookupAsync(_ destination: String) async -> RouteKernel.RouteLookup? {
        await withCheckedContinuation { continuation in
            vpnBypassProcessQueue.async {
                continuation.resume(returning: RouteKernel.lookup(destination))
            }
        }
    }

    func runProcessAsync(
        _ executablePath: String,
        arguments: [String] = [],
        timeout: TimeInterval = 5.0
    ) async -> (output: String, exitCode: Int32)? {
        if let override = runProcessOverrideForTests { return await override(executablePath, arguments) }
        // Use dedicated queue to avoid GCD thread pool exhaustion
        return await withCheckedContinuation { continuation in
            vpnBypassProcessQueue.async {
                let result = DNSResolver.runProcessSyncSafe(executablePath, arguments: arguments, timeout: timeout)
                continuation.resume(returning: result)
            }
        }
    }
    
    /// Single-flight gate for `checkVPNStatusCore`. The core awaits freely (detection passes,
    /// a 1.5s flap recheck, route teardown), and it is triggered from several sources at once
    /// during churn — the path monitor, the process poller, refreshStatus. Overlapping runs
    /// each captured the same `wasVPNConnected` and each committed the same transition:
    /// observed live as THREE "VPN disconnected" teardowns and three notifications for one
    /// disconnect, four seconds apart. One run at a time; anything that fires mid-run queues
    /// exactly one trailing re-check so a state change during the run is never missed.
    private(set) var vpnStatusCheckInFlight = false
    private var vpnStatusRecheckQueued = false

    func checkVPNStatus() async {
        if vpnStatusCheckInFlight {
            vpnStatusRecheckQueued = true
            return
        }
        vpnStatusCheckInFlight = true
        defer { vpnStatusCheckInFlight = false }
        repeat {
            vpnStatusRecheckQueued = false
            await checkVPNStatusCore()
        } while vpnStatusRecheckQueued
    }

    private func checkVPNStatusCore() async {
        // A timed pause whose time passed while the Mac slept ends here, after this pass has
        // read the VPN's state, so the Resume apply sees a fresh tunnel and waits as it should.
        defer { endPauseIfExpired() }
        let wasVPNConnected = isVPNConnected
        let oldInterface = vpnInterface
        // Captured BEFORE re-detection below overwrites it, so a same-interface gateway change is
        // detectable at all — see `gatewayChanged` further down.
        let oldVPNGateway = vpnGateway
        let oldTailscaleFingerprint = lastTailscaleSelfFingerprint

        // Use scutil to detect VPN interfaces with IPv4 addresses
        var (connected, interface, detectedType) = await detectVPNInterface()

        // Guard against transient VPN interface flaps: if VPN was connected but
        // now appears disconnected, recheck after a short delay before committing.
        // NWPathMonitor and ifconfig can momentarily miss the interface during
        // network transitions, causing spurious disconnect→reconnect notifications.
        if wasVPNConnected && !connected {
            do {
                try await Task.sleep(nanoseconds: 1_500_000_000)
                let (recheckConnected, recheckInterface, recheckType) = await detectVPNInterface()
                if recheckConnected {
                    log(.info, "VPN flap suppressed — interface reappeared after recheck")
                    tunnelReturnedAt = Date()
                    connected = recheckConnected
                    interface = recheckInterface
                    detectedType = recheckType
                }
            } catch {
                // Cancelled during the flap-recheck window — skip the recheck rather
                // than running it a beat early on a torn-down detection pass.
            }
        }

        isVPNConnected = connected
        // Before the first await: a change released meanwhile must see that the tunnel is new.
        if connected && !wasVPNConnected { lastVPNConnectAt = Date() }
        vpnInterface = connected ? interface : nil
        vpnType = connected ? detectedType : nil
        let fetchedTailscaleFingerprint = isVPNConnected ? await currentTailscaleSelfFingerprintIfExitNode() : nil
        // Preserve last fingerprint if a single CLI read fails while VPN remains connected.
        let newTailscaleFingerprint = fetchedTailscaleFingerprint ?? (isVPNConnected ? oldTailscaleFingerprint : nil)
        lastTailscaleSelfFingerprint = newTailscaleFingerprint
        
        // Detect local gateway
        localGateway = await detectLocalGateway()
        gatewayDetectedAt = localGateway != nil ? Date() : nil

        // Detect VPN gateway (default route when VPN is connected)
        if connected {
            vpnGateway = await detectVPNGateway()
        } else {
            vpnGateway = nil
        }
        
        if isVPNConnected && !wasVPNConnected { lastVPNConnectAt = Date() }

        // Profiles per network: a network that belongs to another profile switches the lists
        // before anything below applies them. At a connect the settle-gated apply carries them.
        await updateNetworkProfile(justConnected: isVPNConnected && !wasVPNConnected)

        // "Until the VPN reconnects": this is the reconnect. The pause ends here only when the
        // routes can come back, and Resume's apply puts them back: through the settle gate,
        // after any apply or load that is running, even with auto-apply off, since resuming is
        // what the user asked for. With the helper not ready the pause holds, says why, and
        // ends on the first status pass that finds it ready.
        var resumedByReconnect = false
        if isVPNConnected, let pause = pauseState, pause.length == .untilReconnect,
           !wasVPNConnected || pause.reconnectedWaiting {
            if PauseGate.canResume(helperReady: HelperManager.shared.isHelperInstalled,
                                   configLoadFailed: isConfigLoadFailed) {
                endPause(reason: pause.reconnectedWaiting ? "the VPN reconnected and the helper is ready"
                                                          : "the VPN reconnected", apply: true)
                resumedByReconnect = true
                if !wasVPNConnected { NotificationManager.shared.notifyVPNConnected(interface: interface ?? "unknown") }
            } else if !pause.reconnectedWaiting {
                var waiting = pause
                waiting.reconnectedWaiting = true
                pauseState = waiting
                log(.warning, "The VPN reconnected, but the helper is not ready: staying paused until it is")
            }
        } else if !isVPNConnected, var pause = pauseState, pause.reconnectedWaiting {
            // The VPN dropped again before the helper was ready: back to waiting for a
            // reconnect, so the dropdown does not say the VPN is back.
            pause.reconnectedWaiting = false
            pauseState = pause
        }

        // Auto-apply routes when VPN connects (skip if already applying or recently applied)
        // Also skip if helper is not ready — no point attempting routes that will all fail.
        // Never while paused, nor when the reconnect just ended a pause: Resume applies.
        // A background refresh holding the route gate does not stop the apply: it can take a
        // minute, and the apply stops it when the settle wait ends (runSettledApply).
        if isVPNConnected && !wasVPNConnected && config.autoApplyOnVPN && !resumedByReconnect && !isPaused && !isLoading && (!isApplyingRoutes || backgroundRefreshHoldsGate) && HelperManager.shared.isHelperInstalled && !isConfigLoadFailed {
            let now = Date()
            let vpnLabel = "\(interface ?? "unknown") (\(detectedType?.rawValue ?? "unknown type"))"
            let lastApplyAt = lastRoutesFreshAt
            // Skip if routes were applied very recently (within 5 seconds) - prevents double-triggering
            // Not when the config changed since (a profile switch on this pass): that apply is
            // no duplicate, the lists are new.
            // Nor when `lastUpdate` is a teardown's: after a short drop in VPN Only or Custom the
            // routes are gone, and a skip here leaves them out until something else applies.
            if let lastUpdate = lastUpdate, now.timeIntervalSince(lastUpdate) < 5, lastUpdate != lastTeardownAt,
               (configChangedAt.map { $0 <= lastUpdate } ?? true) {
                log(.info, "Skipping duplicate route application (applied \(Int(now.timeIntervalSince(lastUpdate)))s ago)")
            } else if reconnectAction(onOldRouter: !destinationsOnOldRouter.isEmpty) == .reconcileOnly {
                // Warm Bypass reconnect: the routes were kept across the drop and are fresher
                // than the refresh interval, so there is nothing to write. Re-resolving DNS here
                // was the burst that kept knocking a fragile tunnel straight back down (see
                // ReconnectSettle.reconnectAction). reconcileMissingRoutes runs on this same
                // status pass and restores anything the kernel actually dropped.
                let ageMin = lastApplyAt.map { Int(now.timeIntervalSince($0) / 60) } ?? 0
                log(.success, "VPN connected via \(vpnLabel) — \(activeRoutes.count) bypass route(s) still installed (applied \(ageMin) min ago), nothing to re-apply")
                NotificationManager.shared.notifyVPNConnected(interface: interface ?? "unknown")
                reconnectSettleTask?.cancel()
                reconnectSettleTask = nil
                reconnectDeferrals = 0
            } else {
                // Settle gate: never fire the apply into the tunnel's fragile post-(re)connect
                // window — see reconnectSettleTask. The notification still goes out now (the
                // VPN *is* connected); only our kernel writes wait.
                applyKillStrikes = ReconnectSettle.effectiveStrikes(applyKillStrikes,
                                                                    lastStrikeAt: lastApplyKillAt,
                                                                    now: now)
                let delay: TimeInterval
                var reason = PendingReconnectApply.Reason.settling
                if let withheld = ReconnectSettle.withheldDelay(killStrikes: applyKillStrikes,
                                                                lastStrikeAt: lastApplyKillAt,
                                                                now: now) {
                    // Past the abstain threshold the apply is not slower, it is withheld until
                    // the strikes decay — until the tunnel has held for `strikeExpiry` without
                    // one. The task below sleeps exactly that long; a drop meanwhile cancels it
                    // and the next connect recomputes from the same, unmoved expiry.
                    delay = withheld
                    reason = .heldBack(strikes: applyKillStrikes)
                    log(.warning, "VPN connected via \(vpnLabel) — post-reconnect apply withheld: \(applyKillStrikes) suspected apply-kills; applying once the tunnel has held for \(Int(withheld / 60)) more min")
                } else {
                    delay = settleDelayOverrideForTests
                        ?? ReconnectSettle.delay(deferrals: reconnectDeferrals,
                                                 hasInstalledRoutes: !activeRoutes.isEmpty,
                                                 killStrikes: applyKillStrikes)
                    let backoffNote = applyKillStrikes > 0
                        ? " (backed off — \(applyKillStrikes) suspected apply-kill\(applyKillStrikes == 1 ? "" : "s"))"
                        : ""
                    log(.success, "VPN connected via \(vpnLabel) — applying routes in \(Int(delay))s once the tunnel settles\(backoffNote)")
                }
                NotificationManager.shared.notifyVPNConnected(interface: interface ?? "unknown")
                reconnectSettleTask?.cancel()
                let onlyForTheRouter = reconnectAction(onOldRouter: false) == .reconcileOnly
                reconnectSettleTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    guard !Task.isCancelled, let self else { return }
                    // The kept routes move only to a router that has been read long enough.
                    while self.config.routingMode == .bypass, !self.destinationsOnOldRouter.isEmpty,
                          !(self.newRouterHasHeld() && self.tunnelHasSettled()) {
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        guard !Task.isCancelled else { return }
                    }
                    // One odd router reading at the connect: the kept routes were right all along.
                    if onlyForTheRouter, self.localGateway != nil, self.missedApply == nil,
                       self.destinationsOnOldRouter.isEmpty, self.reconnectAction(onOldRouter: false) == .reconcileOnly {
                        self.reconnectSettleTask = nil
                        self.reconnectDeferrals = 0
                        return
                    }
                    await self.runSettledApply()
                }
                pendingReconnectApply = PendingReconnectApply(reason: reason, connectedAt: now,
                                                              appliesAt: now.addingTimeInterval(delay))
            }
        }
        
        // VPN interface switched, OR the Tailscale profile changed while the utun
        // stayed the same — either way the installed routes are now pinned to the wrong
        // egress and must be re-applied. The route-operation gate (held by a concurrent
        // DNS refresh) or the 10s cooldown can block the re-route; when it does we must
        // NOT drop it — vpnInterface / lastTailscaleSelfFingerprint already advanced
        // above, so `interfaceChanged` can never re-fire, and a dropped re-route becomes
        // a silent VPN leak. Instead we LATCH it (pendingReroute) and drain it via a
        // bounded retry. RerouteDecider is the single, pure authority for the
        // needed? / run-now? / defer? decision. Guarded by isVPNConnected so a latched
        // re-route is never acted on after the VPN is gone (the disconnect block below
        // clears the latch on the transition).
        // Paused, nothing is installed to re-point: Resume applies on whatever is current.
        let pinsChanged = await pinChangeIsConfirmed()
        let routerChanged = routerChangeIsConfirmed()
        if !isVPNConnected && !wasVPNConnected && routerChanged && config.autoApplyOnVPN {
            await removeRoutesOnOldRouter(destinationsOnOldRouter)
        } else if reconnectSettleTask == nil, tunnelHasSettled() {
            await removeRoutesOnOldRouter(leftoversOnOldRouter)
        }
        if isVPNConnected && !isPaused {
            let interfaceChanged = isVPNConnected && wasVPNConnected
                && interface != oldInterface && oldInterface != nil && interface != nil
            let tailscaleChanged = isVPNConnected && wasVPNConnected
                && interface == oldInterface
                && oldTailscaleFingerprint != nil && newTailscaleFingerprint != nil
                && oldTailscaleFingerprint != newTailscaleFingerprint
            // A local gateway AND a ready helper are both hard prerequisites for
            // actually installing routes; without either we can't re-route now but must
            // still latch (never drop) so it heals once they're available.
            let canApplyRoutes = localGateway != nil && HelperManager.shared.isHelperInstalled
            // Reason for logging; nil when this pass only drains an existing latch
            // (interfaceChanged / tailscaleChanged already false), in which case the
            // reason captured when the latch was set is reused.
            // Same interface, different next-hop. A tunnel that renegotiates keeps utunN but can
            // return on a new gateway; nothing else notices, because interfaceChanged compares
            // names and the DNS refresh only schedules destinations it does not already track. The
            // routes would stay pinned to a gateway that no longer exists.
            // Only a change of ADDRESS counts, never a change of NOTATION.
            //
            // detectVPNGateway returns the next-hop IP when it can read one and falls back to the
            // `iface:<name>` form when it cannot — so the same unchanged tunnel is reported as
            // "10.167.222.191" on one pass and "iface:utun9" on the next. Comparing those as
            // strings makes that flip look like a real gateway change, and the re-route it triggers
            // re-issues the ENTIRE route set: observed as `VPN gateway changed on utun9:
            // 10.167.222.191 → iface:utun9` followed immediately by `Adding 317 routes`, roughly
            // ten seconds after GlobalProtect reconnected — hundreds of route-change events fired
            // straight into the tunnel monitor that had just come up, which tore it down again.
            //
            // Both forms are only ever produced for the SAME interface, and `interface ==
            // oldInterface` is already required above, so when either side is the `iface:` fallback
            // the two are by construction the same gateway. Requiring both to be real addresses
            // means we act on a genuine next-hop change and ignore the notation flip.
            let gatewayChanged = isVPNConnected && wasVPNConnected
                && interface == oldInterface
                && Self.isRealGatewayChange(from: oldVPNGateway, to: vpnGateway)

            let rerouteReason: String? = interfaceChanged
                ? "VPN interface changed: \(oldInterface ?? "?") → \(interface ?? "?")"
                : (gatewayChanged
                    ? "VPN gateway changed on \(interface ?? "?"): \(oldVPNGateway ?? "?") → \(vpnGateway ?? "?")"
                    : (tailscaleChanged ? "Tailscale active account changed, refreshing routes"
                        : (routerChanged ? "The local router changed: moving the routes to \(localGateway ?? "?")"
                            : (pinsChanged ? "A VPN that a route is pinned to came up, went down or moved" : nil))))

            // A background refresh holding the route gate does not hold the re-route back: it
            // can resolve for a minute, and performReroute stops it before it applies. Custom
            // mode's refresh cannot be stopped, so there the re-route latches, as before.
            switch RerouteDecider.decide(
                interfaceChanged: interfaceChanged,
                tailscaleChanged: tailscaleChanged,
                pending: pendingReroute,
                isLoading: isLoading,
                isApplyingRoutes: isApplyingRoutes && !refreshYieldsToReroute,
                cooldownActive: rerouteCooldownActive(),
                hasGateway: canApplyRoutes,
                gatewayChanged: gatewayChanged || routerChanged || pinsChanged
            ) {
            case .reroute:
                if let rerouteReason { pendingRerouteReason = rerouteReason }
                log(.warning, pendingRerouteReason ?? "Re-routing through current gateway")
                await performReroute()
            case .latch where !(interfaceChanged || tailscaleChanged || gatewayChanged || pendingReroute):
                break   // only the router or a pin: the next pass still sees it
            case .latch:
                if let rerouteReason { pendingRerouteReason = rerouteReason }
                pendingReroute = true
                log(.info, "Re-route deferred (\(pendingRerouteReason ?? "pending")) — route op busy / cooldown / not ready; will retry until applied")
                scheduleRerouteRetry()
            case .none:
                break
            }
        }
        
        if !isVPNConnected && wasVPNConnected {
            log(.warning, "VPN disconnected (was: \(oldInterface ?? "unknown"))")
            // Apply-kill attribution: a drop this soon after our own kernel-write burst means
            // the burst most likely starved the VPN client's gateway-route read (the #65
            // signature). Count a strike so the NEXT post-reconnect apply waits exponentially
            // longer — without this, restore → apply → drop → restore re-arms the apply and
            // the loop self-sustains until the client gives up and logs out of its gateway.
            // The burst is CONSUMED by its strike (one strike per batch): a reconnect that
            // drops again during the settle wait fired no new writes, so blaming the same
            // burst twice would escalate the delay for a single incident. Drops with no
            // live burst stay attributed to the outside world.
            if let burstAt = lastKernelBurstAt,
               ReconnectSettle.isSuspectedApplyKill(dropAt: Date(), lastBurstAt: burstAt) {
                applyKillStrikes += 1
                lastApplyKillAt = Date()
                lastKernelBurstAt = nil
                log(.warning, "VPN dropped \(Int(Date().timeIntervalSince(burstAt)))s after our last route write — suspected apply-kill (strike \(applyKillStrikes)); backing off the next post-reconnect apply")
            }
            // The tunnel dropped during a settle wait: cancel the pending apply (routes are
            // kept, nothing is lost) and count the deferral so a long flap storm eventually
            // shortens the wait instead of starving forever.
            if reconnectSettleTask != nil {
                reconnectSettleTask?.cancel()
                reconnectSettleTask = nil
                reconnectDeferrals += 1
                log(.info, "Settle-gated apply cancelled — VPN dropped during the wait (deferral \(reconnectDeferrals))")
            }
            missedApply = nil
            cancelAllRetries()
            // Drop any latched re-route and stop its retry chain — there's nothing to
            // re-route once the VPN is gone. Prevents an orphaned retry Task and a
            // double-apply on the way out.
            pendingReroute = false
            pendingRerouteReason = nil
            rerouteRetryTask?.cancel()
            rerouteRetryTask = nil
            // Remove only what actually went stale.
            //
            // In Bypass mode every route egresses via the LOCAL gateway, so a VPN disconnect leaves
            // them all still correct — those destinations were already going direct and continue to.
            // Tearing the whole set down and rebuilding it on reconnect was the dominant source of
            // churn once a tunnel started flapping: 15 disconnects produced 8 full 342-route
            // rebuilds in one day here, and each rebuild fires hundreds of kernel route-change
            // events that the VPN client then reacts to — feeding the very instability that caused
            // the disconnect. Keeping the still-valid routes means a reconnect finds them already
            // correct and costs zero mutations.
            //
            // VPN Only keeps the full teardown: its catch-alls are leak-critical and its listed
            // destinations point at a gateway that is now gone, so there is nothing worth keeping.
            var keptCount = 0
            var failedCount = 0
            if config.routingMode == .bypass {
                let stale = Self.vpnBoundDestinations(
                    activeRoutes: activeRoutes,
                    localGateway: localGateway,
                    catchAlls: RouteCompiler.catchAllDestinations
                )
                if stale.isEmpty {
                    log(.info, "VPN gone; \(activeRoutes.count) bypass route(s) still egress the local gateway — keeping them")
                    keptCount = activeRoutes.count
                } else {
                    log(.info, "VPN gone; removing \(stale.count) VPN-bound route(s), keeping \(activeRoutes.count - stale.count) local-gateway route(s)")
                    let result = await removeRoutesBatchVia(stale)
                    let removed = Set(stale).subtracting(result.failedDestinations)
                    activeRoutes.removeAll { removed.contains($0.destination) }
                    failedCount = result.failedDestinations.count
                    keptCount = activeRoutes.count - failedCount
                }
            } else {
                await tearDownAfterDrop()
                // Whatever teardown retained is a genuine failed removal (see removeAllRoutes).
                failedCount = activeRoutes.count
            }
            clearRouteCheck()
            lastTailscaleSelfFingerprint = nil
            vpnGateway = nil
            // Notify after cleanup so the notification reflects the ACTUAL state — and names
            // kept-by-design separately from failed-removal.
            NotificationManager.shared.notifyVPNDisconnected(wasInterface: oldInterface,
                                                             routesKept: keptCount,
                                                             routesFailed: failedCount,
                                                             addressesBlocked: blockedDestinations.count)
        }

        // Blocks wait for the apply that replaces them. When none is coming (auto-apply off, the
        // apply skipped or refused, or it ran and left some out), they go now: the VPN is up, so
        // holding them back only keeps the sites unreachable.
        runMissedApply()
        await retryUnroutedAddresses()
        await releaseBlocksIfNoApplyComing(applyPending: reconnectSettleTask != nil || pendingModeApply != nil || (missedApplyStands && missedApply?.reported == false))
    }

    /// The release above, apart so a test can say whether a settle-gated apply is pending.
    /// While one is (the settle wait, or an apply held back by apply-kill strikes, #106), the
    /// blocks stay: releasing them is a write burst into the fragile window the gate protects,
    /// and the apply replaces them anyway.
    func releaseBlocksIfNoApplyComing(applyPending: Bool) async {
        guard isVPNConnected, !blockedRoutes.isEmpty, !applyPending, !isApplyingRoutes, !isLoading else { return }
        await releaseBlocks(replacedBy: Set(activeRoutes.map(\.destination)),
                            only: blockedDestinations.subtracting(heldForTheirRoute),
                            reason: "the VPN is back and no apply is pending")
    }

    /// Teardown after a committed VPN drop in VPN Only and Custom. With the block setting on in
    /// VPN Only, the listed addresses get their blocks FIRST, then everything else goes: the
    /// catch-alls, and any listed address the helper could not block.
    func tearDownAfterDrop() async {
        await blockListedAddresses()
        await removeAllRoutes(keepingBlocked: true)
    }

    /// Swaps VPN Only's listed routes for blocks through the helper (idea 7). The listed routes
    /// point at a tunnel that is gone, so without this their sites load over the normal
    /// connection, which is what a VPN Only user picked the mode to avoid.
    ///
    /// What gets blocked: every tracked address that is not a catch-all, plus anything an
    /// in-flight apply pushed but has not committed (`pendingKernelAdds`), which teardown would
    /// otherwise delete by destination. That includes a block an in-flight reconnect apply
    /// already replaced, so it is blocked again. Learned wildcard routes are left to the
    /// wildcard engine, which stops with the routes. IPv4 only, and only addresses the app
    /// resolved: a site reached over IPv6 or through a lookup that skips the app is not held.
    func blockListedAddresses() async {
        guard config.routingMode == .vpnOnly, config.blockListedWhenVPNDown, !isShuttingDown,
              HelperManager.shared.isHelperInstalled || addBlockRoutesBatchOverrideForTests != nil else { return }
        let catchAlls = RouteCompiler.catchAllDestinations
        var wanted: [ActiveRoute] = activeRoutes.filter {
            !catchAlls.contains($0.destination) && !Self.isLearnedRoute($0)
        }
        let tracked = Set(wanted.map(\.destination))
        for dest in pendingKernelAdds.sorted() where !catchAlls.contains(dest) && !tracked.contains(dest) {
            let source = blockedRoutes.first { $0.destination == dest }?.source ?? "pending-block"
            wanted.append(ActiveRoute(destination: dest, gateway: "", source: source, timestamp: Date()))
        }
        let destinations = Array(Set(wanted.map(\.destination))).sorted()
        guard !destinations.isEmpty else { return }
        // A block that a DNS refresh replaced with a route: if the new block fails, the teardown
        // must see the route.
        blockedRoutes.removeAll { tracked.contains($0.destination) }
        let result = await addBlockRoutesBatchVia(destinations)
        let blocked = Set(destinations).subtracting(result.failedDestinations)
        let already = blockedDestinations
        blockedRoutes += wanted.filter { blocked.contains($0.destination) && !already.contains($0.destination) }
        activeRoutes.removeAll { blocked.contains($0.destination) }
        pendingKernelAdds.subtract(blocked)
        if result.failedDestinations.isEmpty {
            log(.warning, "VPN down: \(blocked.count) listed address(es) blocked until the VPN returns")
        } else {
            log(.warning, "VPN down: \(blocked.count) listed address(es) blocked, \(result.failedDestinations.count) could not be blocked and are removed instead (\(result.error ?? "no reason given"))")
        }
        // A quit, the setting, the mode or the list can change during the batch above; a
        // release that ran then found no records, so these would outlive it.
        if isShuttingDown {
            await releaseBlocks(reason: "quitting")
        } else {
            await releaseBlocksIfUnwanted()
        }
    }

    /// Takes blocks out. Those in `replacedBy` are gone already: an install over a block
    /// replaces it (`RouteKernel.installStep`). The rest are removed; a failed removal keeps
    /// its record so a later pass, teardown or the startup sweep can still remove it.
    func releaseBlocks(replacedBy replaced: Set<String> = [], only: Set<String>? = nil, reason: String) async {
        let candidates = blockedRoutes.filter { only?.contains($0.destination) ?? true }
        guard !candidates.isEmpty else { return }
        // A DNS refresh adds single addresses over their blocks, so a route in place counts too.
        let toRemove = Array(Set(candidates.map(\.destination)).subtracting(replaced)
            .subtracting(activeRoutes.map(\.destination))).sorted()
        var failed: Set<String> = []
        if !toRemove.isEmpty {
            if HelperManager.shared.isHelperInstalled || removeRoutesBatchOverrideForTests != nil {
                let result = await removeRoutesBatchVia(toRemove)
                failed = (result.error != nil && result.failedDestinations.isEmpty)
                    ? Set(toRemove) : Set(result.failedDestinations)
            } else {
                failed = Set(toRemove)
            }
        }
        let released = Set(candidates.map(\.destination)).subtracting(failed)
        blockedRoutes.removeAll { released.contains($0.destination) }
        if failed.isEmpty {
            log(.info, "Released \(released.count) block(s): \(reason)")
        } else {
            log(.warning, "Released \(released.count) block(s) (\(reason)); \(failed.count) could not be removed and stay listed for the next try")
        }
    }

    /// Blocks are only for VPN Only with the setting on, and only for entries still listed
    /// and enabled. Any change that leaves that state (another mode, the setting off, an entry
    /// disabled or imported away) releases the blocks it no longer covers, VPN up or down. An
    /// address another listed entry shares keeps its block.
    func releaseBlocksIfUnwanted() async {
        guard !blockedRoutes.isEmpty else { return }
        guard config.routingMode == .vpnOnly, config.blockListedWhenVPNDown else {
            await releaseBlocks(reason: config.routingMode != .vpnOnly ? "the mode is no longer VPN Only" : "the block setting is off")
            return
        }
        // The bookkeeping sources (an in-flight or a failed-removal record) name no entry, so
        // they never count as taken off the list.
        let listed = Set(config.inverseDomains.filter(\.enabled).map(\.domain))
            .union(["pending-block", "pending-sweep-retry", "#61 cleanup-retry"])
        let stillHeld = Set(blockedRoutes.filter { listed.contains($0.source) }.map(\.destination))
        blockedRoutes.removeAll { !listed.contains($0.source) && stillHeld.contains($0.destination) }
        let unlisted = Set(blockedRoutes.filter { !listed.contains($0.source) }.map(\.destination))
        if !unlisted.isEmpty {
            await releaseBlocks(only: unlisted, reason: "their entries are no longer listed")
        }
    }

    /// "Open them directly" in the dropdown: the listed sites go out over the normal connection
    /// until the VPN returns.
    func openBlockedSitesDirectly() {
        Task { await releaseBlocks(reason: "Open them directly") }
    }

    /// The Settings switch. Turning it off releases any block in place now.
    func setBlockListedWhenVPNDown(_ on: Bool) {
        config.blockListedWhenVPNDown = on
        saveConfig()
        log(.info, "Block listed sites when the VPN drops: \(on ? "on" : "off")")
        Task { await releaseBlocksIfUnwanted() }
    }

    /// Batch block, through the test override when set, else the helper. Stamped as a kernel
    /// burst like every other batch (see addRoutesBatchTracked).
    func addBlockRoutesBatchVia(_ destinations: [String]) async -> (successCount: Int, failureCount: Int, failedDestinations: [String], error: String?) {
        // Paused: nothing installs a route (VPN Only, which blocks, never pauses; belt and braces).
        guard !isPaused else { return (0, destinations.count, destinations, "paused") }
        if let override = addBlockRoutesBatchOverrideForTests { return await override(destinations) }
        if !destinations.isEmpty { lastKernelBurstAt = Date() }
        return await HelperManager.shared.addBlockRoutesBatch(destinations: destinations)
    }
    
    /// The settle-gated apply scheduled by checkVPNStatusCore. Every precondition is
    /// re-validated at fire time — the world may have moved during the wait. The cancellation
    /// re-check closes a supersede race: an old task that passed its post-sleep check right as
    /// a disconnect cancelled it must not run, and must not clear a newer task's reference.
    ///
    /// The routes go back from the addresses already resolved (`dnsDiskCache`), as the startup
    /// and Resume applies do, and DNS is refreshed after it in the background, adding and
    /// removing only what changed. A full apply resolves every name before it writes a route:
    /// 62 s for 204 names on a live GlobalProtect connect, with the listed sites in the tunnel
    /// all that time. The full apply still runs when the cache is empty, when a cached add
    /// fails (the refresh only adds changed answers, so it would never retry it), and in VPN
    /// Only under GlobalProtect, which both paths refuse.
    /// `onlyIfMissed`: started for a missed apply, so not once something cleared its note.
    private func runSettledApply(requireAutoApply: Bool = true, onlyIfMissed: Bool = false) async {
        guard !Task.isCancelled else { return }
        reconnectSettleTask = nil
        let clears = routeClears
        // A refresh an earlier connect (or the startup) started may still be resolving, holding
        // the route gate. It would make this apply skip, and its diff was taken against routes
        // a drop may have torn down since. Stop it and wait it out: this apply starts its own.
        // In Custom mode the refresh is a full apply with its own lookups and runs to the end.
        if let previous = backgroundRefreshTask {
            previous.cancel()
            await previous.value
            // A newer connect scheduled its own settle during the wait: that one applies.
            guard reconnectSettleTask == nil else { return }
            // Nor once the user removed every route meanwhile.
            guard routeClears == clears else { return }
        }
        guard !onlyIfMissed || missedApply != nil else { return }
        // What the user asked for while the router was unread is part of this apply.
        let automatic = missedApply?.automatic ?? true
        let forceReassert = missedApply?.forceReassert ?? false
        guard isVPNConnected, config.autoApplyOnVPN || !requireAutoApply || !automatic, !isPaused, !isLoading, !isApplyingRoutes,
              HelperManager.shared.isHelperInstalled else {
            log(.info, "Settle-gated apply skipped — preconditions changed during the wait")
            return
        }
        // A mode switch or an import that waited: the whole rebuild, not the apply from the cache,
        // which would leave out what the new lists have and the cache does not.
        if let change = pendingModeApply {
            // The tunnel may have been away since this was scheduled, or a newer change may be the
            // next connect's to apply: the wait goes on, or drops it.
            guard tunnelHasSettled(), change.withVPN || config.autoApplyOnVPN else {
                applyWaitingChangeOnceSettled()
                return
            }
            pendingModeApply = nil
            reconnectDeferrals = 0
            startRebuild(withVPN: change.withVPN, keepingBlocked: true)
            return
        }
        guard localGateway != nil else {
            noteMissedApply(automatic: requireAutoApply)
            return
        }
        missedApply = nil
        reconnectDeferrals = 0
        isLoading = true
        let refusedFromCache = config.routingMode == .vpnOnly && vpnType == .globalProtect
        let startEpoch = routeEpoch
        if !dnsDiskCache.isEmpty && !refusedFromCache,
           await applyRoutesFromCache(orphanGrace: automatic, forceReassert: forceReassert) {
            isLoading = false
            log(.info, "Routes put back from the DNS cache; refreshing DNS in the background")
            let scheduledEpoch = routeEpoch
            backgroundRefreshTask = Task.detached { [weak self] in
                await self?.backgroundDNSRefresh(sendNotification: false, scheduledEpoch: scheduledEpoch)
            }
            return
        }
        // Only a teardown (quit, a drop, Pause, Remove All, a mode switch) moves the epoch: the
        // cache apply stopped for it, and a full apply now would undo it.
        guard routeEpoch == startEpoch else {
            isLoading = false
            log(.info, "Settle-gated apply skipped — the routes were taken out while it ran")
            return
        }
        await applyAllRoutes(orphanGrace: automatic, forceReassert: forceReassert)
        isLoading = false
    }

    private func noteMissedApply(automatic: Bool, reported: Bool = false, forceReassert: Bool = false) {
        // Paused, nothing is to be applied; Resume does it.
        guard isVPNConnected, !isPaused, !isShuttingDown else { return }
        if missedApply == nil {
            log(.warning, localGateway == nil ? "Could not detect local gateway; the routes are applied as soon as it can be read"
                : "Another route operation is running; the routes are applied after it")
        }
        // Missed again: the same wait goes on, so it is reported once, and a request stays one.
        var missed = missedApply ?? MissedApply(automatic: automatic, since: Date())
        missed.automatic = missed.automatic && automatic
        missed.reported = missed.reported || reported
        missed.forceReassert = missed.forceReassert || forceReassert
        missedApply = missed
    }

    /// The end of every status pass, so the VPN, the router and this network's profile are the
    /// ones just read. The note stays until its apply starts: while the helper or another
    /// operation is in the way, the next pass tries again. A drop, a pause, Remove All Routes, a
    /// quit and an apply that runs first clear it.
    private func runMissedApply() {
        guard let missed = missedApply, isVPNConnected, !isPaused, !isShuttingDown else { return }
        guard missedApplyStands else {
            missedApply = nil
            return
        }
        guard localGateway != nil else {
            if !missed.reported, Date().timeIntervalSince(missed.since) >= Self.missedApplyReportDelay {
                missedApply?.reported = true
                log(.error, "Local gateway still not detected; no routes are applied until it is")
                // The notice says nothing is routed: not true after a Refresh that kept its routes.
                if activeRoutes.isEmpty {
                    NotificationManager.shared.notifyEnforcementFailed(
                        reason: String(localized: "No network gateway was detected, so no routes could be applied.")
                    )
                }
            }
            return
        }
        // A scheduled post-connect apply does the same work, and clears the note when it runs.
        guard reconnectSettleTask == nil, !isLoading, !isApplyingRoutes,
              HelperManager.shared.isHelperInstalled else { return }
        reconnectSettleTask = Task { [weak self] in
            await self?.runSettledApply(requireAutoApply: missed.automatic, onlyIfMissed: true)
        }
    }

    // MARK: - The local router changed (another Wi-Fi, a dock)

    /// How long a new router must have been read before the routes move to it. One slow
    /// `networksetup` answer makes a single pass read another service's router.
    static let routerConfirmDelay: TimeInterval = 5

    /// After two moves within `routerMoveWindow`, a new router must hold this long: two services
    /// whose answers alternate must not rewrite every route each time. One move and back (a phone's
    /// hotspot for a minute) stays quick.
    static let routerReconfirmDelay: TimeInterval = 60
    static let routerMoveWindow: TimeInterval = 600

    /// The addresses still routed through a router this Mac no longer uses. Judged by the routes
    /// themselves, not by the moment the reading changes, so no pass that was busy, paused or
    /// could not read the router loses the change. With the VPN up, learned routes are left out:
    /// their engines move them.
    private var destinationsOnOldRouter: Set<String> {
        let old = oldRouters
        guard !old.isEmpty else { return [] }
        let routes = isVPNConnected ? listedRoutes : activeRoutes.filter { !AppRouteSource.isAppRoute($0.source) }
        return Set(routes.filter { old.contains($0.gateway) }.map(\.destination)).subtracting(leftoverDestinations)
    }

    private var oldRouters: Set<String> {
        guard let localGateway else { return [] }
        return routersRead.subtracting([localGateway, vpnGateway ?? ""])
    }

    /// Addresses nothing on the lists wants, whose removal failed. One that an entry took over
    /// since has a newer route in the model, and is no leftover.
    private var leftoverDestinations: Set<String> {
        guard !leftoverRouteIDs.isEmpty else { return [] }
        let (left, wanted) = activeRoutes.reduce(into: (Set<String>(), Set<String>())) {
            if leftoverRouteIDs.contains($1.id) { $0.0.insert($1.destination) } else { $0.1.insert($1.destination) }
        }
        return left.subtracting(wanted)
    }

    /// The leftovers that go through a router this Mac no longer uses.
    private var leftoversOnOldRouter: Set<String> {
        let left = leftoverDestinations, old = oldRouters
        guard !left.isEmpty, !old.isEmpty else { return [] }
        return left.intersection(activeRoutes.filter { old.contains($0.gateway) }.map(\.destination))
    }

    /// The newer of the last full apply and the last DNS refresh.
    private var lastRoutesFreshAt: Date? { [lastUpdate, lastDNSRefresh].compactMap { $0 }.max() }

    private func reconnectAction(onOldRouter: Bool) -> ReconnectSettle.ReconnectAction {
        ReconnectSettle.reconnectAction(routingMode: config.routingMode, hasInstalledRoutes: !activeRoutes.isEmpty,
                                        lastApplyAt: lastRoutesFreshAt, configChangedAt: configChangedAt,
                                        refreshInterval: config.dnsRefreshInterval, onOldRouter: onOldRouter, now: Date())
    }

    /// Whether listed routes must move to the router now read. The first pass that sees it only
    /// asks for another one a moment later. Not while a post-connect apply waits (it writes the
    /// routes through the current router itself), nor into a tunnel that has just come up: the
    /// routes still say it on the next pass.
    private func routerChangeIsConfirmed(now: Date = Date()) -> Bool {
        // Remove All Routes is taking them out; VPN Only is refused under GlobalProtect.
        guard removingAll == 0, !(config.routingMode == .vpnOnly && vpnType == .globalProtect) else { return false }
        guard let router = localGateway, !destinationsOnOldRouter.isEmpty else {
            newRouter = nil
            return false
        }
        let delay = routerHoldTime(now: now)
        guard newRouter?.address == router else {
            newRouter = (router, now, now)
            routerRecheck = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64((delay + 0.1) * 1_000_000_000))
                // Another pass may have settled it meanwhile.
                guard !Task.isCancelled, let self, !self.isShuttingDown, self.newRouter?.address == router else { return }
                await self.checkVPNStatus()
            }
            return false
        }
        newRouter?.lastRead = now
        return newRouterHasHeld(now: now) && reconnectSettleTask == nil && tunnelHasSettled(now: now)
    }

    private func routerHoldTime(now: Date) -> TimeInterval {
        let alternating = routerMoves.count == 2 && now.timeIntervalSince(routerMoves[0]) < Self.routerMoveWindow
        return alternating ? Self.routerReconfirmDelay : routerConfirmDelayOverrideForTests ?? Self.routerConfirmDelay
    }

    private func newRouterHasHeld(now: Date = Date()) -> Bool {
        guard let seen = newRouter, seen.address == localGateway else { return false }
        return seen.lastRead.timeIntervalSince(seen.since) >= routerHoldTime(now: now)
    }

    /// When the tunnel last came up, or came back within a suppressed flap.
    private var tunnelUpSince: Date? { [lastVPNConnectAt, tunnelReturnedAt].compactMap { $0 }.max() }

    /// Whether the tunnel has been up long enough for a write that is not urgent: longer after
    /// drops that followed our own writes, as for the post-connect apply. Yes with no VPN.
    func tunnelHasSettled(now: Date = Date()) -> Bool {
        guard isVPNConnected, let upSince = tunnelUpSince else { return true }
        let strikes = ReconnectSettle.effectiveStrikes(applyKillStrikes, lastStrikeAt: lastApplyKillAt, now: now)
        return now.timeIntervalSince(upSince) >= ReconnectSettle.delay(deferrals: 0, hasInstalledRoutes: true, killStrikes: strikes,
                                                                       warm: settleDelayOverrideForTests ?? ReconnectSettle.warmDelay)
    }

    /// After so many drops that followed our own writes, nothing is written that can wait, as for
    /// the post-connect apply. Routes that lead nowhere since a network change cannot.
    private var heldBackByStrikes: Bool {
        let now = Date(), strikes = ReconnectSettle.effectiveStrikes(applyKillStrikes, lastStrikeAt: lastApplyKillAt, now: now)
        return isVPNConnected && ReconnectSettle.withheldDelay(killStrikes: strikes, lastStrikeAt: lastApplyKillAt, now: now) != nil
    }

    // MARK: - A second VPN that a Custom route is pinned to

    /// The enabled rules' routes pinned to one tunnel.
    private var pinnedRoutes: [Route] {
        guard Self.usesCustomEngine(schemaVersion: config.schemaVersion, routingMode: config.routingMode) else { return [] }
        let used = Set(config.rules.filter(\.enabled).map(\.routeId))
        return config.routes.filter { used.contains($0.id) && $0.enabled && $0.egress == .vpnDefault && $0.vpnSelector?.kind == .interface }
    }

    private func forgetPinReading(stillUnsure: Set<String> = []) {
        newPins = nil
        unsureGateways = stillUnsure
    }

    /// The tunnel of each pinned route. One in doubt keeps its tunnel but does not get a new one.
    private func pins(_ routes: [Route], links: [VPNLink]) -> [UUID: String] {
        let doubtful = gatewaysInDoubt(links)
        return routes.reduce(into: [:]) { pins, route in
            guard let token = ifaceGateway(for: route, links: links, quiet: true) else { return }
            if doubtful.contains(token), appliedPins?[route.id] != token { return }
            pins[route.id] = token
        }
    }

    /// Tunnels that Tailscale's program holds while its status does not answer: `ifaceGateway`
    /// takes them, since that owner can be an old reading. After the first apply nothing new is
    /// written into them.
    private func gatewaysInDoubt(_ links: [VPNLink]) -> Set<String> {
        guard appliedPins != nil else { return [] }
        return Set(links.filter { $0.label == "Tailscale" && !$0.isTailscale }.map { "iface:\($0.interface)" })
    }

    /// Whether a pinned route's tunnel came up, went away or got another name since the last
    /// apply. Nothing else sees it: the VPN the app acts on did not change. Read twice, as a new
    /// router is, so a tunnel that goes up and down does not rewrite the routes each time.
    private func pinChangeIsConfirmed() async -> Bool {
        func applied() -> Bool {
            isVPNConnected && !isPaused && removingAll == 0 && lastUpdate != lastTeardownAt && appliedMode == config.routingMode
        }
        guard applied(), let appliedPins else {
            forgetPinReading()
            return false
        }
        let routes = pinnedRoutes
        guard !routes.isEmpty else {
            forgetPinReading()
            return false
        }
        let links = await listVPNLinks()
        // The VPN is up, so no tunnel at all is a reading that failed.
        guard applied(), !links.isEmpty else { return false }
        let now = pins(routes, links: links)
        unsureGateways = Set(appliedPins.filter { now[$0.key] != $0.value }.values).union(gatewaysInDoubt(links))
        guard now != appliedPins else {
            newPins = nil
            return false
        }
        let delay = routerConfirmDelayOverrideForTests ?? Self.routerConfirmDelay
        guard let seen = newPins, seen.pins == now else {
            newPins = (now, Date())
            pinRecheck?.cancel()
            pinRecheck = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64((delay + 0.1) * 1_000_000_000))
                guard !Task.isCancelled, let self, !self.isShuttingDown, self.newPins?.pins == now else { return }
                await self.checkVPNStatus()
            }
            return false
        }
        return Date().timeIntervalSince(seen.since) >= delay && reconnectSettleTask == nil && tunnelHasSettled() && !heldBackByStrikes
    }

    // MARK: - Listed addresses whose route could not be added

    /// The wait after the first failed retry; each next one is twice as long, up to the cap.
    static let unroutedRetryDelay: TimeInterval = 30
    static let unroutedRetryCap: TimeInterval = 600

    /// What the lists want and the last writes could not put in. In VPN Only the catch-alls send
    /// such an address outside the VPN, and in Custom it leaves by another way than its rule says,
    /// both until the next refresh. Bypass is left out: there it stays in the VPN. Never the VPN's
    /// own gateway, nor what the helper refuses on purpose.
    private var unrouted: ClassicRouteCompiler.Build {
        let wanted: ClassicRouteCompiler.Build
        switch config.routingMode {
        case .bypass: wanted = .init(routesToAdd: [], allSourceEntries: [])
        case .custom:
            let lists = customFailuresLists
            let routes = (config.rules == lists.rules && config.routes == lists.routes ? customAddFailures : []).map { route in
                ClassicRouteCompiler.Route(destination: route.destination,
                                           gateway: route.gateway == customFailuresGateway ? localGateway ?? route.gateway : route.gateway,
                                           isNetwork: route.isNetwork, source: route.source)
            }
            wanted = .init(routesToAdd: routes, allSourceEntries: routes.map {
                .init(destination: $0.destination, gateway: $0.gateway, source: $0.source)
            })
        case .vpnOnly:
            // A gateway that cannot be read now changes no address, so no block is let go for it.
            wanted = vpnType == .globalProtect ? .init(routesToAdd: [], allSourceEntries: [])
                : vpnOnlyRoutesFromCache(localGateway: localGateway ?? "", vpnGateway: vpnGateway ?? "")
        }
        let present = Set(activeRoutes.map(\.destination)), protected = Set(protectedVPNGateways)
        let missing = wanted.routesToAdd.filter {
            !present.contains($0.destination) && !protected.contains(Self.bareHost($0.destination))
                && !ProtectedDestinations.isProtected($0.destination) && !DestinationInstallPolicy.refusesInstall($0.destination)
        }
        let destinations = Set(missing.map(\.destination))
        return .init(routesToAdd: missing, allSourceEntries: wanted.allSourceEntries.filter { destinations.contains($0.destination) })
    }

    /// VPN Only's routes with the addresses already resolved.
    private func vpnOnlyRoutesFromCache(localGateway: String, vpnGateway: String) -> ClassicRouteCompiler.Build {
        let entries = config.inverseDomains.filter { $0.enabled && !$0.isWildcard }
        return ClassicRouteCompiler.build(
            isInverse: true, localGateway: localGateway, routeGateway: vpnGateway,
            inverseCIDRs: entries.filter(\.isCIDR).map(\.domain),
            resolvedGroups: entries.filter { !$0.isCIDR }.compactMap { entry in
                dnsDiskCache[entry.domain].map { .init(source: entry.domain, ips: $0) }
            },
            serviceRanges: [])
    }

    nonisolated static func bareHost(_ destination: String) -> String {
        destination.hasSuffix("/32") ? String(destination.dropLast(3)) : destination
    }

    /// The routes went in and nothing took them out since, so an address without one is a failure.
    private var routesAreApplied: Bool {
        isVPNConnected && !isPaused && !isShuttingDown && removingAll == 0
            && lastUpdate != nil && lastUpdate != lastTeardownAt && appliedMode == config.routingMode
    }

    /// The listed addresses whose block stays although the VPN is back: their route could not be
    /// added, and without the block VPN Only sends them outside the VPN.
    private var heldForTheirRoute: Set<String> {
        guard config.routingMode == .vpnOnly, config.blockListedWhenVPNDown, routesAreApplied else { return [] }
        return Set(unrouted.routesToAdd.map(\.destination)).subtracting(RouteCompiler.catchAllDestinations)
    }

    /// Each status pass tries those again, ever less often; a new failure does not wait for the
    /// others. VPN Only blocks the ones that still fail, when the user chose blocks over sites
    /// that open outside the VPN.
    func retryUnroutedAddresses() async {
        guard routesAreApplied, missedApply == nil, reconnectSettleTask == nil, !pendingReroute, !isLoading, tunnelHasSettled(), !heldBackByStrikes,
              localGateway != nil, config.routingMode != .vpnOnly || vpnGateway != nil,
              HelperManager.shared.isHelperInstalled || addRoutesBatchOverrideForTests != nil else { return }
        let all = unrouted, unsure = unsureGateways
        guard !all.routesToAdd.isEmpty else {
            forgetUnroutedRetries()
            return
        }
        let everyOne = Date() >= nextUnroutedRetry
        // One without a route or a block goes outside the VPN: it does not wait.
        let waiting = unroutedTried.subtracting(heldForTheirRoute.subtracting(blockedDestinations))
        let missing = all.routesToAdd.filter { !unsure.contains($0.gateway) && (everyOne || !waiting.contains($0.destination)) }
        guard !missing.isEmpty, acquireRouteOperation() else { return }
        defer { releaseRouteOperation() }
        let epoch = routeEpoch
        let attempted = Set(missing.map(\.destination))
        let result = await addRoutesBatchTracked(routes: missing.map { ($0.destination, $0.gateway, $0.isNetwork) })
        let failed = Set(result.failedDestinations)
        guard routeEpoch == epoch else {
            await unstrandRoutes(attempted: attempted, addFailed: failed)
            return
        }
        // An entry or a rule removed during the write: its route comes out again.
        let now = unrouted
        let unwanted = attempted.subtracting(now.routesToAdd.map(\.destination)).subtracting(activeRoutes.map(\.destination))
        let written = Dictionary(missing.map { ($0.destination, $0.gateway) }, uniquingKeysWith: { first, _ in first })
        let added = attempted.subtracting(failed).subtracting(unwanted)
        activeRoutes += now.allSourceEntries.filter { added.contains($0.destination) }
            .map { ActiveRoute(destination: $0.destination, gateway: written[$0.destination] ?? $0.gateway, source: $0.source, timestamp: Date()) }
        customAddFailures.removeAll { added.contains($0.destination) }
        pendingKernelAdds.subtract(added)
        // An install over a block replaces it.
        blockedRoutes.removeAll { attempted.contains($0.destination) && !failed.contains($0.destination) }
        if !unwanted.isEmpty { await unstrandRoutes(attempted: unwanted, addFailed: failed) }
        if !added.isEmpty { log(.success, "Added \(added.count) route(s) that had failed before") }
        if !failed.isEmpty {
            unroutedTried.formUnion(failed)
            if everyOne {
                if unroutedRetries == 0 {
                    log(.warning, "\(failed.count) listed address(es) still have no route (\(result.error ?? "no reason given")); trying again later")
                }
                nextUnroutedRetry = Date().addingTimeInterval(min(Self.unroutedRetryDelay * pow(2, Double(min(unroutedRetries, 8))), Self.unroutedRetryCap))
                unroutedRetries += 1
            }
            await blockUnrouted(addFailed: failed, epoch: epoch)
        }
        if !added.isEmpty, config.manageHostsFile, routeEpoch == epoch { await updateHostsFile() }
    }

    private func forgetUnroutedRetries() {
        unroutedRetries = 0
        nextUnroutedRetry = .distantPast
        unroutedTried = []
    }

    /// Blocks the listed addresses that have no route, so VPN Only's catch-alls do not send them
    /// outside the VPN. One in `addFailed` is written again although it is on record: the helper
    /// takes a block out before it adds the route. The caller holds the route gate.
    private func blockUnrouted(addFailed: Set<String>, epoch: UInt64) async {
        let already = blockedDestinations
        let toBlock = heldForTheirRoute.filter { addFailed.contains($0) || !already.contains($0) }
        guard !toBlock.isEmpty else { return }
        let owners = unrouted.allSourceEntries
        let result = await addBlockRoutesBatchVia(toBlock.sorted())
        let blocked = toBlock.subtracting(result.failedDestinations)
        let new = blocked.subtracting(blockedDestinations)
        blockedRoutes += owners.filter { new.contains($0.destination) }.map {
            ActiveRoute(destination: $0.destination, gateway: "", source: $0.source, timestamp: Date())
        }
        // Taken out for the add and not put back: no longer blocked, so it is not shown as such.
        let lost = toBlock.intersection(already).subtracting(blocked)
        if !lost.isEmpty {
            if let table = (reconcileTableForTests ?? RouteKernel.currentTable)() {
                let inKernel = Set(table.filter(\.isOurBlock).map(\.destinationString))
                blockedRoutes.removeAll { lost.contains($0.destination) && !inKernel.contains($0.destination) }
            } else {
                unroutedTried.subtract(lost)   // it can be open, so the next pass tries it again
            }
        }
        if !new.isEmpty { log(.warning, "Blocked \(new.count) listed address(es) until their VPN route can be added") }
        // The routes were taken out during the batch, with the VPN still up: no block stays behind.
        if isShuttingDown || (routeEpoch != epoch && isVPNConnected) {
            await releaseBlocks(only: blocked, reason: "the routes were taken out")
        } else {
            await releaseBlocksIfUnwanted()
        }
    }

    /// Takes out routes through an old router: with the VPN down all of them (Bypass kept them for
    /// the next connect, but here they lead nowhere and the listed sites would not load), else
    /// those the last apply could not remove. With auto-apply off they stay: no connect would put
    /// them back, and they work again on the network they were written on.
    private func removeRoutesOnOldRouter(_ stale: Set<String>) async {
        guard !stale.isEmpty, removingAll == 0,
              HelperManager.shared.isHelperInstalled || removeRoutesBatchOverrideForTests != nil,
              acquireRouteOperation() else { return }
        defer { releaseRouteOperation() }
        log(.info, "Removing \(stale.count) route(s) through a router this Mac no longer uses")
        let lastBurst = lastKernelBurstAt, tunnelWasUp = isVPNConnected
        let result = await removeRoutesBatchVia(stale.sorted())
        // With no tunnel up, it cannot be what knocks the next one down.
        if !tunnelWasUp { lastKernelBurstAt = lastBurst }
        let removed = stale.subtracting(result.failedDestinations)
        activeRoutes.removeAll { removed.contains($0.destination) }
        // The next connect puts them back, however recent the last apply is.
        if !isVPNConnected { configChangedAt = Date() }
    }

    private func detectVPNInterface() async -> (connected: Bool, interface: String?, type: VPNType?) {
        if let override = detectVPNInterfaceOverrideForTests { return await override() }
        // Before anything derives a type or a label from the map. This is the one funnel every
        // detection path goes through — the status timer, the startup apply, and the
        // display-only pass — so refreshing here means the first labels after launch are the
        // real ones rather than the interface-name guess.
        let helperAnswered = await refreshTunnelOwners()

        // Which VPN clients are running. Only a fallback for naming the tunnel's client: an
        // idle client keeps its processes running (VPNClientAttribution).
        let runningClients = await detectRunningVPNClients()

        // Every status pass runs this, every 30 s: log the hint only when it changes.
        await MainActor.run {
            logWhenChanged(.processHint, runningClients.isEmpty ? nil
                           : "VPN process hint: \(runningClients.map(\.rawValue).joined(separator: ", "))")
        }

        // Use ifconfig to detect VPN
        let result = await detectVPNViaIfconfig(runningClients: runningClients, askOwners: helperAnswered)
        await refreshVPNKillSwitch(connected: result.connected, trackedInterface: result.interface)
        return result
    }

    /// Re-reads whether a connected VPN has a kill switch on. Runs on every detection pass,
    /// which is never a tight loop: one `scutil --nc list`, and the configuration file only
    /// when a NetworkExtension VPN is connected. A lookup that fails keeps the last reading:
    /// clearing it would read as "no kill switch" and let a Refresh report success.
    private func refreshVPNKillSwitch(connected: Bool, trackedInterface: String?) async {
        var found: VPNKillSwitch?
        if connected {
            guard let list = await runProcessAsync("/usr/sbin/scutil", arguments: ["--nc", "list"], timeout: 3.0),
                  list.exitCode == 0 else { return }
            let ids = VPNKillSwitchReader.connectedIDs(fromNCList: list.output)
            if !ids.isEmpty {
                let reading: VPNKillSwitch?? = await withCheckedContinuation { continuation in
                    vpnBypassProcessQueue.async {
                        continuation.resume(returning: VPNKillSwitchReader.read(connected: ids, trackedInterface: trackedInterface))
                    }
                }
                guard let reading else { return }
                found = reading
            }
        }
        guard found != vpnKillSwitch else { return }
        if let found {
            log(.warning, "\(found.name ?? "The VPN") sends every connection into its tunnel (\(found.flagNames.joined(separator: ", "))): routes set here have no effect until that is off")
        } else if vpnKillSwitch != nil {
            log(.info, "The VPN no longer forces every connection into its tunnel")
        }
        vpnKillSwitch = found
    }
    
    /// Which known VPN clients have a process running.
    private func detectRunningVPNClients() async -> [VPNType] {
        guard let result = await runProcessAsync("/bin/ps", arguments: ["-eo", "comm"], timeout: 5.0) else {
            return vpnType.map { [$0] } ?? []  // Keep existing type if command fails
        }
        return VPNClientAttribution.runningClients(psOutput: result.output)
    }
    
    /// `askOwners` false: the helper just failed to answer, and asking again can take 10 s more.
    func detectVPNViaIfconfig(runningClients: [VPNType], askOwners: Bool = true) async -> (connected: Bool, interface: String?, type: VPNType?) {
        guard let result = await runProcessAsync("/sbin/ifconfig", timeout: 5.0) else {
            // Command failed/timed out - don't change VPN status (return current state)
            await MainActor.run { log(.warning, "ifconfig command failed/timed out") }
            return (isVPNConnected, vpnInterface, vpnType)
        }
        
        let output = result.output
        
        // Two-pass approach: collect ALL interfaces first, then find VPN
        // This is more robust than the single-pass approach that could miss interfaces
        struct InterfaceInfo {
            let name: String
            let ip: String
            let hasUpFlag: Bool
            let isVPN: Bool
        }
        
        var interfaces: [InterfaceInfo] = []
        var names: Set<String> = []
        var currentInterface: String?
        var currentHasUpFlag = false
        
        // First pass: collect interface info
        for line in output.components(separatedBy: "\n") {
            // New interface starts with interface name (no leading whitespace)
            if !line.hasPrefix("\t") && !line.hasPrefix(" ") && line.contains(":") {
                currentInterface = line.components(separatedBy: ":").first
                if let currentInterface { names.insert(currentInterface) }
                currentHasUpFlag = line.contains("<UP,") || line.contains(",UP,") || line.contains(",UP>")
            }
            
            // Check for inet (IPv4) address
            if line.contains("inet ") && !line.contains("inet6") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("inet "), let iface = currentInterface {
                    let parts = trimmed.components(separatedBy: " ")
                    if parts.count >= 2 {
                        let ip = parts[1]
                        interfaces.append(InterfaceInfo(
                            name: iface,
                            ip: ip,
                            hasUpFlag: currentHasUpFlag,
                            isVPN: isVPNInterface(iface)
                        ))
                    }
                }
            }
        }
        
        // A sweep that failed keeps the last owners; one whose tunnel is gone must not name the
        // next tunnel that gets its number.
        if tunnelOwnersByInterface.keys.contains(where: { !names.contains($0) }) {
            tunnelOwnersByInterface = tunnelOwnersByInterface.filter { names.contains($0.key) }
        }

        // Second pass: build the full candidate set, then choose deliberately.
        //
        // This used to return the FIRST interface that matched, in ifconfig order. Several tunnels
        // being up at once is the ordinary case, not a corner case — a corporate client alongside
        // Tailscale — and ifconfig order has nothing to do with which one carries traffic. Since
        // Tailscale's utun usually sorts before a corporate client's, it won that race whenever an
        // exit node made its address look like a VPN, and in VPN Only mode the catch-alls would
        // then be installed to escape the WRONG tunnel, sending corporate traffic direct.
        //
        // Every address is judged from ONE Tailscale reading per pass.
        // With a query per question, a first one that failed and a second that answered left
        // Tailscale's exit node unmarked AND accepted as a VPN address, so it could be chosen.
        var tailscaleIPs = await tailscaleSelfIPs()
        // Only pay for the process scan, and for a second query, when the status could not be read
        // and an address needs it: on a machine with a working Tailscale CLI this costs nothing.
        // Without the second query one slow answer would drop a Zscaler or WARP tunnel that is up.
        var tailscaleRunning = true
        // Asked only when Tailscale did not answer twice, and only a sweep that worked counts:
        // tunnel numbers are reused, so an older one can name the tunnel that had this number.
        var owners: [String: TunnelOwner] = [:]
        if tailscaleIPs == nil, interfaces.contains(where: { $0.isVPN && Self.isSharedCGNAT($0.ip) }) {
            tailscaleRunning = await isTailscaleProcessRunning()
            if tailscaleRunning { tailscaleIPs = await tailscaleSelfIPs() }
            if tailscaleRunning, tailscaleIPs == nil, askOwners, await refreshTunnelOwners() {
                let swept = tunnelOwnersByInterface
                // The number can change hands during the sweep: only a tunnel that still has the
                // address it had before counts.
                let after = IfconfigParser.parse(await runProcessAsync("/sbin/ifconfig", timeout: 5.0)?.output ?? "",
                                                 tailscaleIPs: [], isVPNInterface: { self.isVPNInterface($0) })
                owners = swept.filter { name, _ in
                    let before = Set(interfaces.filter { $0.name == name }.map(\.ip))
                    return after.contains { $0.interface == name && $0.isUp && Set($0.addresses) == before }
                }
            }
        }
        var candidates: [VPNCandidate] = []
        for interface in interfaces where interface.isVPN {
            let identity = Self.classifyCGNAT(
                tailscaleRunning: tailscaleRunning,
                statusAnswered: tailscaleIPs != nil,
                statusClaimsAddress: tailscaleIPs?.contains(interface.ip) ?? false,
                owner: owners[interface.name]
            )
            if identity == .undetermined, Self.isSharedCGNAT(interface.ip) {
                log(.warning, "Could not determine whether \(interface.ip) belongs to Tailscale — not treating it as the VPN")
            }
            candidates.append(VPNCandidate(
                interface: interface.name,
                isUp: interface.hasUpFlag,
                isTunnel: true,
                isCorporateAddress: Self.isCorporateVPNIP(interface.ip, cgnat: identity),
                isTailscale: identity == .tailscale
            ))
        }

        let defaultRouteInterface = await currentTrafficCarrierInterface()

        // Resolve the user's pin, if any. utun indices renumber across reconnects, so when the
        // pinned NAME is gone but a product label was stored, re-resolve by label against the
        // live links — the same durable-label strategy ifaceGateway uses for route pins.
        var pin = config.pinnedVPNInterface
        // The name can also be another product's by now.
        let pinHolder = pin.flatMap { tunnelOwnersByInterface[$0] }
            .flatMap { TunnelOwnership.productLabel(processName: $0.processName, executablePath: $0.executablePath) }
        if let pinned = pin, let hint = config.pinnedVPNProductHint, !hint.isEmpty,
           !candidates.contains(where: { $0.interface == pinned }) || (pinHolder != nil && pinHolder != hint) {
            let links = await listVPNLinks()
            if let relabelled = links.first(where: { !$0.isTailscale && $0.label == hint }) {
                await MainActor.run {
                    log(.info, "Pinned tunnel \(pinned) is gone; re-resolved by label '\(hint)' to \(relabelled.interface)")
                }
                pin = relabelled.interface
                config.pinnedVPNInterface = relabelled.interface
            }
        }

        let selected = VPNInterfaceSelector.select(
            candidates: candidates,
            defaultRouteInterface: defaultRouteInterface,
            current: vpnInterface,
            pinnedInterface: pin
        )

        // Say so when the pin and reality disagree — a pin must never silently change what
        // the app acts on relative to what the user believes.
        if let pinned = pin, let selected, selected != pinned {
            await MainActor.run {
                log(.warning, "Pinned tunnel \(pinned) is not eligible right now — acting on \(selected) (automatic)")
            }
        } else if let pinned = pin, selected == nil {
            await MainActor.run {
                log(.warning, "Pinned tunnel \(pinned) is not available and no other VPN is eligible")
            }
        }

        let several = candidates.filter({ $0.isUp && $0.isCorporateAddress && !$0.isTailscale }).count > 1
        if let line = multiTunnelNotice.line(tunnels: several ? candidates.map(\.interface) : [], selected: selected,
                                             carriesTraffic: defaultRouteInterface == selected) {
            log(.info, line)
        }
        if let selected {
            // The owner may be missing only because the tunnel came up after this pass's sweep.
            if tunnelOwnersAnswered, tunnelOwnersByInterface[selected] == nil, selected.hasPrefix("utun") {
                await refreshTunnelOwners()
            }
            let type = VPNClientAttribution.type(interface: selected,
                                                 owner: tunnelOwnersByInterface[selected],
                                                 ownersKnown: tunnelOwnersAnswered,
                                                 runningClients: runningClients)
            // A match ends the run of "none matched": the next miss logs again.
            await MainActor.run { logWhenChanged(.unmatchedCandidates, nil) }
            return (true, selected, type)
        }

        // What was found when no VPN is detected. With no VPN this repeats every status pass,
        // so it is logged only when the candidates change.
        let summary = candidates.isEmpty ? nil : candidates.map {
            "\($0.interface) up=\($0.isUp) corp=\($0.isCorporateAddress) tailscale=\($0.isTailscale)"
        }.joined(separator: ", ")
        await MainActor.run { logWhenChanged(.unmatchedCandidates, summary.map { "VPN candidates (none matched): \($0)" }) }

        return (false, nil, nil)
    }
    
    /// Which interface the default route currently exits through, or nil if unreadable.
    /// This is the only direct evidence of which tunnel is actually carrying traffic.
    /// The plain `route get default` answer.
    func currentDefaultRouteInterface() async -> String? {
        await routeLookupAsync("default")?.interfaceName
    }

    /// The interface actually carrying the traffic — selection's ground truth.
    ///
    /// A wg-quick / OpenVPN-def1 style tunnel owns 0.0.0.0/1 + 128.0.0.0/1 and leaves
    /// `default` on the physical link, so the default route's interface names the wrong
    /// carrier: by longest-prefix the /1 owner is where the traffic actually goes. Consult
    /// the kernel table for such an owner first (our own catch-alls are RTF_PROTO1-marked
    /// and excluded), then fall back to the default route. Without this, selection rule 1
    /// never fires for a /1-style VPN, and hysteresis pins whichever tunnel happened to
    /// connect first — observed in #103 as NetBird staying "the VPN" while the user's
    /// WireGuard carried the traffic. Kept separate from currentDefaultRouteInterface: the
    /// Status page names the carrier and the default route's own interface both
    /// (`CoexistenceSnapshot.halfRouteCarrier`).
    func currentTrafficCarrierInterface() async -> String? {
        if let table = RouteKernel.currentTable(),
           let owner = RouteKernel.slashOneTunnelOwner(table) {
            return owner
        }
        return await currentDefaultRouteInterface()
    }

    /// Check if interface name suggests it's a VPN interface
    private func isVPNInterface(_ iface: String) -> Bool {
        // Common VPN interface prefixes
        let vpnPrefixes = [
            "utun",      // Universal TUN - used by most VPNs on macOS
            "ipsec",     // IPSec VPN
            "ppp",       // Point-to-Point Protocol
            "gpd",       // GlobalProtect specific
            "tun",       // Generic TUN
            "tap",       // TAP interface
            "feth",      // Fortinet ethernet
            "zt"         // ZeroTier (sometimes used with VPNs)
        ]
        
        return vpnPrefixes.contains { iface.hasPrefix($0) }
    }
    
    /// Try to detect VPN type from interface characteristics
    /// Refresh the tunnel→owner map from the helper.
    /// Whether the helper answered.
    @discardableResult
    private func refreshTunnelOwners() async -> Bool {
        let fetched: [TunnelOwner]?
        if let override = tunnelOwnersOverrideForTests { fetched = await override() }
        else { fetched = await HelperManager.shared.tunnelOwners() }
        if fetched != nil { tunnelOwnersAnswered = true }
        tunnelOwnersByInterface = Self.mergedTunnelOwners(previous: tunnelOwnersByInterface, fetched: fetched,
                                                          isRunning: \.isRunning)
        return fetched != nil
    }

    /// What the map should become after a sweep.
    ///
    /// `nil` means the helper could not be asked, so the previous map stands — dropping it
    /// would make labels flicker between polls — but for an owner that has ended: its tunnel
    /// ended with it, and a route pinned to the product that has the number now would be refused.
    /// An empty array is a real answer and must be
    /// applied: utun numbers are recycled, so keeping a departed tunnel's entry would
    /// eventually label an unrelated tunnel with it.
    nonisolated static func mergedTunnelOwners(
        previous: [String: TunnelOwner], fetched: [TunnelOwner]?, isRunning: (TunnelOwner) -> Bool = { _ in true }
    ) -> [String: TunnelOwner] {
        guard let fetched else { return previous.filter { isRunning($0.value) } }
        return Dictionary(fetched.map { ($0.interface, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// A tunnel's client from its owner or its name alone, for tunnels other than the one
    /// acted on: running processes say nothing about which tunnel is whose.
    private func detectVPNTypeFromInterface(_ iface: String) -> VPNType {
        VPNClientAttribution.type(interface: iface, owner: tunnelOwnersByInterface[iface],
                                  ownersKnown: true, runningClients: [])
    }
    
    // MARK: - Multi-VPN link enumeration (Slice 4)

    /// One live VPN-like tunnel, for the multi-VPN route picker + System Routes UI.
    struct VPNLink: Identifiable, Equatable {
        let interface: String
        let addresses: [String]
        let label: String
        let isTailscale: Bool   // the Tailscale utun — NOT offered as a "VPN" egress
        var id: String { interface }
    }

    /// Enumerate EVERY live tunnel (utun/ipsec/ppp/… that is UP and has an inet
    /// address), attributed best-effort. Purely additive to the single-VPN detection
    /// (`vpnInterface`/`vpnType`) that classic modes rely on — that path is untouched.
    /// The Tailscale utun is flagged so it isn't offered as a plain VPN egress
    /// (Tailscale egress has its own peer-proxy route type).
    /// A tunnel seen at some point on this machine. Kept so a route or a pin can name a VPN
    /// that is not connected at this moment — live enumeration only ever reports tunnels that
    /// are UP, which made it impossible to pre-configure a VPN you were not currently using.
    struct RememberedLink: Codable, Equatable, Identifiable {
        let interface: String
        let label: String
        var id: String { interface }
    }

    /// Live tunnels merged with previously-seen ones (deduplicated, live first). `isLive`
    /// tells the UI which are connected right now.
    func selectableVPNLinks() async -> [(link: RememberedLink, isLive: Bool)] {
        let live = await listVPNLinks().filter { !$0.isTailscale }
        var out = live.map { (RememberedLink(interface: $0.interface, label: $0.label), true) }
        // Record what we just saw, so it stays offerable after the VPN disconnects.
        var remembered = config.rememberedVPNLinks
        for l in live where !remembered.contains(where: { $0.interface == l.interface && $0.label == l.label }) {
            remembered.removeAll { $0.interface == l.interface }
            remembered.append(RememberedLink(interface: l.interface, label: l.label))
        }
        if remembered != config.rememberedVPNLinks {
            config.rememberedVPNLinks = remembered
            saveConfig()
        }
        for r in remembered where !out.contains(where: { $0.0.interface == r.interface }) {
            out.append((r, false))
        }
        return out
    }

    /// Everything the coexistence diagnostics card shows, gathered in one pass.
    struct CoexistenceSnapshot: Equatable {
        let links: [VPNLink]
        let selectedInterface: String?
        let defaultRouteInterface: String?
        /// Destinations of the kernel routes carrying OUR ownership tag (RTF_PROTO1), scoped
        /// routes left out — ground truth of what this app currently owns, read silently from
        /// the table itself.
        let taggedDestinations: [String]
        /// The tunnel that holds both halves, 0.0.0.0/1 and 128.0.0.0/1, over the default route
        /// (wg-quick, OpenVPN def1), nil without the whole pair: by longest prefix it carries everything, though
        /// `route get default` still names the physical interface.
        var halfRouteCarrier: String? = nil

        /// The interface every address no route of ours covers actually leaves through.
        var trafficCarrier: String? { halfRouteCarrier ?? defaultRouteInterface }
    }

    /// On-demand only — never call from a timer. `listVPNLinks` spawns `ifconfig` and
    /// `tailscale status`, which the hot paths deliberately avoid (see the needsLinks guard).
    func coexistenceSnapshot() async -> CoexistenceSnapshot {
        let links = await listVPNLinks()
        let defaultIface = await currentDefaultRouteInterface()
        let table = RouteKernel.currentTable()
        // The per-app scoped default is ours too, but no address: it is not counted as one.
        let tagged = table?.filter { $0.isOurs && !$0.isScoped }.map(\.destinationString) ?? []
        return CoexistenceSnapshot(links: links,
                                   selectedInterface: vpnInterface,
                                   defaultRouteInterface: defaultIface,
                                   taggedDestinations: tagged,
                                   halfRouteCarrier: table.flatMap(RouteKernel.slashOnePairOwner))
    }

    func listVPNLinks() async -> [VPNLink] {
        if let override = listVPNLinksOverrideForTests { return await override() }
        guard let result = await runProcessAsync("/sbin/ifconfig", timeout: 5.0) else { return [] }

        // Pure parse of the ifconfig text (order + UP flag + inet addresses + Tailscale
        // marking) is delegated to IfconfigParser; only the labelling below needs live
        // actor state (vpnInterface/vpnType), and only UP interfaces with an address are
        // offered as egresses. With the status unread no tunnel is marked: a route or a pin names
        // one by the user's own choice, and refusing it on a doubt would send its traffic elsewhere.
        let tailscaleIPs = await tailscaleSelfIPs()
        let parsed = IfconfigParser.parse(result.output, tailscaleIPs: tailscaleIPs ?? [], isVPNInterface: { self.isVPNInterface($0) })

        var links: [VPNLink] = []
        for p in parsed {
            guard p.isUp, !p.addresses.isEmpty else { continue }
            let label: String
            if let owner = tunnelOwnersByInterface[p.interface] {
                // The kernel knows who created this tunnel; that beats every heuristic below,
                // and is the only thing that can name a mesh VPN like NetBird at all.
                label = TunnelOwnership.displayLabel(for: owner)
            } else if p.isTailscale {
                label = "Tailscale"
            } else if vpnInterface == p.interface, let t = vpnType {
                label = t.rawValue
            } else {
                let t = detectVPNTypeFromInterface(p.interface)
                label = t == .unknown ? "VPN (\(p.interface))" : t.rawValue
            }
            links.append(VPNLink(interface: p.interface, addresses: p.addresses, label: label, isTailscale: p.isTailscale))
        }
        return links
    }

    /// The current node's Tailscale IPs, so we can spot which utun is Tailscale's. nil when the
    /// status could not be read, which is not the same as an answer without addresses.
    private func tailscaleSelfIPs() async -> Set<String>? {
        guard let json = await readTailscaleStatusJSON() else { return nil }
        let own = (json["Self"] as? [String: Any])?["TailscaleIPs"] as? [String] ?? []
        return Set(own + (json["TailscaleIPs"] as? [String] ?? []))
    }

    /// Resolve a route's VPN selector to a helper gateway token for RouteCompiler:
    /// nil (the primary VPN ⇒ no kernel route, unchanged) or `"iface:utunX"` for a
    /// specific, currently-live, non-Tailscale tunnel. Returns nil (the route falls
    /// back to the default) if the pinned tunnel is gone, or refuses if it resolves to
    /// the Tailscale utun. Pure w.r.t. `links` (pass them in) so it's unit-testable.
    /// `quiet`: for the status passes, which would repeat the warnings.
    func ifaceGateway(for route: Route, links: [VPNLink], quiet: Bool = false) -> String? {
        guard route.egress == .vpnDefault, let sel = route.vpnSelector, sel.kind == .interface else {
            return nil   // primary VPN (or a non-VPN route) — no kernel route
        }
        // Prefer the durable product label over the volatile utun index: macOS
        // renumbers utun indices across VPN reconnects/reboots, so a bare-index match
        // can silently pin a *different* tunnel than the one the user picked. When a
        // product hint exists we trust it first, and only accept an index-only match if
        // that index isn't currently a *different* named product.
        let match: VPNLink?
        if let hint = sel.productHint, !hint.isEmpty {
            // A label is "generic/unknown" when the app couldn't name the product — the
            // "VPN (utunX)" fallback or the "Unknown VPN" type (see listVPNLinks). Such a
            // link is safe to accept on an index-only match; one that clearly names some
            // OTHER product is the wrong tunnel and must not be hijacked.
            let isGenericLabel: (VPNLink) -> Bool = { link in
                link.label.hasPrefix("VPN (") || link.label == VPNType.unknown.rawValue
            }
            match = links.first(where: { $0.interface == sel.interfaceName && $0.label == hint })  // same product AND index — strongest
                ?? links.first(where: { $0.label == hint })                                         // same product, index renumbered — the fix
                ?? links.first(where: { $0.interface == sel.interfaceName && isGenericLabel($0) })  // index only, and not a different named product
        } else {
            match = links.first(where: { $0.interface == sel.interfaceName })  // productless pin — the index is the only signal
        }
        guard let link = match else {
            if !quiet { log(.warning, "Route '\(route.name)': its pinned VPN (\(sel.interfaceName ?? sel.productHint ?? "?")) isn't up — falling back to the default route.") }
            return nil
        }
        if link.isTailscale {
            if !quiet { log(.warning, "Route '\(route.name)': can't target the Tailscale interface as a VPN egress — use a Tailscale Peer route instead.") }
            return nil
        }
        return "iface:\(link.interface)"
    }

    /// Whether an address is in the CGNAT range (100.64.0.0/10), which Tailscale, NetBird,
    /// Zscaler and Cloudflare WARP all use, so the address alone does not say whose it is.
    nonisolated static func isSharedCGNAT(_ ip: String) -> Bool {
        let parts = ip.components(separatedBy: ".")
        guard parts.count == 4, parts[0] == "100", let second = Int(parts[1]) else { return false }
        return (64...127).contains(second)
    }

    /// Check if IP is likely a corporate VPN (not Tailscale, not localhost, etc.)
    /// (`cgnat`, whose a shared CGNAT address is, comes from the caller's one Tailscale reading,
    /// not from the process hint: a machine-wide process match cannot attribute an ADDRESS.)
    nonisolated static func isCorporateVPNIP(_ ip: String, cgnat: CGNATIdentity) -> Bool {
        let parts = ip.components(separatedBy: ".")
        guard parts.count == 4,
              let first = Int(parts[0]),
              let second = Int(parts[1]) else {
            return false
        }
        
        // Skip localhost
        if first == 127 { return false }
        
        // Skip link-local
        if first == 169 && second == 254 { return false }
        
        // CGNAT (100.64/10) is shared ground: only a confirmed "not Tailscale's" makes it a VPN,
        // and then without a process hint, because client names do not always match (#18).
        //
        // Tailscale's own is never one, with or without an exit node (VPNInterfaceSelector).
        // Undetermined FAILS CLOSED: a lookup that failed once promoted Tailscale's own tunnel to
        // the corporate VPN, and the app rerouted around a mesh network it has no business
        // touching (#61). Claiming another tool's tunnel is never the safe default.
        if isSharedCGNAT(ip) { return cgnat == .notTailscale }

        // Corporate VPNs typically use private ranges
        if first == 10 { return true }
        if first == 172 && second >= 16 && second <= 31 { return true }
        if first == 192 && second == 168 { return true }
        
        return false
    }

    /// Returns a stable fingerprint of the active local Tailscale identity.
    /// Fingerprint is available only when Tailscale exit node is online.
    private func currentTailscaleSelfFingerprintIfExitNode() async -> String? {
        guard let json = await readTailscaleStatusJSON() else {
            return nil
        }
        
        guard let exitNodeStatus = json["ExitNodeStatus"] as? [String: Any],
              exitNodeStatus["Online"] as? Bool == true,
              let selfStatus = json["Self"] as? [String: Any] else {
            return nil
        }
        
        let id = String(describing: selfStatus["ID"] ?? "")
        let userID = String(describing: selfStatus["UserID"] ?? "")
        let dnsName = String(describing: selfStatus["DNSName"] ?? "")
        let ips = (selfStatus["TailscaleIPs"] as? [String] ?? []).sorted().joined(separator: ",")
        let fingerprint = [id, userID, dnsName, ips].joined(separator: "|")
        
        return fingerprint == "|||" ? nil : fingerprint
    }
    
    /// True only when the VPN's next-hop ADDRESS genuinely changed — never when its NOTATION did.
    ///
    /// Callers must already have established that the interface is unchanged.
    ///
    /// `detectVPNGateway` reports the next-hop IP when it can read one and falls back to the
    /// `iface:<name>` form when it cannot, so an unchanged tunnel alternates between
    /// "10.167.222.191" and "iface:utun9" from pass to pass. Treating that as a change triggers a
    /// re-route that re-issues the entire route set — observed live as 317 route writes ten seconds
    /// after GlobalProtect reconnected, which tore the freshly-established tunnel down again.
    ///
    /// Since both forms describe the same interface, and the caller has already required the
    /// interface to be unchanged, either side being the fallback form means the gateway is by
    /// construction the same. Only two real addresses can express a real change.
    nonisolated static func isRealGatewayChange(from old: String?, to new: String?) -> Bool {
        guard let old, let new else { return false }
        guard !old.hasPrefix("iface:"), !new.hasPrefix("iface:") else { return false }
        return old != new
    }

    /// Whether a CGNAT (100.64/10) address belongs to Tailscale — keeping "could not tell" DISTINCT
    /// from "confirmed it does not".
    ///
    /// That distinction is the entire point. Collapsing the two is what allowed a failed status
    /// query to promote Tailscale's own tunnel to "corporate VPN" (see isCorporateVPNIP).
    enum CGNATIdentity: Equatable { case tailscale, notTailscale, undetermined }

    /// Who owns a CGNAT address, decided from the only two things we can observe: whether
    /// Tailscale is running on this machine at all, and what its status query said if it
    /// answered.
    ///
    /// The third input is the whole point. "The status query did not answer" used to be the
    /// only negative signal, and it was reached BOTH when Tailscale could not be asked AND
    /// when there is no Tailscale here to ask — the CLI lookup only tries paths that exist.
    /// So on a machine with no Tailscale, every 100.64/10 tunnel was declined as
    /// undetermined, and NetBird / Netmaker / Twingate / self-hosted WireGuard meshes were
    /// never detected at all (#99).
    ///
    /// A machine with no Tailscale process cannot own a Tailscale address. That is a
    /// definitive answer, not an unknown.
    ///
    /// When Tailscale IS running and the query still could not answer, the process that holds
    /// the tunnel decides, from the kernel (`TunnelOwnership`), but only one the app knows by
    /// name: a Zscaler or WARP tunnel that is up must not count as disconnected for as long as
    /// Tailscale is silent. With no owner, a NetworkExtension broker or a program the app does
    /// not know, we keep failing closed — claiming another tool's tunnel is never the safe
    /// default (#61).
    nonisolated static func classifyCGNAT(
        tailscaleRunning: Bool,
        statusAnswered: Bool,
        statusClaimsAddress: Bool,
        owner: TunnelOwner? = nil
    ) -> CGNATIdentity {
        if statusAnswered { return statusClaimsAddress ? .tailscale : .notTailscale }
        guard tailscaleRunning else { return .notTailscale }
        guard let owner, !TunnelOwnership.brokerProcessNames.contains(owner.processName),
              let product = TunnelOwnership.productLabel(processName: owner.processName,
                                                         executablePath: owner.executablePath) else { return .undetermined }
        return product == "Tailscale" ? .tailscale : .notTailscale
    }

    /// Whether any Tailscale process is live, across all three macOS distributions:
    /// `tailscaled` (open source / Homebrew), `io.tailscale.ipn.macsys.*` (standalone app)
    /// and `io.tailscale.ipn.macos.*` (App Store). Deliberately a process check rather than a
    /// file check: the App Store build ships no CLI at any of `tailscaleCLIPaths`, and a
    /// leftover CLI can outlive an uninstalled Tailscale. `ps` reports processes owned by
    /// root without any privilege of our own, which is what makes this workable — every one
    /// of these daemons runs as uid 0.
    private func isTailscaleProcessRunning() async -> Bool {
        let result = await runProcessAsync("/bin/ps", arguments: ["-eo", "comm"], timeout: 5.0)
        return Self.tailscaleAppearsRunning(psOutput: result?.output, psExitCode: result?.exitCode)
    }

    /// Read a process listing for any sign of Tailscale, failing CLOSED on a bad read.
    ///
    /// "ps did not mention Tailscale" is only a negative when ps actually succeeded. A listing
    /// that was truncated, killed or timed out mentions nothing either, and treating that as
    /// "Tailscale is absent" would let an unverified CGNAT tunnel — possibly Tailscale's own —
    /// be adopted as the corporate VPN. So a nil result or a nonzero exit means "could not
    /// look", which is reported as running and keeps the caller on the undetermined path.
    nonisolated static func tailscaleAppearsRunning(psOutput: String?, psExitCode: Int32?) -> Bool {
        guard let psOutput, psExitCode == 0 else { return true }
        return psOutput.lowercased().contains("tailscale")
    }

    /// Known Tailscale CLI locations (Homebrew, standalone, and the App bundle).
    nonisolated static let tailscaleCLIPaths = [
        "/usr/local/bin/tailscale",
        "/opt/homebrew/bin/tailscale",
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
    ]

    /// Read tailscale status JSON (self only, no peers) from any known CLI path.
    private func readTailscaleStatusJSON() async -> [String: Any]? {
        if let override = tailscaleStatusOverrideForTests { return await override() }
        for path in Self.tailscaleCLIPaths where FileManager.default.fileExists(atPath: path) {
            guard let result = await runProcessAsync(path, arguments: ["status", "--json", "--self", "--peers=false"], timeout: 3.0) else {
                continue
            }
            if let jsonData = result.output.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] {
                return json
            }
        }
        return nil
    }
    
    /// Called from Refresh button - sends notification
    func refreshRoutes() {
        guard HelperManager.shared.isHelperInstalled else {
            log(.error, "Cannot refresh routes: helper not ready (\(HelperManager.shared.helperState.statusText))")
            // The most prominent button in the menu must never fail silently — this was a
            // click that did nothing, with the only evidence in a log nobody reads.
            NotificationManager.shared.notifyEnforcementFailed(
                reason: String(localized: "Can't refresh: the privileged helper is not running. Open Settings → Status to repair it.")
            )
            return
        }
        Task {
            await detectAndApplyRoutesAsync(sendNotification: true)
        }
    }
    
    /// Detects VPN/network state for display only, without applying or mutating
    /// any routes. Used when the privileged helper is not ready so the UI can
    /// show real status instead of hanging on the "Setting Up..." spinner.
    ///
    /// Startup-only: this deliberately runs without a ready helper to refresh
    /// display state. It must NEVER apply routes or touch /etc/hosts — all
    /// mutation stays gated on `HelperManager.shared.isHelperInstalled`.
    ///
    /// The detect sequence below mirrors the one in `detectAndApplyRoutesAsync()`;
    /// keep them in sync if VPN/gateway detection changes.
    func detectVPNStateOnly() async {
        let (connected, interface, detectedType) = await detectVPNInterface()
        isVPNConnected = connected
        vpnInterface = connected ? interface : nil
        vpnType = connected ? detectedType : nil
        localGateway = await detectLocalGateway()
        gatewayDetectedAt = localGateway != nil ? Date() : nil
        isLoading = false
        log(.info, "VPN state detected (display only): connected=\(connected), interface=\(interface ?? "none")")
    }

    func detectAndApplyRoutesAsync(sendNotification: Bool = false) async {
        guard !isConfigLoadFailed else {
            isLoading = false
            log(.warning, "Config failed to load — enforcing nothing, and removing anything this app left behind")
            // The latch blocks APPLY, never TEARDOWN. This method is the only caller of the
            // no-VPN startup sweep (:1535), which is what heals a killed previous run's
            // leftovers — VPN Only's bypass-all catch-alls included. Returning
            // early here left those in the kernel with nothing able to remove them, so an
            // unreadable config.json turned a recoverable state into a broken network.
            if HelperManager.shared.isHelperInstalled {
                await startupSweepIfNeeded(desired: [])
            }
            // The blocklist section too: with no rule to show, up to 100,000 blocked names would
            // be a block nobody can explain from the app.
            await removeBlockedHosts(reason: "config failed to load")
            return
        }
        isLoading = true
        let startEpoch = routeEpoch
        let clears = routeClears
        log(.info, "Starting VPN detection and route application...")
        
        // Detect user's DNS server (respects pre-VPN DNS configuration)
        await detectUserDNSServer()
        
        // Detect VPN interface
        let (connected, interface, detectedType) = await detectVPNInterface()
        isVPNConnected = connected
        vpnInterface = connected ? interface : nil
        vpnType = connected ? detectedType : nil
        
        log(.info, "VPN detection result: connected=\(connected), interface=\(interface ?? "none")")
        
        // Detect local gateway
        localGateway = await detectLocalGateway()
        log(.info, "Gateway detected: \(localGateway ?? "none")")
        // This network's profile, before the startup apply below puts its lists in.
        await selectNetworkProfileBeforeStartupApply()

        // Detect VPN gateway (needed for VPN Only mode)
        if connected {
            vpnGateway = await detectVPNGateway()
            log(.info, "VPN gateway detected: \(vpnGateway ?? "none")")
        } else {
            vpnGateway = nil
        }

        // Check helper status
        log(.info, "Helper installed: \(HelperManager.shared.isHelperInstalled)")
        // The blocklist section outlives the app: at launch the set is sent once, and the helper
        // writes nothing when the file already holds it. VPN or not, the lists block.
        requestBlockedHostsSync()

        // Apply routes if VPN is connected
        if !isVPNConnected { missedApply = nil }
        // The apply below skips when another operation holds the routes. A Refresh then waits for
        // it, and what already waited is the user's request, no longer the connect's.
        if routeClears == clears, isApplyingRoutes, localGateway != nil, sendNotification || missedApply != nil {
            noteMissedApply(automatic: false, forceReassert: sendNotification)
        }
        if isVPNConnected && routeClears != clears {
            log(.info, "Remove All Routes ran meanwhile, nothing is applied")
            isLoading = false
        } else if isVPNConnected && localGateway != nil {
            log(.success, "VPN detected via \(interface ?? "unknown") (\(detectedType?.rawValue ?? "unknown")), applying routes...")
            
            // Fast path: if we have DNS cache, apply instantly then refresh in background
            if !dnsDiskCache.isEmpty {
                log(.info, "Using cached DNS for instant startup...")
                let cacheApplied = await applyRoutesFromCache(forceReassert: sendNotification)
                isLoading = false
                if cacheApplied {
                    log(.info, "Routes applied from cache. Refreshing DNS in background...")
                }
                
                // Background refresh: re-resolve DNS and update routes if changed.
                // The handle is stored so beginShutdown() can cancel it — unowned, this
                // task once raced quit teardown and re-added 93 routes after removal.
                // A refresh already holding the route gate keeps the handle: this one would
                // only skip, and a re-route or the quit must still reach the one running.
                if !backgroundRefreshHoldsGate {
                    let scheduledEpoch = routeEpoch
                    backgroundRefreshTask = Task.detached { [weak self] in
                        await self?.backgroundDNSRefresh(sendNotification: sendNotification, scheduledEpoch: scheduledEpoch)
                    }
                }
            } else {
                // No cache: do full DNS resolution (first run)
                if sendNotification {
                    await applyAllRoutesWithNotification()
                } else {
                    await applyAllRoutes()
                }
                isLoading = false
                log(.info, "Startup complete. Routes: \(activeRoutes.count)")
            }
        } else if !isVPNConnected {
            log(.info, "No VPN connection detected")
            // With no VPN there is nothing this app should be routing — remove ANY tagged
            // leftovers from a crashed/killed previous run, catch-alls included. This is the
            // path that heals the "app off, public IP still wrong" report class on its own.
            await startupSweepIfNeeded(desired: [])
            isLoading = false
        } else if localGateway == nil {
            isLoading = false
            // Not when Remove All Routes ran meanwhile.
            if routeEpoch == startEpoch { noteMissedApply(automatic: false, forceReassert: sendNotification) }
        }

        // P1: start/stop proxy-route listeners to match config (no-op without proxy routes).
        await reconcileProxyListeners()
    }
    
    func refreshStatus() {
        if let override = refreshStatusOverrideForTests { override(); return }
        Task {
            await checkVPNStatus()
            // After, not before: checkVPNStatus may itself re-route, and this only has to
            // catch what the kernel dropped without any signal the app can otherwise see.
            await reconcileMissingRoutes()
            // The network, the VPN or its DNS servers may have moved under the wildcards.
            wildcards.requestSync()
            // And under the Routes method's guard (design L10).
            appRoutes.requestSync()
        }
    }
    
    /// True when the desired route set (destination+gateway pairs) already
    /// matches the active set, so a re-apply would be pure churn. forceReassert
    /// (the Refresh button) always returns false so it re-asserts; an empty
    /// desired set never skips.
    nonisolated static func shouldSkipReapply(desiredPairs: Set<String>, activePairs: Set<String>, forceReassert: Bool) -> Bool {
        !forceReassert && !desiredPairs.isEmpty && desiredPairs == activePairs
    }

    /// The single dispatch predicate for the custom-mode rule engine: it runs ONLY at
    /// schemaVersion >= 2 AND routingMode == .custom. A schemaVersion-1 config (even one
    /// whose mode says .custom) is the FAIL-SAFE case — it must take the legacy
    /// bypass/vpnOnly path, never the rule engine, because its routes/rules were not
    /// migrated. Extracted as a pure static so every apply path shares one definition
    /// and the fail-safe is unit-testable without driving the actor.
    nonisolated static func usesCustomEngine(schemaVersion: Int, routingMode: RoutingMode) -> Bool {
        schemaVersion >= 2 && routingMode == .custom
    }

    /// Whether the Bypass domain list and the services are what the kernel routes right now:
    /// the same test the menu bar uses before it calls `addDomain`. The GUI only shows these
    /// lists in that state, but the control socket can edit them in any mode, so the per-entry
    /// kernel work in addDomain/toggleDomain/removeDomain/toggleService checks it. Without it,
    /// a scripted edit in VPN Only or Custom mode would install a bypass route those modes do
    /// not want, or delete a route of the same name that belongs to the other list.
    var bypassListIsLive: Bool {
        config.routingMode != .vpnOnly
            && !Self.usesCustomEngine(schemaVersion: config.schemaVersion, routingMode: config.routingMode)
    }

    /// Apply all routes — acquires exclusive gate, skips if another operation is running.
    /// `orphanGrace` is passed by AUTO-triggered applies only (the reconnect settle path):
    /// it defers deleting routes that merely rotated out of DNS. User-initiated applies keep
    /// immediate deletion so an explicit removal takes effect at once.
    func applyAllRoutes(orphanGrace: Bool = false, forceReassert: Bool = false) async {
        guard acquireRouteOperation() else {
            log(.info, "Apply skipped: route operation in progress")
            return
        }
        defer { releaseRouteOperation() }
        await applyAllRoutesInternal(sendNotification: false, forceReassert: forceReassert, orphanGrace: orphanGrace)
    }

    /// After a helper update: the install stopped the old helper for a moment, so a batch that
    /// reached it then failed. Apply again once the running operation ends; unlike
    /// `applyAllRoutes`, a busy gate means wait, not skip (bounded at two minutes).
    func reapplyAfterHelperUpdate() async {
        var waits = 0
        while isApplyingRoutes && !isShuttingDown && waits < 240 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            waits += 1
        }
        guard !isShuttingDown, !isApplyingRoutes else { return }
        await applyAllRoutes()
    }

    /// Apply all routes and send notification (called from Refresh button)
    func applyAllRoutesWithNotification() async {
        guard acquireRouteOperation() else {
            log(.info, "Apply skipped: route operation in progress")
            return
        }
        defer { releaseRouteOperation() }
        // Refresh button: force a full re-assert (re-install every route) so the
        // user always has a way to recover from silent kernel-route clobbering.
        await applyAllRoutesInternal(sendNotification: true, forceReassert: true)
    }

    /// VPN Only mode installs bypass-all catch-all routes that
    /// structurally defeat a full-tunnel VPN. Under GlobalProtect that trips its
    /// route monitor and tears the tunnel down (the original incident), so EVERY
    /// route-applying path must refuse it. Returns true (and logs) when the apply
    /// should be skipped.
    /// Destinations whose route becomes STALE when the VPN goes away: anything egressing via the
    /// VPN gateway or bound to a tunnel interface, plus the VPN-Only catch-alls.
    ///
    /// Pure so it can be tested without a helper, a kernel, or a live VPN.
    ///
    /// The point of the split: in Bypass mode every route egresses via the LOCAL gateway, so a VPN
    /// disconnect leaves them all perfectly valid — those domains were already going direct, and
    /// they continue to. Tearing the whole set down and rebuilding it on reconnect was pure churn,
    /// and with a tunnel that reconnects often it dominated everything: one machine logged 15
    /// disconnects and 8 full 342-route rebuilds in a day, each rebuild firing hundreds of kernel
    /// route-change events that the VPN client itself then reacts to.
    nonisolated static func vpnBoundDestinations(
        activeRoutes: [ActiveRoute],
        localGateway: String?,
        catchAlls: Set<String>
    ) -> [String] {
        activeRoutes.compactMap { route in
            // The Routes method's routes are its own to remove, through the guarded delete: the
            // engine takes them out when it sees the VPN go (design C.5).
            if AppRouteSource.isAppRoute(route.source) { return nil }
            // Destination alone is not ownership: a user's Bypass range may spell exactly
            // "0.0.0.0/2". Only OUR catch-alls (matched by their recorded source) are stale
            // by fiat; the user's route is judged by its gateway like everything else.
            if catchAlls.contains(route.destination),
               route.source == ClassicRouteCompiler.catchAllSource { return route.destination }
            // Interface-scoped routes name a tunnel that is going away.
            if route.gateway.hasPrefix("iface:") { return route.destination }
            // Anything not egressing via the local gateway is VPN-bound.
            if let local = localGateway, route.gateway == local { return nil }
            return route.destination
        }
    }

    /// Catch-alls this app currently believes it owns. Used by the GlobalProtect refusal so it can
    /// remove what is already installed rather than only declining to add more.
    private var installedCatchAllDestinations: [String] {
        let catchAlls = Set(RouteCompiler.catchAllDestinations)
        return activeRoutes
            .filter { catchAlls.contains($0.destination) && $0.source == ClassicRouteCompiler.catchAllSource }
            .map { $0.destination }
    }

    private func refuseVPNOnlyUnderGlobalProtect() -> Bool {
        guard config.routingMode == .vpnOnly, vpnType == .globalProtect else { return false }
        log(.error, "VPN Only mode is disabled under GlobalProtect — its catch-all routes would tear down the GP tunnel. Use Bypass mode instead.")

        // Refusing to ADD is not enough on its own. GlobalProtect can come up *after* VPN Only has
        // already installed its catch-alls (vpnType follows the tunnel's owner, so it flips
        // mid-session), and the flap suppressor can turn a VPN swap into "still connected, new
        // interface" so the disconnect teardown never runs. The refusal then returned early and left
        // `0.0.0.0/1` + `128.0.0.0/1` pointing at the LOCAL gateway — more specific than GP's
        // default, so 100% of traffic silently left the tunnel while the app reported itself
        // healthy, and nothing would ever remove them. A guard that declines to add but tolerates
        // what is already there is not a guard.
        let stranded = installedCatchAllDestinations
        if !stranded.isEmpty {
            log(.warning, "Removing \(stranded.count) stranded VPN Only catch-all route(s) — they would route all traffic around GlobalProtect")
            Task { @MainActor in
                let result = await self.removeRoutesBatchVia(stranded)
                let removed = Set(stranded).subtracting(result.failedDestinations)
                self.activeRoutes.removeAll { removed.contains($0.destination) }
                NotificationManager.shared.notifyEnforcementFailed(
                    reason: String(localized: "VPN Only isn't available while GlobalProtect is connected. Its catch-all routes were removed so your traffic stays in the tunnel. Switch to Bypass mode.")
                )
            }
        }
        return true
    }

    /// Internal — gate-free, callers must hold the route operation lock.
    /// Checks routeEpoch before committing to detect preemption by removeAllRoutes.
    private func applyAllRoutesInternal(sendNotification: Bool, forceReassert: Bool = false,
                                        orphanGrace: Bool = false) async {
        let epoch = routeEpoch
        guard !isPaused else {
            log(.info, "Apply skipped: paused")
            return
        }

        guard let gateway = localGateway else {
            log(.error, "No local gateway available")
            NotificationManager.shared.notifyEnforcementFailed(
                reason: String(localized: "No network gateway was detected, so no routes could be applied.")
            )
            // A mode switch, a Resume or an edit of the whole list: its routes are already out.
            noteMissedApply(automatic: false, reported: true, forceReassert: forceReassert)
            return
        }
        missedApply = nil   // this is it, and it holds the gate

        // Refuse VPN Only under GlobalProtect on every apply path (see method).
        if refuseVPNOnlyUnderGlobalProtect() { return }

        // Custom mode: dispatch per rule via RouteCompiler, then return — the legacy
        // bypass/vpnOnly builder below is untouched (classic modes stay byte-identical).
        if Self.usesCustomEngine(schemaVersion: config.schemaVersion, routingMode: config.routingMode) {
            await applyCustomRoutesInternal(useCacheOnly: false, sendNotification: sendNotification, forceReassert: forceReassert)
            return
        }

        let isInverse = config.routingMode == .vpnOnly

        // VPN Only mode requires the VPN gateway for domain-specific routes
        if isInverse {
            guard let vpnGw = vpnGateway else {
                log(.error, "VPN Only mode requires a VPN gateway (is VPN connected?)")
                NotificationManager.shared.notifyEnforcementFailed(
                    reason: String(localized: "VPN Only needs a connected VPN. Nothing is being routed through the VPN right now.")
                )
                return
            }
            log(.info, "VPN Only mode: bypass-all via \(gateway), VPN domains via \(vpnGw)")
        }

        var failedCount = 0
        /// The names behind `failedCount`, with the entry each was resolved for.
        var unresolvedNames: [(domain: String, source: String)] = []

        // Clear DNS cache for fresh resolution
        dnsCache.removeAll()

        // Collect all domains to resolve (for parallel resolution)
        var allDomains: [(domain: String, source: String)] = []

        // Collect CIDR entries separately (routed directly, not DNS-resolved)
        var inverseCIDRs: [String] = []

        if isInverse {
            // VPN Only mode: resolve inverse domains (these go through VPN)
            // CIDR entries are routed directly as network routes, not DNS-resolved
            for domain in config.inverseDomains where domain.enabled && !domain.isWildcard {
                if domain.isCIDR {
                    inverseCIDRs.append(domain.domain)
                } else {
                    allDomains.append((domain.domain, domain.domain))
                }
            }
        } else {
            // Bypass mode: resolve bypass domains + service domains
            for domain in config.domains where domain.enabled && !domain.isWildcard {
                allDomains.append((domain.domain, domain.domain))
            }
            for service in config.services where service.enabled {
                for domain in service.resolvableDomains {
                    allDomains.append((domain, service.name))
                }
            }
        }

        // Resolve domains in parallel batches (truly parallel now with nonisolated DNS)
        log(.info, "Resolving \(allDomains.count) domains...")

        let batchSize = 100  // Large batch size - DNS resolution is truly parallel via GCD
        var index = 0

        // Capture values for nonisolated access
        let userDNS = detectedDNSServer
        let fallbackDNS = config.fallbackDNS
        let known = rebuildAnswers

        // In VPN Only mode, domain-specific routes go through VPN gateway
        let routeGateway = isInverse ? (vpnGateway ?? gateway) : gateway

        // Resolve every matcher (impure: DNS + cache + failed tracking), then hand the
        // already-resolved data to the pure ClassicRouteCompiler which builds the route set.
        // Groups are assembled in input order (a domain may appear under several sources, so we
        // carry the batch index rather than key by domain) — deterministic, and the emitted
        // route SET is identical to the old inline collection (see ClassicRouteCompiler).
        var resolvedGroups: [ClassicRouteCompiler.ResolvedGroup] = []
        while index < allDomains.count {
            let endIndex = min(index + batchSize, allDomains.count)
            let batch = Array(allDomains[index..<endIndex])

            // Sliding-window resolve: cap in-flight domain resolutions. Each domain fans out to
            // ~5 dig/curl subprocesses, so an unbounded 100-wide batch could spawn ~500 concurrent
            // processes — a fork storm that oversubscribes the GCD pool. Bound the in-flight count
            // so subprocess concurrency stays ~80. Results are reassembled in input order.
            let maxConcurrentResolves = 16
            let dnsResults = await withTaskGroup(of: (idx: Int, ips: [String]?).self) { group in
                var next = 0
                while next < batch.count && next < maxConcurrentResolves {
                    let i = next, item = batch[i]
                    group.addTask { (i, await Self.lookUp(item.domain, known: known, userDNS: userDNS, fallbackDNS: fallbackDNS)) }
                    next += 1
                }
                var results: [(idx: Int, ips: [String]?)] = []
                while let result = await group.next() {
                    results.append(result)
                    if next < batch.count {
                        let i = next, item = batch[i]
                        group.addTask { (i, await Self.lookUp(item.domain, known: known, userDNS: userDNS, fallbackDNS: fallbackDNS)) }
                        next += 1
                    }
                }
                return results.sorted { $0.idx < $1.idx }
            }

            for result in dnsResults {
                let item = batch[result.idx]
                if let ips = result.ips, !ips.isEmpty {
                    // DNS succeeded - use fresh IPs and update caches
                    if let firstIP = ips.first {
                        dnsCache[item.domain] = firstIP
                    }
                    dnsDiskCache[item.domain] = ips  // Update persistent cache
                    resolvedGroups.append(ClassicRouteCompiler.ResolvedGroup(source: item.source, ips: ips))
                } else if let cachedIPs = dnsDiskCache[item.domain], !cachedIPs.isEmpty {
                    // DNS failed but we have cached IPs - use them as fallback
                    log(.info, "Using cached IPs for \(item.domain)")
                    if let firstIP = cachedIPs.first {
                        dnsCache[item.domain] = firstIP
                    }
                    resolvedGroups.append(ClassicRouteCompiler.ResolvedGroup(source: item.source, ips: cachedIPs))
                } else {
                    failedDomains.insert(item.domain)
                    unresolvedNames.append((item.domain, item.source))
                    failedCount += 1
                }
            }

            index += batchSize
        }

        // Save updated DNS cache to disk
        saveDNSCache()
        // Every enabled entry was looked up: what did not answer replaces the last record.
        unresolvedLookups = Self.lookupRecord(unresolved: unresolvedNames)

        // Service IP ranges (bypass mode only — services are not used in VPN Only mode)
        var serviceRanges: [(source: String, range: String)] = []
        if !isInverse {
            for service in config.services where service.enabled {
                for range in service.ipRanges {
                    serviceRanges.append((service.name, range))
                }
            }
        }

        // Build the classic route set from the resolved data (pure + unit-tested).
        let build = ClassicRouteCompiler.build(
            isInverse: isInverse,
            localGateway: gateway,
            routeGateway: routeGateway,
            inverseCIDRs: inverseCIDRs,
            resolvedGroups: resolvedGroups,
            serviceRanges: serviceRanges
        )
        let routesToAdd: [(destination: String, gateway: String, isNetwork: Bool, source: String)] =
            build.routesToAdd.map { ($0.destination, $0.gateway, $0.isNetwork, $0.source) }
        let allSourceEntries: [(destination: String, gateway: String, source: String)] =
            build.allSourceEntries.map { ($0.destination, $0.gateway, $0.source) }

        // Crash recovery, as on the cache path: a first run, or a setup whose routes are all
        // learned (Routes only), has no DNS cache and starts here.
        await startupSweepBeforeApply(wanted: routesToAdd.map { $0.destination })

        // Diff-before-mutate (VPN-Bypass-3sc.2): if the desired route set already
        // matches what is active (same destination+gateway pairs), re-running
        // delete-before-add for every route is pure churn that pressures the VPN's
        // route monitor — the GlobalProtect teardown trigger — for no benefit. Skip
        // it on automatic applies. The Refresh button forces a re-assert; the
        // interface-change and import paths clear activeRoutes first, so this never
        // blocks a genuine change.
        let desiredPairs = Set(routesToAdd.map { "\($0.destination)|\($0.gateway)" })
        let activePairs = Set(listedRoutes.map { "\($0.destination)|\($0.gateway)" })
        if Self.shouldSkipReapply(desiredPairs: desiredPairs, activePairs: activePairs, forceReassert: forceReassert) {
            // active == desired means no graced orphan is outstanding, so any grace history
            // left in the map belongs to destinations that are desired again (or gone) and
            // must be forgiven here — this return skips commitAppliedRoutes, where that
            // forgiveness normally happens. Without it, a retain → restore → rotate-out
            // sequence would age the route from its ORIGINAL timestamp and delete it
            // immediately instead of granting a fresh TTL.
            orphanFirstSeen.removeAll()
            log(.info, "Routes already current (\(activePairs.count)) — skipping re-apply to avoid route-table churn")
            lastUpdate = Date()
            appliedMode = config.routingMode
            // The routes are live (a skip needs a non-empty desired set), so wildcards learn
            // again, as after a commit: a Resume whose pause could not remove them lands here.
            resumeLearningAfterSkip(epoch: epoch)
            return
        }

        log(.info, "Adding \(routesToAdd.count) routes via batch operation...")
        
        // Apply all routes in batch (single XPC call for massive speedup)
        var batchFailureCount = 0
        var batchFailedDests: Set<String> = []
        var batchError: String?
        if HelperManager.shared.isHelperInstalled {
            let helperRoutes = routesToAdd.map { (destination: $0.destination, gateway: $0.gateway, isNetwork: $0.isNetwork) }
            let result = await addRoutesBatchTracked(routes: helperRoutes)
            batchFailureCount = result.failureCount
            batchFailedDests = Set(result.failedDestinations)
            batchError = result.error

            if result.failureCount > 0 {
                log(.warning, "Batch route add: \(result.successCount) succeeded, \(result.failureCount) failed (\(result.failedDestinations.prefix(3).joined(separator: ", "))...)")
            }
        } else {
            log(.error, "Cannot add routes: helper not ready (\(HelperManager.shared.helperState.statusText))")
            NotificationManager.shared.notifyEnforcementFailed(
                reason: String(localized: "The privileged helper isn't ready, so no routes could be applied.")
            )
            return
        }

        let committed = await commitAppliedRoutes(routesToAdd: routesToAdd, allSourceEntries: allSourceEntries, batchFailedDests: batchFailedDests, epoch: epoch, logLabel: "", orphanGrace: orphanGrace)
        guard committed else { return }

        let confirmedUniqueCount = uniqueRouteCount
        let totalFailures = failedCount + batchFailureCount
        let failures = RouteFailure.unresolved(unresolvedNames)
            + RouteFailure.batch(.notRouted, failed: batchFailedDests,
                                 sources: routesToAdd.map { ($0.destination, $0.source) }, error: batchError,
                                 vpnGateway: vpnGateway, otherGateways: protectedVPNGateways)
        lastRouteChange = RouteChangeOutcome(kind: .applied, at: Date(), routeCount: routedAddressCount, failedCount: totalFailures, failures: failures)
        // The last check described the routes before this apply; a stale wrong-way or broken
        // result must not keep the pill amber over routes that were just put back.
        clearRouteCheck()

        if failedCount > 0 {
            log(.warning, "Applied \(confirmedUniqueCount) unique routes (\(failedCount) domains failed DNS)")
            for domain in failedDomains {
                log(.warning, "  ✗ \(domain)")
            }
            failedDomains.removeAll()
        } else if batchFailureCount > 0 {
            log(.warning, "Applied routes (\(batchFailureCount) kernel failures — counts approximate until verified)")
            failedDomains.removeAll()
        } else {
            log(.success, "Applied \(confirmedUniqueCount) unique routes")
            failedDomains.removeAll()
        }

        // Only send notification when explicitly requested (Refresh button), and not while a
        // VPN kill switch makes the routes have no effect: the count would read as success.
        if sendNotification && routedAddressCount > 0 && vpnKillSwitch == nil {
            NotificationManager.shared.notifyRoutesApplied(count: routedAddressCount, failedCount: totalFailures)
        }

        // Verify routes — always when batch had failures, otherwise per config
        if config.verifyRoutesAfterApply || batchFailureCount > 0 {
            await verifyRoutes()
        }
    }
    
    // MARK: - Custom-mode engine (schemaVersion >= 2 && routingMode == .custom)

    /// Custom-mode apply. Resolves each enabled rule's matcher to concrete destinations,
    /// compiles them to a kernel-route batch via RouteCompiler, and installs it with the
    /// SAME batch-add + orphan-cleanup + epoch/commit/hosts discipline as the legacy full
    /// apply — so the hard-won GP-teardown guards are inherited, not re-derived. Kernel
    /// routes are emitted only for egresses that need them; proxy/tailscale/primary-VPN
    /// destinations are served by their loopback listeners and emit nothing here.
    ///
    /// Gate-free: callers already hold the route-operation lock (matches
    /// applyAllRoutesInternal). `useCacheOnly` mirrors applyRoutesFromCache — domains
    /// resolve from dnsDiskCache with no live DNS, for instant startup. Returns true when
    /// an apply was attempted (false on missing gateway / preemption).
    @discardableResult
    private func applyCustomRoutesInternal(useCacheOnly: Bool, sendNotification: Bool, forceReassert: Bool = false) async -> Bool {
        let epoch = routeEpoch
        let lists = (rules: config.rules, routes: config.routes)
        guard !isPaused else { return false }

        guard let gateway = localGateway else {
            log(.error, "Custom routing: no local gateway available")
            return false
        }

        // Resolve every enabled rule's matcher to concrete kernel destinations.
        let resolved = await resolveRuleDestinations(useCacheOnly: useCacheOnly)

        // Multi-VPN: enumerate the live tunnels once so a route pinned to a SPECIFIC
        // VPN resolves to an `iface:utunX` kernel route. A `.vpnDefault`/primary route
        // still emits nothing (stays on the OS default); proxy/tailscale egresses are
        // served by loopback listeners, not kernel routes.
        //
        // listVPNLinks() shells out to ifconfig + tailscale status. Only a route that
        // both is reachable from an ENABLED rule AND pins a specific tunnel (egress
        // .vpnDefault + a .interface selector — exactly when ifaceGateway can return a
        // non-nil token) ever consumes the link set. When none do — the common case with
        // no multi-VPN pinning — skip the enumeration entirely and spawn zero extra
        // processes; the compiler then sees an empty link set and every .vpnDefault route
        // stays on the OS default, unchanged.
        let pinned = pinnedRoutes
        let links = pinned.isEmpty ? [] : await listVPNLinks()
        // The VPN is up, so no tunnel at all is a reading that failed: the routes in place stay.
        // So does what was in doubt about them.
        let unread = !pinned.isEmpty && links.isEmpty && isVPNConnected && lastUpdate != lastTeardownAt
        let pinsNow = unread ? (appliedPins ?? [:]).filter { pin in pinned.contains { $0.id == pin.key } } : pins(pinned, links: links)
        let inDoubt = unread ? unsureGateways : gatewaysInDoubt(links)
        let compiledAll = RouteCompiler.compileAll(
            resolvedRules: resolved,
            routes: config.routes,
            localGateway: gateway,
            ifaceGatewayForRoute: { route in
                if !unread { _ = self.ifaceGateway(for: route, links: links) }   // logs a pin that is not up
                return pinsNow[route.id]
            }
        )
        var compiled = compiledAll.routes

        // Generalized GlobalProtect guard: never install a catch-all into a non-primary
        // egress while GP is up (every compiled kernel route is non-primary). Custom mode
        // is per-rule and shouldn't produce catch-alls, but refuse defensively — this is
        // the custom-engine analog of refuseVPNOnlyUnderGlobalProtect().
        let guarded = RouteCompiler.guardCatchAllUnderGlobalProtect(compiled, isGlobalProtect: vpnType == .globalProtect)
        if !guarded.refused.isEmpty {
            for r in guarded.refused {
                log(.error, "Custom routing: refusing catch-all \(r.destination) into a non-primary egress under GlobalProtect — it would tear down the GP tunnel.")
            }
            compiled = guarded.kept
        }

        var routesToAdd: [(destination: String, gateway: String, isNetwork: Bool, source: String)] = []
        var allSourceEntries: [(destination: String, gateway: String, source: String)] = []
        for r in compiled {
            // A rule's pattern is its routes' source. One that reads as a per-app source (a
            // service id "app:<uuid>" from an imported file) would hide its routes from every
            // listed-route path, so it is tracked under a source that does not parse.
            let source = AppRouteSource.unreserved(r.source)
            routesToAdd.append((destination: r.destination, gateway: r.gateway, isNetwork: r.isNetwork, source: source))
            allSourceEntries.append((destination: r.destination, gateway: r.gateway, source: source))
        }

        // Crash recovery, as on the classic paths, from the cache or not. The blocks the rules
        // want are kept too: swept here, they would be off until `applyRuleBlocks` below.
        await startupSweepBeforeApply(wanted: routesToAdd.map { $0.destination } + compiledAll.blocks.map(\.destination))

        // Diff-before-mutate: skip a no-op re-apply to avoid route-table churn that
        // pressures a VPN's route monitor (same guard the legacy full apply uses).
        let desiredPairs = Set(routesToAdd.map { "\($0.destination)|\($0.gateway)" })
        let activePairs = Set(listedRoutes.map { "\($0.destination)|\($0.gateway)" })
        if Self.shouldSkipReapply(desiredPairs: desiredPairs, activePairs: activePairs, forceReassert: forceReassert) {
            // Same grace-history forgiveness as the classic skip path (see there for why).
            orphanFirstSeen.removeAll()
            log(.info, "Custom routes already current (\(activePairs.count)) — skipping re-apply to avoid route-table churn")
            lastUpdate = Date()
            appliedMode = config.routingMode
            // As the classic skip path; a teardown since the start leaves its blocks out too.
            guard resumeLearningAfterSkip(epoch: epoch) else { return false }
            appliedPins = pinsNow
            forgetPinReading(stillUnsure: inDoubt)
            customAddFailures = []
            // No route changed, but a block may have: a rule edited, switched off or moved to another route.
            await applyRuleBlocks(compiledAll.blocks, epoch: epoch)
            // The list rules' names too; nothing is sent when they are the ones the helper holds.
            requestBlockedHostsSync()
            return true
        }

        log(.info, "Custom routing: applying \(routesToAdd.count) kernel route(s) from \(resolved.count) rule(s)...")

        var batchFailureCount = 0
        var batchFailedDests: Set<String> = []
        var batchError: String?
        // Those in doubt are not written: one that is in stays, one that is not counts as failed
        // and is tried again when the doubt is gone.
        let held = Set(routesToAdd.filter { inDoubt.contains($0.gateway) && !activePairs.contains("\($0.destination)|\($0.gateway)") }.map(\.destination))
        if !routesToAdd.isEmpty {
            if HelperManager.shared.isHelperInstalled {
                let helperRoutes = routesToAdd.filter { !inDoubt.contains($0.gateway) }
                    .map { (destination: $0.destination, gateway: $0.gateway, isNetwork: $0.isNetwork) }
                let result = helperRoutes.isEmpty ? (successCount: 0, failureCount: 0, failedDestinations: [], error: nil)
                    : await addRoutesBatchTracked(routes: helperRoutes)
                batchFailureCount = result.failureCount + held.count
                batchFailedDests = Set(result.failedDestinations).union(held)
                batchError = result.error
                if result.failureCount > 0 {
                    log(.warning, "Custom route batch: \(result.successCount) succeeded, \(result.failureCount) failed (\(result.failedDestinations.prefix(3).joined(separator: ", "))...)")
                }
            } else {
                log(.error, "Cannot add custom routes: helper not ready (\(HelperManager.shared.helperState.statusText))")
                return false
            }
        }

        let committed = await commitAppliedRoutes(routesToAdd: routesToAdd, allSourceEntries: allSourceEntries, batchFailedDests: batchFailedDests, epoch: epoch, logLabel: "Custom ")
        guard committed else { return false }
        appliedPins = pinsNow
        forgetPinReading(stillUnsure: inDoubt)
        customAddFailures = routesToAdd.filter { batchFailedDests.contains($0.destination) }
            .map { .init(destination: $0.destination, gateway: $0.gateway, isNetwork: $0.isNetwork, source: $0.source) }
        customFailuresGateway = gateway
        customFailuresLists = lists
        // The blocks go in after the routes are committed: the stale-route cleanup above removes by
        // destination, and would take a block just put on an address a rule used to route.
        await applyRuleBlocks(compiledAll.blocks, epoch: epoch)
        // The list rules' names; nothing is sent when they are the ones the helper holds.
        requestBlockedHostsSync()

        let confirmedUniqueCount = uniqueRouteCount
        // A service rule's routes are recorded under the service id; Problems names the service.
        var serviceRuleNames: [String: String] = [:]
        for rule in config.rules where rule.matchType == .service {
            if let service = config.services.first(where: { $0.id == rule.pattern }) {
                serviceRuleNames[rule.pattern] = service.name
            }
        }
        let failures = RouteFailure.batch(.notRouted, failed: batchFailedDests,
                                          sources: routesToAdd.map { ($0.destination, serviceRuleNames[$0.source] ?? $0.source) },
                                          error: batchError, vpnGateway: vpnGateway, otherGateways: protectedVPNGateways)
        lastRouteChange = RouteChangeOutcome(kind: .applied, at: Date(), routeCount: routedAddressCount, failedCount: batchFailureCount, failures: failures)
        // The last check described the routes before this apply; a stale wrong-way or broken
        // result must not keep the pill amber over routes that were just put back.
        clearRouteCheck()
        if batchFailureCount > 0 {
            log(.warning, "Applied custom routes (\(batchFailureCount) kernel failures — counts approximate until verified)")
        } else {
            log(.success, "Applied \(confirmedUniqueCount) unique custom route(s)")
        }

        if sendNotification && routedAddressCount > 0 && vpnKillSwitch == nil {
            NotificationManager.shared.notifyRoutesApplied(count: routedAddressCount, failedCount: batchFailureCount)
        }

        if config.verifyRoutesAfterApply || batchFailureCount > 0 {
            await verifyRoutes()
        }
        return true
    }

    /// Resolve each enabled rule's matcher to concrete kernel destinations for the custom
    /// engine, in first-match (ascending `order`) order:
    ///   • .ip      → the address itself (host route).
    ///   • .cidr    → the block itself (network route).
    ///   • .domain  → resolved IPs (live, or dnsDiskCache when useCacheOnly / on failure).
    ///   • .service → its domains resolved to IPs + its static ipRanges.
    ///   • .suffix / .process → nothing (not kernel-routable — a listener/NE engine
    ///     handles those, not the routing table; skipped with no error).
    ///
    /// DNS is resolved for the WHOLE rule set up front, de-duplicated and IN PARALLEL
    /// (the same withTaskGroup + resolveIPsParallel machinery the legacy full-apply uses),
    /// so a domain/service-heavy rule set applies in ~one DNS round-trip instead of one
    /// per domain serially. The matching itself is delegated to the pure
    /// `RuleDestinationBuilder` (unit-testable in isolation). Live resolution refreshes
    /// dnsCache/dnsDiskCache so the hosts file + cache stay consistent, mirroring legacy;
    /// a host that resolves to NOTHING (no live IPs, no cache) is surfaced like legacy —
    /// logged, tracked in failedDomains, and retried in 15s via `scheduleRetry`.
    private func resolveRuleDestinations(useCacheOnly: Bool) async -> [(rule: Rule, dests: [(value: String, isNetwork: Bool)])] {
        // The full de-duplicated hostname set across ALL enabled rules — resolved once,
        // even when the same host is reachable via two rules.
        let geosite = geositeExpansions()
        let hosts = RuleDestinationBuilder.hostsToResolve(rules: config.rules, services: config.services, geosite: geosite,
                                                          routes: config.routes)

        // Build the host→IPs map. Cache-only (instant startup) reads the disk cache with
        // no live DNS and never flags failures (a live apply follows). The live path
        // resolves in parallel and reports the hosts that resolved to nothing.
        let resolvedMap: [String: [String]]
        if useCacheOnly {
            var m: [String: [String]] = [:]
            for host in hosts { m[host] = dnsDiskCache[host] ?? [] }
            resolvedMap = m
        } else {
            let (map, failed, cacheDirty) = await resolveHostsParallel(Array(hosts))
            resolvedMap = map
            if cacheDirty { saveDNSCache() }
            // Fix: custom-mode DNS failures were fully silent. Surface them exactly like
            // the legacy path — the ✗ log line, a failedDomains entry, and the same 15s
            // retry — so a domain that can't resolve doesn't just silently drop its route.
            // Clear the ones that resolved this round first, so failedDomains tracks only
            // the currently-failing hosts (it's shared with the legacy path, which logs +
            // clears it, so stale entries must not leak across a mode switch).
            let failedSet = Set(failed)
            // The names of a site list are not the user's own entries: a list of thousands has names
            // that no longer exist, and re-resolving the whole rule set every 15 seconds for them
            // would never stop. They are counted once and not retried.
            let entryNames = RuleDestinationBuilder.hostsToResolve(
                rules: config.rules.filter { $0.matchType != .geosite }, services: config.services, routes: config.routes)
            for host in hosts where !failedSet.contains(host) { failedDomains.remove(host) }
            let unresolved = Self.partitionUnresolved(failed, entryNames: entryNames)
            for host in unresolved.retry {
                failedDomains.insert(host)
                log(.warning, "  ✗ \(host)")
                scheduleRetry(for: host)
            }
            if unresolved.inLists > 0 {
                log(.info, "\(unresolved.inLists) name(s) in site lists did not resolve; they are not retried")
            }
        }

        return RuleDestinationBuilder.build(rules: config.rules, services: config.services, resolved: resolvedMap,
                                            geoip: geoipRanges(), geosite: geosite, routes: config.routes)
    }

    /// The names that did not resolve, split into the user's own entries (logged, kept in
    /// `failedDomains` and retried) and the names of a site list (only counted).
    nonisolated static func partitionUnresolved(_ failed: [String], entryNames: Set<String>) -> (retry: [String], inLists: Int) {
        (failed.filter(entryNames.contains), failed.filter { !entryNames.contains($0) }.count)
    }

    /// Resolve a de-duplicated host list in parallel, reusing the SAME withTaskGroup +
    /// resolveIPsParallel machinery (up to 100 concurrent) the legacy full-apply uses —
    /// no second resolver. Returns: the host→IPs map (live IPs, or the disk-cache
    /// fallback when live resolution fails), the hosts that resolved to NOTHING (neither
    /// live nor cache — the caller logs + retries them), and whether the disk cache
    /// changed. Cache-update semantics match the custom path's former serial resolver: a
    /// live hit refreshes dnsDiskCache + dnsCache; a miss falls back to the disk cache
    /// for the value without touching dnsCache. `stopIf`: asked between lookups; once true, the
    /// hosts not asked yet are left out of the map. `cacheAnswers`: whether the disk cache stands in
    /// for a host that did not answer.
    private func resolveHostsParallel(_ hosts: [String], cacheAnswers: Bool = true, stopIf: () -> Bool = { false }) async -> (resolved: [String: [String]], failed: [String], cacheDirty: Bool) {
        guard !hosts.isEmpty else { return ([:], [], false) }
        let userDNS = detectedDNSServer
        let fallbackDNS = config.fallbackDNS
        let known = rebuildAnswers
        let batchSize = 100  // DNS resolution is truly parallel via GCD (nonisolated)

        var resolved: [String: [String]] = [:]
        var failed: [String] = []
        var cacheDirty = false

        var index = 0
        while index < hosts.count, !stopIf() {
            let endIndex = min(index + batchSize, hosts.count)
            let batch = Array(hosts[index..<endIndex])
            // A sliding window, as the classic path uses: each host fans out to about five dig/curl
            // processes, and a list of thousands of names must not start them all at once.
            let maxConcurrentResolves = 16
            let dnsResults = await withTaskGroup(of: (host: String, ips: [String]?).self) { group in
                var next = 0
                func add() {
                    let host = batch[next]
                    next += 1
                    group.addTask { (host, await Self.lookUp(host, known: known, userDNS: userDNS, fallbackDNS: fallbackDNS)) }
                }
                while next < batch.count && next < maxConcurrentResolves { add() }
                var results: [(host: String, ips: [String]?)] = []
                while let r = await group.next() {
                    results.append(r)
                    if next < batch.count, !stopIf() { add() }
                }
                return results
            }
            for r in dnsResults {
                if let ips = r.ips, !ips.isEmpty {
                    resolved[r.host] = ips
                    dnsDiskCache[r.host] = ips
                    if let first = ips.first { dnsCache[r.host] = first }
                    cacheDirty = true
                } else if cacheAnswers, let cached = dnsDiskCache[r.host], !cached.isEmpty {
                    resolved[r.host] = cached
                } else {
                    resolved[r.host] = []
                    failed.append(r.host)
                }
            }
            index += batchSize
        }
        return (resolved, failed, cacheDirty)
    }

    /// Remove all routes — always proceeds (critical teardown for disconnect/quit/clear).
    /// Does NOT acquire the route operation gate so it cannot be blocked by a running operation.
    /// Increments routeEpoch so in-flight applies detect preemption and abort before committing.
    /// - Parameter keepingBlocked: leave VPN Only's blocks in place (the drop teardown, which
    ///   has just put them there). Every other caller (quit, a mode switch, Remove All Routes)
    ///   takes them out too.
    /// - Parameter releasingBlocklist: take the list rules' /etc/hosts section out too (Remove All
    ///   Routes, from the menu or `vpnb routes.clear`). Every other caller leaves it: it stays
    ///   across a quit, a pause, a mode switch's rebuild and a VPN drop (HostsBlocklist.swift).
    func removeAllRoutes(keepingBlocked: Bool = false, releasingBlocklist: Bool = false) async {
        routeEpoch &+= 1
        // Remove All Routes: an apply still waiting for its turn would put them back.
        if releasingBlocklist {
            cancelQueuedApplies()
            pendingModeApply = nil
            routeClears &+= 1
        }
        // A restore must not start while this runs: it would capture the new epoch, put back a
        // route this has already deleted, and this would then forget it (`reconcileMissingRoutes`).
        removingAll += 1
        // Before the first await, so before the list below: no wildcard route joins the model
        // after it (`WildcardEngine.beginRemoveAll`).
        wildcards.beginRemoveAll()
        defer {
            wildcards.endRemoveAll()
            removingAll -= 1
            // A late owner's restore waited for this to finish (`checkJoinedOwners`).
            if removingAll == 0, joinedOwnerRestorePending {
                joinedOwnerRestorePending = false
                checkJoinedOwners()
            }
        }
        // Before the first await: the Routes method learns nothing more while this runs, so no
        // per-app route lands after its guarded release below.
        appRoutes.suspendForRemoveAll()
        // Sweep the union of what the model tracks AND what was pushed to the kernel but
        // never committed (pendingKernelAdds) — the latter is invisible to the model by
        // design of the epoch guard, and was the strand mechanism on 2026-08-07. A block is
        // never in it: removal is by destination, so a block's address would lose its block. When
        // the blocks go too, one that a DNS refresh replaced with a route is that route.
        // Per-app routes (`app:`) are left out: they go only through the guarded delete, below.
        let destinations = Array(Set(activeRoutes.filter { !AppRouteSource.isAppRoute($0.source) }.map { $0.destination })
            .union(pendingKernelAdds)
            .subtracting(keepingBlocked ? blockedDestinations : blockedDestinations.subtracting(activeRoutes.map(\.destination))))

        var failedDests: Set<String> = []
        // What each address was routed for, read before the model forgets it.
        let routedFor = activeRoutes.map { (destination: $0.destination, source: $0.source) }
        // The Routes method's addresses, removed through its guarded delete: one whose entry is
        // still there afterwards was not removed, and the result says so with the rest.
        let appDestinations = Set(activeRoutes.filter { AppRouteSource.isAppRoute($0.source) }.map(\.destination))
        /// Each failed address with its own batch's reason, for Status > Problems.
        var removeFailures: [RouteFailure] = []
        var appReleased = false
        if !destinations.isEmpty {
            if HelperManager.shared.isHelperInstalled || removeRoutesBatchOverrideForTests != nil {
                // Remove the catch-all routes (the bypass-all set, or a custom 0.0.0.0/0)
                // FIRST, in their own fast batch. If a time-capped quit cuts teardown short,
                // the full-tunnel-defeating catch-alls are already gone rather than stranded
                // (leaving the machine forcing all traffic at a now-dead gateway).
                let catchAlls = destinations.filter { RouteCompiler.catchAllDestinations.contains($0) }
                let rest = destinations.filter { !RouteCompiler.catchAllDestinations.contains($0) }
                if !catchAlls.isEmpty {
                    let r = await removeRoutesBatchVia(catchAlls)
                    failedDests.formUnion(r.failedDestinations)
                    removeFailures += RouteFailure.batch(.notRemoved, failed: Set(r.failedDestinations),
                                                         sources: routedFor, error: r.error)
                }
                // The Routes method's routes, through the guarded delete only (design C.5), never
                // the generic batch, which deletes by destination whatever route is there. After
                // the catch-alls, so a time-capped quit spends its first write on them, and before
                // the rest, which can be long. An address a listed entry shares is left to that
                // batch. A removal that fails keeps its entry, and the engine tries it again.
                await appRoutes.releaseForRemoveAll()
                appReleased = true
                if !rest.isEmpty {
                    let result = await removeRoutesBatchVia(rest)
                    failedDests.formUnion(result.failedDestinations)
                    removeFailures += RouteFailure.batch(.notRemoved, failed: Set(result.failedDestinations),
                                                         sources: routedFor, error: result.error)
                    if result.failureCount > 0 {
                        log(.warning, "Batch route removal: \(result.successCount) succeeded, \(result.failureCount) failed — retaining failed entries in model")
                    } else {
                        log(.info, "Batch route removal: \(result.successCount) routes removed")
                    }
                }
            } else {
                log(.error, "Cannot remove routes: helper not ready (\(HelperManager.shared.helperState.statusText)) — retaining \(destinations.count) route(s) in the model so they can still be removed later")
                // Every destination is still installed in the kernel: the helper never ran, so
                // nothing was removed. Treat them ALL as failed.
                //
                // Falling through with an empty `failedDests` reached `activeRoutes.removeAll()`
                // below, which stranded the routes AND destroyed the only record that they are
                // ours — route ownership lives nowhere else. That is reachable on an ordinary
                // quit (the helper can be booted out, or simply not ready), and it strands
                // silently, immediately after logging that cleanup was impossible. In VPN Only
                // the survivors can include the catch-alls, which then steer every connection
                // around the tunnel with nothing left able to identify or remove them.
                failedDests.formUnion(destinations)
                removeFailures = RouteFailure.batch(.notRemoved, failed: Set(destinations), sources: routedFor,
                                                    error: String(localized: "the helper is not running"))
            }
        }
        // With no other route to remove (or no helper for them), the Routes method's go here.
        if !appReleased { await appRoutes.releaseForRemoveAll() }

        // After the catch-alls: a time-capped quit must spend its first write on them.
        if !keepingBlocked {
            await releaseBlocks(reason: "all routes removed")
            await releaseRuleBlocks(reason: "all routes removed")
        }
        if releasingBlocklist {
            await removeBlockedHosts(reason: "Remove All Routes")
        }

        cancelAllRetries()
        // A failed removal must keep its record. The retention filter below only keeps entries
        // already in activeRoutes — a pending-only destination (pushed to the kernel but never
        // committed to the model) would lose its record here, so append one first.
        let trackedBeforeRetention = Set(activeRoutes.map { $0.destination })
        for dest in failedDests where !trackedBeforeRetention.contains(dest) && pendingKernelAdds.contains(dest) {
            activeRoutes.append(ActiveRoute(destination: dest, gateway: localGateway ?? "", source: "pending-sweep-retry", timestamp: Date()))
        }
        pendingKernelAdds.removeAll()
        // A per-app entry still here is one whose guarded delete failed: it stays with its route.
        if !failedDests.isEmpty {
            // Retain entries for destinations that failed kernel removal — they're still live
            activeRoutes.removeAll { !failedDests.contains($0.destination) && !AppRouteSource.isAppRoute($0.source) }
        } else {
            activeRoutes.removeAll { !AppRouteSource.isAppRoute($0.source) }
        }
        // Remove All Routes: what could not go must not bring the others back on another network.
        if releasingBlocklist { leftoverRouteIDs = Set(activeRoutes.filter { !AppRouteSource.isAppRoute($0.source) }.map(\.id)) }
        clearRouteCheck()
        dnsCache.removeAll()
        lastUpdate = Date()
        lastTeardownAt = lastUpdate
        if config.manageHostsFile {
            if activeRoutes.isEmpty {
                await cleanHostsFile()
            } else {
                // Some routes retained due to failed removal — keep hosts in sync
                await updateHostsFile()
            }
        }

        // The Routes method's in-flight adds, only through the guarded delete (design L1).
        await sweepPendingAppKernelAdds()

        // The forwarder stops with the routes, and its resolver files go with it.
        await wildcards.routesCleared()
        // The guarded release above keeps a per-app route a wildcard answered with just before
        // the stop, until the app drains that record (`learnedSinceDrain`). The forwarder is
        // stopped now and its record no longer counts, so release what is left: otherwise a quit
        // leaves the route until the next launch.
        if activeRoutes.contains(where: { AppRouteSource.isAppRoute($0.source) }) {
            let appBefore = Set(activeRoutes.filter { AppRouteSource.isAppRoute($0.source) }.map(\.destination))
            await appRoutes.releaseForRemoveAll()
            // An address whose per-app entry went here and that no entry tracks now went through
            // the guarded delete, which confirmed it holds no route of ours. A generic delete that
            // failed there before (the address of a listed add still in flight, left to it by the
            // first release) is moot then. One another entry holds (a service enabled during the
            // wait) lost only the per-app entry, without a delete: its failure stays.
            let released = appBefore.subtracting(activeRoutes.map(\.destination))
            if !released.isEmpty {
                failedDests.subtract(released)
                removeFailures.removeAll { released.contains($0.target) }
            }
        }
        // A removal with nothing installed is a no-op and must not hide the last apply's result.
        // Per-app routes count as installed: removing only those is an operation too. After the
        // second per-app release, so a route it removed is not reported as left.
        if !destinations.isEmpty || !appDestinations.isEmpty {
            let appFailed = Self.appRemovalFailures(before: appDestinations, after: activeRoutes)
            let newAppFailed = appFailed.subtracting(failedDests)
            let failures = removeFailures + RouteFailure.batch(.notRemoved, failed: newAppFailed, sources: routedFor, error: nil)
            lastRouteChange = RouteChangeOutcome(kind: .removedAll, at: Date(), routeCount: routedAddressCount,
                                                 failedCount: failedDests.union(appFailed).count, failures: failures)
        }
        // The Routes method waits for the next apply.
        await appRoutes.routesCleared()

        log(.info, activeRoutes.isEmpty ? "All routes removed" : "Routes removed (\(activeRoutes.count) entries retained from failed kernel removals)")
    }
    
    /// The per-app addresses a Remove All Routes did not remove: those `before` whose per-app
    /// entry is still tracked once the guarded release ran (it keeps the entry of a failed delete).
    nonisolated static func appRemovalFailures(before: Set<String>, after routes: [ActiveRoute]) -> Set<String> {
        before.intersection(routes.filter { AppRouteSource.isAppRoute($0.source) }.map(\.destination))
    }

    // MARK: - Pause

    /// Takes the app's routes out, so traffic follows the VPN's own routes, until `length` is
    /// up or Resume. Refused when removing the routes is not safe in this config
    /// (`PauseGate.blocker`). Pausing again while paused replaces the length. Returns how many
    /// addresses are still routed: a removal that failed keeps them, and the dropdown then says
    /// so with Retry instead of Paused.
    @discardableResult
    func pause(for length: PauseLength) async -> Result<Int, PauseRefusal> {
        guard !isShuttingDown else { return .failure(.shuttingDown) }
        guard !isConfigLoadFailed else { return .failure(.configUnreadable) }
        if let blocker = PauseGate.blocker(config, isPaused: isPaused, vpnConnected: vpnMayBeConnected,
                                           routedCount: activeRoutes.count) {
            log(.info, "Pause refused: \(PauseGate.message(blocker))")
            return .failure(.blocked(blocker))
        }
        // The state first: from here every path that would install a route refuses.
        pauseState = PauseState(length: length, since: Date(), mode: config.routingMode)
        schedulePauseTimer()
        // Drop whatever is queued to install routes: a settle-gated apply, a latched re-route,
        // a deferred DNS refresh, a Resume apply, per-domain DNS retries (removeAllRoutes).
        cancelQueuedApplies()
        dnsRefreshRetryTask?.cancel()
        dnsRefreshRetryTask = nil
        log(.info, "Paused \(length.logText): removing the app's routes")
        pauseRemovalRunning = true
        await removeAllRoutes()
        pauseRemovalRunning = false
        let left = Set(activeRoutes.map(\.destination)).count
        if left > 0 {
            log(.warning, "Paused, but \(left) route(s) could not be removed and are still in place")
        }
        return .success(left)
    }

    /// Forgets every apply that waits for its turn: after a connect, for the router, after a
    /// Resume, or a re-route.
    private func cancelQueuedApplies() {
        reconnectSettleTask?.cancel()
        reconnectSettleTask = nil
        missedApply = nil
        resumeApplyTask?.cancel()
        resumeApplyTask = nil
        pendingReroute = false
        pendingRerouteReason = nil
        rerouteRetryTask?.cancel()
        rerouteRetryTask = nil
    }

    /// Tries again to remove what a pause could not. Nothing while not paused.
    func retryPauseRemoval() async {
        guard isPaused, !pauseRemovalRunning else { return }
        pauseRemovalRunning = true
        await removeAllRoutes()
        pauseRemovalRunning = false
    }

    /// Ends the pause and puts the routes back with one apply through the settle gate. While
    /// config.json cannot be read the app enforces nothing, so a Resume would end the pause and
    /// put nothing back: it stays paused, says why and returns false. True when it resumed.
    @discardableResult
    func resume() -> Bool {
        guard isPaused else { return false }
        guard !isConfigLoadFailed else {
            log(.warning, "Resume refused: config.json could not be read, so nothing would be put back. Staying paused.")
            return false
        }
        endPause(reason: "resumed", apply: true)
        return true
    }

    /// Clears the pause. With `apply`, runs the normal apply as Resume does; without it the
    /// caller runs it (a mode switch, the reconnect handling).
    func endPause(reason: String, apply: Bool) {
        guard pauseState != nil else { return }
        pauseState = nil
        pauseTimerTask?.cancel()
        pauseTimerTask = nil
        log(.info, "Pause ended: \(reason)")
        if apply { applyAfterResume() }
    }

    /// A save that leaves a config Pause is not allowed in ends the pause: a proxy route
    /// turned on starts its listener at once, a rule pointed at the VPN must route, and
    /// another mode runs its own apply.
    private func endPauseIfConfigForbidsIt() {
        guard let pause = pauseState else { return }
        if config.routingMode != pause.mode {
            // The mode switch that made this save runs the new mode's apply itself.
            endPause(reason: "the mode changed", apply: false)
        } else if let blocker = PauseGate.blocker(config) {
            endPause(reason: PauseGate.message(blocker), apply: true)
        }
    }

    private func schedulePauseTimer() {
        pauseTimerTask?.cancel()
        pauseTimerTask = nil
        guard let until = pauseState?.until else { return }
        pauseTimerTask = Task { [weak self] in
            // The continuous clock counts while the Mac sleeps; Task.sleep(nanoseconds:) does
            // not, so a 15-minute pause over a closed lid ran on for the whole nap. The status
            // pass (`endPauseIfExpired`) catches what the timer still misses.
            let wait = max(0, until.timeIntervalSinceNow)
            let clock = ContinuousClock()
            try? await Task.sleep(until: clock.now.advanced(by: .seconds(wait)), clock: clock)
            guard !Task.isCancelled, let self, !self.isShuttingDown else { return }
            self.pauseTimerTask = nil
            self.endPause(reason: "the pause time is up", apply: true)
        }
    }

    /// Waits, up to 30 s, while an apply, a load or a pause's removal runs.
    private func waitForRouteWorkToSettle() async {
        var polls = 0
        while (isApplyingRoutes || isLoading || pauseRemovalRunning) && polls < 120 && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 250_000_000)
            polls += 1
        }
    }

    /// Ends a timed pause whose time is up. Run on every VPN status pass (the 30 s timer, a
    /// network change, a wake), so a pause never outlives its length when the timer is late.
    func endPauseIfExpired(now: Date = Date()) {
        guard let until = pauseState?.until, now >= until else { return }
        endPause(reason: "the pause time is up", apply: true)
    }

    /// Resume's apply: one apply, the same burst as Refresh, held back as a post-reconnect
    /// apply is when the tunnel just came up or keeps dropping (`PauseGate.resumeAction`).
    private func applyAfterResume() {
        let now = Date()
        let action = PauseGate.resumeAction(
            vpnConnected: isVPNConnected,
            canApply: HelperManager.shared.isHelperInstalled && !isConfigLoadFailed && !isShuttingDown,
            settlePending: reconnectSettleTask != nil,
            killStrikes: applyKillStrikes, lastStrikeAt: lastApplyKillAt,
            lastConnectAt: lastVPNConnectAt, now: now)
        switch action {
        case .nothing:
            log(.info, "Resumed: routes come back when a VPN connects and the helper is ready")
        case .waitForSettle:
            log(.info, "Resumed: the scheduled post-reconnect apply puts the routes back")
        case .apply(let delay, let heldBackStrikes) where delay > 0:
            log(.info, "Resumed: applying routes in \(Int(delay.rounded(.up)))s once the tunnel settles")
            reconnectSettleTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                // The pause has already ended, so an apply that skips on a busy gate would
                // leave the routes out with nothing to bring them back: wait the gate out.
                await self.waitForRouteWorkToSettle()
                guard !Task.isCancelled else { return }
                await self.runSettledApply(requireAutoApply: false)
            }
            pendingReconnectApply = PendingReconnectApply(
                reason: heldBackStrikes.map { .heldBack(strikes: $0) } ?? .settling,
                connectedAt: lastVPNConnectAt ?? now, appliesAt: now.addingTimeInterval(delay))
        case .apply:
            let resumedAt = now
            resumeApplyTask?.cancel()
            resumeApplyTask = Task { [weak self] in
                guard let self else { return }
                // An edit that ended the pause may run its own apply right after; let it take
                // the gate first, and wait out any operation already running.
                try? await Task.sleep(nanoseconds: 300_000_000)
                await self.waitForRouteWorkToSettle()
                guard !Task.isCancelled, !self.isPaused, !self.isShuttingDown else { return }
                self.resumeApplyTask = nil
                if let applied = self.lastUpdate, applied > resumedAt, !self.activeRoutes.isEmpty {
                    return   // that apply already put the routes back
                }
                // The addresses resolved before the pause, as the startup apply does: a full
                // apply resolves every name before it writes a route, which left the routes out
                // for 49 s on a live test (206 names). DNS is refreshed right after, off the gate.
                self.isLoading = true
                let startEpoch = self.routeEpoch
                let fromCache = self.dnsDiskCache.isEmpty ? false : await self.applyRoutesFromCache()
                if fromCache {
                    self.isLoading = false
                    self.log(.info, "Resumed: routes put back from the DNS cache; refreshing DNS in the background")
                    let scheduledEpoch = self.routeEpoch
                    self.backgroundRefreshTask = Task.detached { [weak self] in
                        await self?.backgroundDNSRefresh(sendNotification: false, scheduledEpoch: scheduledEpoch)
                    }
                    return
                }
                // As in `runSettledApply`: a teardown since the start stopped the cache apply.
                guard self.routeEpoch == startEpoch else {
                    self.isLoading = false
                    self.log(.info, "Resumed: the routes were taken out again while they were put back; nothing more applied")
                    return
                }
                await self.applyAllRoutes()
                self.isLoading = false
            }
        }
    }

    // MARK: - Instant Startup (Cache-based)
    
    /// Apply routes using cached IPs only (no DNS resolution) - used for instant startup
    /// Returns false if apply was skipped (no gateway, gate held, preempted, etc.)
    /// `orphanGrace` as on `applyAllRoutes`: the post-connect apply passes it.
    private func applyRoutesFromCache(orphanGrace: Bool = false, forceReassert: Bool = false) async -> Bool {
        guard !isPaused else {
            log(.info, "Cache apply skipped: paused")
            return false
        }
        guard acquireRouteOperation() else {
            log(.info, "Cache apply skipped: route operation in progress")
            return false
        }
        defer { releaseRouteOperation() }
        return await applyRoutesFromCacheInternal(orphanGrace: orphanGrace, forceReassert: forceReassert)
    }

    /// The cache apply itself. Gate-free: callers hold the route operation lock (the re-route
    /// after a tunnel switch holds it already). `forceReassert` as on the full apply: the
    /// re-route sends every route again, and the helper writes only the ones that differ.
    private func applyRoutesFromCacheInternal(orphanGrace: Bool = false, forceReassert: Bool = false) async -> Bool {
        let epoch = routeEpoch
        guard !isPaused else { return false }

        guard let gateway = localGateway else {
            log(.error, "Cannot apply cached routes: no local gateway")
            return false
        }
        missedApply = nil   // this is it, and it holds the gate

        let isInverse = config.routingMode == .vpnOnly

        // Refuse VPN Only under GlobalProtect on this startup fast-path too — its
        // bypass-all catch-alls route traffic around the corporate tunnel on the
        // common cached-launch path.
        if refuseVPNOnlyUnderGlobalProtect() { return false }

        // Custom mode: compile from cached IPs (no live DNS) for instant startup.
        if Self.usesCustomEngine(schemaVersion: config.schemaVersion, routingMode: config.routingMode) {
            return await applyCustomRoutesInternal(useCacheOnly: true, sendNotification: false, forceReassert: forceReassert)
        }

        // VPN Only mode needs VPN gateway for domain routes
        if isInverse {
            guard let _ = vpnGateway else {
                log(.error, "Cannot apply cached routes in VPN Only mode: no VPN gateway")
                return false
            }
        }

        let routeGateway = isInverse ? vpnGateway! : gateway

        // Collect from the DNS disk cache (no live resolution), then hand the resolved data to
        // the same pure ClassicRouteCompiler the live path uses. Set-equivalent to the old inline
        // collection: CIDR ranges and host IPs never string-collide, and services-before-domains
        // first-wins is preserved by the collection order below.
        var inverseCIDRs: [String] = []
        var resolvedGroups: [ClassicRouteCompiler.ResolvedGroup] = []
        var serviceRanges: [(source: String, range: String)] = []

        if isInverse {
            for domain in config.inverseDomains where domain.enabled && !domain.isWildcard {
                if domain.isCIDR {
                    inverseCIDRs.append(domain.domain)
                } else if let cachedIPs = dnsDiskCache[domain.domain] {
                    resolvedGroups.append(ClassicRouteCompiler.ResolvedGroup(source: domain.domain, ips: cachedIPs))
                    if let firstIP = cachedIPs.first { dnsCache[domain.domain] = firstIP }
                }
            }
        } else {
            for service in config.services where service.enabled {
                for domain in service.resolvableDomains {
                    if let cachedIPs = dnsDiskCache[domain] {
                        resolvedGroups.append(ClassicRouteCompiler.ResolvedGroup(source: service.name, ips: cachedIPs))
                        if let firstIP = cachedIPs.first { dnsCache[domain] = firstIP }
                    }
                }
                for range in service.ipRanges {
                    serviceRanges.append((service.name, range))
                }
            }
            for domain in config.domains where domain.enabled && !domain.isWildcard {
                if let cachedIPs = dnsDiskCache[domain.domain] {
                    resolvedGroups.append(ClassicRouteCompiler.ResolvedGroup(source: domain.domain, ips: cachedIPs))
                    if let firstIP = cachedIPs.first { dnsCache[domain.domain] = firstIP }
                }
            }
        }

        let build = ClassicRouteCompiler.build(
            isInverse: isInverse,
            localGateway: gateway,
            routeGateway: routeGateway,
            inverseCIDRs: inverseCIDRs,
            resolvedGroups: resolvedGroups,
            serviceRanges: serviceRanges
        )
        let routesToAdd: [(destination: String, gateway: String, isNetwork: Bool, source: String)] =
            build.routesToAdd.map { ($0.destination, $0.gateway, $0.isNetwork, $0.source) }
        let allSourceEntries: [(destination: String, gateway: String, source: String)] =
            build.allSourceEntries.map { ($0.destination, $0.gateway, $0.source) }

        // Crash recovery first: clear tagged leftovers a previous run stranded, keeping what
        // this apply wants (those become zero-event no-ops in the reconciling batch below).
        // Routes a wildcard learned in the previous run are not leftovers while it is listed.
        await startupSweepBeforeApply(wanted: routesToAdd.map { $0.destination })

        // Same diff-before-mutate as the full apply. A Bypass reconnect keeps its routes across
        // the drop, and they are what the cache holds, so re-adding them all would be a write
        // burst into a tunnel that just came up for nothing. At launch and on Resume nothing is
        // tracked, so this never skips there.
        let desiredPairs = Set(routesToAdd.map { "\($0.destination)|\($0.gateway)" })
        let activePairs = Set(listedRoutes.map { "\($0.destination)|\($0.gateway)" })
        if Self.shouldSkipReapply(desiredPairs: desiredPairs, activePairs: activePairs, forceReassert: forceReassert) {
            orphanFirstSeen.removeAll()
            log(.info, "Routes already current (\(activePairs.count)) — skipping re-apply from cache")
            lastUpdate = Date()
            appliedMode = config.routingMode
            return resumeLearningAfterSkip(epoch: epoch)
        }

        log(.info, "Applying \(routesToAdd.count) routes from cache (\(isInverse ? "VPN Only" : "Bypass") mode)...")

        // Apply routes in batch via helper
        var batchFailureCount = 0
        var batchFailedDests: Set<String> = []
        var batchError: String?
        if !routesToAdd.isEmpty {
            if HelperManager.shared.isHelperInstalled {
                let helperRoutes = routesToAdd.map { (destination: $0.destination, gateway: $0.gateway, isNetwork: $0.isNetwork) }
                let result = await addRoutesBatchTracked(routes: helperRoutes)
                batchFailureCount = result.failureCount
                batchFailedDests = Set(result.failedDestinations)
                batchError = result.error
                if result.failureCount > 0 {
                    log(.warning, "Cache route batch: \(result.successCount) succeeded, \(result.failureCount) failed — will reconcile on DNS refresh")
                }
            } else {
                log(.error, "Cannot apply cached routes: helper not ready (\(HelperManager.shared.helperState.statusText))")
                return false
            }
        }

        let committed = await commitAppliedRoutes(routesToAdd: routesToAdd, allSourceEntries: allSourceEntries, batchFailedDests: batchFailedDests, epoch: epoch, logLabel: "Cache ", orphanGrace: orphanGrace)
        guard committed else { return false }
        let failures = RouteFailure.batch(.notRouted, failed: batchFailedDests,
                                          sources: routesToAdd.map { ($0.destination, $0.source) }, error: batchError,
                                          vpnGateway: vpnGateway, otherGateways: protectedVPNGateways)
        lastRouteChange = RouteChangeOutcome(kind: .applied, at: Date(), routeCount: routedAddressCount, failedCount: batchFailureCount, failures: failures)
        // The last check described the routes before this apply; a stale wrong-way or broken
        // result must not keep the pill amber over routes that were just put back.
        clearRouteCheck()

        if batchFailureCount > 0 {
            log(.warning, "Applied routes from cache (\(batchFailureCount) kernel failures — counts approximate)")
        } else {
            log(.success, "Applied \(uniqueRouteCount) unique routes from cache")
        }
        // A failed add is not retried by the DNS refresh after it, which adds only addresses
        // whose answer changed: false sends Resume on to the full apply, which re-adds it.
        return batchFailureCount == 0
    }

    /// A no-op apply found the routes current: wildcards and the Routes method learn again, as
    /// after a commit, but only when no teardown (Remove All Routes, a pause, a quit) bumped
    /// `routeEpoch` since `epoch`, the apply's start. A route that teardown failed to remove still
    /// matches; learning around it would resume without an apply. False when stale: the skip
    /// then counts as an apply that did not commit, as `commitAppliedRoutes` does.
    @discardableResult
    func resumeLearningAfterSkip(epoch: UInt64) -> Bool {
        guard routeEpoch == epoch else {
            log(.info, "Re-apply skipped and stale: routes were cleared meanwhile, so learning waits for the next apply")
            return false
        }
        wildcards.routesApplied()
        appRoutes.routesApplied()
        return true
    }

    /// Partition the stale kernel routes (active destinations no longer in the new set)
    /// into the two cleanup populations: `orphaned` (never in this batch → a failed remove
    /// means the route is still installed, re-attach) vs `addFailed` (in the batch but the
    /// add failed → delete-before-add already removed it, don't re-attach). Pure set algebra.
    nonisolated static func partitionStaleRoutes(active: Set<String>, applied newDestinations: Set<String>, attempted: Set<String>) -> (orphaned: Set<String>, addFailed: Set<String>) {
        let stale = active.subtracting(newDestinations)
        return (orphaned: stale.subtracting(attempted), addFailed: stale.intersection(attempted))
    }

    /// Destinations an aborting apply must remove from the kernel to avoid stranding them (#61).
    /// A preempted apply already added `attempted` to the kernel but will NOT record them in
    /// activeRoutes, so a later removeAllRoutes() (tracked-only) can never clean them. Returns
    /// exactly what THIS apply added and must self-remove — `attempted − addFailed` (add-failed
    /// dests are already gone via delete-before-add) — split with the VPN-Only catch-alls FIRST
    /// (leak-critical) then the rest, each sorted (deterministic for tests). Pure set algebra.
    nonisolated static func destinationsToUnstrand(attempted: Set<String>, addFailed: Set<String>) -> (catchAlls: [String], rest: [String]) {
        let applied = attempted.subtracting(addFailed)
        let catchAlls = applied.filter { RouteCompiler.catchAllDestinations.contains($0) }.sorted()
        let rest = applied.subtracting(RouteCompiler.catchAllDestinations).sorted()
        return (catchAlls: catchAlls, rest: rest)
    }

    /// removeRoutesBatch routed through the test override when set (so tests observe kernel
    /// removals without a real helper), else the privileged helper. Return shape matches
    /// HelperManager.removeRoutesBatch.
    func removeRoutesBatchVia(_ destinations: [String]) async -> (successCount: Int, failureCount: Int, failedDestinations: [String], error: String?) {
        if let override = removeRoutesBatchOverrideForTests { return await override(destinations) }
        // Apply-kill attribution anchor (see addRoutesBatchTracked): deletes are broadcast to
        // every open routing socket just like adds. Stamped at SUBMISSION, not completion — a
        // status check can interleave at the await below, and a drop caused by the in-flight
        // batch must not be judged against a pre-batch timestamp. Not stamped on the test
        // override — that path writes nothing to the kernel.
        if !destinations.isEmpty { lastKernelBurstAt = Date() }
        return await HelperManager.shared.removeRoutesBatch(destinations: destinations)
    }

    /// #61 self-remediation: on epoch-preemption abort, remove from the kernel exactly the
    /// destinations this apply just added (catch-alls FIRST for leak safety) so nothing is left
    /// installed-but-untracked. MUST run while the route-operation gate is still held — never move
    /// into a defer-after-release or a detached Task.
    ///
    /// If a kernel removal itself FAILS (or times out), the route is still installed, so dropping it
    /// would recreate the very strand this prevents. Instead it is retained in `activeRoutes` — the
    /// same failed-removal discipline `removeAllRoutes()` and the DNS-refresh stale-removal use — so
    /// the next teardown removes it (removal is by destination, so a minimal entry is enough). A
    /// timeout with no explicit failed list is treated conservatively as "all failed" (over-retaining
    /// is a harmless no-op next teardown; under-retaining would strand).
    private func unstrandRoutes(attempted: Set<String>, addFailed: Set<String>) async {
        // A destination blocked since this apply pushed it holds a block now, not this apply's
        // route; removing it by destination would open the site (the drop teardown re-blocked it).
        let blocked = blockedDestinations
        let split = RouteManager.destinationsToUnstrand(attempted: attempted.subtracting(blocked),
                                                        addFailed: addFailed)
        if split.catchAlls.isEmpty && split.rest.isEmpty { return }
        guard HelperManager.shared.isHelperInstalled || removeRoutesBatchOverrideForTests != nil else { return }
        log(.warning, "🔧 Apply preempted — removing \(split.catchAlls.count + split.rest.count) route(s) added before preemption to avoid a strand (#61)")
        var failed: [String] = []
        for batch in [split.catchAlls, split.rest] where !batch.isEmpty {
            let r = await removeRoutesBatchVia(batch)
            // Explicit failed list when present; a bare error (e.g. XPC timeout) ⇒ treat the whole
            // batch as failed so nothing installed is left untracked.
            failed += (r.error != nil && r.failedDestinations.isEmpty) ? batch : r.failedDestinations
        }
        if !failed.isEmpty {
            let tracked = Set(activeRoutes.map { $0.destination })
            for dest in failed where !tracked.contains(dest) {
                activeRoutes.append(ActiveRoute(destination: dest, gateway: localGateway ?? "", source: "#61 cleanup-retry", timestamp: Date()))
                leftoverRouteIDs.insert(activeRoutes[activeRoutes.count - 1].id)
            }
            log(.warning, "🔧 \(failed.count) route(s) failed kernel removal during unstrand — retained in activeRoutes so the next teardown removes them")
        }
        // Every attempted destination is now either out of the kernel or retained in
        // activeRoutes — either way it is no longer pending.
        pendingKernelAdds.subtract(attempted)
    }

    /// Shared install-epilogue for the two full-replace apply paths
    /// (applyAllRoutesInternal + applyRoutesFromCache): segments B–F of the apply
    /// tail. Builds activeRoutes from the ownership entries (minus destinations that
    /// failed the kernel batch add), runs the two-population orphan cleanup, then —
    /// in an await-free window — re-checks the epoch guard and commits
    /// activeRoutes/lastUpdate before updating the hosts file. Returns false when
    /// preempted (removeAllRoutes() bumped the epoch mid-flight): the caller must
    /// abort without any further commit. `logLabel` is "" for the full apply and
    /// "Cache " for the cached fast-path (log prefixing only). Runs on the class
    /// @MainActor; the epoch-guard→commit window stays await-free (updateHostsFile
    /// awaits only after the commit).
    /// Orphan-grace tuning: how long a route that fell out of the desired set is kept before
    /// deletion (rotating CDN answers usually return well within this) and a hard cap on how
    /// many graced routes may accumulate (oldest evicted first past the cap).
    static let orphanGraceTTL: TimeInterval = 30 * 60
    static let orphanGraceCap = 400

    struct OrphanGraceOutcome: Equatable {
        var deleteNow: [String]
        var retained: [String]
        var updatedFirstSeen: [String: Date]
    }

    /// Pure grace decision for orphaned routes. An orphan is deleted only once it has stayed
    /// out of the desired set for `ttl`; until then it is retained (still installed, still
    /// tracked). History for a destination that is desired again — or gone from the orphan set
    /// entirely — is dropped, so rotation-back costs zero kernel events. Past `cap` retained
    /// entries, the oldest are evicted to deleteNow so the graced set stays bounded. Outputs
    /// are sorted for determinism.
    nonisolated static func orphanGraceDecision(orphaned: Set<String>, applied: Set<String>,
                                                firstSeen: [String: Date], now: Date,
                                                ttl: TimeInterval, cap: Int) -> OrphanGraceOutcome {
        var seen = firstSeen.filter { !applied.contains($0.key) && orphaned.contains($0.key) }
        var deleteNow: [String] = []
        var retained: [String] = []
        for dest in orphaned {
            let first = seen[dest] ?? now
            if now.timeIntervalSince(first) >= ttl {
                deleteNow.append(dest)
                seen.removeValue(forKey: dest)
            } else {
                seen[dest] = first
                retained.append(dest)
            }
        }
        if retained.count > cap {
            let oldestFirst = retained.sorted { (seen[$0] ?? now, $0) < (seen[$1] ?? now, $1) }
            for dest in oldestFirst.prefix(retained.count - cap) {
                seen.removeValue(forKey: dest)
                deleteNow.append(dest)
            }
            retained = Array(oldestFirst.dropFirst(retained.count - cap))
        }
        return OrphanGraceOutcome(deleteNow: deleteNow.sorted(), retained: retained.sorted(),
                                  updatedFirstSeen: seen)
    }

    func commitAppliedRoutes(
        routesToAdd: [(destination: String, gateway: String, isNetwork: Bool, source: String)],
        allSourceEntries: [(destination: String, gateway: String, source: String)],
        batchFailedDests: Set<String>,
        epoch: UInt64,
        logLabel: String,
        orphanGrace: Bool = false
    ) async -> Bool {
        var newRoutes: [ActiveRoute] = []

        // Build activeRoutes from allSourceEntries, excluding destinations that failed kernel add
        let appliedDestinations = Set(routesToAdd.map { $0.destination }).subtracting(batchFailedDests)
        for entry in allSourceEntries where appliedDestinations.contains(entry.destination) {
            newRoutes.append(ActiveRoute(
                destination: entry.destination,
                gateway: entry.gateway,
                source: entry.source,
                timestamp: Date()
            ))
        }

        // Clean up stale kernel routes. Two populations:
        // 1. Truly orphaned: not in batch add input — delete-before-add never touched
        //    them, so a failed delete means the route IS still in the kernel.
        // 2. Add-failed: were in batch add input but failed — delete-before-add already
        //    removed the old route, so a failed delete means "already gone."
        let newDestinations = Set(newRoutes.map { $0.destination })
        // A learned wildcard route is not this apply's to judge; an address it shares with a
        // listed entry that went stays in the kernel for the wildcard.
        let learnedDestinations = Set(activeRoutes.filter(Self.isLearnedRoute).map(\.destination))
        let stalePartition = RouteManager.partitionStaleRoutes(
            active: Set(listedRoutes.map { $0.destination }).subtracting(learnedDestinations),
            applied: newDestinations,
            attempted: Set(routesToAdd.map { $0.destination })
        )
        var trulyOrphanedDests = Array(stalePartition.orphaned)
        let addFailedStaleDests = Array(stalePartition.addFailed)

        // Orphan grace (auto-triggered applies in classic bypass mode only): most "orphans"
        // are CDN IPs that merely rotated out of this resolve — 100–150 per cycle observed —
        // and deleting then re-adding them when rotation swings back doubles the broadcast
        // burst the tunnel client has to sit through. Deferring the delete until an IP has
        // stayed gone for the TTL removes that churn; graced routes keep working meanwhile
        // (they egress the stable local gateway). User-initiated applies pass
        // orphanGrace=false, so an explicit removal still takes effect immediately.
        let graceAllowed = !listsSwitchedSinceCommit
        listsSwitchedSinceCommit = false
        // One through a router of another network does not work meanwhile: no grace.
        let onOldRouter = stalePartition.orphaned.intersection(destinationsOnOldRouter.union(leftoversOnOldRouter))
        var leftovers: Set<String> = []
        if orphanGrace && graceAllowed && config.routingMode == .bypass {
            let outcome = Self.orphanGraceDecision(orphaned: stalePartition.orphaned.subtracting(onOldRouter),
                                                   applied: newDestinations,
                                                   firstSeen: orphanFirstSeen,
                                                   now: Date(),
                                                   ttl: Self.orphanGraceTTL,
                                                   cap: Self.orphanGraceCap)
            orphanFirstSeen = outcome.updatedFirstSeen
            trulyOrphanedDests = outcome.deleteNow + onOldRouter.sorted()
            if !outcome.retained.isEmpty {
                let retainSet = Set(outcome.retained)
                for route in activeRoutes where retainSet.contains(route.destination) && !newDestinations.contains(route.destination) {
                    newRoutes.append(route)
                }
                log(.info, "\(logLabel)Orphan grace: \(outcome.retained.count) recently-rotated route(s) kept, delete deferred")
            }
        } else {
            // Immediate-delete path: any grace history is moot once the deletes go through.
            orphanFirstSeen.removeAll()
        }

        // Truly orphaned: re-attach on failure (route is genuinely still in kernel)
        if !trulyOrphanedDests.isEmpty {
            let result = await removeRoutesBatchVia(trulyOrphanedDests)
            if result.failureCount > 0 {
                // A route the switch took off stays marked, so the next apply's grace does not
                // keep it either.
                if !graceAllowed { listsSwitchedSinceCommit = true }
                log(.warning, "\(logLabel)Orphan cleanup: \(result.successCount) removed, \(result.failureCount) failed — retaining")
                let failedSet = Set(result.failedDestinations)
                leftovers = onOldRouter.intersection(failedSet)
                for route in activeRoutes where failedSet.contains(route.destination) && !newDestinations.contains(route.destination) {
                    newRoutes.append(route)
                }
            } else if result.successCount > 0 {
                log(.info, "\(logLabel)Orphan cleanup: \(result.successCount) stale kernel routes removed")
            }
        }

        // Add-failed: helper's addRoute does delete-before-add, so the old route is
        // gone after a failed re-add. Don't re-attach — the kernel route doesn't exist.
        if !addFailedStaleDests.isEmpty {
            let result = await removeRoutesBatchVia(addFailedStaleDests)
            if result.failureCount > 0 {
                log(.info, "\(logLabel)Add-failed cleanup: \(result.failureCount) route(s) already removed by delete-before-add")
            }
        }

        // Preemption check: if removeAllRoutes() ran during our awaits, our results are stale.
        // The epoch check + commit is atomic on @MainActor (no await between them).
        guard routeEpoch == epoch else {
            log(.warning, "\(logLabel)Apply aborted: routes were cleared during operation")
            await unstrandRoutes(attempted: Set(routesToAdd.map { $0.destination }), addFailed: batchFailedDests)
            return false
        }

        if !destinationsOnOldRouter.isEmpty { routerMoves = routerMoves.suffix(1) + [Date()] }
        activeRoutes = newRoutes + activeRoutes.filter(Self.isLearnedRoute)
        leftoverRouteIDs = Set(newRoutes.filter { leftovers.contains($0.destination) }.map(\.id))
        // Committed destinations are tracked in activeRoutes now — no longer pending.
        pendingKernelAdds.subtract(newRoutes.map { $0.destination })
        lastUpdate = Date()
        appliedMode = config.routingMode
        forgetUnroutedRetries()
        wildcards.routesApplied()
        appRoutes.routesApplied()

        // The VPN is back and this apply put the listed routes in: each block it installed
        // over is replaced already, and any block for an address no longer listed goes. One whose
        // route could not be added stays blocked, and gets its block if it had none.
        if !blockedRoutes.isEmpty && isVPNConnected {
            await releaseBlocks(replacedBy: newDestinations, only: blockedDestinations.subtracting(heldForTheirRoute),
                                reason: "VPN Only routes are back")
        }
        if !batchFailedDests.isEmpty { await blockUnrouted(addFailed: batchFailedDests, epoch: epoch) }

        // Manage hosts file if enabled
        if config.manageHostsFile {
            await updateHostsFile()
        }

        return true
    }

    /// Background DNS refresh - re-resolves all domains and updates routes if IPs changed
    /// `task`'s value, or nil as soon as the caller is cancelled, without waiting for `task`.
    nonisolated static func valueUnlessCancelled<T>(_ task: Task<T, Never>) async -> T? {
        let once = ResumeOnce<T?>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
                once.install(continuation)
                Task { once.resume(await task.value) }
            }
        } onCancel: {
            task.cancel()
            once.resume(nil)
        }
    }

    /// `scheduledEpoch`: the epoch when the apply before it scheduled it. A Remove All (or a quit)
    /// that ran between the two cleared those routes, and the refresh must not add them back.
    private func backgroundDNSRefresh(sendNotification: Bool, scheduledEpoch: UInt64? = nil) async {
        let epoch = routeEpoch
        guard !isPaused else { return }
        // Cancelled before it started (a newer apply replaces it), or the routes it follows up
        // were removed since it was scheduled: nothing to refresh.
        guard !Task.isCancelled, scheduledEpoch.map({ $0 == epoch }) ?? true else { return }
        guard acquireRouteOperation() else {
            log(.info, "Background DNS refresh skipped: another route operation is in progress")
            return
        }
        backgroundRefreshHoldsGate = true
        backgroundRefreshIsCustomApply = Self.usesCustomEngine(schemaVersion: config.schemaVersion, routingMode: config.routingMode)
        defer {
            backgroundRefreshHoldsGate = false
            backgroundRefreshIsCustomApply = false
            releaseRouteOperation()
        }

        guard let gateway = localGateway else {
            log(.warning, "Background DNS refresh skipped: no local gateway")
            return
        }

        // Custom mode: re-resolve rules + recompile + reconcile (full replace), then
        // refresh the timestamps. The legacy incremental diff below is untouched.
        if config.schemaVersion >= 2 && config.routingMode == .custom {
            _ = await applyCustomRoutesInternal(useCacheOnly: false, sendNotification: false)
            lastDNSRefresh = Date()
            nextDNSRefresh = config.autoDNSRefresh ? Date().addingTimeInterval(config.dnsRefreshInterval) : nil
            return
        }

        let isInverse = config.routingMode == .vpnOnly
        let routeGateway: String
        if isInverse {
            // VPN Only under GlobalProtect is refused on every apply path (see method).
            if refuseVPNOnlyUnderGlobalProtect() { return }
            guard let vpnGw = vpnGateway else {
                log(.warning, "Background DNS refresh skipped: VPN Only mode but no VPN gateway")
                return
            }
            routeGateway = vpnGw
        } else {
            routeGateway = gateway
        }

        // Collect domains to resolve based on routing mode
        var domainsToResolve: [(domain: String, source: String)] = []
        if isInverse {
            for domain in config.inverseDomains where domain.enabled && !domain.isWildcard {
                if !domain.isCIDR {
                    let resolvable = domain.domain
                    domainsToResolve.append((resolvable, domain.domain))
                }
            }
        } else {
            for service in config.services where service.enabled {
                for domain in service.resolvableDomains {
                    domainsToResolve.append((domain, service.name))
                }
            }
            for domain in config.domains where domain.enabled && !domain.isWildcard {
                let resolvable = domain.domain
                domainsToResolve.append((resolvable, domain.domain))
            }
        }
        
        // Resolve DNS in parallel
        let userDNS = detectedDNSServer
        let fallbackDNS = config.fallbackDNS
        
        var newIPs: [String: [String]] = [:]
        var routeChanges: [(add: Bool, destination: String, gateway: String, isNetwork: Bool, source: String)] = []
        
        // The lookups run apart from this task, because a lookup is a dig process on a GCD
        // queue that no cancel stops: a group of them would hold the route gate until the
        // slowest timed out, and the connect that cancelled this refresh would wait it out.
        // 16 in flight at a time, as the full apply does: this runs right after every connect,
        // and an unbounded group of ~5 resolver processes per name is a fork storm into a
        // tunnel that just came up. A cancel stops it starting more.
        let lookups = Task.detached { () -> [(String, String, [String]?)] in
            let maxConcurrentResolves = 16
            return await withTaskGroup(of: (String, String, [String]?).self) { group in
                var next = 0
                func startNext() {
                    let (domain, source) = domainsToResolve[next]
                    next += 1
                    group.addTask {
                        let ips = await DNSResolver.resolveIPsParallel(for: domain, userDNS: userDNS, fallbackDNS: fallbackDNS)
                        return (domain, source, ips)
                    }
                }
                while next < domainsToResolve.count && next < maxConcurrentResolves { startNext() }
                var results: [(String, String, [String]?)] = []
                while let result = await group.next() {
                    results.append(result)
                    if next < domainsToResolve.count && !Task.isCancelled { startNext() }
                }
                return results
            }
        }
        let results = await Self.valueUnlessCancelled(lookups) ?? []

        // Cancelled by a newer apply (a later connect's settle) or the quit: write nothing, so
        // two refreshes never add the same change, and the cache stays what the newer apply
        // read. Its own refresh looks every name up again.
        if Task.isCancelled {
            log(.info, "Background DNS refresh cancelled: a newer apply replaces it")
            return
        }

        // Every enabled entry was looked up again, as on a full apply.
        if routeEpoch == epoch {
            unresolvedLookups = Self.lookupRecord(unresolved: results.filter { $0.2?.isEmpty ?? true }
                                                      .map { (domain: $0.0, source: $0.1) })
        }

        // Update per-domain caches first
        for (domain, _, ips) in results {
            guard let ips = ips, !ips.isEmpty else { continue }
            newIPs[domain] = ips
            if let firstIP = ips.first {
                await MainActor.run { dnsCache[domain] = firstIP }
            }
        }

        // Build route changes at the SOURCE level, not per-domain, so that
        // when two domains in the same service share an IP and one drops it
        // while the other keeps it, we don't incorrectly remove the route.
        let resultsBySource = Dictionary(grouping: results, by: { $0.1 })
        for (source, sourceResults) in resultsBySource {
            var aggregateOldIPs: Set<String> = []
            var aggregateNewIPs: Set<String> = []

            for (domain, _, ips) in sourceResults {
                let oldCached = Set(dnsDiskCache[domain] ?? [])
                aggregateOldIPs.formUnion(oldCached)

                if let ips = ips, !ips.isEmpty {
                    aggregateNewIPs.formUnion(ips)
                } else {
                    // Failed resolution — treat old cached IPs as unchanged
                    aggregateNewIPs.formUnion(oldCached)
                }
            }

            let toAdd = aggregateNewIPs.subtracting(aggregateOldIPs)
            let toRemove = aggregateOldIPs.subtracting(aggregateNewIPs)

            for ip in toAdd {
                routeChanges.append((add: true, destination: ip, gateway: routeGateway, isNetwork: false, source: source))
            }
            for ip in toRemove {
                routeChanges.append((add: false, destination: ip, gateway: routeGateway, isNetwork: false, source: source))
            }
        }
        
        // The last point where nothing is written yet: a cancel during the hops above stops
        // here. Past it the route batches run to the end, since the next refresh diffs
        // against the disk cache and would never redo a change this one skipped.
        if Task.isCancelled {
            log(.info, "Background DNS refresh cancelled: a newer apply replaces it")
            return
        }

        // Update disk cache
        await MainActor.run {
            for (domain, ips) in newIPs {
                dnsDiskCache[domain] = ips
            }
            saveDNSCache()
        }
        
        // Apply route changes if any (re-check VPN state to avoid racing with disconnect)
        let stillConnected = await MainActor.run { isVPNConnected }
        var passAddedDests: Set<String> = []  // #61: kernel dests this pass added, for unstrand-on-preempt
        if !routeChanges.isEmpty && stillConnected {
            let additions = routeChanges.filter { $0.add }
            let removals = routeChanges.filter { !$0.add }
            
            if !removals.isEmpty {
                // Only remove kernel routes if no other source still needs the destination
                let removalSources = Dictionary(grouping: removals, by: { $0.source })
                var kernelRemovalDests: [String] = []

                await MainActor.run {
                    for (source, sourceRemovals) in removalSources {
                        for removal in sourceRemovals {
                            // Remove the activeRoute entry for this specific source
                            activeRoutes.removeAll { $0.destination == removal.destination && $0.source == source }
                            // Only remove from kernel if no other source still references it
                            let stillNeeded = activeRoutes.contains { $0.destination == removal.destination }
                            if !stillNeeded {
                                kernelRemovalDests.append(removal.destination)
                            }
                        }
                    }
                }

                if !kernelRemovalDests.isEmpty {
                    let result = await removeRoutesBatchVia(kernelRemovalDests)
                    if result.failureCount > 0 {
                        // Re-add activeRoute entries for destinations that failed kernel removal
                        let failedSet = Set(result.failedDestinations)
                        await MainActor.run {
                            for removal in removals where failedSet.contains(removal.destination) {
                                activeRoutes.append(ActiveRoute(
                                    destination: removal.destination,
                                    gateway: removal.gateway,
                                    source: removal.source,
                                    timestamp: Date()
                                ))
                            }
                        }
                    }
                }
            }

            if !additions.isEmpty {
                var addFailedDests: Set<String> = []
                // Deduplicate by destination for kernel operations — same IP from
                // different sources must only be sent once to avoid delete-before-add
                // destroying a just-added route on the second pass
                var seenAddDests: Set<String> = []
                let routes = additions.compactMap { add -> (destination: String, gateway: String, isNetwork: Bool)? in
                    guard seenAddDests.insert(add.destination).inserted else { return nil }
                    return (destination: add.destination, gateway: add.gateway, isNetwork: add.isNetwork)
                }
                let result = await addRoutesBatchTracked(routes: routes)
                addFailedDests = Set(result.failedDestinations)
                passAddedDests.formUnion(Set(routes.map { $0.destination }).subtracting(addFailedDests))

                // Record ownership for ALL sources whose destinations succeeded — but only while
                // the epoch still matches. A concurrent removeAllRoutes() means these kernel adds
                // must be unstranded at the guard below, not tracked (guard→append is await-free). #61
                await MainActor.run {
                    guard routeEpoch == epoch else { return }
                    for add in additions where !addFailedDests.contains(add.destination) {
                        activeRoutes.append(ActiveRoute(
                            destination: add.destination,
                            gateway: add.gateway,
                            source: add.source,
                            timestamp: Date()
                        ))
                    }
                    // Committed: no longer pending (a stale marker would hold a per-app route, R9).
                    pendingKernelAdds.subtract(routes.map(\.destination))
                }
            }
            
            await MainActor.run {
                log(.info, "Background refresh: \(additions.count) routes added, \(removals.count) removed")
            }
        } else {
            await MainActor.run {
                log(.info, "Background refresh complete (no changes)")
            }
        }
        
        // Repair missing CIDR routes for service ipRanges (bypass mode only)
        var cidrRepaired = 0
        if !isInverse && stillConnected {
            let existingDests = await MainActor.run { Set(activeRoutes.map { $0.destination }) }
            var repairedRanges: Set<String> = []
            for service in config.services where service.enabled {
                for range in service.ipRanges {
                    if existingDests.contains(range) { continue }
                    if repairedRanges.contains(range) {
                        // Already repaired by another service — just add ownership (epoch-gated). #61
                        await MainActor.run {
                            guard routeEpoch == epoch else { return }
                            activeRoutes.append(ActiveRoute(
                                destination: range,
                                gateway: routeGateway,
                                source: service.name,
                                timestamp: Date()
                            ))
                        }
                        continue
                    }
                    if await addRoute(range, gateway: routeGateway, isNetwork: true) {
                        repairedRanges.insert(range)
                        passAddedDests.insert(range)
                        await MainActor.run {
                            guard routeEpoch == epoch else { return }
                            activeRoutes.append(ActiveRoute(
                                destination: range,
                                gateway: routeGateway,
                                source: service.name,
                                timestamp: Date()
                            ))
                        }
                        cidrRepaired += 1
                    }
                }
            }
            if cidrRepaired > 0 {
                await MainActor.run { log(.info, "Background refresh: repaired \(cidrRepaired) missing CIDR route(s)") }
            }
        }

        // Preemption check: if removeAllRoutes() ran during our awaits, skip commits and
        // unstrand any kernel routes this pass added before the epoch diverged. #61
        guard routeEpoch == epoch else {
            await MainActor.run { log(.warning, "Background DNS refresh aborted: routes were cleared during operation") }
            await unstrandRoutes(attempted: passAddedDests, addFailed: [])
            return
        }

        // Update hosts file with any newly resolved domains (only if still connected)
        let shouldUpdateHosts = await MainActor.run { config.manageHostsFile && isVPNConnected }
        if shouldUpdateHosts {
            let hostsOK = await updateHostsFile()
            await MainActor.run {
                if hostsOK { log(.info, "Background refresh: hosts file updated") }
                else { log(.warning, "Background refresh: hosts file update FAILED — /etc/hosts may be stale") }
            }
        }

        // Update UI refresh timestamps
        await MainActor.run {
            lastDNSRefresh = Date()
            nextDNSRefresh = config.autoDNSRefresh ? Date().addingTimeInterval(config.dnsRefreshInterval) : nil
        }

        // Send notification if requested (include both DNS changes and CIDR repairs)
        let totalChanges = routeChanges.count + cidrRepaired
        if sendNotification && totalChanges > 0 {
            NotificationManager.shared.notifyDNSRefreshCompleted(updatedCount: totalChanges)
        }
    }
    
    // MARK: - Auto DNS Refresh
    
    /// Start or restart the DNS refresh timer based on config
    func startDNSRefreshTimer() {
        stopDNSRefreshTimer()
        
        guard config.autoDNSRefresh else {
            log(.info, "Auto DNS refresh disabled")
            nextDNSRefresh = nil
            return
        }
        
        let interval = config.dnsRefreshInterval
        log(.info, "Auto DNS refresh enabled: every \(Int(interval / 60)) minutes")
        
        nextDNSRefresh = Date().addingTimeInterval(interval)
        
        dnsRefreshTimer = Timer.scheduledInCommonModes(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.performDNSRefresh()
            }
        }
    }
    
    /// Stop the DNS refresh timer
    func stopDNSRefreshTimer() {
        dnsRefreshTimer?.invalidate()
        dnsRefreshTimer = nil
        dnsRefreshRetryTask?.cancel()
        dnsRefreshRetryTask = nil
    }

    /// Re-attempt a deferred periodic refresh after `wait`; the attempt re-runs the calm gate.
    private func scheduleDNSRefreshRetry(after wait: TimeInterval) {
        dnsRefreshRetryTask?.cancel()
        dnsRefreshRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.dnsRefreshRetryTask = nil
            await self.performDNSRefresh()
        }
    }
    
    /// Counts this refresh's failures on the list it resolved (StaleEntries), so a listed name
    /// that stopped resolving says so on its Domains row. Read after the lookups: the VPN may
    /// have dropped, or the mode changed, while they ran. `reconnected`: the VPN dropped and came
    /// back during the lookups, so a failure may be the outage's; only the answers count then.
    func recordResolveFailures(isInverse: Bool, attempted: Set<String>, resolved: Set<String>,
                               reconnected: Bool = false) {
        guard (config.routingMode == .vpnOnly) == isInverse, config.routingMode != .custom else { return }
        let entries = isInverse ? config.inverseDomains : config.domains
        guard let updated = StaleEntries.record(entries, attempted: reconnected ? resolved : attempted,
                                                resolved: resolved, vpnUp: isVPNConnected, now: Date())
        else { return }
        if isInverse { config.inverseDomains = updated } else { config.domains = updated }
        guard !isConfigLoadFailed else { return }
        do {
            try saveConfigThrowing(isBookkeeping: true)
        } catch {
            // Keep memory as the disk has it, so the next refresh counts again and retries the
            // save; a count stuck at the threshold in memory would never be written.
            if isInverse { config.inverseDomains = entries } else { config.domains = entries }
            log(.error, "Failed to save configuration: \(error.localizedDescription)")
        }
    }

    /// Perform DNS refresh - re-resolve all domains and update routes
    ///
    /// `userInitiated` (the Refresh action) skips the calm-tunnel gate: a person asking for it
    /// now gets it now. The periodic timer and its deferred retry go through the gate.
    private func performDNSRefresh(userInitiated: Bool = false) async {
        let epoch = routeEpoch
        let connectStamp = lastVPNConnectAt
        guard !isPaused else {
            log(.info, "DNS refresh skipped: paused")
            nextDNSRefresh = config.autoDNSRefresh ? Date().addingTimeInterval(config.dnsRefreshInterval) : nil
            return
        }
        guard acquireRouteOperation() else {
            log(.info, "DNS refresh skipped: another route operation is in progress")
            return
        }
        defer { releaseRouteOperation() }

        guard isVPNConnected, let gateway = localGateway else {
            log(.info, "DNS refresh skipped: \(!isVPNConnected ? "VPN not connected" : "no local gateway")")
            nextDNSRefresh = config.autoDNSRefresh ? Date().addingTimeInterval(config.dnsRefreshInterval) : nil
            return
        }

        // With a warm Bypass reconnect writing nothing (ReconnectSettle.reconnectAction), this
        // refresh is the last write source that can fire into a flap storm. Keep it clear of a
        // tunnel that just reconnected or is marked by apply-kill strikes, and come back later.
        if !userInitiated {
            let now = Date()
            let liveStrikes = ReconnectSettle.effectiveStrikes(applyKillStrikes,
                                                               lastStrikeAt: lastApplyKillAt,
                                                               now: now)
            if let wait = ReconnectSettle.refreshDeferral(lastConnectAt: lastVPNConnectAt,
                                                          killStrikes: liveStrikes, now: now) {
                let why = liveStrikes > 0
                    ? "\(liveStrikes) suspected apply-kill\(liveStrikes == 1 ? "" : "s") outstanding"
                    : "VPN reconnected \(Int(now.timeIntervalSince(lastVPNConnectAt ?? now)))s ago"
                log(.info, "DNS refresh deferred \(Int(wait / 60)) min — \(why)")
                nextDNSRefresh = now.addingTimeInterval(wait)
                scheduleDNSRefreshRetry(after: wait)
                return
            }
        }
        // A refresh that proceeds supersedes any deferred retry still pending.
        dnsRefreshRetryTask?.cancel()
        dnsRefreshRetryTask = nil

        // Custom mode: re-resolve rules + recompile + reconcile (full replace), then
        // refresh the timestamps. The legacy incremental diff below is untouched.
        if config.schemaVersion >= 2 && config.routingMode == .custom {
            _ = await applyCustomRoutesInternal(useCacheOnly: false, sendNotification: false)
            lastDNSRefresh = Date()
            nextDNSRefresh = config.autoDNSRefresh ? Date().addingTimeInterval(config.dnsRefreshInterval) : nil
            return
        }

        let isInverse = config.routingMode == .vpnOnly
        let routeGateway: String
        if isInverse {
            // VPN Only under GlobalProtect is refused on every apply path (see method).
            if refuseVPNOnlyUnderGlobalProtect() {
                nextDNSRefresh = config.autoDNSRefresh ? Date().addingTimeInterval(config.dnsRefreshInterval) : nil
                return
            }
            guard let vpnGw = vpnGateway else {
                log(.info, "DNS refresh skipped: VPN Only mode but no VPN gateway")
                nextDNSRefresh = config.autoDNSRefresh ? Date().addingTimeInterval(config.dnsRefreshInterval) : nil
                return
            }
            routeGateway = vpnGw
        } else {
            routeGateway = gateway
        }

        log(.info, "Auto DNS refresh (\(isInverse ? "VPN Only" : "Bypass") mode): re-resolving domains...")

        var updatedCount = 0

        // Source-aware tracking: (source, destination) pairs instead of flat IP sets. SourceDest
        // now lives on DNSRefreshPlanner (the pure planner that owns the refresh route-delta
        // logic); alias it so the rest of this method reads unchanged.
        typealias SourceDest = DNSRefreshPlanner.SourceDest
        var addedKernelRoutes: Set<String> = []  // Track new kernel routes added this cycle

        // Collect domains based on routing mode. Inverse CIDR entries are preserved as static
        // routes (no DNS resolution) and handed to the planner to seed expectedEntries.
        var domainsToResolve: [(domain: String, source: String)] = []
        var inverseCIDRs: [String] = []

        if isInverse {
            for domain in config.inverseDomains where domain.enabled && !domain.isWildcard {
                if domain.isCIDR {
                    inverseCIDRs.append(domain.domain)
                } else {
                    let resolvable = domain.domain
                    domainsToResolve.append((resolvable, domain.domain))
                }
            }
        } else {
            for domain in config.domains where domain.enabled && !domain.isWildcard {
                let resolvable = domain.domain
                domainsToResolve.append((resolvable, domain.domain))
            }
            for service in config.services where service.enabled {
                for domain in service.resolvableDomains {
                    domainsToResolve.append((domain, service.name))
                }
            }
        }

        // Snapshot current state for comparison
        let existingDestinations = Set(activeRoutes.map { $0.destination })
        let existingSourceDests = Set(activeRoutes.map { SourceDest(source: $0.source, destination: $0.destination) })

        // Re-resolve every UNIQUE domain — same withTaskGroup + resolveIPsParallel machinery the
        // full-apply path uses, including its 16-wide sliding window. Resolving once per domain
        // (vs. the old serial per-(domain,source) loop) only collapses duplicate work into one
        // consistent view; the planner below is order-independent given the resolved map, so the
        // route SET is identical.
        let userDNS = detectedDNSServer
        let fallbackDNS = config.fallbackDNS
        let uniqueDomains = Array(Set(domainsToResolve.map { $0.domain }))
        // Sliding-window resolve: cap in-flight domain resolutions (mirrors applyAllRoutesInternal).
        // Each domain fans out to ~5 dig/curl subprocesses, so adding a task per domain up front
        // could spawn a fork storm for large domain sets. Bound the in-flight count; every unique
        // domain is still resolved and lands in resolvedDomainIPs below (order-independent).
        let maxConcurrentResolves = 16
        let domainResults = await withTaskGroup(of: (String, [String]?).self) { group in
            var next = 0
            while next < uniqueDomains.count && next < maxConcurrentResolves {
                let domain = uniqueDomains[next]
                group.addTask {
                    let ips = await DNSResolver.resolveIPsParallel(for: domain, userDNS: userDNS, fallbackDNS: fallbackDNS)
                    return (domain, ips)
                }
                next += 1
            }
            var results: [(String, [String]?)] = []
            while let result = await group.next() {
                results.append(result)
                if next < uniqueDomains.count {
                    let domain = uniqueDomains[next]
                    group.addTask {
                        let ips = await DNSResolver.resolveIPsParallel(for: domain, userDNS: userDNS, fallbackDNS: fallbackDNS)
                        return (domain, ips)
                    }
                    next += 1
                }
            }
            return results
        }
        var resolvedDomainIPs: [String: [String]] = [:]
        for (domain, ips) in domainResults {
            if let ips = ips { resolvedDomainIPs[domain] = ips }
        }
        if routeEpoch == epoch {
            // Every enabled entry was looked up again, as on a full apply.
            unresolvedLookups = Self.lookupRecord(looked: domainsToResolve, answers: resolvedDomainIPs)
            recordResolveFailures(isInverse: isInverse, attempted: Set(uniqueDomains),
                                  resolved: Set(resolvedDomainIPs.keys),
                                  reconnected: lastVPNConnectAt != connectStamp)
        }

        // Plan the route delta purely (see DNSRefreshPlanner): which new kernel routes to add,
        // which ownership rows to commit once their route is present, and the full expected set.
        let plan = DNSRefreshPlanner.plan(
            domainsToResolve: domainsToResolve,
            resolvedDomainIPs: resolvedDomainIPs,
            cachedDomainIPs: dnsDiskCache,
            existingDestinations: existingDestinations,
            existingSourceDests: existingSourceDests,
            isInverse: isInverse,
            routeGateway: routeGateway,
            inverseCIDRs: inverseCIDRs
        )
        var expectedEntries = plan.expectedEntries

        // Apply: add each new kernel route (host route through the route gateway), tracking
        // successes. This is the same addRoute call the serial loop made.
        for plannedRoute in plan.routesToAdd {
            if await addRoute(plannedRoute.destination, gateway: routeGateway) {
                addedKernelRoutes.insert(plannedRoute.destination)
                updatedCount += 1
                log(.success, "DNS refresh: added new IP \(plannedRoute.destination)")
            }
        }

        // Commit ownership rows whose kernel route is present (already existed OR just added). The
        // not-already-owned gate was applied by the planner; this is the kernelHasRoute half of the
        // old inline condition, so together they reproduce it exactly. Epoch-gated (await-free): a
        // concurrent removeAllRoutes() means these rows must NOT be tracked — the kernel routes this
        // pass added are unstranded at the guard below instead. #61
        if routeEpoch == epoch {
            for candidate in plan.candidateActiveEntries {
                guard existingDestinations.contains(candidate.destination) || addedKernelRoutes.contains(candidate.destination) else { continue }
                activeRoutes.append(ActiveRoute(
                    destination: candidate.destination,
                    gateway: candidate.gateway,
                    source: candidate.source,
                    timestamp: Date()
                ))
            }
        }

        // Update DNS caches only for successfully resolved domains
        for (domain, ips) in resolvedDomainIPs {
            dnsDiskCache[domain] = ips
            if let firstIP = ips.first {
                dnsCache[domain] = firstIP
            }
        }
        if !resolvedDomainIPs.isEmpty {
            saveDNSCache()
        }

        // IP ranges (bypass mode): track as expected AND repair missing CIDR routes
        if !isInverse {
            for service in config.services where service.enabled {
                for range in service.ipRanges {
                    expectedEntries.insert(SourceDest(source: service.name, destination: range))

                    if existingDestinations.contains(range) { continue }
                    if addedKernelRoutes.contains(range) {
                        // Already repaired by another service — just add ownership (epoch-gated) #61
                        if routeEpoch == epoch {
                            activeRoutes.append(ActiveRoute(
                                destination: range,
                                gateway: routeGateway,
                                source: service.name,
                                timestamp: Date()
                            ))
                        }
                        continue
                    }
                    // Repair missing CIDR route
                    if await addRoute(range, gateway: routeGateway, isNetwork: true) {
                        if routeEpoch == epoch {
                            activeRoutes.append(ActiveRoute(
                                destination: range,
                                gateway: routeGateway,
                                source: service.name,
                                timestamp: Date()
                            ))
                        }
                        addedKernelRoutes.insert(range)
                        updatedCount += 1
                        log(.success, "DNS refresh: repaired missing CIDR route \(range) for \(service.name)")
                    }
                }
            }
        }

        // VPN Only CIDR entries: repair missing network routes
        if isInverse {
            for domain in config.inverseDomains where domain.enabled && domain.isCIDR {
                let cidr = domain.domain
                // Already tracked in expectedEntries above
                if existingDestinations.contains(cidr) { continue }
                if addedKernelRoutes.contains(cidr) { continue }
                if await addRoute(cidr, gateway: routeGateway, isNetwork: true) {
                    if routeEpoch == epoch {
                        activeRoutes.append(ActiveRoute(
                            destination: cidr,
                            gateway: routeGateway,
                            source: cidr,
                            timestamp: Date()
                        ))
                    }
                    addedKernelRoutes.insert(cidr)
                    updatedCount += 1
                    log(.success, "DNS refresh: repaired missing CIDR route \(cidr)")
                }
            }
        }

        // Source-aware stale entry removal
        let currentEntries = Set(listedRoutes.map { SourceDest(source: $0.source, destination: $0.destination) })
        let staleEntries = currentEntries.subtracting(expectedEntries)
        var removedCount = 0
        if !staleEntries.isEmpty {
            // Compute kernel removals BEFORE mutating activeRoutes
            let staleDestinations = Set(staleEntries.map { $0.destination })
            let remainingAfterRemoval = activeRoutes.filter { route in
                !staleEntries.contains(SourceDest(source: route.source, destination: route.destination))
            }
            let stillNeeded = Set(remainingAfterRemoval.map { $0.destination })
            let kernelRemovals = Array(staleDestinations.subtracting(stillNeeded))

            // Attempt kernel removal first
            var failedKernelRemovals: Set<String> = []
            if !kernelRemovals.isEmpty {
                let result = await removeRoutesBatchVia(kernelRemovals)
                failedKernelRemovals = Set(result.failedDestinations)
            }

            // Now remove stale entries, but retain those whose kernel removal failed
            activeRoutes.removeAll { route in
                let entry = SourceDest(source: route.source, destination: route.destination)
                guard staleEntries.contains(entry) else { return false }  // not stale, keep
                if failedKernelRemovals.contains(route.destination) { return false }  // kernel removal failed, keep
                return true
            }

            removedCount = kernelRemovals.count - failedKernelRemovals.count
            for entry in staleEntries.prefix(5) {
                log(.info, "DNS refresh: removed stale \(entry.destination) (source: \(entry.source))")
            }
            if staleEntries.count > 5 {
                log(.info, "DNS refresh: ... and \(staleEntries.count - 5) more stale entries removed")
            }
            if !failedKernelRemovals.isEmpty {
                log(.warning, "DNS refresh: \(failedKernelRemovals.count) kernel removals failed — entries retained")
            }
        }

        // Preemption check: if removeAllRoutes() ran during our awaits, skip commits
        guard routeEpoch == epoch else {
            log(.warning, "DNS refresh aborted: routes were cleared during operation")
            await unstrandRoutes(attempted: addedKernelRoutes, addFailed: [])
            nextDNSRefresh = config.autoDNSRefresh ? Date().addingTimeInterval(config.dnsRefreshInterval) : nil
            return
        }

        // Update hosts file if enabled and still connected
        if config.manageHostsFile && isVPNConnected {
            if await updateHostsFile() { log(.info, "DNS refresh: hosts file updated") }
            else { log(.warning, "DNS refresh: hosts file update FAILED — /etc/hosts may be stale") }
        }

        lastDNSRefresh = Date()
        nextDNSRefresh = config.autoDNSRefresh ? Date().addingTimeInterval(config.dnsRefreshInterval) : nil

        if updatedCount > 0 || removedCount > 0 {
            log(.success, "DNS refresh complete: \(updatedCount) added, \(removedCount) removed")
        } else {
            log(.info, "DNS refresh complete: routes up to date")
        }
    }
    
    /// Force an immediate DNS refresh
    func forceDNSRefresh() {
        Task {
            await performDNSRefresh(userInitiated: true)
        }
    }
    
    /// Edits the global SOCKS5 proxy (General > Advanced) and keeps its Proxy route in step
    /// (`Config.withGlobalProxy`), then saves, and restarts or re-points that route's listener.
    func updateGlobalProxy(_ change: (inout ProxyConfig) -> Void) {
        guard !isConfigLoadFailed else { return }
        var next = config.proxyConfig
        change(&next)
        guard next != config.proxyConfig else { return }
        let routesBefore = config.routes
        config = config.withGlobalProxy(next)
        saveConfig()
        if config.routes != routesBefore {
            Task { await reconcileProxyListeners() }
        }
    }

    /// Test SOCKS5 proxy connection
    func testProxyConnection() async {
        guard config.proxyConfig.isConfigured else {
            await MainActor.run {
                proxyTestResult = ProxyTestResult(success: false, message: String(localized: "Proxy not configured"))
            }
            return
        }
        
        await MainActor.run {
            isTestingProxy = true
            proxyTestResult = nil
        }
        
        defer {
            Task { @MainActor in
                isTestingProxy = false
            }
        }
        
        // Test TCP connection to proxy server
        let server = config.proxyConfig.server
        let port = config.proxyConfig.port

        // Validate server is a valid hostname/IP (reject flag injection)
        guard !server.isEmpty,
              !server.hasPrefix("-"),
              server.range(of: #"^[a-zA-Z0-9]([a-zA-Z0-9.\-]*[a-zA-Z0-9])?$"#, options: .regularExpression) != nil,
              port > 0, port < 65536 else {
            await MainActor.run {
                proxyTestResult = ProxyTestResult(success: false, message: String(localized: "Invalid server or port"))
            }
            return
        }

        // Use nc (netcat) to test connection
        let args = ["-z", "-w", "5", server, String(port)]
        let endpoint = "\(server):\(port)"
        guard let result = await runProcessAsync("/usr/bin/nc", arguments: args, timeout: 6.0) else {
            await MainActor.run {
                proxyTestResult = ProxyTestResult(success: false, message: String(localized: "Connection timeout"))
            }
            return
        }
        
        if result.exitCode == 0 {
            await MainActor.run {
                proxyTestResult = ProxyTestResult(success: true, message: String(localized: "Connected to \(endpoint)"))
                log(.success, "SOCKS5 proxy test successful: \(server):\(port)")
            }
        } else {
            await MainActor.run {
                proxyTestResult = ProxyTestResult(success: false, message: String(localized: "Cannot connect to \(endpoint)"))
                log(.warning, "SOCKS5 proxy test failed: \(server):\(port)")
            }
        }
    }
    
    /// Adds to the Bypass list and says what happened: the entry saved, or why nothing
    /// was. The Domains tab shows the answer under its field; the control socket's
    /// `domain.add` maps it to its error codes.
    @discardableResult
    func addDomain(_ domain: String) -> Result<AddedDomain, AddDomainError> {
        let trimmed = domain.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned: String
        switch checkDomainInput(trimmed, list: .bypass) {
        case .failure(let error):
            log(.warning, error.message)
            return .failure(error)
        case .success(let checked):
            cleaned = checked.value
        }
        guard !config.domains.contains(where: { $0.domain == cleaned }) else {
            log(.warning, "Domain \(cleaned) already exists")
            return .failure(.alreadyListed(value: cleaned, list: .bypass))
        }
        if let service = ServiceNameClash.service(named: cleaned, in: config.services) {
            let error = AddDomainError.nameTakenByService(value: cleaned, service: service.name)
            log(.warning, error.message)
            return .failure(error)
        }

        let entry = DomainEntry(domain: cleaned)
        config.domains.append(entry)
        saveConfig()
        log(.success, "Added domain: \(cleaned)")
        routeNewBypassEntry(entry)
        return .success(AddedDomain(entry: entry, list: .bypass, typed: trimmed))
    }

    /// Puts back a Bypass entry that a delete in Settings took out: the same id, switch and
    /// place in the list. Its routes go in by the same path as `addDomain`'s. Returns false,
    /// and changes nothing, when the list holds that name again (added back by hand or
    /// through `vpnb`), a service has taken it as its name since, or the delete has not
    /// finished taking it out.
    @discardableResult
    func restoreDomain(_ entry: DomainEntry, at index: Int) -> Bool {
        guard !config.domains.contains(where: { $0.id == entry.id || $0.domain == entry.domain }) else {
            log(.warning, "Domain \(entry.domain) is already on the list, nothing to restore")
            return false
        }
        if let service = ServiceNameClash.service(named: entry.domain, in: config.services) {
            log(.warning, "Domain \(entry.domain) not restored: \(AddDomainError.nameTakenByService(value: entry.domain, service: service.name).message)")
            return false
        }
        config.domains.insert(entry, at: min(max(index, 0), config.domains.count))
        saveConfig()
        log(.success, "Restored domain: \(entry.domain)")
        if entry.enabled { routeNewBypassEntry(entry) }
        return true
    }

    /// Installs the routes of an entry just put on the Bypass list, by `addDomain` or
    /// `restoreDomain`.
    private func routeNewBypassEntry(_ entry: DomainEntry) {
        let cleaned = entry.domain
        // A removed entry of this name may have left its lookup record; the lookup below may
        // not run. The VPN Only entry of the same name shares the record, so it keeps it.
        if !config.inverseDomains.contains(where: { $0.domain == cleaned }) {
            noteLookups(for: cleaned, unresolved: [])
        }
        // Paused: the entry is saved, and Resume applies it.
        if isVPNConnected && bypassListIsLive && !isPaused && acquireRouteOperation() {
            Task {
                defer { releaseRouteOperation() }
                let epoch = routeEpoch
                guard let gateway = await ensureGateway() else {
                    log(.error, "Cannot route \(cleaned): no local gateway detected. Try Refresh Routes.")
                    return
                }
                if let routes = await applyRoutesForDomain(entry.domain, gateway: gateway, source: cleaned) {
                    guard routeEpoch == epoch else {
                        await unstrandRoutes(attempted: Set(routes.map { $0.destination }), addFailed: [])
                        return
                    }
                    activeRoutes.append(contentsOf: routes)
                    if config.manageHostsFile {
                        await updateHostsFile()
                    }
                } else {
                    log(.warning, "DNS resolution failed for \(cleaned), retrying in 15s...")
                    scheduleRetry(for: cleaned)
                }
            }
        }
    }

    func scheduleRetry(for domain: String) {
        guard !isPaused else { return }
        pendingRetryTasks[domain]?.cancel()
        pendingRetryTasks[domain] = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.retryDelayNs)
            } catch {
                return
            }
            guard let self else { return }
            await self.retryFailedDomain(domain)
            self.pendingRetryTasks.removeValue(forKey: domain)
        }
    }
    
    private func retryFailedDomain(_ domain: String) async {
        guard !isPaused else { return }
        // Custom mode: a rule-domain that failed DNS re-triggers a full custom re-apply
        // (re-resolving every rule against live DNS), reusing scheduleRetry's per-domain
        // timer/dedup machinery. applyCustomRoutesInternal is gate-free, so we take the
        // route lock here (exactly as applyAllRoutes does); the diff-before-mutate guard
        // makes a redundant re-apply cheap, and when several domains failed together only
        // the first retry does real work (the rest find the gate held and skip). The
        // legacy per-domain path below is untouched — this branch never runs in classic
        // modes (usesCustomEngine is false there).
        if Self.usesCustomEngine(schemaVersion: config.schemaVersion, routingMode: config.routingMode) {
            guard isVPNConnected else { return }
            guard !activeRoutes.contains(where: { $0.source == domain }) else {
                log(.info, "Skipping retry for \(domain) — routes already exist")
                return
            }
            guard acquireRouteOperation() else {
                log(.info, "Retry skipped for \(domain): route operation in progress")
                return
            }
            defer { releaseRouteOperation() }
            log(.info, "Retrying custom DNS for \(domain)...")
            await applyCustomRoutesInternal(useCacheOnly: false, sendNotification: false)
            return
        }

        guard let entry = config.domains.first(where: { $0.domain == domain && $0.enabled }) else { return }
        guard isVPNConnected else { return }
        guard let gateway = await ensureGateway() else {
            log(.error, "Retry skipped for \(domain): no local gateway detected")
            return
        }
        guard !activeRoutes.contains(where: { $0.source == domain }) else {
            log(.info, "Skipping retry for \(domain) — routes already exist")
            return
        }

        guard acquireRouteOperation() else {
            log(.info, "Retry skipped for \(domain): route operation in progress")
            return
        }
        defer { releaseRouteOperation() }
        let epoch = routeEpoch

        log(.info, "Retrying DNS for \(domain)...")
        if let routes = await applyRoutesForDomain(entry.domain, gateway: gateway, source: domain) {
            guard routeEpoch == epoch else {
                await unstrandRoutes(attempted: Set(routes.map { $0.destination }), addFailed: [])
                return
            }
            activeRoutes.append(contentsOf: routes)
            if config.manageHostsFile {
                await updateHostsFile()
            }
            log(.success, "Retry succeeded for \(domain): \(routes.count) routes added")
        } else {
            log(.warning, "Retry failed for \(domain) — will resolve on next DNS refresh")
        }
    }
    
    func cancelAllRetries() {
        pendingRetryTasks.values.forEach { $0.cancel() }
        pendingRetryTasks.removeAll()
    }

    // MARK: - Re-route latch (leak-critical: never drop a needed re-route)

    /// The 10s re-route cooldown: true while a re-route ran within the last 10s.
    /// Preserves the original cooldown semantics — a change during the window is
    /// deferred (latched), not dropped, and applies as soon as the window elapses.
    private func rerouteCooldownActive() -> Bool {
        guard let last = lastInterfaceReroute else { return false }
        return Date().timeIntervalSince(last) < (rerouteCooldownOverrideForTests ?? 10)
    }

    /// The re-route action itself: RECONCILE the installed routes against the desired set
    /// for the current gateway. The resulting kernel route SET is the same one the old
    /// teardown-then-rebuild produced — only the mutations taken to reach it changed.
    /// Callers must already have decided (via RerouteDecider) that a re-route is warranted
    /// and runnable.
    func performReroute() async {
        // Paused, nothing is installed to re-point; Resume applies on the current gateway.
        guard !isPaused else {
            pendingReroute = false
            pendingRerouteReason = nil
            return
        }
        // A background refresh (after a connect, a Resume or the last switch) may still be
        // resolving, holding the route gate: the deciders let the re-route run anyway. Stop it
        // and wait it out, as the settle-gated apply does: its answers were for the old tunnel,
        // and this re-route starts its own refresh. A cancelled refresh writes nothing and stops
        // waiting for its lookups at once (one cancelled before it started returns at once). One
        // that took the gate in Custom mode is a full apply that runs to the end, so it is not
        // waited for here, inside the status pass: the deciders latch the re-route while it
        // holds the gate, as before.
        if let previous = backgroundRefreshTask {
            previous.cancel()
            if !(backgroundRefreshHoldsGate && backgroundRefreshIsCustomApply) {
                let clears = routeClears
                await previous.value
                backgroundRefreshTask = nil
                // The user removed every route meanwhile: nothing to re-point.
                guard routeClears == clears else { return }
            }
        }
        lastInterfaceReroute = Date()
        var refreshAfter = false
        if localGateway != nil, acquireRouteOperation() {
            // Clear the latch HERE — at the START of the re-route, synchronously after
            // acquiring the gate and BEFORE the multi-second apply below. This ordering
            // is leak-critical: two checkVPNStatus passes can interleave on @MainActor
            // (refreshStatus spawns independent Tasks), so a concurrent pass that sees a
            // NEWER interface change while this apply is in flight finds the gate held
            // (isApplyingRoutes == true) and .latches it. Clearing at the END would wipe
            // that fresh latch and strand the routes on the now-stale interface — the
            // exact silent leak this fix exists to prevent. Clearing first lets the
            // fresh latch survive; the retry chain then drains it to the newest
            // interface. It also means the clear runs ONLY when a re-route actually runs,
            // never on the no-gateway / gate-not-acquired no-op branches.
            pendingReroute = false
            pendingRerouteReason = nil
            // Release via defer, like every other gate holder in this file. The body below
            // suspends (a full apply resolves DNS and awaits the helper), and an unwind at any
            // of those suspension points — task cancellation on quit, for instance — would skip
            // a trailing release and leak the gate. A leaked gate is silent and permanent:
            // acquireRouteOperation() try-acquires, so every later apply, re-route and DNS
            // refresh would give up without a word for the rest of the process's life.
            defer {
                isLoading = false
                releaseRouteOperation()
            }
            isLoading = true
            if let overrideApply = rerouteApplyOverrideForTests {
                // Test-only seam (nil in production): exercises the latch-clear timing
                // without touching the helper, kernel routes, or /etc/hosts.
                await overrideApply()
            } else {
                // #65: reconcile, do NOT tear down first.
                //
                // The old `removeAllRoutes()` + `applyAllRoutesInternal()` pair emptied
                // activeRoutes (removeAllRoutes clears it), which left `shouldSkipReapply`
                // structurally unable to fire on this path — activePairs was always empty, so
                // it never equalled desiredPairs. Every re-route therefore re-issued the ENTIRE
                // route set: N deletes from the teardown plus N delete-before-adds from the
                // re-apply, i.e. ~3N kernel mutations.
                //
                // In Bypass mode those routes egress via the LOCAL gateway, so a VPN interface
                // renumber (the usual trigger) changes no destination|gateway pair at all —
                // the entire storm rebuilt routes to the values they already had. Every one of
                // those mutations raises a kernel route-change event, and GlobalProtect's
                // connection monitor re-validates its own gateway route on each one; when that
                // lookup transiently fails it tears down and re-negotiates the tunnel.
                //
                // applyAllRoutesInternal already does the right thing on its own: it computes
                // the desired set, skips entirely when it matches what we hold (zero mutations),
                // and drops genuinely stale destinations via commitAppliedRoutes' orphan
                // cleanup. A real gateway change is still applied — in place, without a window
                // where the route is absent, which also removes a brief VPN-Only leak window
                // the teardown used to open.
                // forceReassert: re-assert every route against the KERNEL, not just against our
                // in-memory model.
                //
                // 3.1.7 removed `removeAllRoutes()` from this path to stop the churn, but that
                // teardown had a second, unnoticed job: it re-issued every route unconditionally,
                // so any divergence between our model and the actual routing table self-healed on
                // every interface change — exactly the event during which the kernel purges routes
                // bound to a departing utun. Without it, `shouldSkipReapply` compares desired
                // against our own bookkeeping, sees them equal, and performs ZERO kernel operations
                // while the kernel no longer holds the routes at all. The only remaining recovery
                // was the manual Refresh button.
                //
                // forceReassert restores that self-healing, and since 1.10.0 it is nearly free:
                // the helper reads each route first and writes only the ones that actually differ,
                // so a fully-correct set costs N reads and zero mutations — no route-change events,
                // nothing for a coexisting VPN client to react to. This is what makes the 3.1.7 and
                // 3.1.8 changes compose instead of cancelling each other out.
                //
                // From the addresses already resolved first, as the connect does (#232): the full
                // apply looks every name up before it writes a route, ~50 s for 204 names, and a
                // second VPN that drops and returns every minute or two switched the tunnel that
                // often. In Bypass the routes keep the local gateway, so this re-sends them and the
                // helper writes nothing, unless the local router is what changed; in VPN Only and on Custom pinned routes the gateway or
                // tunnel moved, and every route is rewritten to the new one, stale ones removed.
                // DNS is refreshed after it in the background. The full apply still runs when
                // nothing was resolved before, when a cached add fails (the refresh adds only
                // changed answers, so it would never retry it), and in VPN Only under
                // GlobalProtect, which both paths refuse.
                let refusedFromCache = config.routingMode == .vpnOnly && vpnType == .globalProtect
                let epoch = routeEpoch
                if !dnsDiskCache.isEmpty && !refusedFromCache,
                   await applyRoutesFromCacheInternal(forceReassert: true) {
                    log(.info, "Routes put back from the DNS cache after the switch; refreshing DNS in the background")
                    refreshAfter = true
                } else if routeEpoch == epoch {
                    // Not after a teardown (quit, Remove All) preempted the cache apply: the full
                    // apply would put back what it just removed.
                    await applyAllRoutesInternal(sendNotification: false, forceReassert: true)
                }
            }
        } else if localGateway == nil {
            log(.error, "Re-route needed but no gateway detected")
        } else if !pendingReroute {
            // The gate was taken while the refresh above wound down: latch the re-route, never
            // drop it (see RerouteDecider).
            pendingReroute = true
            log(.info, "Re-route deferred (\(pendingRerouteReason ?? "pending")) — route op busy; will retry until applied")
            scheduleRerouteRetry()
        }
        // After the gate is released above: the refresh takes it itself. A newer re-route or
        // connect cancels it (backgroundRefreshHoldsGate).
        if refreshAfter && !isShuttingDown {
            let scheduledEpoch = routeEpoch
            backgroundRefreshTask = Task.detached { [weak self] in
                await self?.backgroundDNSRefresh(sendNotification: false, scheduledEpoch: scheduledEpoch)
            }
        }
    }

    /// Drain a latched (deferred) re-route without waiting for the 30s status timer.
    /// Bounded and single-flight: at most one chain runs, it sleeps between attempts,
    /// and it stops as soon as the latch clears or after `rerouteRetryMaxAttempts`.
    /// If it gives up while still pending (e.g. a very long DNS refresh), the periodic
    /// checkVPNStatus re-latches and reschedules, so the re-route is never permanently
    /// lost. Matches the scheduleRetry(for:) idiom used for failed-domain retries.
    private func scheduleRerouteRetry() {
        guard rerouteRetryTask == nil else { return }   // a chain is already draining the latch
        rerouteRetryTask = Task { [weak self] in
            var attempts = 0
            while attempts < Self.rerouteRetryMaxAttempts {
                attempts += 1
                do {
                    try await Task.sleep(nanoseconds: Self.rerouteRetryDelayNs)
                } catch {
                    break   // cancelled (e.g. VPN disconnected)
                }
                guard let self else { return }
                if await self.attemptPendingReroute() { break }   // latch resolved
            }
            guard let self else { return }
            self.rerouteRetryTask = nil
            // Bounded on purpose: we STOP here even if the latch is still set (e.g. the
            // gateway or helper is persistently unavailable). Re-kicking a fresh chain from
            // inside this one would busy-loop every `rerouteRetryDelayNs` forever — a battery
            // drain, not a drain of the latch. The latch stays set; the periodic
            // checkVPNStatus() (30s status timer + network-change events) re-runs the SAME
            // RerouteDecider, which returns .latch while (pending && !canRunNow) and calls
            // scheduleRerouteRetry() again — a fresh bounded chain on the next pass. So a
            // still-blocked re-route is retried on the next status tick, never permanently
            // lost, and never in a tight loop.
        }
    }

    /// One attempt to satisfy a latched re-route against freshly-detected state.
    /// Returns true when the retry chain should STOP (re-routed, disconnected, or the
    /// latch was already cleared by checkVPNStatus); false to keep retrying. Re-runs
    /// the SAME pure RerouteDecider so the retry and the timer share one decision.
    private func attemptPendingReroute() async -> Bool {
        guard pendingReroute else { return true }   // already handled elsewhere
        guard !isPaused else {                      // nothing to re-point while paused
            pendingReroute = false
            pendingRerouteReason = nil
            return true
        }
        guard isVPNConnected else {                 // disconnected during the wait — drop it
            pendingReroute = false
            pendingRerouteReason = nil
            return true
        }
        // Re-detect the gateway — it may have been missing when we latched.
        let gateway = await ensureGateway()
        let canApplyRoutes = gateway != nil && HelperManager.shared.isHelperInstalled
        switch RerouteDecider.decide(
            interfaceChanged: false,
            tailscaleChanged: false,
            pending: pendingReroute,
            isLoading: isLoading,
            isApplyingRoutes: isApplyingRoutes && !refreshYieldsToReroute,
            cooldownActive: rerouteCooldownActive(),
            hasGateway: canApplyRoutes
        ) {
        case .reroute:
            log(.warning, pendingRerouteReason ?? "Re-routing through current gateway (deferred)")
            await performReroute()
            // performReroute cleared the latch at its START; if a concurrent
            // checkVPNStatus re-latched a NEWER change during the apply, pendingReroute
            // is true again — keep looping to drain it rather than exiting the chain.
            return !pendingReroute
        case .latch:
            return false   // still blocked (gate held / cooldown / not ready) — retry
        case .none:
            pendingReroute = false
            pendingRerouteReason = nil
            return true
        }
    }
    
    /// Returns the route-cleanup task when one was started, so the control socket can answer
    /// only after the entry is gone from the config (the GUI ignores it).
    @discardableResult
    func removeDomain(_ domain: DomainEntry) -> Task<Void, Never>? {
        // Outside the modes that route this list there is nothing of it in the kernel, and a
        // route or a DNS retry with the same name belongs to a Custom rule or the other list;
        // leave both alone.
        let live = bypassListIsLive
        if live {
            pendingRetryTasks[domain.domain]?.cancel()
            pendingRetryTasks.removeValue(forKey: domain.domain)
        }

        guard live, acquireRouteOperation() else {
            // Config still updated even if routes can't be removed right now
            config.domains.removeAll { $0.id == domain.id }
            saveConfig()
            log(.info, "Removed domain: \(domain.domain) (route cleanup deferred)")
            return nil
        }
        return Task {
            defer { releaseRouteOperation() }
            await removeRoutesForSource(domain.domain)
            config.domains.removeAll { $0.id == domain.id }
            saveConfig()
            if config.manageHostsFile { await updateHostsFile() }
            log(.info, "Removed domain: \(domain.domain)")
        }
    }
    
    /// Toggle a domain's enabled state and update routes
    func toggleDomain(_ domainId: UUID) {
        guard let index = config.domains.firstIndex(where: { $0.id == domainId }) else { return }
        config.domains[index].enabled.toggle()
        saveConfig()
        
        let domain = config.domains[index]
        log(.info, "\(domain.domain) \(domain.enabled ? "enabled" : "disabled")")
        
        if isVPNConnected && bypassListIsLive && acquireRouteOperation() {
            Task {
                defer { releaseRouteOperation() }
                let epoch = routeEpoch
                if domain.enabled {
                    guard let gateway = await ensureGateway() else {
                        log(.error, "Cannot route \(domain.domain): no local gateway detected")
                        return
                    }
                    let resolvable = domain.domain
                    if let routes = await applyRoutesForDomain(resolvable, gateway: gateway, source: domain.domain) {
                        guard routeEpoch == epoch else {
                            await unstrandRoutes(attempted: Set(routes.map { $0.destination }), addFailed: [])
                            return
                        }
                        activeRoutes.append(contentsOf: routes)
                        if config.manageHostsFile {
                            await updateHostsFile()
                        }
                    }
                } else {
                    await removeRoutesForSource(domain.domain)
                    if config.manageHostsFile { await updateHostsFile() }
                }
            }
        } else if !isVPNConnected {
            Task { await releaseBlocksIfUnwanted() }
        }
    }

    /// Bulk enable/disable all domains with loading state (incremental). Returns the ids it
    /// switched, so Settings can switch exactly those back.
    @discardableResult
    func setAllDomainsEnabled(_ enabled: Bool) -> [UUID] {
        setDomainsEnabled(Set(config.domains.map(\.id)), enabled)
    }

    /// Switches the Bypass entries in `ids` on or off (incremental), the way
    /// `setAllDomainsEnabled` does for all of them. Returns the ids it switched.
    @discardableResult
    func setDomainsEnabled(_ ids: Set<UUID>, _ enabled: Bool) -> [UUID] {
        // Get domains that need to change
        let domainsToChange = config.domains.filter { ids.contains($0.id) && $0.enabled != enabled }
        let changed = domainsToChange.map(\.id)

        // Update config
        for i in config.domains.indices where ids.contains(config.domains[i].id) {
            config.domains[i].enabled = enabled
        }
        saveConfig()

        log(.info, ids.count == config.domains.count
            ? (enabled ? "Enabled all domains" : "Disabled all domains")
            : "\(enabled ? "Enabled" : "Disabled") \(changed.count) domain(s)")

        guard isVPNConnected, acquireRouteOperation() else { return changed }
        Task {
            defer { releaseRouteOperation() }
            let epoch = routeEpoch
            var passAdded: Set<String> = []  // #61: kernel dests added across this pass, for unstrand-on-preempt
            let gateway: String? = enabled ? await ensureGateway() : nil
            if enabled && gateway == nil {
                log(.error, "Cannot enable domains: no local gateway detected")
                return
            }
            for domain in domainsToChange {
                guard routeEpoch == epoch else {
                    await unstrandRoutes(attempted: passAdded, addFailed: [])
                    return
                }
                if enabled, let gw = gateway {
                    let resolvable = domain.domain
                    if let routes = await applyRoutesForDomain(resolvable, gateway: gw, source: domain.domain, persistCache: false) {
                        passAdded.formUnion(routes.map { $0.destination })
                        guard routeEpoch == epoch else {
                            await unstrandRoutes(attempted: passAdded, addFailed: [])
                            return
                        }
                        activeRoutes.append(contentsOf: routes)
                    }
                } else if !enabled {
                    await removeRoutesForSource(domain.domain)
                }
            }
            saveDNSCache()
            if config.manageHostsFile {
                await updateHostsFile()
            }
        }
        return changed
    }
    
    /// Remove all routes matching a source (domain name or service name)
    /// Only removes kernel routes if no other source shares the same destination
    private func removeRoutesForSource(_ source: String) async {
        // An entry taken off the list while its addresses are blocked loses its blocks, except
        // an address another blocked entry shares.
        let otherBlocked = Set(blockedRoutes.filter { $0.source != source }.map(\.destination))
        let ownBlocked = Set(blockedRoutes.filter { $0.source == source }.map(\.destination))
        if !ownBlocked.isEmpty {
            blockedRoutes.removeAll { $0.source == source && otherBlocked.contains($0.destination) }
            await releaseBlocks(only: ownBlocked.subtracting(otherBlocked), reason: "\(source) is off the list")
        }
        // Never a per-app entry, even if a custom service were named like one (`app:<uuid>`): the
        // Routes engine removes those through the guarded delete.
        let routesToRemove = activeRoutes.filter { $0.source == source && !AppRouteSource.isAppRoute($0.source) }
        let destinationsStillNeeded = Set(activeRoutes.filter { $0.source != source || AppRouteSource.isAppRoute($0.source) }
            .map { $0.destination })

        // Deduplicate destinations to avoid attempting the same kernel removal twice
        var seenDestinations: Set<String> = []
        var kernelRemoved = 0
        var failedKernelRemovals: Set<String> = []
        for route in routesToRemove {
            guard seenDestinations.insert(route.destination).inserted else { continue }
            if !destinationsStillNeeded.contains(route.destination) {
                if await removeRoute(route.destination) {
                    kernelRemoved += 1
                } else {
                    failedKernelRemovals.insert(route.destination)
                }
            }
        }

        await MainActor.run {
            // Remove entries for this source, but retain entries whose kernel removal failed
            activeRoutes.removeAll { route in
                route.source == source && !AppRouteSource.isAppRoute(route.source) && !failedKernelRemovals.contains(route.destination)
            }
        }

        if !routesToRemove.isEmpty {
            if failedKernelRemovals.isEmpty {
                log(.info, "Removed \(routesToRemove.count) route entries for \(source) (\(kernelRemoved) kernel routes)")
            } else {
                log(.warning, "Removed routes for \(source): \(kernelRemoved) kernel routes removed, \(failedKernelRemovals.count) retained (kernel removal failed)")
            }
        }
    }
    
    /// Apply routes for a single service (used when adding/editing custom services while VPN is connected)
    private func applyRoutesForService(_ service: ServiceEntry) async {
        guard let gateway = localGateway else { return }
        await applyRoutesForService(service, gateway: gateway)
    }

    // MARK: - Inverse Domain Management

    /// Adds a domain or an IP range to the VPN Only list and says what happened, like
    /// `addDomain`.
    @discardableResult
    func addInverseDomain(_ domain: String) -> Result<AddedDomain, AddDomainError> {
        let trimmed = domain.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned: String, cidr: Bool
        switch checkDomainInput(trimmed, list: .vpnOnly) {
        case .failure(let error):
            log(.warning, error.message)
            return .failure(error)
        case .success(let checked):
            cleaned = checked.value
            cidr = checked.isCIDR
        }

        guard !config.inverseDomains.contains(where: { $0.domain == cleaned }) else {
            log(.warning, "VPN Only entry \(cleaned) already exists")
            return .failure(.alreadyListed(value: cleaned, list: .vpnOnly))
        }
        let inverseEntry = DomainEntry(domain: cleaned, isCIDR: cidr)
        config.inverseDomains.append(inverseEntry)
        saveConfig()
        log(.success, "Added VPN Only \(cidr ? "CIDR" : "")domain: \(cleaned)")
        routeNewInverseEntry(inverseEntry)
        return .success(AddedDomain(entry: inverseEntry, list: .vpnOnly, typed: trimmed))
    }

    /// Puts back a VPN Only entry that a delete in Settings took out, like `restoreDomain`.
    /// Its routes go in by the same path as `addInverseDomain`'s.
    @discardableResult
    func restoreInverseDomain(_ entry: DomainEntry, at index: Int) -> Bool {
        guard !config.inverseDomains.contains(where: { $0.id == entry.id || $0.domain == entry.domain }) else {
            log(.warning, "VPN Only entry \(entry.domain) is already on the list, nothing to restore")
            return false
        }
        config.inverseDomains.insert(entry, at: min(max(index, 0), config.inverseDomains.count))
        saveConfig()
        log(.success, "Restored VPN Only \(entry.isCIDR ? "CIDR" : "")domain: \(entry.domain)")
        if entry.enabled { routeNewInverseEntry(entry) }
        return true
    }

    /// Installs the routes of an entry just put on the VPN Only list, by `addInverseDomain`
    /// or `restoreInverseDomain`.
    private func routeNewInverseEntry(_ inverseEntry: DomainEntry) {
        let cleaned = inverseEntry.domain, cidr = inverseEntry.isCIDR
        // As on the Bypass list: drop a removed entry's record, unless a Bypass entry shares it.
        if !config.domains.contains(where: { $0.domain == cleaned }) {
            noteLookups(for: cleaned, unresolved: [])
        }
        if isVPNConnected && config.routingMode == .vpnOnly && !isPaused && acquireRouteOperation() {
            Task {
                defer { releaseRouteOperation() }
                let epoch = routeEpoch
                guard let gw = vpnGateway else {
                    log(.error, "Cannot route \(cleaned): no VPN gateway detected")
                    return
                }
                if cidr {
                    if await addRoute(cleaned, gateway: gw, isNetwork: true) {
                        guard routeEpoch == epoch else {
                            await unstrandRoutes(attempted: [cleaned], addFailed: [])
                            return
                        }
                        activeRoutes.append(ActiveRoute(
                            destination: cleaned,
                            gateway: gw,
                            source: cleaned,
                            timestamp: Date()
                        ))
                        log(.success, "Routed CIDR \(cleaned) through VPN")
                    }
                } else if let routes = await applyRoutesForDomain(inverseEntry.domain, gateway: gw, source: cleaned) {
                    guard routeEpoch == epoch else {
                        await unstrandRoutes(attempted: Set(routes.map { $0.destination }), addFailed: [])
                        return
                    }
                    activeRoutes.append(contentsOf: routes)
                    if config.manageHostsFile { await updateHostsFile() }
                }
            }
        }
    }

    /// Returns the route-cleanup task when one was started (see `removeDomain`).
    @discardableResult
    func removeInverseDomain(_ domain: DomainEntry) -> Task<Void, Never>? {
        // Same guard as `removeDomain`: only VPN Only routes this list.
        guard config.routingMode == .vpnOnly, acquireRouteOperation() else {
            config.inverseDomains.removeAll { $0.id == domain.id }
            saveConfig()
            log(.info, "Removed VPN Only \(domain.isCIDR ? "CIDR" : "domain"): \(domain.domain) (route cleanup deferred)")
            return nil
        }
        return Task {
            defer { releaseRouteOperation() }
            await removeRoutesForSource(domain.domain)
            config.inverseDomains.removeAll { $0.id == domain.id }
            saveConfig()
            if config.manageHostsFile { await updateHostsFile() }
            log(.info, "Removed VPN Only \(domain.isCIDR ? "CIDR" : "domain"): \(domain.domain)")
        }
    }

    func toggleInverseDomain(_ domainId: UUID) {
        guard let index = config.inverseDomains.firstIndex(where: { $0.id == domainId }) else { return }
        config.inverseDomains[index].enabled.toggle()
        saveConfig()

        let domain = config.inverseDomains[index]
        log(.info, "VPN Only: \(domain.domain) \(domain.enabled ? "enabled" : "disabled")")

        if isVPNConnected && config.routingMode == .vpnOnly && acquireRouteOperation() {
            Task {
                defer { releaseRouteOperation() }
                let epoch = routeEpoch
                if domain.enabled {
                    guard let gw = vpnGateway else { return }
                    if domain.isCIDR {
                        // CIDR: add network route directly
                        if await addRoute(domain.domain, gateway: gw, isNetwork: true) {
                            guard routeEpoch == epoch else {
                                await unstrandRoutes(attempted: [domain.domain], addFailed: [])
                                return
                            }
                            activeRoutes.append(ActiveRoute(
                                destination: domain.domain,
                                gateway: gw,
                                source: domain.domain,
                                timestamp: Date()
                            ))
                        }
                    } else {
                        let resolvable = domain.domain
                        if let routes = await applyRoutesForDomain(resolvable, gateway: gw, source: domain.domain) {
                            guard routeEpoch == epoch else {
                                await unstrandRoutes(attempted: Set(routes.map { $0.destination }), addFailed: [])
                                return
                            }
                            activeRoutes.append(contentsOf: routes)
                            if config.manageHostsFile { await updateHostsFile() }
                        }
                    }
                } else {
                    await removeRoutesForSource(domain.domain)
                    if config.manageHostsFile { await updateHostsFile() }
                }
            }
        }
    }

    /// Returns the ids it switched, like `setAllDomainsEnabled`.
    @discardableResult
    func setAllInverseDomainsEnabled(_ enabled: Bool) -> [UUID] {
        setInverseDomainsEnabled(Set(config.inverseDomains.map(\.id)), enabled)
    }

    /// Switches the VPN Only entries in `ids` on or off, then re-applies the list the way
    /// `setAllInverseDomainsEnabled` does. Returns the ids it switched.
    @discardableResult
    func setInverseDomainsEnabled(_ ids: Set<UUID>, _ enabled: Bool) -> [UUID] {
        let changed = config.inverseDomains.filter { ids.contains($0.id) && $0.enabled != enabled }.map(\.id)
        for i in config.inverseDomains.indices where ids.contains(config.inverseDomains[i].id) {
            config.inverseDomains[i].enabled = enabled
        }
        saveConfig()
        log(.info, ids.count == config.inverseDomains.count
            ? (enabled ? "Enabled all VPN Only domains" : "Disabled all VPN Only domains")
            : "\(enabled ? "Enabled" : "Disabled") \(changed.count) VPN Only domain(s)")

        if isVPNConnected && config.routingMode == .vpnOnly && acquireRouteOperation() {
            let clears = routeClears
            Task {
                defer { releaseRouteOperation() }
                await rebuildAllRoutes(unlessClearedSince: clears)
                if config.manageHostsFile { await updateHostsFile() }
            }
        } else if !isVPNConnected {
            Task { await releaseBlocksIfUnwanted() }
        }
        return changed
    }

    /// Switch routing mode and re-apply routes
    func setRoutingMode(_ mode: RoutingMode) {
        guard config.routingMode != mode else { return }
        // Changing mode ends a pause: the switch below runs the new mode's normal apply.
        if isPaused { endPause(reason: "the mode changed", apply: false) }

        // Entering Custom mode: ensure the routes/rules model exists so the user's
        // bypass/vpnOnly lists keep routing after the switch. This is a pure migration
        // (Config.preparedForCustomMode) shared with the CLI so both surfaces behave
        // identically. It supersedes the old `schemaVersion < 2` guard, which let a
        // schemaVersion-2-but-unruled config enter Custom with zero rules and silently
        // drop every listed domain onto the OS default.
        if mode == .custom {
            config = config.preparedForCustomMode()
        }

        config.routingMode = mode
        saveConfig()
        log(.info, "Routing mode changed to \(mode.displayName)")
        // With the VPN down the switch below does nothing, so blocks would outlive the mode.
        if !isVPNConnected { Task { await releaseBlocksIfUnwanted() } }
        applyRoutingModeChange()
    }

    /// A mode switch or an import that waits for the gate. The operation holding it (a DNS
    /// refresh, say) may still be installing routes for the old settings, so the rebuild must
    /// run after it, never be dropped. Drained by releaseRouteOperation.
    private var pendingModeApply: SettingsChange?

    private struct SettingsChange {
        let requestedAt: Date
        /// Asked for with the VPN up: applied whatever auto-apply says. With the VPN down it is
        /// the next connect's to apply, which auto-apply decides.
        let withVPN: Bool
    }

    /// Rebuilds the routes for the current mode and lists. When another route operation holds the
    /// gate, waits for it instead of dropping the change. `waiting`: the change that waited.
    private func applyRoutingModeChange(_ waiting: SettingsChange? = nil) {
        let change = waiting ?? SettingsChange(requestedAt: Date(), withVPN: isVPNConnected)
        if isApplyingRoutes || isShuttingDown {
            if isVPNConnected && pendingModeApply == nil && !isShuttingDown {
                log(.info, "The new settings wait for the current route operation to finish")
            }
            pendingModeApply = isShuttingDown ? nil : change
            return
        }
        let waited = pendingModeApply != nil
        pendingModeApply = nil
        if waited {
            // Should the VPN be down now, or drop again: the next connect must apply, however fresh
            // the old settings' routes look, and delete them at once. The operation that held the
            // gate may have committed them since.
            configChangedAt = Date()
            listsSwitchedSinceCommit = true
        }
        // With no VPN the next connect applies; paused, Resume does.
        guard isVPNConnected, !(waited && isPaused), change.withVPN || config.autoApplyOnVPN else { return }
        // The VPN came back while the change waited: nothing is written into a tunnel that has
        // just come up.
        if waited, let upSince = tunnelUpSince, upSince > change.requestedAt {
            pendingModeApply = change
            applyWaitingChangeOnceSettled()
            return
        }
        startRebuild(withVPN: change.withVPN, keepingBlocked: waited)
    }

    /// `withVPN`, `keepingBlocked`: as in `rebuildAllRoutes`.
    private func startRebuild(withVPN: Bool, keepingBlocked: Bool) {
        guard acquireRouteOperation() else { return }
        let mode = config.routingMode
        let clears = routeClears
        Task {
            defer { releaseRouteOperation() }
            // Re-detect VPN gateway when switching to VPN Only
            // (initial detection may be stale if VPN routing wasn't ready yet)
            if mode == .vpnOnly {
                vpnGateway = await detectVPNGateway()
            }
            await rebuildAllRoutes(unlessClearedSince: clears, withVPN: withVPN, keepingBlocked: keepingBlocked)
            if activeRoutes.isEmpty {
                log(.warning, "No routes applied after the settings changed — DNS refresh will retry")
            }
        }
    }

    /// The blocks the settings in use do not want: VPN Only's, and Custom mode's once another mode
    /// is on. In Custom mode its own apply sorts out which of its blocks go.
    private func releaseBlocksOfOldSettings() async {
        if !Self.usesCustomEngine(schemaVersion: config.schemaVersion, routingMode: config.routingMode) {
            await releaseRuleBlocks(reason: "Custom mode is off")
        }
        await releaseBlocksIfUnwanted()
    }

    private var waitingChangeTask: Task<Void, Never>?

    /// Runs the change that still waits (`pendingModeApply`) once the tunnel has settled. The
    /// post-connect apply takes it over when one is scheduled; with auto-apply off none is.
    private func applyWaitingChangeOnceSettled() {
        guard waitingChangeTask == nil else { return }
        log(.info, "The VPN reconnected meanwhile: the new settings are applied once the tunnel has settled")
        waitingChangeTask = Task { [weak self] in
            while let self, let change = self.pendingModeApply, !self.isShuttingDown {
                if !self.isVPNConnected || self.isPaused || !(change.withVPN || self.config.autoApplyOnVPN) {
                    self.applyRoutingModeChange(change)   // no longer its turn: this drops it
                } else if self.reconnectSettleTask == nil, self.tunnelHasSettled(),
                          change.withVPN || !self.heldBackByStrikes, !self.isApplyingRoutes,
                          !self.isLoading, HelperManager.shared.isHelperInstalled {
                    await self.runSettledApply(requireAutoApply: false)
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            self?.waitingChangeTask = nil
        }
    }

    /// Takes every route out and applies the lists again, for a caller that holds the gate. Not
    /// the second half when the user chose Remove All Routes after `clears` was read.
    /// `keepingBlocked`: for a change that waited, the blocks the settings still want stay until the
    /// new routes replace them. `withVPN`: as in `SettingsChange`, should the change have to wait.
    private func rebuildAllRoutes(unlessClearedSince clears: UInt64, withVPN: Bool = true, keepingBlocked: Bool = false) async {
        // The lookups can take most of a minute, so they come before the old routes go.
        let startedAt = Date()
        let lookedUp = oldRoutesMayStayForTheLookups
        rebuildIsRequested = withVPN
        defer { rebuildAnswers = [:] }
        // A newer change that waits for the gate makes this rebuild pointless.
        var superseded: Bool { pendingModeApply.map { $0.requestedAt > startedAt } ?? false }
        if lookedUp {
            var names = namesToRoute()
            while !names.isEmpty, !superseded {
                let answers = await resolveHostsParallel(names, cacheAnswers: config.routingMode != .vpnOnly, stopIf: { superseded }).resolved
                rebuildAnswers.merge(answers) { _, new in new }
                names = namesToRoute().filter { rebuildAnswers[$0] == nil }   // the lists may have changed
            }
            // VPN Only's old catch-alls can keep the VPN's own DNS server out of reach: a name only
            // that one knows is asked again once they are out, before its saved address is used.
            if config.routingMode == .vpnOnly { rebuildAnswers = rebuildAnswers.filter { !$0.value.isEmpty } }
        }
        guard !isShuttingDown else { return }
        guard routeClears == clears else {
            log(.info, "Routes not applied again: Remove All Routes came first")
            return
        }
        let reconnected = tunnelUpSince.map { $0 > startedAt } ?? false
        guard isVPNConnected, !reconnected else {
            configChangedAt = Date()
            listsSwitchedSinceCommit = true
            // The VPN dropped before the old routes went. The next connect applies, or the change
            // that waits below; with auto-apply off there may be neither, so what the old lists put
            // in goes now. VPN Only's blocks stay while the settings want them.
            let asked = superseded ? pendingModeApply?.withVPN == true : rebuildIsRequested
            if !(isVPNConnected && (asked || config.autoApplyOnVPN)) {
                if lookedUp {
                    await releaseUnwantedRuleBlocks()
                    await removeAllRoutes(keepingBlocked: true)
                }
                await releaseBlocksOfOldSettings()
            }
            // Back up, maybe while the routes went: nothing is written until the tunnel has settled.
            if isVPNConnected, !isShuttingDown, routeClears == clears, !superseded {
                pendingModeApply = SettingsChange(requestedAt: startedAt, withVPN: rebuildIsRequested)
            }
            return
        }
        guard !superseded else { return }
        await removeAllRoutes(keepingBlocked: keepingBlocked)
        if keepingBlocked { await releaseBlocksOfOldSettings() }
        guard routeClears == clears else {
            log(.info, "Routes not applied again: Remove All Routes came first")
            return
        }
        await applyAllRoutesInternal(sendNotification: false)
    }

    /// Takes out the Block rules' addresses that the rules in use do not want, and puts none in.
    private func releaseUnwantedRuleBlocks() async {
        guard !ruleBlocks.isEmpty,
              Self.usesCustomEngine(schemaVersion: config.schemaVersion, routingMode: config.routingMode) else { return }
        let pins = appliedPins ?? [:]
        let wanted = RouteCompiler.compileAll(resolvedRules: await resolveRuleDestinations(useCacheOnly: true), routes: config.routes,
                                              localGateway: localGateway ?? "", ifaceGatewayForRoute: { pins[$0.id] }).blocks
        let keep = RouteCompiler.overlapping(ruleBlocks.map(\.destination), with: wanted.map(\.destination))
        await applyRuleBlocks(ruleBlocks.filter { keep.contains($0.destination) }.map { .init(destination: $0.destination, source: $0.source) })
    }

    /// The answers a rebuild looked up before it took the old routes out, for its apply. A name that
    /// did not answer has an empty list, and is not asked again (but in VPN Only it is).
    private var rebuildAnswers: [String: [String]] = [:]
    /// The running rebuild's `withVPN`. A network change that brings other lists takes it away.
    private var rebuildIsRequested = false

    nonisolated private static func lookUp(_ name: String, known: [String: [String]], userDNS: String?, fallbackDNS: [String]) async -> [String]? {
        if let answer = known[name] { return answer }
        return await DNSResolver.resolveIPsParallel(for: name, userDNS: userDNS, fallbackDNS: fallbackDNS)
    }

    /// Whether the old routes do no harm while the new names are looked up. They do when they lead to
    /// a router or tunnel address no longer in use, and VPN Only's catch-alls do in another mode.
    private var oldRoutesMayStayForTheLookups: Bool {
        guard isVPNConnected, !isPaused, let localGateway, !(activeRoutes.isEmpty && ruleBlocks.isEmpty),
              destinationsOnOldRouter.isEmpty, leftoversOnOldRouter.isEmpty else { return false }
        guard config.routingMode == .vpnOnly else { return installedCatchAllDestinations.isEmpty }
        return vpnType != .globalProtect && listedRoutes.allSatisfy { $0.gateway == localGateway || $0.gateway == vpnGateway }
    }

    /// The names an apply of the current lists looks up.
    private func namesToRoute() -> [String] {
        if Self.usesCustomEngine(schemaVersion: config.schemaVersion, routingMode: config.routingMode) {
            return Array(RuleDestinationBuilder.hostsToResolve(rules: config.rules, services: config.services,
                                                               geosite: geositeExpansions(), routes: config.routes))
        }
        if config.routingMode == .vpnOnly {
            return Array(Set(config.inverseDomains.filter { $0.enabled && !$0.isWildcard && !$0.isCIDR }.map(\.domain)))
        }
        return Array(Set(config.domains.filter { $0.enabled && !$0.isWildcard }.map(\.domain)
                         + config.services.filter(\.enabled).flatMap(\.resolvableDomains)))
    }

    // MARK: - Custom Service Management

    /// The service or Bypass list entry a custom service called `name` would share its routes
    /// with, or nil when the name is free. `excluding` is the service being edited. A built-in
    /// service that is off is no clash when the edited service already has `name` (or
    /// `keepsName` says so, for a service put back by Undo): it holds that built-in off.
    func customServiceNameClash(_ name: String, excluding id: String? = nil, keepsName: Bool = false) -> ServiceNameClash? {
        // The name the service is stored under: "app:<uuid>" is saved as "app: <uuid>" (reserved
        // for per-app routes), so the check must see that form or two services share one source.
        let name = AppRouteSource.unreserved(name)
        let ownName = id.flatMap { id in config.services.first { $0.id == id }?.name }
        let keeps = keepsName || ownName.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        } == true
        return ServiceNameClash.find(name, excluding: id, keepsName: keeps, services: config.services, domains: config.domains)
    }

    /// Saves nothing and returns the clash when `name` is taken (see `ServiceNameClash`).
    @discardableResult
    func addCustomService(name: String, domains: [String], ipRanges: [String]) -> ServiceNameClash? {
        let name = AppRouteSource.unreserved(name)
        if let clash = customServiceNameClash(name) {
            log(.warning, "Custom service not added: \(clash.message)")
            return clash
        }
        let id = "custom_\(UUID().uuidString.prefix(8).lowercased())"
        let service = ServiceEntry(id: id, name: name, enabled: true, domains: domains, ipRanges: ipRanges, isCustom: true)
        config.services.append(service)
        saveConfig()
        log(.success, "Added custom service: \(name)")
        routeNewCustomService(service)
        return nil
    }

    /// Puts back a custom service that a delete in Settings took out, domains and all, at its
    /// old place and switch. Its routes go in by the same path as `addCustomService`'s.
    /// Returns false, and changes nothing, while a service with that id is still listed, or
    /// once another service or a Bypass list entry has taken its name (see `ServiceNameClash`).
    @discardableResult
    func restoreCustomService(_ service: ServiceEntry, at index: Int) -> Bool {
        guard service.isCustom, !config.services.contains(where: { $0.id == service.id }) else {
            log(.warning, "Custom service \(service.name) is still listed, nothing to restore")
            return false
        }
        if let clash = customServiceNameClash(service.name, excluding: service.id, keepsName: true) {
            log(.warning, "Custom service \(service.name) not restored: \(clash.message)")
            return false
        }
        config.services.insert(service, at: min(max(index, 0), config.services.count))
        saveConfig()
        log(.success, "Restored custom service: \(service.name)")
        if service.enabled { routeNewCustomService(service) }
        return true
    }

    /// Applies routes immediately if VPN is connected and in bypass mode, for a custom service
    /// just added or restored.
    private func routeNewCustomService(_ service: ServiceEntry) {
        if isVPNConnected && config.routingMode == .bypass && acquireRouteOperation() {
            Task {
                defer { releaseRouteOperation() }
                await applyRoutesForService(service)
                if config.manageHostsFile { await updateHostsFile() }
            }
        }
    }

    /// Saves nothing and returns the clash when another service or a Bypass list entry has
    /// `name` (see `ServiceNameClash`). Keeping the service's own name is not a clash.
    @discardableResult
    func updateCustomService(id: String, name: String, domains: [String], ipRanges: [String]) -> ServiceNameClash? {
        let name = AppRouteSource.unreserved(name)
        guard let index = config.services.firstIndex(where: { $0.id == id && $0.isCustom }) else { return nil }
        if let clash = customServiceNameClash(name, excluding: id) {
            log(.warning, "Custom service not updated: \(clash.message)")
            return clash
        }
        let oldName = config.services[index].name
        let wasEnabled = config.services[index].enabled
        config.services[index] = ServiceEntry(id: id, name: name, enabled: wasEnabled, domains: domains, ipRanges: ipRanges, isCustom: true)
        saveConfig()
        log(.info, "Updated custom service: \(name)")

        // Reconcile live routes: remove old, add new if enabled
        if isVPNConnected && wasEnabled && config.routingMode == .bypass && acquireRouteOperation() {
            Task {
                defer { releaseRouteOperation() }
                await removeRoutesForSource(oldName)
                // Re-tag any retained entries from failed kernel removals to new name,
                // so they don't orphan under the old source and block future cleanup
                if oldName != name {
                    activeRoutes = activeRoutes.map { route in
                        guard route.source == oldName else { return route }
                        return ActiveRoute(destination: route.destination, gateway: route.gateway, source: name, timestamp: route.timestamp)
                    }
                }
                await applyRoutesForService(config.services[index])
                await reapplyRoutesSharing(oldName, excludingService: id)
                if config.manageHostsFile { await updateHostsFile() }
            }
        }
        return nil
    }

    // MARK: - Domains added to a built-in service

    /// A built-in service's shipped domains, then the user's `extras` it does not ship.
    nonisolated static func domains(of builtIn: ServiceEntry, extras: [String]?) -> [String] {
        builtIn.domains + (extras ?? []).filter { !builtIn.domains.contains($0) }
    }

    /// Whether `domain` is one the user added to the built-in service `serviceId`, so the
    /// Services page can offer to remove it. The shipped domains cannot be removed.
    func isAddedToBuiltInService(_ domain: String, serviceId: String) -> Bool {
        guard let shipped = Config.defaultServices.first(where: { $0.id == serviceId }) else { return false }
        return !shipped.domains.contains(domain) && (config.builtInServiceExtras[serviceId] ?? []).contains(domain)
    }

    /// The domains the user added to the built-in service `serviceId`, in the order added.
    func domainsAddedToBuiltInService(_ serviceId: String) -> [String] {
        (config.builtInServiceExtras[serviceId] ?? []).filter { isAddedToBuiltInService($0, serviceId: serviceId) }
    }

    /// Adds `domain` to the built-in service `serviceId` and keeps it in
    /// `builtInServiceExtras`, so the next launch puts it back. False when the service is not
    /// a built-in one or already has the domain.
    @discardableResult
    func addDomainToBuiltInService(_ domain: String, serviceId: String) -> Bool {
        guard Config.defaultServices.contains(where: { $0.id == serviceId }),
              let index = config.services.firstIndex(where: { $0.id == serviceId && !$0.isCustom }),
              !config.services[index].domains.contains(domain) else { return false }
        config.builtInServiceExtras[serviceId, default: []].append(domain)
        config.services[index].domains.append(domain)
        saveConfig()
        log(.success, "Added \(domain) to \(config.services[index].name)")
        rerouteChangedService(config.services[index])
        return true
    }

    /// Takes back a domain the user added to the built-in service `serviceId`. The shipped
    /// domains stay. False when `domain` is not one the user added.
    @discardableResult
    func removeDomainFromBuiltInService(_ domain: String, serviceId: String) -> Bool {
        guard isAddedToBuiltInService(domain, serviceId: serviceId),
              let index = config.services.firstIndex(where: { $0.id == serviceId && !$0.isCustom }) else { return false }
        config.builtInServiceExtras[serviceId]?.removeAll { $0 == domain }
        if config.builtInServiceExtras[serviceId]?.isEmpty == true { config.builtInServiceExtras[serviceId] = nil }
        config.services[index].domains.removeAll { $0 == domain }
        saveConfig()
        log(.info, "Removed \(domain) from \(config.services[index].name)")
        rerouteChangedService(config.services[index])
        return true
    }

    /// Brings the live routes in line with a switched-on service whose domains changed: in
    /// Bypass mode its routes go and come back from the new list, as `updateCustomService`
    /// does; in Custom mode the rules are applied again. A wildcard follows through
    /// `saveConfig`, which syncs the helper's list.
    private func rerouteChangedService(_ service: ServiceEntry) {
        guard isVPNConnected, service.enabled else { return }
        if Self.usesCustomEngine(schemaVersion: config.schemaVersion, routingMode: config.routingMode) {
            startConfigFollowUp(reconcileListeners: false, reapplyRoutes: true)
            return
        }
        guard bypassListIsLive, acquireRouteOperation() else { return }
        Task {
            defer { releaseRouteOperation() }
            await removeRoutesForSource(service.name)
            await applyRoutesForService(service)
            await reapplyRoutesSharing(service.name, excludingService: service.id)
            if config.manageHostsFile { await updateHostsFile() }
        }
    }

    func removeCustomService(_ serviceId: String) {
        guard let index = config.services.firstIndex(where: { $0.id == serviceId && $0.isCustom }) else { return }
        let name = config.services[index].name
        let serviceDomains = config.services[index].domains
        guard acquireRouteOperation() else {
            // Config still updated even if routes can't be removed right now
            config.services.remove(at: index)
            saveConfig()
            log(.info, "Removed custom service: \(name) (route cleanup deferred)")
            return
        }
        Task {
            defer { releaseRouteOperation() }
            // Services route only in Bypass (a mode switch takes every route out). In VPN Only
            // or Custom the routes under this name belong to a VPN Only entry, the catch-all or
            // a rule of that name, so leave them in.
            if bypassListIsLive {
                await removeRoutesForSource(name)
            }
            // If routes were retained (kernel removal failed), save the domain list
            // so updateHostsFile can reconstruct hosts entries for this orphaned source
            if activeRoutes.contains(where: { $0.source == name }) {
                orphanedServiceDomains[name] = serviceDomains
            }
            config.services.remove(at: index)
            saveConfig()
            await reapplyRoutesSharing(name, excludingService: serviceId)
            if config.manageHostsFile { await updateHostsFile() }
            log(.info, "Removed custom service: \(name)")
        }
    }

    /// The other services and Bypass entries whose routes are tracked under `source`, switched
    /// on and live. Names are unique now, but a config.json from before can still hold a custom
    /// service named exactly like a built-in service or a listed domain.
    func routeSourceSharers(_ source: String, excludingService id: String) -> (services: [ServiceEntry], domains: [DomainEntry]) {
        guard bypassListIsLive else { return ([], []) }
        return (config.services.filter { $0.id != id && $0.enabled && $0.name == source },
                config.domains.filter { $0.enabled && $0.domain == source })
    }

    /// `removeRoutesForSource` takes out every route under a source. When a custom service is
    /// renamed or deleted, that also takes out the routes of anything else with its old name
    /// (see `routeSourceSharers`); this puts those back. Runs inside the caller's route
    /// operation.
    private func reapplyRoutesSharing(_ source: String, excludingService id: String) async {
        guard isVPNConnected else { return }
        let sharers = routeSourceSharers(source, excludingService: id)
        guard !sharers.services.isEmpty || !sharers.domains.isEmpty else { return }
        guard let gateway = localGateway else {
            log(.warning, "Routes of \(source) not put back: no local gateway detected. Try Refresh Routes.")
            return
        }
        log(.info, "Putting back the routes of \(source), which shared its name with the custom service just changed")
        for service in sharers.services {
            await applyRoutesForService(service, gateway: gateway)
        }
        for entry in sharers.domains {
            let epoch = routeEpoch
            guard let routes = await applyRoutesForDomain(entry.domain, gateway: gateway, source: entry.domain) else { continue }
            guard routeEpoch == epoch else {
                await unstrandRoutes(attempted: Set(routes.map { $0.destination }), addFailed: [])
                return
            }
            activeRoutes.append(contentsOf: routes)
        }
    }

    /// The custom service that keeps the built-in service `service` off by having its name
    /// (see `ServiceNameClash.customServiceHolding`), or nil when it can be turned on.
    func customServiceHolding(nameOf service: ServiceEntry) -> ServiceEntry? {
        ServiceNameClash.customServiceHolding(nameOf: service, in: config.services)
    }

    func toggleService(_ serviceId: String) {
        guard let index = config.services.firstIndex(where: { $0.id == serviceId }) else { return }
        if !config.services[index].enabled, let custom = customServiceHolding(nameOf: config.services[index]) {
            log(.warning, "\(config.services[index].name) not turned on: \(ServiceNameClash.builtInOffMessage(custom: custom.name))")
            return
        }
        config.services[index].enabled.toggle()
        saveConfig()
        
        let service = config.services[index]
        log(.info, "\(service.name) \(service.enabled ? "enabled" : "disabled")")
        
        // Incremental route apply/remove
        if isVPNConnected && bypassListIsLive && acquireRouteOperation() {
            Task {
                defer { releaseRouteOperation() }
                if service.enabled {
                    guard let gateway = await ensureGateway() else {
                        log(.error, "Cannot route \(service.name): no local gateway detected")
                        return
                    }
                    await applyRoutesForService(service, gateway: gateway)
                } else {
                    await removeRoutesForSource(service.name)
                }
                if config.manageHostsFile { await updateHostsFile() }
            }
        }
    }
    
    /// Apply routes for a single service (incremental add) - parallel DNS + batch routes
    private func applyRoutesForService(_ service: ServiceEntry, gateway: String) async {
        await applyRoutesForServices([service], gateway: gateway)
    }

    /// Apply routes for several services at once (incremental add): every name is looked up
    /// once, in parallel, and every new kernel route goes in ONE batch, so switching on ten
    /// services from the catalogue writes the routing table once instead of ten times while
    /// a VPN is up. Each service still owns its own addresses (`ActiveRoute.source`).
    private func applyRoutesForServices(_ services: [ServiceEntry], gateway: String) async {
        // Paused: a service turned on is saved, and Resume applies it.
        guard !services.isEmpty, !isPaused else { return }
        let epoch = routeEpoch
        var newRoutes: [ActiveRoute] = []
        var routesToAdd: [(destination: String, gateway: String, isNetwork: Bool)] = []

        // Track existing destinations (for kernel-add dedup) and existing ownership (for source dedup)
        let existingDestinations = Set(activeRoutes.map { $0.destination })
        var ownership = Set(activeRoutes.map { "\($0.source)|\($0.destination)" })
        var kernelAddedDests: Set<String> = []

        // Capture DNS settings for parallel resolution
        let userDNS = detectedDNSServer
        let fallbackDNS = config.fallbackDNS

        // Resolve every name of every service in parallel, each name once
        var names: [String] = []
        for name in services.flatMap(\.resolvableDomains) where !names.contains(name) { names.append(name) }
        let resolved = await withTaskGroup(of: (String, [String]?).self) { group in
            for domain in names {
                group.addTask {
                    let ips = await DNSResolver.resolveIPsParallel(for: domain, userDNS: userDNS, fallbackDNS: fallbackDNS)
                    return (domain, ips)
                }
            }

            var results: [String: [String]] = [:]
            for await (domain, ips) in group {
                if let ips { results[domain] = ips }
            }
            return results
        }

        // Cache all IPs (disk) and first IP (memory) for hosts file and startup
        for (domain, ips) in resolved {
            dnsDiskCache[domain] = ips
            if let firstIP = ips.first {
                dnsCache[domain] = firstIP
            }
        }

        /// The new routes of each service, by name, for its log line.
        var addedFor: [String: Int] = [:]
        func take(_ destination: String, isNetwork: Bool, for service: ServiceEntry) {
            // Only add kernel route if destination is new (not already in kernel)
            if !existingDestinations.contains(destination) && !kernelAddedDests.contains(destination) {
                kernelAddedDests.insert(destination)
                routesToAdd.append((destination: destination, gateway: gateway, isNetwork: isNetwork))
            }
            // Always record ownership entry if this service doesn't already own this destination
            let ownershipKey = "\(service.name)|\(destination)"
            if !ownership.contains(ownershipKey) {
                ownership.insert(ownershipKey)
                newRoutes.append(ActiveRoute(destination: destination, gateway: gateway, source: service.name, timestamp: Date()))
            }
        }

        for service in services {
            for domain in service.resolvableDomains {
                for ip in resolved[domain] ?? [] { take(ip, isNetwork: false, for: service) }
            }
            noteLookups(for: service.name,
                        unresolved: Set(service.resolvableDomains.filter { resolved[$0]?.isEmpty ?? true }))
            // Add IP ranges (no DNS needed)
            for range in service.ipRanges { take(range, isNetwork: true, for: service) }
        }

        // Persist DNS cache so cache-based startup can use these IPs
        if !resolved.isEmpty { saveDNSCache() }

        let label = services.count == 1 ? services[0].name : "\(services.count) services"

        // Apply new kernel routes in single batch, exclude failed destinations from ownership
        var failedDests: Set<String> = []
        if !routesToAdd.isEmpty && (HelperManager.shared.isHelperInstalled || addRoutesBatchOverrideForTests != nil) {
            let result = await addRoutesBatchTracked(routes: routesToAdd)
            failedDests = Set(result.failedDestinations)
            if result.failureCount > 0 {
                log(.warning, "Batch route add for \(label): \(result.successCount) succeeded, \(result.failureCount) failed")
            }
        }

        // Only record ownership for destinations confirmed in kernel
        let confirmedRoutes = newRoutes.filter { route in
            // If it was a new kernel route that failed, exclude it
            if failedDests.contains(route.destination) && !existingDestinations.contains(route.destination) {
                return false
            }
            return true
        }

        // Preemption check before committing
        guard routeEpoch == epoch else {
            log(.info, "Service apply aborted for \(label): routes were cleared during operation")
            await unstrandRoutes(attempted: Set(routesToAdd.map { $0.destination }), addFailed: failedDests)
            return
        }

        await MainActor.run {
            activeRoutes.append(contentsOf: confirmedRoutes)
            // Committed: tracked in activeRoutes now, no longer pending. A stale marker would
            // read as an add still in flight, which keeps a per-app route from going (design R9).
            pendingKernelAdds.subtract(routesToAdd.map(\.destination))
        }

        for route in confirmedRoutes { addedFor[route.source, default: 0] += 1 }
        for service in services {
            guard let count = addedFor[service.name] else { continue }
            addedFor[service.name] = nil
            let kernel = Set(confirmedRoutes.filter { $0.source == service.name }.map(\.destination))
                .intersection(kernelAddedDests).subtracting(failedDests).count
            log(.success, "Added \(count) route entries for \(service.name) (\(kernel) kernel routes)")
        }
    }
    
    /// Bulk enable/disable all services with loading state (incremental). Returns the ids it
    /// switched, so Settings can switch exactly those back.
    @discardableResult
    func setAllServicesEnabled(_ enabled: Bool) -> [String] {
        setServicesEnabled(Set(config.services.map(\.id)), enabled)
    }

    /// Switches the services in `ids` on or off (incremental), the way `setAllServicesEnabled`
    /// does for all of them. Returns the ids it switched.
    @discardableResult
    func setServicesEnabled(_ ids: Set<String>, _ enabled: Bool) -> [String] {
        // A built-in service whose name a custom service has stays off (see toggleService).
        let held = enabled ? Set(config.services.filter { customServiceHolding(nameOf: $0) != nil }.map(\.id)) : []
        let ids = ids.subtracting(held)

        // Get services that need to change
        let servicesToChange = config.services.filter { ids.contains($0.id) && $0.enabled != enabled }
        let changed = servicesToChange.map(\.id)

        // Update config
        for i in config.services.indices where ids.contains(config.services[i].id) {
            config.services[i].enabled = enabled
        }
        saveConfig()

        log(.info, ids.count == config.services.count
            ? (enabled ? "Enabled all services" : "Disabled all services")
            : "\(enabled ? "Enabled" : "Disabled") \(changed.count) service(s)")

        guard isVPNConnected, acquireRouteOperation() else { return changed }
        Task {
            defer { releaseRouteOperation() }
            let epoch = routeEpoch
            let gateway: String? = enabled ? await ensureGateway() : nil
            if enabled && gateway == nil {
                log(.error, "Cannot enable services: no local gateway detected")
                return
            }
            if enabled, let gw = gateway {
                // One lookup pass and one batch of route writes for all of them.
                await applyRoutesForServices(servicesToChange, gateway: gw)
            } else if !enabled {
                for service in servicesToChange {
                    guard routeEpoch == epoch else { return }
                    await removeRoutesForSource(service.name)
                }
            }
            if config.manageHostsFile { await updateHostsFile() }
        }
        return changed
    }
    
    // MARK: - Route Verification
    
    /// Path-checks a sample of the routed single addresses (`RouteCheck.plan`) and logs one line
    /// per result, so the card's "Show all results in Logs" has them all. Each address must leave
    /// the way its route sends it and answer on port 443; the run's control, an address the app
    /// does not route, must leave the other way, or every result reads "check broken".
    func verifyRoutes() async {
        log(.info, "Verifying routes...")
        // Every result line is logged after this, so the card can tell when the log lost them.
        let logsFrom = Date()
        clearRouteCheck()
        let generation = routeCheckGeneration

        // A Custom service rule records its routes under the service id; show the name.
        let serviceNames = Dictionary(config.services.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        // A per-app route shows the app's name, not its `app:<uuid>` source.
        let plan = RouteCheck.plan(
            routes: activeRoutes.map {
                .init(destination: $0.destination,
                      source: serviceNames[$0.source] ?? PerAppSwitch.shared.displayName(forSource: $0.source) ?? $0.source)
            },
            vpnOnly: config.routingMode == .vpnOnly,
            isSingleAddress: { self.isValidIP($0) })
        guard plan.routeCount > 0 else { return }
        isCheckingRoutes = true
        // A check dropped by a newer one must not turn the newer one's spinner off.
        defer { if generation == routeCheckGeneration { isCheckingRoutes = false } }

        let vpn = isVPNConnected ? vpnInterface : nil
        let local = localGateway
        let gateways = Dictionary(activeRoutes.map { ($0.destination, $0.gateway) }, uniquingKeysWith: { first, _ in first })
        let control = await runPathControl(vpnInterface: vpn)
        let probes = await probeAll(plan.destinations)

        var results: [RouteVerificationResult] = []
        // Sent only once the run is known to be current, so a dropped run alerts nobody.
        var alerts: [(route: String, reason: String)] = []
        for probe in probes {
            let destination = probe.address
            let expected = gateways[destination].flatMap {
                PathCheck.way(forGateway: $0, localGateway: local, vpnInterface: vpn)
            }
            let result = PathCheck.verificationResult(probe, expected: expected, control: control)
            results.append(result)
            let source = plan.sources[destination].map { " (\($0))" } ?? ""
            if result.isReachable {
                let time = result.latency.map { " in \(Int($0.rounded())) ms" } ?? ""
                log(.info, "Route check: \(destination)\(source) left through \(probe.interface ?? "?"), answered\(time)")
            } else {
                log(.warning, "Route check: \(destination)\(source) \(Self.pathLogReason(probe, expected: expected, control: control))")
                if case .broken = control { continue }
                alerts.append((route: destination, reason: result.error ?? "Unreachable"))
            }
        }
        guard generation == routeCheckGeneration else {
            log(.info, "Route check: result dropped, routes were removed or another check started while it ran")
            return
        }
        for alert in alerts {
            NotificationManager.shared.notifyRouteVerificationFailed(route: alert.route, reason: alert.reason)
        }
        if case .broken(let interface) = control, !results.isEmpty {
            // One notification for the run, not one per address.
            NotificationManager.shared.notifyRouteVerificationFailed(route: String(localized: "Route check"),
                                                                     reason: SiteRoute.checkSentence(.checkBroken, interface: interface, expected: nil) ?? "")
        }
        let broken: Bool
        if case .broken = control { broken = !results.isEmpty } else { broken = false }
        lastRouteCheck = RouteCheck.Run(plan: plan, results: results, logsFrom: logsFrom, at: Date(),
                                        controlBroken: broken)

        let checked = results.count
        let failedCount = results.filter { !$0.isReachable }.count
        let scope = "checked \(checked) of \(plan.routeCount) routes\(plan.singleAddresses < plan.routeCount ? ", single addresses only" : "")"
        if checked == 0 {
            log(.info, "Route check: nothing to check, all \(plan.routeCount) routes are address ranges, which the path check cannot test")
        } else if case .broken = control {
            log(.warning, "Route check: check broken, the control left the same way as the routed addresses (\(scope))")
        } else if failedCount > 0 {
            log(.warning, "Route check: \(failedCount) of \(checked) failed (\(scope))")
        } else {
            log(.success, "Route check: all \(checked) left the right way and answered (\(scope))")
        }
    }

    /// The control for a path check: one address no route of the app covers, which must leave
    /// the way unrouted addresses take in this mode. Logged either way.
    func runPathControl(vpnInterface vpn: String?) async -> PathCheck.Control {
        guard let unrouted = SiteRoute.unroutedWay(config: config, vpnInterface: vpn) else {
            log(.info, "Route check: no control, \(vpn == nil ? "the VPN is not connected, so there is one way out" : "the default route does not use the routing table")")
            return .notRun
        }
        let routed = activeRoutes.filter { $0.source != ClassicRouteCompiler.catchAllSource }.map(\.destination)
        guard let address = PathCheck.controlAddress(routed: routed) else {
            log(.info, "Route check: no control, every control address is routed")
            return .notRun
        }
        let probe = await pathProbe(address, waitForAnswer: false)
        let control = PathCheck.control(probe, unrouted: unrouted)
        switch control {
        case .passed:
            log(.info, "Route check: control \(address) left through \(probe.interface ?? "?"), the way unrouted addresses take")
        case .broken(let interface):
            log(.warning, "Route check: control \(address) left through \(interface ?? "no interface"), expected \(unrouted.code): check broken")
        case .splitTunnel(let interface):
            log(.info, "Route check: control \(address) left through \(interface), not \(unrouted.code): the VPN carries only some networks, so an address with no app route and outside the VPN's networks leaves through \(interface) anyway")
        case .notRun:
            break
        }
        return control
    }

    /// Tests answer path probes here instead of opening connections.
    var pathProbeOverrideForTests: ((_ address: String, _ waitForAnswer: Bool) async -> PathCheck.Probe)?

    func pathProbe(_ address: String, waitForAnswer: Bool = true) async -> PathCheck.Probe {
        if let override = pathProbeOverrideForTests { return await override(address, waitForAnswer) }
        return await PathCheck.probeAsync(address, waitForAnswer: waitForAnswer)
    }

    /// Probes every address at once, in their order.
    func probeAll(_ addresses: [String]) async -> [PathCheck.Probe] {
        if pathProbeOverrideForTests != nil {
            var out: [PathCheck.Probe] = []
            for address in addresses { out.append(await pathProbe(address)) }
            return out
        }
        return await withTaskGroup(of: (Int, PathCheck.Probe).self) { group in
            for (index, address) in addresses.enumerated() {
                group.addTask { (index, await PathCheck.probeAsync(address)) }
            }
            var out: [(Int, PathCheck.Probe)] = []
            for await item in group { out.append(item) }
            return out.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    /// The log's English reason for a failed path check.
    nonisolated static func pathLogReason(_ probe: PathCheck.Probe, expected: PathCheck.Way?,
                                          control: PathCheck.Control) -> String {
        let via = probe.interface ?? "no interface"
        if case .broken = control { return "left through \(via), check broken" }
        if let expected, let interface = probe.interface, !PathCheck.matches(interface, expected) {
            return "left through \(via), expected \(expected.code)"
        }
        if probe.interface == nil { return "the routing table named no interface" }
        return "left through \(via), \(probe.answer == .failed ? "the connection could not start" : "nothing answered on port 443")"
    }
    
    /// Adds the rewritten `names` to the list Status shows and saves it, so it outlives a
    /// relaunch until dismissed. Returns the changes that were not listed yet.
    @discardableResult
    func recordConvertedEntries(_ names: [String]) -> [ConvertedEntry] {
        let new = names.compactMap(ConvertedEntry.of(legacy:))
            .filter { change in !convertedEntries.contains { $0.from == change.from } }
        guard !new.isEmpty else { return [] }
        convertedEntries = ConvertedEntry.merging(convertedEntries, new)
        do {
            try JSONEncoder().encode(convertedEntries).write(to: convertedEntriesURL, options: .atomic)
            // Owner-only, like config.json: it names the user's entries.
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: convertedEntriesURL.path)
        } catch {
            log(.warning, "Could not save the list of updated entries: \(error.localizedDescription)")
        }
        return new
    }

    /// The user read the note: it goes, and does not come back on the next launch.
    func dismissConvertedEntries() {
        convertedEntries = []
        guard FileManager.default.fileExists(atPath: convertedEntriesURL.path) else { return }
        do {
            try FileManager.default.removeItem(at: convertedEntriesURL)
        } catch {
            log(.warning, "Could not remove the list of updated entries, so the note may come back on the next launch: \(error.localizedDescription)")
        }
    }

    private func loadConvertedEntries() {
        convertedEntries = []
        guard FileManager.default.fileExists(atPath: convertedEntriesURL.path) else { return }
        do {
            convertedEntries = try JSONDecoder().decode([ConvertedEntry].self, from: Data(contentsOf: convertedEntriesURL))
        } catch {
            log(.warning, "Could not read the list of updated entries: \(error.localizedDescription)")
        }
    }

    /// Drops the card, and the result of any check still running.
    func clearRouteCheck() {
        routeCheckGeneration += 1
        lastRouteCheck = nil
        isCheckingRoutes = false
    }

    // MARK: - Private Methods
    
    /// One sweep per launch: has the orphan sweep already run this session?
    private var didStartupSweep = false

    /// Which table entries are OUR orphans: tagged RTF_PROTO1 (only this app sets it) yet not
    /// wanted by the current session. Pure so it can be unit-tested against synthetic tables.
    ///
    /// Interface-scoped entries are never orphans here. The only one of ours is per-app
    /// routing's scoped default (R12), which the helper owns and removes by its interface index
    /// (`ScopedDefaultKeeper`); swept by destination it would reach the helper as "0.0.0.0", an
    /// UNSCOPED delete that names the system's own default route.
    nonisolated static func orphanedDestinations(
        table: [RouteKernel.KernelRoute], desired: Set<String>
    ) -> [String] {
        table.filter { $0.isOurs && !$0.isScoped }.map(\.destinationString).filter { !desired.contains($0) }
    }

    /// The MIRROR of `orphanedDestinations`: destinations this session still wants that are no
    /// longer in the kernel table. macOS drops an interface's routes when the effective physical
    /// path changes, and nothing the app already watches survives that (issue #94): with Wi-Fi and
    /// Ethernet both up on one subnet, switching primary keeps `NWPath.status` `.satisfied`, keeps
    /// the same gateway, and keeps both interfaces in `availableInterfaces`, so the VPN interface,
    /// the Tailscale profile and the gateway all compare equal and `RerouteDecider` correctly says
    /// there is nothing to do. `shouldSkipReapply` then compares the desired set against the app's
    /// OWN bookkeeping, which still claims the routes are installed.
    ///
    /// The kernel is the only witness that disagrees, so ask it. RTF_PROTO1 marks ours, exactly as
    /// the startup sweep relies on, which makes this the same question asked the other way round.
    /// Presence is tested by destination alone, deliberately NOT by the RTF_PROTO1 tag the
    /// startup sweep uses, and not by gateway. Two reasons, both about not making things worse:
    ///
    /// - The helper skips the write when a correct route already exists, which leaves that
    ///   destination UNTAGGED while the app still lists it as active. Requiring the tag would
    ///   then report it missing on every pass, restore it as a no-op, and repeat every 30s
    ///   forever.
    /// - A destination that has any route at all is not the failure being fixed here. This
    ///   restores routes that VANISHED; a route present but pointing at the wrong next hop is
    ///   the reroute path's job, and duplicating that here would have the two fighting.
    nonisolated static func missingDestinations(
        table: [RouteKernel.KernelRoute], desired: Set<String>
    ) -> [String] {
        let present = Set(table.map(\.destinationString))
        return desired.subtracting(present).sorted()
    }

    /// Re-install routes the kernel dropped underneath us, e.g. after the primary physical
    /// interface changed. Runs on every status refresh (the 30s timer and each network change),
    /// so recovery does not depend on correctly classifying WHY they went missing.
    ///
    /// Cheap when there is nothing to do: `currentTable()` is one silent NET_RT_DUMP — it forks
    /// nothing and broadcasts nothing to routing-socket listeners, which is what makes it safe to
    /// run on a timer next to a VPN client that reads its own gateway route. Zero missing routes
    /// means zero writes.
    ///
    /// False when it could not look or act now (Remove All running, no helper, the table
    /// unreadable, the route gate busy) or a restored add failed: `checkJoinedOwners` keeps its
    /// watch then. True
    /// otherwise, including when nothing is missing or the state makes a restore moot.
    @discardableResult
    func reconcileMissingRoutes() async -> Bool {
        // Before every check and reading below: this one waits, and a teardown can run meanwhile.
        let unusedPorts = await portsNoLongerInUse()
        // Remove All running: not now (a restore would put back what it deletes); the late-owner
        // watch retries when it ends.
        guard removingAll == 0 else { return false }
        guard !isShuttingDown, !isPaused, !activeRoutes.isEmpty else { return true }
        guard HelperManager.shared.isHelperInstalled || addRoutesBatchOverrideForTests != nil else { return false }
        guard let table = (reconcileTableForTests ?? RouteKernel.currentTable)() else { return false }

        // Not through a router of another network: those move or go (`routerChangeIsConfirmed`).
        let onOldRouter = destinationsOnOldRouter.union(leftoversOnOldRouter)
        let gatewayFor = Self.restorableGateways(activeRoutes.filter {
            !onOldRouter.contains($0.destination) && !unsureGateways.contains($0.gateway)
        })
        let gone = Self.missingDestinations(table: table, desired: Set(gatewayFor.keys))
        let stuck = routesToRouter(in: table)
            .filter { unusedPorts.contains($0.interfaceIndex) && gatewayFor[$0.destinationString] == localGateway }
            .map(\.destinationString).sorted()
        let missing = gone + stuck
        guard !missing.isEmpty else { return true }

        // Take the gate only once there is real work, so a no-op reconcile never blocks an apply.
        guard acquireRouteOperation() else { return false }
        defer { releaseRouteOperation() }
        // removeAllRoutes() does NOT take that gate — it bumps routeEpoch instead, so a teardown
        // can complete while the batch below is in flight. Captured before the await, checked
        // after, exactly as every other apply path does: without it a quit could clear
        // activeRoutes and this add would then re-install routes the app no longer has any record
        // of, which is the strand class of #61 and #67.
        let epoch = routeEpoch

        // Restoring is an apply path like any other, so it takes the same refusal: in VPN Only
        // under GlobalProtect the desired set IS the catch-alls, and putting those back would
        // route every packet around the tunnel and tear GP down. The guard also sweeps any
        // catch-alls already stranded, so reaching it is useful rather than merely defensive.
        if refuseVPNOnlyUnderGlobalProtect() { return true }

        let lastBurst = lastKernelBurstAt, tunnelWasUp = isVPNConnected
        // With no tunnel up, it cannot be what knocks the next one down.
        defer { if !tunnelWasUp { lastKernelBurstAt = lastBurst } }
        if !gone.isEmpty { log(.warning, "\(gone.count) route(s) vanished from the routing table — restoring") }
        if !stuck.isEmpty {
            // The helper compares gateways, which are the same, so it would leave them as they are.
            log(.warning, "\(stuck.count) route(s) leave through a network port that is no longer in use — writing them again")
            let removal = await removeRoutesBatchVia(stuck)
            if removal.failedDestinations.isEmpty, removal.error == nil { rewrittenPorts = unusedPorts }
            guard routeEpoch == epoch else { return true }
        }
        let batch = missing.compactMap { destination -> (destination: String, gateway: String, isNetwork: Bool)? in
            guard let gateway = gatewayFor[destination] else { return nil }
            return (destination: destination, gateway: gateway, isNetwork: destination.contains("/"))
        }
        let result = await addRoutesBatchTracked(routes: batch)

        // Epoch check and bookkeeping are atomic on @MainActor — no await between them.
        guard routeEpoch == epoch else {
            log(.warning, "Route restore aborted: routes were cleared during the operation")
            await unstrandRoutes(attempted: Set(batch.map(\.destination)),
                                 addFailed: Set(result.failedDestinations))
            return true
        }
        // These destinations were already in activeRoutes — restoring them only had to put them
        // back in the kernel, so all that is left is to clear them from the pending set.
        // addRoutesBatchTracked already removed the failures.
        pendingKernelAdds.subtract(batch.map(\.destination))

        if result.failureCount > 0 {
            log(.error, "Restored \(result.successCount) of \(batch.count) vanished route(s); \(result.failureCount) failed")
            // Not settled: a late owner's watch stays, and the gate's next release tries again.
            return false
        }
        log(.success, "Restored \(result.successCount) vanished route(s)")
        return true
    }

    /// Our routes to the current router, whatever interface they are bound to.
    private func routesToRouter(in table: [RouteKernel.KernelRoute]) -> [RouteKernel.KernelRoute] {
        guard let localGateway else { return [] }
        return table.filter {
            $0.isOurs && !$0.isScoped && !$0.isOurBlock && $0.interfaceIndex != 0
                && $0.gatewayAddress.map(RouteKernel.dotted) == localGateway
        }
    }

    /// The interfaces with no network any more that routes of ours to the current router are bound
    /// to, while the router is reached through another one: the new network's router has the same
    /// address as the old one's, so nothing else sees a change. Not while the tunnel settles, and
    /// once for each: were the kernel to bind them there again, writing them again would not help.
    private func portsNoLongerInUse() async -> Set<UInt16> {
        guard let localGateway, !isPaused, !activeRoutes.isEmpty, reconnectSettleTask == nil, tunnelHasSettled(),
              let table = (reconcileTableForTests ?? RouteKernel.currentTable)() else { return [] }
        let isLive = interfaceIsLiveOverrideForTests ?? InterfaceLink.isLive
        let dead = Set(routesToRouter(in: table).map(\.interfaceIndex)).filter { !isLive($0) }
        rewrittenPorts.formIntersection(dead)
        guard !dead.subtracting(rewrittenPorts).isEmpty else { return [] }
        let current: UInt16?
        if let override = routerInterfaceOverrideForTests { current = await override() }
        else {
            current = await routeLookupAsync(localGateway)?.interfaceIndex
            // A VPN that takes the local network too: not the port the router is on.
            if let current, InterfaceLink.name(current).map(isVPNInterface) ?? true { return [] }
        }
        guard let current, !dead.contains(current), isLive(current), self.localGateway == localGateway else { return [] }
        return dead
    }

    /// What `reconcileMissingRoutes` may put back, destination -> gateway. Deduplicated first:
    /// activeRoutes can hold several entries for one destination when more than one domain
    /// resolves to the same address. A per-app route is never put back here: a vanished one means
    /// the network changed, the Routes engine forgets it and learns it again through the guarded
    /// add, so every per-app write stays on that path.
    nonisolated static func restorableGateways(_ routes: [ActiveRoute]) -> [String: String] {
        var gatewayFor: [String: String] = [:]
        for r in routes where gatewayFor[r.destination] == nil && !AppRouteSource.isAppRoute(r.source) {
            gatewayFor[r.destination] = r.gateway
        }
        return gatewayFor
    }

    /// Startup crash/unclean-quit recovery — the permanent fix for the issue #67 class.
    ///
    /// Every route this app installs is tagged RTF_PROTO1 in the kernel, so a plain silent
    /// table dump identifies ours with no journal and no prior state ("no other state needs to
    /// be instantiated before this runs" — the property that makes this recovery reliable).
    /// Anything tagged but not wanted by THIS session — including VPN Only catch-alls stranded
    /// by a kill — is removed before the first apply. Wanted routes are left in place: the
    /// snapshot-reconciling batch add makes them zero-event no-ops.
    func startupSweepIfNeeded(desired: [String]) async {
        guard !didStartupSweep else { return }
        didStartupSweep = true
        guard let table = (startupSweepTableForTests ?? RouteKernel.currentTable)() else { return }
        // A per-app route in the ledger is the Routes engine's to remove, through the guarded
        // delete at its launch cleanup, whether Routes is still on or not.
        // A route another program changed in place (`relinquished`) is that program's: kept too.
        let orphans = Self.orphanedDestinations(table: table, desired: Set(desired).union(appRoutes.sweepKeeps(table: table)))
        guard !orphans.isEmpty else { return }
        log(.warning, "Startup sweep: removing \(orphans.count) route(s) left by a previous run")
        _ = await removeRoutesBatchVia(orphans)
    }

    /// The startup sweep at an apply's start (once per launch, on every apply path): keeps what
    /// this apply wants (`wanted`), the addresses in both learned-route ledgers (wildcards, and
    /// the Routes method's, which its launch cleanup adopts or removes through the guarded
    /// delete), and anything already tracked or in flight. Only a tagged route none of these
    /// name is a leftover. Without a ledger row (a crash before its delayed save), a learned
    /// route is one: nothing would remove it otherwise.
    func startupSweepBeforeApply(wanted: [String]) async {
        guard !didStartupSweep else { return }
        let tracked = (activeRoutes + ruleBlocks + blockedRoutes).map(\.destination)
            + Array(pendingKernelAdds) + Array(pendingAppKernelAdds.keys)
        await startupSweepIfNeeded(desired: wanted + tracked + wildcards.ledgerDestinations(config: config)
                                   + appRoutes.ledgerDestinations(config: config))
    }

    /// The only sanctioned way to batch-add routes to the kernel. Records destinations as
    /// pending BEFORE the write (so teardown can always find them) and refuses outright once
    /// shutdown has begun (so nothing lands mid-teardown).
    func addRoutesBatchTracked(
        routes: [(destination: String, gateway: String, isNetwork: Bool)]
    ) async -> (successCount: Int, failureCount: Int, failedDestinations: [String], error: String?) {
        guard !isShuttingDown else {
            log(.warning, "Refusing batch add of \(routes.count) route(s): shutdown in progress")
            return (0, routes.count, routes.map { $0.destination }, "shutdown in progress")
        }
        // Paused: nothing installs a route, whichever path asks (see Pause.swift).
        guard !isPaused else {
            log(.info, "Refusing batch add of \(routes.count) route(s): paused")
            return (0, routes.count, routes.map { $0.destination }, "paused")
        }
        // Never touch the route to the VPN's own gateway. Its client keeps the tunnel alive by
        // reaching that address via the PHYSICAL interface; vendor documentation describes
        // connect-then-flap-within-a-minute when that stops being true.
        var routes = routes
        // Refused gateway destinations count as failed, so callers never record them as owned.
        var protectedDests: [String] = []
        for gw in protectedVPNGateways {
            let protected = routes.filter { $0.destination == gw || $0.destination == gw + "/32" }
            if !protected.isEmpty {
                log(.warning, "Refusing \(protected.count) route(s) targeting the VPN gateway \(gw) — protected")
                routes.removeAll { $0.destination == gw || $0.destination == gw + "/32" }
                protectedDests += protected.map { $0.destination }
                if routes.isEmpty { return (0, protectedDests.count, protectedDests, "protected: VPN gateway") }
            }
        }
        pendingKernelAdds.formUnion(routes.map { $0.destination })
        // Apply-kill attribution anchor: every add path funnels through here, and even a
        // failed RTM write is broadcast to every open routing socket, so a submitted batch
        // is a burst whether or not it stuck. Stamped at SUBMISSION — a status check can
        // interleave at the await below, and a drop caused by the in-flight batch must not
        // be judged against a pre-batch timestamp.
        if !routes.isEmpty { lastKernelBurstAt = Date() }
        let result: (successCount: Int, failureCount: Int, failedDestinations: [String], error: String?)
        if let override = addRoutesBatchOverrideForTests {
            result = await override(routes)
        } else {
            result = await HelperManager.shared.addRoutesBatch(routes: routes)
        }
        // Failed destinations never reached the kernel — nothing to sweep for them.
        pendingKernelAdds.subtract(result.failedDestinations)
        // The helper took a block out before this add, so it is due again now.
        unroutedTried.subtract(result.failedDestinations)
        guard !protectedDests.isEmpty else { return result }
        return (result.successCount, result.failureCount + protectedDests.count,
                result.failedDestinations + protectedDests, result.error)
    }

    /// The only way a per-app route reaches the kernel: the helper's guarded `addAppRoutes`, never
    /// `addRoutesBatch` (which changes another program's host route). Refuses while paused or
    /// shutting down, and records the addresses in `pendingAppKernelAdds` before the call so a
    /// teardown during it finds them; the refused ones leave the set at once. The installed ones
    /// stay there until the caller has either tracked them in `activeRoutes` or removed them, and
    /// nil (no answer) leaves every one there for the guarded sweep. Design C.5 and L1.
    func addAppRoutesTracked(_ ips: [String], gateway: String, guard g: WildcardSafetyGuard,
                             via helper: AppRoutesHelper? = nil) async -> AppRoutesInstallReply? {
        guard !isShuttingDown, !isPaused, !ips.isEmpty else { return nil }
        let helper = helper ?? appRoutes.helper
        for ip in ips { pendingAppKernelAdds[ip] = gateway }
        // Every RTM write is broadcast to the routing sockets: count it as a burst, as the batch
        // funnel does.
        lastKernelBurstAt = Date()
        guard let reply = await helper.addAppRoutes(ips, gateway: gateway, guard: g) else { return nil }
        let installed = Set(reply.installed)
        for ip in ips where !installed.contains(ip) && pendingAppKernelAdds[ip] == gateway {
            pendingAppKernelAdds[ip] = nil
        }
        return reply
    }

    /// The guarded per-app delete (`removeAppRoutes`), stamped as a kernel write when it can write:
    /// every RTM write is broadcast to the routing sockets, so it counts toward apply-kill
    /// attribution as the batch funnels do. Stamped at submission, so a drop seen before the reply
    /// still counts, but only when the helper may write: one of the addresses has a route it would
    /// delete now (ours, not a block, through `gateway`), an add for one of them is still out (it
    /// may install the route after this read, and the delete then takes it), or the table cannot be
    /// read. The helper answers any other address without writing (no route: removed; a block or
    /// another gateway: kept), and that must not count. A reply that shows no write for any address
    /// of the request (`confirmsNoWrite`: each kept unwritten, such as one a running wildcard
    /// answered from since its last drain, or removed with no route of ours there before) takes the
    /// stamp back, unless something else stamped since or a drop already used it. A failed delete
    /// was written, and keeps it; so do no reply, an add in flight and an unreadable table: the
    /// attribution is conservative, of possible writes. Every guarded delete goes through here.
    func removeAppRoutesTracked(_ ips: [String], gateway: String, via helper: AppRoutesHelper) async -> AppRoutesRemoveReply? {
        guard !ips.isEmpty else { return await helper.removeAppRoutes(ips, gateway: gateway) }
        let table = (appDeleteTableForTests ?? RouteKernel.currentTable)()
        let inFlight = ips.contains { pendingAppKernelAdds[$0] != nil }
        let deletable = table.map { Self.ourHostRoutes(at: ips, gateway: gateway, in: $0) }
        guard inFlight || deletable.map({ !$0.isEmpty }) ?? true else {
            return await helper.removeAppRoutes(ips, gateway: gateway)
        }
        let before = lastKernelBurstAt
        let stamp = Date()
        lastKernelBurstAt = stamp
        let reply = await helper.removeAppRoutes(ips, gateway: gateway)
        // No write anywhere in the request: every address kept unwritten, or reported removed while
        // the read showed no host route of ours there at all (absent: removed without a write).
        // One the read showed as ours through any gateway and reported removed may have been moved
        // onto this gateway since, and deleted.
        if let reply, !inFlight, let table,
           Self.confirmsNoWrite(reply, ips: ips, oursBefore: Self.ourHostRoutesAnyGateway(at: ips, in: table)) {
            // Confirmed no write: this stamp is withdrawn, also for a later call that saved it as
            // its own `before` (overlapping no-ops), which then goes back past it.
            withdrawnBursts = withdrawnBursts.filter { stamp.timeIntervalSince($0.key) < 120 }
            withdrawnBursts[stamp] = .some(before)
            if lastKernelBurstAt == stamp {
                var back = before
                while let b = back, let earlier = withdrawnBursts[b] { back = earlier }
                lastKernelBurstAt = back
            }
        }
        return reply
    }

    /// Guarded-delete stamps a reply confirmed as no write, each with the stamp it replaced.
    private var withdrawnBursts: [Date: Date?] = [:]

    /// The addresses of `ips` where `table` has a host route of ours that the guarded delete
    /// through `gateway` would remove (not a block, through that gateway).
    nonisolated static func ourHostRoutes(at ips: [String], gateway: String, in table: [RouteKernel.KernelRoute]) -> Set<String> {
        let wanted = Set(ips)
        return Set(table.filter {
            $0.isHost && $0.isOurs && !$0.isOurBlock && wanted.contains($0.destinationString)
                && WildcardEngine.gatewayString($0) == gateway
        }.map(\.destinationString))
    }

    /// The addresses of `ips` where `table` has a host route of ours, through any gateway.
    nonisolated static func ourHostRoutesAnyGateway(at ips: [String], in table: [RouteKernel.KernelRoute]) -> Set<String> {
        let wanted = Set(ips)
        return Set(table.filter { $0.isHost && $0.isOurs && wanted.contains($0.destinationString) }.map(\.destinationString))
    }

    /// Whether a guarded delete's reply shows that nothing was written for any address of the
    /// request: each kept unwritten, or removed with no route of ours there before the call.
    nonisolated static func confirmsNoWrite(_ reply: AppRoutesRemoveReply, ips: [String], oursBefore: Set<String>) -> Bool {
        let unwritten = Set(reply.unwritten)
        let removed = Set(reply.removed)
        return ips.allSatisfy { unwritten.contains($0) || (removed.contains($0) && !oursBefore.contains($0)) }
    }

    /// Whether `table` has such a route at one of `ips`; true when it could not be read.
    nonisolated static func anyOurHostRoute(at ips: [String], gateway: String, in table: [RouteKernel.KernelRoute]?) -> Bool {
        guard let table else { return true }
        return !ourHostRoutes(at: ips, gateway: gateway, in: table).isEmpty
    }

    /// The apply-kill stamp, for tests.
    var lastKernelBurstAtForTests: Date? {
        get { lastKernelBurstAt }
        set { lastKernelBurstAt = newValue }
    }

    /// The table `removeAppRoutesTracked` reads, for tests.
    var appDeleteTableForTests: (() -> [RouteKernel.KernelRoute]?)?

    /// Removes the per-app adds that never reached `activeRoutes` through the guarded delete, one
    /// call per gateway. An address another entry holds stays. An address the helper did not
    /// answer for, or kept while the kernel still shows our host route there (a failed delete),
    /// stays in the set for the next sweep; a kept one that is no longer ours leaves it.
    func sweepPendingAppKernelAdds(engine: AppRoutesEngine? = nil) async {
        guard !pendingAppKernelAdds.isEmpty else { return }
        let engine = engine ?? appRoutes
        let tracked = Set(activeRoutes.map(\.destination))
        // A listed add still waiting for the helper is no owner yet: left pending for the next
        // sweep, once that add has committed or failed.
        let byGateway = Dictionary(grouping: pendingAppKernelAdds.filter {
            !tracked.contains($0.key) && !pendingKernelAdds.contains($0.key)
        }, by: \.value)
        // Held by another entry: no longer ours to remove, and no longer pending.
        for (ip, _) in pendingAppKernelAdds where tracked.contains(ip) { pendingAppKernelAdds[ip] = nil }
        let helper = engine.helper
        for (gateway, entries) in byGateway {
            let ips = entries.map(\.key).sorted()
            for start in stride(from: 0, to: ips.count, by: AppRoutesEngine.maxPerCall) {
                let chunk = Array(ips[start..<min(start + AppRoutesEngine.maxPerCall, ips.count)])
                guard let reply = await removeAppRoutesTracked(chunk, gateway: gateway, via: helper) else { continue }
                restoreAfterAppDelete(Set(reply.removed))
                let stuck = engine.stillOurs(reply.kept, gateway: gateway)
                for ip in reply.removed + reply.kept where !stuck.contains(ip) && pendingAppKernelAdds[ip] == gateway {
                    pendingAppKernelAdds[ip] = nil
                }
                if !reply.removed.isEmpty {
                    log(.info, "Per-app routing: \(reply.removed.count) route(s) added during teardown removed")
                }
            }
        }
    }

    /// After a guarded per-app delete of `deleted`, which takes no route lock (design L2, R18):
    /// if a route that is not per-app now relies on one of these addresses, an apply or a
    /// wildcard drain joined it while the delete was out and its kernel route is gone, so put it
    /// back now (`reconcileMissingRoutes`); a busy route gate or Remove All defers it to their end.
    ///
    /// An owner can also commit just after the delete returns: an apply or a wildcard drain whose
    /// helper call overlapped the delete (the helper keeps an address a wildcard learned only
    /// until the drain hands it over, R17). So every deleted address is watched for
    /// `joinedOwnerWatch`; an entry that starts tracking one then gets the same restore at
    /// once, not after up to 30 seconds through the VPN.
    func restoreAfterAppDelete(_ deleted: Set<String>) {
        guard !deleted.isEmpty else { return }
        // Every deleted address is watched, those an entry tracks already too: their restore
        // then takes the same path, which waits out a busy route gate or Remove All.
        let now = Date()
        for ip in deleted { recentAppDeletes[ip] = now }
        checkJoinedOwners()
    }

    /// The restore `restoreAfterAppDelete` or `checkJoinedOwners` started last, for tests to wait on.
    private(set) var appDeleteRestore: Task<Void, Never>?

    /// How long an address a per-app delete removed is watched for an owner that joins late.
    static let joinedOwnerWatch: TimeInterval = 30
    /// Addresses a guarded per-app delete removed while no other entry tracked them, with when.
    var recentAppDeletes: [String: Date] = [:]
    private var joinedOwnerCheckScheduled = false

    /// One check per run of the main actor, however many changes `activeRoutes` sees in it.
    private func scheduleJoinedOwnerCheck() {
        guard !joinedOwnerCheckScheduled else { return }
        joinedOwnerCheckScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.joinedOwnerCheckScheduled = false
            self.checkJoinedOwners()
        }
    }

    /// An entry that is not per-app now tracks an address a per-app delete removed moments ago:
    /// the route it relies on is gone, so put it back (`restoreAfterAppDelete`).
    func checkJoinedOwners() {
        let now = Date()
        recentAppDeletes = recentAppDeletes.filter { now.timeIntervalSince($0.value) < Self.joinedOwnerWatch }
        guard !recentAppDeletes.isEmpty else { return }
        let joined = Set(activeRoutes.lazy
            .filter { self.recentAppDeletes[$0.destination] != nil && !AppRouteSource.isAppRoute($0.source) }
            .map(\.destination))
        guard !joined.isEmpty else { return }
        // One restore at a time; an owner that joins meanwhile is checked once it is done.
        if joinedOwnerRestoreRunning { joinedOwnerRecheck = true; return }
        // The watch stays until a restore has run: a busy route gate retries it on release, and
        // Remove All when it ends (a restore during it would put back what it just deleted).
        if isApplyingRoutes || removingAll > 0 { joinedOwnerRestorePending = true; return }
        log(.warning, "A route started using an address that per-app routing (Routes) or a wildcard cleanup had just removed; restoring it")
        joinedOwnerRestoreRunning = true
        appDeleteRestore = Task { [weak self] in
            guard let self else { return }
            let settled = await self.reconcileMissingRoutes()
            self.joinedOwnerRestoreRunning = false
            let recheck = self.joinedOwnerRecheck
            self.joinedOwnerRecheck = false
            if settled {
                for ip in joined { self.recentAppDeletes[ip] = nil }
                // Only after a restore that ran: one that could not act keeps its watch, and the
                // next change or the gate's release checks again, so this never loops.
                if recheck { self.checkJoinedOwners() }
            } else {
                // The gate was busy, Remove All ran, or the add failed: the watch stays, and the
                // gate's release or Remove All's end tries again while it lasts.
                self.joinedOwnerRestorePending = true
            }
        }
    }
    private var joinedOwnerRestoreRunning = false
    /// An owner joined while a restore ran: check once more when it is done.
    private var joinedOwnerRecheck = false
    /// A joined owner's restore found the route gate busy or Remove All running: the gate's
    /// release (`releaseRouteOperation`) or Remove All's end checks again.
    private var joinedOwnerRestorePending = false

    /// Acquire exclusive route operation lock. Returns false if another operation is running.
    /// @MainActor guarantees atomic check-and-set between await suspension points.
    func acquireRouteOperation() -> Bool {
        guard !isShuttingDown, !isApplyingRoutes else { return false }
        isApplyingRoutes = true
        return true
    }

    /// Release exclusive route operation lock.
    func releaseRouteOperation() {
        isApplyingRoutes = false
        if joinedOwnerRestorePending {
            joinedOwnerRestorePending = false
            checkJoinedOwners()
        }
        if let change = pendingModeApply { applyRoutingModeChange(change) }
    }
    
    private func ensureGateway() async -> String? {
        if let gw = localGateway,
           let detected = gatewayDetectedAt,
           Date().timeIntervalSince(detected) < 10 {
            return gw
        }
        localGateway = await detectLocalGateway()
        gatewayDetectedAt = localGateway != nil ? Date() : nil
        if let gw = localGateway {
            log(.info, "Gateway re-detected: \(gw)")
        }
        return localGateway
    }
    
    private func detectLocalGateway() async -> String? {
        if let override = detectLocalGatewayOverrideForTests { return await override() }
        // Enumerate the machine's ACTUAL network services, in macOS's own order.
        //
        // This used to try a hardcoded list — "Wi-Fi", "Ethernet", "USB 10/100/1000 LAN",
        // "Thunderbolt Ethernet", "USB-C LAN". Any Mac whose active link is named something else
        // matched nothing, which is the common case for docks: "USB3.0 5K Graphic Docking",
        // "Dell Universal Dock D6000". Detection then fell through to the route table, and once a
        // VPN is connected the default route's gateway is the VPN'S OWN tunnel gateway. Every
        // "bypass" route was then installed pointing INTO the tunnel — bypassing nothing — and
        // every VPN state change moved the gateway, so the whole route set was torn down and
        // rebuilt on each flap. Enumerating the real services removes the guesswork entirely.
        //
        // A service that did not answer in time may be the one in use, and the next one's router
        // would then move every route to another network. So the last router stays while the
        // kernel still has a default route through it.
        let previous = localGateway
        var unanswered = true
        if let listing = await runProcessAsync("/usr/sbin/networksetup", arguments: ["-listnetworkserviceorder"], timeout: 5.0) {
            unanswered = false
            for service in NetworkServiceOrder.parse(listing.output) {
                switch await getGatewayForService(service) {
                case .router(let gateway):
                    if unanswered, let previous, gateway != previous, hasDefaultRoute(through: previous) { return previous }
                    return gateway
                case .none: continue
                case .unanswered: unanswered = true
                }
            }
        }
        if unanswered, let previous, hasDefaultRoute(through: previous) { return previous }

        // Fallback: parse the route table, refusing a tunnel (see parseDefaultGateway).
        return await parseDefaultGateway()
    }

    /// Whether the system still has a default route through this router, scoped to an interface or
    /// not. macOS keeps a scoped one for each connected network while a VPN holds the main one.
    private func hasDefaultRoute(through router: String) -> Bool {
        (defaultRoutesTableForTests ?? RouteKernel.currentTable)()?.contains {
            $0.isDefault && !$0.isOurs && $0.flags & RTF_UP != 0 && $0.flags & RTF_REJECT == 0
                && $0.gatewayAddress.map(RouteKernel.dotted) == router
        } ?? false
    }

    private enum RouterReading { case router(String), none, unanswered }

    private func getGatewayForService(_ service: String) async -> RouterReading {
        guard let result = await runProcessAsync("/usr/sbin/networksetup", arguments: ["-getinfo", service], timeout: 3.0) else {
            return .unanswered
        }
        
        for line in result.output.components(separatedBy: "\n") {
            if line.hasPrefix("Router:") {
                let gateway = line.replacingOccurrences(of: "Router:", with: "").trimmingCharacters(in: .whitespaces)
                if gateway != "none" && !gateway.isEmpty && isValidIP(gateway) {
                    return .router(gateway)
                }
            }
        }
        
        return .none
    }

    /// Make an in-memory config change live: reconcile proxy listeners and/or reapply the
    /// custom-engine kernel routes, per the caller's policy. The caller persists (saveConfig)
    /// and mutates config BEFORE calling this. Strictly a plumbing dedup of the tail that was
    /// copied across the mutation surfaces — every per-site policy is an explicit argument.
    func reconcileAfterConfigChange(reconcileListeners: Bool, reapplyRoutes: Bool, sendNotification: Bool = false) async {
        await releaseBlocksIfUnwanted()
        if reconcileListeners { await reconcileProxyListeners() }
        if reapplyRoutes { await detectAndApplyRoutesAsync(sendNotification: sendNotification) }
    }

    /// The reconciles a config change starts without a caller that awaits them: a rule or
    /// route edit, a quick add, a service edit in Custom mode. Kept so tests can cancel and
    /// await them (`cancelConfigFollowUps`). Unowned, a test's reapply ran a real VPN and
    /// gateway check and then applied its rules inside the next test, taking that test's routes.
    private var configFollowUps: [UUID: Task<Void, Never>] = [:]

    /// `reconcileAfterConfigChange` in a task of its own, for a caller that cannot await it.
    func startConfigFollowUp(reconcileListeners: Bool, reapplyRoutes: Bool) {
        let id = UUID()
        configFollowUps[id] = Task {
            // Cancelled before it started: nothing to bring in line any more.
            if !Task.isCancelled {
                await reconcileAfterConfigChange(reconcileListeners: reconcileListeners, reapplyRoutes: reapplyRoutes)
            }
            configFollowUps[id] = nil
        }
    }

    /// The follow-ups not finished yet.
    var pendingConfigFollowUps: Int { configFollowUps.count }

    /// Cancels the apply a Resume left scheduled and waits for it, so it cannot apply into
    /// the next test.
    func cancelResumeApplyForTests() async {
        let task = resumeApplyTask
        resumeApplyTask = nil
        task?.cancel()
        await task?.value
    }

    /// Cancels the follow-ups not started yet and waits for the rest to end, so none of them
    /// outlives a test.
    func cancelConfigFollowUps() async {
        while !configFollowUps.isEmpty {
            let tasks = Array(configFollowUps.values)
            configFollowUps = [:]
            tasks.forEach { $0.cancel() }
            for task in tasks { await task.value }
        }
    }

    /// Start/stop proxy-route listeners to match the current config (P1,
    /// VPN-Bypass-3sc.8). Safe to call any time; a no-op when there are no
    /// enabled proxy routes, so it changes nothing for existing users.
    func reconcileProxyListeners() async {
        // Custom mode implies the multi-route surface, so its proxy/tailscale routes get
        // loopback listeners too — not only the legacy opt-in multiRouteEnabled flag.
        guard config.multiRouteEnabled || config.routingMode == .custom else {
            ProxyListenerManager.shared.stopAll()
            return
        }
        let iface = await detectPhysicalInterface()
        ProxyListenerManager.shared.reconcile(routes: listenerRoutesRespectingGPShadow(),
                                             boundInterface: iface,
                                             localSecret: ensureLocalProxySecret())
    }

    /// `config.routes` with any Tailscale-peer route whose IP is inside GlobalProtect's
    /// 100.112.0.0/12 capture range dropped WHILE GP is up: a listener there would dial
    /// a peer address the GP tunnel hijacks (longest-prefix match), so the hop would
    /// silently leave via GP instead of the tailnet. The route stays in config and its
    /// listener returns as soon as GP disconnects. (Tailnet-probe research, 2026-07-03 — see the guardCatchAllUnderGlobalProtect rationale.)
    func listenerRoutesRespectingGPShadow() -> [Route] {
        guard vpnType == .globalProtect else { return config.routes }
        return config.routes.filter { route in
            guard let host = route.proxyHost,
                  ProxyListenerManager.isTailnetHostShadowedByGlobalProtect(host) else { return true }
            log(.warning, "Route '\(route.name)' targets a Tailscale peer (\(host)) inside GlobalProtect's 100.112.0.0/12 range — pausing its listener to avoid a hijack. Pick a peer outside that range.")
            return false
        }
    }

    // MARK: - Tailscale peers (for the Routes UI picker)

    /// A tailnet peer surfaced for the Routes editor: friendly name + its 100.x IP.
    struct TailscalePeer: Identifiable, Equatable {
        let name: String
        let ip: String
        let online: Bool
        /// The peer advertises itself as a Tailscale exit node (`ExitNodeOption`). Worth
        /// showing because it is usually a tiny minority of a tailnet, and because it is the
        /// only peer class that can carry general internet traffic without extra setup.
        let exitNodeCapable: Bool
        var id: String { ip }
    }

    /// Enumerate tailnet peers (name + 100.x IPv4 + online) so a Tailscale-peer route can
    /// be created by picking a peer instead of typing an IP. Empty if Tailscale isn't
    /// installed/running. Online peers first, then alphabetical.
    func listTailscalePeers() async -> [TailscalePeer] {
        guard let json = await readTailscaleStatusJSONWithPeers(),
              let peers = json["Peer"] as? [String: [String: Any]] else { return [] }
        var out: [TailscalePeer] = []
        for (_, peer) in peers {
            guard let ips = peer["TailscaleIPs"] as? [String],
                  let ip4 = ips.first(where: { ProxyListenerManager.isTailnetHost($0) }) else { continue }
            let host = (peer["HostName"] as? String)
                ?? (peer["DNSName"] as? String)?.components(separatedBy: ".").first
                ?? ip4
            let online = (peer["Online"] as? Bool) ?? false
            let exitCapable = (peer["ExitNodeOption"] as? Bool) ?? false
            out.append(TailscalePeer(name: host, ip: ip4, online: online, exitNodeCapable: exitCapable))
        }
        // Exit-capable first, then online, then alphabetical — the ordering that puts the
        // peers that can actually carry traffic at the top of a 17-device list.
        return out.sorted { a, b in
            if a.exitNodeCapable != b.exitNodeCapable { return a.exitNodeCapable }
            if a.online != b.online { return a.online }
            return a.name.lowercased() < b.name.lowercased()
        }
    }

    /// Like `readTailscaleStatusJSON` but WITH peers (the self-only reader omits them).
    private func readTailscaleStatusJSONWithPeers() async -> [String: Any]? {
        for path in Self.tailscaleCLIPaths where FileManager.default.fileExists(atPath: path) {
            guard let result = await runProcessAsync(path, arguments: ["status", "--json"], timeout: 3.0) else { continue }
            if let data = result.output.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return json
            }
        }
        return nil
    }

    /// The physical interface (e.g. "en0") whose route reaches the local gateway.
    /// Proxy upstream sockets bind to it so their hop leaves on real Wi-Fi/Ethernet
    /// instead of a full-tunnel VPN's utun.
    func detectPhysicalInterface() async -> String? {
        guard let gateway = localGateway else { return nil }
        return await routeLookupAsync(gateway)?.interfaceName
    }

    /// Detect user's real DNS server (from primary non-VPN interface)
    /// This respects whatever DNS the user had configured before VPN connected
    private func detectUserDNSServer() async {
        guard let result = await runProcessAsync("/usr/sbin/scutil", arguments: ["--dns"], timeout: 3.0) else {
            log(.warning, "Could not detect DNS configuration")
            return
        }
        
        // Parse scutil --dns output to find DNS servers on non-VPN interfaces
        // VPN interfaces are typically utun*, ppp*, gpd*, ipsec*
        let vpnInterfacePrefixes = ["utun", "ppp", "gpd", "ipsec", "tun", "tap"]
        
        var currentResolver: (nameserver: String?, interface: String?) = (nil, nil)
        var foundDNS: String? = nil
        
        for line in result.output.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            
            // Track interface for current resolver
            if trimmed.hasPrefix("if_index") {
                // Extract interface name: "if_index : 13 (en8)"
                if let match = trimmed.range(of: "\\(([^)]+)\\)", options: .regularExpression) {
                    let iface = String(trimmed[match]).dropFirst().dropLast()
                    currentResolver.interface = String(iface)
                }
            }
            
            // Track nameserver
            if trimmed.hasPrefix("nameserver[0]") {
                // Extract IP from a line like: "nameserver[0] : 192.168.1.1"
                let parts = trimmed.components(separatedBy: ":")
                if parts.count >= 2 {
                    let dns = parts[1].trimmingCharacters(in: .whitespaces)
                    if isValidIP(dns) {
                        currentResolver.nameserver = dns
                    }
                }
            }
            
            // End of resolver block - check if this is a non-VPN interface
            if trimmed.isEmpty || trimmed.hasPrefix("resolver #") {
                if let dns = currentResolver.nameserver,
                   let iface = currentResolver.interface {
                    // Check if this is NOT a VPN interface
                    let isVPNInterface = vpnInterfacePrefixes.contains { iface.hasPrefix($0) }
                    if !isVPNInterface && foundDNS == nil {
                        foundDNS = dns
                    }
                }
                currentResolver = (nil, nil)
            }
        }
        
        if let dns = foundDNS {
            detectedDNSServer = dns
            log(.info, "🔍 Detected non-VPN DNS: \(dns)")
        } else {
            log(.warning, "Could not detect user's DNS server, will use fallback DNS")
        }
    }
    
    private func parseDefaultGateway() async -> String? {
        guard let route = await routeLookupAsync("default") else {
            return nil
        }

        // Refuse a default route that exits through a TUNNEL. Once a VPN is connected it owns the
        // default route, so this would hand back the VPN's own gateway as our "local" gateway —
        // and every bypass route built on it would be routed straight back into the tunnel it is
        // supposed to avoid. Returning nil is the safe answer: the apply paths already refuse to
        // install without a gateway and say so, which is a visible failure rather than a silent
        // one that quietly stops bypassing while reporting success.
        let iface = route.interfaceName
        let gateway = route.gatewayAddress

        if let iface, isVPNInterface(iface) {
            log(.warning, "Default route exits via \(iface) (a tunnel) — not using it as the local gateway")
            return nil
        }
        if let gateway, isValidIP(gateway) {
            return gateway
        }

        return nil
    }

    /// Detect VPN gateway for VPN Only mode routing: the next hop of the default route when it
    /// leaves through the chosen tunnel, else the tunnel itself.
    private func detectVPNGateway() async -> String? {
        let route = await routeLookupAsync("default")
        let gateway = route?.gatewayAddress.flatMap { isValidIP($0) ? $0 : nil }
        defaultRouteGateway = gateway == localGateway ? nil : gateway
        return Self.vpnGateway(chosen: vpnInterface, defaultInterface: route?.interfaceName,
                               defaultGateway: gateway, localGateway: localGateway)
    }

    /// Only the chosen tunnel may carry VPN Only's sites. With several tunnels up the default
    /// route can leave through another one, such as a Tailscale exit node or the tunnel a pin
    /// passed over; its gateway would send the listed sites there. Nor is a physical default's
    /// gateway a VPN's, even when it is not the local one read (two networks, or none read).
    /// `iface:` also serves a client that sets no gateway address (Cisco Secure Client).
    nonisolated static func vpnGateway(chosen: String?, defaultInterface: String?, defaultGateway: String?,
                                       localGateway: String?) -> String? {
        guard let chosen else { return nil }
        // The local gateway here means the lookup still saw the default from before the VPN.
        if defaultInterface == chosen, let defaultGateway, defaultGateway != localGateway { return defaultGateway }
        return "iface:\(chosen)"
    }
    
    private var failedDomains: Set<String> = []
    
    private static let retryDelayNs: UInt64 = 15_000_000_000 // 15 seconds

    /// Bounded fast-retry for a latched re-route: re-check every 2s, up to ~30s, so a
    /// deferred re-route heals quickly instead of waiting for the 30s status timer.
    private static let rerouteRetryDelayNs: UInt64 = 2_000_000_000 // 2 seconds
    private static let rerouteRetryMaxAttempts = 15

    private(set) var pendingRetryTasks: [String: Task<Void, Never>] = [:]
    /// Single in-flight retry chain draining a latched re-route (never more than one).
    private var rerouteRetryTask: Task<Void, Never>?
    /// Test-only override for the re-route apply body (nil in production). When set,
    /// performReroute() runs it INSTEAD of removeAllRoutes()+applyAllRoutesInternal(),
    /// so the leak-critical latch-clear timing is unit-testable without the helper,
    /// kernel routes, or /etc/hosts. See RerouteLatchTimingTests.
    var rerouteApplyOverrideForTests: (() async -> Void)?
    /// Test-only override for refreshStatus() (nil in production). A test hosting the dropdown
    /// counts its opens through it, and the real VPN check never runs against this machine.
    var refreshStatusOverrideForTests: (() -> Void)?

    /// #61 test-only seams (nil in production). `removeRoutesBatchOverrideForTests` lets the strand
    /// repro observe kernel removals (incl. unstrandRoutes) without a real helper; `routeEpochForTests`
    /// exposes the private preemption epoch so the test can capture it before forcing a teardown.
    var removeRoutesBatchOverrideForTests: (([String]) async -> (successCount: Int, failureCount: Int, failedDestinations: [String], error: String?))?
    /// Test-only seams (nil in production) for the other kernel calls and the DNS lookup a
    /// single entry's edit makes: the batch add `applyRoutesForService` uses, the one-route add
    /// and remove, and `resolveIPs`. With all four set a test runs an edit end to end against
    /// an in-memory routing table (FakeKernel in the tests), with no helper and no network.
    var addRoutesBatchOverrideForTests: (([(destination: String, gateway: String, isNetwork: Bool)]) async -> (successCount: Int, failureCount: Int, failedDestinations: [String], error: String?))?
    var addRouteOverrideForTests: ((_ destination: String, _ gateway: String, _ isNetwork: Bool) async -> Bool)?
    var removeRouteOverrideForTests: ((_ destination: String) async -> Bool)?
    var resolveIPsOverrideForTests: ((_ domain: String) async -> [String]?)?
    /// The helper's block batch, for the VPN Only block tests.
    var addBlockRoutesBatchOverrideForTests: (([String]) async -> (successCount: Int, failureCount: Int, failedDestinations: [String], error: String?))?
    /// Replaces `routerConfirmDelay` in tests.
    var routerConfirmDelayOverrideForTests: TimeInterval?
    /// What `detectLocalGateway` answers, so a test can fail one reading of the router.
    var detectLocalGatewayOverrideForTests: (() async -> String?)?
    /// What a subprocess and one Tailscale status query answer, so a test can run the real
    /// detection against a written `ifconfig` and a query that fails once.
    var runProcessOverrideForTests: ((_ path: String, _ arguments: [String]) async -> (output: String, exitCode: Int32)?)?
    var tailscaleStatusOverrideForTests: (() async -> [String: Any]?)?
    /// What the helper's owner sweep answers; nil is a sweep that failed.
    var tunnelOwnersOverrideForTests: (() async -> [TunnelOwner]?)?
    /// The table `hasDefaultRoute` reads, and what the two interface questions of
    /// `destinationsOnDeadInterface` answer.
    var defaultRoutesTableForTests: (() -> [RouteKernel.KernelRoute]?)?
    var interfaceIsLiveOverrideForTests: ((UInt16) -> Bool)?
    var routerInterfaceOverrideForTests: (() async -> UInt16?)?
    func setTunnelOwnersForTests(_ owners: [String: TunnelOwner]) {
        tunnelOwnersByInterface = owners
    }
    /// What `detectVPNInterface` answers, so a test can drive `checkVPNStatus` through a drop
    /// or a flap with no real tunnel.
    var detectVPNInterfaceOverrideForTests: (() async -> (connected: Bool, interface: String?, type: VPNType?))?
    /// The settle wait before a post-connect apply, in place of `ReconnectSettle.delay`, so a
    /// test can drive a connect through to its apply without waiting 10 s. Nil in production.
    var settleDelayOverrideForTests: TimeInterval?
    /// The re-route cooldown, in place of its 10 s, so a test can switch tunnels back and forth
    /// without waiting it out. Nil in production.
    var rerouteCooldownOverrideForTests: TimeInterval?
    /// The live tunnels `listVPNLinks` answers, so a Custom route pinned to one tunnel can be
    /// driven through a renumber with no real interface. Nil in production.
    var listVPNLinksOverrideForTests: (() async -> [VPNLink])?
    /// What `detectNetworkIdentity` answers, so a test can move the Mac between networks.
    var detectNetworkIdentityOverrideForTests: (() async -> NetworkIdentity?)?
    /// What `arp -a -n -l` prints, for the stale-ARP re-check.
    var readARPTableOverrideForTests: (() async -> String?)?
    /// A path change was seen since the last profile pass.
    private var networkChangeNoted = false
    /// The interface `currentNetwork` was read on ("en0"), so the ARP re-check watches that
    /// interface's row. Nil when unknown.
    var currentNetworkInterface: String?
    private var arpRecheckTask: Task<Void, Never>?
    var routeEpochForTests: UInt64 { routeEpoch }
    /// The table the startup sweep reads; nil reads the kernel.
    var startupSweepTableForTests: (() -> [RouteKernel.KernelRoute]?)?
    /// The table `reconcileMissingRoutes` reads; nil reads the kernel.
    var reconcileTableForTests: (() -> [RouteKernel.KernelRoute]?)?
    /// Lets a test run the once-per-launch startup sweep again.
    func resetStartupSweepForTests() { didStartupSweep = false }

    private func applyRoutesForDomain(_ domain: String, gateway: String, source: String? = nil, persistCache: Bool = true) async -> [ActiveRoute]? {
        // Paused: an entry turned on is saved and routed by Resume, not a failure to retry.
        if isPaused { return [] }
        // A wildcard has nothing to resolve: its names are routed by the helper's forwarder as
        // they are looked up. An empty result is a success, so no DNS retry is scheduled.
        if WildcardDomain.isWildcard(domain) { return [] }
        let entry = source ?? domain
        guard let ips = await resolveIPs(for: domain) else {
            failedDomains.insert(domain)
            noteLookups(for: entry, unresolved: unresolvedLookups[entry, default: []].union([domain]))
            return nil
        }
        let earlier = unresolvedLookups[entry, default: []]
        noteLookups(for: entry, unresolved: ips.isEmpty ? earlier.union([domain]) : earlier.subtracting([domain]))

        if let firstIP = ips.first {
            dnsCache[domain] = firstIP
        }
        dnsDiskCache[domain] = ips
        if persistCache {
            saveDNSCache()
        }
        
        var routes: [ActiveRoute] = []
        
        for ip in ips {
            if await addRoute(ip, gateway: gateway) {
                routes.append(ActiveRoute(
                    destination: ip,
                    gateway: gateway,
                    source: source ?? domain,
                    timestamp: Date()
                ))
            }
        }
        
        return routes.isEmpty ? nil : routes
    }
    
    func resolveIPs(for domain: String) async -> [String]? {
        if let override = resolveIPsOverrideForTests { return await override(domain) }
        // Use nonisolated static method for true parallelism
        let userDNS = detectedDNSServer
        let fallbackDNS = config.fallbackDNS
        return await DNSResolver.resolveIPsParallel(for: domain, userDNS: userDNS, fallbackDNS: fallbackDNS)
    }
    
    private func addRoute(_ destination: String, gateway: String, isNetwork: Bool = false) async -> Bool {
        // Paused: nothing installs a route, whichever path asks (see Pause.swift).
        guard !isPaused else { return false }
        // The VPN's gateways, as in the batch add (addRoutesBatchTracked).
        if protectedVPNGateways.contains(where: { destination == $0 || destination == $0 + "/32" }) {
            log(.warning, "Refusing a route targeting the VPN gateway \(destination) — protected")
            return false
        }
        if let override = addRouteOverrideForTests { return await override(destination, gateway, isNetwork) }
        guard HelperManager.shared.isHelperInstalled else {
            log(.error, "Cannot add route: helper not ready")
            return false
        }
        let result = await HelperManager.shared.addRoute(destination: destination, gateway: gateway, isNetwork: isNetwork)
        if !result.success {
            log(.warning, "Helper route add failed: \(result.error ?? "unknown")")
            unroutedTried.remove(destination)
        }
        return result.success
    }

    private func removeRoute(_ destination: String) async -> Bool {
        if let override = removeRouteOverrideForTests { return await override(destination) }
        guard HelperManager.shared.isHelperInstalled else {
            log(.error, "Cannot remove route: helper not ready")
            return false
        }
        let result = await HelperManager.shared.removeRoute(destination: destination)
        return result.success
    }
    
    @discardableResult
    func updateHostsFile() async -> Bool {
        // Collect domain -> IP mappings, filtered against activeRoutes so hosts
        // only contains entries for domains that actually have installed kernel routes.
        // Checks all cached IPs (not just first) to find a routed one.
        let routedDestinations = Set(activeRoutes.map { $0.destination })
        var entries: [(domain: String, ip: String)] = []
        seedPinnedHostAddressesIfNeeded()

        let activeDomains: [DomainEntry] = config.routingMode == .vpnOnly ? config.inverseDomains : config.domains

        for domain in activeDomains {
            // CIDR entries don't have domain names to map in hosts file, and a wildcard's names
            // are answered by the helper's forwarder, never by a hosts line.
            guard !domain.isCIDR, !domain.isWildcard else { continue }
            // Include enabled domains AND disabled domains that still have active kernel routes
            guard domain.enabled || activeRoutes.contains(where: { $0.source == domain.domain }) else { continue }
            let lookupDomain = domain.domain
            if let ip = firstRoutedIP(for: lookupDomain, in: routedDestinations) {
                entries.append((lookupDomain, ip))
            }
        }

        // Services only apply in bypass mode
        if config.routingMode == .bypass {
            for service in config.services {
                guard service.enabled || activeRoutes.contains(where: { $0.source == service.name }) else { continue }
                for domain in service.resolvableDomains {
                    if let ip = firstRoutedIP(for: domain, in: routedDestinations) {
                        entries.append((domain, ip))
                    }
                }
            }
        }

        // Defense in depth: scan activeRoutes for orphaned sources (deleted/renamed)
        // that aren't in config but still have live kernel routes
        let configSources: Set<String> = {
            var sources = Set(activeDomains.map { $0.domain })
            if config.routingMode == .bypass {
                sources.formUnion(config.services.map { $0.name })
            }
            return sources
        }()
        var coveredDomains = Set(entries.map { $0.domain })
        var orphanedSourcesSeen: Set<String> = []
        for route in activeRoutes where !configSources.contains(route.source) && !Self.isLearnedRoute(route) {
            // Domain-name source: direct DNS cache lookup
            if !coveredDomains.contains(route.source) {
                if let ip = firstRoutedIP(for: route.source, in: routedDestinations) {
                    entries.append((route.source, ip))
                    coveredDomains.insert(route.source)
                    continue
                }
            }
            // Service-name source: use saved domain list from deletion
            if !orphanedSourcesSeen.contains(route.source),
               let domains = orphanedServiceDomains[route.source] {
                orphanedSourcesSeen.insert(route.source)
                for domain in domains {
                    if !coveredDomains.contains(domain) {
                        if let ip = firstRoutedIP(for: domain, in: routedDestinations) {
                            entries.append((domain, ip))
                            coveredDomains.insert(domain)
                        }
                    }
                }
            }
        }

        // Clean up orphanedServiceDomains for sources with no remaining routes
        orphanedServiceDomains = orphanedServiceDomains.filter { name, _ in
            activeRoutes.contains { $0.source == name }
        }

        // First match holds for pins too: a name a list blocks was claimed by no rule above the
        // list (HostsBlockPlanner), so a rule below it must not pin the name, which would drop
        // its blocklist row.
        let listed = Set(Self.blockedHostsToSend(hostsBlockPlan, manageHostsFile: config.manageHostsFile))
        if !listed.isEmpty { entries.removeAll { listed.contains($0.domain.lowercased()) } }

        // Update /etc/hosts (requires sudo)
        return await modifyHostsFile(entries: entries)
    }

    /// Find the first cached IP for a domain that has a confirmed kernel route
    private func firstRoutedIP(for domain: String, in routedDestinations: Set<String>) -> String? {
        // The address pinned now, while it is still routed. A round-robin name, or the first of
        // several resolvers to answer, puts another of its routed addresses first in the cache on
        // each lookup; following it would rewrite /etc/hosts, and with a blocklist section in the
        // file every write stalls every lookup on the Mac for seconds.
        // Only while the name's latest answer still holds it: an address another name keeps
        // routed, or one a hand edit left in our section, is not this name's any more.
        if let pinned = pinnedHostAddresses[domain.lowercased()], routedDestinations.contains(pinned),
           dnsCache[domain] == pinned || dnsDiskCache[domain]?.contains(pinned) == true {
            return pinned
        }
        // Check memory cache first
        if let cachedIP = dnsCache[domain], routedDestinations.contains(cachedIP) {
            return cachedIP
        }
        // Fall back to disk cache — check ALL IPs, not just first
        if let diskCachedIPs = dnsDiskCache[domain] {
            for ip in diskCachedIPs {
                if routedDestinations.contains(ip) {
                    return ip
                }
            }
        }
        return nil
    }
    
    private func cleanHostsFile() async {
        await modifyHostsFile(entries: [])
    }
    
    /// Called when app is quitting - clean up routes and hosts file
    /// Synchronously flips the shutdown flag and cancels every background task that could
    /// mutate routes. Must be the FIRST thing both quit paths do — before any `await`.
    /// Test-only: reverses beginShutdown so shared-singleton tests can restore state.
    func resetShutdownStateForTests() {
        isShuttingDown = false
    }

    /// Stops a stale-ARP re-check a test left running, so it cannot read the real ARP table
    /// into the next test.
    func cancelARPRecheckForTests() {
        arpRecheckTask?.cancel()
        arpRecheckTask = nil
    }

    /// Sets the persistent DNS cache the startup and Resume applies read, without disk.
    func setDNSDiskCacheForTests(_ cache: [String: [String]]) {
        dnsDiskCache = cache
    }

    /// Sets the in-memory first-address cache the pin writer reads, as a DNS refresh leaves it.
    func setDNSCacheForTests(_ cache: [String: String]) {
        dnsCache = cache
    }

    /// The pinned-name write a DNS refresh or an apply runs, for the tests.
    @discardableResult
    func updateHostsFileForTests() async -> Bool {
        await updateHostsFile()
    }

    /// Waits for the background DNS refresh a startup or a Resume started, so none outlives a test.
    func waitForBackgroundRefreshForTests() async {
        await backgroundRefreshTask?.value
    }

    /// Forgets the last connect and every apply-kill strike, which an earlier test's reconnect
    /// or drop leaves behind: a Resume would otherwise wait out its cold delay or back-off.
    func resetSettleStateForTests() {
        lastVPNConnectAt = nil
        tunnelReturnedAt = nil
        pendingModeApply = nil
        applyKillStrikes = 0
        lastApplyKillAt = nil
    }

    /// Sets or forgets an apply that waits for the router.
    func setMissedApplyForTests(_ missed: MissedApply?) { missedApply = missed }

    /// Forgets the last re-route and any latched one, which an earlier test's tunnel switch
    /// leaves behind: the next switch would otherwise be held by the cooldown.
    func resetRerouteStateForTests() {
        lastInterfaceReroute = nil
        newRouter = nil
        routerRecheck?.cancel()
        routerMoves = []
        tunnelReturnedAt = nil
        routersRead = []
        leftoverRouteIDs = []
        appliedPins = nil
        forgetPinReading()
        pinRecheck?.cancel()
        reconnectSettleTask?.cancel()
        reconnectSettleTask = nil
        customAddFailures = []
        appliedMode = nil
        rewrittenPorts = []
        forgetUnroutedRetries()
        pendingReroute = false
        pendingRerouteReason = nil
        rerouteRetryTask?.cancel()
        rerouteRetryTask = nil
    }

    /// Forgets the wait before the next try of `retryUnroutedAddresses`.
    /// Drops that followed our own writes, the last one now.
    func setApplyKillsForTests(_ count: Int) { applyKillStrikes = count; lastApplyKillAt = Date() }
    var lastKernelBurstForTests: Date? { lastKernelBurstAt }

    func resetUnroutedRetryForTests() { forgetUnroutedRetries() }

    /// Stands in for a background refresh that has not ended.
    func setBackgroundRefreshForTests(_ task: Task<Void, Never>?) { backgroundRefreshTask = task }

    /// Sets the pause without touching any route, for renders of the paused dropdown.
    func setPauseStateForTests(_ state: PauseState?) {
        pauseState = state
    }

    /// Test-only seams for the operation gate (it is private by design).
    func tryAcquireRouteOperationForTests() -> Bool { acquireRouteOperation() }
    func releaseRouteOperationForTests() { releaseRouteOperation() }

    func beginShutdown() {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        backgroundRefreshTask?.cancel()
        missedApply = nil
        // The pause dies with the app; its timer must not start an apply into the teardown.
        pauseTimerTask?.cancel()
        pauseTimerTask = nil
        resumeApplyTask?.cancel()
        resumeApplyTask = nil
        rerouteRetryTask?.cancel()
        rerouteRetryTask = nil
        cancelAllRetries()
    }

    func cleanupOnQuit() async {
        beginShutdown()
        log(.info, "Cleaning up on quit...")
        ProxyListenerManager.shared.stopAll()
        // ALWAYS run teardown — even with an empty model. Its epoch bump is what preempts
        // an in-flight apply; skipping it when `activeRoutes` was empty let a quit that
        // landed mid-apply finish installing its full set after "cleanup" had completed.
        await removeAllRoutes()
        // An operation that was already past the gate may still be draining. Wait briefly
        // (bounded — never blocks quit), then sweep anything it pushed into the kernel.
        var polls = 0
        while isApplyingRoutes && polls < 30 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            polls += 1
        }
        // Wildcard routes Remove All's drain handed over: its stray task is not waited for.
        await wildcards.removeStraysForQuit()
        if !pendingKernelAdds.isEmpty {
            let residual = Array(pendingKernelAdds)
            log(.warning, "Quit sweep: removing \(residual.count) route(s) installed during teardown")
            _ = await removeRoutesBatchVia(residual)
            pendingKernelAdds.removeAll()
        }
        // Per-app adds still in flight, through the guarded delete only (design L1).
        await sweepPendingAppKernelAdds()
        if config.manageHostsFile {
            await cleanHostsFile()
        }
    }
    
    @discardableResult
    func modifyHostsFile(entries: [(domain: String, ip: String)]) async -> Bool {
        guard HelperManager.shared.isHelperInstalled || updateHostsFileOverrideForTests != nil else {
            log(.error, "Cannot modify hosts file: helper not ready (\(HelperManager.shared.helperState.statusText))")
            return false
        }
        // Another tool can leave /etc/hosts unreadable to the resolver (0440 on 2026-10-05), and
        // then every entry in it is ignored until the next write. The helper sets 0644 on every
        // write, so say what was found before it does, or the hour of silence is invisible.
        if !HostsFileMode.isWorldReadable(path: "/etc/hosts") {
            let mode = HostsFileMode.octalMode(path: "/etc/hosts") ?? "unreadable"
            log(.warning, "/etc/hosts was \(mode), which the system resolver cannot read, so its entries were being ignored. Setting 0644 with this update.")
        }
        let result: (success: Bool, error: String?)
        if let override = updateHostsFileOverrideForTests {
            result = await override(entries)
        } else {
            result = await HelperManager.shared.updateHostsFile(entries: entries)
        }
        if !result.success {
            log(.error, "Helper hosts update failed: \(result.error ?? "unknown")")
        } else {
            pinnedHostsChanged(to: Dictionary(entries.map { ($0.domain.lowercased(), $0.ip) }, uniquingKeysWith: { first, _ in first }))
        }
        return result.success
    }
    
    nonisolated func cleanDomain(_ input: String) -> String { Self.cleanDomain(input) }

    /// `cleanDomain` without an instance, for code off the main actor (the service catalogue).
    nonisolated static func cleanDomain(_ input: String) -> String {
        var domain = input.trimmingCharacters(in: .whitespacesAndNewlines)

        // Remove any protocol scheme (http, https, ssh, ftp, etc.) using regex
        if let schemeRange = domain.range(of: "^[a-zA-Z][a-zA-Z0-9+.-]*://", options: .regularExpression) {
            domain = String(domain[schemeRange.upperBound...])
        }

        // Remove userinfo (user:pass@) if present
        if let atIndex = domain.firstIndex(of: "@") {
            domain = String(domain[domain.index(after: atIndex)...])
        }

        // Remove port number if present (e.g., :443, :8080)
        if let colonIndex = domain.firstIndex(of: ":") {
            domain = String(domain[..<colonIndex])
        }

        // Remove path and query string
        if let slashIndex = domain.firstIndex(of: "/") {
            domain = String(domain[..<slashIndex])
        }
        if let queryIndex = domain.firstIndex(of: "?") {
            domain = String(domain[..<queryIndex])
        }

        // A wildcard ("*.example.com") keeps its "*." and is cleaned like a name after it. The
        // suffix needs two labels, so "*.com" cleans to nothing rather than to the TLD.
        // ".example.com", the form versions before 6.0 took for a name and every name under
        // it, means the same wildcard (`LeadingDotMigration`); kept as is it would never resolve.
        let isWildcard = domain.hasPrefix(WildcardDomain.prefix) || domain.hasPrefix(".")
        if domain.hasPrefix(WildcardDomain.prefix) { domain.removeFirst(WildcardDomain.prefix.count) }
        else if isWildcard { domain = String(domain.drop { $0 == "." }) }

        // Reject characters that are invalid in domain names (prevents shell injection)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-"))
        domain = String(domain.unicodeScalars.filter { allowed.contains($0) })

        guard isWildcard else { return domain.lowercased() }
        return WildcardDomain.normalizedSuffix(domain).map(WildcardDomain.entry(for:)) ?? ""
    }
    
    /// The value an add to `list` would save, or why it saves nothing. It does not look at
    /// the lists (the duplicate check is `addDomain`'s), so the control socket can answer a
    /// bad value at once, without waiting for a running route operation.
    nonisolated func checkDomainInput(_ input: String, list: DomainList) -> Result<CheckedDomainInput, AddDomainError> {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        switch list {
        case .bypass:
            // cleanDomain cuts at the first "/" as if it were a URL path, so "10.0.0.0/24"
            // would be saved as the one host 10.0.0.0.
            if Self.looksLikeIPRange(trimmed) {
                return .failure(.rangeOnBypassList(input: trimmed))
            }
        case .vpnOnly:
            if trimmed.contains("/") {
                if isValidCIDR(trimmed) {
                    return .success(CheckedDomainInput(value: trimmed, isCIDR: true))
                }
                return .failure(isCIDRWithPrefixZeroOrOne(trimmed)
                                ? .catchAllRange(input: trimmed)
                                : .malformedRange(input: trimmed))
            }
        }
        let cleaned = cleanDomain(trimmed)
        guard !cleaned.isEmpty else { return .failure(.empty(input: trimmed)) }
        return .success(CheckedDomainInput(value: cleaned, isCIDR: false))
    }

    /// An address, then a "/", with no scheme in front: "10.0.0.0/24", "10.0.0/8",
    /// "10.0.0.0 /24", or an IPv6 range such as "2001:db8::/32" (hex digits with at least
    /// two colons). A pasted link ("https://10.0.0.1/admin", "example.com/page",
    /// "example.com:8080/page") is not a range.
    nonisolated static func looksLikeIPRange(_ s: String) -> Bool {
        guard !s.contains("://"), let slash = s.firstIndex(of: "/") else { return false }
        let head = s[..<slash].trimmingCharacters(in: .whitespaces)
        guard !head.isEmpty else { return false }
        if head.allSatisfy({ $0 == "." || ("0"..."9").contains($0) }) { return true }
        return head.filter { $0 == ":" }.count >= 2 && head.allSatisfy { $0 == ":" || $0 == "." || $0.isHexDigit }
    }

    /// "a.b.c.d/0" or "a.b.c.d/1": a well-formed CIDR the app refuses to install, so it gets
    /// its own message rather than "malformed".
    nonisolated func isCIDRWithPrefixZeroOrOne(_ s: String) -> Bool {
        let parts = s.components(separatedBy: "/")
        guard parts.count == 2, isValidIP(parts[0]), let bits = Int(parts[1]) else { return false }
        return bits == 0 || bits == 1
    }

    nonisolated func isValidIP(_ string: String) -> Bool { Self.isValidIP(string) }

    nonisolated static func isValidIP(_ string: String) -> Bool {
        let parts = string.components(separatedBy: ".")
        guard parts.count == 4 else { return false }
        return parts.allSatisfy {
            guard let num = Int($0), num >= 0, num <= 255 else { return false }
            // Reject leading zeros (e.g., "010") — route interprets them as octal
            return String(num) == $0
        }
    }

    /// Validate CIDR notation (e.g., "192.168.1.0/24")
    /// Rejects /0 and /1, which collide with full-tunnel VPN catch-alls.
    nonisolated func isValidCIDR(_ string: String) -> Bool { Self.isValidCIDR(string) }

    nonisolated static func isValidCIDR(_ string: String) -> Bool {
        let parts = string.components(separatedBy: "/")
        guard parts.count == 2,
              isValidIP(parts[0]),
              let mask = Int(parts[1]),
              mask >= 2 && mask <= 32 else {
            return false
        }
        return true
    }
    
    /// One shared timestamp formatter — allocating a fresh `ISO8601DateFormatter`
    /// per log line is measurably expensive and this is a hot path (hundreds of
    /// lines per apply/refresh).
    private static let logFormatter = ISO8601DateFormatter()

    /// Owner-only log file under the per-user, `0700`-protected `~/Library/Logs`
    /// (never the world-writable, symlink-plantable `/tmp`). Computed once.
    private lazy var logFileURL: URL? = {
        guard let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent("Logs/VPNBypass", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        return dir.appendingPathComponent("vpnbypass.log")
    }()

    /// Persistent append handle so we don't open/seek/close on every line.
    /// Safe to cache: `RouteManager` is `@MainActor`, so `log()` is serialized.
    private var logFileHandle: FileHandle?

    /// A detection line that every status pass would repeat while nothing changes.
    enum RepeatingLine: Hashable {
        /// "VPN process hint: …"
        case processHint
        /// "VPN candidates (none matched): …"
        case unmatchedCandidates
    }

    /// The last line logged for each `RepeatingLine`.
    private var lastRepeatingLines: [RepeatingLine: String] = [:]

    /// Logs `message` only when it differs from the last one logged for `line`. The status
    /// timer runs every 30 s, and two such lines a pass pushed every useful line out of the
    /// 200 kept in about 50 minutes. Nil means the condition is gone: nothing is logged, and
    /// the next line for `line` logs again even when it is the same as before.
    func logWhenChanged(_ line: RepeatingLine, _ message: String?) {
        guard let message else {
            lastRepeatingLines[line] = nil
            return
        }
        guard lastRepeatingLines[line] != message else { return }
        lastRepeatingLines[line] = message
        log(.info, message)
    }

    func log(_ level: LogEntry.LogLevel, _ message: String) {
        let source: LogSource = ControlOrigin.logSource
        let entry = LogEntry(timestamp: Date(), level: level, message: message, source: source)
        recentLogs.insert(entry, at: 0)
        if recentLogs.count > 200 {
            recentLogs.removeLast()
        }

        // Log to file (owner-only, never following a planted symlink).
        guard let url = logFileURL,
              let data = "[\(Self.logFormatter.string(from: entry.timestamp))] [\(level.rawValue)] \(message)\(source.fileSuffix)\n".data(using: .utf8)
        else { return }

        if logFileHandle == nil {
            let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0o600)
            if fd >= 0 {
                logFileHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            }
        }
        guard let handle = logFileHandle else { return }
        do {
            try handle.write(contentsOf: data)
        } catch {
            // Handle went stale (file rotated/deleted) — drop it; the next call reopens.
            try? handle.close()
            logFileHandle = nil
        }
    }
}

// MARK: - Adding to the Bypass and VPN Only lists

/// The two lists a domain can be added to. The raw values are the control socket's `list=`.
enum DomainList: String {
    case bypass
    case vpnOnly

    /// The list's name as the settings window shows it, in the app's language. `bundle`
    /// holds the translations; tests pass one language's folder.
    func displayName(in bundle: Bundle = .main) -> String {
        switch self {
        case .bypass: return String(localized: "Bypass", bundle: bundle)
        case .vpnOnly: return String(localized: "VPN Only", bundle: bundle)
        }
    }
}

/// What `RouteManager.checkDomainInput` would save.
struct CheckedDomainInput: Equatable {
    let value: String
    let isCIDR: Bool
}

/// Why an add to the Bypass or VPN Only list saved nothing.
enum AddDomainError: Error, Equatable {
    /// Nothing a domain name can use is left after cleaning ("   ", "!!!").
    case empty(input: String)
    /// An IP range on the Bypass list, which takes names only.
    case rangeOnBypassList(input: String)
    /// A value with "/" on the VPN Only list that is not a.b.c.d/n with n from 2 to 32.
    case malformedRange(input: String)
    /// a.b.c.d/0 or /1, which collide with a full-tunnel VPN's own catch-all routes.
    case catchAllRange(input: String)
    /// The cleaned value is already on the list.
    case alreadyListed(value: String, list: DomainList)
    /// A service has the cleaned value as its name, so the entry's routes would share its
    /// source (see `ServiceNameClash`).
    case nameTakenByService(value: String, service: String)
    /// Custom mode's quick-add: a rule with the same pattern is already on the list, on
    /// `route`. On another route it matches first, so a Direct rule after it would do nothing.
    /// `vpnName` names the primary-VPN route as the Rules page does.
    case ruleExists(value: String, route: Route, vpnName: String?)
    /// Custom mode's quick-add: the Direct route is switched off, and the compiler skips rules
    /// on a route that is off, so a rule there would route nothing.
    case directRouteOff(value: String)

    /// One line for under the add field, in the user's words and the app's language.
    var message: String { message(in: .main) }

    func message(in bundle: Bundle) -> String {
        switch self {
        case .empty(let input):
            return input.isEmpty
                ? String(localized: "Type a domain first.", bundle: bundle)
                : String(localized: "\u{201C}\(input)\u{201D} is not a domain name.", bundle: bundle)
        case .rangeOnBypassList(let input):
            // The VPN Only list would send the range through the VPN, the opposite of
            // what the user asked, so only the Custom rule is named.
            return String(localized: "\(input) is an IP range. The Bypass list takes domains; to send a range around the VPN, add it as a rule on the Direct route in Custom mode.", bundle: bundle)
        case .malformedRange(let input):
            return String(localized: "\(input) is not an IP range the app can route. Write it as 10.0.0.0/24, with a prefix from /2 to /32.", bundle: bundle)
        case .catchAllRange(let input):
            return String(localized: "\(input) would clash with the VPN's own catch-all routes. Use a prefix from /2 to /32.", bundle: bundle)
        case .alreadyListed(let value, let list):
            return String(localized: "\(value) is already on your \(list.displayName(in: bundle)) list.", bundle: bundle)
        case .nameTakenByService(_, let service):
            return String(localized: "\u{201C}\(service)\u{201D} is the name of a service, and the two would share routes. Add a different domain.", bundle: bundle)
        case .ruleExists(let value, let route, let vpnName):
            let routeName = route.friendlyName(vpnName: vpnName, in: bundle)
            return route.egress == .direct
                ? String(localized: "\(value) already has a rule on the \(routeName) route.", bundle: bundle)
                : String(localized: "\(value) already has a rule on the \(routeName) route, and the first matching rule wins. To send it direct, change that rule's route on the Rules page.", bundle: bundle)
        case .directRouteOff(let value):
            return String(localized: "The Direct route is off, so a rule for \(value) would route nothing. Turn it on in Routes first.", bundle: bundle)
        }
    }
}

/// What an add to the Bypass or VPN Only list saved.
struct AddedDomain: Equatable {
    let entry: DomainEntry
    let list: DomainList
    /// What the user typed, when cleaning changed more than letter case: a pasted link, a
    /// port, a user name. nil when the entry is what they typed.
    let rewrittenFrom: String?
    /// Custom mode: where the Direct rule went, in place of a list.
    let rulePlace: RulePlace?

    init(entry: DomainEntry, list: DomainList, typed: String) {
        self.entry = entry
        self.list = list
        rewrittenFrom = typed.lowercased() == entry.domain ? nil : typed
        rulePlace = nil
    }

    /// Custom mode's add: a rule to the Direct route, at `place`.
    init(rule: Rule, typed: String, place: RulePlace) {
        entry = DomainEntry(domain: rule.pattern)
        list = .bypass
        rewrittenFrom = typed.lowercased() == rule.pattern ? nil : typed
        rulePlace = place
    }

    /// One line for under the add field, in the app's language.
    var message: String { message(in: .main) }

    func message(in bundle: Bundle) -> String {
        if let place = rulePlace { return place.message(in: bundle) }
        let listName = list.displayName(in: bundle)
        if entry.isCIDR {
            return String(localized: "Added the range \(entry.domain) to your \(listName) list.", bundle: bundle)
        }
        if entry.isWildcard {
            return String(localized: "Added \(entry.domain) to your \(listName) list. Each name under it is routed as it is looked up.", bundle: bundle)
        }
        guard let typed = rewrittenFrom else {
            return String(localized: "Added \(entry.domain) to your \(listName) list.", bundle: bundle)
        }
        if typed.contains("://") {
            return String(localized: "Added \(entry.domain), from the link you pasted.", bundle: bundle)
        }
        return String(localized: "Added \(entry.domain), cleaned up from \u{201C}\(typed)\u{201D}.", bundle: bundle)
    }
}

/// Where a rule sits among the rules, as the Rules page lists them (by order, from 1), and
/// the first rule above it that already matches what it matches. The first matching rule
/// wins, so a rule added last can do nothing for a name an earlier rule claims.
struct RulePlace: Equatable {
    let number: Int
    /// The earlier rule that matches first, nil when none does.
    let matchedFirstBy: Int?

    init(number: Int, matchedFirstBy: Int?) {
        self.number = number
        self.matchedFirstBy = matchedFirstBy
    }

    /// `rule`'s place in `rules`. Only an earlier rule that routes counts: switched on, on a
    /// route that is on, as the compiler reads them.
    init(of rule: Rule, in rules: [Rule], routes: [Route], services: [ServiceEntry]) {
        let sorted = rules.sorted { $0.order < $1.order }
        let index = sorted.firstIndex { $0.id == rule.id } ?? sorted.count
        number = index + 1
        let routesOn = Set(routes.filter(\.enabled).map(\.id))
        matchedFirstBy = sorted.prefix(index).firstIndex { earlier in
            earlier.enabled && routesOn.contains(earlier.routeId)
                && Self.covers(earlier, rule, services: services)
        }.map { $0 + 1 }
    }

    /// `earlier` matches what `rule` matches, all of it, before `rule` is reached.
    static func covers(_ earlier: Rule, _ rule: Rule, services: [ServiceEntry]) -> Bool {
        switch (earlier.matchType, rule.matchType) {
        case (.domain, .domain):
            return earlier.pattern.caseInsensitiveCompare(rule.pattern) == .orderedSame
        case (.suffix, .domain), (.suffix, .suffix):
            return RuleResolver.domainMatchesSuffix(rule.pattern, suffix: earlier.pattern)
        case (.service, .domain):
            guard let service = services.first(where: { $0.id == earlier.pattern }) else { return false }
            return service.domains.contains { RouteManager.entry($0, holds: rule.pattern) }
        case (.ip, .domain):
            return earlier.pattern == rule.pattern
        case (.cidr, .domain):
            return RuleResolver.ipv4(rule.pattern, inCIDR: earlier.pattern)
        case (.ip, .cidr):
            // Only a /32 of the same address: both compile to that one host route.
            return contains("\(earlier.pattern)/32", rule.pattern)
        case (.cidr, .cidr):
            return contains(earlier.pattern, rule.pattern)
        case (.service, .cidr):
            // A service rule routes its ranges too, and a range inside one of them is claimed first.
            guard let service = services.first(where: { $0.id == earlier.pattern }) else { return false }
            return service.ipRanges.contains { contains($0, rule.pattern) }
        default:
            return false
        }
    }

    /// Whether the range `outer` holds all of the range `inner`.
    static func contains(_ outer: String, _ inner: String) -> Bool {
        let mine = inner.split(separator: "/"), theirs = outer.split(separator: "/")
        guard mine.count == 2, theirs.count == 2, let bits = Int(mine[1]), let theirBits = Int(theirs[1]) else { return false }
        return theirBits <= bits && RuleResolver.ipv4(String(mine[0]), inCIDR: outer)
    }

    func message(in bundle: Bundle = .main) -> String {
        guard let first = matchedFirstBy else {
            return String(localized: "Added as rule \(number), to the Direct route.", bundle: bundle)
        }
        return String(localized: "Added as rule \(number); rule \(first) matches first.", bundle: bundle)
    }
}

// MARK: - Profiles per network

extension RouteManager {
    /// The network the Mac is on: the physical router's address, its MAC from the ARP table
    /// and the kind of interface it was learned on. Nil while any of them is missing.
    func detectNetworkIdentity() async -> NetworkIdentity? {
        await readNetworkIdentity().network
    }

    /// `detectNetworkIdentity` with the interface that read went through. The caller keeps
    /// the interface of its own read: `currentNetworkInterface` may already hold another
    /// read's by the time it looks, since this suspends.
    private func readNetworkIdentity() async -> (network: NetworkIdentity?, interface: String?) {
        // A test sets the interface itself, with `currentNetworkInterface`.
        if let override = detectNetworkIdentityOverrideForTests { return (await override(), currentNetworkInterface) }
        guard let gateway = localGateway,
              let result = await runProcessAsync("/usr/sbin/arp", arguments: ["-n", gateway], timeout: 3.0),
              let entry = NetworkIdentity.parseARP(result.output, gateway: gateway) else {
            currentNetworkInterface = nil
            return (nil, nil)
        }
        currentNetworkInterface = entry.interface
        let kind = await withCheckedContinuation { continuation in
            vpnBypassProcessQueue.async {
                continuation.resume(returning: NetworkIdentity.kind(ofInterface: entry.interface))
            }
        }
        return (NetworkIdentity(gateway: gateway, routerMAC: entry.mac, kind: kind), entry.interface)
    }

    /// Reads the network, and switches profile when it belongs to another one. Run on every
    /// status pass, after the gateway is detected.
    func updateNetworkProfile(justConnected: Bool = false) async {
        let previous = currentNetwork
        let (network, interface) = await readNetworkIdentity()
        if currentNetwork != network { currentNetwork = network }
        if networkChangeNoted {
            networkChangeNoted = false
            if let network, network == previous {
                await recheckNetworkWhenARPRefreshes(network, interface: interface)
            }
        }
        guard !isConfigLoadFailed, !isShuttingDown,
              let target = NetworkProfiles.switchTarget(for: network, in: config) else { return }
        commitProfileChange(NetworkProfiles.switching(config, to: target), justConnected: justConnected, requested: false)
    }

    /// The path monitor saw the network change: the next profile pass reads the router with
    /// that in mind (`recheckNetworkWhenARPRefreshes`).
    func noteNetworkChange() {
        networkChangeNoted = true
    }

    /// The network changed but the router reads as before. That reading may be the previous
    /// router's ARP entry, still cached, when both networks use one router address: read the
    /// network again as soon as the entry refreshes, so the right profile is in use before the
    /// settle-gated apply after a reconnect runs, instead of on a later 30 s pass.
    private func recheckNetworkWhenARPRefreshes(_ network: NetworkIdentity, interface: String?) async {
        arpRecheckTask?.cancel()
        arpRecheckTask = nil
        // The row of the interface the network was read on: Wi-Fi and Ethernet to one router
        // give two rows with the same address and MAC, and the other one refreshes on its own.
        guard let snapshot = await readARPTable(gateway: network.gateway)
                .first(where: { $0.mac == network.routerMAC && (interface == nil || $0.interface == interface) })
        else { return }
        let started = Date()
        log(.info, "Network changed and the router reads as before: reading it again once its ARP entry refreshes")
        arpRecheckTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(NetworkProfiles.arpRecheckPoll * 1_000_000_000))
                guard !Task.isCancelled, let self, !self.isShuttingDown else { return }
                let elapsed = Date().timeIntervalSince(started)
                let now = await self.readARPTable(gateway: network.gateway)
                    .first(where: { $0.interface == snapshot.interface })
                if NetworkProfiles.arpEntryRefreshed(snapshot: snapshot, now: now, elapsed: elapsed) {
                    self.arpRecheckTask = nil
                    await self.updateNetworkProfile()
                    return
                }
                if elapsed >= NetworkProfiles.arpRecheckLimit {
                    self.arpRecheckTask = nil
                    return
                }
            }
        }
    }

    /// The gateway's rows of the ARP table, with the time each has left.
    private func readARPTable(gateway: String) async -> [NetworkIdentity.ARPEntry] {
        let output: String?
        if let override = readARPTableOverrideForTests {
            output = await override()
        } else {
            output = await runProcessAsync("/usr/sbin/arp", arguments: ["-a", "-n", "-l"], timeout: 3.0)
                .flatMap { $0.exitCode == 0 ? $0.output : nil }
        }
        return output.map { NetworkIdentity.parseARPTable($0, gateway: gateway) } ?? []
    }

    /// At launch: reads the network and puts its profile in use without an apply of its own,
    /// since the startup apply that follows applies the lists in use.
    func selectNetworkProfileBeforeStartupApply() async {
        let network = await detectNetworkIdentity()
        if currentNetwork != network { currentNetwork = network }
        guard !isConfigLoadFailed, let target = NetworkProfiles.switchTarget(for: network, in: config) else { return }
        let fromName = profileName(config.activeProfileId)
        config = NetworkProfiles.switching(config, to: target)
        listsSwitchedSinceCommit = true
        saveConfig()
        log(.info, "Network profile at launch: \(fromName) → \(profileName(config.activeProfileId)), mode \(config.routingMode.displayName), Apps list \(enabledAppsCount) on")
    }

    /// Saves the settings in use as a new profile for this network. False when the network
    /// is not identified or the name is taken.
    @discardableResult
    func createProfile(named name: String) -> Bool {
        guard !isConfigLoadFailed, let network = currentNetwork,
              NetworkProfiles.nameIsFree(name, in: config.profiles) else { return false }
        commitProfileChange(NetworkProfiles.creatingProfile(named: name, for: network, in: config))
        log(.success, "Network profile \(name.trimmingCharacters(in: .whitespacesAndNewlines)) saved for this network")
        return true
    }

    /// Renames profile `id`. False when the name is taken or blank, so the sheet stays open.
    @discardableResult
    func renameProfile(_ id: UUID, to name: String) -> Bool {
        guard !isConfigLoadFailed, let old = config.profiles.first(where: { $0.id == id })?.name,
              NetworkProfiles.nameIsFree(name, in: config.profiles, excluding: id) else { return false }
        commitProfileChange(NetworkProfiles.renaming(id, to: name, in: config))
        log(.info, "Network profile \(old) renamed to \(name.trimmingCharacters(in: .whitespacesAndNewlines))")
        return true
    }

    /// Moves this network to profile `id`, and puts the profile in use.
    func useProfileOnThisNetwork(_ id: UUID) {
        guard !isConfigLoadFailed, let network = currentNetwork else { return }
        var next = NetworkProfiles.addingNetwork(network, to: id, in: config)
        if let target = NetworkProfiles.switchTarget(for: network, in: next) {
            next = NetworkProfiles.switching(next, to: target)
        }
        commitProfileChange(next)
    }

    /// Deletes profile `id`; when it is in use, Other networks' settings are put in use.
    func deleteProfile(_ id: UUID) {
        guard !isConfigLoadFailed, let name = config.profiles.first(where: { $0.id == id })?.name else { return }
        commitProfileChange(NetworkProfiles.removingProfile(id, in: config))
        log(.info, "Network profile \(name) deleted")
    }

    /// Saves `next` and, when the settings in use changed, applies them the way a mode switch
    /// does: through the gate, never into a settle wait, never while paused or with no VPN.
    /// `requested`: by the user, not by a network change.
    private func commitProfileChange(_ next: Config, justConnected: Bool = false, requested: Bool = true) {
        let before = ProfileSettings(capturing: config)
        let fromName = profileName(config.activeProfileId)
        config = next
        let changed = ProfileSettings(capturing: config) != before
        // A warm reconnect re-applies only when the config changed after the last apply.
        if changed {
            configChangedAt = Date()
            listsSwitchedSinceCommit = true
        }
        saveConfig()   // a mode change ends a pause here; the apply below runs instead
        guard changed else { return }
        log(.info, "Network profile: \(fromName) → \(profileName(config.activeProfileId)), mode \(config.routingMode.displayName), Apps list \(enabledAppsCount) on")
        Task {
            await releaseBlocksIfUnwanted()
            await reconcileProxyListeners()
        }
        // A change the user asked for does not carry the lists another network brings: those are
        // auto-apply's to put in.
        if !requested { rebuildIsRequested = false }
        if !requested, let change = pendingModeApply {
            pendingModeApply = SettingsChange(requestedAt: change.requestedAt, withVPN: false)
        }
        // Left to an apply that waits for the router: turning auto-apply off no longer cancels it.
        if requested { missedApply?.automatic = false }
        if NetworkProfiles.applyAction(vpnConnected: isVPNConnected, justConnected: justConnected,
                                       paused: isPaused, settlePending: reconnectSettleTask != nil || missedApplyStands) == .now {
            applyRoutingModeChange()
        }
    }

    /// The Apps list entries that are on, for the profile-switch log (a profile carries its own list).
    private var enabledAppsCount: Int { config.bypassApps.filter(\.enabled).count }

    private func profileName(_ id: UUID?) -> String {
        id.flatMap { id in config.profiles.first { $0.id == id }?.name } ?? NetworkProfiles.otherNetworksName()
    }
}

/// Resumes a continuation exactly once, whichever of a result and a cancel comes first, and
/// whether or not the continuation is installed yet.
private final class ResumeOnce<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    private var early: T?
    private var done = false

    func install(_ continuation: CheckedContinuation<T, Never>) {
        lock.lock()
        if done, let early {
            self.early = nil
            lock.unlock()
            continuation.resume(returning: early)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func resume(_ value: T) {
        lock.lock()
        guard !done else { lock.unlock(); return }
        done = true
        guard let continuation else { early = value; lock.unlock(); return }
        self.continuation = nil
        lock.unlock()
        continuation.resume(returning: value)
    }
}

/// The "Multiple tunnels up" line. The status pass runs every 30 seconds, and logging the line
/// each time filled the log window with it; it is logged when the tunnels, the chosen one or
/// whether it carries the traffic change, and again after a pass with fewer than two.
struct MultiTunnelNotice: Equatable {
    private var last: [String]?

    /// The line to log for this pass, or nil when it says what the last one said. `tunnels`
    /// is empty when fewer than two are up.
    mutating func line(tunnels: [String], selected: String?, carriesTraffic: Bool) -> String? {
        guard let selected, !tunnels.isEmpty else {
            last = nil
            return nil
        }
        let key = tunnels.sorted() + ["→", selected, carriesTraffic ? "carries" : "-"]
        guard key != last else { return nil }
        last = key
        return "Multiple tunnels up (\(tunnels.joined(separator: ", "))) — using \(selected)"
            + (carriesTraffic ? " (carries the traffic)" : "")
    }
}
