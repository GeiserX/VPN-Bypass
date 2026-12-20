// ClassicControl.swift
// The control-socket verbs for the Bypass and VPN Only modes: the two domain lists,
// the services, the kernel routes the app has installed, the refresh actions and the
// log. CommandRouter (pure, config in, config out) covers the Custom-mode routes and
// rules; these verbs need live RouteManager state instead, so they live here and
// ControlSurface dispatches to them before falling through to CommandRouter.
//
// Every mutation calls the SAME RouteManager method the GUI button calls
// (addDomain, toggleService, removeAllRoutes, ...). Nothing here applies routes on its
// own: a full re-apply writes hundreds of kernel routes at once, which is exactly the
// burst that knocked GlobalProtect down before 4.8.5. Some GUI methods return silently
// on bad input, so those verbs validate first and answer with an error code; domain.add
// maps the result addDomain / addInverseDomain return.
//
// Never logs an argument value: only the verb, the same rule as ControlSurface.

import Foundation

// MARK: - Wire DTOs

/// One entry of the Bypass list or the VPN Only list.
public struct ControlDomain: Codable, Equatable, Sendable {
    public var id: UUID
    public var domain: String
    public var enabled: Bool
    /// "bypass" or "vpnOnly".
    public var list: String
    public var isCIDR: Bool
    public var isWildcard: Bool

    init(_ entry: DomainEntry, list: ClassicControl.DomainList) {
        id = entry.id
        domain = entry.domain
        enabled = entry.enabled
        self.list = list.rawValue
        isCIDR = entry.isCIDR
        isWildcard = entry.isWildcard
    }
}

/// A service (built-in or custom). `domains`/`ipRanges` are only filled for
/// `service.list id=<id>`; the list form carries the counts alone.
public struct ControlService: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var enabled: Bool
    public var isCustom: Bool
    public var domainCount: Int
    public var ipRangeCount: Int
    public var domains: [String]? = nil
    public var ipRanges: [String]? = nil

    init(_ service: ServiceEntry, detail: Bool = false) {
        id = service.id
        name = service.name
        enabled = service.enabled
        isCustom = service.isCustom
        domainCount = service.domains.count
        ipRangeCount = service.ipRanges.count
        if detail {
            domains = service.domains
            ipRanges = service.ipRanges
        }
    }
}

/// One entry of Bypass mode's Apps list. `servedBy` says whether per-app routing carries it
/// now (`perAppEngine`) or not (`none`, with `inactiveReason`), as for a process rule.
public struct ControlApp: Codable, Equatable, Sendable {
    public var id: UUID
    /// The app's signing identifier, or an executable name.
    public var pattern: String
    public var name: String?
    public var enabled: Bool
    public var servedBy: RuleServedBy? = nil
    public var inactiveReason: String? = nil
    /// Routes method: whether a matching process is running now.
    public var running: Bool? = nil
    /// Routes method: addresses currently routed around the VPN for this app.
    public var routedAddresses: Int? = nil
    /// Routes method, while it runs: its processes, the connections they hold, and how many of
    /// those another app's transparent proxy carries.
    public var processes: Int? = nil
    public var connections: Int? = nil
    public var proxied: Int? = nil

    init(_ app: BypassApp, engine: FlowEngineState, listIsLive: Bool, turnedDown: Bool = false,
         running: Bool? = nil, routedAddresses: Int? = nil, counts: AppRoutesRuleCount? = nil) {
        id = app.id
        pattern = app.pattern
        name = app.name
        enabled = app.enabled
        let serving = BypassAppServing.serving(app, engine: engine, listIsLive: listIsLive, turnedDown: turnedDown)
        servedBy = serving.servedBy
        inactiveReason = serving.reason?.rawValue
        self.running = running
        self.routedAddresses = routedAddresses
        processes = counts?.processes
        connections = counts?.connections
        proxied = counts?.proxied
    }

    /// A `servedBy` this build does not know decodes as nil (`SanitizedRule`).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        pattern = try c.decode(String.self, forKey: .pattern)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        enabled = try c.decode(Bool.self, forKey: .enabled)
        servedBy = RuleServedBy.lenient(c, forKey: .servedBy)
        inactiveReason = try c.decodeIfPresent(String.self, forKey: .inactiveReason)
        running = try c.decodeIfPresent(Bool.self, forKey: .running)
        routedAddresses = try c.decodeIfPresent(Int.self, forKey: .routedAddresses)
        processes = try c.decodeIfPresent(Int.self, forKey: .processes)
        connections = try c.decodeIfPresent(Int.self, forKey: .connections)
        proxied = try c.decodeIfPresent(Int.self, forKey: .proxied)
    }
}

