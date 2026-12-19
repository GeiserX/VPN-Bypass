// PerAppReviewFixesTests.swift
// The review fixes of the Routes method's integration (issue #297, PR #302): the guard reads saved
// ranges as the rest of the app does and takes what the Block rules want blocked from the rules,
// not from the install; the Diagnostics counts; the Apps rows; the dropdown's Show in Settings; a
// stale no-op apply; the startup sweep on every apply path; the Routes guard after a block goes.

import XCTest
import Darwin
@testable import VPNBypassCore

@MainActor
final class PerAppReviewFixesTests: XCTestCase {
    private let gw = "192.168.1.254"

    // MARK: - The guard (F9, ARCH2)

    func testSavedRangesAreReadAsTheAppReadsThem() {
        XCTAssertEqual(AppRoutesGuard.canonical("52.0.0.0/08"), "52.0.0.0/8")
        XCTAssertEqual(AppRoutesGuard.canonical(" 052.0.0.0/8 "), "52.0.0.0/8")
        XCTAssertEqual(AppRoutesGuard.canonical("10.0.0.1"), "10.0.0.1")
        XCTAssertNil(AppRoutesGuard.canonical("52.0.0.0/33"))
        XCTAssertNil(AppRoutesGuard.canonical("https://dns.example/dns-query"))
        XCTAssertNil(AppRoutesGuard.canonical("1.1.1.1:853"))
        XCTAssertNil(AppRoutesGuard.canonical("example.com"))
    }

    func testAVPNOnlyRangeWithALeadingZeroPrefixIsStillExcluded() {
        var c = Config()
        c.inverseDomains = [DomainEntry(domain: "52.0.0.0/08", isCIDR: true)]
        let g = AppRoutesGuard.safetyGuard(config: c, localGateway: gw, vpnGateway: nil, detectedDNS: nil,
                                           resolvers: [], activeRoutes: [])
        // The guard (and the helper's copy, which it is sent as) parses strictly: the range is kept.
        XCTAssertEqual(g.excludedRanges.count, 1)
        XCTAssertEqual(g.refusal(for: "52.9.9.9"), .insideExcludedRange)
    }

    func testAWildcardGuardReadsTheSameRange() {
        var c = Config()
        c.inverseDomains = [DomainEntry(domain: "52.0.0.0/08", isCIDR: true)]
        let env = WildcardPlanner.Environment(localGateway: gw, physicalInterface: nil, physicalDNS: [],
                                              vpnGateway: nil, vpnInterface: nil, vpnDNS: [])
        XCTAssertEqual(WildcardPlanner.safetyGuard(c, env: env, specs: []).refusal(for: "52.9.9.9"), .insideExcludedRange)
    }

    private func customConfig(rules: (Route, Route) -> [Rule]) -> Config {
        var c = Config()
        c.schemaVersion = 2
        c.routingMode = .custom
        let block = Route(name: Route.blockName, egress: .block)
        let direct = Route(name: "Direct", egress: .direct)
        c.routes = [direct, block]
        c.services = [ServiceEntry(id: "svc", name: "Service", enabled: true, domains: [], ipRanges: ["34.1.0.0/16"])]
        c.rules = rules(block, direct)
        return c
    }

    func testWhatTheBlockRulesWantIsExcludedWhateverTheInstallDid() {
        let c = customConfig { block, _ in
            [Rule(matchType: .service, pattern: "svc", routeId: block.id, order: 0),
             Rule(matchType: .geoip, pattern: "XX", routeId: block.id, order: 1)]
        }
        var asked: Set<String> = []
        // No `ruleBlocks` record at all: the batch failed, or has not run yet.
        let g = AppRoutesGuard.safetyGuard(config: c, localGateway: gw, vpnGateway: nil, detectedDNS: nil,
                                           resolvers: [], activeRoutes: [],
                                           geoipRanges: { codes in asked = codes; return ["xx": ["61.0.0.0/12"]] })
        XCTAssertEqual(asked, ["xx"])
        XCTAssertEqual(g.refusal(for: "34.1.2.3"), .insideExcludedRange, "a blocked service range")
        XCTAssertEqual(g.refusal(for: "61.1.2.3"), .insideExcludedRange, "a blocked country")
        XCTAssertNil(g.refusal(for: "151.101.1.1"))
    }

    func testRangesOnADirectRouteAreNotExcluded() {
        let c = customConfig { _, direct in
            [Rule(matchType: .service, pattern: "svc", routeId: direct.id, order: 0),
             Rule(matchType: .geoip, pattern: "xx", routeId: direct.id, order: 1)]
        }
        var asked = false
        let g = AppRoutesGuard.safetyGuard(config: c, localGateway: gw, vpnGateway: nil, detectedDNS: nil,
                                           resolvers: [], activeRoutes: [],
                                           geoipRanges: { _ in asked = true; return ["xx": ["61.0.0.0/12"]] })
        XCTAssertFalse(asked, "no Country rule blocks, so the list is not read")
        XCTAssertNil(g.refusal(for: "34.1.2.3"))
        XCTAssertNil(g.refusal(for: "61.1.2.3"))
    }

