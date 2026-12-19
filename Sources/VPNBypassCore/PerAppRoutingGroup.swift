// PerAppRoutingGroup.swift
// Settings > General > Per-app routing: the opt-in switch for the Network Extension engine, what
// it does and what macOS will ask before any system prompt, its state, and its counts.
//
// Design: docs/design/NETWORK-EXTENSION-DESIGN.md, section 5. Off by default; off is the old way.

import AppKit
import SwiftUI

/// The group's words, pure so they are tested.
enum PerAppRouting {
    /// What it does and what it leaves alone, shown before anything is turned on.
    static func explanation(in bundle: Bundle = .main) -> String {
        String(localized: "Apps on the Apps list (Bypass mode), or named in a rule with the Direct route (Custom mode), skip the VPN for their TCP connections to public IPv4 addresses. Everything else keeps its normal route, which may be the VPN: IPv6, connections an app binds to a network interface itself, local and private addresses, and the VPN client's own traffic. Domain, service and IP rules keep working as before, for every app.", bundle: bundle)
    }

    /// The two approvals, said before the first system prompt.
    static func approvals(in bundle: Bundle = .main) -> String {
        String(localized: "Turning it on asks twice: first allow the extension in System Settings > General > Login Items & Extensions > Network Extensions (with your password), then allow VPN Bypass to add a proxy configuration. If you say no, nothing else changes. Turning it on or off resets the open connections of the apps you named.", bundle: bundle)
    }

    /// While on: what Pause does and does not do (3.7).
    static func pauseNote(in bundle: Bundle = .main) -> String {
        String(localized: "Pause stands it down too, but new connections still pass through the extension; only turning it off takes it out of the way.", bundle: bundle)
    }

    /// Bypass mode serves the Apps list and Custom its rules for apps; VPN Only has nothing for it.
    static func modeNote(_ mode: RouteManager.RoutingMode, in bundle: Bundle = .main) -> String? {
        mode == .vpnOnly
            ? String(localized: "It does not run in VPN Only mode. In Bypass mode it serves the Apps list, in Custom mode the rules for apps.", bundle: bundle)
            : nil
    }

    /// The counts since the extension started, nil before the first reply.
    static func countsLine(_ reply: FlowEngineReplySummary?, in bundle: Bundle = .main) -> String? {
        guard let reply else { return nil }
        let claimed = reply.claimedByRule.values.reduce(0, +)
        let bound = reply.boundByRule.values.reduce(0, +)
        var line = String(localized: "\(claimed) connections went around the VPN since the extension started.", bundle: bundle)
        if bound > 0 {
            line += " " + String(localized: "\(bound) came bound to a network interface, which per-app routing cannot serve.", bundle: bundle)
        }
        return line
    }

    /// While on: turning it off is the old way, and takes the extension off the Mac.
    static func offNote(in bundle: Bundle = .main) -> String {
        String(localized: "Turning it off removes the extension and its configuration from this Mac, so every app follows your routes as before. macOS asks for an administrator password, and turning it on again asks for both approvals again.", bundle: bundle)
    }

    /// While another app's transparent proxy holds it: app entries have no route of their own
    /// (routes work per destination and cannot tell apps apart), so a listed app goes where the
    /// routes send its destination, like any app. Those routes also apply to the connections the
    /// other proxy opens itself, since those follow the routing table (#297).
    static func otherProxyRoutesNote(in bundle: Bundle = .main) -> String {
        String(localized: "While it waits, listed apps are routed like every other app: by your domain, service and IP routes, which also apply to the connections that proxy opens itself.", bundle: bundle)
    }

    /// Remove Extension shows while the switch is off and something of it may be left: after
    /// a turn-off the app made by itself, a declined configuration, or a removal that failed.
    static func showsRemoveButton(enabled: Bool, state: FlowEngineState, mayBeInstalled: Bool, removal: FlowEngineRemoval?) -> Bool {
        guard !enabled, switchEnabled(state), removal != .removing else { return false }
        return mayBeInstalled
    }

    /// The extension runs another version than the app while the state still serves.
    static func updateNote(in bundle: Bundle = .main) -> String {
        String(localized: "An update of the extension is waiting for approval in System Settings.", bundle: bundle)
    }

