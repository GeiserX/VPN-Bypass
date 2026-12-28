// RouteCompiler.swift
// Pure custom-mode route compilation (Slice 4, schemaVersion >= 2 + routingMode.custom).
//
// Maps the multi-route model (ordered rules → named routes → typed egresses) onto
// the SAME `routesToAdd` batch shape the four legacy apply paths hand to
// HelperManager.addRoutesBatch. It is deliberately pure — no async, no I/O, no
// singletons — so it is unit-testable in isolation exactly like RuleResolver /
// HookGenerator. The engine (RouteManager) does the DNS resolution up front and
// hands the already-resolved destinations in; RouteCompiler only decides, per
// destination, which gateway (if any) a kernel route should carry.
//
// Only egresses that need a kernel route emit one:
//   • .direct         → a host/net route via the local gateway.
//   • .vpnDefault     → the primary VPN (ifaceGatewayForRoute == nil) emits NOTHING
//                        (the OS default route already carries it); a *specific* VPN
//                        (ifaceGatewayForRoute == "iface:utunX") emits an iface route.
//   • .block → no route; the addresses its rule names become `DesiredBlock`s (compileAll).
//   • .unsupported → NOTHING, and the rule claims nothing (see below).
//   • .proxyHTTP / .proxySOCKS5 / .tailscaleExit → NOTHING; a loopback listener
//                        (ProxyListenerManager) serves these, so the routing table
//                        must stay clear of them.
// See docs/MULTI-ROUTE-DESIGN.md § "Locked architecture".

import Foundation

enum RouteCompiler {

    /// One desired kernel route: the exact tuple shape the apply paths already build.
    struct DesiredRoute: Equatable {
        let destination: String
        let gateway: String
        let isNetwork: Bool
        let source: String
    }

    /// One address a Block rule keeps from being reached: a reject route in the kernel.
    struct DesiredBlock: Equatable {
        let destination: String
        let source: String
    }

    /// The routes, and the addresses a Block route keeps unreachable, for the enabled rules. See
    /// `compile` for the routes; the blocks come out of the same first-match pass, so an address an
    /// earlier rule sends somewhere is not blocked by a later one, and the other way round.
    ///
    /// Only addresses a rule names are blocked: an `ip`, a `cidr`, a country's ranges, a service's
    /// ranges. The addresses a NAME resolves to are not: a blocked name is answered NXDOMAIN by the
    /// DNS forwarder, and blocking the address it happens to have could cut off other sites that
    /// share it (a CDN).
    static func compileAll(
        resolvedRules: [(rule: Rule, dests: [(value: String, isNetwork: Bool)])],
        routes: [Route],
        localGateway: String,
        ifaceGatewayForRoute: (Route) -> String?
    ) -> (routes: [DesiredRoute], blocks: [DesiredBlock]) {
        var blocks: [DesiredBlock] = []
        let compiled = compile(resolvedRules: resolvedRules, routes: routes, localGateway: localGateway,
                               ifaceGatewayForRoute: ifaceGatewayForRoute, blocks: &blocks)
        return (compiled, blocks)
    }

    /// Whether a destination of a rule of `type` is an address the rule names, as opposed to one a
    /// name resolved to.
    static func namesAnAddress(_ type: MatchType, isNetwork: Bool) -> Bool {
        switch type {
        case .ip, .cidr, .geoip: return true
        case .service: return isNetwork
        case .domain, .suffix, .geosite, .process, .list, .unsupported: return false
        }
    }

