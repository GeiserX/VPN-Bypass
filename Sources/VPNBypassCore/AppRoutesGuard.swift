// AppRoutesGuard.swift
// The addresses the Routes method of per-app routing never routes around the VPN, on top of the
// fixed non-public and protected space `WildcardSafetyGuard` refuses on its own. The same guard
// goes to the helper with every add, which checks it again.
// Design: docs/design/PER-APP-ROUTES-METHOD.md, C.2 and L4.

import Foundation

enum AppRoutesGuard {
    /// - excluded hosts: the local gateway, the VPN gateway when it is an address, the DNS server
    ///   found at startup, every IPv4 nameserver in `scutil --dns`, Fallback DNS's plain IPv4
    ///   entries, and the plain addresses of the ranges below (`parseCIDR` drops plain addresses);
    /// - excluded ranges: VPN Only's CIDRs, Custom's IP and CIDR rules whose route is not Direct,
    ///   and every routed destination whose gateway is not the local gateway (a user route into
    ///   a tunnel stays whole).
    static func safetyGuard(config: Config, localGateway: String?, vpnGateway: String?, detectedDNS: String?,
                            resolvers: [ScutilDNS.Resolver], activeRoutes: [RouteManager.ActiveRoute]) -> WildcardSafetyGuard {
        var hosts: Set<String> = []
        var ranges: Set<String> = []
        func add(_ entry: String) {
            let trimmed = entry.trimmingCharacters(in: .whitespaces)
            if trimmed.contains("/") {
                if WildcardIPv4.parseCIDR(trimmed) != nil { ranges.insert(trimmed) }
            } else if WildcardIPv4.parse(trimmed) != nil {
                hosts.insert(trimmed)
            }
        }

        for gateway in [localGateway, vpnGateway, detectedDNS].compactMap({ $0 }) { add(gateway) }
        for resolver in resolvers {
            for server in resolver.nameservers { add(server) }
        }
        for server in config.fallbackDNS { add(server) }

        for entry in config.inverseDomains where entry.enabled && entry.isCIDR { add(entry.domain) }

        if RouteManager.usesCustomEngine(schemaVersion: config.schemaVersion, routingMode: config.routingMode) {
            let routes = Dictionary(config.routes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for rule in config.rules where rule.enabled && (rule.matchType == .ip || rule.matchType == .cidr) {
                let route = routes[rule.routeId]
                let direct = route.map { $0.enabled && $0.egress == .direct } ?? false
                if !direct { add(rule.pattern) }
            }
        }

        for route in activeRoutes where route.gateway != localGateway && !AppRouteSource.isAppRoute(route.source) {
            add(route.destination)
        }

        return WildcardSafetyGuard(excludedHosts: hosts.sorted(), excludedRanges: ranges.sorted())
    }
}
