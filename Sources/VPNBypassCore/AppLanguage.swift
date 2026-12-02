// AppLanguage.swift
// The languages the app ships. The `xx.lproj` folders in Resources are the one list: the
// picker, the tests and scripts/check-localizations.py all read it from there, and macOS
// names each language itself, so adding one is a new folder plus its code in the two
// Info.plist CFBundleLocalizations lists (check-localizations.py fails when they drift).

import Foundation

/// The language the app's sentences come in, which can differ from the system region's (the
/// app may use an explicitly selected language, or fall back to English when the system language
/// is not among the supported translations): dates and lists inside a sentence follow the chosen
/// language, never the system locale.
public enum AppLanguage {
    /// The reference language, and the one the app falls back to.
    public static let defaultCode = "en"

    /// Every language the app ships, English first, the rest by their own names.
    public static let supported: [String] = codes(languageBundle.localizations)

    /// Every supported language except `defaultCode`.
    public static var translationCodes: [String] {
        supported.filter { $0 != defaultCode }
    }

    /// The bundle's localizations in picker order: English first, then by native name. Some
    /// SwiftPM versions lowercase the folder names in a package's resource bundle (pt-br,
    /// zh-hans), so each code is spelled the way the folders and Info.plist spell it.
    static func codes(_ localizations: [String]) -> [String] {
        let others = Set(localizations.filter { $0 != "Base" }.map(Locale.canonicalLanguageIdentifier(from:)))
            .subtracting([defaultCode])
        return [defaultCode] + others.sorted {
            nativeName($0).localizedStandardCompare(nativeName($1)) == .orderedAscending
        }
    }

    /// A language's name in that language ("Español", "简体中文"), as macOS spells it.
    public static func nativeName(_ code: String) -> String {
        let locale = Locale(identifier: code)
        guard let name = locale.localizedString(forIdentifier: code), let first = name.first else { return code }
        return String(first).capitalized(with: locale) + name.dropFirst()
    }

    /// The app bundle; a test or `swift run` has no lproj folders there, so it reads the
    /// package's resources instead.
    private static var languageBundle: Bundle {
        #if DEBUG
        if Bundle.main.localizations.count <= 1 { return .module }
        #endif
        return .main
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
