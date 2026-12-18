// LocalizationCoverageTests.swift
// Strings that shipped in 5.0.0 with no Spanish or French entry, so a Mac set to either
// language showed them in English. scripts/check-localizations.py checks every key in Sources/;
// these tests pin the ones a user meets when something is wrong, and the specifier order of the
// sentences built from parts.

import XCTest
@testable import VPNBypassCore

final class LocalizationCoverageTests: XCTestCase {

    /// A language folder from the source tree; a test run has no app bundle to take it from.
    private func lproj(_ language: String) throws -> Bundle {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try XCTUnwrap(Bundle(url: root.appendingPathComponent("Sources/VPNBypassCore/Resources/\(language).lproj")))
    }

    private func text(_ key: String, _ bundle: Bundle) -> String {
        bundle.localizedString(forKey: key, value: nil, table: nil)
    }

    private let helperRepair = [
        "The privileged helper is not running — no routes are being enforced. Open Settings → Status to repair it.",
        "Can't refresh: the privileged helper is not running. Open Settings → Status to repair it.",
    ]

    func testTheHelperRepairNotificationsAreTranslated() throws {
        for language in AppLanguage.translationCodes {
            let bundle = try lproj(language)
            for key in helperRepair + ["Fix…",
                                       "The privileged helper isn't ready, so no routes could be applied."] {
                XCTAssertNotEqual(text(key, bundle), key, "\(language) leaves \"\(key)\" in English")
            }
        }
    }

    /// The notification sends the user to a page by name, so it has to use the names the
    /// translated Settings window shows.
    func testTheRepairNotificationsNameThePagesAsSettingsShowsThem() throws {
        for language in AppLanguage.translationCodes {
            let bundle = try lproj(language)
            let path = "\(text("Settings", bundle)) → \(text("Status", bundle))"
            for key in helperRepair {
                XCTAssertTrue(text(key, bundle).contains(path), "\(language): \"\(text(key, bundle))\" does not say \(path)")
            }
        }
        XCTAssertTrue(text(helperRepair[0], try lproj("es")).contains("Ajustes → Estado"))
        XCTAssertTrue(text(helperRepair[0], try lproj("fr")).contains("Réglages → État"))
        XCTAssertTrue(text(helperRepair[0], try lproj("zh-Hans")).contains("设置 → 状态"))
    }

    func testTheRoutesAndRulesPagesAreTranslated() throws {
        // Form labels and the name hint went through a String, which nothing looked up; they are now keys.
        let keys = ["Always there", "Your routes", "Your physical connection", "Upstream Host", "Upstream Port", "Proxy port on peer",
                    "e.g. Residential Proxy", "e.g. Work VPN",
                    "Tailscale Peer", "Everything else", "Match", "Pattern", "Edit Rule", "No rules yet",
                    "Primary VPN (automatic)"]
        for language in AppLanguage.translationCodes {
            let bundle = try lproj(language)
            for key in keys {
                XCTAssertNotEqual(text(key, bundle), key, "\(language) leaves \"\(key)\" in English")
            }
        }
    }

    /// Settings > Status shows the helper install error, and the route and rule editors show their
    /// validation error, through a String; String(localized:) is what makes them keys.
    func testTheHelperInstallAndEditorErrorsAreTranslated() throws {
        let keys = ["Not running from app bundle", "Helper binary not found in app bundle",
                    "Helper plist not found in app bundle",
                    "VPN Bypass needs your administrator password to update its helper.",
                    "This needs a newer helper. Update it in Settings → Status.",
                    "The administrator password prompt was cancelled.", "No administrator password was entered in time.",
                    "Name is required.", "Select a Tailscale peer (or enter its 100.x IP).", "Upstream host is required.",
                    "Port must be a number between 1 and 65535.", "Select a service.", "Pattern is required.",
                    "Enter a valid IPv4 address (e.g. 10.0.0.5).", "Enter a valid IPv4 CIDR range (e.g. 10.0.0.0/8).",
                    "Select a route."]
        for language in AppLanguage.translationCodes {
            let bundle = try lproj(language)
            for key in keys {
                XCTAssertNotEqual(text(key, bundle), key, "\(language) leaves \"\(key)\" in English")
            }
        }
        XCTAssertEqual(text("Direct", try lproj("es")), "Directo")
        XCTAssertEqual(text("Direct", try lproj("zh-Hans")), "直连")
    }