    /// Compile the enabled rules (in first-match order) + their already-resolved
    /// destinations into a deduplicated kernel-route batch.
    ///
    /// - Parameters:
    ///   - resolvedRules: each enabled rule paired with the concrete destinations its
    ///     matcher resolved to (domain/service → IPs; ip → itself; cidr → itself).
    ///     Must be supplied in evaluation order (ascending `rule.order`) — the FIRST
    ///     rule to claim a destination wins, matching RuleResolver's first-match rule.
    ///   - routes: the named routes a rule's `routeId` refers to.
    ///   - localGateway: the physical gateway `.direct` egresses route through.
    ///   - ifaceGatewayForRoute: maps a `.vpnDefault` route to a specific tunnel
    ///     (`"iface:utunX"`) or nil for the primary VPN (nil ⇒ emit nothing). For
    ///     Slice 4 this is the multi-VPN hook; earlier slices always pass a closure
    ///     returning nil, so `.vpnDefault` emits nothing (traffic stays on default).
    /// - Returns: one DesiredRoute per kernel-routable destination, first-rule-wins.
    static func compile(
        resolvedRules: [(rule: Rule, dests: [(value: String, isNetwork: Bool)])],
        routes: [Route],
        localGateway: String,
        ifaceGatewayForRoute: (Route) -> String?
    ) -> [DesiredRoute] {
        var blocks: [DesiredBlock] = []
        return compile(resolvedRules: resolvedRules, routes: routes, localGateway: localGateway,
                       ifaceGatewayForRoute: ifaceGatewayForRoute, blocks: &blocks)
    }

