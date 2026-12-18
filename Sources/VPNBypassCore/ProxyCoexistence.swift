// ProxyCoexistence.swift
// Finds the other apps' Network Extensions that sit in the path of every connection: another
// transparent proxy (an app proxy), a DNS proxy, a content filter. Per-app routing is itself a
// transparent proxy that asks to see every outbound TCP connection, and the order between two
// transparent proxies is not under our control (design R2, L5). Issue #297: a user reported that
// with Proxifier running, turning per-app routing on stopped all traffic on macOS 27.2.1. AdGuard
// for Mac tracks a stall on the same build when two transparent proxies are chained (#1839, UDP
// flows); we think it is the same macOS fault for TCP, but we have not reproduced it.
//
// Design: docs/design/NETWORK-EXTENSION-DESIGN.md, 3.7 and R2. The guard: before per-app routing
// starts (the switch, and every start of its session), another vendor's app proxy that is enabled
// and whose provider process is running stops it, until the user chooses Turn On Anyway for that
// set of proxies (remembered only until the app quits). A VPN client's own app
// proxy is exempt only for a known provider and team pair (GlobalProtect's split tunnel).
// DNS proxies and content filters never stop it either (Microsoft Defender, SentinelOne and
// Apple's own firewall install filters on many Macs); they are listed in the diagnostics only.
// A heartbeat refreshes the display. Only startup enforces the guard.
//
// The source is the same world-readable archive `VPNKillSwitch` reads,
// /Library/Preferences/com.apple.networkextension.plist: each NEConfiguration names its app
// (Application, ApplicationName) and holds a VPN (an NEVPN whose TunnelType 2 is an app proxy or a
// transparent proxy, 1 a packet tunnel), a DNSProxy or a ContentFilter, each with Enabled. The
// archive says enabled, not running, so a proxy counts as active only while a process of its
// provider runs: a system extension runs from
// /Library/SystemExtensions/<UUID>/<provider id>.systemextension/. It is read here with its own
// stand-ins, apart from the kill switch's, so an odd entry here can never hide a kill switch.
// An unreadable store means an explicit warning. An undecodable enabled type 2 proxy with
// another provider needs its own approval, keyed by the configuration UUID and provider.

import Darwin
import Foundation

/// Another app's Network Extension configuration in the path of connections.
public struct CoexistingExtension: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// An app proxy or transparent proxy (an NEVPN with TunnelType 2).
        case appProxy
        case dnsProxy
        case contentFilter
    }

    public var kind: Kind
    /// The app's name as macOS shows it (ApplicationName), else a generic label. Never the
    /// configuration's own name, which a VPN app may set to a server's host name.
    public var name: String
    /// The bundle id of the app that installed it.
    public var application: String?
    /// The provider's bundle id (`NEProviderBundleIdentifier`): the extension that runs.
    public var provider: String?
    /// The provider's team, from its designated requirement.
    public var team: String?
    public var enabled: Bool
    /// A process of the provider runs now.
    public var running: Bool
    /// UUID key of the app proxy in the Network Extension archive.
    var configurationID: String?
    /// The entry could not be decoded. It is deliberately treated as an active unknown proxy.
    var undecodable = false

    public init(kind: Kind, name: String, application: String? = nil, provider: String? = nil,
                team: String? = nil, enabled: Bool, running: Bool = false, configurationID: String? = nil) {
        self.configurationID = configurationID
        self.kind = kind
        self.name = name
        self.application = application
        self.provider = provider
        self.team = team
        self.enabled = enabled
        self.running = running
    }

    /// Protected teams identify sockets to decline. Only this specific provider/team pair
    /// identifies a known VPN split tunnel (see VPNClientAttributionTests and FlowDecider).
    var isVPNClient: Bool {
        kind == .appProxy && provider == "com.paloaltonetworks.GlobalProtect.client.extension"
            && team == "PXPZ95SK77"
    }

    /// What Turn On Anyway remembers for it.
    var acceptanceKey: String? {
        guard let configurationID, let provider else { return nil }
        return (undecodable ? "unknown:" : "") + configurationID + ":" + provider
    }

    /// One line for the diagnostics and `engine.status`: product name and state only.
    var diagnosticLine: String {
        var parts = [kind.rawValue, [application, provider, team].contains(name) ? "Unknown network app" : name]
        parts.append(enabled ? "enabled" : "disabled")
        if undecodable {
            parts.append("could not be decoded")
        } else if kind != .contentFilter {
            parts.append(running ? "running" : "not running")
        }
        if isVPNClient { parts.append("VPN client, never holds per-app routing") }
        return parts.joined(separator: ", ")
    }
}

