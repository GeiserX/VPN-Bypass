// FlowEngineState.swift
// What per-app routing (the opt-in Network Extension engine) is doing, in the words every
// surface uses: the General page's group, the Rules page's notes, `vpnb engine.status` and the
// `status` reply. Pure, so it is tested without the extension.
//
// Design: docs/design/NETWORK-EXTENSION-DESIGN.md, section 5 (the states) and 3.7 (failures).
// In every state but `active` the kernel engine runs as it always does, and process rules say
// why nothing serves them.

import Foundation

/// The engine's state. `public`: `vpnb` decodes it from `FlowEngineStatus`.
public enum FlowEngineState: Equatable, Sendable {
    public enum Unavailable: String, Codable, Sendable {
        /// macOS 14 or older: the flow APIs per-app routing uses arrived in macOS 15.
        case needsMacOS15
        /// A build without the extension or its entitlements (a dev or CI build).
        case notInThisBuild
    }

    public enum Blocked: String, Codable, Sendable {
        /// A profile installed by the Mac's administrator forbids it (system extension policy
        /// with AllowUserOverrides false, or a refused configuration).
        case forbiddenByPolicy
        /// The app does not run from /Applications (`unsupportedParentBundleLocation`).
        case notInApplications
        /// macOS finishes the activation after a restart.
        case needsRestart
        /// Another app's transparent proxy is active (`ProxyCoexistence`): two on one Mac can stall
        /// every connection (issue #297). It waits for Turn On Anyway, or for that proxy to stop.
        case otherTransparentProxy
    }

    public enum Paused: String, Codable, Sendable {
        /// The app's Pause.
        case pause
        /// The VPN sends every connection into its tunnel (`includeAllNetworks`/`enforceRoutes`).
        case killSwitch
        /// VPN Only mode: per-app routing never runs there.
        case vpnOnly
    }

    public enum Failed: String, Codable, Sendable {
        /// The extension stopped (a crash) or went silent; the app starts it once by itself.
        case stoppedRestarting
        /// It stopped twice within 10 minutes, so the app turned per-app routing off.
        case stoppedTwice
        /// The activation request failed for another reason (its code is logged).
        case activationFailed
        /// The session would not start.
        case startFailed
        /// The user said no to the proxy configuration, so per-app routing is off again.
        case configurationDeclined
        /// Connections stalled while it ran and worked once its session stopped, so the app
        /// turned it off (`PerAppSafetyNet`, issue #297).
        case connectionsStalled
    }

    case unavailable(Unavailable)
    case off
    /// The activation request is filed; the user has not allowed the extension yet.
    case awaitingExtensionApproval
    /// The extension is allowed; macOS is asking whether VPN Bypass may add the proxy configuration.
    case awaitingConfigApproval
    case blocked(Blocked)
    case starting
    case active
    case paused(Paused)
    /// The running extension does not read this app's policy: its replacement waits for approval.
    case updateWaiting
    case failed(Failed)

    /// The wire code (`vpnb engine.status`, `status`).
    public var code: String {
        switch self {
        case .unavailable: return "unavailable"
        case .off: return "off"
        case .awaitingExtensionApproval: return "awaitingExtensionApproval"
        case .awaitingConfigApproval: return "awaitingConfigApproval"
        case .blocked: return "blocked"
        case .starting: return "starting"
        case .active: return "active"
        case .paused: return "paused"
        case .updateWaiting: return "updateWaiting"
        case .failed: return "failed"
        }
    }

    /// The reason's wire code, nil for states that carry none.
    public var reasonCode: String? {
        switch self {
        case .unavailable(let r): return r.rawValue
        case .blocked(let r): return r.rawValue
        case .paused(let r): return r.rawValue
        case .failed(let r): return r.rawValue
        default: return nil
        }
    }

    /// The extension serves process rules with the Direct route.
    public var servesRules: Bool { self == .active }