    private static func compile(
        resolvedRules: [(rule: Rule, dests: [(value: String, isNetwork: Bool)])],
        routes: [Route],
        localGateway: String,
        ifaceGatewayForRoute: (Route) -> String?,
        blocks: inout [DesiredBlock]
    ) -> [DesiredRoute] {
        let byId = Dictionary(routes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var out: [DesiredRoute] = []
        // A destination is "claimed" by the first rule that matches it, EVEN when that
        // rule's egress emits no kernel route (e.g. a proxy). Otherwise a later Direct
        // rule could install a kernel route for a destination the proxy listener owns,
        // splitting one destination across two egresses.
        //
        // Claiming is by CIDR CONTAINMENT, not exact string: a new destination is
        // suppressed when it is fully contained in (a subset of, or equal to) a range an
        // EARLIER rule already claimed. This is required for first-match correctness under
        // the kernel's longest-prefix-match. If an earlier /8 owns 10.0.0.0/8 and a later
        // rule routes the host 10.1.2.3 into a different egress (e.g. a specific utun),
        // both would be distinct strings and both emit — then the kernel's LPM lets the
        // /32 win for 10.1.2.3, sending it to the VPN even though the earlier /8 claimed
        // it. So the narrower-or-equal later dest is dropped; the earlier rule keeps it.
        // Directionality matters: ONLY a narrower-or-equal new dest is suppressed. A later
        // BROADER dest (e.g. a /8 after an earlier /32) still emits — LPM correctly lets
        // the earlier narrower route win for its sub-range while the broader route serves
        // the rest. IPv4 only; a non-IPv4 dest (IPv6 literal, ::/0, malformed) falls back
        // to exact-string claiming so the containment math never runs on it (never crashes).
        var claimed = Claims()
        // The IPv4 ranges claimed by a rule whose route needs no kernel route (the primary VPN, a
        // proxy, a Tailscale peer). A later Block range over one would take it: with no route of its
        // own there, the kernel's longest-prefix match picks the reject route. So a block leaves
        // these out (`carve`). An earlier Direct or pinned-tunnel route needs nothing: its narrower
        // route wins in the kernel.
        var unrouted: [(network: UInt32, prefix: Int)] = []
        let firstBlock = blocks.count

        for entry in resolvedRules where entry.rule.enabled {
            // A rule pointing at a route that no longer exists — OR a route the user has
            // DISABLED — is inert: skip it entirely, and do NOT claim its destinations, so
            // they fall through to a later rule or the default. Matches the resilient
            // all-zero-UUID decode (skip, never fail the whole compile). Without the
            // `route.enabled` check, toggling a .vpnDefault route off in the Routes tab
            // would leave its iface:utunX kernel route installed.
            guard let route = byId[entry.rule.routeId], route.enabled else { continue }

            // nil gateway ⇒ this egress is served without a kernel route; the
            // destination is still claimed so no later rule re-routes it.
            let gateway: String?
            switch route.egress {
            case .direct:
                gateway = localGateway
            case .vpnDefault:
                gateway = ifaceGatewayForRoute(route)   // nil = primary VPN ⇒ no route
            case .proxyHTTP, .proxySOCKS5, .tailscaleExit:
                gateway = nil                            // a loopback listener serves it
            case .block:
                // Names are blackholed by the DNS forwarder (WildcardPlanner). The addresses a rule
                // names are blocked here, and claimed like any other: first match holds. The
                // addresses a name resolved to are left alone and unclaimed (see compileAll).
                for dest in entry.dests where namesAnAddress(entry.rule.matchType, isNetwork: dest.isNetwork) {
                    guard claim(dest.value, in: &claimed) else { continue }
                    blocks.append(DesiredBlock(destination: dest.value, source: entry.rule.pattern))
                }
                continue
            case .unsupported:
                // A route this build does not know carries nothing and claims nothing: a later
                // rule still decides its destinations.
                continue
            }

            for dest in entry.dests {
                guard claim(dest.value, in: &claimed) else { continue }  // first rule wins (by containment)
                guard let gateway else {
                    if let range = parseIPv4(dest.value) { unrouted.append(range) }
                    continue
                }
                out.append(DesiredRoute(
                    destination: dest.value,
                    gateway: gateway,
                    isNetwork: dest.isNetwork,
                    source: entry.rule.pattern
                ))
            }
        }
        if !unrouted.isEmpty, blocks.count > firstBlock {
            blocks.replaceSubrange(firstBlock..., with: carve(Array(blocks[firstBlock...]), around: unrouted))
        }
        return out
    }

    /// `blocks` with the `unrouted` ranges inside each one left out: a block range is split into the
    /// fewest CIDRs that cover the rest of it. Only a range narrower than the block can be inside it,
    /// and only an earlier rule's (a later one inside it was not claimed); a range as broad as the
    /// block or broader came later and changes nothing.
    private static func carve(_ blocks: [DesiredBlock], around unrouted: [(network: UInt32, prefix: Int)]) -> [DesiredBlock] {
        let holes = unrouted.sorted { $0.network < $1.network }
        var out: [DesiredBlock] = []
        for block in blocks {
            guard let range = parseIPv4(block.destination) else { out.append(block); continue }
            let last = range.network | (range.prefix >= 32 ? 0 : ~UInt32(0) >> range.prefix)
            // The first hole at or after the block's network, by binary search.
            var low = 0, high = holes.count
            while low < high {
                let mid = (low + high) / 2
                if holes[mid].network < range.network { low = mid + 1 } else { high = mid }
            }
            var inside: [(network: UInt32, prefix: Int)] = []
            while low < holes.count, holes[low].network <= last {
                if holes[low].prefix > range.prefix { inside.append(holes[low]) }
                low += 1
            }
            guard !inside.isEmpty else { out.append(block); continue }
            for piece in split(range.network, range.prefix, around: inside) {
                out.append(DesiredBlock(destination: render(piece.network, piece.prefix), source: block.source))
            }
        }
        return out
    }

    /// The CIDRs that cover `network/prefix` but none of `holes`, each hole inside it.
    private static func split(_ network: UInt32, _ prefix: Int,
                              around holes: [(network: UInt32, prefix: Int)]) -> [(network: UInt32, prefix: Int)] {
        let inside = holes.filter { $0.prefix >= prefix && maskIPv4($0.network, prefix) == network }
        if inside.isEmpty { return [(network, prefix)] }
        if inside.contains(where: { $0.prefix == prefix }) || prefix >= 32 { return [] }
        let upper = network | (UInt32(1) << UInt32(31 - prefix))
        return split(network, prefix + 1, around: inside) + split(upper, prefix + 1, around: inside)
    }

    /// Those of `installed` that share an address with one of `wanted`, however each is written: a
    /// block a rule widens or narrows is still that block.
    static func overlapping(_ installed: [String], with wanted: [String]) -> Set<String> {
        func span(_ dest: String) -> (first: UInt32, last: UInt32)? {
            parseIPv4(dest).map { ($0.network, $0.network | ($0.prefix >= 32 ? 0 : ~UInt32(0) >> $0.prefix)) }
        }
        let same = Set(wanted)
        // By first address, each with the furthest last address so far, for a binary search.
        var spans = wanted.compactMap(span).sorted { $0.first < $1.first }
        for i in spans.indices.dropFirst() { spans[i].last = max(spans[i].last, spans[i - 1].last) }
        return Set(installed.filter { dest in
            guard !same.contains(dest), let own = span(dest) else { return same.contains(dest) }
            var low = 0, high = spans.count
            while low < high {
                let mid = (low + high) / 2
                if spans[mid].first <= own.last { low = mid + 1 } else { high = mid }
            }
            return low > 0 && spans[low - 1].last >= own.first
        })
    }

    private static func render(_ network: UInt32, _ prefix: Int) -> String {
        let dotted = [24, 16, 8, 0].map { String((network >> UInt32($0)) & 0xFF) }.joined(separator: ".")
        return prefix == 32 ? dotted : "\(dotted)/\(prefix)"
    }

    // MARK: - CIDR-containment claiming

    /// The containment-aware claims so far: parsed IPv4 ranges (compared by CIDR
    /// containment), kept by prefix length, and raw strings (exact-match fallback for a
    /// non-IPv4 dest such as an IPv6 literal, where the containment math doesn't apply).
    /// By prefix, a new range is checked against at most 33 sets instead of every earlier
    /// claim: a country of tens of thousands of ranges compiled in quadratic time before.
    private struct Claims {
        var v4ByPrefix = [Set<UInt32>](repeating: [], count: 33)
        var raw: Set<String> = []
    }

    /// First-match claim of `dest` against the earlier claims, containment-aware.
    /// Returns true (and records the new claim) when NO earlier claim already covers
    /// `dest`; returns false (suppress) when an earlier claim fully contains it — that
    /// earlier rule owns the IP space, so no later rule may re-route any of it. The
    /// direction is one-way: only a narrower-or-equal `dest` is suppressed; a broader
    /// `dest` is still recorded and routed (kernel LPM carves out the earlier narrower
    /// route). Mirrors Set.insert(_:).inserted, but CIDR-aware for IPv4.
    private static func claim(_ dest: String, in claimed: inout Claims) -> Bool {
        if let newRange = parseIPv4(dest) {
            // An earlier range holds this one (a subset of it, or equal) when its prefix is
            // shorter or equal and this one's network, masked to that prefix, is its network.
            for prefix in 0...newRange.prefix where !claimed.v4ByPrefix[prefix].isEmpty {
                if claimed.v4ByPrefix[prefix].contains(maskIPv4(newRange.network, prefix)) { return false }
            }
            claimed.v4ByPrefix[newRange.prefix].insert(newRange.network)
            return true
        }
        return claimed.raw.insert(dest).inserted
    }

    /// Parse an IPv4 host ("A.B.C.D" ⇒ /32) or IPv4 CIDR ("A.B.C.D/N") into a canonical
    /// (network, prefix) with the host bits below `prefix` zeroed. Returns nil for anything
    /// not parseable as IPv4 (empty, malformed, or an IPv6 literal) so the caller falls
    /// back to exact-string claiming. Dotted-quad is parsed by hand — 4 octets 0...255.
    private static func parseIPv4(_ dest: String) -> (network: UInt32, prefix: Int)? {
        let slashParts = dest.split(separator: "/", omittingEmptySubsequences: false)
        guard slashParts.count == 1 || slashParts.count == 2 else { return nil }
        let prefix: Int
        if slashParts.count == 2 {
            guard let p = Int(slashParts[1]), (0...32).contains(p) else { return nil }
            prefix = p
        } else {
            prefix = 32
        }
        let octets = slashParts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return nil }
        var addr: UInt32 = 0
        for octet in octets {
            guard let value = UInt32(octet), value <= 255 else { return nil }
            addr = (addr << 8) | value
        }
        return (network: maskIPv4(addr, prefix), prefix: prefix)
    }