/// What was found, once.
public struct ProxyCoexistenceReport: Equatable, Sendable {
    public var extensions: [CoexistingExtension]

    public init(extensions: [CoexistingExtension]) {
        self.extensions = extensions
    }

    /// Other vendors' app proxies that are enabled and running, VPN clients' left out: these
    /// stop per-app routing.
    public var activeProxies: [CoexistingExtension] {
        extensions.filter { $0.kind == .appProxy && $0.enabled && ($0.running || $0.undecodable) && !$0.isVPNClient }
    }

    /// The active proxies' names, for the UI line ("Proxifier, AdGuard").
    public var activeNames: String {
        Array(Set(activeProxies.map(\.name))).sorted().joined(separator: ", ")
    }
}

/// The guard's verdict on a report.
public enum CoexistenceGuard: String, Equatable, Sendable {
    /// No other transparent proxy is active.
    case clear
    /// Another one is active and the user has not chosen Turn On Anyway for it.
    case blocked
    /// Every active one was allowed with Turn On Anyway.
    case allowed
    /// Another proxy appeared while the session was running. Only a new start is blocked.
    case unapproved
    /// The Network Extension store could not be read. Routing may proceed, but the result is
    /// explicitly visible so users know coexistence could not be checked.
    case unreadable
}

enum ProxyCoexistenceReadResult: Equatable, Sendable {
    case complete(ProxyCoexistenceReport)
    case partial(ProxyCoexistenceReport)
    case unreadable

    var report: ProxyCoexistenceReport? {
        switch self {
        case .complete(let report), .partial(let report): return report
        case .unreadable: return nil
        }
    }

    var isUnreadable: Bool {
        if case .unreadable = self { return true }
        return false
    }
}

/// The archive's facts about one configuration, before the running check.
struct NEExtensionConfigurationInfo: Equatable {
    var configurationID: String?
    var application: String?
    var applicationName: String?
    /// The NEVPN's TunnelType, nil without a VPN.
    var tunnelType: Int?
    var vpnEnabled: Bool?
    var vpnProvider: String?
    var vpnRequirement: String?
    var dnsProxyEnabled: Bool?
    var dnsProxyProvider: String?
    var dnsProxyRequirement: String?
    var contentFilterEnabled: Bool?
}

enum ProxyCoexistence {
    /// Our own app's configurations (and the NE spike's) are never "another app".
    static let ownApplicationPrefix = "com.geiserx.vpn-bypass"

    // MARK: - Pure