    /// Why process rules do nothing in this state; nil when it serves them.
    var ruleReason: ProcessRule.InactiveReason? {
        switch self {
        case .active: return nil
        case .unavailable: return .perAppRoutingNotAvailable
        case .off: return .perAppRoutingOff
        case .awaitingExtensionApproval, .awaitingConfigApproval: return .perAppRoutingWaitingForApproval
        case .blocked: return .perAppRoutingBlocked
        case .starting: return .perAppRoutingStarting
        case .paused: return .perAppRoutingPaused
        case .updateWaiting: return .perAppRoutingUpdateWaiting
        case .failed: return .perAppRoutingFailed
        }
    }

    /// One line for the General page's group and the dropdown.
    func line(in bundle: Bundle = .main) -> String {
        switch self {
        case .unavailable(.needsMacOS15):
            return String(localized: "Needs macOS 15 or later.", bundle: bundle)
        case .unavailable(.notInThisBuild):
            return String(localized: "Not in this build of VPN Bypass.", bundle: bundle)
        case .off:
            return String(localized: "Off. Every app follows your routes, as before.", bundle: bundle)
        case .awaitingExtensionApproval:
            return String(localized: "Waiting for you to allow the extension in System Settings > General > Login Items & Extensions > Network Extensions.", bundle: bundle)
        case .awaitingConfigApproval:
            return String(localized: "Waiting for you to allow the proxy configuration macOS is asking about.", bundle: bundle)
        case .blocked(.forbiddenByPolicy):
            return String(localized: "Blocked: a profile installed by this Mac's administrator does not allow it.", bundle: bundle)
        case .blocked(.notInApplications):
            return String(localized: "Blocked: macOS runs it only when VPN Bypass is in the Applications folder.", bundle: bundle)
        case .blocked(.needsRestart):
            return String(localized: "macOS finishes turning it on after you restart the Mac.", bundle: bundle)
        case .blocked(.otherTransparentProxy):
            return String(localized: "Another app's transparent proxy is active. macOS can stall every connection when two run together, so per-app routing has not started.", bundle: bundle)
        case .starting:
            return String(localized: "Starting…", bundle: bundle)
        case .active:
            return String(localized: "On. Apps in your rules go around the VPN.", bundle: bundle)
        case .paused(.pause):
            return String(localized: "Paused with your routes. Listed apps use the VPN until you resume.", bundle: bundle)
        case .paused(.killSwitch):
            return String(localized: "Standing down: the VPN sends every connection into its tunnel, so listed apps use the VPN.", bundle: bundle)
        case .paused(.vpnOnly):
            return String(localized: "Not used in VPN Only mode.", bundle: bundle)
        case .updateWaiting:
            return String(localized: "An update of the extension is waiting for approval in System Settings. Until then listed apps use the VPN.", bundle: bundle)
        case .failed(.stoppedRestarting):
            return String(localized: "Per-app routing stopped; your listed apps use the VPN. Starting it again.", bundle: bundle)
        case .failed(.stoppedTwice):
            return String(localized: "Per-app routing stopped twice within 10 minutes, so it was turned off. Your listed apps use the VPN.", bundle: bundle)
        case .failed(.activationFailed):
            return String(localized: "macOS could not turn the extension on. Your listed apps use the VPN.", bundle: bundle)
        case .failed(.startFailed):
            return String(localized: "Per-app routing would not start. Your listed apps use the VPN.", bundle: bundle)
        case .failed(.configurationDeclined):
            return String(localized: "The proxy configuration was not allowed, so per-app routing is off. Nothing else changed.", bundle: bundle)
        case .failed(.connectionsStalled):
            return String(localized: "Connections stalled while per-app routing ran and worked again once it stopped, so it was turned off. Another app's network extension is likely in the way.", bundle: bundle)
        }
    }

    /// The blocked line with the proxies' names (`ProxyCoexistenceReport.activeNames`).
    static func otherProxyLine(names: String, in bundle: Bundle = .main) -> String {
        String(localized: "Another app's transparent proxy is active (\(names)). macOS can stall every connection when two run together, so per-app routing has not started.", bundle: bundle)
    }

    /// States where System Settings holds the next step.
    var waitsInSystemSettings: Bool {
        self == .awaitingExtensionApproval || self == .updateWaiting
    }

