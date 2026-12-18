// ProxyCoexistenceTests.swift
// Issue #297: with Proxifier's transparent proxy running, turning per-app routing on stopped all
// traffic. These cover reading the other apps' app proxies, DNS proxies and content filters from
// the Network Extension configuration archive, telling which run, and the guard's verdict; and
// the guard in FlowEngineManager: it holds per-app routing, Turn On Anyway starts it, a new proxy
// asks again, Stop Allowing and turning it off take the choice back.
//
// The fixtures are keyed archives shaped like /Library/Preferences/com.apple.networkextension.plist
// (read on two Macs on 2026-12-18): NEConfiguration with Application and ApplicationName, an NEVPN
// with TunnelType and Enabled whose NETunnelProviderProtocol carries NEProviderBundleIdentifier and
// DesignatedRequirement, an NEContentFilter with Enabled. Names are made up except Proxifier's,
// whose provider and team come from its `systemextensionsctl list` line.

import XCTest
@testable import VPNBypassCore
import VPNBypassPolicy

@objc(VPNBypassTestsCoexistenceProtocol)
private final class FixtureProviderProtocol: NSObject, NSCoding {
    let provider: String
    let team: String
    let quoted: Bool
    init(provider: String, team: String, quoted: Bool = true) { self.provider = provider; self.team = team; self.quoted = quoted }
    required init?(coder: NSCoder) { nil }
    func encode(with coder: NSCoder) {
        coder.encode(provider, forKey: "PluginType")
        coder.encode(provider, forKey: "NEProviderBundleIdentifier")
        let ou = quoted ? "\"\(team)\"" : team
        coder.encode("identifier \"\(provider)\" and anchor apple generic and certificate leaf[subject.OU] = \(ou)",
                     forKey: "DesignatedRequirement")
        coder.encode(4, forKey: "Type")
    }
}

@objc(VPNBypassTestsCoexistenceVPN)
private final class FixtureNEVPN: NSObject, NSCoding {
    let tunnelType: Int?
    let enabled: Bool
    let proto: FixtureProviderProtocol
    init(tunnelType: Int?, enabled: Bool, proto: FixtureProviderProtocol) {
        self.tunnelType = tunnelType; self.enabled = enabled; self.proto = proto
    }
    required init?(coder: NSCoder) { nil }
    func encode(with coder: NSCoder) {
        if let tunnelType { coder.encode(tunnelType, forKey: "TunnelType") }
        coder.encode(false, forKey: "OnDemandEnabled")
        coder.encode(enabled, forKey: "Enabled")
        coder.encode(proto, forKey: "Protocol")
    }
}

@objc(VPNBypassTestsCoexistenceSection)
private final class FixtureSection: NSObject, NSCoding {
    let enabled: Bool
    let proto: FixtureProviderProtocol?
    init(enabled: Bool, proto: FixtureProviderProtocol? = nil) { self.enabled = enabled; self.proto = proto }
    required init?(coder: NSCoder) { nil }
    func encode(with coder: NSCoder) {
        coder.encode(enabled, forKey: "Enabled")
        coder.encode(proto, forKey: "Protocol")
    }
}

@objc(VPNBypassTestsCoexistenceFilter)
private final class FixtureContentFilter: NSObject, NSCoding {
    let enabled: Bool
    init(enabled: Bool) { self.enabled = enabled }
    required init?(coder: NSCoder) { nil }
    func encode(with coder: NSCoder) { coder.encode(enabled, forKey: "Enabled") }
}

@objc(VPNBypassTestsCoexistenceConfiguration)
private final class FixtureNEConfiguration: NSObject, NSCoding {
    let name: String
    let application: String?
    let applicationName: String?
    var useAppVPN = false
    let vpn: FixtureNEVPN?
    let dnsProxy: FixtureSection?
    let filter: FixtureContentFilter?
    init(name: String, application: String?, applicationName: String?, vpn: FixtureNEVPN? = nil,
         dnsProxy: FixtureSection? = nil, filter: FixtureContentFilter? = nil) {
        self.name = name; self.application = application; self.applicationName = applicationName
        self.vpn = vpn; self.dnsProxy = dnsProxy; self.filter = filter
    }
    required init?(coder: NSCoder) { nil }
    func encode(with coder: NSCoder) {
        coder.encode(name, forKey: "Name")
        coder.encode(NSUUID(), forKey: "Identifier")
        coder.encode(application, forKey: "Application")
        coder.encode(applicationName, forKey: "ApplicationName")
        coder.encode(1, forKey: "Grade")
        coder.encode(vpn, forKey: useAppVPN ? "AppVPN" : "VPN")
        coder.encode(dnsProxy, forKey: "DNSProxy")
        coder.encode(filter, forKey: "ContentFilter")
    }
}

private func coexistenceArchive(_ entries: [(String, FixtureNEConfiguration)], vpnClass: String = "NEVPN",
                                dnsClass: String = "NEDNSProxy", protocolClass: String = "NETunnelProviderProtocol",
                                configClass: String = "NEConfiguration") -> Data {
    let archiver = NSKeyedArchiver(requiringSecureCoding: false)
    archiver.setClassName(configClass, for: FixtureNEConfiguration.self)
    archiver.setClassName(vpnClass, for: FixtureNEVPN.self)
    archiver.setClassName(protocolClass, for: FixtureProviderProtocol.self)
    archiver.setClassName(dnsClass, for: FixtureSection.self)
    archiver.setClassName("NEContentFilter", for: FixtureContentFilter.self)
    archiver.encode(1, forKey: "Version")
    archiver.encode(42, forKey: "Generation")
    for (id, config) in entries { archiver.encode(config, forKey: id) }
    archiver.finishEncoding()
    return archiver.encodedData
}

