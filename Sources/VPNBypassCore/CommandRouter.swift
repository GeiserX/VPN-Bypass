// CommandRouter.swift
// The pure core of the forthcoming scripting/control surface (multi-route P1 —
// see docs/MULTI-ROUTE-DESIGN.md, "route-on <name> shell hook"). Maps a decoded
// ControlRequest -> a mutation on RouteManager.Config, returning a sanitized
// ControlResponse.
//
// PURE by construction: no @MainActor, no RouteManager, no sockets, no I/O, no
// Date()/Task. It operates on a Config value in and returns a Config value out
// plus a response. `apply` never throws — every failure becomes response.error.
// A socket server (built later) will decode wire JSON into a ControlRequest,
// call `apply` on the main actor, then persist the returned config and
// reconcile routes/listeners exactly like any other config mutation.
//
// Envelope decoding mirrors Route/Rule's decode-resilient `decodeIfPresent`
// style so a partial or newer-client payload degrades gracefully instead of
// throwing.

import Foundation

// MARK: - Wire envelope

/// A single control command from the (future) scripting surface.
///
/// `public`: this is the wire DTO the standalone `vpnb` CLI target encodes to
/// send over the control socket, so it must be visible outside this module.
/// `Sendable` because it crosses the `ControlSocketServer.Handler`'s
/// `@Sendable` closure boundary between the accept-loop thread and the
/// (possibly @MainActor) handler.
public struct ControlRequest: Codable, Equatable, Sendable {
    public var v: Int
    public var cmd: String                 // e.g. "route.set"
    public var args: [String: String]?     // string args (id, name, host, port, user, pattern, routeId, mode, enabled, type, match)
    public var secrets: [String: String]?  // e.g. ["pass": "..."] — NEVER copied into any response or log

    public init(v: Int = 1, cmd: String, args: [String: String]? = nil, secrets: [String: String]? = nil) {
        self.v = v
        self.cmd = cmd
        self.args = args
        self.secrets = secrets
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decodeIfPresent(Int.self, forKey: .v) ?? 1
        // No default that would masquerade as a real verb: an absent/malformed
        // cmd decodes to "" and falls through to unknown_command in apply(),
        // rather than throwing and killing the whole decode.
        cmd = try c.decodeIfPresent(String.self, forKey: .cmd) ?? ""
        args = try c.decodeIfPresent([String: String].self, forKey: .args)
        secrets = try c.decodeIfPresent([String: String].self, forKey: .secrets)
    }
}

/// The result of applying a ControlRequest. Never carries a credential.
/// `public`/`Sendable` for the same reason as `ControlRequest` — `vpnb`
/// decodes this cross-module after reading a response line from the socket.
public struct ControlResponse: Codable, Equatable, Sendable {
    public var v: Int
    public var ok: Bool
    public var result: ControlResult?
    public var error: ControlError?

    public init(v: Int = 1, ok: Bool, result: ControlResult? = nil, error: ControlError? = nil) {
        self.v = v
        self.ok = ok
        self.result = result
        self.error = error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decodeIfPresent(Int.self, forKey: .v) ?? 1
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        result = try c.decodeIfPresent(ControlResult.self, forKey: .result)
        error = try c.decodeIfPresent(ControlError.self, forKey: .error)
    }
}

public struct ControlError: Codable, Equatable, Sendable {
    public var code: String
    public var message: String
}

/// The sanitized payload a verb returns. All fields optional — each verb
/// populates only what's relevant to it.
public struct ControlResult: Codable, Equatable, Sendable {
    public var routes: [SanitizedRoute]? = nil
    public var rules: [SanitizedRule]? = nil
    public var mode: String? = nil
    public var defaultRouteId: UUID? = nil
    public var schemaVersion: Int? = nil
    public var supportedVersion: Int? = nil
    public var listenerPort: UInt16? = nil
    public var message: String? = nil
    public var runtime: RuntimeStatus? = nil
    // Bypass / VPN Only verbs (ClassicControl, 4.9.0). Optional, so older payloads still
    // decode and older clients ignore them.
    public var domains: [ControlDomain]? = nil
    public var services: [ControlService]? = nil
    public var activeRoutes: [ControlActiveRoute]? = nil
    public var logs: [ControlLogEntry]? = nil
    /// `why`: which entry routes a host, and the path check on it.
    public var why: SiteRouteAnswer? = nil
    /// `engine.status`, `engine.on`, `engine.off`, `engine.remove`, `engine.method`: per-app routing.
    public var engine: FlowEngineStatus? = nil
    /// `engine.routes`: learned per-app routes (Routes method).
    public var appRoutes: [AppRouteEntry]? = nil
    /// Display labels ("Name (pattern)") for `appRoutes` rule IDs.
    public var appRouteLabels: [String: String]? = nil
    /// `app.list`, `app.add`: Bypass mode's Apps list.
    public var apps: [ControlApp]? = nil
}

