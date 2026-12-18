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
        if request.v == 1, let response = engine(request.cmd, args: request.args ?? [:]) {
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
                flowEngine: FlowEngineManager.shared.status()
            )
        }

        // Which engine serves each rule depends on per-app routing's live state, which the pure
        // router cannot see: fill it in here.
        if let rules = response.result?.rules {
            let engineState = FlowEngineManager.shared.state
            let declinedTeams = FlowEngineManager.shared.confirmed?.declinedTeams ?? []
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

    /// `engine.status`, `engine.on`, `engine.off`, `engine.remove`: per-app routing. `on` can only
    /// file the activation request: the reply says when the next step waits in System Settings.
    /// `off` (when it was on) and `remove` take the extension off the Mac, which waits for an
    /// administrator password. `engine.on anyway=yes` is Turn On Anyway: it starts per-app
    /// routing beside the other apps' transparent proxies running now (`ProxyCoexistence`).
    /// Approval ends when the app quits or per-app routing turns off.
    /// Nil for any other verb.
    @MainActor
    static func engine(_ cmd: String, args: [String: String] = [:]) -> ControlResponse? {
        let engine = FlowEngineManager.shared
        switch cmd {
        case "engine.status":
            break
        case "engine.on":
            if case .unavailable = engine.state {
                return ControlResponse(ok: false, error: ControlError(code: "unavailable",
                    message: "per-app routing cannot run here: \(engine.state.reasonCode ?? "unavailable")"))
            }
            if let anyway = args["anyway"] {
                guard ["yes", "true", "1"].contains(anyway.lowercased()) else {
                    return ControlResponse(ok: false, error: ControlError(code: "invalid_args",
                        message: "engine.on takes anyway=yes to start beside another app's transparent proxy"))
                }
                engine.turnOnAnyway()
            } else {
                engine.setEnabled(true)
            }
        case "engine.off":
            engine.setEnabled(false)
        case "engine.remove":
            if case .unavailable = engine.state {
                return ControlResponse(ok: false, error: ControlError(code: "unavailable",
                    message: "per-app routing cannot run here, so there is no extension to remove: \(engine.state.reasonCode ?? "unavailable")"))
            }
            engine.removeExtension()
        default:
            return nil
        }
        var result = ControlResult(engine: engine.status())
        if cmd == "engine.on" {
            result.message = "per-app routing is turning on; macOS asks to allow the extension in System Settings > General > Login Items & Extensions > Network Extensions, then to allow the proxy configuration. engine.status shows where it is"
        } else if cmd == "engine.off" || cmd == "engine.remove" {
            result.message = engine.removal == .removing
                ? "per-app routing is off; every app follows the routes. Its extension is being removed: macOS asks for an administrator password. engine.status shows the removal"
                : "per-app routing is off; every app follows the routes"
        }
        return ControlResponse(ok: true, result: result)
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