    /// The line under the switch: the state's, with the other proxies' names while the guard
    /// holds it (`ProxyCoexistence`). With 0 compiled Direct matchers while active, says so.
    static func stateLine(_ state: FlowEngineState, coexistence: ProxyCoexistenceReport?,
                          shutdownUnconfirmed: Bool = false, appRules: Int? = nil,
                          noAppsCause: AppRoutesState.NoAppsCause? = nil,
                          hasActiveProfile: Bool = false, in bundle: Bundle = .main) -> String {
        if state == .active, appRules == 0 {
            return AppRoutesWords.noAppsLine(cause: noAppsCause ?? .allOff,
                                             hasActiveProfile: hasActiveProfile, in: bundle)
        }
        if state == .blocked(.otherTransparentProxy), let names = coexistence?.activeNames, !names.isEmpty {
            if shutdownUnconfirmed {
                return String(localized: "Another proxy is active (\(names)). macOS hasn't confirmed that per-app routing stopped. Retrying.", bundle: bundle)
            }
            return FlowEngineState.otherProxyLine(names: names, in: bundle)
        }
        return state.line(in: bundle)
    }

    /// While it runs beside another transparent proxy because the user chose Turn On Anyway.
    static func allowedNote(names: String, in bundle: Bundle = .main) -> String {
        String(localized: "Running beside \(names) because you chose Turn On Anyway.", bundle: bundle)
    }

    /// The switch can be used in every state but unavailable.
    static func switchEnabled(_ state: FlowEngineState) -> Bool {
        if case .unavailable = state { return false }
        return true
    }

    /// System Settings' Network Extensions sheet, where the extension's switch is: the URL
    /// macOS's own approval alert asks for (sysextd's format, on macOS 26 and 27). That alert's
    /// Open System Settings button does nothing: sysextd, a root daemon, cannot launch System
    /// Settings into the user's session (live on the mini, 2026-11-05: "Unable to open login items
    /// & extensions", launchd error 112), so the app opens it itself, from its own button.
    static let extensionsSettingsURL = URL(string: "x-apple.systempreferences:com.apple.ExtensionsPreferences?extensionPointIdentifier=com.apple.system_extension.network_extension.extension-point&extensionIdentifier=\(LiveFlowEngineSystem.extensionIdentifier)")!
}

struct PerAppRoutingGroup: View {
    @EnvironmentObject var routeManager: RouteManager
    @ObservedObject var engine: FlowEngineManager = .shared
    @ObservedObject var perApp: PerAppSwitch = .shared
    @ObservedObject var appRoutes: AppRoutesEngine = RouteManager.shared.appRoutes

    private var method: PerAppMethod { routeManager.config.flowEngine.method }
    private var isOn: Bool { routeManager.config.flowEngine.isOn }
    private var hasActiveProfile: Bool { routeManager.config.activeProfileId != nil }
    private var extensionAvailable: Bool { PerAppRouting.switchEnabled(engine.state) }

    private var currentStateLine: String {
        switch method {
        case .routes:
            return appRoutes.state.line(status: perApp.routesStatus() ?? appRoutes.status,
                                        hasActiveProfile: hasActiveProfile)
        case .systemExtension:
            return PerAppRouting.stateLine(engine.state, coexistence: engine.coexistence,
                                           shutdownUnconfirmed: engine.shutdownUnconfirmed,
                                           appRules: perApp.appRules, noAppsCause: perApp.noAppsCause,
                                           hasActiveProfile: hasActiveProfile)
        }
    }

