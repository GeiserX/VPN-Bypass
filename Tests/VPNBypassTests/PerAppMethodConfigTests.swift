// PerAppMethodConfigTests.swift
// Per-app routing's method in config.json (issue #297): a config without it is today's system
// extension, an unknown value never fails the load, the switch of the method not chosen is always
// off, and a Routes-on config reads as "off" in 6.6.2, which knows only `enabled`.
// Design: docs/design/PER-APP-ROUTES-METHOD.md, sections A.1 to A.3.

import XCTest
@testable import VPNBypassCore

final class PerAppMethodConfigTests: XCTestCase {

    private func setting(_ json: String) throws -> FlowEngineSetting {
        try JSONDecoder().decode(FlowEngineSetting.self, from: Data(json.utf8))
    }

    private func config(_ json: String) throws -> Config {
        try JSONDecoder().decode(Config.self, from: Data(json.utf8))
    }

    private func flowEngineObject(_ c: Config) throws -> [String: Any] {
        let top = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(c)) as? [String: Any])
        return try XCTUnwrap(top["flowEngine"] as? [String: Any])
    }

    // MARK: - Defaults and 6.6.2

    func testAnEmptySettingIsTheSystemExtensionWithBothSwitchesOff() throws {
        let s = try setting("{}")
        XCTAssertEqual(s.method, .systemExtension)
        XCTAssertFalse(s.enabled)
        XCTAssertFalse(s.routesEnabled)
        XCTAssertFalse(s.isOn)
        XCTAssertFalse(s.wantsRoutes)
        XCTAssertEqual(try config("{}").flowEngine, FlowEngineSetting())
    }

    func testA662SettingThatWasOnIsTheExtensionOn() throws {
        let s = try setting(#"{"enabled":true}"#)
        XCTAssertEqual(s.method, .systemExtension)
        XCTAssertTrue(s.enabled)
        XCTAssertFalse(s.routesEnabled)
        XCTAssertTrue(s.isOn)
        XCTAssertFalse(s.wantsRoutes)
    }

    /// A whole config as 6.6.2 wrote it, per-app routing on: it loads as the extension method, on,
    /// with its targets, and nothing else changes.
    func testA662ConfigLoadsAsTheExtensionMethodOn() throws {
        let fixture = """
        {
          "schemaVersion": 2, "routingMode": "bypass", "multiRouteEnabled": true,
          "domains": [{"id": "aaaaaaaa-0000-0000-0000-000000000001", "domain": "example.org", "enabled": true}],
          "inverseDomains": [],
          "fallbackDNS": ["1.1.1.1", "8.8.8.8"],
          "bypassApps": [],
          "flowEngine": {"enabled": true, "safetyNetTargets": ["192.0.2.10:443"]}
        }
        """
        let c = try config(fixture)
        XCTAssertEqual(c.flowEngine.method, .systemExtension)
        XCTAssertTrue(c.flowEngine.enabled)
        XCTAssertFalse(c.flowEngine.routesEnabled)
        XCTAssertTrue(c.flowEngine.isOn)
        XCTAssertEqual(c.flowEngine.safetyNetTargets, ["192.0.2.10:443"])
        XCTAssertEqual(c.routingMode, .bypass)
        XCTAssertEqual(c.domains.map(\.domain), ["example.org"])
        // Saved again, it now carries the method, and still reads the same.
        let written = try flowEngineObject(c)
        XCTAssertEqual(written["method"] as? String, "systemExtension")
        XCTAssertEqual(written["routesEnabled"] as? Bool, false)
        XCTAssertEqual(written["enabled"] as? Bool, true)
        XCTAssertEqual(try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(c)).flowEngine, c.flowEngine)
    }

    // MARK: - Round trip

    func testMethodAndRoutesSwitchSurviveARoundTrip() throws {
        var c = Config()
        c.flowEngine = c.flowEngine.with(method: .routes).switched(true)
        let back = try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(c))
        XCTAssertEqual(back.flowEngine.method, .routes)
        XCTAssertTrue(back.flowEngine.routesEnabled)
        XCTAssertFalse(back.flowEngine.enabled)
        XCTAssertTrue(back.flowEngine.wantsRoutes)
        XCTAssertEqual(back.flowEngine, c.flowEngine)

        var off = Config()
        off.flowEngine = off.flowEngine.with(method: .routes)
        let offBack = try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(off))
        XCTAssertEqual(offBack.flowEngine.method, .routes)
        XCTAssertFalse(offBack.flowEngine.isOn)
    }

    // MARK: - Unknown values

    func testAnUnknownMethodLoadsAsTheExtensionWithRoutesOff() throws {
        let s = try setting(#"{"enabled":false,"method":"warp","routesEnabled":true}"#)
        XCTAssertEqual(s.method, .systemExtension)
        XCTAssertFalse(s.routesEnabled)
        XCTAssertFalse(s.isOn)
        // A wrong type is not a failed load either.
        let wrong = try setting(#"{"enabled":true,"method":7,"routesEnabled":"yes"}"#)
        XCTAssertEqual(wrong.method, .systemExtension)
        XCTAssertTrue(wrong.enabled)
        XCTAssertFalse(wrong.routesEnabled)
    }

    // MARK: - The invariant

    func testTheExtensionSwitchIsOffUnderRoutes() throws {
        let s = try setting(#"{"enabled":true,"method":"routes"}"#)
        XCTAssertEqual(s.method, .routes)
        XCTAssertFalse(s.enabled, "a hand edit cannot turn the extension on under Routes")
        XCTAssertFalse(s.routesEnabled)
        XCTAssertFalse(s.isOn)
    }

    func testTheRoutesSwitchIsOffUnderTheExtension() throws {
        let s = try setting(#"{"routesEnabled":true,"method":"systemExtension"}"#)
        XCTAssertEqual(s.method, .systemExtension)
        XCTAssertFalse(s.routesEnabled)
        XCTAssertFalse(s.enabled)
        XCTAssertFalse(s.isOn)
        XCTAssertFalse(s.wantsRoutes)
    }

    // MARK: - Downgrade to 6.6.2

    /// 6.6.2 reads only `enabled`: a Routes-on config must have it false, so the older build
    /// starts no extension and asks for no approval.
    func testARoutesOnConfigIsWrittenWithTheExtensionSwitchOff() throws {
        var c = Config()
        c.flowEngine.enabled = true
        c.flowEngine = c.flowEngine.with(method: .routes)
        XCTAssertTrue(c.flowEngine.wantsRoutes, "the switch carried over")
        let written = try flowEngineObject(c)
        XCTAssertEqual(written["enabled"] as? Bool, false)
        XCTAssertEqual(written["method"] as? String, "routes")
        XCTAssertEqual(written["routesEnabled"] as? Bool, true)
    }

    // MARK: - switched / with(method:)

    func testSwitchedSetsOnlyTheCurrentMethodsSwitch() {
        let ext = FlowEngineSetting().switched(true)
        XCTAssertTrue(ext.enabled)
        XCTAssertFalse(ext.routesEnabled)
        XCTAssertTrue(ext.isOn)
        XCTAssertFalse(ext.switched(false).isOn)

        let routes = FlowEngineSetting().with(method: .routes).switched(true)
        XCTAssertFalse(routes.enabled)
        XCTAssertTrue(routes.routesEnabled)
        XCTAssertTrue(routes.isOn)
        XCTAssertTrue(routes.wantsRoutes)
        let routesOff = routes.switched(false)
        XCTAssertFalse(routesOff.isOn)
        XCTAssertFalse(routesOff.enabled)
        XCTAssertEqual(routesOff.method, .routes)
    }

    func testChangingTheMethodKeepsTheSwitchPosition() {
        let extOn = FlowEngineSetting(enabled: true)
        let routesOn = extOn.with(method: .routes)
        XCTAssertEqual(routesOn.method, .routes)
        XCTAssertTrue(routesOn.isOn, "on stays on")
        XCTAssertFalse(routesOn.enabled)
        XCTAssertTrue(routesOn.routesEnabled)

        let backOn = routesOn.with(method: .systemExtension)
        XCTAssertEqual(backOn.method, .systemExtension)
        XCTAssertTrue(backOn.isOn)
        XCTAssertTrue(backOn.enabled)
        XCTAssertFalse(backOn.routesEnabled)

        let extOff = FlowEngineSetting()
        XCTAssertFalse(extOff.with(method: .routes).isOn, "off stays off")
        XCTAssertFalse(extOff.with(method: .routes).with(method: .systemExtension).isOn)
        XCTAssertEqual(extOn.with(method: .systemExtension), extOn, "the same method changes nothing")
        XCTAssertEqual(extOn.with(method: .routes).safetyNetTargets, extOn.safetyNetTargets)
    }

    // MARK: - The status reply

    /// Under the extension method the reply carries none of the Routes fields.
    func testAnExtensionStatusWritesNoRoutesKeys() throws {
        let status = FlowEngineStatus(enabled: true, state: .active)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(status)) as? [String: Any])
        for key in ["method", "appRules", "extensionInstalled", "routes"] {
            XCTAssertNil(json[key], key)
        }
    }

    func testARoutesStatusCarriesTheRoutesState() throws {
        let routes = AppRoutesStatus(state: AppRoutesState.noApps(.allOff).code,
                                     reason: AppRoutesState.noApps(.allOff).reasonCode,
                                     addresses: 0, runningApps: 0)
        let status = FlowEngineStatus(routes: routes, enabled: true, appRules: 0, extensionInstalled: false)
        XCTAssertEqual(status.state, "noApps")
        XCTAssertEqual(status.reason, "allOff")
        XCTAssertEqual(status.method, "routes")
        let back = try JSONDecoder().decode(FlowEngineStatus.self, from: JSONEncoder().encode(status))
        XCTAssertEqual(back, status)
    }
}

/// An unknown method in the file on disk loads and never latches `isConfigLoadFailed`, which
/// would stop every save and every route.
@MainActor
final class PerAppMethodConfigLoadTests: RouteManagerTestCase {

    func testAnUnknownMethodOnDiskDoesNotFailTheLoad() throws {
        let hadFile = FileManager.default.fileExists(atPath: testBackupURL.path)
        defer { if !hadFile { try? FileManager.default.removeItem(at: configURL) } }
        let json = #"{"flowEngine":{"enabled":true,"method":"warp","routesEnabled":true}}"#
        try Data(json.utf8).write(to: configURL, options: .atomic)
        rm.loadConfig()
        XCTAssertFalse(rm.isConfigLoadFailed)
        XCTAssertEqual(rm.config.flowEngine.method, .systemExtension)
        XCTAssertTrue(rm.config.flowEngine.enabled)
        XCTAssertFalse(rm.config.flowEngine.routesEnabled)
    }
}