/// A kernel route VPN Bypass has installed (RouteManager.activeRoutes).
public struct ControlActiveRoute: Codable, Equatable, Sendable {
    public var destination: String
    public var gateway: String
    /// The domain or service name the route was installed for.
    public var source: String
}

/// One line of the in-app log, newest first in `logs`.
public struct ControlLogEntry: Codable, Equatable, Sendable {
    /// ISO 8601, UTC.
    public var time: String
    /// "INFO", "SUCCESS", "WARNING" or "ERROR".
    public var level: String
    public var message: String
}

// MARK: - Verbs

@MainActor
enum ClassicControl {

    typealias DomainList = VPNBypassCore.DomainList

    /// Verbs this file answers. Anything else goes on to CommandRouter.
    static let verbs: Set<String> = [
        "domain.list", "domain.add", "domain.rm", "domain.enable", "domain.disable",
        "service.list", "service.enable", "service.disable",
        "routes.active", "routes.clear", "refresh", "dns.refresh", "logs",
        "pause", "resume",
        "app.list", "app.add", "app.rm", "app.enable", "app.disable",
    ]

    /// How long a domain/service mutation waits for a running route operation to finish.
    /// The GUI disables these controls while one runs, because the RouteManager method
    /// would then only save the config and leave the kernel for the next apply. Past the
    /// wait the method runs anyway, with that same config-only outcome.
    static var busyWait: TimeInterval = 30

    /// Whether a route operation holds the gate. A seam so a test can hold it; the app
    /// never changes it.
    static var routeOperationRunning: @MainActor () -> Bool = { RouteManager.shared.isApplyingRoutes }

    /// Answers a request for one of `verbs`, or returns nil so the caller falls through
    /// to CommandRouter. The caller has already checked the envelope version.
    static func handle(_ request: ControlRequest) async -> ControlResponse? {
        guard verbs.contains(request.cmd) else { return nil }
        let args = request.args ?? [:]
        let response: ControlResponse
        switch request.cmd {
        case "domain.list": response = domainList(args)
        case "domain.add": response = await domainAdd(args)
        case "domain.rm": response = await domainRemove(args)
        case "domain.enable": response = await domainSetEnabled(args, enabled: true)
        case "domain.disable": response = await domainSetEnabled(args, enabled: false)
        case "service.list": response = serviceList(args)
        case "service.enable": response = await serviceSetEnabled(args, enabled: true)
        case "service.disable": response = await serviceSetEnabled(args, enabled: false)
        case "routes.active": response = activeRoutes(args)
        case "routes.clear": response = await clearRoutes()
        case "refresh": response = refresh()
        case "dns.refresh": response = dnsRefresh()
        case "logs": response = logs(args)
        case "pause": response = await pause(args)
        case "resume": response = resume()
        case "app.list": response = appList()
        case "app.add": response = appAdd(args)
        case "app.rm": response = appRemove(args)
        case "app.enable": response = appSetEnabled(args, enabled: true)
        case "app.disable": response = appSetEnabled(args, enabled: false)
        default: return nil
        }
        if response.ok, CommandRouter.isMutating(request.cmd) {
            // The row's "via the command line" tag says where it came from (ControlOrigin).
            RouteManager.shared.log(.info, "Control: '\(request.cmd)' applied")
        }
        return response
    }

    // MARK: - domain.*

    private static func domainList(_ args: [String: String]) -> ControlResponse {
        let rm = RouteManager.shared
        let lists: [DomainList]
        switch parseList(args) {
        case .failure(let e): return e.response
        case .success(let list): lists = list.map { [$0] } ?? [.bypass, .vpnOnly]
        }
        let domains = lists.flatMap { list in entries(list, rm).map { ControlDomain($0, list: list) } }
        return ok(ControlResult(domains: domains))
    }

