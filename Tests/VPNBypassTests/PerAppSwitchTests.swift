// PerAppSwitchTests.swift
// `PerAppSwitch`, the one writer of per-app routing's switch and method (issue #297, design E.1,
// L6, L7): a move to Routes is one save and never removes the extension (no password), a move
// back turns the extension on in the same turn, the Routes switch saves "off", and the extension's
// saved switch can never be "on" under Routes. Plus the 0-app-rule log line (F.3).

import XCTest
@testable import VPNBypassCore
import VPNBypassPolicy

@MainActor
final class PerAppSwitchTests: XCTestCase {
    private let rm = RouteManager.shared
    private let sw = PerAppSwitch.shared
    private var savedConfig: Config!
    private var savedSet: ((Bool) -> Void)!
    private var savedAvailable: (() -> Bool)!
    private var savedRemoval: (() -> FlowEngineRemoval?)!
    /// config.json as it was: `setMethod`, `setOn` and the extension's switch save to the shared
    /// test file, and a later `loadConfig()` in this process must not read this class's fixture.
    private var savedFile: Data?
    private var extensionCalls: [Bool] = []
    private var available = true
    private let appID = UUID()

    override func setUp() async throws {
        savedConfig = rm.config
        savedFile = try? Data(contentsOf: rm.configURL)
        savedSet = sw.setExtensionEnabled
        savedAvailable = sw.extensionSwitchEnabled
        savedRemoval = sw.extensionRemoval
        extensionCalls = []
        available = true
        sw.setExtensionEnabled = { [unowned self] in self.extensionCalls.append($0) }
        sw.extensionSwitchEnabled = { [unowned self] in self.available }
        var c = Config()
        c.routingMode = .bypass
        c.bypassApps = [BypassApp(id: appID, pattern: "com.colliderli.iina", name: "IINA")]
        rm.config = c
    }

    override func tearDown() async throws {
        sw.setExtensionEnabled = savedSet
        sw.extensionSwitchEnabled = savedAvailable
        sw.extensionRemoval = savedRemoval
        rm.config = savedConfig
        if let savedFile {
            try savedFile.write(to: rm.configURL, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: rm.configURL)
        }
    }

    func testRoutesStatusCarriesTheExtensionRemoval() {
        rm.config.flowEngine = FlowEngineSetting().with(method: .routes).switched(true)
        sw.extensionRemoval = { .removing }
        XCTAssertEqual(sw.status().removal, "removing", "engine.remove under Routes is polled through engine.status")
        XCTAssertEqual(sw.status().method, PerAppMethod.routes.rawValue)
        sw.extensionRemoval = { nil }
        XCTAssertNil(sw.status().removal)
    }

    func testExtensionOnToRoutesIsOneSaveAndNeverTurnsTheExtensionOff() {
        rm.config.flowEngine.enabled = true
        sw.setMethod(.routes)
        XCTAssertEqual(rm.config.flowEngine.method, .routes)
        XCTAssertFalse(rm.config.flowEngine.enabled)
        XCTAssertTrue(rm.config.flowEngine.routesEnabled, "the switch stays on")
        XCTAssertTrue(sw.isOn)
        XCTAssertEqual(extensionCalls, [], "setEnabled(false) would remove the extension and ask for the password")
    }

    func testRoutesOnToTheExtensionTurnsItOn() {
        rm.config.flowEngine = FlowEngineSetting().with(method: .routes).switched(true)
        sw.setMethod(.systemExtension)
        XCTAssertEqual(rm.config.flowEngine.method, .systemExtension)
        XCTAssertFalse(rm.config.flowEngine.routesEnabled)
        XCTAssertEqual(extensionCalls, [true], "saves enabled:true, forgets old failures, turns on")
    }

    func testRoutesOnToAnUnavailableExtensionLeavesItOff() {
        available = false
        rm.config.flowEngine = FlowEngineSetting().with(method: .routes).switched(true)
        sw.setMethod(.systemExtension)
        XCTAssertEqual(rm.config.flowEngine.method, .systemExtension)
        XCTAssertFalse(rm.config.flowEngine.enabled)
        XCTAssertEqual(extensionCalls, [], "L7")
    }

    func testAMethodChangeWhileOffIsConfigOnly() {
        sw.setMethod(.routes)
        XCTAssertEqual(rm.config.flowEngine.method, .routes)
        XCTAssertFalse(rm.config.flowEngine.routesEnabled)
        sw.setMethod(.systemExtension)
        XCTAssertEqual(rm.config.flowEngine.method, .systemExtension)
        XCTAssertEqual(extensionCalls, [])
    }

    func testTheRoutesSwitchSavesOff() {
        rm.config.flowEngine = FlowEngineSetting().with(method: .routes)
        sw.setOn(true)
        XCTAssertTrue(rm.config.flowEngine.routesEnabled)
        sw.setOn(false)
        XCTAssertFalse(rm.config.flowEngine.routesEnabled, "fact-check A: the switch could not save off")
        XCTAssertFalse(rm.config.flowEngine.enabled)
        XCTAssertEqual(extensionCalls, [])
    }

    func testTheExtensionSwitchGoesToTheExtension() {
        sw.setOn(true)
        XCTAssertEqual(extensionCalls, [true])
    }

    func testServingStateFollowsTheMethod() {
        rm.config.flowEngine = FlowEngineSetting().with(method: .routes)
        XCTAssertEqual(sw.servingState, rm.appRoutes.state.servingState)
    }

