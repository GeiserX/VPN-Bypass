// AppRoutesEngine.swift
// Per-app routing by the Routes method: learns the servers the listed apps connect to from their
// sockets and routes each one around the VPN with a guarded host route through the helper.
// Design: docs/design/PER-APP-ROUTES-METHOD.md, sections B, C and E.
//
// For now a stub with the final signatures: it stays off, starts no timer and installs nothing.

import Foundation

@MainActor
final class AppRoutesEngine: ObservableObject {
    @Published private(set) var state: AppRoutesState = .off
    @Published private(set) var status = AppRoutesStatus(state: AppRoutesState.off.code, addresses: 0, runningApps: 0)

    private unowned let manager: RouteManager
    private let ledgerURL: URL
    private let helper: AppRoutesHelper

    init(manager: RouteManager, ledgerURL: URL, helper: AppRoutesHelper) {
        self.manager = manager
        self.ledgerURL = ledgerURL
        self.helper = helper
    }

    /// At launch, after the config is loaded: follows the switch and every input of the policy.
    func start(observing rm: RouteManager) {}

    /// Runs `sync()` soon, once for a burst of calls.
    func requestSync() {}

    /// An apply committed: the routes are live again.
    func routesApplied() {}

    /// Remove All Routes, Pause, a mode or profile switch took the routes: wait for the next apply.
    func routesCleared() async {}

    /// The helper restarted or updated itself: read what it supports again and sync.
    func helperRestarted() {}

    /// The ledger addresses the startup sweep keeps: those of a Direct matcher, seen within the
    /// unowned cap. Empty unless the Routes method is on.
    func ledgerDestinations(config: Config) -> [String] { [] }

    /// The learned routes, for `vpnb engine.routes`.
    func entries() -> [AppRouteEntry] { [] }

    /// Addresses routed around the VPN for one Apps list entry or process rule.
    func routedCount(ruleID: String) -> Int { 0 }
}