    func testABlockRuleTurnedOffOrOnARouteTurnedOffExcludesNothing() {
        var c = customConfig { block, _ in
            [Rule(matchType: .service, pattern: "svc", routeId: block.id, enabled: false, order: 0)]
        }
        var g = AppRoutesGuard.safetyGuard(config: c, localGateway: gw, vpnGateway: nil, detectedDNS: nil,
                                           resolvers: [], activeRoutes: [])
        XCTAssertNil(g.refusal(for: "34.1.2.3"))
        c.rules[0].enabled = true
        c.routes[1].enabled = false
        g = AppRoutesGuard.safetyGuard(config: c, localGateway: gw, vpnGateway: nil, detectedDNS: nil,
                                       resolvers: [], activeRoutes: [])
        XCTAssertNil(g.refusal(for: "34.1.2.3"), "a route turned off routes nothing, as RouteCompiler")
    }

    // MARK: - Diagnostics (F11, F18)

    func testFallbackEntriesAreCountedByKind() {
        let counts = DNSDiagnostics.fallbackCounts(["1.1.1.1", "127.0.0.54", "https://dns.example/dns-query",
                                                    "tls://dns.example", "9.9.9.9:853", "2606:4700::1111", "nonsense"])
        XCTAssertEqual(counts.plain, 1)
        XCTAssertEqual(counts.encrypted, 3)
        XCTAssertEqual(counts.other, 3, "a loopback, IPv6 or unreadable entry is not DoH/DoT")
        var c = Config()
        c.fallbackDNS = ["1.1.1.1", "127.0.0.54"]
        let line = DNSDiagnostics.lines(config: c, resolvers: [], physicalInterface: "en0",
                                        wildcards: WildcardDNSFacts(configured: 0, served: 0, skipped: [:], usesLocalServer: false),
                                        ipv6DefaultInterface: nil)[0]
        XCTAssertTrue(line.hasSuffix("fallback DNS: 1 plain IPv4, 0 DoH/DoT, 1 other entries"), line)
        XCTAssertFalse(line.contains("127.0.0.54"), "counts only")
    }

    func testASkipReasonOfARemovedWildcardIsNotCounted() {
        var c = Config()
        c.domains = [DomainEntry(domain: "*.kept.example")]
        let configured = WildcardPlanner.configured(c)
        let skipped = ["kept.example": "its route is not up", "removed.example": "its route is not up"]
        XCTAssertEqual(WildcardEngine.currentSkipped(skipped, configured: configured), ["kept.example": "its route is not up"])
        XCTAssertTrue(WildcardEngine.currentSkipped(skipped, configured: []).isEmpty)
        // One the selection leaves out is still configured: its reason stays.
        let leftOut = ["crowded.example": "more than 64 names under it go to earlier rules"]
        XCTAssertEqual(WildcardEngine.currentSkipped(leftOut, configured: configured, leftOut: leftOut), leftOut)
        // With no plan run (the only wildcard is left out), the selection's reason still counts.
        XCTAssertEqual(WildcardEngine.currentSkipped([:], configured: [], leftOut: leftOut), leftOut)
        // The current reason wins over an older one for the same suffix.
        XCTAssertEqual(WildcardEngine.currentSkipped(["crowded.example": "old"], configured: [], leftOut: leftOut), leftOut)
    }

    // MARK: - Apps rows (F25, F26)

    func testNoSampleIsNotNotRunning() {
        XCTAssertNil(AppRoutesWords.appRowDetail(count: nil), "waitingForVPN has no counts; the app may be running")
        XCTAssertEqual(AppRoutesWords.appRowDetail(count: AppRoutesRuleCount(ruleId: "r", running: false, addresses: 0)), "Not running")
        let app = BypassApp(pattern: "com.colliderli.iina", name: "IINA", enabled: true)
        let rows = AppsPage.rows([app], engine: AppRoutesState.waitingForVPN.servingState, listIsLive: true, search: "",
                                 method: .routes, routesCounts: { _ in nil })
        XCTAssertTrue(rows[0].isServed)
        XCTAssertFalse(rows[0].detail?.contains("Not running") ?? false, rows[0].detail ?? "")
        let rule = Rule(matchType: .process, pattern: "com.colliderli.iina", routeId: UUID(), order: 0)
        let route = Route(name: "Direct", egress: .direct)
        let detail = RuleRow.detail(for: rule, route: route, engine: .active, method: .routes, routesCount: nil)
        XCTAssertFalse(detail?.contains("Not running") ?? false, detail ?? "")
    }

