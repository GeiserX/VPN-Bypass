// AppLanguage.swift
// Single source of truth for the app's supported languages, backed by Resources/languages.json.
// Adding a new language only requires adding it to languages.json, running `scripts/l10n.py sync-plists`,
// and providing its .lproj strings catalogs.

import CoreGraphics
import Foundation

/// The language the app's sentences come in, which can differ from the system region's (the
/// app may use an explicitly selected language, or fall back to English when the system language
/// is not among the supported translations): dates and lists inside a sentence follow the chosen
/// language, never the system locale.
public enum AppLanguage {
    public struct SupportedLanguage: Codable, Equatable, Hashable, Identifiable, Sendable {
        public let code: String
        public let nativeName: String
        public let dropdownExtraWidth: CGFloat
        public let rtl: Bool

        public var id: String { code }

        public init(code: String, nativeName: String, dropdownExtraWidth: CGFloat = 0, rtl: Bool = false) {
            self.code = code
            self.nativeName = nativeName
            self.dropdownExtraWidth = dropdownExtraWidth
            self.rtl = rtl
        }
    }

    private struct Manifest: Codable {
        let `default`: String
        let languages: [SupportedLanguage]
    }

    /// The canonical default/reference language code.
    public static let defaultCode: String = loadedManifest.default

    /// Every language the app ships, in picker display order (loaded from `languages.json`).
    public static let supported: [SupportedLanguage] = loadedManifest.languages

    /// Non-reference translation codes (every supported language except `defaultCode`).
    public static var translationCodes: [String] {
        supported.map(\.code).filter { $0 != defaultCode }
    }

    private static let loadedManifest: Manifest = {
        var bundles: [Bundle] = [.main]
        #if DEBUG
        bundles.append(.module)
        #endif
        for bundle in bundles {
            if let url = bundle.url(forResource: "languages", withExtension: "json"),
               let data = try? Data(contentsOf: url),
               let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
               !manifest.languages.isEmpty {
                return manifest
            }
        }
        return Manifest(default: "en", languages: fallbackLanguages)
    }()

    /// Compile-time fallback matching `Resources/languages.json` when running outside a bundle.
    private static let fallbackLanguages: [SupportedLanguage] = [
        SupportedLanguage(code: "en", nativeName: "English", dropdownExtraWidth: 0, rtl: false),
        SupportedLanguage(code: "es", nativeName: "Español", dropdownExtraWidth: 40, rtl: false),
        SupportedLanguage(code: "fr", nativeName: "Français", dropdownExtraWidth: 60, rtl: false),
        SupportedLanguage(code: "de", nativeName: "Deutsch", dropdownExtraWidth: 60, rtl: false),
        SupportedLanguage(code: "it", nativeName: "Italiano", dropdownExtraWidth: 45, rtl: false),
        SupportedLanguage(code: "pt-BR", nativeName: "Português (Brasil)", dropdownExtraWidth: 50, rtl: false),
        SupportedLanguage(code: "nl", nativeName: "Nederlands", dropdownExtraWidth: 45, rtl: false),
        SupportedLanguage(code: "pl", nativeName: "Polski", dropdownExtraWidth: 55, rtl: false),
        SupportedLanguage(code: "ru", nativeName: "Русский", dropdownExtraWidth: 60, rtl: false),
        SupportedLanguage(code: "uk", nativeName: "Українська", dropdownExtraWidth: 60, rtl: false),
        SupportedLanguage(code: "sv", nativeName: "Svenska", dropdownExtraWidth: 35, rtl: false),
        SupportedLanguage(code: "tr", nativeName: "Türkçe", dropdownExtraWidth: 40, rtl: false),
        SupportedLanguage(code: "ar", nativeName: "العربية", dropdownExtraWidth: 30, rtl: true),
        SupportedLanguage(code: "hi", nativeName: "हिन्दी", dropdownExtraWidth: 40, rtl: false),
        SupportedLanguage(code: "id", nativeName: "Bahasa Indonesia", dropdownExtraWidth: 40, rtl: false),
        SupportedLanguage(code: "vi", nativeName: "Tiếng Việt", dropdownExtraWidth: 45, rtl: false),
        SupportedLanguage(code: "ja", nativeName: "日本語", dropdownExtraWidth: 20, rtl: false),
        SupportedLanguage(code: "ko", nativeName: "한국어", dropdownExtraWidth: 10, rtl: false),
        SupportedLanguage(code: "zh-Hans", nativeName: "简体中文", dropdownExtraWidth: 0, rtl: false),
        SupportedLanguage(code: "zh-Hant", nativeName: "繁體中文", dropdownExtraWidth: 0, rtl: false),
    ]

    /// Finds the supported language entry matching a full code (`zh-Hans`, `pt-BR`) or its
    /// primary language prefix (`es-MX` → `es`, `pt` → `pt-BR`).
    public static func match(_ language: String?) -> SupportedLanguage? {
        guard let language, !language.isEmpty else { return nil }
        let normalized = language.replacingOccurrences(of: "_", with: "-")
        if let exact = supported.first(where: { $0.code.caseInsensitiveCompare(normalized) == .orderedSame }) {
            return exact
        }
        let prefix = String(normalized.split(separator: "-").first ?? Substring(normalized))
        return supported.first(where: {
            $0.code.split(separator: "-").first.map { String($0).caseInsensitiveCompare(prefix) == .orderedSame } ?? false
        })
    }

    /// Extra horizontal room for the menu bar dropdown so longer languages sit on one line.
    public static func dropdownExtraWidth(for language: String?) -> CGFloat {
        match(language)?.dropdownExtraWidth ?? 0
    }

    /// The language a bundle's strings come in: an `xx.lproj` bundle's own, otherwise the one
    /// the bundle picks from the user's languages.
    public static func code(of bundle: Bundle) -> String {
        let url = bundle.bundleURL
        if url.pathExtension == "lproj" { return url.deletingPathExtension().lastPathComponent }
        return bundle.preferredLocalizations.first ?? defaultCode
    }

    public static func locale(of bundle: Bundle) -> Locale { Locale(identifier: code(of: bundle)) }

    /// "a, b and c" in the bundle's language.
    public static func list(_ items: [String], in bundle: Bundle) -> String {
        let formatter = ListFormatter()
        formatter.locale = locale(of: bundle)
        return formatter.string(from: items) ?? items.joined(separator: ", ")
    }
}