    /// Zero the host bits below `prefix` so a network address compares canonically.
    private static func maskIPv4(_ addr: UInt32, _ prefix: Int) -> UInt32 {
        if prefix <= 0 { return 0 }
        if prefix >= 32 { return addr }
        return addr & (~UInt32(0) << (32 - prefix))
    }

    // MARK: - GlobalProtect catch-all guard (generalizes refuseVPNOnlyUnderGlobalProtect)

    /// Catch-all destinations that structurally defeat a full-tunnel VPN. Installing
    /// any of them into a NON-primary egress (Direct, or a specific utun — every kernel
    /// route the compiler emits is non-primary by construction) under GlobalProtect
    /// trips its route monitor and tears the tunnel down (the original incident that
    /// motivates the whole project). Custom mode is per-rule and should never produce
    /// these, but the guard is the custom-engine analog of refuseVPNOnlyUnderGlobalProtect.
    /// The set carries everything this app has EVER installed as a bypass-all: the /2 quartet
    /// VPN Only installs today, the 0.0.0.0/1 + 128.0.0.0/1 pair every build up to 4.8.0
    /// installed (teardown and strand-sweeps must still recognise what an older build left
    /// behind), and the custom 0.0.0.0/0. Cleanup ordering, unstranding and stale-route
    /// recognition key off this set; the structural-shadow predicate below deliberately
    /// does not.
    static let catchAllDestinations: Set<String> = [
        "0.0.0.0/0", "0.0.0.0/1", "128.0.0.0/1",
        "0.0.0.0/2", "64.0.0.0/2", "128.0.0.0/2", "192.0.0.0/2",
    ]

