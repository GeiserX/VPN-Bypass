// AboutPage.swift
// The About page (section 3.5 of docs/design/APP-REWORK-PROPOSALS.md), which replaces Info: the
// wordmark, one line with the version, licence and author, three buttons (Website, GitHub,
// Report a problem…), one "Support the project" row whose popup holds the two ways to give,
// one "Useful tools" row with AdGuard VPN and Raycast, and under them a small muted line that
// says some of those are affiliate links.
//
// "Report a problem…" copies a diagnostics bundle and opens a new issue on GitHub. The bundle
// carries versions, the VPN type, the mode, counts and recent warnings. User-entered domains,
// addresses, services, rules, routes, URLs, e-mail addresses and user folders are replaced before
// they leave the app. Other network apps' product names are retained so coexistence failures can
// be diagnosed.

import AppKit
import SwiftUI

// MARK: - Model

enum AboutPage {
    static let websiteURL = URL(string: "https://geiserx.github.io/VPN-Bypass/")!
    static let repositoryURL = URL(string: "https://github.com/GeiserX/VPN-Bypass")!

    /// One entry in a popup menu: a product name, the same in every language, and where it goes.
    struct MenuLink: Equatable {
        let name: String
        let url: URL
    }

    /// The two ways to give, in the order the Support popup lists them.
    static let supportOptions: [MenuLink] = [
        MenuLink(name: "GitHub Sponsors", url: URL(string: "https://github.com/sponsors/GeiserX")!),
        MenuLink(name: "Buy Me a Coffee", url: URL(string: "https://buymeacoffee.com/geiser")!),
    ]

    /// Tools that pair well with VPN Bypass, in the order the Useful tools popup lists them.
    /// They are affiliate links, so they sit in their own row, never among the ways to give.
    static let usefulTools: [MenuLink] = [
        MenuLink(name: "AdGuard VPN", url: URL(string: "https://adguard-vpn.com?aid=138805")!),
        MenuLink(name: "Raycast", url: URL(string: "https://raycast.com/?via=sergio-fernandez")!),
    ]

    /// The last entry of the Useful tools popup: every tool and discount across GeiserX projects.
    static let referralsURL = URL(string: "https://geiserx.github.io/referrals/")!

    /// "Version 6.0.0 · GPL-3.0 · by GeiserX". The version is the bundle's, never typed in.
    static func versionLine(_ version: String, in bundle: Bundle = .main) -> String {
        String(localized: "Version \(version) · GPL-3.0 · by GeiserX", bundle: bundle)
    }

    static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }
}

/// The text "Report a problem…" copies, and the issue it opens. Pure, so the redaction is tested.
enum Diagnostics {
    struct Input {
        var appVersion: String
        var helperVersion: String?
        var helperState: String
        var macOS: String
        var architecture: String
        var vpnConnected: Bool
        var vpnType: String?
        var mode: RouteManager.RoutingMode
        var servicesOn: Int
        var domainsOn: Int
        var domainsTotal: Int
        var vpnOnlyEntries: Int
        var rules: Int
        var routes: Int
        var routedAddresses: Int
        var lastFailed: Int?
        var autoApply: Bool
        var hostsFile: Bool
        var pathCheck: Bool
        var refreshEvery: TimeInterval?
        var globalProxy: Bool
        var lookups: Bool
        /// Per-app routing as `vpnb engine.status` reports it: state, counters, guard, safety net.
        /// Includes other proxies by product name only.
        var perApp: FlowEngineStatus? = nil
        /// The other apps' network extensions in the Network Extension store (issue #297); nil when
        /// the store could not be read. Product names are retained so the report shows which proxy
        /// or filter runs beside per-app routing. Bundle, provider and team identifiers are omitted.
        var otherExtensions: [CoexistingExtension]? = nil
        /// The newest warnings and errors, oldest first.
        var recent: [RouteManager.LogEntry]
        /// Every name the user typed or picked: domains, services, rule patterns, route names,
        /// the proxy server. Each is taken out of the log lines, whatever its shape.
        var names: [String]
    }

    /// How many warnings and errors the bundle carries.
    static let recentLimit = 10