    func testAppRulesAndNoAppsCause() {
        XCTAssertEqual(sw.appRules, 1)
        XCTAssertNil(sw.noAppsCause)
        rm.config.bypassApps[0].enabled = false
        XCTAssertEqual(sw.appRules, 0)
        XCTAssertEqual(sw.noAppsCause, .allOff)
        rm.config.bypassApps = []
        XCTAssertEqual(sw.noAppsCause, .emptyList)
        rm.config.routingMode = .vpnOnly
        XCTAssertNil(sw.noAppsCause, "VPN Only routes no app by design")
    }

    func testTheDisplayNameOfAnAppRoute() {
        XCTAssertEqual(sw.displayName(forSource: AppRouteSource.source(for: appID.uuidString)), "IINA")
        XCTAssertNil(sw.displayName(forSource: "example.com"))
        XCTAssertNil(sw.displayName(forSource: AppRouteSource.source(for: UUID().uuidString)))
    }

    func testTheStatusCarriesTheMethod() {
        rm.config.flowEngine = FlowEngineSetting().with(method: .routes).switched(true)
        let routes = sw.status()
        XCTAssertEqual(routes.method, "routes")
        XCTAssertTrue(routes.enabled)
        XCTAssertEqual(routes.appRules, 1)
        XCTAssertNotNil(routes.routes)
        XCTAssertNotNil(sw.routesStatus())
        rm.config.flowEngine = FlowEngineSetting()
        let ext = sw.status()
        XCTAssertEqual(ext.method, "systemExtension")
        XCTAssertEqual(ext.appRules, 1)
        XCTAssertNil(ext.routes)
        XCTAssertNil(sw.routesStatus())
    }

    // MARK: - The extension's side of a move to Routes

    /// What `setMethod(.routes)` writes makes a running extension go `.off` through `.disable`:
    /// no removal, so no password, and nothing written back.
    func testTheExtensionStopsWithoutRemovalWhenTheMethodMovesToRoutes() async {
        let system = FakeFlowEngineSystem()
        var setting = FlowEngineSetting(enabled: false)
        let e = FlowEngineManager(system: system)
        let ruleID = UUID()
        let directID = UUID()
        e.inputs = {
            FlowPolicyCompiler.Input(mode: .custom,
                                     processRules: [.init(id: ruleID, pattern: "com.example.App", routeID: directID, order: 0)],
                                     routes: [.init(id: directID, kind: .direct)], physicalInterface: "en0")
        }
        e.isEnabled = { setting.enabled }
        e.saveEnabled = { on in setting.enabled = on && setting.method == .systemExtension }
        var activated = false
        e.wasActivated = { activated }
        e.saveActivated = { activated = $0 }
        e.sleep = { _ in await Task.yield() }
        e.heartbeatWait = { _ in try? await Task.sleep(nanoseconds: 3_600_000_000_000) }
        e.retryWait = { _ in try? await Task.sleep(nanoseconds: 3_600_000_000_000) }
        e.appVersion = "6.7.0"
        e.setEnabled(true)
        for _ in 0..<400 where e.state != .active { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(e.state, .active)

        setting = setting.with(method: .routes)
        e.inputsChanged()
        for _ in 0..<400 where e.state != .off { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(e.state, .off)
        XCTAssertEqual(system.deactivationRequests, 0, "the extension stays installed")
        XCTAssertEqual(system.configurationRemovals, 0)
        XCTAssertEqual(setting, FlowEngineSetting(enabled: false).with(method: .routes).switched(true))
    }

    /// The wiring's `saveEnabled` never writes `enabled: true` under Routes.
    func testTheWiredSaveNeverWritesTheExtensionOnUnderRoutes() throws {
        let savedRestart = HelperManager.shared.afterHelperRestart
        defer { HelperManager.shared.afterHelperRestart = savedRestart }
        rm.config.flowEngine = FlowEngineSetting().with(method: .routes).switched(true)
        let e = FlowEngineManager(system: FakeFlowEngineSystem())
        e.start(observing: rm)
        try e.saveEnabled(true)
        XCTAssertFalse(rm.config.flowEngine.enabled)
        XCTAssertTrue(rm.config.flowEngine.routesEnabled)
        rm.config.flowEngine = FlowEngineSetting()
        try e.saveEnabled(true)
        XCTAssertTrue(rm.config.flowEngine.enabled)
    }

    // MARK: - The log line with no app rule (F.3)

    func testTheStateLogSaysWhyNoAppIsRouted() {
        let empty = FlowPolicy(generation: 1, matchers: [])
        XCTAssertEqual(FlowEngineManager.noAppRuleNote(.active, input: .init(mode: .bypass), policy: empty),
                       " — no app on the Apps list is turned on")
        XCTAssertEqual(FlowEngineManager.noAppRuleNote(.active, input: .init(mode: .custom), policy: empty),
                       " — no rule for an app uses the Direct route")
        let vpnOnly = FlowPolicy(generation: 1, matchers: [AppMatcher(ruleID: "r", kind: .bundleID, pattern: "a.b", egress: .vpnDefault)])
        XCTAssertEqual(FlowEngineManager.noAppRuleNote(.active, input: .init(mode: .custom), policy: vpnOnly),
                       " — no rule for an app uses the Direct route", "a VPN rule is not a Direct one")
        let direct = FlowPolicy(generation: 1, matchers: [AppMatcher(ruleID: "r", kind: .bundleID, pattern: "a.b", egress: .direct(interface: nil))])
        XCTAssertNil(FlowEngineManager.noAppRuleNote(.active, input: .init(mode: .bypass), policy: direct))
        XCTAssertNil(FlowEngineManager.noAppRuleNote(.paused(.pause), input: .init(mode: .bypass), policy: empty))
        XCTAssertNil(FlowEngineManager.noAppRuleNote(.paused(.vpnOnly), input: .init(mode: .vpnOnly), policy: empty))
    }
}