    /// A destination that structurally shadows a full-tunnel VPN's default route.
    /// The canonical trio, PLUS any CIDR with prefix length <= 1 (a /0 or /1 covers
    /// half-or-more of the address space and replaces/shadows GP's coarse routes →
    /// teardown). A more-specific broad CIDR (/2+) is additive (longest-prefix wins),
    /// not a replacement, so it doesn't trip GP's route monitor — that's the user's
    /// explicit choice, not a teardown vector. Covers IPv4 and IPv6 (::/0) alike.
    static func isCatchAll(_ destination: String) -> Bool {
        // Deliberately NOT keyed off catchAllDestinations: that set now also carries the /2
        // quartet VPN Only installs (and must clean up), and a /2 is additive, not a shadow —
        // a user's explicit /2 rule under GlobalProtect stays allowed, exactly as before.
        // For every input this is byte-identical to the old set-plus-prefix check: the old
        // set's members all had prefix <= 1 themselves.
        let parts = destination.split(separator: "/")
        if parts.count == 2, let prefix = Int(parts[1]), prefix <= 1 { return true }
        return false
    }

    /// Split compiled routes into the safe set to install and the catch-alls refused
    /// because GlobalProtect is active. When GP is down, nothing is refused.
    static func guardCatchAllUnderGlobalProtect(
        _ routes: [DesiredRoute],
        isGlobalProtect: Bool
    ) -> (kept: [DesiredRoute], refused: [DesiredRoute]) {
        guard isGlobalProtect else { return (routes, []) }
        var kept: [DesiredRoute] = []
        var refused: [DesiredRoute] = []
        for r in routes {
            if isCatchAll(r.destination) { refused.append(r) } else { kept.append(r) }
        }
        return (kept, refused)
    }
}
