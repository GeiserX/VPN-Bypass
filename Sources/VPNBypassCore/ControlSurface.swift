// ControlSurface.swift
// Wires the transport (ControlSocketServer) to the app's state: it turns one
// decoded ControlRequest into a CommandRouter mutation on RouteManager, persists
// it, and reconciles so the change takes effect live (a scripted `route.set`
// re-points its listener via ProxyForwarder.updateUpstream — same path the GUI
// edit takes). This is the ONE place the otherwise-generic socket touches app
// state, so all the app's invariants (MainActor isolation, save, reconcile) live
// here rather than in the transport.

import Foundation

/// The bridge between the control socket and RouteManager. Namespaced enum; its only state
/// is the two counters that tell `handle` whether mutating requests overlapped.
public enum ControlSurface {

    /// Mutating requests running now, and how many have started. Each connection has its own
    /// queue, so two requests interleave on the main actor at every await, and one's
    /// before/after comparison can hold the other's change. A request that overlapped another
    /// does not name itself in the footer: a missing line, never a false one.
    @MainActor private static var mutatingInFlight = 0
    @MainActor private static var mutatingStarted = 0

    /// A ready-to-start socket server bound to the default user-only socket path,
    /// dispatching every request through `handle`. The caller (the app delegate)
    /// owns start()/stop() over the app lifecycle.
    public static func makeServer() -> ControlSocketServer {
        ControlSocketServer(socketPath: ControlSocketServer.defaultSocketPath()) { request in
            await handle(request)
        }
    }

    /// Apply one request on the main actor (so it serializes with the GUI's own
    /// RouteManager mutations), persist + reconcile if it changed something, and
    /// return the sanitized response. Never logs args or secrets — only the verb.
    ///
    /// Everything the request does runs marked as coming from the socket, so its log lines are
    /// tagged, and a setting it changed becomes the dropdown footer's "Last change" line.
    @MainActor
    public static func handle(_ request: ControlRequest) async -> ControlResponse {
        await ControlOrigin.$isControlSocket.withValue(true) {
            let rm = RouteManager.shared
            let before = rm.config
            let routesBefore = Set(rm.activeRoutes.map(\.destination)).union(rm.pendingKernelAdds).count
            let appSaves = rm.appSaveCount
            let mutating = CommandRouter.isMutating(request.cmd)
            let joinedAnother = mutating && mutatingInFlight > 0
            if mutating { mutatingInFlight += 1; mutatingStarted &+= 1 }
            let started = mutatingStarted
            let response = await apply(request)
            if mutating { mutatingInFlight -= 1 }
            let ranAlone = !joinedAnother && mutatingStarted == started
            guard response.ok, mutating, rm.appSaveCount == appSaves else { return response }
            if !ranAlone {
                // The comparison may hold the other request's change, so name neither, and drop
                // an older line: it is no longer the last change.
                if !OutsideChange.sameSettings(before, rm.config) { rm.lastOutsideChange = nil }
            } else if let change = OutsideChange.make(cmd: request.cmd, result: response.result,
                                                      before: before, after: rm.config,
                                                      routesBefore: routesBefore, routesLeft: rm.routedAddressCount,
                                                      everythingElseDirect: rm.everythingElseDirect, at: Date(),
                                                      via: ControlOrigin.channel) {
                rm.lastOutsideChange = change
            }
            return response
        }
    }