    private static func domainAdd(_ args: [String: String]) async -> ControlResponse {
        let rm = RouteManager.shared
        let list: DomainList
        switch parseList(args) {
        case .failure(let e): return e.response
        case .success(let l): list = l ?? .bypass
        }
        guard let raw = args["domain"] else {
            return fail("invalid_args", "domain is required")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        // The same check addDomain / addInverseDomain run, done before the wait so a bad
        // value is answered at once.
        if case .failure(let error) = rm.checkDomainInput(trimmed, list: list) {
            return fail(error)
        }

        // Only what depends on the lists waits for a running route operation.
        await waitForRouteIdle()
        let outcome: Result<AddedDomain, AddDomainError>
        switch list {
        case .bypass: outcome = rm.addDomain(trimmed)
        case .vpnOnly: outcome = rm.addInverseDomain(trimmed)
        }
        switch outcome {
        case .failure(let error): return fail(error)
        case .success(let added): return ok(ControlResult(domains: [ControlDomain(added.entry, list: list)]))
        }
    }

    /// The socket's code and message for a refused add. The GUI shows `error.message`
    /// instead; the decision behind both is the same.
    private static func fail(_ error: AddDomainError) -> ControlResponse {
        switch error {
        case .empty:
            return fail("invalid_args", "domain is empty after cleaning")
        case .rangeOnBypassList:
            return fail("invalid_args", "the bypass list takes a domain name, not a CIDR (to send a range around the VPN, use rule.add match=cidr with the Direct route, in custom mode)")
        case .malformedRange:
            return fail("invalid_args", "malformed CIDR (expected a.b.c.d/n with n from 2 to 32)")
        case .catchAllRange:
            return fail("invalid_args", "CIDR /0 and /1 cannot be installed as routes")
        case .alreadyListed(let value, let list):
            return fail("already_exists", "\(value) is already on the \(list.rawValue) list")
        case .nameTakenByService(let value, let service):
            return fail("already_exists", "\(value) is the name of the service \(service); routes are tracked by name, so the bypass list cannot take it")
        case .ruleExists(let value, let route, _):
            // Only Custom mode's quick-add returns this; domain.add never does.
            return fail("already_exists", "\(value) already has a rule on the route \(route.name)")
        case .directRouteOff(let value):
            // Only Custom mode's quick-add returns this; domain.add never does.
            return fail("invalid_args", "the Direct route is disabled, so a rule for \(value) would route nothing")
        }
    }

    private static func domainRemove(_ args: [String: String]) async -> ControlResponse {
        let rm = RouteManager.shared
        let target: DomainTarget
        switch parseTarget(args, rm) {
        case .failure(let e): return e.response
        case .success(let t): target = t
        }
        await waitForRouteIdle()
        let entry: DomainEntry, list: DomainList
        switch findDomain(target, rm) {
        case .failure(let e): return e.response
        case .success(let found): (entry, list) = found
        }
        let cleanup: Task<Void, Never>?
        switch list {
        case .bypass: cleanup = rm.removeDomain(entry)
        case .vpnOnly: cleanup = rm.removeInverseDomain(entry)
        }
        // When the method removes routes first, the config change lands after them; wait,
        // so a domain.list sent right after this answer no longer shows the entry.
        await cleanup?.value
        return ok(ControlResult(message: "domain removed"))
    }

    private static func domainSetEnabled(_ args: [String: String], enabled: Bool) async -> ControlResponse {
        let rm = RouteManager.shared
        let target: DomainTarget
        switch parseTarget(args, rm) {
        case .failure(let e): return e.response
        case .success(let t): target = t
        }
        await waitForRouteIdle()
        let entry: DomainEntry, list: DomainList
        switch findDomain(target, rm) {
        case .failure(let e): return e.response
        case .success(let found): (entry, list) = found
        }
        if entry.enabled != enabled {
            switch list {
            case .bypass: rm.toggleDomain(entry.id)
            case .vpnOnly: rm.toggleInverseDomain(entry.id)
            }
        }
        let after = entries(list, rm).first(where: { $0.id == entry.id }) ?? entry
        return ok(ControlResult(domains: [ControlDomain(after, list: list)]))
    }

    // MARK: - app.*

    /// The state the rows report: the live engine's. A seam so a test can set it.
    static var engineState: @MainActor () -> FlowEngineState = { PerAppSwitch.shared.servingState }

    /// The teams of the processes that own the live tunnels, as the active method's policy
    /// declines them. A seam so a test can set them.
    static var declinedTeams: @MainActor () -> [String] = { PerAppSwitch.shared.declinedTeams }

    /// An entry as a reply carries it, with whether per-app routing turns it down.
    private static func control(_ app: BypassApp, config: RouteManager.Config) -> ControlApp {
        var running: Bool?
        var routedAddresses: Int?
        var counts: AppRoutesRuleCount?
        if config.flowEngine.method == .routes {
            let ruleID = app.id.uuidString
            if let ruleCount = PerAppSwitch.shared.routesStatus()?.rules?.first(where: { $0.ruleId == ruleID }) {
                running = ruleCount.running
                routedAddresses = ruleCount.addresses
                counts = ruleCount
            } else {
                routedAddresses = PerAppSwitch.shared.routedCount(ruleID: ruleID)
            }
        }
        return ControlApp(app, engine: engineState(), listIsLive: BypassAppServing.listIsLive(config),
                          turnedDown: BypassApps.isTurnedDown(app, declinedTeams: declinedTeams()),
                          running: running, routedAddresses: routedAddresses, counts: counts)
    }

    private static func appList() -> ControlResponse {
        let config = RouteManager.shared.config
        return ok(ControlResult(apps: config.bypassApps.map { control($0, config: config) }))
    }

    /// `app.add pattern=<bundle id or executable name>`. The list holds apps, not routes, so it
    /// needs no wait for a route operation; per-app routing reads it on its next push.
    private static func appAdd(_ args: [String: String]) -> ControlResponse {
        guard let pattern = args["pattern"], !pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return fail("invalid_args", "pattern is required (an app's bundle id, or an executable name)")
        }
        let rm = RouteManager.shared
        switch rm.addBypassApp(pattern) {
        case .failure(let error):
            return fail(error.code, error.message)
        case .success(let app):
            let control = control(app, config: rm.config)
            var message: String?
            if control.servedBy != .perAppEngine {
                message = "saved; " + BypassAppServing.inactiveNote(reason: control.inactiveReason)
            }
            return ok(ControlResult(message: message, apps: [control]))
        }
    }