private let proxifierProvider = "com.initex.proxifier.v3.macos.ProxifierExtension"

private func appProxy(_ name: String, app: String, provider: String, team: String, enabled: Bool = true,
                      tunnelType: Int? = 2, quoted: Bool = true) -> FixtureNEConfiguration {
    FixtureNEConfiguration(name: name + " configuration", application: app, applicationName: name,
                           vpn: FixtureNEVPN(tunnelType: tunnelType, enabled: enabled,
                                             proto: FixtureProviderProtocol(provider: provider, team: team, quoted: quoted)))
}

/// A Mac like the reporter's and the maintainer's together: Proxifier, VPN Bypass itself, a
/// split-tunnel VPN that is also an app proxy (GlobalProtect's shape), a packet tunnel, a DNS
/// proxy and two content filters.
private func sampleArchive() -> Data {
    coexistenceArchive([
        ("11111111-0000-0000-0000-000000000001", appProxy("Proxifier", app: "com.initex.proxifier.v3.macos",
                                                           provider: proxifierProvider, team: "NXELXU5YLW")),
        ("11111111-0000-0000-0000-000000000002", appProxy("VPN Bypass", app: "com.geiserx.vpn-bypass",
                                                           provider: "com.geiserx.vpn-bypass.proxy", team: "624WUVM8B4")),
        ("11111111-0000-0000-0000-000000000003", appProxy("Made-up Split VPN", app: "test.madeup.split",
                                                           provider: "test.madeup.split.extension", team: "SPLIT00001",
                                                           quoted: false)),
        ("11111111-0000-0000-0000-000000000004", appProxy("Made-up Tunnel", app: "test.madeup.tunnel",
                                                           provider: "test.madeup.tunnel.extension", team: "TUNNEL0001",
                                                           tunnelType: 1)),
        ("11111111-0000-0000-0000-000000000005", FixtureNEConfiguration(
            name: "dns", application: "test.madeup.dns", applicationName: "Made-up DNS",
            dnsProxy: FixtureSection(enabled: true, proto: FixtureProviderProtocol(provider: "test.madeup.dns.extension",
                                                                                   team: "DNSDNS0001")))),
        ("11111111-0000-0000-0000-000000000006", FixtureNEConfiguration(
            name: "filter", application: "test.madeup.filter", applicationName: nil, filter: FixtureContentFilter(enabled: true))),
        ("11111111-0000-0000-0000-000000000007", FixtureNEConfiguration(
            name: "off filter", application: "test.madeup.offfilter", applicationName: "Off Filter",
            filter: FixtureContentFilter(enabled: false))),
    ])
}

final class ProxyCoexistenceTests: XCTestCase {

    func testAppVPNAndUnexpectedDNSClassPreserveTheProxy() throws {
        let vpn = FixtureNEVPN(tunnelType: 2, enabled: true, proto: .init(provider: "test.proxy", team: "PXPZ95SK77"))
        let config = FixtureNEConfiguration(name: "private", application: "test.app", applicationName: "Product",
                                            vpn: vpn, dnsProxy: FixtureSection(enabled: true))
        for app in [true, false] {
            config.useAppVPN = app
            let data = coexistenceArchive([(UUID().uuidString, config)], vpnClass: app ? "NEVPNApp" : "NEVPN",
                                          dnsClass: app ? "NEDNSProxy" : "FutureDNS")
            let records = try XCTUnwrap(ProxyCoexistence.configurations(from: data))
            XCTAssertEqual(records.first?.vpnProvider, "test.proxy")
            let report = ProxyCoexistence.report(records, runningProviders: ["test.proxy"])
            XCTAssertEqual(report.activeNames, "Product", "a protected team alone never exempts a provider")
        }
        XCTAssertEqual(ProxyCoexistence.runningProviders(paths: ["/PlugIns/test.proxy.appex/Contents/MacOS/other"],
                                                         candidates: ["test.proxy"]), ["test.proxy"])
    }

    func testProviderAloneNeverGrantsConsent() {
        let proxy = CoexistingExtension(kind: .appProxy, name: "Product", provider: "provider", enabled: true, running: true)
        let report = ProxyCoexistenceReport(extensions: [proxy])
        XCTAssertEqual(ProxyCoexistence.verdict(report, accepted: ["provider"]), .blocked)
    }

    func testApprovalRequiresBothConfigurationAndProvider() throws {
        func report(_ id: String, _ provider: String) throws -> ProxyCoexistenceReport {
            let config = appProxy("Product", app: "app", provider: provider, team: "TEAM")
            let records = try XCTUnwrap(ProxyCoexistence.configurations(from: coexistenceArchive([(id, config)])))
            return ProxyCoexistence.report(records, runningProviders: [provider])
        }
        let id = UUID().uuidString
        let approved = try report(id, "provider").activeProxies.compactMap(\.acceptanceKey)
        XCTAssertEqual(approved.count, 1)
        XCTAssertEqual(try ProxyCoexistence.verdict(report(id, "provider"), accepted: approved), .allowed)
        XCTAssertEqual(try ProxyCoexistence.verdict(report(UUID().uuidString, "provider"), accepted: approved), .blocked)
        XCTAssertEqual(try ProxyCoexistence.verdict(report(id, "replacement"), accepted: approved), .blocked)
    }