    static func configurationRead(from data: Data) -> (
        configurations: [NEExtensionConfigurationInfo], unknownEntries: [(id: String, provider: String)]
    )? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let top = plist["$top"] as? [String: Any] else { return nil }
        let ids = top.keys.filter { UUID(uuidString: $0) != nil }.sorted()
        guard var unarchiver = makeUnarchiver(data) else { return nil }
        var result: [NEExtensionConfigurationInfo] = []
        var unknown = [(id: String, provider: String)]()
        var diagnostics = makeDiagnosticsReader(data)
        let classes = (plist["$objects"] as? [Any] ?? []).compactMap { ($0 as? [String: Any])?["$classname"] as? String }
        for id in ids {
            let config = unarchiver.decodeObject(of: CoexistenceConfigurationStub.self, forKey: id)
            if unarchiver.error != nil || config == nil {
                // Read only the fields that identify another enabled app proxy. A decode
                // error sticks, so the following entry needs a fresh reader.
                if let provider = unknownProxyProvider(data, key: id, classes: classes) {
                    unknown.append((id, provider))
                }
                guard let fresh = makeUnarchiver(data) else { return nil }
                unarchiver = fresh
                continue
            }
            guard var info = config?.info else { continue }
            info.configurationID = id
            // A diagnostic-only protocol with an unexpected class must never discard the VPN.
            let extra = diagnostics?.decodeObject(of: CoexistenceDiagnosticsStub.self, forKey: id)
            if diagnostics?.error != nil {
                diagnostics = makeDiagnosticsReader(data)
            } else {
                info.contentFilterEnabled = extra?.filter
                info.dnsProxyEnabled = extra?.dns?.enabled
                info.dnsProxyProvider = extra?.dns?.proto?.provider
                info.dnsProxyRequirement = extra?.dns?.proto?.requirement
            }
            result.append(info)
        }
        return (result, unknown)
    }

    /// Every configuration in the archive, nil for data that is not a readable archive.
    static func configurations(from data: Data) -> [NEExtensionConfigurationInfo]? {
        configurationRead(from: data)?.configurations
    }

    /// The team in a designated requirement: `certificate leaf[subject.OU] = TEAM` or `= "TEAM"`.
    static func team(fromRequirement requirement: String?) -> String? {
        guard let requirement,
              let regex = try? NSRegularExpression(pattern: #"certificate leaf\[subject\.OU\]\s*=\s*"?([A-Z0-9]{10})"?"#),
              let match = regex.firstMatch(in: requirement, range: NSRange(requirement.startIndex..., in: requirement)),
              let range = Range(match.range(at: 1), in: requirement) else { return nil }
        return String(requirement[range])
    }

    /// The providers in `candidates` that have a process among `paths` (executable paths): a
    /// system extension runs from `<provider id>.systemextension`, and an executable named after
    /// its bundle id counts too.
    static func runningProviders(paths: [String], candidates: Set<String>) -> Set<String> {
        var found = Set<String>()
        for path in paths {
            let components = path.split(separator: "/")
            for provider in candidates where !found.contains(provider) {
                if components.contains(Substring(provider + ".systemextension")) ||
                    components.contains(Substring(provider + ".appex")) || components.last == Substring(provider) {
                    found.insert(provider)
                }
            }
        }
        return found
    }

    /// Other apps' app proxies, DNS proxies and content filters, with `running` filled from
    /// `runningProviders`. Ours are left out.
    static func report(_ configurations: [NEExtensionConfigurationInfo], runningProviders: Set<String>) -> ProxyCoexistenceReport {
        var out: [CoexistingExtension] = []
        for c in configurations {
            if c.application?.hasPrefix(ownApplicationPrefix) == true { continue }
            let name = c.applicationName.flatMap { $0.isEmpty ? nil : $0 } ?? "Unknown network app"
            if c.tunnelType == 2 {
                if c.vpnProvider?.hasPrefix(ownApplicationPrefix) == true { continue }
                out.append(CoexistingExtension(kind: .appProxy, name: name, application: c.application,
                                               provider: c.vpnProvider, team: team(fromRequirement: c.vpnRequirement),
                                               enabled: c.vpnEnabled == true,
                                               running: c.vpnProvider.map(runningProviders.contains) ?? false,
                                               configurationID: c.configurationID))
            }
            if let enabled = c.dnsProxyEnabled {
                out.append(CoexistingExtension(kind: .dnsProxy, name: name, application: c.application,
                                               provider: c.dnsProxyProvider, team: team(fromRequirement: c.dnsProxyRequirement),
                                               enabled: enabled,
                                               running: c.dnsProxyProvider.map(runningProviders.contains) ?? false))
            }
            if let enabled = c.contentFilterEnabled {
                out.append(CoexistingExtension(kind: .contentFilter, name: name, application: c.application,
                                               enabled: enabled))
            }
        }
        return ProxyCoexistenceReport(extensions: out)
    }

    /// The guard's verdict: `accepted` holds the acceptance keys the user allowed with Turn On
    /// Anyway. Allowing one set does not allow another proxy that appears later.
    static func verdict(_ report: ProxyCoexistenceReport?, accepted: [String]) -> CoexistenceGuard {
        guard let active = report?.activeProxies, !active.isEmpty else { return .clear }
        let approved = Set(accepted)
        for proxy in active {
            guard let key = proxy.acceptanceKey, approved.contains(key) else { return .blocked }
        }
        return .allowed
    }

    // MARK: - Live

    /// Reads the archive and the running processes. Blocking
    /// but cheap (one file of a few hundred kB, one process listing); never on the main thread.
    static func readResult(path: String) -> ProxyCoexistenceReadResult {
        guard let data = FileManager.default.contents(atPath: path),
              let read = configurationRead(from: data) else { return .unreadable }
        let configurations = read.configurations
        let candidates = Set(configurations.flatMap { [$0.vpnProvider, $0.dnsProxyProvider] }.compactMap { $0 })
        let running = candidates.isEmpty ? [] : runningProviders(paths: processPaths(), candidates: candidates)
        var result = report(configurations, runningProviders: running)
        for (id, provider) in read.unknownEntries {
            var entry = CoexistingExtension(kind: .appProxy, name: "Unknown network app", provider: provider,
                                            enabled: true, configurationID: id)
            entry.undecodable = true
            result.extensions.append(entry)
        }
        return read.unknownEntries.isEmpty ? .complete(result) : .partial(result)
    }

    /// The executable paths of every process this user can see (`proc_pidpath` answers for
    /// root's processes too).
    static func processPaths() -> [String] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard filled > 0 else { return [] }
        var paths: [String] = []
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        for pid in pids.prefix(Int(filled)) where pid > 0 {
            if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 { paths.append(String(cString: buffer)) }
        }
        return paths
    }

    // MARK: - Archive stand-ins

    /// The class names the guard decodes, and the stand-in for each. The DNS proxy's names are
    /// Apple's class names (NEDNSProxyManager stores an NEDNSProxy); no Mac at hand had one, so
    /// an archive that names it otherwise only loses that entry.
    static let standIns: [(name: String, cls: AnyClass)] = [
        ("NEConfiguration", CoexistenceConfigurationStub.self),
        ("NEVPN", CoexistenceSectionStub.self),
        ("NEVPNApp", CoexistenceSectionStub.self),
        ("NEDNSProxy", CoexistenceSectionStub.self),
        ("NEContentFilter", CoexistenceEnabledStub.self),
        ("NETunnelProviderProtocol", CoexistenceProtocolStub.self),
        ("NEDNSProxyProviderProtocol", CoexistenceProtocolStub.self),
        ("NEVPNProtocol", CoexistenceProtocolStub.self),
        ("NEVPNProtocolIKEv2", CoexistenceProtocolStub.self),
        ("NEVPNProtocolIPSec", CoexistenceProtocolStub.self),
        ("NEVPNProtocolL2TP", CoexistenceProtocolStub.self),
        ("NEVPNProtocolPPTP", CoexistenceProtocolStub.self),
    ]

    private static func makeUnarchiver(_ data: Data) -> NSKeyedUnarchiver? {
        guard let u = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        u.decodingFailurePolicy = .setErrorAndReturn
        u.requiresSecureCoding = true
        for entry in standIns { u.setClass(entry.cls, forClassName: entry.name) }
        return u
    }

    private static func makeDiagnosticsReader(_ data: Data) -> NSKeyedUnarchiver? {
        let u = makeUnarchiver(data)
        u?.setClass(CoexistenceDiagnosticsStub.self, forClassName: "NEConfiguration")
        return u
    }

    private static func unknownProxyProvider(_ data: Data, key: String, classes: [String]) -> String? {
        guard let u = makeUnarchiver(data) else { return nil }
        // The root, section or protocol class may be unfamiliar. Map all three to
        // the same minimal reader and use the same identity exclusions as report().
        for name in classes { u.setClass(CoexistenceFlagsStub.self, forClassName: name) }
        guard let config = u.decodeObject(of: CoexistenceFlagsStub.self, forKey: key),
              config.application?.hasPrefix(ownApplicationPrefix) != true,
              let section = config.section, section.enabled, section.tunnelType == 2,
              let provider = section.provider, !provider.isEmpty, !provider.hasPrefix(ownApplicationPrefix) else { return nil }
        return provider
    }
}