    /// What an `OSSystemExtensionError` code means for the engine (SystemExtensions'
    /// `OSSystemExtensionErrorCode`): 2 missing entitlement is a build without the extension; 3
    /// the app outside /Applications; 10 a system policy (MDM); 13 an authorization the user did
    /// not give. The rest fail with the code in the log, so the switch stays usable for a retry.
    /// 4 (extension not found) is one of them: a request is filed only when `support` found the
    /// extension in the bundle, so 4 means macOS's own record of it is broken (a replacement left
    /// half done, issue #297), not this build. As `unavailable` it greyed out the switch for good.
    static func forActivationError(code: Int) -> FlowEngineState {
        switch code {
        case 2: return .unavailable(.notInThisBuild)
        case 3: return .blocked(.notInApplications)
        case 10: return .blocked(.forbiddenByPolicy)
        default: return .failed(.activationFailed)
        }
    }
}

/// Where taking the extension off the Mac stands (turning per-app routing off, or Remove
/// Extension). Its wire code is the raw value.
public enum FlowEngineRemoval: String, Codable, Sendable {
    /// The configuration is being removed, or the deactivation waits for the administrator password.
    case removing
    case removed
    /// macOS removes the extension after a restart.
    case needsRestart
    /// The configuration or the extension could not be removed (the code is logged).
    case failed

    /// One line for the General page's group.
    func line(in bundle: Bundle = .main) -> String {
        switch self {
        case .removing:
            return String(localized: "Removing the extension from this Mac. macOS asks for an administrator password.", bundle: bundle)
        case .removed:
            return String(localized: "The extension is removed from this Mac.", bundle: bundle)
        case .needsRestart:
            return String(localized: "macOS removes the extension when you restart the Mac.", bundle: bundle)
        case .failed:
            return String(localized: "The extension could not be removed. Try again, or see Troubleshooting for the manual steps.", bundle: bundle)
        }
    }
}

/// Per rule, what the extension did with its app's connections since it started.
public struct FlowEngineRuleCounters: Codable, Equatable, Sendable {
    /// A rule's UUID, or an Apps list entry's. Never an app name.
    public var ruleId: String
    /// Connections carried around the VPN.
    public var claimed: Int
    /// Connections that arrived bound to a network interface, which per-app routing cannot serve.
    public var bound: Int
}

/// Per-app routing in the `status` reply and `vpnb engine.*`. Includes other network products, never listed apps, addresses or host names.
public struct FlowEngineStatus: Codable, Equatable, Sendable {
    /// The switch in Settings > General (saved in config.json).
    public var enabled: Bool
    /// `FlowEngineState.code`.
    public var state: String
    /// `FlowEngineState.reasonCode`, omitted when the state carries none.
    public var reason: String? = nil
    /// The generation of the last policy the extension confirmed.
    public var policyGeneration: Int? = nil
    /// The extension's version, from its last reply.
    public var extensionVersion: String? = nil
    /// The extension runs another version than the app: its replacement waits.
    public var updateWaiting: Bool? = nil
    /// Per rule: connections claimed and connections declined because they arrived bound.
    public var rules: [FlowEngineRuleCounters]? = nil
    /// Flows declined, by reason code.
    public var declined: [String: Int]? = nil
    /// Times the lease ran out without a fresh push.
    public var leaseExpiries: Int? = nil
    /// `FlowEngineRemoval` code of the last removal, omitted when none ran since launch.
    public var removal: String? = nil
    /// `FlowEngineStartRetry` code: when a failed start is tried again; omitted otherwise.
    public var retry: String? = nil
    /// Other apps' transparent proxies running now (`ProxyCoexistence`), by app name; omitted when
    /// none. Product names of what is installed, never an app the user listed.
    public var otherProxies: [String]? = nil
    /// idle, inactive (disabled), invalidTargets, noBaseline, recoveryArmed, watching, confirming, rechecking, backingOff
    /// or tripped. Omitted when switched off normally or without a probe implementation.
    public var safetyNet: String? = nil
    /// Counts of ignored targets, never their values.
    public var safetyNetTargetWarning: String? = nil
    /// The guard denied a start but the existing configuration or session may still be active.
    public var shutdownUnconfirmed: Bool? = nil
    /// blocked or allowed at start, unapproved if a new proxy appears, unreadable if
    /// the store could not be checked. Omitted for a clear result or when switched off.
    public var coexistence: String? = nil
    /// `PerAppMethod` raw value: "systemExtension" or "routes". Omitted by builds before 6.7.0.
    public var method: String? = nil
    /// The compiled Direct matchers (listed apps and process rules that skip the VPN).
    public var appRules: Int? = nil
    /// Why no app is routed when `appRules` is 0: emptyList, allOff or noDirectRule.
    /// Omitted when some app is, in VPN Only mode, and by builds before 6.7.0.
    public var noAppsCause: String? = nil
    /// The extension may still be installed, though the Routes method does not use it.
    public var extensionInstalled: Bool? = nil
    /// The Routes method's counts; omitted under the system extension method.
    public var routes: AppRoutesStatus? = nil