/// Live enforcement facts for `status` — the answer to "is it actually working?", which the
/// config-only response could not give: scripts (and bug reports) had no way to distinguish a
/// healthy install from one whose helper was down and enforcing nothing.
public struct RuntimeStatus: Codable, Equatable, Sendable {
    public var helperReady: Bool
    public var helperState: String
    public var vpnConnected: Bool
    public var vpnInterface: String? = nil
    public var vpnType: String? = nil
    public var enforcedRouteCount: Int
    /// The single honest headline: VPN up AND helper ready AND routes installed.
    public var enforcing: Bool
    /// CFBundleShortVersionString of the running app; nil (omitted) when unknown.
    public var appVersion: String? = nil
    /// The connected VPN's settings that send every connection into its tunnel, by Apple's
    /// names (`includeAllNetworks`, `enforceRoutes`, plus `excludeLocalNetworks` when it lets
    /// local addresses out). Nil (omitted) when none is on; then `enforcing` can be true.
    public var killSwitch: [String]? = nil
    /// How long routing is paused: "until 2026-10-31T14:32:00Z", "until the VPN reconnects"
    /// or "until resumed". Nil (omitted) when not paused.
    public var paused: String? = nil
    /// Entries saved as ".example.com" that this version rewrote as "*.example.com", until the
    /// user dismisses the note on Status. Nil (omitted) when there are none.
    public var convertedEntries: [ConvertedEntry]? = nil
    /// Per-app routing: its switch, state and counters. Nil (omitted) from an app without it.
    public var flowEngine: FlowEngineStatus? = nil

    public init(helperReady: Bool, helperState: String, vpnConnected: Bool,
                vpnInterface: String? = nil, vpnType: String? = nil,
                enforcedRouteCount: Int, enforcing: Bool, appVersion: String? = nil,
                killSwitch: [String]? = nil, paused: String? = nil,
                convertedEntries: [ConvertedEntry]? = nil, flowEngine: FlowEngineStatus? = nil) {
        self.helperReady = helperReady
        self.helperState = helperState
        self.vpnConnected = vpnConnected
        self.vpnInterface = vpnInterface
        self.vpnType = vpnType
        self.enforcedRouteCount = enforcedRouteCount
        self.enforcing = enforcing
        self.appVersion = appVersion
        self.killSwitch = killSwitch
        self.paused = paused
        self.convertedEntries = convertedEntries
        self.flowEngine = flowEngine
    }
}

/// Mirrors `Route` but never carries a credential value — the same discipline
/// `RouteManager.Config.sanitizedForExport()` applies to exports applies here,
/// since control responses can be logged, piped, or displayed. `hasProxyUser`/
/// `hasPassword` let a script tell "configured" from "not configured" without
/// ever seeing the secret itself.
public struct SanitizedRoute: Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var egress: Egress
    public var enabled: Bool
    public var proxyHost: String?
    public var proxyPort: Int?
    public var hasProxyUser: Bool
    public var hasPassword: Bool
    public var tailscaleExitNode: String?
    /// The pinned tunnel of a VPN route (nil = primary/automatic) — previously omitted, so
    /// the one scriptable surface could not even display a pin the GUI had created.
    public var vpnSelector: VPNSelector?
    public var localListenPort: Int?
    /// The route's LIVE loopback listener port, if a forwarder is currently
    /// running for it (nil for non-proxy routes or ones not yet started).
    public var listenerPort: UInt16?

    init(_ route: Route, listenerPort: UInt16?) {
        id = route.id
        name = route.name
        egress = route.egress
        enabled = route.enabled
        proxyHost = route.proxyHost
        proxyPort = route.proxyPort
        hasProxyUser = !(route.proxyUser ?? "").isEmpty
        hasPassword = !(route.proxyPass ?? "").isEmpty
        tailscaleExitNode = route.tailscaleExitNode
        vpnSelector = route.vpnSelector
        localListenPort = route.localListenPort
        self.listenerPort = listenerPort
    }
}