    struct AppTargetError: Error {
        let code: String
        let message: String
    }

    /// The entry `id=<uuid>` or `pattern=<value>` names (its signing id or bundle id).
    private static func appTarget(_ args: [String: String]) -> Result<BypassApp, AppTargetError> {
        let rm = RouteManager.shared
        let id = args["id"], pattern = args["pattern"]
        if id != nil && pattern != nil { return .failure(AppTargetError(code: "invalid_args", message: "give id or pattern, not both")) }
        let target: BypassApp?
        if let id {
            target = UUID(uuidString: id).flatMap { uuid in rm.config.bypassApps.first { $0.id == uuid } }
        } else if let pattern {
            let value = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
            // A bundle id finds its app whatever the case typed, as LaunchServices does when
            // `app.add` stores the case the app is signed with; an executable name matches exactly.
            // Two entries that differ only in case leave the case-insensitive match ambiguous:
            // then only the id can say which one.
            if let exact = rm.config.bypassApps.first(where: { $0.names(value) }) {
                target = exact
            } else if ProcessRule.kind(of: value) == .bundleID {
                let matches = rm.config.bypassApps.filter { app in
                    [app.pattern, app.bundleID].contains { $0?.caseInsensitiveCompare(value) == .orderedSame }
                }
                guard matches.count <= 1 else {
                    return .failure(AppTargetError(code: "ambiguous", message: "more than one app on the list matches; give id"))
                }
                target = matches.first
            } else {
                target = nil
            }
        } else {
            return .failure(AppTargetError(code: "invalid_args", message: "id or pattern is required"))
        }
        guard let target else { return .failure(AppTargetError(code: "not_found", message: "no app on the list matches")) }
        return .success(target)
    }

    /// `app.rm id=<uuid>` or `app.rm pattern=<value>`.
    private static func appRemove(_ args: [String: String]) -> ControlResponse {
        switch appTarget(args) {
        case .failure(let error): return fail(error.code, error.message)
        case .success(let target):
            guard RouteManager.shared.removeBypassApp(target.id) != nil else {
                return fail("not_found", "no app on the list matches")
            }
            return ok(ControlResult(message: "app removed"))
        }
    }