    func testDuplicateRuleIdsInTheRoutesStatusDoNotTrap() {
        let id = UUID().uuidString
        let status = AppRoutesStatus(state: "active", addresses: 3, runningApps: 1,
                                     rules: [AppRoutesRuleCount(ruleId: id, running: true, addresses: 3),
                                             AppRoutesRuleCount(ruleId: id, running: true, addresses: 3)])
        XCTAssertEqual(AppsPage.routesLookup(status)[id]?.addresses, 3)
        XCTAssertTrue(AppsPage.routesLookup(AppRoutesStatus(state: "off", addresses: 0, runningApps: 0)).isEmpty)
    }

    // MARK: - Show in Settings (F29)

    func testShowInSettingsClearsTheSearchForAnAppRow() {
        func row(_ icon: RoutedBySource.Icon, _ name: String) -> RoutedBySource.Row {
            RoutedBySource.Row(id: name, name: name, icon: icon, routeCount: 1, isProblem: false, addresses: [], hiddenAddresses: 0)
        }
        XCTAssertEqual(RoutedBySource.settingsSearch(for: row(.app, "IINA (app)")), "", "a search left on the page could hide the app")
        XCTAssertNil(RoutedBySource.settingsSearch(for: row(.leftover, "Left from earlier")))
        XCTAssertEqual(RoutedBySource.settingsSearch(for: row(.domain, "example.com")), "example.com")
    }

    // MARK: - engine.off / engine.remove words (F27, F28)

    func testEngineOffSaysWhatIsLeft() {
        XCTAssertEqual(ControlSurface.routesOffMessage(.init(remaining: 0, inFlight: 0, settled: true)),
                       "per-app routing (routes) is off; its routes were removed (an address a listed or wildcard entry also uses keeps its route for that entry)")
        let left = ControlSurface.routesOffMessage(.init(remaining: 2, inFlight: 1, settled: false))
        XCTAssertFalse(left.contains("were removed"), left)
        XCTAssertTrue(left.contains("2 of its routes are not removed yet"), left)
        XCTAssertTrue(left.contains("1 route adds still wait"), left)
        XCTAssertTrue(left.contains("engine.routes"), left)
        let pending = ControlSurface.routesOffMessage(.init(remaining: 0, inFlight: 0, settled: false))
        XCTAssertFalse(pending.contains("were removed"), pending)
        XCTAssertTrue(pending.contains("holds no route now"), pending)
        XCTAssertFalse(pending.contains("still being removed"), pending)
    }

    func testEngineRemoveUnderRoutesSaysRoutesStays() {
        let on = ControlSurface.extensionRemovedUnderRoutesMessage(removal: .removing, routesOn: true)
        XCTAssertTrue(on.contains("keeps the Routes method, which stays on"), on)
        XCTAssertFalse(on.contains("per-app routing is off"), on)
        XCTAssertTrue(ControlSurface.extensionRemovedUnderRoutesMessage(removal: nil, routesOn: false).contains("stays off"))
    }

    // MARK: - A stale no-op apply (F13)

    func testANoOpApplyStartedBeforeRemoveAllDoesNotResumeLearning() async {
        let rm = RouteManager.shared
        let savedRoutes = rm.activeRoutes
        defer { rm.activeRoutes = savedRoutes }
        rm.activeRoutes = []
        let started = rm.routeEpochForTests
        await rm.removeAllRoutes()
        XCTAssertTrue(rm.appRoutes.suspended)
        XCTAssertFalse(rm.resumeLearningAfterSkip(epoch: started), "Remove All ran since the apply began")
        XCTAssertTrue(rm.appRoutes.suspended, "learning waits for the next apply")
        XCTAssertTrue(rm.resumeLearningAfterSkip(epoch: rm.routeEpochForTests), "a no-op in the current epoch still resumes")
        XCTAssertFalse(rm.appRoutes.suspended)
        await rm.removeAllRoutes()
    }

    // MARK: - Block removal refreshes the Routes guard (F17)

    func testAConfirmedBlockReleaseAsksForAPassAndAFailedOneStaysExcluded() async {
        let rm = RouteManager.shared
        let saved = rm.ruleBlocks
        defer {
            rm.ruleBlocks = saved
            rm.removeRoutesBatchOverrideForTests = nil
        }
        rm.ruleBlocks = [RouteManager.ActiveRoute(destination: "203.0.113.0/24", gateway: "", source: "a", timestamp: Date()),
                         RouteManager.ActiveRoute(destination: "198.51.100.9", gateway: "", source: "b", timestamp: Date())]
        rm.removeRoutesBatchOverrideForTests = { dests in
            (dests.count - 1, 1, ["198.51.100.9"], "busy")
        }
        let before = rm.appRoutesSyncRequests
        await rm.releaseRuleBlocks(reason: "a test")
        XCTAssertEqual(rm.appRoutesSyncRequests, before + 1)
        XCTAssertEqual(rm.ruleBlocks.map(\.destination), ["198.51.100.9"], "a failed release stays listed, and the guard keeps it")
        rm.removeRoutesBatchOverrideForTests = { dests in (0, dests.count, dests, "busy") }
        await rm.releaseRuleBlocks(reason: "a test")
        XCTAssertEqual(rm.appRoutesSyncRequests, before + 1, "nothing released, nothing to refresh")
    }
}

