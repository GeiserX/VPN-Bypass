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
// set of proxies (remembered in config.json, so a new proxy asks again). A VPN client's own app
// proxy (a team in `FlowDecider.protectedTeams` that is not a transparent proxy vendor, such as
// GlobalProtect's split tunnel) never stops it: per-app routing is made to run beside VPN clients.
// DNS proxies and content filters never stop it either (Microsoft Defender, SentinelOne and
// Apple's own firewall install filters on many Macs); they are listed in the diagnostics only.
// The guard looks only when the session starts, not while it runs: a proxy that starts later is
// left to the safety net.
//
// The source is the same world-readable archive `VPNKillSwitch` reads,
// /Library/Preferences/com.apple.networkextension.plist: each NEConfiguration names its app
// (Application, ApplicationName) and holds a VPN (an NEVPN whose TunnelType 2 is an app proxy or a
// transparent proxy, 1 a packet tunnel), a DNSProxy or a ContentFilter, each with Enabled. The
// archive says enabled, not running, so a proxy counts as active only while a process of its
// provider runs: a system extension runs from
// /Library/SystemExtensions/<UUID>/<provider id>.systemextension/. It is read here with its own
// stand-ins, apart from the kill switch's, so an odd entry here can never hide a kill switch.
// Nothing needs the helper or an entitlement. Anything unreadable gives "none found", which is
// the old behaviour; the safety net (`PerAppSafetyNet`) still covers what this misses.

import Darwin
import Foundation
import VPNBypassPolicy

/// Another app's Network Extension configuration in the path of connections.
public struct CoexistingExtension: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// An app proxy or transparent proxy (an NEVPN with TunnelType 2).
        case appProxy
        case dnsProxy
        case contentFilter
    }

    public var kind: Kind
    /// The app's name as macOS shows it (ApplicationName), else its bundle id. Never the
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

    public init(kind: Kind, name: String, application: String? = nil, provider: String? = nil,
                team: String? = nil, enabled: Bool, running: Bool = false) {
        self.kind = kind
        self.name = name
        self.application = application
        self.provider = provider
        self.team = team
        self.enabled = enabled
        self.running = running
    }

    /// An app proxy of a VPN client per-app routing is made to run beside (a VPN vendor's team
    /// in `FlowDecider.protectedTeams`): the guard never stops per-app routing for it.
    var isVPNClient: Bool {
        guard kind == .appProxy, let team else { return false }
        return FlowDecider.protectedTeams.contains(team) && !FlowDecider.transparentProxyTeams.contains(team)
    }

    /// What Turn On Anyway remembers for it.
    var acceptanceKey: String { provider ?? application ?? name }

    /// One line for the diagnostics and `engine.status`: kind, name, provider, team, state.
    var diagnosticLine: String {
        var parts = [kind.rawValue, name]
        if let provider { parts.append(provider) }
        if let team { parts.append("team \(team)") }
        parts.append(enabled ? "enabled" : "disabled")
        if kind != .contentFilter { parts.append(running ? "running" : "not running") }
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
        extensions.filter { $0.kind == .appProxy && $0.enabled && $0.running && !$0.isVPNClient }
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
}

/// The archive's facts about one configuration, before the running check.
struct NEExtensionConfigurationInfo: Equatable {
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
    static let systemExtensionsFolder = "/Library/SystemExtensions/"

    // MARK: - Pure

