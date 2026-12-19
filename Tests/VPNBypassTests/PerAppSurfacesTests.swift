// PerAppSurfacesTests.swift
// Lane C surface tests for per-app routing's Routes method (issue #297, section H):
// AppsPage rows and notices for every Routes state, StatusTab summary and per-app row,
// RoutedBySource naming of app:<uuid> routes, SiteRoute wording/pins/IPv6 notes,
// Remove Extension visibility under Routes, stateLine with 0 app rules, and serving
// when Routes is active while the system extension is unavailable.

import XCTest
@testable import VPNBypassCore

final class PerAppSurfacesTests: XCTestCase {

    // MARK: - AppsPage.rows & notice for every Routes state

    func testAppsPageRowsUnderRoutesShowRunningNotRunningUnreadableAndIPv6() {
        let iina = BypassApp(pattern: "com.colliderli.iina", name: "IINA", enabled: true)
        let vlc = BypassApp(pattern: "org.videolan.vlc", name: "VLC", enabled: true)
        let daemon = BypassApp(pattern: "mydaemon", name: "MyDaemon", enabled: true)
        let off = BypassApp(pattern: "com.example.Off", name: "OffApp", enabled: false)

        let counts: [String: AppRoutesRuleCount] = [
            iina.id.uuidString: AppRoutesRuleCount(ruleId: iina.id.uuidString, running: true, addresses: 14, ipv6: 3),
            vlc.id.uuidString: AppRoutesRuleCount(ruleId: vlc.id.uuidString, running: false, addresses: 0),
            daemon.id.uuidString: AppRoutesRuleCount(ruleId: daemon.id.uuidString, running: true, addresses: 0, unreadable: true),
        ]

        let rows = AppsPage.rows(
            [iina, vlc, daemon, off],
            engine: AppRoutesState.active.servingState,
            listIsLive: true,
            search: "",
            method: .routes,
            routesCounts: { counts[$0] }
        )

        XCTAssertEqual(rows.count, 4)
        XCTAssertTrue(rows[0].isServed)
        XCTAssertTrue(rows[0].detail?.contains("Running · 14 servers around the VPN") == true, "\(rows[0].detail ?? "")")
        XCTAssertTrue(rows[0].detail?.contains("also uses IPv6, which keeps its normal route") == true, "\(rows[0].detail ?? "")")

        XCTAssertTrue(rows[1].isServed)
        XCTAssertTrue(rows[1].detail?.contains("Not running") == true, "\(rows[1].detail ?? "")")

        XCTAssertTrue(rows[2].isServed)
        XCTAssertTrue(rows[2].detail?.contains("Routes can't read its connections (it may run as another user)") == true, "\(rows[2].detail ?? "")")

        XCTAssertFalse(rows[3].isServed)
    }

    func testAppsPageNoticeCoversEveryRoutesState() {
        let states: [(AppRoutesState, String)] = [
            (.off, "Per-app routing is off"),
            (.waitingForHelper, "Waiting for the helper to update"),
            (.waitingForVPN, "Ready. Starts when the VPN connects."),
            (.noNetwork, "Waiting for a network with a router."),
            (.waitingForRoutes, "Waiting for your routes to be applied again"),
            (.noApps(.emptyList), "no app on the Apps list is turned on"),
            (.noApps(.allOff), "no app on the Apps list is turned on"),
            (.noApps(.noDirectRule), "no rule for an app uses the Direct route"),
            (.active, "any other app that reaches the same servers also skips the VPN"),
            (.paused(.pause), "Paused with your routes"),
            (.paused(.killSwitch), "Standing down"),
            (.paused(.vpnOnly), "Not used in VPN Only mode"),
        ]
        for (state, expected) in states {
            let notice = AppsPage.notice(
                engine: state.servingState,
                listIsLive: true,
                method: .routes,
                routesState: state,
                routesStatus: AppRoutesStatus(state: state.code, reason: state.reasonCode, addresses: 4, runningApps: 1)
            )
            XCTAssertNotNil(notice, "state \(state) must produce a notice")
            XCTAssertTrue(notice?.contains(expected) == true, "state \(state): got \"\(notice ?? "")\", expected \"\(expected)\"")
        }
        // When the list is not live (e.g. Custom mode), notice is nil.
        XCTAssertNil(AppsPage.notice(engine: .active, listIsLive: false, method: .routes, routesState: .active))
    }