@objc(VPNBypassCoexistenceEnabledStub)
final class CoexistenceEnabledStub: NSObject, NSSecureCoding {
    static var supportsSecureCoding: Bool { true }
    let enabled: Bool
    init?(coder: NSCoder) { enabled = optionalBool(coder, "Enabled") == true }
    func encode(with coder: NSCoder) {}
}

@objc(VPNBypassCoexistenceFlagsStub)
final class CoexistenceFlagsStub: NSObject, NSSecureCoding {
    static var supportsSecureCoding: Bool { true }
    let application: String?
    let section: CoexistenceFlagsStub?
    let enabled: Bool
    let tunnelType: Int?
    let provider: String?

    init?(coder: NSCoder) {
        application = coder.decodeObject(of: NSString.self, forKey: "Application") as String?
        section = coder.decodeObject(of: CoexistenceFlagsStub.self, forKey: "AppVPN")
            ?? coder.decodeObject(of: CoexistenceFlagsStub.self, forKey: "VPN")
        enabled = optionalBool(coder, "Enabled") == true
        tunnelType = coder.containsValue(forKey: "TunnelType") ? coder.decodeInteger(forKey: "TunnelType") : nil
        if let proto = coder.decodeObject(of: CoexistenceFlagsStub.self, forKey: "Protocol") {
            provider = proto.provider
        } else {
            provider = providerIdentifier(coder)
        }
    }
    func encode(with coder: NSCoder) {}
}