    /// Every configuration in the archive, nil for data that is not a readable archive. An entry
    /// that fails to decode is left out.
    static func configurations(from data: Data) -> [NEExtensionConfigurationInfo]? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let top = plist["$top"] as? [String: Any] else { return nil }
        let ids = top.keys.filter { UUID(uuidString: $0) != nil }.sorted()
        guard var unarchiver = makeUnarchiver(data) else { return nil }
        var result: [NEExtensionConfigurationInfo] = []
        for id in ids {
            let config = unarchiver.decodeObject(of: CoexistenceConfigurationStub.self, forKey: id)
            if unarchiver.error != nil {
                // An error sticks to the unarchiver; start a fresh one for the next configuration.
                guard let fresh = makeUnarchiver(data) else { break }
                unarchiver = fresh
                continue
            }
            if let config { result.append(config.info) }
        }
        return result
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
                if components.contains(Substring(provider + ".systemextension")) || components.last == Substring(provider) {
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
            let name = [c.applicationName, c.application].compactMap { $0?.isEmpty == false ? $0 : nil }.first ?? "unknown"
            if c.tunnelType == 2 {
                if c.vpnProvider?.hasPrefix(ownApplicationPrefix) == true { continue }
                out.append(CoexistingExtension(kind: .appProxy, name: name, application: c.application,
                                               provider: c.vpnProvider, team: team(fromRequirement: c.vpnRequirement),
                                               enabled: c.vpnEnabled == true,
                                               running: c.vpnProvider.map(runningProviders.contains) ?? false))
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
        guard let report, !report.activeProxies.isEmpty else { return .clear }
        let keys = Set(report.activeProxies.map(\.acceptanceKey))
        return keys.isSubset(of: Set(accepted)) ? .allowed : .blocked
    }

    // MARK: - Live

    /// Reads the archive and the running processes. Nil when the archive cannot be read. Blocking
    /// but cheap (one file of a few hundred kB, one process listing); never on the main thread.
    static func read(path: String = VPNKillSwitchReader.configurationsPath) -> ProxyCoexistenceReport? {
        guard let data = FileManager.default.contents(atPath: path),
              let configurations = configurations(from: data) else { return nil }
        let candidates = Set(configurations.flatMap { [$0.vpnProvider, $0.dnsProxyProvider] }.compactMap { $0 })
        let running = candidates.isEmpty ? [] : runningProviders(paths: processPaths(), candidates: candidates)
        return report(configurations, runningProviders: running)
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
        ("NEDNSProxy", CoexistenceSectionStub.self),
        ("NEContentFilter", CoexistenceSectionStub.self),
        ("NETunnelProviderProtocol", CoexistenceProtocolStub.self),
        ("NEDNSProxyProviderProtocol", CoexistenceProtocolStub.self),
        ("NEVPNProtocol", CoexistenceProtocolStub.self),
    ]

    private static func makeUnarchiver(_ data: Data) -> NSKeyedUnarchiver? {
        guard let u = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        u.decodingFailurePolicy = .setErrorAndReturn
        u.requiresSecureCoding = true
        for entry in standIns { u.setClass(entry.cls, forClassName: entry.name) }
        return u
    }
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
        if let vpn = coder.decodeObject(of: CoexistenceSectionStub.self, forKey: "VPN") {
            info.tunnelType = vpn.tunnelType
            info.vpnEnabled = vpn.enabled
            info.vpnProvider = vpn.proto?.provider
            info.vpnRequirement = vpn.proto?.requirement
        }
        if let filter = coder.decodeObject(of: CoexistenceSectionStub.self, forKey: "ContentFilter") {
            info.contentFilterEnabled = filter.enabled ?? false
        }
        // Last: its class names are the least certain, and a decode error stops what follows.
        if let dns = coder.decodeObject(of: CoexistenceSectionStub.self, forKey: "DNSProxy") {
            info.dnsProxyEnabled = dns.enabled ?? false
            info.dnsProxyProvider = dns.proto?.provider
            info.dnsProxyRequirement = dns.proto?.requirement
        }
        self.info = info
    }

    func encode(with coder: NSCoder) {}
}

/// An NEVPN, NEDNSProxy or NEContentFilter: Enabled, TunnelType (NEVPN only) and the protocol.
/// The protocol is decoded only for an app proxy or a DNS proxy, so a VPN's IKEv2 or IPsec
/// protocol class never has to be known here.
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

@objc(VPNBypassCoexistenceProtocolStub)
final class CoexistenceProtocolStub: NSObject, NSSecureCoding {
    static var supportsSecureCoding: Bool { true }
    let provider: String?
    let requirement: String?

    init?(coder: NSCoder) {
        provider = (coder.decodeObject(of: NSString.self, forKey: "NEProviderBundleIdentifier")
            ?? coder.decodeObject(of: NSString.self, forKey: "ProviderBundleIdentifier")) as String?
        requirement = coder.decodeObject(of: NSString.self, forKey: "DesignatedRequirement") as String?
    }

    func encode(with coder: NSCoder) {}
}