    /// Per-app routing by the Routes method: `state` and `reason` are `AppRoutesState.code` and
    /// `reasonCode`, which an older `vpnb` prints as they are.
    public init(routes: AppRoutesStatus, enabled: Bool, appRules: Int, extensionInstalled: Bool) {
        self.enabled = enabled
        self.state = routes.state
        self.reason = routes.reason
        self.method = PerAppMethod.routes.rawValue
        self.appRules = appRules
        if routes.state == AppRoutesState.noApps(.allOff).code { self.noAppsCause = routes.reason }
        self.extensionInstalled = extensionInstalled
        self.routes = routes
    }

    public init(enabled: Bool, state: FlowEngineState, reply: FlowEngineReplySummary? = nil, appVersion: String? = nil,
                removal: FlowEngineRemoval? = nil, retry: FlowEngineStartRetry? = nil, safetyNet: String? = nil,
                safetyNetTargetWarning: String? = nil, shutdownUnconfirmed: Bool = false,
                coexistence: CoexistenceGuard = .clear, otherProxies: [String] = []) {
        self.enabled = enabled
        self.safetyNet = safetyNet
        self.safetyNetTargetWarning = safetyNetTargetWarning
        self.shutdownUnconfirmed = shutdownUnconfirmed ? true : nil
        self.removal = removal?.rawValue
        self.retry = retry?.rawValue
        if coexistence != .clear {
            self.coexistence = coexistence.rawValue
            self.otherProxies = otherProxies.isEmpty ? nil : otherProxies
        }
        self.state = state.code
        self.reason = state.reasonCode
        // Also with no reply: a replacement waiting for approval has none.
        if state == .updateWaiting { updateWaiting = true }
        guard let reply else { return }
        policyGeneration = reply.policyGeneration
        extensionVersion = reply.extensionVersion
        if let ext = reply.extensionVersion, let appVersion, ext != appVersion { updateWaiting = true }
        let ids = Set(reply.claimedByRule.keys).union(reply.boundByRule.keys)
        rules = ids.isEmpty ? nil : ids.sorted().map {
            FlowEngineRuleCounters(ruleId: $0, claimed: reply.claimedByRule[$0] ?? 0, bound: reply.boundByRule[$0] ?? 0)
        }
        declined = reply.declined.isEmpty ? nil : reply.declined
        leaseExpiries = reply.leaseExpiries == 0 ? nil : reply.leaseExpiries
    }