    /// The lproj folders are the one language list: the picker, both Info.plists and the
    /// extension's folders must name the same languages, English first.
    func testTheLanguageFoldersAreTheOneList() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func folders(_ path: String) throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(path).path)
                .filter { $0.hasSuffix(".lproj") }.map { String($0.dropLast(6)) })
        }
        func declared(_ path: String) throws -> Set<String> {
            let data = try Data(contentsOf: root.appendingPathComponent(path))
            let plist = try XCTUnwrap(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            return Set(try XCTUnwrap(plist["CFBundleLocalizations"] as? [String], path))
        }
        let app = try folders("Sources/VPNBypassCore/Resources")
        XCTAssertEqual(AppLanguage.defaultCode, "en")
        XCTAssertEqual(AppLanguage.supported.first, "en")
        XCTAssertEqual(Set(AppLanguage.supported), app)
        XCTAssertEqual(AppLanguage.supported.count, app.count, "no duplicates")
        XCTAssertEqual(try folders("Proxy"), app)
        XCTAssertEqual(try declared("Info.plist"), app)
        XCTAssertEqual(try declared("Proxy/Info.plist"), app)
        // Xcode 26.6's SwiftPM lowercases the folder names in the test bundle (pt-br, zh-hans).
        let lowercased = AppLanguage.codes(["Base", "zh-hans", "en", "pt-br"])
        XCTAssertEqual(lowercased.first, "en")
        XCTAssertEqual(Set(lowercased), ["en", "pt-BR", "zh-Hans"])
    }

    /// macOS names each language in itself, so the picker needs no table of names.
    func testThePickerNamesEachLanguageInItself() {
        XCTAssertEqual(AppLanguage.nativeName("en"), "English")
        XCTAssertEqual(AppLanguage.nativeName("es"), "Español")
        XCTAssertEqual(AppLanguage.nativeName("fr"), "Français")
        XCTAssertEqual(AppLanguage.nativeName("zh-Hans"), "简体中文")
        XCTAssertEqual(AppLanguage.nativeName("zh-Hant"), "繁體中文")
        for code in AppLanguage.supported {
            XCTAssertNotEqual(AppLanguage.nativeName(code), code, code)
        }
    }

    /// Editing CFBundleLocalizations must keep the marker scripts/bump-version.sh finds the
    /// version by; a plist rewrite once dropped it.
    func testInfoPlistKeepsTheVersionMarker() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let info = try String(contentsOf: root.appendingPathComponent("Info.plist"), encoding: .utf8)
        XCTAssertTrue(info.contains("</string><!-- VERSION -->"))
    }

    /// The route row's type badge and status, the rule row's match badge and the rule's route
    /// chip went through a String, which Text shows as it is, so 5.0.1 drew the rule badges and
    /// "Choose Route" in English.
    @MainActor
    func testTheRouteAndRuleBadgesAreTranslated() throws {
        let es = try lproj("es"), fr = try lproj("fr")
        let direct = Route(name: "Direct", egress: .direct)
        let primaryVPN = Route(name: "VPN", egress: .vpnDefault, vpnSelector: VPNSelector(kind: .primary))

        XCTAssertEqual(RouteRow.typeLabel(.direct, in: es), "Directo")
        XCTAssertEqual(RouteRow.vpnTarget(primaryVPN, in: es), "VPN principal")
        XCTAssertEqual(RouteRow.vpnTarget(primaryVPN, in: fr), "VPN principal")
        XCTAssertEqual(RouteRow.detail(Route(name: "p", egress: .proxySOCKS5, enabled: false, proxyHost: "198.51.100.7", proxyPort: 1080),
                                       listenerPort: nil, in: es),
                       "\(text("Listener off", es)) → 198.51.100.7:1080")

        XCTAssertEqual(RulesRouteChipMenu.chip(for: nil, vpnName: nil, in: es).name, "Elegir ruta")
        XCTAssertEqual(RulesRouteChipMenu.chip(for: nil, vpnName: nil, in: fr).name, "Choisir une route")
        XCTAssertEqual(RulesRouteChipMenu.chip(for: direct, vpnName: nil, in: es).name, "Directo")
        XCTAssertEqual(RulesRouteChipMenu.spokenName(row: "en.wikipedia.org", route: "Directo", in: es),
                       "Ruta de en.wikipedia.org: Directo")
    }

    /// `.unknown`'s raw value is the English placeholder "Unknown VPN"; the Routes page, the
    /// rule chips and the dropdown show their own localized "VPN" in its place.
    func testAnUnknownVPNHasNoNameToShow() {
        XCTAssertNil(VPNType.unknown.knownName)
        XCTAssertEqual(VPNType.wireGuard.knownName, "WireGuard")
        XCTAssertEqual(Route(name: "", egress: .vpnDefault).friendlyName(vpnName: VPNType.unknown.knownName), "VPN")
    }

    /// The Routes page's System Routes rows take their names as a String, so 5.0.1 drew
    /// "Direct" in English there.
    @MainActor
    func testTheSystemRouteNamesAreTranslated() throws {
        let es = try lproj("es")
        XCTAssertEqual(RoutesTab.systemRouteNames(vpnType: nil, in: es).direct, "Directo")
        XCTAssertEqual(RoutesTab.systemRouteNames(vpnType: .unknown, in: es).vpn, "VPN")
        XCTAssertEqual(RoutesTab.systemRouteNames(vpnType: .wireGuard, in: es).vpn, "WireGuard")
    }

    /// A tunnel the app could not name is labelled with `.unknown`'s raw value, "Unknown VPN";
    /// the Status page's tunnel list and both VPN pickers show "VPN" in its place.
    func testAnUnknownTunnelLabelShowsAsVPN() {
        XCTAssertEqual(VPNType.displayLabel(VPNType.unknown.rawValue), "VPN")
        XCTAssertEqual(VPNType.displayLabel("WireGuard"), "WireGuard")
        XCTAssertEqual(VPNType.displayLabel("VPN (utun4)"), "VPN (utun4)")
    }

    /// The Remove All Routes question is built from parts; the translation must put each part in its place.
    func testTheRemoveAllQuestionKeepsItsPartsInOrder() throws {
        let es = try lproj("es"), fr = try lproj("fr")
        let whatES = String(format: text("Your %@ and %@", es), "2 servicios", "1 dominio")
        XCTAssertEqual(String(format: text("%@ will go through the VPN %@.", es), whatES, text("until you refresh routes", es)),
                       "Lo que tienes en la lista (2 servicios y 1 dominio) pasará por la VPN hasta que actualices las rutas.")
        let whatFR = String(format: text("Your %@", fr), "2 services")
        XCTAssertEqual(String(format: text("%@ will go through the VPN %@.", fr), whatFR, text("until you refresh routes", fr)),
                       "Ce que vous avez listé (2 services) passera par le VPN jusqu'à ce que vous actualisiez les routes.")
        XCTAssertEqual(String(format: text("%@ · %@ — not connected", fr), "Cisco", "utun4"), "Cisco · utun4 — non connecté")
    }

    func testPerAppRoutesMethodStringsAreTranslated() throws {
        let keys = ["Method", "System extension", "Routes", "Use Routes Instead", "Per-app routing method"]
        // "Routes" is the genuine French and Dutch word.
        let cognates: [String: Set<String>] = ["Routes": ["fr", "nl"]]
        for language in AppLanguage.translationCodes {
            let bundle = try lproj(language)
            for key in keys {
                let value = bundle.localizedString(forKey: key, value: "__MISSING__", table: nil)
                XCTAssertNotEqual(value, "__MISSING__", "\(language) is missing \"\(key)\"")
                if cognates[key]?.contains(language) == true { continue }
                XCTAssertNotEqual(value, key, "\(language) leaves \"\(key)\" in English")
            }
        }
    }
}
