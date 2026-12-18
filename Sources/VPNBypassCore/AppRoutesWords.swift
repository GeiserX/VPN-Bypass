// AppRoutesWords.swift
// The user-facing words for per-app routing's Routes method and the Method picker: state lines,
// method details, explanation notes, Apps row details, and Status summary. Pure, so every string
// is tested without running the engine.
//
// Design: docs/design/PER-APP-ROUTES-METHOD.md, sections G.1 and G.2.

import Foundation

extension PerAppMethod {
    /// Picker label. When the system extension is unavailable on this Mac, says so without
    /// changing the saved choice.
    func label(extensionAvailable: Bool, in bundle: Bundle = .main) -> String {
        switch self {
        case .systemExtension:
            return extensionAvailable
                ? String(localized: "System extension", bundle: bundle)
                : String(localized: "System extension (needs macOS 15)", bundle: bundle)
        case .routes:
            return String(localized: "Routes", bundle: bundle)
        }
    }

    /// One-line explanation under the Method picker.
    func detail(in bundle: Bundle = .main) -> String {
        switch self {
        case .systemExtension:
            return String(localized: "Moves each connection of a listed app as it opens. Needs your approval in System Settings, and waits while another transparent proxy such as Proxifier runs.", bundle: bundle)
        case .routes:
            return String(localized: "Adds a route around the VPN for each server a listed app connects to. Needs no extension or approval, and works beside Proxifier.", bundle: bundle)
        }
    }
}

extension AppRoutesState {
    /// One line for Settings > General > Per-app routing under the Routes method.
    func line(status: AppRoutesStatus? = nil, hasActiveProfile: Bool = false, in bundle: Bundle = .main) -> String {
        switch self {
        case .off:
            return FlowEngineState.off.line(in: bundle)
        case .waitingForHelper:
            return String(localized: "Waiting for the helper to update. Until then, listed apps use the VPN.", bundle: bundle)
        case .waitingForVPN:
            return String(localized: "Ready. Starts when the VPN connects.", bundle: bundle)
        case .noNetwork:
            return String(localized: "Waiting for a network with a router.", bundle: bundle)
        case .waitingForRoutes:
            return String(localized: "Waiting for your routes to be applied again (Refresh or reconnect).", bundle: bundle)
        case .paused(let reason):
            return FlowEngineState.paused(reason).line(in: bundle)
        case .noApps(let cause):
            return AppRoutesWords.noAppsLine(cause: cause, hasActiveProfile: hasActiveProfile, in: bundle)
        case .active:
            var text: String
            if let status, status.runningApps > 0 {
                let n = status.addresses
                let m = status.runningApps
                text = String(localized: "Active. \(n) servers routed around the VPN for \(m) running apps.", bundle: bundle)
            } else {
                text = String(localized: "Active. None of the listed apps is running.", bundle: bundle)
            }
            if let k = status?.viaVPN, k > 0 {
                text += " " + String(localized: "\(k) connections are still in the VPN (opened before their route).", bundle: bundle)
            }
            if let i = status?.ipv6, i > 0 {
                text += " " + String(localized: "\(i) IPv6 connections keep their normal route.", bundle: bundle)
            }
            if let u = status?.unaddressed, u > 0 {
                text += " " + String(localized: "\(u) connections show no address (another proxy may carry them).", bundle: bundle)
            }
            if let f = status?.directFailed, f > 0 {
                text += " " + String(localized: "The direct path failed for \(f) servers; they use the VPN again for 30 minutes.", bundle: bundle)
            }
            if let lim = status?.refused?["limit"], lim > 0 {
                text += " " + String(localized: "Some servers were not routed: limit reached.", bundle: bundle)
            }
            return text
        }
    }
}