    /// The `vpnb engine.status` text.
    public var textLines: [String] {
        var line = "per-app routing: \(state)"
        if let reason { line += " (\(reason))" }
        if let method { line += "  method: \(method)" }
        line += enabled ? "  switch: on" : "  switch: off"
        if let appRules { line += "  app rules: \(appRules)" }
        if let policyGeneration { line += "  generation: \(policyGeneration)" }
        if let extensionVersion { line += "  extension: \(extensionVersion)" }
        if updateWaiting == true { line += "  update waiting" }
        if let removal { line += "  extension removal: \(removal)" }
        if let safetyNet { line += "  safety net: \(safetyNet)" }
        if let safetyNetTargetWarning { line += "  " + safetyNetTargetWarning }
        switch retry.flatMap(FlowEngineStartRetry.init(rawValue:)) {
        case .waitingForNetwork: line += "  retry: when the network is up"
        case .onNextChange: line += "  retry: on the next change of the network or the settings"
        case nil: break
        }
        var out = [line]
        if let r = routes {
            var routeLine = "  routes: \(r.addresses) addresses for \(r.runningApps) running apps; via VPN \(r.viaVPN ?? 0); ipv6 \(r.ipv6 ?? 0); no address \(r.unaddressed ?? 0); unreadable \(r.unreadable ?? 0)"
            // What the socket reader saw, so a status with every count at 0 tells an idle app from
            // connections it could not see. Absent from an app older than 6.7.1.
            if let p = r.processes, let c = r.connections {
                routeLine += "; processes \(p); connections \(c); through another proxy \(r.proxied ?? 0)"
            }
            if let ref = r.refused, !ref.isEmpty {
                let parts = ref.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
                routeLine += "; refused \(parts)"
            }
            out.append(routeLine)
            out.append("  routes are per address: any app that reaches these addresses skips the VPN too")
        }
        if appRules == 0, enabled, let noAppsCause {
            out.append("  no app to route: \(noAppsCause)")
        }
        if shutdownUnconfirmed == true {
            out.append("  shutdown unconfirmed. The existing configuration or session may still be active. Retrying.")
        }
        if let coexistence {
            let names = (otherProxies ?? []).joined(separator: ", ")
            switch coexistence {
            case CoexistenceGuard.blocked.rawValue:
                // Only once the old session is known to be gone do listed apps follow the routes.
                let meanwhile = shutdownUnconfirmed == true ? "" : " Listed apps follow your domain, service and IP routes meanwhile, like every other app."
                out.append("  another app's transparent proxy runs (\(names)): start blocked, since two can stall every connection.\(meanwhile) vpnb engine.on anyway=yes approves them until VPN Bypass quits or routing turns off")
            case CoexistenceGuard.unapproved.rawValue:
                out.append("  another proxy is running without approval (\(names)). The next start will wait for approval.")
            case CoexistenceGuard.unreadable.rawValue:
                out.append(state == "blocked" ? "  couldn't check other proxies. Waiting for a clear scan or approval."
                           : "  couldn't check other proxies; routing continued")
            default:
                out.append("  started beside another app's transparent proxy (\(names)), allowed with turn on anyway")
            }
        }
        for r in rules ?? [] {
            out.append("  rule \(r.ruleId): \(r.claimed) around the VPN, \(r.bound) bound to an interface (not served)")
        }
        if let failed = declined?["nameLookupFailed"] {
            out.append("  nameLookupFailed: \(failed) lookups failed on the physical interface")
        }
        return out
    }
}

/// When a failed start is tried again (`engine.status`'s `retry`).
public enum FlowEngineStartRetry: String, Codable, Sendable {
    /// The network is down or not reported yet: the start runs again once it is up.
    case waitingForNetwork
    /// The network is up: the start runs again on the next change, at most every 30 s.
    case onNextChange
}

/// The parts of the extension's reply the app keeps (`FlowPolicyReply`, copied so this file
/// stays free of the policy target in its public API).
public struct FlowEngineReplySummary: Equatable, Sendable {
    public var policyGeneration: Int
    public var extensionVersion: String?
    public var claimedByRule: [String: Int]
    public var boundByRule: [String: Int]
    public var declined: [String: Int]
    public var leaseExpiries: Int

    public init(policyGeneration: Int = 0, extensionVersion: String? = nil, claimedByRule: [String: Int] = [:],
                boundByRule: [String: Int] = [:], declined: [String: Int] = [:], leaseExpiries: Int = 0) {
        self.policyGeneration = policyGeneration
        self.extensionVersion = extensionVersion
        self.claimedByRule = claimedByRule
        self.boundByRule = boundByRule
        self.declined = declined
        self.leaseExpiries = leaseExpiries
    }
}