    @MainActor
    private static func apply(_ request: ControlRequest) async -> ControlResponse {
        // The Bypass / VPN Only verbs act through RouteManager's own methods and never
        // reach the save + reconcile below. A wrong envelope version falls through to
        // CommandRouter, which answers unsupported_version for every verb.
        if request.v == 1, let response = await ClassicControl.handle(request) {
            return response
        }
        if request.v == 1, request.cmd == "why" {
            return await why(request.args ?? [:])
        }
        if request.v == 1, let response = await engine(request.cmd, args: request.args ?? [:]) {
            return response
        }

        let ports = ProxyListenerManager.shared.activePorts
        var (newConfig, response) = CommandRouter.apply(request, to: RouteManager.shared.config, listenerPorts: ports)

        // `status` additionally reports LIVE enforcement facts. The config alone cannot answer
        // "is it actually working?" — a down helper with a connected VPN looks identical to a
        // healthy install in config terms while enforcing nothing.
        if request.cmd == "status", response.ok {
            let rm = RouteManager.shared
            let helper = HelperManager.shared
            response.result?.runtime = RuntimeStatus(
                helperReady: helper.helperState.isReady,
                helperState: helper.statusSummary,
                vpnConnected: rm.isVPNConnected,
                vpnInterface: rm.vpnInterface,
                vpnType: rm.vpnType?.rawValue,
                enforcedRouteCount: rm.uniqueRouteCount,
                enforcing: rm.isVPNConnected && helper.helperState.isReady && !rm.activeRoutes.isEmpty
                    && rm.vpnKillSwitch == nil,
                appVersion: appVersion(from: Bundle.main.infoDictionary),
                killSwitch: rm.vpnKillSwitch?.flagNames,
                paused: rm.pauseState?.wireDescription,
                convertedEntries: rm.convertedEntries.isEmpty ? nil : rm.convertedEntries,
                flowEngine: PerAppSwitch.shared.status()
            )
        }

        // Which engine serves each rule depends on per-app routing's live state, which the pure
        // router cannot see: fill it in here.
        if let rules = response.result?.rules {
            let engineState = PerAppSwitch.shared.servingState
            let declinedTeams = PerAppSwitch.shared.declinedTeams
            let byId = Dictionary(newConfig.rules.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            // A list rule's state, planned for the config this reply describes.
            let lists = RouteManager.shared
            let listPlan = rules.contains { $0.matchType == .list } ? lists.blocklistPlan(for: newConfig) : nil
            response.result?.rules = rules.map { sanitized in
                guard let rule = byId[sanitized.id] else { return sanitized }
                let served = SanitizedRule(rule, engine: engineState, routes: newConfig.routes,
                                           customEngine: ProcessRule.customEngine(newConfig),
                                           turnedDown: ProcessRule.isTurnedDown(rule, declinedTeams: declinedTeams))
                guard let listPlan, rule.matchType == .list else { return served }
                return served.withList(lists.listRuleState(rule, plan: listPlan, config: newConfig))
            }
        }

        // Read verbs (and any errored verb) leave the config untouched — don't
        // write config.json or churn listeners for a `status`/`route.list`.
        guard response.ok, CommandRouter.isMutating(request.cmd) else { return response }

        // `mode` with the mode already in use changes nothing, exactly like the GUI picker
        // (RouteManager.setRoutingMode returns early). Without this the verb saved the config
        // and re-applied every kernel route, a burst a script asking "make sure it is bypass"
        // never meant to cause.
        if request.cmd == "mode", newConfig.routingMode == RouteManager.shared.config.routingMode {
            return response
        }

        RouteManager.shared.config = newConfig
        RouteManager.shared.saveConfig()
        RouteManager.shared.log(.info, "Control: '\(request.cmd)' applied")

        // Reconcile proxy/Tailscale listeners live, then re-apply KERNEL routes for anything
        // that changes what gets routed where — otherwise a scripted `rule.add`/`route.*`/`default`
        // persists to config but the kernel table stays stale until the next hourly DNS refresh
        // (or never). This mirrors the GUI, which re-applies after every rule/route mutation.
        //   - `mode` → the new mode's routes (legacy or custom).
        //   - in Custom mode, ANY mutating verb → recompile the per-rule kernel routes.
        // Awaited inline (no Task): the socket response must return only after routes apply.
        let cfg = RouteManager.shared.config
        let reapply = request.cmd == "mode" || RouteManager.usesCustomEngine(schemaVersion: cfg.schemaVersion, routingMode: cfg.routingMode)
        await RouteManager.shared.reconcileAfterConfigChange(reconcileListeners: true, reapplyRoutes: reapply)

        return response
    }

    /// Parses `method=routes|extension` (alias `systemExtension`).
    static func parseMethod(_ raw: String) -> PerAppMethod? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "routes": return .routes
        case "extension", "systemextension": return .systemExtension
        default: return nil
        }
    }

    /// `engine.status`, `engine.method`, `engine.on`, `engine.off`, `engine.remove`, `engine.routes`:
    /// per-app routing. Nil for any other verb.
    @MainActor
    static func engine(_ cmd: String, args: [String: String] = [:]) async -> ControlResponse? {
        let engine = FlowEngineManager.shared
        let perApp = PerAppSwitch.shared
        switch cmd {
        case "engine.status":
            return ControlResponse(ok: true, result: ControlResult(engine: perApp.status()))
        case "engine.routes":
            let entries = perApp.learnedRoutes()
            let config = RouteManager.shared.config
            var labels: [String: String] = [:]
            for entry in entries where labels[entry.ruleId] == nil {
                if let uuid = UUID(uuidString: entry.ruleId) {
                    if let app = config.bypassApps.first(where: { $0.id == uuid }) {
                        labels[entry.ruleId] = app.displayName == app.pattern
                            ? app.pattern
                            : "\(app.displayName) (\(app.pattern))"
                    } else if let rule = config.rules.first(where: { $0.id == uuid && $0.matchType == .process }) {
                        labels[entry.ruleId] = rule.pattern
                    }
                }
            }
            return ControlResponse(ok: true, result: ControlResult(
                appRoutes: entries, appRouteLabels: labels.isEmpty ? nil : labels))
        case "engine.method":
            guard let raw = args["method"], let chosen = parseMethod(raw) else {
                return ControlResponse(ok: false, error: ControlError(code: "invalid_args",
                    message: "engine.method needs method=routes or method=extension"))
            }
            perApp.setMethod(chosen)
            return ControlResponse(ok: true, result: ControlResult(engine: perApp.status()))
        case "engine.on":
            var requestedMethod: PerAppMethod?
            if let raw = args["method"] {
                guard let parsed = parseMethod(raw) else {
                    return ControlResponse(ok: false, error: ControlError(code: "invalid_args",
                        message: "engine.on method must be routes or extension"))
                }
                requestedMethod = parsed
            }
            let effectiveMethod = requestedMethod ?? perApp.method
            if effectiveMethod == .routes {
                if args["anyway"] != nil {
                    return ControlResponse(ok: false, error: ControlError(code: "invalid_args",
                        message: "anyway applies to the system extension method"))
                }
                if let m = requestedMethod, m != perApp.method {
                    perApp.setMethod(m)
                }
                perApp.setOn(true)
                var result = ControlResult(engine: perApp.status())
                result.message = "per-app routing (routes) is on; engine.status shows where it is"
                return ControlResponse(ok: true, result: result)
            }
            if case .unavailable = engine.state {
                return ControlResponse(ok: false, error: ControlError(code: "unavailable",
                    message: "per-app routing cannot run here: \(engine.state.reasonCode ?? "unavailable")"))
            }
            // Refuse a bad argument before anything changes.
            if let anyway = args["anyway"], !["yes", "true", "1"].contains(anyway.lowercased()) {
                return ControlResponse(ok: false, error: ControlError(code: "invalid_args",
                    message: "engine.on takes anyway=yes to start beside another app's transparent proxy"))
            }
            // Moving from Routes while it is on already turns the extension on (setMethod).
            var turnedOnByMethod = false
            if let m = requestedMethod, m != perApp.method {
                turnedOnByMethod = perApp.isOn
                perApp.setMethod(m)
            }
            if args["anyway"] != nil {
                engine.turnOnAnyway()
            } else if !turnedOnByMethod {
                perApp.setOn(true)
            }
            var result = ControlResult(engine: perApp.status())
            result.message = "per-app routing is turning on; macOS asks to allow the extension in System Settings > General > Login Items & Extensions > Network Extensions, then to allow the proxy configuration. engine.status shows where it is"
            return ControlResponse(ok: true, result: result)
        case "engine.off":
            if perApp.method == .routes {
                // The engine takes its routes out through the helper: the answer waits for that
                // (bounded) and says what is left, never that the routes are gone before they are.
                let outcome = await perApp.turnRoutesOffAndWait()
                var result = ControlResult(engine: perApp.status())
                result.message = routesOffMessage(outcome)
                if outcome.settled { return ControlResponse(ok: true, result: result) }
                // The switch is off, but the cleanup is not confirmed: a script must be able to
                // tell (non-zero exit), so the reply carries an error with the same words.
                let code = outcome.superseded ? "superseded" : "cleanup_pending"
                return ControlResponse(ok: false, result: result,
                                       error: ControlError(code: code, message: result.message ?? ""))
            }
            perApp.setOn(false)
            var result = ControlResult(engine: perApp.status())
            result.message = engine.removal == .removing
                ? "per-app routing is off; every app follows the routes. Its extension is being removed: macOS asks for an administrator password. engine.status shows the removal"
                : "per-app routing is off; every app follows the routes"
            return ControlResponse(ok: true, result: result)
        case "engine.remove":
            if case .unavailable = engine.state {
                return ControlResponse(ok: false, error: ControlError(code: "unavailable",
                    message: "per-app routing cannot run here, so there is no extension to remove: \(engine.state.reasonCode ?? "unavailable")"))
            }
            engine.removeExtension()
            var result = ControlResult(engine: perApp.status())
            if perApp.method == .routes {
                // Only the extension goes: the Routes method and its switch are left as they are.
                result.message = extensionRemovedUnderRoutesMessage(removal: engine.removal, routesOn: perApp.isOn)
            } else {
                result.message = engine.removal == .removing
                    ? "per-app routing is off; every app follows the routes. Its extension is being removed: macOS asks for an administrator password. engine.status shows the removal"
                    : "per-app routing is off; every app follows the routes"
            }
            return ControlResponse(ok: true, result: result)
        default:
            return nil
        }
    }

    /// `engine.off` under Routes, from what the engine's teardown left.
    static func routesOffMessage(_ outcome: PerAppSwitch.RoutesOffOutcome) -> String {
        if outcome.superseded {
            return "per-app routing (routes) was turned off, but another command changed per-app routing before its routes were all removed; engine.status shows the state now and engine.routes the routes it holds"
        }
        if outcome.settled { return "per-app routing (routes) is off; its routes were removed (an address a listed or wildcard entry also uses keeps its route for that entry)" }
        var left: [String] = []
        if outcome.remaining > 0 { left.append("\(outcome.remaining) of its routes are not removed yet") }
        if outcome.lastRun > 0 { left.append("\(outcome.lastRun) routes from the last run are not cleaned up yet") }
        if outcome.inFlight > 0 { left.append("\(outcome.inFlight) route adds still wait for the helper's answer") }
        let sweepNote = outcome.sweepPending
            ? ". The check for routes a crashed earlier run may have left has not run yet (it needs the helper); if the helper cannot run, restart the Mac before going back to an older version"
            : ""
        if left.isEmpty, outcome.sweepPending {
            return "per-app routing (routes) is off and holds no route now, but the cleanup is not confirmed" + sweepNote
        }
        if left.isEmpty {
            // Nothing held and nothing in flight, but the engine has not confirmed its pass (the
            // helper is not ready, say): say that, not that routes are still being removed.
            return "per-app routing (routes) is off and holds no route now; the engine has not confirmed it stopped yet (engine.status shows when it has)"
        }
        let lastRunNote = outcome.lastRun > 0
            ? ". Routes from the last run are not in engine.routes: run engine.off again once the helper is ready, until it reports them removed"
            : ""
        return "per-app routing (routes) is off, but " + left.joined(separator: " and ")
            + "; they are taken out as soon as the helper can. engine.routes lists the routes left, engine.status counts them"
            + lastRunNote + sweepNote
    }

    /// `engine.remove` under Routes: the extension goes, the Routes method stays as it is.
    static func extensionRemovedUnderRoutesMessage(removal: FlowEngineRemoval?, routesOn: Bool) -> String {
        let extensionPart: String
        switch removal {
        case .removing: extensionPart = "the system extension is being removed: macOS asks for an administrator password"
        case .removed: extensionPart = "the system extension is removed"
        case .needsRestart: extensionPart = "the system extension is removed at the next restart"
        case .failed: extensionPart = "the system extension could not be removed (the log says why)"
        case nil: extensionPart = "there is no system extension to remove"
        }
        return extensionPart + "; per-app routing keeps the Routes method, which stays \(routesOn ? "on" : "off")"
            + ". engine.status shows the removal"
    }

    /// `why host=<name, link or address>`: which entry routes it, and the path check on it.
    @MainActor
    private static func why(_ args: [String: String]) async -> ControlResponse {
        guard let host = args["host"], !host.trimmingCharacters(in: .whitespaces).isEmpty else {
            return ControlResponse(ok: false, error: ControlError(code: "invalid_args", message: "why needs host=<name or address>"))
        }
        guard let answer = await RouteManager.shared.whereDoesItGo(host) else {
            return ControlResponse(ok: false, error: ControlError(code: "invalid_args", message: "'\(host)' holds no host name or address"))
        }
        return ControlResponse(ok: true, result: ControlResult(why: answer))
    }

    /// The running app's CFBundleShortVersionString, or nil when the bundle has none
    /// (a bare `swift run`, or a blank value).
    nonisolated static func appVersion(from info: [String: Any]?) -> String? {
        guard let v = info?["CFBundleShortVersionString"] as? String,
              !v.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return v
    }
}