    func testAppsPageNoAppsNoticeMentionsProfileWhenActive() {
        let notice = AppsPage.notice(
            engine: AppRoutesState.noApps(.allOff).servingState,
            listIsLive: true,
            method: .routes,
            routesState: .noApps(.allOff),
            hasActiveProfile: true
        )
        XCTAssertTrue(notice?.contains("The Apps list belongs to the current network profile.") == true, "\(notice ?? "")")
    }

    // MARK: - AppRoutesState.line suffixes

    func testAppRoutesStateLineIncludesEverySuffix() {
        let status = AppRoutesStatus(
            state: "active",
            addresses: 14,
            runningApps: 2,
            refused: ["limit": 1],
            ipv6: 5,
            unaddressed: 3,
            viaVPN: 2,
            directFailed: 4
        )
        let line = AppRoutesState.active.line(status: status)
        XCTAssertTrue(line.contains("Active. 14 servers routed around the VPN for 2 running apps."), line)
        XCTAssertTrue(line.contains("2 connections are still in the VPN (opened before their route)."), line)
        XCTAssertTrue(line.contains("5 IPv6 connections keep their normal route."), line)
        XCTAssertTrue(line.contains("3 connections show no address (another proxy may carry them)."), line)
        XCTAssertTrue(line.contains("The direct path failed for 4 servers; they use the VPN again for 30 minutes."), line)
        XCTAssertTrue(line.contains("Some servers were not routed: limit reached."), line)

        let noneRunning = AppRoutesState.active.line(status: AppRoutesStatus(state: "active", addresses: 0, runningApps: 0))
        XCTAssertEqual(noneRunning, "Active. None of the listed apps is running.")
    }

    // MARK: - StatusTab & RoutedBySource

    func testStatusPerAppLineFormatsRoutesAndExtension() {
        let routesStatus = AppRoutesStatus(state: "active", addresses: 14, runningApps: 2)
        let routesLine = StatusPage.perAppLine(method: .routes, routesState: .active,
                                               routesStatus: routesStatus, extensionState: .off)
        XCTAssertEqual(routesLine.text, "Per-app routing (Routes): 14 servers for 2 apps")

        let extLine = StatusPage.perAppLine(method: .systemExtension, routesState: .off,
                                            routesStatus: nil, extensionState: .active)
        XCTAssertTrue(extLine.text.hasPrefix("Per-app routing (System extension): "), extLine.text)
    }

    func testRoutedBySourceNamesAppRoutesInsteadOfLeftover() {
        let app = BypassApp(pattern: "com.colliderli.iina", name: "IINA", enabled: true)
        var config = RouteManager.Config()
        config.bypassApps = [app]
        let source = AppRouteSource.source(for: app.id.uuidString)
        let installed = [
            RoutedBySource.InstalledRoute(destination: "151.101.1.1", source: source),
            RoutedBySource.InstalledRoute(destination: "151.101.1.2", source: source),
        ]
        let summary = RoutedBySource.make(mode: .bypass, config: config, routes: installed, busy: false)
        XCTAssertNotNil(summary)
        XCTAssertEqual(summary?.rows.count, 1)
        XCTAssertEqual(summary?.rows.first?.name, "IINA (app)")
        XCTAssertEqual(summary?.rows.first?.icon, .app)
        XCTAssertEqual(summary?.rows.first?.routeCount, 2)
        XCTAssertFalse(summary?.rows.contains { $0.icon == .leftover } == true)
    }

    func testRoutedBySourceLeavesAnAppRouteWithoutAnEntryAsLeftover() {
        // The entry was deleted while its route waits for cleanup: no name to show, no "app:<uuid>".
        let source = AppRouteSource.source(for: UUID().uuidString)
        let installed = [RoutedBySource.InstalledRoute(destination: "151.101.1.1", source: source)]
        let summary = RoutedBySource.make(mode: .bypass, config: RouteManager.Config(), routes: installed, busy: false)
        XCTAssertEqual(summary?.rows.map(\.icon), [.leftover])
        XCTAssertFalse(summary?.rows.contains { $0.name.contains("app:") } == true)
    }

