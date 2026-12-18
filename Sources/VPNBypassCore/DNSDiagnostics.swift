// DNSDiagnostics.swift
// The Diagnostics lines about DNS and the network: which DNS servers the physical interface
// uses, how wildcards are served, /etc/hosts pins, the IPv6 default route. Counts only, no
// addresses or names. Design: docs/design/PER-APP-ROUTES-METHOD.md, section G.4.
//
import Foundation
import Darwin

/// How the wildcards are served, for the Diagnostics line.
struct WildcardDNSFacts: Equatable {
    var configured: Int
    var served: Int
    /// Suffix -> why it is not served.
    var skipped: [String: String]
    /// A wildcard asks a DNS server on this Mac (`WildcardSpec` "local").
    var usesLocalServer: Bool
}

enum DNSDiagnostics {
    static func lines(config: Config, resolvers: [ScutilDNS.Resolver], physicalInterface: String?,
                      wildcards: WildcardDNSFacts, ipv6DefaultInterface: String?) -> [String] {
        let physical = physicalInterface ?? "none"
        let scoped = resolvers.filter { $0.scoped && $0.interface == physical && $0.domain == nil && !$0.isWildcardForwarder }
        let plain = scoped.flatMap(\.nameservers).filter(WildcardPlanner.isUsableUpstream)
        // As the planner chooses: a loopback server counts only when no plain one is there.
        let local = plain.isEmpty && scoped.flatMap(\.nameservers).contains(where: WildcardPlanner.isUsableLocalUpstream)
        let dnsDescription: String
        if local { dnsDescription = "on this Mac (loopback, scoped)" }
        else if plain.isEmpty { dnsDescription = "none" }
        else { dnsDescription = "\(plain.count) plain IPv4 server(s)" }
        let fallbackPlain = config.fallbackDNS.filter(WildcardPlanner.isUsableUpstream).count
        let fallbackSpecial = max(0, config.fallbackDNS.count - fallbackPlain)
        let wildcardSkipped = wildcards.skipped.values.reduce(into: [:]) { counts, reason in counts[reason, default: 0] += 1 }
        let skippedText = wildcardSkipped.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
        return [
            "Network: physical \(physical); DNS on \(physical): \(dnsDescription); fallback DNS: \(fallbackPlain) plain IPv4, \(fallbackSpecial) DoH/DoT entries",
            "IPv6 default route: \(ipv6DefaultInterface ?? "none")",
            "Wildcards: \(wildcards.configured) configured, \(wildcards.served) served\(wildcards.usesLocalServer ? " (local DNS server)" : ""), \(wildcards.skipped.count) skipped {\(skippedText)}"
        ]
    }

    /// The interface of the IPv6 default route, nil when there is none.
    static func ipv6DefaultInterface() async -> String? {
        let result: (output: String, exitCode: Int32)? = await withCheckedContinuation { continuation in
            vpnBypassProcessQueue.async {
                continuation.resume(returning: DNSResolver.runProcessSyncSafe("/sbin/route", arguments: ["-n", "get", "-inet6", "default"], timeout: 2))
            }
        }
        guard let result else { return nil }
        for line in result.output.split(separator: "\n") {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if parts.count >= 2 && parts[0] == "interface:" { return String(parts[1]) }
        }
        return nil
    }
}