public struct SanitizedRule: Codable, Equatable, Sendable {
    public var id: UUID
    public var matchType: MatchType
    public var pattern: String
    public var routeId: UUID
    public var enabled: Bool
    public var order: Int
    /// Which engine serves the rule: `kernel` for a destination rule, `none` for a process rule
    /// while there is no per-app routing (`ProcessRule.serving`). Optional, so a reply from an
    /// older app still decodes.
    public var servedBy: RuleServedBy? = nil
    /// With `servedBy` `none`: why, as a code (`perAppRoutingNotAvailable`). A string, so a later
    /// reason still decodes in an older `vpnb`.
    public var inactiveReason: String? = nil
    /// A `list` rule only: the names it blocks now (names a list above it holds are not counted).
    public var listNames: Int? = nil
    /// A `list` rule only: `blocked`, `downloading`, `noCopy`, `refused`, `pinningOff`,
    /// `notBlockRoute`, `routeOff`, `notCustomMode` or `off` (`ListRuleState.Kind`). A string, so
    /// a later state still decodes in an older `vpnb`.
    public var listState: String? = nil
    /// A `list` rule only: why it blocks nothing, or why its last download or write failed.
    public var listError: String? = nil

    init(_ rule: Rule, engine: FlowEngineState = .unavailable(.notInThisBuild), routes: [Route]? = nil,
         customEngine: Bool = true, turnedDown: Bool = false) {
        id = rule.id
        matchType = rule.matchType
        pattern = rule.pattern
        routeId = rule.routeId
        enabled = rule.enabled
        order = rule.order
        let serving = routes.map {
            ProcessRule.serving(rule, engine: engine, routes: $0, customEngine: customEngine, turnedDown: turnedDown)
        } ?? ProcessRule.serving(rule, engine: engine, customEngine: customEngine, turnedDown: turnedDown)
        servedBy = serving.servedBy
        inactiveReason = serving.reason?.rawValue
    }

    /// A `servedBy` this build does not know (a later engine) decodes as nil, as from an older
    /// app, instead of failing the whole reply in an older `vpnb`.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        matchType = try c.decode(MatchType.self, forKey: .matchType)
        pattern = try c.decode(String.self, forKey: .pattern)
        routeId = try c.decode(UUID.self, forKey: .routeId)
        enabled = try c.decode(Bool.self, forKey: .enabled)
        order = try c.decode(Int.self, forKey: .order)
        servedBy = RuleServedBy.lenient(c, forKey: .servedBy)
        inactiveReason = try c.decodeIfPresent(String.self, forKey: .inactiveReason)
        listNames = try c.decodeIfPresent(Int.self, forKey: .listNames)
        listState = try c.decodeIfPresent(String.self, forKey: .listState)
        listError = try c.decodeIfPresent(String.self, forKey: .listError)
    }

    /// With a list rule's state filled in (the router cannot see the downloaded lists).
    func withList(_ state: ListRuleState) -> SanitizedRule {
        var copy = self
        copy.listNames = state.names
        copy.listState = state.kind.rawValue
        copy.listError = state.error
        return copy
    }
}

extension RuleServedBy {
    /// The value under `key`, nil when it is missing or one this build does not know.
    static func lenient<K: CodingKey>(_ c: KeyedDecodingContainer<K>, forKey key: K) -> RuleServedBy? {
        (try? c.decodeIfPresent(String.self, forKey: key)).flatMap(RuleServedBy.init(rawValue:))
    }
}

// MARK: - Router

enum CommandRouter {