    /// `app.enable` / `app.disable` with `id=<uuid>` or `pattern=<value>`: the row's switch.
    /// Replies with the entry, so the reply says whether per-app routing serves it now.
    private static func appSetEnabled(_ args: [String: String], enabled: Bool) -> ControlResponse {
        switch appTarget(args) {
        case .failure(let error): return fail(error.code, error.message)
        case .success(let target):
            let rm = RouteManager.shared
            rm.setBypassAppEnabled(target.id, enabled)
            let after = rm.config.bypassApps.first { $0.id == target.id } ?? target
            let control = control(after, config: rm.config)
            var message: String?
            if enabled, control.servedBy != .perAppEngine {
                message = BypassAppServing.inactiveNote(reason: control.inactiveReason)
            }
            return ok(ControlResult(message: message, apps: [control]))
        }
    }

    // MARK: - service.*

    private static func serviceList(_ args: [String: String]) -> ControlResponse {
        let services = RouteManager.shared.config.services
        if let id = args["id"] {
            guard let service = services.first(where: { $0.id == id }) else {
                return fail("not_found", "no service with that id")
            }
            return ok(ControlResult(services: [ControlService(service, detail: true)]))
        }
        return ok(ControlResult(services: services.map { ControlService($0) }))
    }

    private static func serviceSetEnabled(_ args: [String: String], enabled: Bool) async -> ControlResponse {
        let rm = RouteManager.shared
        guard let id = args["id"], !id.isEmpty else {
            return fail("invalid_args", "id is required")
        }
        await waitForRouteIdle()
        guard let service = rm.config.services.first(where: { $0.id == id }) else {
            return fail("not_found", "no service with that id")
        }
        if enabled, !service.enabled, let custom = rm.customServiceHolding(nameOf: service) {
            return fail("already_exists", "the custom service \(custom.name) has this service's name; routes are tracked by name, so rename it before turning this service on")
        }
        if service.enabled != enabled {
            rm.toggleService(id)
        }
        let after = rm.config.services.first(where: { $0.id == id }) ?? service
        return ok(ControlResult(services: [ControlService(after)]))
    }

    // MARK: - routes / refresh

    private static func activeRoutes(_ args: [String: String]) -> ControlResponse {
        var routes = RouteManager.shared.activeRoutes
        if let source = args["source"] {
            routes = routes.filter { $0.source.caseInsensitiveCompare(source) == .orderedSame }
        }
        let result = routes.map { ControlActiveRoute(destination: $0.destination, gateway: $0.gateway, source: $0.source) }
        return ok(ControlResult(activeRoutes: result))
    }

    /// The menu's Remove All Routes…, without the question. removeAllRoutes also sweeps destinations pushed to the kernel
    /// but not yet recorded, so count those too; what it could not remove it keeps recorded.
    private static func clearRoutes() async -> ControlResponse {
        let rm = RouteManager.shared
        let before = Set(rm.activeRoutes.map(\.destination)).union(rm.pendingKernelAdds).count
        await rm.removeAllRoutes(releasingBlocklist: true)
        let left = rm.uniqueRouteCount
        let removed = max(0, before - left)
        var message = "removed \(removed) route\(removed == 1 ? "" : "s")"
        if left > 0 {
            message += "; \(left) could not be removed and \(left == 1 ? "is" : "are") still installed"
        }
        // Routes the wildcard forwarder learned just before the clear are taken out in the
        // background, after any route operation running now.
        let strays = rm.wildcards.pendingStrayCount
        if strays > 0 {
            message += "; \(strays) wildcard route\(strays == 1 ? "" : "s") learned just before the clear \(strays == 1 ? "is" : "are") still being removed"
        }
        let exhausted = rm.wildcards.exhaustedStrayCount
        if exhausted > 0 {
            message += "; \(exhausted) wildcard route\(exhausted == 1 ? "" : "s") could not be removed and \(exhausted == 1 ? "is" : "are") left for the next launch"
        }
        return ok(ControlResult(message: message))
    }

    /// The menu's Refresh Routes button, without the user notification.
    private static func refresh() -> ControlResponse {
        let rm = RouteManager.shared
        let helper = HelperManager.shared
        if rm.isPaused { return pausedRefusal() }
        guard helper.isHelperInstalled else {
            return fail("helper_not_ready",
                        "the privileged helper is not ready (\(helper.helperState.statusText)); repair it in Settings > Status")
        }
        Task { await rm.detectAndApplyRoutesAsync(sendNotification: false) }
        return ok(ControlResult(message: "refresh started"))
    }