    func testUnknownEnabledProtocolsNeedSeparateApprovals() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let entries = [true, false, true].map { enabled in
            (UUID().uuidString, appProxy("Other", app: "test", provider: "p", team: "A", enabled: enabled))
        }
        try coexistenceArchive(entries, protocolClass: "FutureProtocol").write(to: file)
        guard case .partial(let report) = ProxyCoexistence.readResult(path: file.path) else {
            return XCTFail("Expected an incomplete archive with two enabled unknown entries")
        }
        XCTAssertEqual(report.activeProxies.count, 2)
        XCTAssertEqual(Set(report.activeProxies.compactMap(\.acceptanceKey)).count, 2)
        XCTAssertEqual(ProxyCoexistence.verdict(report, accepted: []), .blocked)
        let approved = report.activeProxies.compactMap(\.acceptanceKey)
        XCTAssertEqual(ProxyCoexistence.verdict(report, accepted: approved), .allowed)
        let replacement = appProxy("Other", app: "test", provider: "changed", team: "A")
        try coexistenceArchive([(entries[0].0, replacement)], protocolClass: "FutureProtocol").write(to: file)
        let changed = try XCTUnwrap(ProxyCoexistence.readResult(path: file.path).report)
        XCTAssertEqual(ProxyCoexistence.verdict(changed, accepted: approved), .blocked)
    }

    func testUndecodableEntriesExcludeOurApplicationAndProvider() throws {
        let own = ProxyCoexistence.ownApplicationPrefix
        let entries = [(own, "other"), ("other", own + ".proxy"), ("other", "third.party")].map {
            (UUID().uuidString, appProxy("Product", app: $0.0, provider: $0.1, team: "T"))
        }
        for data in [coexistenceArchive(entries, configClass: "FutureConfiguration"),
                     coexistenceArchive(entries, protocolClass: "FutureProtocol")] {
            let read = try XCTUnwrap(ProxyCoexistence.configurationRead(from: data))
            XCTAssertEqual(read.unknownEntries.map { $0.id }, [entries[2].0])
        }
    }

    func testOnlyTypeTwoProxiesBlockAndUnknownProtocolsRequireAProvider() throws {
        let entries = [(nil, ""), (nil, "vpn"), (1, "packet"), (2, ""), (2, "proxy")].map {
            (UUID().uuidString, appProxy("Product", app: "app", provider: $0.1, team: "T", tunnelType: $0.0))
        }
        let unknown = coexistenceArchive(entries, protocolClass: "FutureProtocol")
        XCTAssertEqual(try XCTUnwrap(ProxyCoexistence.configurationRead(from: unknown)).unknownEntries.map { $0.id }, [entries[4].0])
        for proto in ["NEVPNProtocolIKEv2", "NEVPNProtocolIPSec", "NETunnelProviderProtocol"] {
            let data = coexistenceArchive(Array(entries.prefix(3)), protocolClass: proto)
            let read = try XCTUnwrap(ProxyCoexistence.configurationRead(from: data))
            XCTAssertTrue(read.unknownEntries.isEmpty, proto)
            XCTAssertTrue(ProxyCoexistence.report(read.configurations, runningProviders: ["vpn", "packet"]).activeProxies.isEmpty)
        }
    }

    func testUnfamiliarConfigurationClassStillChecksEnabled() throws {
        let entries = [true, false].map { enabled in
            (UUID().uuidString, appProxy("Other", app: "test", provider: "p", team: "A", enabled: enabled))
        }
        let data = coexistenceArchive(entries, configClass: "FutureConfiguration")
        let read = try XCTUnwrap(ProxyCoexistence.configurationRead(from: data))
        XCTAssertEqual(read.unknownEntries.map { $0.id }, [entries[0].0])
    }

    func testKnownTeamWithAnotherProviderStillBlocks() {
        for team in ["DE8Y96K9QP", "68WVV388M8", "PXPZ95SK77"] {
            XCTAssertFalse(CoexistingExtension(kind: .appProxy, name: "Other", provider: "test", team: team,
                                               enabled: true, running: true).isVPNClient)
        }
    }

    // MARK: - The archive

    func testReadsOtherAppsProxiesAndFiltersAndLeavesOutOurs() throws {
        let configurations = try XCTUnwrap(ProxyCoexistence.configurations(from: sampleArchive()))
        let report = ProxyCoexistence.report(configurations, runningProviders: [proxifierProvider])
        XCTAssertEqual(report.extensions, [
            CoexistingExtension(kind: .appProxy, name: "Proxifier", application: "com.initex.proxifier.v3.macos",
                                provider: proxifierProvider, team: "NXELXU5YLW", enabled: true, running: true,
                                configurationID: "11111111-0000-0000-0000-000000000001"),
            CoexistingExtension(kind: .appProxy, name: "Made-up Split VPN", application: "test.madeup.split",
                                provider: "test.madeup.split.extension", team: "SPLIT00001", enabled: true, running: false,
                                configurationID: "11111111-0000-0000-0000-000000000003"),
            CoexistingExtension(kind: .dnsProxy, name: "Made-up DNS", application: "test.madeup.dns",
                                provider: "test.madeup.dns.extension", team: "DNSDNS0001", enabled: true, running: false),
            CoexistingExtension(kind: .contentFilter, name: "Unknown network app", application: "test.madeup.filter",
                                enabled: true),
            CoexistingExtension(kind: .contentFilter, name: "Off Filter", application: "test.madeup.offfilter",
                                enabled: false),
        ], "VPN Bypass's own entry and the packet tunnel are not listed; a filter with no app name keeps its bundle id private")
        XCTAssertEqual(report.activeProxies.map(\.name), ["Proxifier"], "enabled and running app proxies only")
    }

    func testDataThatIsNotAnArchiveReadsAsNothing() {
        XCTAssertNil(ProxyCoexistence.configurations(from: Data("not a plist".utf8)))
        XCTAssertEqual(ProxyCoexistence.readResult(path: "/dev/null"), .unreadable)
    }

    func testTheTeamComesFromTheDesignatedRequirementQuotedOrNot() {
        XCTAssertEqual(ProxyCoexistence.team(fromRequirement: #"identifier "x" and certificate leaf[subject.OU] = "624WUVM8B4""#), "624WUVM8B4")
        XCTAssertEqual(ProxyCoexistence.team(fromRequirement: "anchor apple generic and certificate leaf[subject.OU] = PXPZ95SK77)"), "PXPZ95SK77")
        XCTAssertNil(ProxyCoexistence.team(fromRequirement: "anchor apple"))
        XCTAssertNil(ProxyCoexistence.team(fromRequirement: nil))
    }

    func testAProviderRunsWhenItsSystemExtensionOrNamedExecutableRuns() {
        let paths = [
            "/Library/SystemExtensions/0A1B/\(proxifierProvider).systemextension/Contents/MacOS/\(proxifierProvider)",
            "/Library/SystemExtensions/0C2D/test.other.systemextension/Contents/MacOS/netext",
            "/usr/local/bin/test.named.provider",
            "/Applications/Made-up.app/Contents/MacOS/test.madeup.split.extension.helper",
        ]
        let candidates: Set = [proxifierProvider, "test.other", "test.named.provider", "test.madeup.split.extension"]
        XCTAssertEqual(ProxyCoexistence.runningProviders(paths: paths, candidates: candidates),
                       [proxifierProvider, "test.other", "test.named.provider"],
                       "a path that only contains the id inside another name does not count")
    }

    // MARK: - The verdict

    func testOnlyARunningAppProxyOfAnotherAppHoldsPerAppRouting() {
        let filter = CoexistingExtension(kind: .contentFilter, name: "Microsoft Defender", enabled: true)
        let dns = CoexistingExtension(kind: .dnsProxy, name: "Made-up DNS", provider: "d", enabled: true, running: true)
        let idle = CoexistingExtension(kind: .appProxy, name: "GlobalProtect", provider: "g", enabled: true, running: false)
        let off = CoexistingExtension(kind: .appProxy, name: "Off", provider: "o", enabled: false, running: true)
        XCTAssertEqual(ProxyCoexistence.verdict(ProxyCoexistenceReport(extensions: [filter, dns, idle, off]), accepted: []),
                       .clear, "content filters, DNS proxies, and app proxies that are off or not running never hold it")
        // GlobalProtect's split tunnel, connected: a VPN client per-app routing is made to run beside.
        let globalProtect = CoexistingExtension(kind: .appProxy, name: "GlobalProtect",
                                                provider: "com.paloaltonetworks.GlobalProtect.client.extension",
                                                team: "PXPZ95SK77", enabled: true, running: true)
        XCTAssertEqual(ProxyCoexistence.verdict(ProxyCoexistenceReport(extensions: [filter, globalProtect]), accepted: []),
                       .clear, "a VPN client's own app proxy never holds it")
        XCTAssertTrue(globalProtect.diagnosticLine.contains("VPN client"), globalProtect.diagnosticLine)
        let proxifier = CoexistingExtension(kind: .appProxy, name: "Proxifier", provider: proxifierProvider,
                                            team: "NXELXU5YLW", enabled: true, running: true, configurationID: UUID().uuidString)
        XCTAssertEqual(ProxyCoexistence.verdict(ProxyCoexistenceReport(extensions: [globalProtect, proxifier]), accepted: []),
                       .blocked, "Proxifier's team is protected from claims but is a transparent proxy, not a VPN client")
        let report = ProxyCoexistenceReport(extensions: [filter, proxifier])
        XCTAssertEqual(ProxyCoexistence.verdict(report, accepted: []), .blocked)
        XCTAssertEqual(ProxyCoexistence.verdict(report, accepted: [proxifier].compactMap(\.acceptanceKey)), .allowed)
        let adguard = CoexistingExtension(kind: .appProxy, name: "AdGuard", provider: "test.adguard",
                                          enabled: true, running: true)
        XCTAssertEqual(ProxyCoexistence.verdict(ProxyCoexistenceReport(extensions: [proxifier, adguard]),
                                                accepted: [proxifier].compactMap(\.acceptanceKey)),
                       .blocked, "allowing one proxy does not allow another that appears later")
        XCTAssertEqual(ProxyCoexistenceReport(extensions: [proxifier, adguard]).activeNames, "AdGuard, Proxifier")
    }

    // MARK: - The words

    func testTheLinesNameTheOtherProxyAndSayWhatToDo() {
        let report = ProxyCoexistenceReport(extensions: [
            CoexistingExtension(kind: .appProxy, name: "Proxifier", provider: proxifierProvider, enabled: true, running: true)])
        let line = PerAppRouting.stateLine(.blocked(.otherTransparentProxy), coexistence: report)
        XCTAssertTrue(line.contains("Proxifier"), line)
        XCTAssertEqual(PerAppRouting.stateLine(.blocked(.otherTransparentProxy), coexistence: nil),
                       FlowEngineState.blocked(.otherTransparentProxy).line())
        XCTAssertEqual(FlowEngineState.blocked(.otherTransparentProxy).ruleReason, .perAppRoutingBlocked)
        let status = FlowEngineStatus(enabled: true, state: .blocked(.otherTransparentProxy),
                                      coexistence: .blocked, otherProxies: ["Proxifier"])
        XCTAssertEqual(status.state, "blocked")
        XCTAssertEqual(status.reason, "otherTransparentProxy")
        XCTAssertEqual(status.coexistence, "blocked")
        XCTAssertTrue(status.textLines.joined().contains("anyway=yes"), status.textLines.joined(separator: "\n"))
        XCTAssertTrue(status.textLines.joined().contains("Listed apps follow your domain, service and IP routes meanwhile"),
                      "status says what still works while the guard holds it (#297)")
        let unconfirmed = FlowEngineStatus(enabled: true, state: .blocked(.otherTransparentProxy), shutdownUnconfirmed: true,
                                           coexistence: .blocked, otherProxies: ["Proxifier"])
        XCTAssertFalse(unconfirmed.textLines.joined().contains("Listed apps follow"),
                       "while the old session may still run, nothing says where listed apps go")
        XCTAssertNil(FlowEngineStatus(enabled: true, state: .active, otherProxies: ["Proxifier"]).otherProxies,
                     "nothing is said while no other proxy is in the way")
    }

    /// #297: a Proxifier user read "blocked" and took it that nothing worked; the note says the
    /// listed apps follow the routes like every other app, and that the routes still apply. English and Spanish here;
    /// scripts/check-localizations.py fails CI when any language lacks the entry.
    func testTheBlockedNoteSaysListedAppsFollowTheRoutes() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let resources = root.appendingPathComponent("Sources/VPNBypassCore/Resources")
        let en = try XCTUnwrap(Bundle(url: resources.appendingPathComponent("en.lproj")))
        let english = PerAppRouting.otherProxyRoutesNote(in: en)
        XCTAssertTrue(english.contains("listed apps are routed like every other app"), english)
        XCTAssertTrue(english.contains("domain, service and IP routes"), english)
        XCTAssertFalse(english.contains("use the VPN"), "a Bypass route can still take a listed app's destination around it")
        let es = try XCTUnwrap(Bundle(url: resources.appendingPathComponent("es.lproj")))
        XCTAssertTrue(PerAppRouting.otherProxyRoutesNote(in: es).contains("se enrutan como cualquier otra app"))
    }
}