/// The startup sweep runs on the cacheless full apply too (F15).
@MainActor
final class StartupSweepOnEveryApplyTests: XCTestCase {
    private let rm = RouteManager.shared
    private let gw = "192.168.1.254"
    private var saved: (config: Config, routes: [RouteManager.ActiveRoute], gw: String?, blocks: [RouteManager.ActiveRoute])!
    private var swept: [String] = []

    override func setUp() async throws {
        await rm.cancelConfigFollowUps()
        await rm.waitForBackgroundRefreshForTests()
        if rm.isPaused { rm.endPause(reason: "a sweep test", apply: false) }
        saved = (rm.config, rm.activeRoutes, rm.localGateway, rm.ruleBlocks)
        swept = []
        rm.localGateway = gw
        rm.pendingKernelAdds = []
        rm.pendingAppKernelAdds = [:]
        rm.ruleBlocks = []
        rm.removeRoutesBatchOverrideForTests = { [unowned self] dests in
            self.swept += dests
            return (dests.count, 0, [], nil)
        }
        rm.resetStartupSweepForTests()
    }

    override func tearDown() async throws {
        rm.startupSweepTableForTests = nil
        rm.removeRoutesBatchOverrideForTests = nil
        rm.config = saved.config
        rm.activeRoutes = saved.routes
        rm.localGateway = saved.gw
        rm.ruleBlocks = saved.blocks
        await rm.cancelConfigFollowUps()
    }

    private func kr(_ dest: String, prefix: Int? = nil) -> RouteKernel.KernelRoute {
        func value(_ s: String) -> UInt32 { s.split(separator: ".").reduce(UInt32(0)) { ($0 << 8) | UInt32($1)! } }
        return RouteKernel.KernelRoute(destination: value(dest), prefix: prefix, gatewayAddress: value(gw),
                                       gatewayInterfaceIndex: nil, flags: RTF_UP | RTF_STATIC | RTF_PROTO1)
    }

    func testTheCachelessClassicApplySweepsALearnedRouteLeftWithoutALedgerRow() async {
        var c = Config()
        c.routingMode = .bypass
        c.manageHostsFile = false
        c.domains = []
        c.services = [ServiceEntry(id: "custom_ranges", name: "Ranges", enabled: true, domains: [], ipRanges: ["52.1.2.0/24"], isCustom: true)]
        rm.config = c
        // The routes are current, so the apply skips after the sweep and writes nothing.
        rm.activeRoutes = [RouteManager.ActiveRoute(destination: "52.1.2.0/24", gateway: gw, source: "Ranges", timestamp: Date())]
        rm.startupSweepTableForTests = { [kr] in [kr("52.1.2.0", 24), kr("151.101.1.1", nil)] }
        await rm.applyAllRoutes()
        XCTAssertEqual(swept, ["151.101.1.1"], "a per-app route the crashed run never saved to its ledger")
        swept = []
        rm.startupSweepTableForTests = { [kr] in [kr("151.101.1.2", nil)] }
        await rm.applyAllRoutes()
        XCTAssertTrue(swept.isEmpty, "once per launch")
    }

    func testTheCustomApplySweepsAndKeepsTheBlocksTheRulesWant() async {
        var c = Config()
        c.schemaVersion = 2
        c.routingMode = .custom
        c.manageHostsFile = false
        c.services = []
        c.domains = []
        let direct = Route(name: "Direct", egress: .direct)
        let block = Route(name: Route.blockName, egress: .block)
        c.routes = [direct, block]
        c.defaultRouteId = direct.id
        c.rules = [Rule(matchType: .cidr, pattern: "203.0.113.0/24", routeId: block.id, order: 0),
                   Rule(matchType: .ip, pattern: "198.51.100.77", routeId: direct.id, order: 1)]
        rm.config = c
        rm.activeRoutes = [RouteManager.ActiveRoute(destination: "198.51.100.77", gateway: gw, source: "198.51.100.77", timestamp: Date())]
        rm.startupSweepTableForTests = { [kr] in [kr("198.51.100.77", nil), kr("203.0.113.0", 24), kr("151.101.1.1", nil)] }
        await rm.applyAllRoutes()
        XCTAssertEqual(swept, ["151.101.1.1"], "the last run's block stays in until applyRuleBlocks keeps it")
    }
}