    private static func pausedRefusal() -> ControlResponse {
        fail("paused", "routing is paused; run vpnb resume to put the routes back")
    }

    // MARK: - pause / resume

    /// `pause [15m|1h|reconnect|resume]` (or `for=<length>`): RouteManager.pause, the same call
    /// as the dropdown's Pause menu. No length means until resumed.
    private static func pause(_ args: [String: String]) async -> ControlResponse {
        let rm = RouteManager.shared
        guard let length = PauseLength.parse(args["for"]) else {
            return fail("invalid_args", "pause takes 15m, 1h, any length up to 24h, reconnect, or nothing for until resumed")
        }
        switch await rm.pause(for: length) {
        case .failure(.blocked(.nothingRouted)):
            return fail("nothing_to_pause", PauseGate.message(.nothingRouted))
        case .failure(.blocked(let blocker)):
            return fail("pause_refused", PauseGate.message(blocker))
        case .failure(.shuttingDown):
            return fail("shutting_down", "the app is quitting")
        case .failure(.configUnreadable):
            return fail("config_unreadable", "config.json could not be read; repair it or import a saved configuration in Settings")
        case .success(let left):
            var message = "paused \(length.logText)"
            if left > 0 {
                message += "; \(left) route\(left == 1 ? "" : "s") could not be removed and \(left == 1 ? "is" : "are") still installed"
            }
            return ok(ControlResult(message: message))
        }
    }

    /// `resume`: RouteManager.resume, the dropdown's Resume button.
    private static func resume() -> ControlResponse {
        let rm = RouteManager.shared
        guard rm.isPaused else { return ok(ControlResult(message: "not paused")) }
        guard rm.resume() else {
            return fail("config_unreadable", "config.json could not be read, so resuming would put nothing back; still paused. Repair it or import a saved configuration in Settings")
        }
        return ok(ControlResult(message: rm.isVPNConnected
            ? "resumed; routes are being applied"
            : "resumed; routes come back when a VPN connects"))
    }

    /// Settings > Refresh DNS now.
    private static func dnsRefresh() -> ControlResponse {
        if RouteManager.shared.isPaused { return pausedRefusal() }
        RouteManager.shared.forceDNSRefresh()
        return ok(ControlResult(message: "DNS refresh started"))
    }

    // MARK: - logs

    private static func logs(_ args: [String: String]) -> ControlResponse {
        var limit = 50
        if let s = args["limit"] {
            guard let n = Int(s), (1...200).contains(n) else {
                return fail("invalid_args", "limit must be an integer from 1 to 200")
            }
            limit = n
        }
        var level: RouteManager.LogEntry.LogLevel?
        if let s = args["level"] {
            guard let l = RouteManager.LogEntry.LogLevel(rawValue: s.uppercased()) else {
                return fail("invalid_args", "level must be info, success, warning or error")
            }
            level = l
        }
        let formatter = ISO8601DateFormatter()   // UTC, "2026-09-30T10:00:00Z"
        let lines = RouteManager.shared.recentLogs   // already newest first
            .filter { level == nil || $0.level == level }
            .prefix(limit)
            .map { ControlLogEntry(time: formatter.string(from: $0.timestamp), level: $0.level.rawValue, message: $0.socketReplyMessage) }
        return ok(ControlResult(logs: Array(lines)))
    }

    // MARK: - Helpers

    private struct VerbError: Error {
        let code: String
        let message: String
        var response: ControlResponse { ControlResponse(ok: false, error: ControlError(code: code, message: message)) }
    }

    private static func ok(_ result: ControlResult) -> ControlResponse {
        ControlResponse(ok: true, result: result)
    }

    private static func fail(_ code: String, _ message: String) -> ControlResponse {
        ControlResponse(ok: false, error: ControlError(code: code, message: message))
    }

    private static func entries(_ list: DomainList, _ rm: RouteManager) -> [DomainEntry] {
        switch list {
        case .bypass: return rm.config.domains
        case .vpnOnly: return rm.config.inverseDomains
        }
    }

    /// `list` absent is `.success(nil)`; an unknown value is invalid_args.
    private static func parseList(_ args: [String: String]) -> Result<DomainList?, VerbError> {
        guard let s = args["list"] else { return .success(nil) }
        guard let list = DomainList(rawValue: s) else {
            return .failure(VerbError(code: "invalid_args", message: "list must be \"bypass\" or \"vpnOnly\""))
        }
        return .success(list)
    }