    var body: some View {
        GroupSection(GeneralPage.Group.perAppRouting.title()) {
            GeneralRow(String(localized: "Use per-app routing"),
                       detail: currentStateLine, detailLines: nil) {
                Toggle(String(localized: "Use per-app routing"), isOn: Binding(
                    get: { isOn },
                    set: { perApp.setOn($0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .tint(Theme.accent)
                .disabled(method == .systemExtension && !extensionAvailable)
                .accessibilityLabel(String(localized: "Use per-app routing"))
            }
            InsetDivider.plain
            GeneralRow(String(localized: "Method"),
                       detail: method.detail(), detailLines: nil) {
                Picker("", selection: Binding(
                    get: { method },
                    set: { perApp.setMethod($0) }
                )) {
                    Text(PerAppMethod.systemExtension.label(extensionAvailable: extensionAvailable))
                        .tag(PerAppMethod.systemExtension)
                    Text(PerAppMethod.routes.label(extensionAvailable: true))
                        .tag(PerAppMethod.routes)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel(String(localized: "Per-app routing method"))
            }
            InsetDivider.plain
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                if method == .routes {
                    routesNotes
                } else {
                    extensionNotes
                }
            }
            .padding(.horizontal, ListRow.inset)
            .padding(.vertical, Theme.Space.s)
        }
        // The counts line reads the extension while it shows, not only at the heartbeat.
        .task(id: method == .systemExtension && engine.state == .active) {
            guard method == .systemExtension, engine.state == .active else { return }
            while !Task.isCancelled {
                await engine.refreshCounts()
                try? await Task.sleep(nanoseconds: UInt64(FlowEngineManager.countsRefreshSeconds * 1_000_000_000))
            }
        }
    }

    @ViewBuilder
    private var routesNotes: some View {
        note(AppRoutesWords.explanation())
        if isOn {
            if let mode = PerAppRouting.modeNote(routeManager.config.routingMode) { note(mode) }
            note(AppRoutesWords.pauseNote())
            note(AppRoutesWords.offNote())
        }
        if let removal = engine.removal {
            note(removal.line())
        }
        if PerAppRouting.showsRemoveButton(enabled: routeManager.config.flowEngine.enabled, state: engine.state,
                                           mayBeInstalled: engine.mayBeInstalled, removal: engine.removal) {
            note(AppRoutesWords.extensionInstalledUnusedNote())
            Button(String(localized: "Remove Extension")) {
                engine.removeExtension()
            }
            .controlSize(.small)
            .accessibilityLabel(String(localized: "Remove the per-app routing extension from this Mac"))
        }
    }

    @ViewBuilder
    private var extensionNotes: some View {
        note(PerAppRouting.explanation())
        if !routeManager.config.flowEngine.enabled || engine.state.waitsInSystemSettings
            || engine.state == .awaitingConfigApproval {
            note(PerAppRouting.approvals())
        }
        if routeManager.config.flowEngine.enabled {
            if let mode = PerAppRouting.modeNote(routeManager.config.routingMode) { note(mode) }
            if engine.state == .active, let counts = PerAppRouting.countsLine(engine.reply) { note(counts) }
            if engine.updateWaiting, engine.state != .updateWaiting { note(PerAppRouting.updateNote()) }
            note(PerAppRouting.pauseNote())
            note(PerAppRouting.offNote())
        }
        if !routeManager.config.flowEngine.enabled, let removal = engine.removal {
            note(removal.line())
        }
        if routeManager.config.flowEngine.enabled {
            let safety = engine.status().safetyNet
            if safety == "noBaseline" {
                note(String(localized: "No connection test has succeeded."))
            } else if safety == "recoveryArmed" {
                note(String(localized: "No connection test has succeeded yet. The recovery check is ready."))
            } else if safety == "invalidTargets" {
                note(String(localized: "Safety net inactive. No valid targets in safetyNetTargets."))
            } else if safety == "inactive" {
                note(String(localized: "Safety net disabled."))
            }
            if engine.coexistenceVerdict == .unreadable {
                note(String(localized: "Couldn't check other proxies."))
            } else if engine.coexistenceVerdict == .unapproved, let names = engine.coexistence?.activeNames {
                note(String(localized: "Another proxy is running without approval (\(names))."))
            }
        }
        if engine.state == .blocked(.otherTransparentProxy), let displayed = engine.coexistence {
            if !engine.shutdownUnconfirmed { note(PerAppRouting.otherProxyRoutesNote()) }
            if !displayed.activeNames.isEmpty {
                note(AppRoutesWords.useRoutesInsteadNote(names: displayed.activeNames))
            }
            note(String(localized: "Approval lasts until you quit VPN Bypass."))
            HStack(spacing: Theme.Space.s) {
                Button(String(localized: "Use Routes Instead")) {
                    perApp.setMethod(.routes)
                }
                .controlSize(.small)
                Button(String(localized: "Turn On Anyway")) {
                    engine.turnOnAnyway(displayed: displayed)
                }
                .controlSize(.small)
            }
        } else if routeManager.config.flowEngine.enabled, engine.coexistenceVerdict == .allowed,
                  let names = engine.coexistence?.activeNames {
            note(PerAppRouting.allowedNote(names: names))
            Button(String(localized: "Stop Allowing")) {
                engine.withdrawAllowance()
            }
            .controlSize(.small)
        }
        if engine.state.waitsInSystemSettings {
            Button(String(localized: "Open System Settings")) {
                NSWorkspace.shared.open(PerAppRouting.extensionsSettingsURL)
            }
            .controlSize(.small)
            .accessibilityLabel(String(localized: "Open System Settings to allow per-app routing"))
        }
        if PerAppRouting.showsRemoveButton(enabled: routeManager.config.flowEngine.enabled, state: engine.state,
                                           mayBeInstalled: engine.mayBeInstalled, removal: engine.removal) {
            Button(String(localized: "Remove Extension")) {
                engine.removeExtension()
            }
            .controlSize(.small)
            .accessibilityLabel(String(localized: "Remove the per-app routing extension from this Mac"))
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(Theme.Font.detail)
            .foregroundColor(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