// MARK: - The guard in the manager

@MainActor
final class CoexistenceGuardTests: XCTestCase {
    private var system: FakeFlowEngineSystem!
    private var engine: FlowEngineManager!
    private var enabled = false
    private var allowed: [String] { engine.allowedProxies }
    private var found: ProxyCoexistenceReport?
    private let ruleID = UUID()
    private let directID = UUID()

    private let proxifier = CoexistingExtension(kind: .appProxy, name: "Proxifier", application: "com.initex.proxifier.v3.macos",
                                                provider: proxifierProvider, team: "NXELXU5YLW", enabled: true, running: true, configurationID: UUID().uuidString)
    private let adguard = CoexistingExtension(kind: .appProxy, name: "AdGuard", provider: "test.adguard.extension",
                                              team: "ADGUARD001", enabled: true, running: true, configurationID: UUID().uuidString)

    override func setUp() async throws {
        system = FakeFlowEngineSystem()
        enabled = false
        found = ProxyCoexistenceReport(extensions: [proxifier])
        let e = FlowEngineManager(system: system)
        let input = FlowPolicyCompiler.Input(
            mode: .custom,
            processRules: [.init(id: ruleID, pattern: "com.example.App", routeID: directID, order: 0)],
            routes: [.init(id: directID, kind: .direct)],
            physicalInterface: "en0")
        e.inputs = { input }
        e.isEnabled = { [unowned self] in self.enabled }
        e.saveEnabled = { [unowned self] in self.enabled = $0 }
        e.wasActivated = { false }
        e.saveActivated = { _ in }
        e.sleep = { _ in await Task.yield() }
        e.heartbeatWait = { _ in try? await Task.sleep(nanoseconds: 3_600_000_000_000) }
        e.retryWait = { _ in try? await Task.sleep(nanoseconds: 3_600_000_000_000) }
        e.readCoexistence = { [unowned self] in .complete(self.found ?? ProxyCoexistenceReport(extensions: [])) }
        e.appVersion = "6.6.0"
        engine = e
    }

