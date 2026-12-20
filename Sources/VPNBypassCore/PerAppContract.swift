// PerAppContract.swift
// The shared shapes of per-app routing's two methods (issue #297): the Routes method's states and
// counts, the source tag of its routes, and `PerAppSwitch`, the one writer of the switch and the
// method. Design: docs/design/PER-APP-ROUTES-METHOD.md, sections C.1, E and G.3.

import Combine
import Foundation
import VPNBypassPolicy

/// What the Routes method is doing. `public`: `vpnb` reads its codes from `FlowEngineStatus`.
public enum AppRoutesState: Equatable, Sendable {
    case off
    /// The helper is not ready, or older than 2.12.0 and its update waits.
    case waitingForHelper
    /// Per-app routing waits for the VPN: with the VPN down every app already goes direct.
    case waitingForVPN
    /// No network with a router.
    case noNetwork
    /// Remove All Routes or Pause took the routes; it waits for the next apply.
    case waitingForRoutes
    case noApps(NoAppsCause)
    case active
    case paused(FlowEngineState.Paused)

    public enum NoAppsCause: String, Sendable {
        /// The Apps list is empty.
        case emptyList
        /// No app on the Apps list is turned on.
        case allOff
        /// Custom mode: no rule for an app uses the Direct route.
        case noDirectRule
    }

    /// The wire code (`vpnb engine.status`, `status`).
    public var code: String {
        switch self {
        case .off: return "off"
        case .waitingForHelper: return "waitingForHelper"
        case .waitingForVPN: return "waitingForVPN"
        case .noNetwork: return "noNetwork"
        case .waitingForRoutes: return "waitingForRoutes"
        case .noApps: return "noApps"
        case .active: return "active"
        case .paused: return "paused"
        }
    }

    /// The reason's wire code, nil for states that carry none.
    public var reasonCode: String? {
        switch self {
        case .paused(let r): return r.rawValue
        case .noApps(let c): return c.rawValue
        default: return nil
        }
    }

    /// For the serving sites, which take a FlowEngineState (no new public cases there). With the
    /// VPN down every app already goes direct, as the extension's state says too.
    var servingState: FlowEngineState {
        switch self {
        case .off: return .off
        case .waitingForHelper, .noNetwork, .waitingForRoutes: return .starting
        case .waitingForVPN, .noApps, .active: return .active
        case .paused(let p): return .paused(p)
        }
    }
}

/// One listed app's (or process rule's) counts under the Routes method. Never an app name.
public struct AppRoutesRuleCount: Codable, Equatable, Sendable {
    /// An Apps list entry's UUID, or a process rule's.
    public var ruleId: String
    public var running: Bool
    /// Addresses routed around the VPN for it now.
    public var addresses: Int
    public var ipv6: Int? = nil
    public var unaddressed: Int? = nil
    public var viaVPN: Int? = nil
    public var unreadable: Bool? = nil
    /// Its running processes, and the connections they hold now, when it runs. Diagnostics only.
    public var processes: Int? = nil
    public var connections: Int? = nil
    /// Of those connections, the ones another app's transparent proxy carries (Proxifier, say).
    public var proxied: Int? = nil
}

/// The Routes method in the `status` reply and `vpnb engine.*`. Counts only: no address, name or
/// host name.
public struct AppRoutesStatus: Codable, Equatable, Sendable {
    /// `AppRoutesState.code`.
    public var state: String
    /// `AppRoutesState.reasonCode`, omitted when the state carries none.
    public var reason: String? = nil
    public var addresses: Int
    public var runningApps: Int
    public var rules: [AppRoutesRuleCount]? = nil
    /// Addresses refused, by reason code.
    public var refused: [String: Int]? = nil
    public var ipv6: Int? = nil
    public var unaddressed: Int? = nil
    public var viaVPN: Int? = nil
    public var unreadable: Int? = nil
    public var directFailed: Int? = nil
    public var lastLearnedAt: Date? = nil
    /// The listed apps' running processes, the connections they hold now, and how many of those
    /// another app's transparent proxy carries. Diagnostics only.
    public var processes: Int? = nil
    public var connections: Int? = nil
    public var proxied: Int? = nil
}

/// One learned per-app route, for `vpnb engine.routes`.
public struct AppRouteEntry: Codable, Equatable, Sendable {
    public var address: String
    public var ruleId: String
    public var gateway: String
    public var firstSeen: Date
    public var lastSeen: Date
    public var expiresAt: Date? = nil
}

/// The `ActiveRoute.source` of a per-app route: "app:" and the rule's UUID.
enum AppRouteSource {
    static let prefix = "app:"

    static func source(for ruleID: String) -> String { prefix + ruleID }

    /// "app:" followed by a parseable UUID, so a service named "app:x" never collides.
    static func isAppRoute(_ source: String) -> Bool { ruleID(of: source) != nil }

    static func ruleID(of source: String) -> String? {
        guard source.hasPrefix(prefix) else { return nil }
        let id = String(source.dropFirst(prefix.count))
        return UUID(uuidString: id) == nil ? nil : id
    }