    /// Apply a command to a config. `listenerPorts` lets read verbs (status/route.list)
    /// and single-route mutations report the live loopback port per route id (the
    /// socket layer passes ProxyListenerManager.shared.activePorts; tests pass [:]).
    /// Returns the (possibly mutated) config + a response. Never throws; failures
    /// become response.error and the config is returned UNCHANGED.
    static func apply(
        _ request: ControlRequest,
        to config: RouteManager.Config,
        listenerPorts: [UUID: UInt16] = [:]
    ) -> (config: RouteManager.Config, response: ControlResponse) {
        guard request.v == 1 else {
            return errorResponse(config, code: "unsupported_version",
                                  message: "unsupported envelope version \(request.v); only v=1 is supported")
        }

        switch request.cmd {
        case "status":
            return status(config, listenerPorts: listenerPorts)
        case "route.list":
            return routeList(config, listenerPorts: listenerPorts)
        case "route.set":
            return routeSet(request, config, listenerPorts: listenerPorts)
        case "route.enable":
            return routeSetEnabled(request, config, enabled: true, listenerPorts: listenerPorts)
        case "route.disable":
            return routeSetEnabled(request, config, enabled: false, listenerPorts: listenerPorts)
        case "route.rm":
            return routeRemove(request, config)
        case "route.add":
            return routeAdd(request, config, listenerPorts: listenerPorts)
        case "rule.list":
            return ruleList(config)
        case "rule.add":
            return ruleAdd(request, config)
        case "rule.rm":
            return ruleRemove(request, config)
        case "mode":
            return setMode(request, config)
        case "default":
            return setDefault(request, config)
        default:
            return errorResponse(config, code: "unknown_command", message: "unknown command: \(request.cmd)")
        }
    }

    /// Whether a verb can change the config (so the socket handler knows when to
    /// persist + reconcile). Read verbs return the config untouched; everything else
    /// may mutate it (an errored mutation still returns it unchanged, so callers gate
    /// on `response.ok` too).
    static func isMutating(_ cmd: String) -> Bool {
        switch cmd {
        case "status", "route.list", "rule.list",
             "domain.list", "service.list", "routes.active", "logs", "why", "engine.status", "engine.routes", "app.list": return false
        default: return true
        }
    }

    // MARK: - Read verbs (config always returned unchanged)

    private static func status(
        _ config: RouteManager.Config, listenerPorts: [UUID: UInt16]
    ) -> (config: RouteManager.Config, response: ControlResponse) {
        let result = ControlResult(
            routes: config.routes.map { SanitizedRoute($0, listenerPort: listenerPorts[$0.id]) },
            mode: config.routingMode.rawValue,
            defaultRouteId: config.defaultRouteId,
            schemaVersion: config.schemaVersion,
            supportedVersion: 1
        )
        return successResponse(config, result: result)
    }

    private static func routeList(
        _ config: RouteManager.Config, listenerPorts: [UUID: UInt16]
    ) -> (config: RouteManager.Config, response: ControlResponse) {
        let routes = config.routes.map { SanitizedRoute($0, listenerPort: listenerPorts[$0.id]) }
        return successResponse(config, result: ControlResult(routes: routes))
    }

    private static func ruleList(
        _ config: RouteManager.Config
    ) -> (config: RouteManager.Config, response: ControlResponse) {
        let rules = config.rules.sorted { $0.order < $1.order }.map { SanitizedRule($0) }
        return successResponse(config, result: ControlResult(rules: rules))
    }

    // MARK: - route.* mutations

    /// The canonical re-point verb: a script re-points a route's host/port/user/name/
    /// enabled/password (e.g. switching a residential proxy's port to change the exit IP).
    private static func routeSet(
        _ request: ControlRequest, _ config: RouteManager.Config, listenerPorts: [UUID: UInt16]
    ) -> (config: RouteManager.Config, response: ControlResponse) {
        guard let id = uuid(request.args, "id"), let idx = config.routes.firstIndex(where: { $0.id == id }) else {
            return errorResponse(config, code: "not_found", message: "no route with that id")
        }

        // Validate everything before mutating anything.
        var validatedPort: Int?
        if let portStr = request.args?["port"] {
            guard let p = parsePort(portStr) else {
                return errorResponse(config, code: "invalid_port", message: "port must be an integer 1...65535")
            }
            validatedPort = p
        }
        var validatedEnabled: Bool?
        if let enabledStr = request.args?["enabled"] {
            guard let e = parseBool(enabledStr) else {
                return errorResponse(config, code: "invalid_args", message: "enabled must be \"true\" or \"false\"")
            }
            validatedEnabled = e
        }

        var updated = config
        var route = updated.routes[idx]
        if let name = request.args?["name"] { route.name = name }
        if let host = request.args?["host"] { route.proxyHost = host }
        if let port = validatedPort { route.proxyPort = port }
        if let user = request.args?["user"] { route.proxyUser = user }
        if let enabled = validatedEnabled { route.enabled = enabled }
        if let pass = request.secrets?["pass"] { route.proxyPass = pass }
        updated.routes[idx] = route

        let sanitized = SanitizedRoute(route, listenerPort: listenerPorts[route.id])
        return successResponse(updated, result: ControlResult(routes: [sanitized], listenerPort: sanitized.listenerPort))
    }