    private func until(_ what: String, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition(), what, file: file, line: line)
    }

    func testAnotherTransparentProxyHoldsPerAppRoutingBeforeAnythingIsAsked() async {
        engine.setEnabled(true)
        await until("held by the guard") { engine.state == .blocked(.otherTransparentProxy) }
        XCTAssertEqual(system.activationRequests + system.starts + system.sent.count, 0,
                       "no activation request, no session, no policy")
        XCTAssertTrue(enabled, "the switch stays on: it waits")
        XCTAssertEqual(engine.status().coexistence, "blocked")
        XCTAssertEqual(engine.status().otherProxies, ["Proxifier"])

        // Turned off by hand before anything was installed: nothing to remove, no password prompt.
        engine.setEnabled(false)
        XCTAssertEqual(engine.state, .off)
        XCTAssertEqual(system.deactivationRequests, 0)
    }

    func testTurnOnAnywayStartsItAndIsRememberedForThatProxyOnly() async {
        engine.setEnabled(true)
        await until("held") { engine.state == .blocked(.otherTransparentProxy) }
        engine.turnOnAnyway()
        await until("active beside Proxifier") { engine.state == .active }
        XCTAssertEqual(allowed, [proxifier].compactMap(\.acceptanceKey))
        XCTAssertEqual(engine.coexistenceVerdict, .allowed)
        XCTAssertEqual(engine.status().coexistence, "allowed")
        XCTAssertEqual(system.sent.last?.declinedTeams, [],
                       "no vendor's whole team is declined: Proxifier's own connections are by FlowDecider.protectedTeams, and listed apps of an app proxy's team stay claimed")

        // A crash restarts the session; the guard looks again, and a proxy nobody allowed holds it.
        found = ProxyCoexistenceReport(extensions: [proxifier, adguard])
        system.crash()
        await until("held again for AdGuard") { engine.state == .blocked(.otherTransparentProxy) }
        XCTAssertNotEqual(system.session, .connected, "the session is not left running")
        XCTAssertTrue(PerAppRouting.stateLine(engine.state, coexistence: engine.coexistence).contains("AdGuard"))
    }

    func testItStartsByItselfOnceTheOtherProxyStops() async {
        engine.setEnabled(true)
        await until("held") { engine.state == .blocked(.otherTransparentProxy) }
        found = ProxyCoexistenceReport(extensions: [])
        engine.inputsChanged()
        await until("active once Proxifier is gone") { engine.state == .active }
        XCTAssertEqual(allowed, [], "nothing was allowed")
    }

    func testWithdrawalStopsBeforeUnreadableScanAndWaitsForClearance() async {
        engine.turnOnAnyway()
        await until("active") { engine.state == .active }
        var scans = 0
        engine.readCoexistence = { [unowned self] in
            scans += 1
            XCTAssertEqual(self.system.configuration, false, "disable before looking again")
            return .unreadable
        }
        engine.withdrawAllowance()
        XCTAssertEqual(system.stops, 1)
        await until("guard decision") { scans > 0 && engine.state != .starting }
        XCTAssertEqual(engine.state, .blocked(.otherTransparentProxy))
        XCTAssertEqual(engine.status().coexistence, "unreadable")
        XCTAssertFalse(engine.status().textLines.joined().contains("routing continued"))
        XCTAssertEqual(system.session, .disconnected)
        XCTAssertEqual(system.activationRequests, 1)
        engine.readCoexistence = { [proxifier] in .complete(.init(extensions: [proxifier])) }
        engine.inputsChanged()
        await until("proxy still present") { engine.coexistenceVerdict == .blocked }
        engine.readCoexistence = { .unreadable }
        engine.inputsChanged()
        await until("unreadable again") { engine.coexistenceReadFailed }
        XCTAssertEqual(engine.state, .blocked(.otherTransparentProxy))
        engine.readCoexistence = { .complete(.init(extensions: [])) }
        engine.inputsChanged()
        await until("clear") { engine.state == .active }
        XCTAssertEqual(system.starts, 2)
    }

    private func withdrawDuringEnablingSave() async {
        system.holdSave = true
        system.holdOnlyEnablingSaves = true
        engine.turnOnAnyway()
        await until("configuration prompt") { system.saves == [true] }
        engine.withdrawAllowance()
        await until("withdrawal disabled before the prompt completed") { system.saves == [true, false] }
        XCTAssertNil(system.configuration)
    }

    func testLateEnablingSaveAfterWithdrawalIsDisabled() async {
        await withdrawDuringEnablingSave()
        system.holdSave = false
        await until("late save disabled") { system.configuration == false }
        XCTAssertEqual(system.saves, [true, false, false])
        XCTAssertEqual(engine.state, .blocked(.otherTransparentProxy))
        XCTAssertTrue(enabled)
        XCTAssertEqual(system.starts, 0)
    }

    func testLateEnablingSaveAfterReapprovalIsKept() async {
        await withdrawDuringEnablingSave()
        system.activationAnswer = nil
        engine.turnOnAnyway()
        await until("new approval reached activation") { system.activationRequests == 2 }
        system.holdSave = false
        await until("old prompt completed") { system.configuration == true }
        system.finishActivation(.activated)
        await until("active") { engine.state == .active }
        XCTAssertEqual(system.saves, [true, false])
        XCTAssertEqual(system.configuration, true)
    }

    func testOffAfterWithdrawalDoesNotStrandTheNextTurnOn() async {
        engine.turnOnAnyway()
        await until("active") { engine.state == .active }
        engine.withdrawAllowance()
        await until("held") { engine.state == .blocked(.otherTransparentProxy) }
        engine.setEnabled(false)
        engine.readCoexistence = { .unreadable }
        engine.setEnabled(true)
        await until("guard decision") { engine.coexistenceReadFailed && engine.state != .starting }
        XCTAssertEqual(engine.state, .active, "an unreadable store does not block a fresh turn-on")
    }

    func testWithdrawalAllowsExplicitReapprovalAfterUnreadableScan() async {
        engine.turnOnAnyway()
        await until("active") { engine.state == .active }
        let displayed = engine.coexistence
        engine.readCoexistence = { .unreadable }
        engine.withdrawAllowance()
        await until("scan failed") { engine.coexistenceReadFailed }
        XCTAssertEqual(engine.coexistence, displayed)
        engine.turnOnAnyway(displayed: displayed)
        await until("approved again") { engine.state == .active }
        XCTAssertEqual(system.starts, 2)
    }

    func testStopAllowingAndTurningOffTakeTheChoiceBack() async {
        engine.turnOnAnyway()
        await until("active") { engine.state == .active }
        XCTAssertEqual(allowed, [proxifier].compactMap(\.acceptanceKey), "engine.on anyway=yes allows what the first look finds")
        engine.withdrawAllowance()
        await until("held again") { engine.state == .blocked(.otherTransparentProxy) }
        XCTAssertNotEqual(system.session, .connected, "Stop Allowing stops the running session")
        XCTAssertEqual(allowed, [])

        engine.turnOnAnyway()
        await until("active again") { engine.state == .active }
        engine.setEnabled(false)
        XCTAssertEqual(allowed, [], "off by hand forgets Turn On Anyway")
        XCTAssertNil(engine.status().coexistence, "off, the guard's last look says nothing about now")
        XCTAssertNil(engine.status().otherProxies)
    }

    /// `engine.on anyway=yes` while a look of the guard is in flight (at login, after a failed
    /// start) is kept for that look, not dropped.
    func testTurnOnAnywayDuringALookIsKept() async {
        var held: CheckedContinuation<Void, Never>?
        var first = true
        engine.readCoexistence = { [unowned self] in
            if first {
                first = false
                await withCheckedContinuation { held = $0 }
            }
            return .complete(self.found ?? ProxyCoexistenceReport(extensions: []))
        }
        engine.setEnabled(true)
        await until("a look in flight") { held != nil }
        XCTAssertEqual(engine.state, .starting)
        engine.turnOnAnyway()
        held?.resume()
        await until("active beside Proxifier") { engine.state == .active }
        XCTAssertEqual(allowed, [proxifier].compactMap(\.acceptanceKey))
    }

    func testWithNothingElseRunningTheGuardChangesNothing() async {
        found = ProxyCoexistenceReport(extensions: [
            CoexistingExtension(kind: .contentFilter, name: "Microsoft Defender", enabled: true),
            CoexistingExtension(kind: .appProxy, name: "GlobalProtect", provider: "g", team: "PXPZ95SK77",
                                enabled: true, running: false)])
        engine.setEnabled(true)
        await until("active") { engine.state == .active }
        XCTAssertEqual(engine.status().coexistence, nil)
        XCTAssertEqual(system.sent.last?.declinedTeams, [], "an app proxy's team is not added to the policy")
    }

    func testUpgradeFrom660AdoptsStopsAndDisablesBeforeBlocking() async {
        enabled = true
        system.configuration = true
        system.sessionOnLoad = .connected
        engine.begin()
        await until("held") { engine.state == .blocked(.otherTransparentProxy) }
        XCTAssertEqual(system.stops, 1)
        XCTAssertEqual(system.session, .disconnected)
        XCTAssertEqual(system.configuration, false)
        XCTAssertTrue(engine.mayBeInstalled)
        XCTAssertEqual(engine.status().coexistence, "blocked")
        XCTAssertEqual(system.activationRequests, 0)
    }

    private func legacySettings() throws -> FlowEngineSetting {
        let json = #"{"enabled":true,"allowedProxies":["\#(proxifierProvider)"],"safetyNetTargets":[]}"#
        return try JSONDecoder().decode(FlowEngineSetting.self, from: Data(json.utf8))
    }

    func testConfigRoundTripDropsLegacyApproval() throws {
        let data = try JSONEncoder().encode(legacySettings())
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(json["allowedProxies"])
        XCTAssertEqual(json["enabled"] as? Bool, true)
        XCTAssertEqual(json["safetyNetTargets"] as? [String], [])
    }

    func testRelaunchIgnoresLegacyApprovalAndStopsSession() async throws {
        let setting = try legacySettings()
        enabled = setting.enabled
        system.configuration = true
        system.sessionOnLoad = .connected
        engine.begin()
        await until("guard decision") { engine.state == .blocked(.otherTransparentProxy) || engine.state == .active }
        XCTAssertEqual(engine.state, .blocked(.otherTransparentProxy))
        XCTAssertEqual(system.stops, 1)
        XCTAssertEqual(system.configuration, false)
        XCTAssertEqual(system.starts, 0)
    }

    func testDisplayedApprovalCannotApproveAReplacement() async {
        engine.setEnabled(true)
        await until("held") { engine.state == .blocked(.otherTransparentProxy) }
        found = .init(extensions: [adguard])
        engine.turnOnAnyway()
        await until("new proxy") { engine.coexistence?.activeNames == "AdGuard" }
        XCTAssertEqual(allowed, [proxifier].compactMap(\.acceptanceKey))
        XCTAssertEqual(engine.state, .blocked(.otherTransparentProxy))
        XCTAssertEqual(system.starts, 0)
    }

    func testOffCancelsPendingConsent() async {
        var held: CheckedContinuation<Void, Never>?
        var first = true
        engine.readCoexistence = { [unowned self] in
            if first {
                first = false
                await withCheckedContinuation { held = $0 }
            }
            return .complete(self.found!)
        }
        engine.turnOnAnyway()
        await until("reading") { held != nil }
        engine.setEnabled(false)
        held?.resume()
        engine.setEnabled(true)
        await until("read again") { engine.coexistence != nil }
        XCTAssertEqual(allowed, [])
        XCTAssertEqual(engine.state, .blocked(.otherTransparentProxy))
    }

    func testCrashShutdownRevokesConsentBeforeNextStart() async {
        engine.turnOnAnyway()
        await until("active") { engine.state == .active }
        system.crash()
        await until("restarted") { system.starts == 2 && engine.state == .active }
        system.crash()
        await until("stopped") { engine.state == .failed(.stoppedTwice) }
        XCTAssertTrue(allowed.isEmpty)
        engine.setEnabled(true)
        await until("guard decision") { engine.state == .blocked(.otherTransparentProxy) || engine.state == .active }
        XCTAssertEqual(engine.state, .blocked(.otherTransparentProxy))
    }

    func testImportedOffSwitchRevokesConsent() async {
        engine.turnOnAnyway()
        await until("active") { engine.state == .active }
        enabled = false
        engine.inputsChanged()
        XCTAssertTrue(allowed.isEmpty)
    }

    func testDecliningConfigurationRevokesConsent() async {
        system.saveAnswer = .declined
        engine.turnOnAnyway()
        await until("declined") { engine.state == .failed(.configurationDeclined) }
        XCTAssertTrue(allowed.isEmpty)
    }

    func testDeclinedWithdrawalWaitsForGuardCycleBeforeRetrying() async {
        engine.turnOnAnyway()
        await until("active") { engine.state == .active }
        var waiting = false
        engine.heartbeatWait = { _ in
            waiting = true
            try? await Task.sleep(nanoseconds: 30_000_000_000)
        }
        system.saveAnswer = .declined
        engine.readCoexistence = { .unreadable }
        engine.withdrawAllowance()
        await until("retry scheduled") { waiting }
        XCTAssertEqual(system.saves.filter { !$0 }.count, 1)
        XCTAssertEqual(engine.status().shutdownUnconfirmed, true)
        engine.setEnabled(false)
    }

    func testDeclineRemainsUnconfirmedEvenAfterSessionDisconnects() async {
        system.configuration = true
        system.sessionOnLoad = .connected
        system.saveAnswer = .declined
        engine.setEnabled(true)
        await until("held") { engine.state == .blocked(.otherTransparentProxy) }
        XCTAssertEqual(system.session, .disconnected)
        let line = PerAppRouting.stateLine(engine.state, coexistence: engine.coexistence,
                                           shutdownUnconfirmed: engine.shutdownUnconfirmed)
        XCTAssertFalse(line.contains("has not started"), line)
        XCTAssertTrue(line.contains("macOS") && line.contains("Proxifier"), line)
        XCTAssertEqual(engine.status().shutdownUnconfirmed, true)
        XCTAssertTrue(engine.status().textLines.joined().contains("shutdown unconfirmed"))
    }

    func testDeclinedGuardDisableWarnsAndRetriesUntilStopped() async {
        var messages = [String]()
        engine.log = { _, message in messages.append(message) }
        var tick: CheckedContinuation<Void, Never>?
        engine.heartbeatWait = { _ in await withCheckedContinuation { tick = $0 } }
        system.configuration = true
        system.sessionOnLoad = .connected
        system.ignoreStop = true
        system.saveAnswer = .declined
        engine.setEnabled(true)
        await until("guard retry scheduled") { tick != nil }
        XCTAssertEqual(system.configuration, true)
        XCTAssertEqual(engine.status().shutdownUnconfirmed, true)
        XCTAssertTrue(engine.status().textLines.joined().contains("shutdown unconfirmed"))
        XCTAssertFalse(engine.status().textLines.joined().contains("not started"))
        for answer in [FlowEngineSaveResult.declined, .saved] {
            let previous = tick
            tick = nil
            let saves = system.saves.count
            system.saveAnswer = answer
            system.ignoreStop = answer == .declined
            previous?.resume()
            await until("next guard retry") { tick != nil }
            XCTAssertGreaterThan(system.saves.count, saves)
        }
        XCTAssertEqual(messages.filter { $0.contains("could not be turned off") }.count, 1)
        XCTAssertEqual(system.configuration, false)
        XCTAssertEqual(system.session, .disconnected)
        XCTAssertNil(engine.status().shutdownUnconfirmed)
        XCTAssertFalse(engine.status().textLines.joined().contains("shutdown unconfirmed"))
        XCTAssertEqual(system.activationRequests, 0)
        engine.setEnabled(false)
        tick?.resume()
    }

    func testBlockedRetriesLogReadAndDisableErrorsOnlyOnChange() async {
        var messages = [String]()
        engine.log = { _, message in messages.append(message) }
        var tick: CheckedContinuation<Void, Never>?
        engine.heartbeatWait = { _ in await withCheckedContinuation { tick = $0 } }
        system.failingReads = 100
        engine.setEnabled(true)
        await until("blocked") { tick != nil }
        for fails in [true, false, true] {
            system.failingReads = fails ? 100 : 0
            let previous = tick
            tick = nil
            previous?.resume()
            await until("retried") { tick != nil }
        }
        XCTAssertEqual(messages.filter { $0.contains("could not read the existing configuration") }.count, 2)
        XCTAssertEqual(messages.filter { $0.contains("could not be turned off") }.count, 2)
        engine.setEnabled(false)
        tick?.resume()
    }

    func testRemovalRevokesConsent() async {
        engine.turnOnAnyway()
        await until("active") { engine.state == .active }
        engine.removeExtension()
        XCTAssertTrue(allowed.isEmpty)
    }

    func testUnreadableIsReportedAndDoesNotBlock() async {
        var messages = [String]()
        engine.log = { _, message in messages.append(message) }
        engine.readCoexistence = { .unreadable }
        engine.setEnabled(true)
        await until("active") { engine.state == .active }
        XCTAssertEqual(engine.status().coexistence, "unreadable")
        XCTAssertTrue(engine.status().textLines.joined().contains("couldn't check other proxies"))
        XCTAssertTrue(messages.joined().contains("couldn't check other proxies"))
    }

    func testHeartbeatTracksQuitAndNewProxyWithoutStopping() async {
        var tick: CheckedContinuation<Void, Never>?
        engine.heartbeatWait = { _ in await withCheckedContinuation { tick = $0 } }
        engine.configuredTargets = { FlowEngineSetting.defaultTargets }
        engine.probe = { _ in true }
        engine.turnOnAnyway()
        await until("active") { self.engine.state == .active && tick != nil }
        for next in [[], [adguard]] {
            found = .init(extensions: next)
            let previous = tick
            tick = nil
            previous?.resume()
            await until("tick") { tick != nil }
            XCTAssertEqual(engine.status().otherProxies, next.isEmpty ? nil : ["AdGuard"])
            XCTAssertEqual(engine.status().coexistence, next.isEmpty ? nil : "unapproved")
            XCTAssertEqual(system.stops, 0)
        }
        let net = engine.safetyNet
        engine.turnOnAnyway() // engine.on anyway=yes, with the latest heartbeat report
        XCTAssertEqual(engine.status().coexistence, "allowed")
        XCTAssertEqual(allowed, [adguard].compactMap(\.acceptanceKey))
        XCTAssertEqual(engine.safetyNet, net)
        XCTAssertEqual(system.starts, 1)
        XCTAssertEqual(system.stops, 0)
        engine.setEnabled(false)
        tick?.resume()
    }

    func testRetryCancelledOnNewAttemptAndOff() async {
        var waits = 0, cancellations = 0
        engine.heartbeatWait = { _ in
            waits += 1
            do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { cancellations += 1 }
        }
        engine.setEnabled(true)
        await until("first wait") { waits == 1 }
        engine.inputsChanged()
        await until("second wait") { waits == 2 }
        engine.setEnabled(false)
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(cancellations, 2)
    }
}