    /// The source is reserved: a service named "app:" and a UUID would have its routes taken for
    /// per-app routes and never removed. Such a name gets a space after the colon ("app: <uuid>"),
    /// which no longer parses; any other name is returned as it is.
    static func unreserved(_ name: String) -> String {
        guard isAppRoute(name) else { return name }
        return prefix + " " + name.dropFirst(prefix.count)
    }
}

/// The only writer of the per-app switch and method: the UI toggle, the Method picker, Use Routes
/// Instead and `vpnb engine.on|off|method` all go through it (design E.1).
@MainActor
final class PerAppSwitch: ObservableObject {
    static let shared = PerAppSwitch()

    private var subscriptions: Set<AnyCancellable> = []

    private init() {
        // Every value this facade reads: the config (switch, method, Apps list, rules), the Routes
        // engine and the extension's manager.
        let rm = RouteManager.shared
        let changes: [AnyPublisher<Void, Never>] = [
            rm.$config.map { _ in () }.eraseToAnyPublisher(),
            rm.appRoutes.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            FlowEngineManager.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(changes)
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &subscriptions)
    }

    private var manager: RouteManager { RouteManager.shared }

    /// The extension's switch (`FlowEngineManager.setEnabled`); a seam for tests.
    var setExtensionEnabled: (Bool) -> Void = { FlowEngineManager.shared.setEnabled($0) }
    /// Whether the extension's switch can be turned on on this Mac now; a seam for tests.
    var extensionSwitchEnabled: () -> Bool = { PerAppRouting.switchEnabled(FlowEngineManager.shared.state) }
    /// Where the extension's removal stands (`engine.remove`); a seam for tests.
    var extensionRemoval: () -> FlowEngineRemoval? = { FlowEngineManager.shared.removal }

    var method: PerAppMethod { manager.config.flowEngine.method }
    var isOn: Bool { manager.config.flowEngine.isOn }
    var routesState: AppRoutesState { manager.appRoutes.state }
    /// The state the serving sites show: the extension's under the system extension method, the
    /// Routes engine's mapped onto the extension's states under Routes.
    var servingState: FlowEngineState {
        method == .routes ? manager.appRoutes.state.servingState : FlowEngineManager.shared.state
    }
    /// The compiled Direct matchers of the config in use (listed apps that are on, or Custom
    /// process rules on a Direct route), whatever Pause or the kill switch do right now.
    var appRules: Int { Self.appRules(config: manager.config) }
    /// Why no app is routed when `appRules` is 0; nil when some is, and in VPN Only mode.
    var noAppsCause: AppRoutesState.NoAppsCause? { Self.noAppsCause(config: manager.config) }
    /// The teams the current method's policy declines (design L6): the extension's last confirmed
    /// policy under the system extension method, the Routes engine's last policy under Routes.
    var declinedTeams: [String] {
        method == .routes ? manager.appRoutes.policy?.declinedTeams ?? []
            : FlowEngineManager.shared.confirmed?.declinedTeams ?? []
    }

    /// The app's name for an `app:<uuid>` route source, nil for any other source (design L6): the
    /// Apps list entry's name (or its pattern), or the Custom process rule's pattern.
    func displayName(forSource source: String) -> String? {
        guard let rule = AppRouteSource.ruleID(of: source) else { return nil }
        return Self.displayName(ruleID: rule, config: manager.config)
    }

    static func displayName(ruleID: String, config: Config) -> String? {
        if let app = config.bypassApps.first(where: { $0.id.uuidString == ruleID }) {
            return app.name.flatMap { $0.isEmpty ? nil : $0 } ?? app.pattern
        }
        if let rule = config.rules.first(where: { $0.id.uuidString == ruleID && $0.matchType == .process }) {
            return rule.pattern
        }
        return nil
    }

    private static func compiled(_ config: Config) -> (mode: FlowPolicyCompiler.Mode, policy: FlowPolicy) {
        let input = FlowPolicyCompiler.Input(config: config, paused: false, killSwitchActive: false,
                                             physicalInterface: nil, tunnelOwnerTeams: [])
        return (input.mode, FlowPolicyCompiler.compile(input, generation: 0))
    }

    static func appRules(config: Config) -> Int {
        AppRoutesEngine.reachableDirectMatchers(compiled(config).policy).count
    }

    static func noAppsCause(config: Config) -> AppRoutesState.NoAppsCause? {
        let c = compiled(config)
        guard c.mode != .vpnOnly, AppRoutesEngine.reachableDirectMatchers(c.policy).isEmpty else { return nil }
        return AppRoutesEngine.noAppsCause(config: config, mode: c.mode)
    }

    func setOn(_ on: Bool) {
        switch method {
        case .systemExtension:
            setExtensionEnabled(on)
        case .routes:
            manager.config.flowEngine = manager.config.flowEngine.switched(on)
            manager.saveConfig()
        }
    }