    private static func routeSetEnabled(
        _ request: ControlRequest, _ config: RouteManager.Config, enabled: Bool, listenerPorts: [UUID: UInt16]
    ) -> (config: RouteManager.Config, response: ControlResponse) {
        guard let id = uuid(request.args, "id"), let idx = config.routes.firstIndex(where: { $0.id == id }) else {
            return errorResponse(config, code: "not_found", message: "no route with that id")
        }
        var updated = config
        updated.routes[idx].enabled = enabled
        let sanitized = SanitizedRoute(updated.routes[idx], listenerPort: listenerPorts[id])
        return successResponse(updated, result: ControlResult(routes: [sanitized], listenerPort: sanitized.listenerPort))
    }

    /// Removes the route AND cascades to any rule referencing it (a rule pointing
    /// at a nonexistent route can never match under RuleResolver, so leaving it
    /// behind is just dead config) and clears defaultRouteId if it pointed here.
    private static func routeRemove(
        _ request: ControlRequest, _ config: RouteManager.Config
    ) -> (config: RouteManager.Config, response: ControlResponse) {
        guard let id = uuid(request.args, "id"), config.routes.contains(where: { $0.id == id }) else {
            return errorResponse(config, code: "not_found", message: "no route with that id")
        }
        var updated = config
        updated.routes.removeAll { $0.id == id }
        updated.rules.removeAll { $0.routeId == id }
        if updated.defaultRouteId == id { updated.defaultRouteId = nil }
        return successResponse(updated, result: ControlResult(message: "route removed"))
    }

    private static func routeAdd(
        _ request: ControlRequest, _ config: RouteManager.Config, listenerPorts: [UUID: UInt16]
    ) -> (config: RouteManager.Config, response: ControlResponse) {
        guard let name = request.args?["name"], !name.isEmpty else {
            return errorResponse(config, code: "invalid_args", message: "name is required")
        }
        var validatedPort: Int?
        if let portStr = request.args?["port"] {
            guard let p = parsePort(portStr) else {
                return errorResponse(config, code: "invalid_port", message: "port must be an integer 1...65535")
            }
            validatedPort = p
        }

        guard let egress = parseEgressType(request.args?["type"]) else {
            return errorResponse(config, code: "invalid_type",
                                 message: "type must be one of: http, socks5, tailscale, vpn, block")
        }

        var route = Route(
            name: name,
            egress: egress,
            proxyHost: request.args?["host"],
            proxyPort: validatedPort,
            proxyUser: request.args?["user"],
            proxyPass: request.secrets?["pass"]
        )
        // A VPN route may pin a specific tunnel: `--interface utunX [--product "Label"]`.
        // The label is the durable half — utun indices renumber across reconnects, and the
        // resolver prefers the label match for exactly that reason.
        if egress == .vpnDefault, let iface = request.args?["interface"], !iface.isEmpty {
            route.vpnSelector = VPNSelector(kind: .interface,
                                            interfaceName: iface,
                                            productHint: request.args?["product"])
        }
        var updated = config
        updated.routes.append(route)
        let sanitized = SanitizedRoute(route, listenerPort: listenerPorts[route.id])
        return successResponse(updated, result: ControlResult(routes: [sanitized], listenerPort: sanitized.listenerPort))
    }

    // MARK: - rule.* mutations

