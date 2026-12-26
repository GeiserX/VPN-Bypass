// AppRoutesGuard.swift
// The addresses the Routes method of per-app routing never routes around the VPN, on top of the
// fixed non-public and protected space `WildcardSafetyGuard` refuses on its own. The same guard
// goes to the helper with every add, which checks it again.
// Design: docs/design/PER-APP-ROUTES-METHOD.md, C.2 and L4.

import Foundation

enum AppRoutesGuard {
    /// - excluded hosts: the local gateway, the VPN gateway when it is an address, the DNS server
    ///   found at startup, every IPv4 nameserver in `scutil --dns`, Fallback DNS's plain IPv4
    ///   entries, and the plain addresses among the entries below;
    /// - excluded ranges: VPN Only's CIDRs, Custom's IP and CIDR rules whose route is not Direct,
    ///   the ranges of Custom's Country and service rules on the Block route (what the rules want
    ///   blocked, whether or not the block went in), and every routed destination whose gateway is
    ///   not the local gateway (a user route into a tunnel stays whole).
    ///
    /// Every entry is written the way the strict parsers here and in the helper read it
    /// (`canonical`), so a saved "52.0.0.0/08" is excluded as 52.0.0.0/8 and never dropped.
    /// `geoipRanges`: a Country code's ranges; a seam for tests.
    static func safetyGuard(config: Config, localGateway: String?, vpnGateway: String?, otherGateways: [String] = [], detectedDNS: String?,
                            resolvers: [ScutilDNS.Resolver], activeRoutes: [RouteManager.ActiveRoute],
                            geoipRanges: (Set<String>) -> [String: [String]] = { GeoDataFile.geoip.ranges(for: $0) })
        -> WildcardSafetyGuard {
        var hosts: Set<String> = []
        var ranges: Set<String> = []
        func add(_ entry: String) {
            guard let canonical = canonical(entry) else { return }
            if canonical.contains("/") { ranges.insert(canonical) } else { hosts.insert(canonical) }
        }

        for gateway in [localGateway, vpnGateway, detectedDNS].compactMap({ $0 }) + otherGateways { add(gateway) }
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
            // The addresses the Block rules name beyond IP and CIDR: a failed block install
            // leaves no record in `ruleBlocks`, and a direct route to a blocked address must
            // never stay or be learned (fail closed). As `RouteCompiler`: an enabled Block route.
            let blocking = config.rules.filter { rule in
                rule.enabled && routes[rule.routeId].map { $0.enabled && $0.egress == .block } == true
            }
            let services = Dictionary(config.services.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for rule in blocking where rule.matchType == .service {
                for range in services[rule.pattern]?.ipRanges ?? [] { add(range) }
            }
            let codes = Set(blocking.filter { $0.matchType == .geoip }.map { $0.pattern.lowercased() })
            if !codes.isEmpty {
                // The countries the compiled policy takes (`GeoIPBudget`), so the guard stays the
                // size of the blocks themselves.
                let found = geoipRanges(codes)
                let accepted = GeoIPBudget.select(rules: config.rules, routes: config.routes,
                                                  counts: found.mapValues(\.count)).accepted
                for (code, list) in found where accepted.contains(code) {
                    for range in list { add(range) }
                }
            }
        }

        for route in activeRoutes where route.gateway != localGateway && !AppRouteSource.isAppRoute(route.source) {
            add(route.destination)
        }

        return WildcardSafetyGuard(excludedHosts: hosts.sorted(), excludedRanges: ranges.sorted())
    }

    /// An address or CIDR as the strict parsers read it ("a.b.c.d" or "a.b.c.d/n", no leading
    /// zeros), or nil when it is neither. Read as the rest of the app reads a saved entry
    /// (`RouteManager.isValidCIDR`, `RuleResolver`, `vpnb rule.add`): decimal octets and prefix,
    /// so "52.0.0.0/08" and "052.0.0.0/8" are 52.0.0.0/8. Covers entries already saved.
    static func canonical(_ entry: String) -> String? {
        let trimmed = entry.trimmingCharacters(in: .whitespaces)
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return nil }
        let octets = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return nil }
        var values: [UInt32] = []
        for octet in octets {
            guard let value = UInt32(octet), value <= 255 else { return nil }
            values.append(value)
        }
        let address = values.map(String.init).joined(separator: ".")
        guard parts.count == 2 else { return address }
        guard let prefix = Int(parts[1]), (0...32).contains(prefix) else { return nil }
        return "\(address)/\(prefix)"
    }
}