    func setMethod(_ m: PerAppMethod) {
        guard m != method else { return }
        switch m {
        case .routes:
            // One save. Never setEnabled(false): that removes the extension and asks for the password.
            manager.config.flowEngine = manager.config.flowEngine.with(method: .routes)
            manager.saveConfig()
        case .systemExtension:
            let wasOn = isOn
            manager.config.flowEngine = manager.config.flowEngine.with(method: .systemExtension).switched(false)
            manager.saveConfig()
            // Saves enabled:true, forgets old failures and turns the extension on. Not where the
            // extension is unavailable: the switch stays off there (design L7).
            if wasOn, extensionSwitchEnabled() {
                setExtensionEnabled(true)
            }
        }
    }

    /// The `status` and `engine.status` field, for the chosen method.
    func status() -> FlowEngineStatus {
        var s: FlowEngineStatus
        switch method {
        case .routes:
            s = FlowEngineStatus(routes: manager.appRoutes.status, enabled: isOn, appRules: appRules,
                                 extensionInstalled: FlowEngineManager.shared.mayBeInstalled)
            // `engine.remove` works under Routes too, and scripts poll this field for it.
            s.removal = extensionRemoval()?.rawValue
        case .systemExtension:
            s = FlowEngineManager.shared.status()
            s.method = PerAppMethod.systemExtension.rawValue
            s.appRules = appRules
        }
        s.noAppsCause = noAppsCause?.rawValue
        return s
    }

    /// What turning the Routes method off left, for `vpnb engine.off`.
    struct RoutesOffOutcome: Equatable {
        /// Addresses still routed around the VPN for an app: a removal that failed keeps its
        /// route, and the engine tries it again.
        var remaining: Int
        /// Per-app adds still out, whose answer has not come; they are taken out when it does.
        var inFlight: Int
        /// The pass ran and nothing is left.
        var settled: Bool
        /// Another command turned per-app routing on again or changed the method during the wait:
        /// what this reply could say is no longer the state.
        var superseded = false
        /// Addresses the last run recorded (app-routes.json) that the launch cleanup has not
        /// removed or adopted yet: they may still be in the kernel.
        var lastRun = 0
    }

    /// The Routes switch off (`vpnb engine.off`), then the engine's pass at once rather than after
    /// the debounce, and a wait of at most `timeout` for its guarded teardown: until no per-app
    /// route is held and no add is out, until a removal fails (it waits for the engine's retry),
    /// or until the time is up. The answer says what is left; it never claims more.
    func turnRoutesOffAndWait(timeout: TimeInterval = 5) async -> RoutesOffOutcome {
        setOn(false)
        let engine = manager.appRoutes
        // Any change of the per-app setting during the wait, even one turned back at once (on,
        // then off again; an import, a profile switch), means this answer is not about our off.
        func key(_ f: FlowEngineSetting) -> [String] { [String(f.enabled), String(f.routesEnabled), f.method.rawValue] }
        let ours = key(manager.config.flowEngine)
        var changed = false
        let watch = manager.$config.sink { if key($0.flowEngine) != ours { changed = true } }
        defer { watch.cancel() }
        // A retry already due says nothing about this pass; only one scheduled during it does.
        let retryDueBefore = engine.retryScheduled
        engine.requestSync()
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if changed || isOn || method != .routes {
                let left = routesLeft()
                return RoutesOffOutcome(remaining: left.remaining, inFlight: left.inFlight, settled: false, superseded: true)
            }
            let left = routesLeft()
            let passRan = engine.state == .off
            if passRan && left.remaining == 0 && left.inFlight == 0 && left.lastRun == 0 {
                return RoutesOffOutcome(remaining: 0, inFlight: 0, settled: true)
            }
            if (passRan && !retryDueBefore && engine.retryScheduled) || Date() >= deadline {
                return RoutesOffOutcome(remaining: left.remaining, inFlight: left.inFlight, settled: false,
                                        lastRun: left.lastRun)
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func routesLeft() -> (remaining: Int, inFlight: Int, lastRun: Int) {
        let held = Set(manager.activeRoutes.filter { AppRouteSource.isAppRoute($0.source) }.map(\.destination))
        // Until the launch cleanup has run, the last run's ledger may name routes still in the
        // kernel with no entry here (a crash, then a launch with the helper not ready).
        let engine = manager.appRoutes
        let lastRun = engine.launchLedgerHandled ? 0
            : engine.ledgerAllDestinations().subtracting(held).subtracting(manager.pendingAppKernelAdds.keys).count
        return (held.count, manager.pendingAppKernelAdds.count, lastRun)
    }

    /// The Routes engine's counts under the Routes method; nil under the system extension.
    func routesStatus() -> AppRoutesStatus? { method == .routes ? manager.appRoutes.status : nil }
    func learnedRoutes() -> [AppRouteEntry] { manager.appRoutes.entries() }
    func routedCount(ruleID: String) -> Int { manager.appRoutes.routedCount(ruleID: ruleID) }
    /// Whether an Apps list entry or process rule has a process running now (Routes method only).
    func isRunning(ruleID: String) -> Bool { method == .routes && manager.appRoutes.isRunning(ruleID: ruleID) }
}