@objc(VPNBypassCoexistenceDiagnosticsStub)
final class CoexistenceDiagnosticsStub: NSObject, NSSecureCoding {
    static var supportsSecureCoding: Bool { true }
    let dns: CoexistenceSectionStub?
    let filter: Bool?
    init?(coder: NSCoder) {
        filter = coder.decodeObject(of: CoexistenceEnabledStub.self, forKey: "ContentFilter")?.enabled
        dns = coder.decodeObject(of: CoexistenceSectionStub.self, forKey: "DNSProxy")
    }
    func encode(with coder: NSCoder) {}
}

/// Reads the optional Bool or Int under `key`: nil when it is absent (stored inline, so
/// `decodeObject` cannot see it).
private func optionalBool(_ coder: NSCoder, _ key: String) -> Bool? {
    coder.containsValue(forKey: key) ? coder.decodeBool(forKey: key) : nil
}

@objc(VPNBypassCoexistenceConfigurationStub)
final class CoexistenceConfigurationStub: NSObject, NSSecureCoding {
    static var supportsSecureCoding: Bool { true }
    let info: NEExtensionConfigurationInfo

    init?(coder: NSCoder) {
        var info = NEExtensionConfigurationInfo()
        info.application = coder.decodeObject(of: NSString.self, forKey: "Application") as String?
        info.applicationName = coder.decodeObject(of: NSString.self, forKey: "ApplicationName") as String?
        let app = coder.decodeObject(of: CoexistenceSectionStub.self, forKey: "AppVPN")
        if let vpn = app ?? coder.decodeObject(of: CoexistenceSectionStub.self, forKey: "VPN") {
            info.tunnelType = vpn.tunnelType
            info.vpnEnabled = vpn.enabled
            info.vpnProvider = vpn.proto?.provider
            info.vpnRequirement = vpn.proto?.requirement
        }
        self.info = info
    }

    func encode(with coder: NSCoder) {}
}

/// An NEVPN, NEVPNApp or NEDNSProxy: Enabled, TunnelType (NEVPN only) and the protocol.
/// A DNS proxy has no tunnel type. Built-in VPNs may also omit it, but only an
/// explicit type 2 on a VPN or AppVPN is evidence of an app proxy.
@objc(VPNBypassCoexistenceSectionStub)
final class CoexistenceSectionStub: NSObject, NSSecureCoding {
    static var supportsSecureCoding: Bool { true }
    let enabled: Bool?
    let tunnelType: Int?
    let proto: CoexistenceProtocolStub?

    init?(coder: NSCoder) {
        enabled = optionalBool(coder, "Enabled")
        tunnelType = coder.containsValue(forKey: "TunnelType") ? coder.decodeInteger(forKey: "TunnelType") : nil
        // An NEVPN with another TunnelType is a packet tunnel or a plain VPN: its protocol is not read.
        if tunnelType == nil || tunnelType == 2 {
            proto = coder.decodeObject(of: CoexistenceProtocolStub.self, forKey: "Protocol")
        } else {
            proto = nil
        }
    }

    func encode(with coder: NSCoder) {}
}

private func providerIdentifier(_ coder: NSCoder) -> String? {
    (coder.decodeObject(of: NSString.self, forKey: "NEProviderBundleIdentifier")
        ?? coder.decodeObject(of: NSString.self, forKey: "ProviderBundleIdentifier")) as String?
}

@objc(VPNBypassCoexistenceProtocolStub)
final class CoexistenceProtocolStub: NSObject, NSSecureCoding {
    static var supportsSecureCoding: Bool { true }
    let provider: String?
    let requirement: String?

    init?(coder: NSCoder) {
        provider = providerIdentifier(coder)
        requirement = coder.decodeObject(of: NSString.self, forKey: "DesignatedRequirement") as String?
    }

    func encode(with coder: NSCoder) {}
}