    /// The target of domain.rm / domain.enable / domain.disable, checked without looking at
    /// the lists: an id, or for each list to search the value an entry there would hold.
    private struct DomainTarget {
        let lists: [DomainList]
        /// nil when the id is malformed: it cannot name an entry, so it ends as not_found.
        let id: UUID?
        /// The lookup key per list, for a domain target. A list whose add would refuse the
        /// value has no key and is not searched.
        let keys: [DomainList: String]
    }

    /// With `list`, only that list is searched. Without it, both are (see `findDomain`).
    private static func parseTarget(_ args: [String: String], _ rm: RouteManager) -> Result<DomainTarget, VerbError> {
        let lists: [DomainList]
        switch parseList(args) {
        case .failure(let e): return .failure(e)
        case .success(let list): lists = list.map { [$0] } ?? [.bypass, .vpnOnly]
        }
        let id = args["id"], raw = args["domain"]
        if id != nil && raw != nil {
            return .failure(VerbError(code: "invalid_args", message: "give id or domain, not both"))
        }
        if let id {
            // A malformed id cannot name an entry: not_found, as for the route verbs.
            return .success(DomainTarget(lists: lists, id: UUID(uuidString: id), keys: [:]))
        }
        guard let raw else {
            return .failure(VerbError(code: "invalid_args", message: "id or domain is required"))
        }
        // An entry holds what domain.add saved, so the value is read by the same rule:
        // checkDomainInput. On the Bypass list a link ("https://example.com/page",
        // "example.com/page") is its host, and a range is refused; on the VPN Only list a
        // value with "/" is a CIDR or refused. Cleaning "10.0.0.0/33" down to "10.0.0.0"
        // would name a different entry, so a refused value never becomes a key.
        var keys: [DomainList: String] = [:]
        var refusal: AddDomainError?
        for list in lists {
            switch rm.checkDomainInput(raw, list: list) {
            case .success(let checked): keys[list] = checked.value
            case .failure(let error): refusal = error
            }
        }
        // Without list=, a link the VPN Only list refuses ("https://example.com",
        // "example.com/page") is still looked up there by its host, so an entry on both
        // lists asks for list= instead of the Bypass one being picked without a word.
        if lists.count == 2, keys[.vpnOnly] == nil, let host = keys[.bypass] {
            keys[.vpnOnly] = host
        }
        if keys.isEmpty, let refusal {
            // Every list refused it. Bypass is checked first, so when both are searched a
            // range gets the VPN Only reason: malformed, or /0 and /1.
            return .failure(lookupError(refusal))
        }
        return .success(DomainTarget(lists: lists.filter { keys[$0] != nil }, id: nil, keys: keys))
    }

    /// A refused lookup value gets domain.add's code and message, except a range on the
    /// Bypass list: that message says how to add the range, which a lookup has no use for.
    private static func lookupError(_ error: AddDomainError) -> VerbError {
        if case .rangeOnBypassList = error {
            return VerbError(code: "invalid_args", message: "the bypass list holds domain names, not a CIDR")
        }
        let refused = fail(error).error
        return VerbError(code: refused?.code ?? "invalid_args", message: refused?.message ?? "")
    }

    /// An id is searched in every list of the target (ids are unique). A domain is too, but a
    /// domain on both lists needs `list` to say which.
    private static func findDomain(_ target: DomainTarget, _ rm: RouteManager) -> Result<(DomainEntry, DomainList), VerbError> {
        var matches: [(DomainEntry, DomainList)] = []
        for list in target.lists {
            let found: DomainEntry?
            if let key = target.keys[list] {
                found = entries(list, rm).first(where: { $0.domain == key })
            } else if let uuid = target.id {
                found = entries(list, rm).first(where: { $0.id == uuid })
            } else {
                found = nil
            }
            if let found { matches.append((found, list)) }
        }
        switch matches.count {
        case 0:
            return .failure(VerbError(code: "not_found", message: "no domain entry matches"))
        case 1:
            return .success(matches[0])
        default:
            return .failure(VerbError(code: "invalid_args",
                                      message: "that domain is on both lists; add list=bypass or list=vpnOnly"))
        }
    }

    private static func waitForRouteIdle() async {
        let deadline = Date().addingTimeInterval(busyWait)
        while routeOperationRunning() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}