    private static func ruleAdd(
        _ request: ControlRequest, _ config: RouteManager.Config
    ) -> (config: RouteManager.Config, response: ControlResponse) {
        // `unsupported` is the placeholder for a newer build's type, never one to add.
        guard let matchStr = request.args?["match"], let matchType = MatchType(rawValue: matchStr),
              matchType != .unsupported else {
            return errorResponse(config, code: "invalid_args", message: "match must be a valid match type")
        }
        guard let pattern = request.args?["pattern"], !pattern.isEmpty else {
            return errorResponse(config, code: "invalid_args", message: "pattern is required")
        }
        // RuleResolver treats `.ip`/`.cidr` patterns as opaque strings at match
        // time — a typo like "10.0.0/8" (missing an octet) is otherwise accepted
        // here and then silently never matches anything.
        if matchType == .ip, !isValidIPv4(pattern) {
            return errorResponse(config, code: "invalid_args", message: "malformed IP/CIDR pattern")
        }
        if matchType == .cidr {
            if !isValidCIDR(pattern) {
                return errorResponse(config, code: "invalid_args", message: "malformed IP/CIDR pattern")
            }
            if DestinationInstallPolicy.refusesInstall(pattern) {
                return errorResponse(config, code: "invalid_args",
                                     message: "CIDR /0 and /1 cannot be installed as routes")
            }
        }
        // A country rule names a list in the geoip file; the list itself is downloaded when the
        // app next needs it (RouteManager.refreshGeoDataIfNeeded).
        var geoipCode: String?
        if matchType == .geoip {
            guard let code = GeoIPRule.normalized(pattern) else {
                return errorResponse(config, code: "invalid_args",
                                     message: "geoip pattern must be a country code such as ir")
            }
            geoipCode = code
        }
        if matchType == .geosite {
            guard let name = GeoSiteRule.normalized(pattern) else {
                return errorResponse(config, code: "invalid_args",
                                     message: "geosite pattern must be a list name such as steam or category-games@cn")
            }
            geoipCode = name
        }
        // A list rule names a hosts-format list by its https address; the list is downloaded when the
        // app next needs it (RouteManager.refreshBlocklistsIfNeeded), and blocks only on the Block route.
        if matchType == .list {
            guard let source = ListStore.source(from: pattern) else {
                return errorResponse(config, code: "invalid_args",
                                     message: "list pattern must be the https address of a hosts-format list")
            }
            geoipCode = source.absoluteString
        }
        // A process rule names an app (design doc 3.4): a bundle id or an executable's name, never
        // a path or a wildcard, which the per-app engine could never match.
        if matchType == .process, let invalid = ProcessRule.invalid(pattern) {
            return errorResponse(config, code: "invalid_args", message: ProcessRule.message(invalid))
        }
        // The Rules page's refusal: VPN Bypass itself, or an installed app signed by a VPN or
        // network-security team, which the extension turns down whatever the rule says.
        if matchType == .process {
            let identity = ProcessRule.kind(of: pattern) == .bundleID ? BypassApps.lookup(pattern) : nil
            if let refusal = BypassApps.refusal(identity?.signingID ?? pattern, identity: identity) {
                return errorResponse(config, code: refusal.code, message: refusal.message)
            }
        }
        guard let routeId = uuid(request.args, "routeId"), config.routes.contains(where: { $0.id == routeId }) else {
            return errorResponse(config, code: "not_found", message: "no route with that id")
        }
        let nextOrder = (config.rules.map(\.order).max() ?? -1) + 1
        let stored = matchType == .process ? ProcessRule.storedPattern(pattern) : (geoipCode ?? pattern)
        let rule = Rule(matchType: matchType, pattern: stored, routeId: routeId, order: nextOrder)
        var updated = config
        updated.rules.append(rule)
        // Saved, but nothing serves it yet: the reply says so rather than a bare ok.
        let message = matchType == .process ? ProcessRule.savedMessage : nil
        return successResponse(updated, result: ControlResult(rules: [SanitizedRule(rule)], message: message))
    }

    private static func ruleRemove(
        _ request: ControlRequest, _ config: RouteManager.Config
    ) -> (config: RouteManager.Config, response: ControlResponse) {
        guard let id = uuid(request.args, "id"), config.rules.contains(where: { $0.id == id }) else {
            return errorResponse(config, code: "not_found", message: "no rule with that id")
        }
        var updated = config
        updated.rules.removeAll { $0.id == id }
        return successResponse(updated, result: ControlResult(message: "rule removed"))
    }

    // MARK: - mode / default