/// Pure word builders for the Routes method across General, Apps, and Status.
enum AppRoutesWords {
    /// Explanation shown under the Routes method in Settings > General > Per-app routing.
    static func explanation(in bundle: Bundle = .main) -> String {
        String(localized: "VPN Bypass watches the connections of the apps on your Apps list and sends the servers they reach around the VPN. Good to know: the first connection to a new server goes through the VPN, and if it is still open when its route is added it may stall until the app reconnects. Any other app that reaches those same servers also skips the VPN. IPv6 connections keep their normal route. Apps run by another user or by the system are not seen. Connections that another proxy app sends to a proxy server keep that path; set the app to Direct there. A route goes about 10 minutes after the apps stop using it (up to an hour while another app keeps a connection to that server open), and at once when you turn this off.", bundle: bundle)
    }

    static func offNote(in bundle: Bundle = .main) -> String {
        String(localized: "Turning it off removes these routes at once. A connection that is still open to one of these servers may stall until the app reconnects.", bundle: bundle)
    }

    static func pauseNote(in bundle: Bundle = .main) -> String {
        String(localized: "Pause takes these routes out too.", bundle: bundle)
    }

    static func useRoutesInsteadNote(names: String, in bundle: Bundle = .main) -> String {
        String(localized: "Routes works beside \(names): it moves the connections that proxy makes directly, not the ones it sends to a proxy server.", bundle: bundle)
    }

    static func extensionInstalledUnusedNote(in bundle: Bundle = .main) -> String {
        String(localized: "The system extension is still installed but not used.", bundle: bundle)
    }

    static func noAppsLine(cause: AppRoutesState.NoAppsCause, hasActiveProfile: Bool, in bundle: Bundle = .main) -> String {
        switch cause {
        case .emptyList, .allOff:
            var text = String(localized: "On, but no app on the Apps list is turned on, so nothing skips the VPN.", bundle: bundle)
            if hasActiveProfile {
                text += " " + String(localized: "The Apps list belongs to the current network profile.", bundle: bundle)
            }
            return text
        case .noDirectRule:
            return String(localized: "On, but no rule for an app uses the Direct route.", bundle: bundle)
        }
    }

    /// Detail text on an Apps page row (and a process rule's row) while the Routes method is
    /// serving. Nil with no sample: the engine counts only while active (none while it waits for
    /// the VPN, say), and no count says nothing about whether the app runs.
    static func appRowDetail(count: AppRoutesRuleCount?, in bundle: Bundle = .main) -> String? {
        guard let count else { return nil }
        if count.unreadable == true {
            return String(localized: "Routes can't read its connections (it may run as another user)", bundle: bundle)
        }
        guard count.running else {
            return String(localized: "Not running", bundle: bundle)
        }
        let n = count.addresses
        var text = String(localized: "Running · \(n) servers around the VPN", bundle: bundle)
        if (count.ipv6 ?? 0) > 0 {
            text += String(localized: " · also uses IPv6, which keeps its normal route", bundle: bundle)
        }
        return text
    }

    /// Shared-destination caveat added to the Apps page notice under the Routes method.
    static func appsSharedDestinationNotice(in bundle: Bundle = .main) -> String {
        String(localized: "Routes works per server address: any other app that reaches the same servers also skips the VPN.", bundle: bundle)
    }

    /// Status tab per-app routing line for either method.
    static func statusLine(method: PerAppMethod, routesState: AppRoutesState, routesStatus: AppRoutesStatus?,
                           extensionState: FlowEngineState, in bundle: Bundle = .main) -> String {
        switch method {
        case .routes:
            if routesState == .active, let status = routesStatus {
                let n = status.addresses
                let m = status.runningApps
                return String(localized: "Per-app routing (Routes): \(n) servers for \(m) apps", bundle: bundle)
            }
            let detail = routesState.line(status: routesStatus, in: bundle)
            return String(localized: "Per-app routing (Routes): \(detail)", bundle: bundle)
        case .systemExtension:
            let detail = extensionState.line(in: bundle)
            return String(localized: "Per-app routing (System extension): \(detail)", bundle: bundle)
        }
    }

    /// Label for an `app:<uuid>` route source in Status and the menu.
    static func appSourceLabel(name: String, in bundle: Bundle = .main) -> String {
        String(localized: "\(name) (app)", bundle: bundle)
    }
}
