// DNSDiagnostics.swift
// The Diagnostics lines about DNS and the network: which DNS servers the physical interface
// uses, how wildcards are served, /etc/hosts pins, the IPv6 default route. Counts only, no
// addresses or names. Design: docs/design/PER-APP-ROUTES-METHOD.md, section G.4.
//
// For now a stub with the final signatures: no lines.

import Foundation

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
        []
    }

    /// The interface of the IPv6 default route, nil when there is none.
    static func ipv6DefaultInterface() async -> String? { nil }
}

extension WildcardEngine {
    var dnsFacts: WildcardDNSFacts {
        WildcardDNSFacts(configured: 0, served: 0, skipped: [:], usesLocalServer: false)
    }
}