    private static func setMode(
        _ request: ControlRequest, _ config: RouteManager.Config
    ) -> (config: RouteManager.Config, response: ControlResponse) {
        // All three modes are scriptable. Entering Custom runs the SAME pure migration
        // the GUI uses (Config.preparedForCustomMode) so a bypass/vpnOnly user's listed
        // domains are carried into rules first — otherwise a scripted switch to custom
        // would enter with zero rules and drop them. ControlSurface re-applies routes
        // after a `mode` command, so the new custom routes take effect immediately.
        guard let modeStr = request.args?["mode"], let mode = RouteManager.RoutingMode(rawValue: modeStr) else {
            return errorResponse(config, code: "invalid_args", message: "mode must be \"bypass\", \"vpnOnly\", or \"custom\"")
        }
        var updated = config
        if mode == .custom {
            updated = updated.preparedForCustomMode()   // reads the pre-switch mode for rule semantics
        }
        updated.routingMode = mode
        return successResponse(updated, result: ControlResult(mode: mode.rawValue))
    }

    private static func setDefault(
        _ request: ControlRequest, _ config: RouteManager.Config
    ) -> (config: RouteManager.Config, response: ControlResponse) {
        guard let routeId = uuid(request.args, "routeId"), let route = config.routes.first(where: { $0.id == routeId }) else {
            return errorResponse(config, code: "not_found", message: "no route with that id")
        }
        // As on the Rules page: Everything else cannot be Block, nor a route this build cannot use.
        guard route.egress != .block, route.egress != .unsupported else {
            return errorResponse(config, code: "invalid_args", message: "a Block route cannot be the default route")
        }
        var updated = config
        updated.defaultRouteId = routeId
        return successResponse(updated, result: ControlResult(defaultRouteId: routeId))
    }

    // MARK: - Helpers

    private static func successResponse(
        _ config: RouteManager.Config, result: ControlResult
    ) -> (config: RouteManager.Config, response: ControlResponse) {
        (config, ControlResponse(ok: true, result: result))
    }

    private static func errorResponse(
        _ config: RouteManager.Config, code: String, message: String
    ) -> (config: RouteManager.Config, response: ControlResponse) {
        (config, ControlResponse(ok: false, error: ControlError(code: code, message: message)))
    }

    private static func uuid(_ args: [String: String]?, _ key: String) -> UUID? {
        guard let s = args?[key] else { return nil }
        return UUID(uuidString: s)
    }

    private static func parsePort(_ s: String) -> Int? {
        guard let n = Int(s), (1...65535).contains(n) else { return nil }
        return n
    }

    private static func parseBool(_ s: String) -> Bool? {
        switch s.lowercased() {
        case "true": return true
        case "false": return false
        default: return nil
        }
    }

    /// Same dotted-quad shape RuleResolver.ipv4(_:inCIDR:) parses at match time
    /// (4 numeric octets 0...255). Kept as its own small parser rather than
    /// shared — RuleResolver's is `private` to that file — but deliberately
    /// no stricter (e.g. still tolerates a leading zero like "01") so a
    /// pattern accepted here is guaranteed to also be one RuleResolver can match.
    private static func isValidIPv4(_ s: String) -> Bool {
        let octets = s.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return false }
        return octets.allSatisfy { UInt32($0).map { $0 <= 255 } ?? false }
    }

    /// Validates a rule MATCH pattern (RuleResolver matches traffic IPs against it).
    /// Prefix 0 and 1 are syntactically a CIDR, but `rule.add` also compiles the
    /// pattern as a kernel destination, so dest-unsafe prefixes are rejected in
    /// `ruleAdd` via `DestinationInstallPolicy` rather than here.
    private static func isValidCIDR(_ s: String) -> Bool {
        let parts = s.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let bits = Int(parts[1]), (0...32).contains(bits) else { return false }
        return isValidIPv4(String(parts[0]))
    }

    /// nil (omitted) defaults to http. An UNRECOGNIZED string is an error — it used to fall
    /// through to proxyHTTP silently, so `--type vpn` (a real egress the GUI can create) quietly
    /// built a proxy route with no host instead of failing loudly.
    private static func parseEgressType(_ s: String?) -> Egress? {
        switch s {
        case nil, "http": return .proxyHTTP
        case "socks5": return .proxySOCKS5
        case "tailscale": return .tailscaleExit
        case "vpn": return .vpnDefault
        case "block": return .block
        default: return nil
        }
    }
}