    static func bundle(_ i: Input) -> String {
        func onOff(_ on: Bool) -> String { on ? "on" : "off" }
        var lines = [
            "VPN Bypass diagnostics (user-entered domains, addresses, services and routes are replaced; other network apps' product names are listed)",
            "App: \(i.appVersion)",
            // A failed state carries the install error, which may name a folder or a host.
            "Helper: \(i.helperVersion ?? "unknown"), \(redact(i.helperState, names: i.names))",
            "macOS: \(i.macOS), \(i.architecture)",
            "VPN: \(i.vpnConnected ? "connected" : "not connected")\(i.vpnType.map { ", \($0)" } ?? "")",
            "Mode: \(i.mode.rawValue)",
            "Lists: \(i.servicesOn) services on, \(i.domainsOn) of \(i.domainsTotal) domains on, \(i.vpnOnlyEntries) VPN Only entries, \(i.rules) rules, \(i.routes) routes",
            "Routed: \(i.routedAddresses) addresses\(i.lastFailed.map { ", \($0) failed at the last apply" } ?? "")",
            "Settings: apply on connect \(onOff(i.autoApply)), /etc/hosts \(onOff(i.hostsFile)), path check \(onOff(i.pathCheck)), look up again \(i.refreshEvery.map { "every \(Int($0)) s" } ?? "never"), SOCKS5 proxy \(onOff(i.globalProxy)), lookups \(onOff(i.lookups))",
        ]
        lines += perAppLines(i)
        lines.append("Recent warnings and errors:")
        let recent = i.recent.suffix(recentLimit)
        if recent.isEmpty {
            lines.append("(none)")
        } else {
            let time = DateFormatter()
            time.locale = Locale(identifier: "en_US_POSIX")
            time.timeZone = TimeZone(identifier: "UTC")
            time.dateFormat = "yyyy-MM-dd HH:mm:ss'Z'"
            for entry in recent {
                lines.append("- \(time.string(from: entry.timestamp)) [\(entry.level.rawValue)] \(redact(entry.message, names: i.names))")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Per-app routing's state and counters, and the network extensions beside it. Product names
    /// are useful for diagnosing a proxy conflict. Provider, bundle and team identifiers are not
    /// included.
    static func perAppLines(_ i: Input) -> [String] {
        var lines: [String] = []
        if let s = i.perApp {
            var parts = ["\(s.state)\(s.reason.map { " (\($0))" } ?? "")", "switch \(s.enabled ? "on" : "off")"]
            if let g = s.policyGeneration { parts.append("policy \(g)") }
            if let v = s.extensionVersion { parts.append("extension \(v)\(s.updateWaiting == true ? " (update waiting)" : "")") }
            parts.append("claimed \((s.rules ?? []).reduce(0) { $0 + $1.claimed })")
            let bound = (s.rules ?? []).reduce(0) { $0 + $1.bound }
            if bound > 0 { parts.append("bound \(bound)") }
            let declined = (s.declined ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
            parts.append("declined \(declined.isEmpty ? "none" : declined.joined(separator: ", "))")
            parts.append("lease expiries \(s.leaseExpiries ?? 0)")
            if let net = s.safetyNet { parts.append("safety net \(net)") }
            if let guardState = s.coexistence {
                parts.append(guardState == "unreadable" ? "couldn't check other proxies" : "guard \(guardState)")
            }
            if let retry = s.retry { parts.append("retry \(retry)") }
            if let removal = s.removal { parts.append("removal \(removal)") }
            lines.append("Per-app routing: " + parts.joined(separator: "; "))
        }
        lines.append("Other network extensions:")
        switch i.otherExtensions {
        case nil: lines.append("(couldn't check other proxies)")
        case let found? where found.isEmpty: lines.append("(none)")
        case let found?: lines += found.map { "- \($0.diagnosticLine)" }
        }
        return lines
    }

    private static let patterns: [(NSRegularExpression, String)] = [
        (#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, "<email>"),
        (#"[A-Za-z][A-Za-z0-9+.-]*://\S+"#, "<url>"),
        (#"/Users/[^/\s]+"#, "/Users/<user>"),
        (#"\b(?:\d{1,3}\.){3}\d{1,3}(?:/\d{1,2})?(?::\d+)?\b"#, "<address>"),
        (#"(?<![\w:])(?:[0-9A-Fa-f]{0,4}:){2,7}[0-9A-Fa-f]{0,4}(?:/\d{1,3})?(?![\w:])"#, "<address>"),
        (#"(?:\*\.)?\b(?:[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,}\b"#, "<name>"),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    /// The line with every name taken out: the user's own names first (a service called
    /// "Work Tools" has no dot to find), then anything shaped like an e-mail, a URL, a user
    /// folder, an IPv4 or IPv6 address or range, or a host name.
    static func redact(_ line: String, names: [String]) -> String {
        var out = line
        // Longest first, so "mail.example.com" goes before "example.com" leaves "mail." behind.
        // Whole names only, so a route called "a" goes and the "a" inside "failed" stays.
        for name in Set(names.map({ $0.trimmingCharacters(in: .whitespaces) })).filter({ !$0.isEmpty })
            .sorted(by: { $0.count > $1.count }) {
            let pattern = "(?<![A-Za-z0-9])" + NSRegularExpression.escapedPattern(for: name) + "(?![A-Za-z0-9])"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            out = regex.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out),
                                                 withTemplate: "<name>")
        }
        for (regex, replacement) in patterns {
            out = regex.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out),
                                                 withTemplate: replacement)
        }
        return out
    }

    /// The new-issue page on the bug form, with the version filled in and the bundle in the Logs
    /// field when the link stays short enough for a browser; the clipboard holds it either way.
    static func issueURL(version: String, bundle: String, maxLength: Int = 7000) -> URL {
        func url(includingLogs: Bool) -> URL {
            var components = URLComponents(url: AboutPage.repositoryURL.appendingPathComponent("issues/new"),
                                           resolvingAgainstBaseURL: false)!
            var items = [URLQueryItem(name: "template", value: "bug_report.yml"),
                         URLQueryItem(name: "version", value: version)]
            if includingLogs { items.append(URLQueryItem(name: "logs", value: bundle)) }
            components.queryItems = items
            // URLComponents leaves "+" alone, and the form would read it as a space.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            return components.url!
        }
        let full = url(includingLogs: true)
        return full.absoluteString.count <= maxLength ? full : url(includingLogs: false)
    }

    /// The live state, read on the main actor when the button is pressed.
    /// Every name a config holds: domains, services, rule patterns, route names, proxy hosts.
    static func names(in config: RouteManager.Config) -> Set<String> {
        var names = config.domains.map(\.domain) + config.inverseDomains.map(\.domain)
        names += config.services.flatMap { [$0.name] + $0.domains + $0.ipRanges }
        // The built-in Direct and VPN routes' names are words every log line may use; they name nothing.
        names += config.rules.map(\.pattern)
            + config.routes.filter { $0.egress != .direct && $0.name.lowercased() != "vpn" }.map(\.name)
        names += config.routes.compactMap(\.proxyHost)
        names += [config.proxyConfig.server, config.proxyConfig.username].filter { !$0.isEmpty }
        return Set(names)
    }

    /// `otherExtensions` is `ProxyCoexistence.readResult`, read by the caller off the main actor.
    @MainActor
    static func current(_ rm: RouteManager, otherExtensions: [CoexistingExtension]? = nil) -> Input {
        let config = rm.config
        // Names removed since launch too: a warning about a deleted service still names it.
        let names = Array(names(in: config).union(rm.namesSeenThisSession))
        let recent = rm.recentLogs
            .filter { $0.level == .warning || $0.level == .error }
            .sorted { $0.timestamp < $1.timestamp }
        var arch = "unknown"
        #if arch(arm64)
        arch = "arm64"
        #elseif arch(x86_64)
        arch = "x86_64"
        #endif
        return Input(
            appVersion: AboutPage.appVersion,
            helperVersion: HelperManager.shared.helperVersion,
            helperState: String(describing: HelperManager.shared.helperState),
            macOS: ProcessInfo.processInfo.operatingSystemVersionString,
            architecture: arch,
            vpnConnected: rm.isVPNConnected,
            vpnType: rm.vpnType?.rawValue,
            mode: config.routingMode,
            servicesOn: config.services.filter(\.enabled).count,
            domainsOn: config.domains.filter(\.enabled).count,
            domainsTotal: config.domains.count,
            vpnOnlyEntries: config.inverseDomains.count,
            rules: config.rules.count,
            routes: config.routes.count,
            routedAddresses: rm.activeRoutes.count,
            lastFailed: rm.lastRouteChange?.failedCount,
            autoApply: config.autoApplyOnVPN,
            hostsFile: config.manageHostsFile,
            pathCheck: config.verifyRoutesAfterApply,
            refreshEvery: config.autoDNSRefresh ? config.dnsRefreshInterval : nil,
            globalProxy: config.proxyConfig.enabled,
            lookups: config.dnsLookupsEnabled,
            perApp: FlowEngineManager.shared.status(),
            otherExtensions: otherExtensions,
            recent: recent,
            names: names
        )
    }
}

// MARK: - View

struct AboutTab: View {
    @State private var reportCopied = false

    var body: some View {
        VStack(spacing: Theme.Space.l) {
            VStack(spacing: Theme.Space.s) {
                BrandedAppName(fontSize: 28)
                Text(AboutPage.versionLine(AboutPage.appVersion))
                    .font(Theme.Font.body)
                    .foregroundColor(Theme.textSecondary)
                    .textSelection(.enabled)
            }
            .padding(.top, Theme.Space.l)

            HStack(spacing: Theme.Space.s) {
                Button(String(localized: "Website")) { NSWorkspace.shared.open(AboutPage.websiteURL) }
                Button(String(localized: "GitHub")) { NSWorkspace.shared.open(AboutPage.repositoryURL) }
                Button(String(localized: "Report a problem…")) { reportProblem() }
                    .help(String(localized: "Copies diagnostics with other network apps' product names and opens a new issue"))
            }

            if reportCopied {
                Text("Diagnostics copied, including other network apps' product names. If the issue's Logs field is empty, paste them there.")
                    .font(Theme.Font.detail)
                    .foregroundColor(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            GroupSection {
                GeneralRow(String(localized: "Support the project"), detail: String(localized: "Two ways to give, in one menu")) {
                    Menu {
                        ForEach(AboutPage.supportOptions, id: \.name) { option in
                            Button(option.name) { NSWorkspace.shared.open(option.url) }
                        }
                    } label: {
                        Text("Choose…")
                    }
                    .menuStyle(.button)
                    .fixedSize()
                    .accessibilityLabel(String(localized: "Support the project"))
                }
                GeneralRow(String(localized: "Useful tools"),
                           detail: String(localized: "AdGuard VPN, and a discount on Raycast Pro")) {
                    Menu {
                        ForEach(AboutPage.usefulTools, id: \.name) { tool in
                            Button(tool.name) { NSWorkspace.shared.open(tool.url) }
                        }
                        Divider()
                        Button(String(localized: "More tools and discounts")) { NSWorkspace.shared.open(AboutPage.referralsURL) }
                    } label: {
                        Text("Choose…")
                    }
                    .menuStyle(.button)
                    .fixedSize()
                    .accessibilityLabel(String(localized: "Useful tools"))
                }
            }
            .frame(maxWidth: 460)

            Text("Some tools above are affiliate links: the author may earn a small commission at no extra cost to you.")
                .font(Theme.Font.detail)
                .foregroundColor(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 460)
        }
        .frame(maxWidth: .infinity)
    }

    private func reportProblem() {
        Task { @MainActor in
            // The store and every process path are read off the main actor (`ProxyCoexistence.readResult`).
            let others = await Task.detached {
                ProxyCoexistence.readResult(path: VPNKillSwitchReader.configurationsPath).report?.extensions
            }.value
            let text = Diagnostics.bundle(Diagnostics.current(RouteManager.shared, otherExtensions: others))
            NSPasteboard.general.clearContents()
            reportCopied = NSPasteboard.general.setString(text, forType: .string)
            NSWorkspace.shared.open(Diagnostics.issueURL(version: AboutPage.appVersion, bundle: text))
        }
    }
}
