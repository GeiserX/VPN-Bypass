// PerAppContract.swift
// The shared shapes of per-app routing's two methods (issue #297): the Routes method's states and
// counts, the source tag of its routes, and `PerAppSwitch`, the one writer of the switch and the
// method. Design: docs/design/PER-APP-ROUTES-METHOD.md, sections C.1, E and G.3.

import Foundation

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
}

/// The only writer of the per-app switch and method: the UI toggle, the Method picker, Use Routes
/// Instead and `vpnb engine.on|off|method` all go through it (design E.1).
@MainActor
final class PerAppSwitch: ObservableObject {
    static let shared = PerAppSwitch()

    private init() {}

    private var manager: RouteManager { RouteManager.shared }

    var method: PerAppMethod { manager.config.flowEngine.method }
    var isOn: Bool { manager.config.flowEngine.isOn }
    var routesState: AppRoutesState { manager.appRoutes.state }
    /// The state the serving sites show: the extension's under the system extension method.
    var servingState: FlowEngineState { FlowEngineManager.shared.state }
    /// The compiled Direct matchers.
    var appRules: Int { 0 }
    var noAppsCause: AppRoutesState.NoAppsCause? { nil }
    /// The teams the current method's policy declines (design L6): the extension's last confirmed
    /// policy under the system extension method.
    var declinedTeams: [String] { FlowEngineManager.shared.confirmed?.declinedTeams ?? [] }

    /// The app's name for an `app:<uuid>` route source, nil for any other source (design L6).
    func displayName(forSource source: String) -> String? { nil }

    func setOn(_ on: Bool) {
        switch method {
        case .systemExtension:
            FlowEngineManager.shared.setEnabled(on)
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
            if wasOn, PerAppRouting.switchEnabled(FlowEngineManager.shared.state) {
                FlowEngineManager.shared.setEnabled(true)
            }
        }
    }

    func status() -> FlowEngineStatus { FlowEngineManager.shared.status() }
    func routesStatus() -> AppRoutesStatus? { nil }
    func learnedRoutes() -> [AppRouteEntry] { [] }
    func routedCount(ruleID: String) -> Int { 0 }
}
