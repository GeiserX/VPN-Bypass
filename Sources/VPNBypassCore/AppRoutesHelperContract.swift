// AppRoutesHelperContract.swift
// What the Routes method asks of the privileged helper: the guarded per-app route calls of helper
// 2.12.0 (`HelperProtocol.addAppRoutes` / `removeAppRoutes`). A protocol, so the engine's tests
// hand in a fake helper. Design: docs/design/PER-APP-ROUTES-METHOD.md, section D.

import Foundation

/// The helper's answer to `addAppRoutes`.
struct AppRoutesInstallReply: Equatable {
    /// The addresses that now have our host route to the gateway.
    var installed: [String]
    /// Refused addresses -> reason code (notPublic, protected, excludedHost, insideExcludedRange,
    /// routedOtherwise, invalid, failed).
    var refused: [String: String]
}

/// The helper's answer to `removeAppRoutes`.
struct AppRoutesRemoveReply: Equatable {
    /// Gone, or never there.
    var removed: [String]
    /// Not ours, another gateway, a block, or the delete failed.
    var kept: [String]
}

@MainActor
protocol AppRoutesHelper: AnyObject {
    /// The running helper is 2.12.0 or later. There is no fallback to `addRoutesBatch`, which
    /// changes other programs' host routes.
    var supportsAppRoutes: Bool { get }
    /// `helperState.isReady`.
    var isReadyForAppRoutes: Bool { get }
    /// Nil: unsupported, not ready, or no reply.
    func addAppRoutes(_ ips: [String], gateway: String, guard g: WildcardSafetyGuard) async -> AppRoutesInstallReply?
    /// Nil: unsupported, not ready, or no reply.
    func removeAppRoutes(_ ips: [String], gateway: String) async -> AppRoutesRemoveReply?
}

// Stubs until the XPC calls are wired: nothing is sent to the helper. `supportsAppRoutes` lives
// in HelperManager.swift beside the other MethodSince checks.
extension HelperManager: AppRoutesHelper {
    var isReadyForAppRoutes: Bool { helperState.isReady }

    func addAppRoutes(_ ips: [String], gateway: String, guard g: WildcardSafetyGuard) async -> AppRoutesInstallReply? {
        nil
    }

    func removeAppRoutes(_ ips: [String], gateway: String) async -> AppRoutesRemoveReply? {
        nil
    }
}