    // MARK: - Remove Extension under Routes & stateLine with 0 app rules

    func testShowsRemoveButtonUnderRoutesWhenExtensionMayBeInstalled() {
        // Under Routes, config.flowEngine.enabled is always false, so Remove Extension stays
        // available whenever the extension may be installed and not currently removing.
        XCTAssertTrue(PerAppRouting.showsRemoveButton(enabled: false, state: .off, mayBeInstalled: true, removal: nil))
        XCTAssertFalse(PerAppRouting.showsRemoveButton(enabled: false, state: .off, mayBeInstalled: false, removal: nil))
        XCTAssertFalse(PerAppRouting.showsRemoveButton(enabled: false, state: .off, mayBeInstalled: true, removal: .removing))
    }

    func testStateLineWithZeroAppRulesShowsNoAppsNote() {
        let bypass = PerAppRouting.stateLine(.active, coexistence: nil, appRules: 0, noAppsCause: .allOff, hasActiveProfile: false)
        XCTAssertEqual(bypass, "On, but no app on the Apps list is turned on, so nothing skips the VPN.")

        let withProfile = PerAppRouting.stateLine(.active, coexistence: nil, appRules: 0, noAppsCause: .emptyList, hasActiveProfile: true)
        XCTAssertTrue(withProfile.contains("The Apps list belongs to the current network profile."), withProfile)

        let custom = PerAppRouting.stateLine(.active, coexistence: nil, appRules: 0, noAppsCause: .noDirectRule)
        XCTAssertEqual(custom, "On, but no rule for an app uses the Direct route.")
    }

    // MARK: - Serving under Routes while extension is unavailable

    func testServingWorksWithRoutesWhileExtensionIsUnavailable() {
        let app = BypassApp(pattern: "com.colliderli.iina", name: "IINA", enabled: true)
        // Even if FlowEngineManager is .unavailable(.needsMacOS15), Routes maps active -> .active.
        let routesServing = AppRoutesState.active.servingState
        XCTAssertEqual(routesServing, .active)

        let appResult = BypassAppServing.serving(app, engine: routesServing, listIsLive: true)
        XCTAssertEqual(appResult.servedBy, .perAppEngine)
        XCTAssertNil(appResult.reason)

        let direct = Route(name: "Direct", egress: .direct)
        let rule = Rule(matchType: .process, pattern: "com.colliderli.iina", routeId: direct.id, order: 0)
        let ruleResult = ProcessRule.serving(rule, engine: routesServing, route: direct, customEngine: true)
        XCTAssertEqual(ruleResult.servedBy, .perAppEngine)
        XCTAssertNil(ruleResult.reason)
    }

    // MARK: - SiteRoute app: source, pins-off, IPv6 notes

    func testSiteRouteNamesAppRouteAndAddsPinsOffAndIPv6Notes() {
        let appID = UUID()
        let source = AppRouteSource.source(for: appID.uuidString)
        let snap = SiteRoute.Snapshot(
            mode: .bypass, custom: false, list: [], services: [], rules: [], routes: [], defaultRouteId: nil,
            activeRoutes: [(destination: "151.101.1.1", gateway: "192.168.1.1", source: source)],
            localGateway: "192.168.1.1", vpnInterface: "utun4",
            flowEngine: .active,
            appNames: [source: "IINA"]
        )
        let found = SiteRoute.match(host: "cdn.example.com", addresses: ["151.101.1.1"], in: snap)
        XCTAssertEqual(found.match, .route)
        XCTAssertEqual(found.entry, "IINA (app)")

        let answer = SiteRoute.answer(
            host: "cdn.example.com", mode: .bypass, addresses: ["151.101.1.1"], found: found,
            probes: [], control: nil, vpnConnected: true, pinsOff: true, ipv6DefaultInterface: "en0"
        )
        XCTAssertTrue(answer.summary.contains("IINA (app)"), answer.summary)
        XCTAssertTrue(answer.summary.contains("/etc/hosts pins are off"), answer.summary)
        XCTAssertTrue(answer.summary.contains("IPv6 default route is active (en0)"), answer.summary)
    }
}
