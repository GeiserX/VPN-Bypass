// WildcardTests.swift
// Always-on wildcard domains: the name rules, the DNS reader and writer the helper's forwarder
// uses, the safety guard and limiter, the XPC payloads, the plan, the ledger, the two system
// outputs the engine reads, and how the app keeps learned routes through an apply.

import XCTest
@testable import VPNBypassCore

// MARK: - Names

final class WildcardDomainTests: XCTestCase {

    func testSuffixNormalises() {
        XCTAssertEqual(WildcardDomain.suffix(of: "*.Example.COM."), "example.com")
        XCTAssertEqual(WildcardDomain.suffix(of: "*.us5.datadoghq.com"), "us5.datadoghq.com")
        XCTAssertNil(WildcardDomain.suffix(of: "example.com"), "not a wildcard")
        XCTAssertNil(WildcardDomain.suffix(of: "*.com"), "a whole top-level domain is refused")
        XCTAssertNil(WildcardDomain.suffix(of: "*..example.com"))
        XCTAssertNil(WildcardDomain.suffix(of: "*.exa mple.com"))
        XCTAssertNil(WildcardDomain.suffix(of: "*.-bad.example.com"))
        XCTAssertNil(WildcardDomain.normalizedSuffix("../etc/passwd"), "a suffix can never name a path")
    }

    func testMatchesTheApexAndEveryDepth() {
        let s = "example.com"
        XCTAssertTrue(WildcardDomain.matches("example.com", suffix: s), "the apex")
        XCTAssertTrue(WildcardDomain.matches("api.example.com", suffix: s))
        XCTAssertTrue(WildcardDomain.matches("a.b.c.d.example.com", suffix: s), "any depth")
        XCTAssertTrue(WildcardDomain.matches("API.Example.COM.", suffix: s), "case and the trailing dot")
        XCTAssertFalse(WildcardDomain.matches("notexample.com", suffix: s), "a label ends at a dot")
        XCTAssertFalse(WildcardDomain.matches("example.com.evil.net", suffix: s))
        XCTAssertFalse(WildcardDomain.matches("com", suffix: s))
    }

    func testMostSpecificWins() {
        let suffixes = ["example.com", "eu.example.com"]
        XCTAssertEqual(WildcardDomain.mostSpecific(for: "x.eu.example.com", among: suffixes), "eu.example.com")
        XCTAssertEqual(WildcardDomain.mostSpecific(for: "x.us.example.com", among: suffixes), "example.com")
        XCTAssertNil(WildcardDomain.mostSpecific(for: "example.org", among: suffixes))
    }
}

// MARK: - Cleaning what the user types

@MainActor
final class WildcardInputTests: XCTestCase {
    private let rm = RouteManager.shared

    func testCleanDomainKeepsTheWildcard() {
        XCTAssertEqual(rm.cleanDomain("*.Example.com"), "*.example.com")
        XCTAssertEqual(rm.cleanDomain("  *.us5.datadoghq.com  "), "*.us5.datadoghq.com")
        XCTAssertEqual(rm.cleanDomain("https://*.example.com/path?q=1"), "*.example.com")
        XCTAssertEqual(rm.cleanDomain("*.example.com:443"), "*.example.com")
    }

    func testCleanDomainRefusesAWildcardItCannotServe() {
        XCTAssertEqual(rm.cleanDomain("*.com"), "")
        XCTAssertEqual(rm.cleanDomain("*.*.example.com"), "")
        XCTAssertEqual(rm.cleanDomain("*."), "")
    }

    func testAStarInsideANameIsStillStripped() {
        XCTAssertEqual(rm.cleanDomain("ex*ample.com"), "example.com")
    }

    func testBothListsTakeAWildcard() {
        for list in [DomainList.bypass, .vpnOnly] {
            guard case .success(let checked) = rm.checkDomainInput("*.Example.com", list: list) else {
                return XCTFail("\(list) refused a wildcard")
            }
            XCTAssertEqual(checked, CheckedDomainInput(value: "*.example.com", isCIDR: false))
        }
        guard case .failure(.empty) = rm.checkDomainInput("*.com", list: .bypass) else {
            return XCTFail("*.com must be refused")
        }
    }

    func testAnEntryMadeFromAWildcardIsFlagged() {
        XCTAssertTrue(DomainEntry(domain: "*.example.com").isWildcard)
        XCTAssertFalse(DomainEntry(domain: "example.com").isWildcard)
    }

    func testAWildcardIsNeverResolvedByAService() {
        let service = ServiceEntry(id: "s", name: "S", enabled: true,
                                   domains: ["a.example.com", "*.example.net"], ipRanges: [])
        XCTAssertEqual(service.resolvableDomains, ["a.example.com"])
    }

    func testAddedMessageSaysHowAWildcardWorks() {
        let added = AddedDomain(entry: DomainEntry(domain: "*.example.com"), list: .bypass, typed: "*.example.com")
        XCTAssertTrue(added.message.contains("looked up"), added.message)
    }
}

// MARK: - Config

final class WildcardConfigTests: XCTestCase {

    func testWildcardEntrySurvivesARoundTrip() throws {
        var cfg = Config()
        cfg.domains = [DomainEntry(domain: "*.example.com")]
        cfg.inverseDomains = [DomainEntry(domain: "*.corp.example.net")]
        let decoded = try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(cfg))
        XCTAssertEqual(decoded.domains.map(\.domain), ["*.example.com"])
        XCTAssertEqual(decoded.domains.map(\.isWildcard), [true])
        XCTAssertEqual(decoded.inverseDomains.map(\.isWildcard), [true])
    }

    /// An entry written by a build that saved "*.x" without setting the flag is still a wildcard.
    func testAWildcardWithoutItsFlagDecodesAsOne() throws {
        let json = #"{"id":"6F1C4D2E-0E8A-4E7B-9C0B-2B8F1A1D5E10","domain":"*.example.com","enabled":true,"isCIDR":false}"#
        let entry = try JSONDecoder().decode(DomainEntry.self, from: Data(json.utf8))
        XCTAssertTrue(entry.isWildcard)
    }

    func testCustomModeTurnsAWildcardIntoASuffixRule() {
        let derived = Config.derive(domains: [DomainEntry(domain: "*.example.com"), DomainEntry(domain: "a.example.org")],
                                    services: [], mode: .bypass, inverseDomains: [], proxy: ProxyConfig())
        XCTAssertEqual(derived.rules.map(\.matchType), [.suffix, .domain])
        XCTAssertEqual(derived.rules.first?.pattern, "example.com")
        XCTAssertNotNil(RuleResolver.route(forDomain: "deep.api.example.com", rules: derived.rules,
                                           routes: derived.routes, defaultRouteId: nil))
    }
}

// MARK: - DNS messages

final class DNSWireTests: XCTestCase {

    private func labels(_ name: String) -> [[UInt8]] {
        name.split(separator: ".").map { Array($0.utf8) }
    }

    private func query(_ name: String, type: UInt16, id: UInt16 = 0x1234, opt: Bool = false) -> DNSWire.Message {
        let additional = opt ? [DNSWire.Record(labels: [], type: DNSWire.typeOPT, rclass: 1232, ttl: 0, data: [])] : []
        return DNSWire.Message(id: id, flags: 0x0100, questions: [.init(labels: labels(name), type: type, qclass: 1)],
                               answers: [], authority: [], additional: additional)
    }

    /// A real-shaped answer, compressed as servers send it: question at 12, a CNAME whose owner
    /// points at the question, an A record whose owner points into the CNAME's data.
    private func compressedAnswer() -> [UInt8] {
        var b: [UInt8] = [0x12, 0x34, 0x81, 0x80, 0, 1, 0, 3, 0, 0, 0, 0]
        // question: app.example.com A IN, at offset 12
        b += [3] + Array("app".utf8) + [7] + Array("example".utf8) + [3] + Array("com".utf8) + [0, 0, 1, 0, 1]
        // CNAME: owner -> 12, ttl 3600, data "cdn" + pointer to "example.com" at 16
        b += [0xC0, 12, 0, 5, 0, 1, 0, 0, 0x0E, 0x10, 0, 6] + [3] + Array("cdn".utf8) + [0xC0, 16]
        let cnameData = b.count - 6
        // A: owner -> CNAME's data, ttl 86400, 34.149.66.165
        b += [0xC0, UInt8(cnameData), 0, 1, 0, 1, 0, 1, 0x51, 0x80, 0, 4, 34, 149, 66, 165]
        // AAAA for the same owner
        b += [0xC0, UInt8(cnameData), 0, 28, 0, 1, 0, 0, 0, 60, 0, 16] + [UInt8](repeating: 1, count: 16)
        return b
    }

    func testQueryRoundTrips() throws {
        let q = query("Foo.Example.com", type: DNSWire.typeA, opt: true)
        let bytes = try XCTUnwrap(DNSWire.encode(q))
        let parsed = try XCTUnwrap(DNSWire.parse(bytes))
        XCTAssertEqual(parsed, q)
        XCTAssertEqual(parsed.questions.first?.name, "foo.example.com")
        XCTAssertEqual(parsed.maxUDPSize, 1232)
        XCTAssertEqual(DNSWire.parse(DNSWire.encode(query("a.b", type: 1))!)?.maxUDPSize, 512)
    }

    func testCompressedAnswerIsExpanded() throws {
        let m = try XCTUnwrap(DNSWire.parse(compressedAnswer()))
        XCTAssertEqual(m.answers.map(\.name), ["app.example.com", "cdn.example.com", "cdn.example.com"])
        // The CNAME's data no longer points anywhere: "cdn.example.com" in full.
        XCTAssertEqual(m.answers[0].data, [3] + Array("cdn".utf8) + [7] + Array("example".utf8) + [3] + Array("com".utf8) + [0])
        XCTAssertEqual(DNSWire.addresses(in: m), ["34.149.66.165"])
        // And what we write reads back the same.
        XCTAssertEqual(DNSWire.parse(try XCTUnwrap(DNSWire.encode(m))), m)
    }

    func testRewriteDropsAAAAAndCapsTTLButLeavesOPT() throws {
        var m = try XCTUnwrap(DNSWire.parse(compressedAnswer()))
        m.additional = [DNSWire.Record(labels: [], type: DNSWire.typeOPT, rclass: 1232, ttl: 0x8000, data: [])]
        let out = DNSWire.rewriteForWildcard(m, ttlCap: 300, keepAddress: { _ in true })
        XCTAssertEqual(out.answers.map(\.type), [DNSWire.typeCNAME, DNSWire.typeA])
        XCTAssertEqual(out.answers.map(\.ttl), [300, 300])
        XCTAssertEqual(out.additional.first?.ttl, 0x8000, "OPT's TTL holds EDNS flags")
        let short = DNSWire.rewriteForWildcard(m, ttlCap: 7200, keepAddress: { _ in true })
        XCTAssertEqual(short.answers.first?.ttl, 3600, "a TTL under the cap is left as it is")
    }

    private func httpsData(v4: [[UInt8]], v6: Bool) -> [UInt8] {
        var d: [UInt8] = [0, 1, 0]                       // priority 1, target "."
        d += [0, 1, 0, 3, 2] + Array("h2".utf8)          // alpn = h2
        if !v4.isEmpty { d += [0, 4, 0, UInt8(v4.count * 4)] + v4.flatMap { $0 } }
        if v6 { d += [0, 6, 0, 16] + [UInt8](repeating: 0x20, count: 16) }
        return d
    }

    func testHTTPSLosesIPv6HintAndKeepsOnlyRoutedIPv4Hints() throws {
        let record = DNSWire.Record(labels: labels("app.example.com"), type: DNSWire.typeHTTPS, rclass: 1, ttl: 600,
                                    data: httpsData(v4: [[34, 1, 1, 1], [34, 2, 2, 2]], v6: true))
        let m = DNSWire.Message(id: 1, flags: 0x8180, questions: [], answers: [record], authority: [], additional: [])
        XCTAssertEqual(DNSWire.addresses(in: m), ["34.1.1.1", "34.2.2.2"])

        let out = DNSWire.rewriteForWildcard(m, ttlCap: 300, keepAddress: { $0 == "34.1.1.1" })
        XCTAssertEqual(out.answers.first?.data, httpsData(v4: [[34, 1, 1, 1]], v6: false))

        let none = DNSWire.rewriteForWildcard(m, ttlCap: 300, keepAddress: { _ in false })
        XCTAssertEqual(none.answers.first?.data, httpsData(v4: [], v6: false), "the hint key goes when no address is left")
    }

    func testAnUnreadableHTTPSRecordIsDropped() {
        let record = DNSWire.Record(labels: labels("a.example.com"), type: DNSWire.typeHTTPS, rclass: 1, ttl: 60,
                                    data: [0, 1, 0, 0, 6, 0, 16, 1])   // ipv6hint says 16 bytes, has 1
        let m = DNSWire.Message(id: 1, flags: 0x8180, questions: [], answers: [record], authority: [], additional: [])
        XCTAssertTrue(DNSWire.rewriteForWildcard(m, ttlCap: 300, keepAddress: { _ in true }).answers.isEmpty)
    }

    func testMalformedMessagesAreRefused() {
        XCTAssertNil(DNSWire.parse([0, 1, 2]), "shorter than a header")
        // A pointer that points forward (a loop in disguise).
        var forward: [UInt8] = [0, 1, 0x01, 0, 0, 1, 0, 0, 0, 0, 0, 0]
        forward += [0xC0, 14, 0, 0, 1, 0, 1]
        XCTAssertNil(DNSWire.parse(forward))
        // A pointer to itself.
        var selfLoop: [UInt8] = [0, 1, 0x01, 0, 0, 1, 0, 0, 0, 0, 0, 0]
        selfLoop += [0xC0, 12, 0, 1, 0, 1]
        XCTAssertNil(DNSWire.parse(selfLoop))
        // Counts the message cannot hold.
        XCTAssertNil(DNSWire.parse([0, 1, 0x81, 0x80, 0, 1, 0xFF, 0xFF, 0, 0, 0, 0, 0, 0, 1, 0, 1]))
        // Record data that runs past the end.
        var long = compressedAnswer()
        long.removeLast(4)
        XCTAssertNil(DNSWire.parse(long))
    }

    func testLocalRepliesAndMatching() throws {
        let q = query("x.example.com", type: DNSWire.typeAAAA)
        let noData = try XCTUnwrap(DNSWire.parse(DNSWire.reply(to: q, rcode: DNSWire.rcodeNoError)))
        XCTAssertTrue(noData.isResponse)
        XCTAssertEqual(noData.rcode, 0)
        XCTAssertTrue(noData.answers.isEmpty)
        XCTAssertEqual(noData.id, q.id)
        XCTAssertEqual(noData.flags & 0x0100, 0x0100, "RD is copied")
        XCTAssertTrue(DNSWire.answers(noData, query: q))

        let refused = try XCTUnwrap(DNSWire.parse(DNSWire.reply(to: q, rcode: DNSWire.rcodeRefused)))
        XCTAssertEqual(refused.rcode, 5)

        var other = noData
        other.id = 0x9999
        XCTAssertFalse(DNSWire.answers(other, query: q), "another id is not our answer")
        XCTAssertFalse(DNSWire.answers(noData, query: query("y.example.com", type: DNSWire.typeAAAA)))

        let full = try XCTUnwrap(DNSWire.parse(compressedAnswer()))
        let cut = try XCTUnwrap(DNSWire.parse(DNSWire.truncated(full)))
        XCTAssertTrue(cut.isTruncated)
        XCTAssertTrue(cut.answers.isEmpty)
        XCTAssertEqual(cut.questions, full.questions)
    }

    private func name(_ n: String) -> [UInt8] { labels(n).flatMap { [UInt8($0.count)] + $0 } + [0] }

    private func record(_ owner: String, _ type: UInt16, ttl: UInt32, _ data: [UInt8]) -> DNSWire.Record {
        DNSWire.Record(labels: labels(owner), type: type, rclass: 1, ttl: ttl, data: data)
    }

    private func response(_ q: String, type: UInt16 = DNSWire.typeA, _ answers: [DNSWire.Record]) -> DNSWire.Message {
        DNSWire.Message(id: 1, flags: 0x8180, questions: [.init(labels: labels(q), type: type, qclass: 1)],
                        answers: answers, authority: [], additional: [])
    }

    func testAChainIsFoldedOntoTheAskedName() {
        let m = response("Docs.Example.com", [
            record("docs.example.com", DNSWire.typeCNAME, ttl: 300, name("edge.example.org")),
            record("edge.example.org", DNSWire.typeCNAME, ttl: 90, name("d1.cdn.example.net")),
            record("d1.cdn.example.net", DNSWire.typeA, ttl: 600, [52, 1, 1, 1]),
            record("d1.cdn.example.net", DNSWire.typeA, ttl: 30, [52, 2, 2, 2]),
            record("other.example.net", DNSWire.typeA, ttl: 600, [52, 9, 9, 9]),   // not on the chain
        ])
        let out = DNSWire.flattened(m)
        XCTAssertEqual(out.answers.map(\.type), [DNSWire.typeA, DNSWire.typeA])
        XCTAssertEqual(out.answers.map { $0.labels }, [labels("Docs.Example.com"), labels("Docs.Example.com")],
                       "under the name exactly as asked")
        XCTAssertEqual(out.answers.map(\.ttl), [90, 30])
        XCTAssertEqual(DNSWire.addresses(in: out), ["52.1.1.1", "52.2.2.2"])
        XCTAssertEqual(DNSWire.flattened(response("a.example.com", [record("a.example.com", DNSWire.typeA, ttl: 5, [52, 3, 3, 3])])),
                       response("a.example.com", [record("a.example.com", DNSWire.typeA, ttl: 5, [52, 3, 3, 3])]),
                       "an answer without a chain is left as it is")
    }

    func testABrokenOrLoopingChainHasNoData() {
        let loop = response("a.example.com", [
            record("a.example.com", DNSWire.typeCNAME, ttl: 60, name("b.example.net")),
            record("b.example.net", DNSWire.typeCNAME, ttl: 60, name("a.example.com")),
            record("a.example.com", DNSWire.typeA, ttl: 60, [52, 1, 1, 1]),
        ])
        XCTAssertTrue(DNSWire.flattened(loop).answers.isEmpty)
        let dangling = response("a.example.com", [record("a.example.com", DNSWire.typeCNAME, ttl: 60, name("b.example.net"))])
        XCTAssertTrue(DNSWire.flattened(dangling).answers.isEmpty, "the target has no A: neither has the name")
    }

    func testAnHTTPSChainKeepsOnlyRecordsThatPointBackAtTheAskedName() {
        func https(_ priority: UInt8, _ target: String) -> [UInt8] { [0, priority] + (target.isEmpty ? [0] : name(target)) }
        let m = response("app.example.com", type: DNSWire.typeHTTPS, [
            record("app.example.com", DNSWire.typeCNAME, ttl: 60, name("x.cdn.example.net")),
            record("x.cdn.example.net", DNSWire.typeHTTPS, ttl: 60, https(1, "")),                   // "." = the owner
            record("x.cdn.example.net", DNSWire.typeHTTPS, ttl: 60, https(0, "y.cdn.example.net")),  // alias mode
            record("x.cdn.example.net", DNSWire.typeHTTPS, ttl: 60, https(2, "z.cdn.example.net")),  // another name
            record("x.cdn.example.net", DNSWire.typeHTTPS, ttl: 60, https(3, "pool.example.com")),   // under the wildcard
        ])
        let out = DNSWire.withoutForeignServiceTargets(DNSWire.flattened(m)) { WildcardDomain.matches($0, suffix: "example.com") }
        XCTAssertEqual(out.answers.map(\.name), ["app.example.com", "app.example.com"])
        XCTAssertEqual(out.answers.map { $0.data[1] }, [1, 3])
    }
}

// MARK: - Safety guard and limiter

final class WildcardSafetyGuardTests: XCTestCase {

    func testRefusesEverythingThatIsNotPublic() {
        let g = WildcardSafetyGuard()
        for ip in ["10.1.2.3", "172.16.0.1", "172.31.255.255", "192.168.10.1", "100.64.0.1", "100.100.100.100",
                   "127.0.0.1", "169.254.1.1", "224.0.0.251", "239.255.255.250", "240.0.0.1", "255.255.255.255",
                   "0.0.0.0", "198.18.0.1", "203.0.113.7", "not-an-ip", "1.2.3",
                   "192.0.0.8", "192.0.2.1", "198.51.100.1", "198.19.255.1", "100.127.255.255"] {
            XCTAssertEqual(g.refusal(for: ip), .notPublic, ip)
        }
    }

    func testPublicAddressesPass() {
        let g = WildcardSafetyGuard()
        for ip in ["34.149.66.165", "1.1.1.1", "172.32.0.1", "100.128.0.1", "8.8.8.8", "172.15.255.255", "100.63.255.255"] {
            XCTAssertNil(g.refusal(for: ip), ip)
        }
    }

    func testRefusesTheExcludedHostsAndRanges() {
        let g = WildcardSafetyGuard(excludedHosts: ["1.1.1.1", "34.10.10.10"], excludedRanges: ["34.200.0.0/16"])
        XCTAssertEqual(g.refusal(for: "1.1.1.1"), .excludedHost)
        XCTAssertEqual(g.refusal(for: "34.10.10.10"), .excludedHost)
        XCTAssertEqual(g.refusal(for: "34.200.7.7"), .insideExcludedRange)
        XCTAssertNil(g.refusal(for: "34.201.7.7"))
    }

    /// A wildcard into a tunnel routes the company's private addresses, but never one on a
    /// network the Mac is attached to by another interface, nor loopback or link-local.
    func testATunnelWildcardMayLearnPrivateAddresses() {
        var g = WildcardSafetyGuard(excludedHosts: ["10.0.0.53"])
        g.connectedNetworks = [("en0", 0xC0A8_0A00, 0xFFFF_FF00), ("utun4", 0x0A08_0000, 0xFFFF_0000)]
        let tunnel = WildcardSpec(suffix: "corp.example.com", gateway: "iface:utun4", upstream: ["10.0.0.53"],
                                  interface: "utun4", intoTunnel: true)
        let around = WildcardSpec(suffix: "example.com", gateway: "192.168.10.1", upstream: ["1.1.1.1"], interface: "en0")
        XCTAssertNil(g.refusal(for: "10.20.30.40", spec: tunnel))
        XCTAssertNil(g.refusal(for: "172.16.5.5", spec: tunnel))
        XCTAssertNil(g.refusal(for: "10.8.1.1", spec: tunnel), "the tunnel's own network")
        XCTAssertEqual(g.refusal(for: "192.168.10.20", spec: tunnel), .connectedNetwork)
        XCTAssertEqual(g.refusal(for: "127.0.0.1", spec: tunnel), .notPublic)
        XCTAssertEqual(g.refusal(for: "169.254.1.1", spec: tunnel), .notPublic)
        XCTAssertEqual(g.refusal(for: "224.0.0.251", spec: tunnel), .notPublic)
        XCTAssertEqual(g.refusal(for: "10.0.0.53", spec: tunnel), .excludedHost)
        XCTAssertEqual(g.refusal(for: "10.20.30.40", spec: around), .notPublic)
        XCTAssertEqual(g.refusal(for: "10.20.30.40"), .notPublic, "no spec is the strict rule")
    }

    func testTheGuardCrossesXPCIntact() {
        let g = WildcardSafetyGuard(excludedHosts: ["1.1.1.1"], excludedRanges: ["34.200.0.0/16", "0.0.0.0/0"])
        XCTAssertEqual(WildcardSafetyGuard(dictionary: g.dictionary), g)
    }

    func testLimiterCapsNewAddressesPerMinuteButNotKnownOnes() {
        var limiter = WildcardLearnLimiter()
        let t0: UInt64 = 1_000_000_000_000
        for i in 0..<WildcardLearnLimiter.maxNewPerMinute {
            XCTAssertTrue(limiter.admit("34.0.\(i / 256).\(i % 256)", suffix: "example.com", nowNS: t0))
        }
        XCTAssertFalse(limiter.admit("35.0.0.1", suffix: "example.com", nowNS: t0), "over the minute's cap")
        XCTAssertTrue(limiter.admit("34.0.0.0", suffix: "example.com", nowNS: t0), "a known address always passes")
        XCTAssertTrue(limiter.admit("35.0.0.1", suffix: "other.com", nowNS: t0), "the cap is per wildcard")
        XCTAssertTrue(limiter.admit("35.0.0.1", suffix: "example.com", nowNS: t0 + 61_000_000_000), "a minute later")
    }

    func testLimiterCapsEachWildcardInTotal() {
        var limiter = WildcardLearnLimiter()
        var now: UInt64 = 1_000_000_000_000
        var admitted = 0
        for i in 0..<(WildcardLearnLimiter.maxPerWildcard + 10) {
            if i % WildcardLearnLimiter.maxNewPerMinute == 0 { now += 61_000_000_000 }
            if limiter.admit("34.\(i / 65536).\(i / 256 % 256).\(i % 256)", suffix: "example.com", nowNS: now) { admitted += 1 }
        }
        XCTAssertEqual(admitted, WildcardLearnLimiter.maxPerWildcard)
        XCTAssertFalse(limiter.admit("37.0.0.1", suffix: "example.com", nowNS: now + 61_000_000_000), "full")
        // A day later the addresses nobody looked up again are forgotten; one in use stays.
        let later = now + WildcardLearnLimiter.forgetAfterNS + 61_000_000_000
        XCTAssertTrue(limiter.admit("34.0.0.0", suffix: "example.com", nowNS: later - 1_000_000_000))
        XCTAssertTrue(limiter.admit("37.0.0.1", suffix: "example.com", nowNS: later), "room again after a day")
        limiter.keep(only: [])
        XCTAssertTrue(limiter.admit("36.0.0.1", suffix: "example.com", nowNS: now), "forgotten with its wildcard")
    }
}

// MARK: - Payloads and resolver files

final class WildcardPayloadTests: XCTestCase {

    func testSpecRoundTripsAndIsChecked() {
        let spec = WildcardSpec(suffix: "us5.datadoghq.com", gateway: "192.168.10.1", upstream: ["192.168.10.1", "1.1.1.1"], interface: "en0")
        XCTAssertEqual(WildcardSpec(dictionary: spec.dictionary), spec)
        let iface = WildcardSpec(suffix: "corp.example.net", gateway: "iface:utun4", upstream: ["10.0.0.53"], interface: "utun4")
        XCTAssertEqual(WildcardSpec(dictionary: iface.dictionary), iface)
        let tunnel = WildcardSpec(suffix: "corp.example.net", gateway: "iface:utun4", upstream: ["10.0.0.53"],
                                  interface: "utun4", intoTunnel: true)
        XCTAssertEqual(WildcardSpec(dictionary: tunnel.dictionary), tunnel)
        XCTAssertNotEqual(WildcardSpec(dictionary: tunnel.dictionary), iface)

        var d = spec.dictionary
        d["suffix"] = "../../etc"
        XCTAssertNil(WildcardSpec(dictionary: d))
        d = spec.dictionary
        d["upstream"] = "127.0.0.1"
        XCTAssertNil(WildcardSpec(dictionary: d), "an upstream on loopback would loop back into the forwarder")
        d = spec.dictionary
        d["upstream"] = ""
        XCTAssertNil(WildcardSpec(dictionary: d))
        d = spec.dictionary
        d["gateway"] = "iface:utun4; rm -rf /"
        XCTAssertNil(WildcardSpec(dictionary: d))
        d = spec.dictionary
        d["interface"] = "en0/x"
        XCTAssertNil(WildcardSpec(dictionary: d))
    }

    /// Exclusions cross to the helper, and only names under the spec's own suffix do.
    func testExclusionsRoundTripAndStayUnderTheSuffix() {
        let spec = WildcardSpec(suffix: "example.com", gateway: "192.168.10.1", upstream: ["1.1.1.1"], interface: "en0",
                                excluded: ["example.com", "a.example.com", "*.b.example.com"])
        XCTAssertEqual(WildcardSpec(dictionary: spec.dictionary), spec)
        XCTAssertTrue(spec.excludes("EXAMPLE.com"))
        XCTAssertTrue(spec.excludes("x.b.example.com"))
        XCTAssertFalse(spec.excludes("x.a.example.com"), "an exact name holds no names under it")
        var d = spec.dictionary
        d["excluded"] = "other.org"
        XCTAssertNil(WildcardSpec(dictionary: d))
        d["excluded"] = "*.example.com"
        XCTAssertNil(WildcardSpec(dictionary: d), "a wildcard excluding itself would serve nothing")
    }

    func testLearnedRouteRoundTrips() {
        let r = LearnedWildcardRoute(ip: "34.149.66.165", suffix: "us5.datadoghq.com", gateway: "192.168.10.1")
        XCTAssertEqual(LearnedWildcardRoute(dictionary: r.dictionary), r)
        XCTAssertNil(LearnedWildcardRoute(dictionary: ["ip": "nope", "suffix": "a.b", "gateway": "1.1.1.1"]))
    }

    func testResolverFileIsMarkedAndPointsAtTheForwarder() {
        let text = WildcardResolverFile.contents
        XCTAssertTrue(WildcardResolverFile.isOurs(text))
        XCTAssertTrue(text.contains("\nnameserver 127.0.0.1\n"))
        XCTAssertTrue(text.contains("\nport 53530\n"))
        XCTAssertFalse(WildcardResolverFile.isOurs("nameserver 10.0.0.1\n"), "someone else's file")
        XCTAssertFalse(WildcardResolverFile.isOurs("nameserver 1.1.1.1\n# VPN-BYPASS-MANAGED wildcard resolver"),
                       "the marker counts only as the first line")
    }

    /// Our files come and go with the wanted list; someone else's file, a symlink and a stray
    /// file without the marker are never touched.
    func testResolverFileSyncTouchesOnlyOurFiles() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("wildcard-resolver-\(UUID().uuidString)").path
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: dir) }
        let ours = WildcardResolverFile.contents
        try "nameserver 10.0.0.1\n".write(toFile: dir + "/corp.example.com", atomically: true, encoding: .utf8)
        try ours.write(toFile: dir + "/gone.example.com", atomically: true, encoding: .utf8)
        try (WildcardResolverFile.marker + " old\n").write(toFile: dir + "/stale.example.com", atomically: true, encoding: .utf8)
        let target = dir + "-target"
        try ours.write(toFile: target, atomically: true, encoding: .utf8)
        defer { try? fm.removeItem(atPath: target) }
        try fm.createSymbolicLink(atPath: dir + "/link.example.com", withDestinationPath: target)

        let result = WildcardResolverFile.sync(
            wanted: ["new.example.com", "stale.example.com", "corp.example.com", "link.example.com"], in: dir)
        XCTAssertTrue(result.changed)
        XCTAssertEqual(result.foreign, ["corp.example.com", "link.example.com"])
        XCTAssertEqual(try String(contentsOfFile: dir + "/new.example.com", encoding: .utf8), ours)
        XCTAssertEqual(try String(contentsOfFile: dir + "/stale.example.com", encoding: .utf8), ours, "an old version of ours is rewritten")
        XCTAssertEqual(try String(contentsOfFile: dir + "/corp.example.com", encoding: .utf8), "nameserver 10.0.0.1\n")
        XCTAssertNotNil(try? fm.destinationOfSymbolicLink(atPath: dir + "/link.example.com"), "the symlink stays")
        XCTAssertFalse(fm.fileExists(atPath: dir + "/gone.example.com"), "ours, no longer wanted")

        let none = WildcardResolverFile.sync(wanted: [], in: dir)
        XCTAssertTrue(none.changed)
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: dir)), ["corp.example.com", "link.example.com"],
                       "every file of ours goes, and nothing else")
        XCTAssertTrue(fm.fileExists(atPath: target), "a symlink to a file of ours is not followed")
        XCTAssertFalse(WildcardResolverFile.sync(wanted: [], in: dir).changed)
    }

    /// A resolver directory that cannot be listed is an error, never an empty directory; one
    /// that does not exist holds nothing of ours.
    func testAnUnreadableResolverDirectoryIsReported() throws {
        let fm = FileManager.default
        let file = fm.temporaryDirectory.appendingPathComponent("wildcard-resolver-file-\(UUID().uuidString)").path
        try "x".write(toFile: file, atomically: true, encoding: .utf8)
        defer { try? fm.removeItem(atPath: file) }
        XCTAssertEqual(WildcardResolverFile.sync(wanted: [], in: file).errors.count, 1)
        XCTAssertTrue(WildcardResolverFile.sync(wanted: [], in: file + "-missing").errors.isEmpty)
    }

    /// The helper compiles these from the Makefile's file list, not from Package.swift.
    func testTheHelperBuildIncludesTheForwarder() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let makefile = try String(contentsOf: root.appendingPathComponent("Makefile"), encoding: .utf8)
        for file in ["Sources/VPNBypassCore/WildcardDNS.swift", "Helper/WildcardForwarder.swift"] {
            XCTAssertEqual(makefile.components(separatedBy: file).count - 1, 2, "\(file) must be in both helper builds")
        }
    }
}

// MARK: - Plan

final class WildcardPlannerTests: XCTestCase {

    private let env = WildcardPlanner.Environment(
        localGateway: "192.168.10.1", physicalInterface: "en0", physicalDNS: ["192.168.10.1"],
        vpnGateway: "10.20.0.1", vpnInterface: "utun4", vpnDNS: ["10.20.0.53"])

    private func bypassConfig() -> Config {
        var c = Config()
        c.routingMode = .bypass
        c.domains = [DomainEntry(domain: "*.us5.datadoghq.com"), DomainEntry(domain: "plain.example.com"),
                     DomainEntry(domain: "*.off.example.com", enabled: false)]
        c.services = [ServiceEntry(id: "s", name: "S", enabled: true, domains: ["*.svc.example.com", "*.us5.datadoghq.com"], ipRanges: []),
                      ServiceEntry(id: "t", name: "T", enabled: false, domains: ["*.disabled.example.com"], ipRanges: [])]
        c.inverseDomains = [DomainEntry(domain: "*.corp.example.net")]
        return c
    }

    func testBypassServesItsListAndItsServicesAroundTheVPN() {
        let c = bypassConfig()
        XCTAssertEqual(WildcardPlanner.configuredSuffixes(c), ["us5.datadoghq.com", "svc.example.com"])
        let plan = WildcardPlanner.plan(c, env: env)
        XCTAssertEqual(plan.specs, [
            WildcardSpec(suffix: "us5.datadoghq.com", gateway: "192.168.10.1", upstream: ["192.168.10.1"], interface: "en0"),
            WildcardSpec(suffix: "svc.example.com", gateway: "192.168.10.1", upstream: ["192.168.10.1"], interface: "en0"),
        ])
    }

    func testVPNOnlyServesItsListThroughTheTunnel() {
        var c = bypassConfig()
        c.routingMode = .vpnOnly
        XCTAssertEqual(WildcardPlanner.plan(c, env: env).specs, [
            WildcardSpec(suffix: "corp.example.net", gateway: "10.20.0.1", upstream: ["10.20.0.53"], interface: "utun4", intoTunnel: true),
        ])
    }

    func testAWildcardOverTailscaleNamesIsNotServedWhileTailscaleRuns() {
        var c = bypassConfig()
        c.domains += [DomainEntry(domain: "*.ts.net"), DomainEntry(domain: "*.tail1234.ts.net"), DomainEntry(domain: "*.hosts.net")]
        let served: ((specs: [WildcardSpec], skipped: [String: String])) -> [String] = { $0.specs.map(\.suffix) }

        // No Tailscale on this Mac: the names are public ones, served like any other.
        XCTAssertTrue(Set(served(WildcardPlanner.plan(c, env: env))).isSuperset(of: ["ts.net", "tail1234.ts.net", "hosts.net"]))

        // Tailscale running: only its own tailnet has a resolver, so a machine shared in from
        // another tailnet would be asked of the LAN's server. Both wildcards are left out.
        var tailscale = env
        tailscale.resolvers = [ScutilDNS.Resolver(domain: "mine.ts.net", nameservers: ["100.100.100.100"], interface: "utun10")]
        let plan = WildcardPlanner.plan(c, env: tailscale)
        XCTAssertEqual(plan.skipped["ts.net"], "Tailscale answers these names itself")
        XCTAssertEqual(plan.skipped["tail1234.ts.net"], "Tailscale answers these names itself")
        XCTAssertFalse(served(plan).contains("ts.net"))
        XCTAssertFalse(served(plan).contains("tail1234.ts.net"))
        XCTAssertTrue(served(plan).contains("hosts.net"), "a suffix that only ends in the same letters is not Tailscale's")
    }

    func testAWildcardWithNoDNSServerOrRouteIsSkippedAndSaysWhy() {
        var noDNS = env
        noDNS.physicalDNS = ["127.0.0.1", "https://dns.example/dns-query"]
        let plan = WildcardPlanner.plan(bypassConfig(), env: noDNS)
        XCTAssertTrue(plan.specs.isEmpty)
        XCTAssertEqual(Set(plan.skipped.keys), ["us5.datadoghq.com", "svc.example.com"])

        var c = bypassConfig()
        c.routingMode = .vpnOnly
        var noVPN = env
        noVPN.vpnGateway = nil
        XCTAssertEqual(WildcardPlanner.plan(c, env: noVPN).skipped["corp.example.net"], "its route is not up")
    }

    func testCustomModeFollowsTheFirstMatchingRuleAndSkipsProxies() {
        var c = Config()
        c.routingMode = .custom
        c.schemaVersion = 2
        let direct = Route(name: "Direct", egress: .direct)
        let proxy = Route(name: "Proxy", egress: .proxySOCKS5, proxyHost: "p", proxyPort: 1080)
        let primary = Route(name: "VPN", egress: .vpnDefault)
        let pinned = Route(name: "Lab", egress: .vpnDefault, vpnSelector: VPNSelector(kind: .interface, interfaceName: "utun7"))
        c.routes = [direct, proxy, primary, pinned]
        c.rules = [
            Rule(matchType: .suffix, pattern: "proxied.example.com", routeId: proxy.id, order: 0),
            Rule(matchType: .suffix, pattern: "*.direct.example.com", routeId: direct.id, order: 1),
            Rule(matchType: .suffix, pattern: "direct.example.com", routeId: pinned.id, order: 2),  // shadowed by order 1
            Rule(matchType: .suffix, pattern: "lab.example.com", routeId: pinned.id, order: 3),
            Rule(matchType: .suffix, pattern: "vpn.example.com", routeId: primary.id, order: 4),
        ]
        var e = env
        e.pinnedGateway = { $0.id == pinned.id ? "iface:utun7" : nil }
        e.dnsForInterface = { $0 == "utun7" ? ["10.7.0.53"] : [] }
        XCTAssertEqual(WildcardPlanner.configuredSuffixes(c), ["direct.example.com", "lab.example.com"])
        XCTAssertEqual(WildcardPlanner.plan(c, env: e).specs, [
            WildcardSpec(suffix: "direct.example.com", gateway: "192.168.10.1", upstream: ["192.168.10.1"], interface: "en0"),
            WildcardSpec(suffix: "lab.example.com", gateway: "iface:utun7", upstream: ["10.7.0.53"], interface: "utun7", intoTunnel: true),
        ])
    }

    /// First match wins: a wildcard below a suffix an earlier rule claims would catch its
    /// names first through a more specific resolver file, so it is left out. The earlier rule
    /// claims whatever its route, a proxy too, but only while the rule and its route are on.
    func testAWildcardBelowAnEarlierRulesSuffixIsLeftOut() {
        var c = Config()
        c.routingMode = .custom
        c.schemaVersion = 2
        let direct = Route(name: "Direct", egress: .direct)
        let proxy = Route(name: "Proxy", egress: .proxySOCKS5, proxyHost: "p", proxyPort: 1080)
        var off = Route(name: "Off", egress: .direct)
        off.enabled = false
        let pinned = Route(name: "Lab", egress: .vpnDefault, vpnSelector: VPNSelector(kind: .interface, interfaceName: "utun7"))
        c.routes = [direct, proxy, off, pinned]
        var disabled = Rule(matchType: .suffix, pattern: "free.example.org", routeId: proxy.id, order: 2)
        disabled.enabled = false
        c.rules = [
            Rule(matchType: .suffix, pattern: "example.com", routeId: proxy.id, order: 0),
            Rule(matchType: .suffix, pattern: "*.api.example.com", routeId: direct.id, order: 1),
            disabled,
            Rule(matchType: .suffix, pattern: "x.free.example.org", routeId: direct.id, order: 3),
            Rule(matchType: .suffix, pattern: "corp.example.net", routeId: off.id, order: 4),
            Rule(matchType: .suffix, pattern: "git.corp.example.net", routeId: direct.id, order: 5),
            Rule(matchType: .suffix, pattern: "lab.example.net", routeId: direct.id, order: 6),
            Rule(matchType: .suffix, pattern: "a.lab.example.net", routeId: pinned.id, order: 7),
        ]
        XCTAssertEqual(WildcardPlanner.configuredSuffixes(c), ["x.free.example.org", "git.corp.example.net", "lab.example.net"])
    }

    /// First match wins for names a later wildcard covers too: an earlier exact rule (the apex
    /// or a deeper name, from a domain rule or a service) and an earlier narrower suffix are
    /// excluded from the wildcard's spec, so the helper learns no route for them.
    func testNamesAnEarlierRuleClaimsAreExcludedFromALaterWildcard() {
        var c = Config()
        c.routingMode = .custom
        c.schemaVersion = 2
        let direct = Route(name: "Direct", egress: .direct)
        let proxy = Route(name: "Proxy", egress: .proxySOCKS5, proxyHost: "p", proxyPort: 1080)
        c.routes = [direct, proxy]
        c.services = [ServiceEntry(id: "svc", name: "Svc", enabled: true, domains: ["login.example.com"], ipRanges: [])]
        c.rules = [
            Rule(matchType: .domain, pattern: "example.com", routeId: proxy.id, order: 0),
            Rule(matchType: .domain, pattern: "Api.Example.com", routeId: proxy.id, order: 1),
            Rule(matchType: .service, pattern: "svc", routeId: proxy.id, order: 2),
            Rule(matchType: .suffix, pattern: "eu.example.com", routeId: proxy.id, order: 3),
            Rule(matchType: .domain, pattern: "elsewhere.org", routeId: proxy.id, order: 4),
            Rule(matchType: .suffix, pattern: "*.example.com", routeId: direct.id, order: 5),
            Rule(matchType: .domain, pattern: "late.example.com", routeId: proxy.id, order: 6),
        ]
        let specs = WildcardPlanner.plan(c, env: env).specs
        XCTAssertEqual(specs.map(\.suffix), ["example.com"])
        XCTAssertEqual(specs.first?.excluded, ["example.com", "api.example.com", "login.example.com", "*.eu.example.com"])
        XCTAssertEqual(specs.first.flatMap { WildcardSpec(dictionary: $0.dictionary) }, specs.first)
    }

    /// Around the VPN, the physical interface's servers as macOS has them now, not the ones
    /// found at launch; the Settings fallback only when it has none.
    func testThePhysicalDNSIsTheCurrentNetworks() {
        let resolvers = ScutilDNS.parse("""
            DNS configuration (for scoped queries)

            resolver #1
              nameserver[0] : 192.168.50.1
              nameserver[1] : 127.0.0.1
              if_index : 14 (en0)

            resolver #2
              nameserver[0] : 10.20.0.53
              if_index : 22 (utun4)
            """)
        XCTAssertEqual(WildcardPlanner.physicalDNS(interface: "en0", resolvers: resolvers, fallback: ["1.1.1.1"]), ["192.168.50.1"])
        XCTAssertEqual(WildcardPlanner.physicalDNS(interface: "en7", resolvers: resolvers, fallback: ["1.1.1.1", "dns.example"]), ["1.1.1.1"])
        XCTAssertEqual(WildcardPlanner.physicalDNS(interface: nil, resolvers: resolvers, fallback: ["8.8.8.8"]), ["8.8.8.8"])
    }

    /// Tailscale with "Use Tailscale DNS" scopes 100.100.100.100 to the physical interface
    /// too, and publishes it as the default resolver with no interface. It answers only inside
    /// Tailscale's tunnel: asked over a socket bound to en8 or a VPN's utun, every lookup under
    /// the wildcard hung (2026-12-12, a split VPN with no DNS of its own up). Around the VPN the
    /// Settings fallback is asked instead; into a tunnel with no DNS of its own the wildcard is
    /// left out, so its names resolve as they would without it.
    func testMagicDNSIsNeverAWildcardUpstream() {
        let resolvers = ScutilDNS.parse("""
            DNS configuration (for scoped queries)

            resolver #1
              nameserver[0] : 100.100.100.100
              if_index : 13 (en8)

            resolver #2
              nameserver[0] : 192.168.10.102
              nameserver[1] : 192.168.10.1
              if_index : 17 (en0)

            resolver #3
              nameserver[0] : 100.100.100.100
              if_index : 38 (utun4)
            """)
        XCTAssertEqual(WildcardPlanner.physicalDNS(interface: "en8", resolvers: resolvers, fallback: ["1.1.1.1", "8.8.8.8"]),
                       ["1.1.1.1", "8.8.8.8"])
        XCTAssertEqual(WildcardPlanner.physicalDNS(interface: "en0", resolvers: resolvers, fallback: ["1.1.1.1"]),
                       ["192.168.10.102", "192.168.10.1"])

        var tailscaleEverywhere = env
        tailscaleEverywhere.physicalDNS = [ProtectedDestinations.magicDNS]
        tailscaleEverywhere.vpnDNS = [ProtectedDestinations.magicDNS]
        XCTAssertEqual(WildcardPlanner.plan(bypassConfig(), env: tailscaleEverywhere).specs, [])
        var c = bypassConfig()
        c.routingMode = .vpnOnly
        let plan = WildcardPlanner.plan(c, env: tailscaleEverywhere)
        XCTAssertEqual(plan.specs, [])
        XCTAssertEqual(plan.skipped["corp.example.net"], "no DNS server is known for utun4")
    }

    func testTheGuardExcludesOurGatewaysDNSServersAndVPNOnlyRanges() {
        var c = bypassConfig()
        c.inverseDomains.append(DomainEntry(domain: "34.200.0.0/16", isCIDR: true))
        let plan = WildcardPlanner.plan(c, env: env)
        let g = WildcardPlanner.safetyGuard(c, env: env, specs: plan.specs)
        XCTAssertEqual(g.refusal(for: "34.200.1.1"), .insideExcludedRange)
        var publicDNS = env
        publicDNS.physicalDNS = ["9.9.9.9"]
        let g2 = WildcardPlanner.safetyGuard(c, env: publicDNS, specs: WildcardPlanner.plan(c, env: publicDNS).specs)
        XCTAssertEqual(g2.refusal(for: "9.9.9.9"), .excludedHost, "a zone must not move our own DNS server")
    }
}

// MARK: - Ledger

final class WildcardLedgerTests: XCTestCase {

    func testExpiresAfterADayUnseenUnlessConnected() {
        var ledger = WildcardLedger()
        let now = Date()
        ledger.record("34.1.1.1", suffix: "example.com", at: now.addingTimeInterval(-25 * 3600))
        ledger.record("34.2.2.2", suffix: "example.com", at: now.addingTimeInterval(-25 * 3600))
        ledger.record("34.3.3.3", suffix: "example.com", at: now.addingTimeInterval(-23 * 3600))
        let expired = ledger.expired(at: now, openPeers: ["34.2.2.2"])
        XCTAssertEqual(expired.map(\.ip), ["34.1.1.1"], "a day unseen expires; an open connection or a recent lookup keeps it")

        ledger.record("34.1.1.1", suffix: "example.com", at: now)
        XCTAssertTrue(ledger.expired(at: now, openPeers: []).map(\.ip) == ["34.2.2.2"], "a new lookup restarts the clock")
    }

    func testForgetsWildcardsThatAreGone() {
        var ledger = WildcardLedger()
        ledger.record("34.1.1.1", suffix: "a.com", at: Date())
        ledger.record("34.2.2.2", suffix: "b.com", at: Date())
        XCTAssertEqual(ledger.addresses(for: ["a.com"]), ["34.1.1.1"])
        XCTAssertTrue(ledger.keep(only: ["b.com"]))
        XCTAssertFalse(ledger.keep(only: ["b.com"]))
        ledger.remove("34.2.2.2", suffix: "b.com")
        XCTAssertTrue(ledger.seen.isEmpty)
    }

    func testSurvivesARestartOwnerOnly() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wildcard-ledger-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("wildcard-routes.json")
        var ledger = WildcardLedger()
        ledger.record("34.1.1.1", suffix: "example.com", at: Date(timeIntervalSince1970: 1_800_000_000))
        try ledger.save(to: url)
        XCTAssertEqual(WildcardLedger.load(from: url), ledger)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertEqual(WildcardLedger.load(from: dir.appendingPathComponent("missing.json")), WildcardLedger())
    }
}

// MARK: - System outputs

final class WildcardSystemOutputTests: XCTestCase {

    private let scutil = """
    DNS configuration

    resolver #1
      search domain[0] : lan
      nameserver[0] : 192.168.10.1
      if_index : 11 (en0)
      flags    : Request A records
      reach    : 0x00020002 (Reachable,Directly Reachable Address)

    resolver #2
      domain   : eu.example.com
      nameserver[0] : 10.9.0.53
      flags    : Request A records

    resolver #3
      domain   : example.com
      nameserver[0] : 127.0.0.1
      port     : 53530
      flags    : Request A records, Request AAAA records
      order    : 1

    resolver #4
      domain   : corp.example.net
      nameserver[0] : 10.20.0.53
      nameserver[1] : 10.20.0.54
      if_index : 24 (utun4)

    DNS configuration (for scoped queries)

    resolver #1
      search domain[0] : lan
      nameserver[0] : 192.168.10.1
      if_index : 11 (en0)

    resolver #2
      nameserver[0] : 10.20.0.53
      if_index : 24 (utun4)
    """

    func testParsesBothSections() {
        let r = ScutilDNS.parse(scutil)
        XCTAssertEqual(r.count, 6)
        XCTAssertEqual(r[2].domain, "example.com")
        XCTAssertTrue(r[2].isWildcardForwarder)
        XCTAssertEqual(r[3].nameservers, ["10.20.0.53", "10.20.0.54"])
        XCTAssertEqual(r[3].interface, "utun4")
        XCTAssertTrue(r[5].scoped)
        XCTAssertFalse(r[0].scoped)
    }

    func testFindsATunnelsServers() {
        let r = ScutilDNS.parse(scutil)
        XCTAssertEqual(ScutilDNS.nameservers(forInterface: "utun4", in: r), ["10.20.0.53", "10.20.0.54"])
        XCTAssertEqual(ScutilDNS.nameservers(forInterface: "en0", in: r), ["192.168.10.1"])
    }

    func testFindsAMoreSpecificResolverThatHidesPartOfAWildcard() {
        let r = ScutilDNS.parse(scutil)
        XCTAssertEqual(ScutilDNS.shadowing("example.com", in: r), ["eu.example.com"])
        XCTAssertEqual(ScutilDNS.shadowing("eu.example.com", in: r), [], "an equal or broader one is not more specific")
        XCTAssertEqual(ScutilDNS.shadowing("example.net", in: r), ["corp.example.net"])
    }

    /// Tailscale with `*.example-tailnet.ts.net` and `*.ts.net` on the Bypass list: our files
    /// (order 1) and Tailscale's supplemental resolver for the tailnet, written with a trailing
    /// dot (order 101001). macOS sends tailnet names to our file, so nothing is hidden.
    private let tailscaleScutil = """
    DNS configuration

    resolver #1
      search domain[0] : example-tailnet.ts.net
      nameserver[0] : 192.168.10.1
      if_index : 11 (en0)
      flags    : Request A records
      reach    : 0x00020002 (Reachable,Directly Reachable Address)
      order    : 200000

    resolver #2
      domain   : example-tailnet.ts.net
      nameserver[0] : 127.0.0.1
      port     : 53530
      flags    : Request A records, Request AAAA records
      reach    : 0x00030002 (Reachable,Local Address,Directly Reachable Address)
      order    : 1

    resolver #3
      domain   : ts.net
      nameserver[0] : 127.0.0.1
      port     : 53530
      flags    : Request A records, Request AAAA records
      reach    : 0x00030002 (Reachable,Local Address,Directly Reachable Address)
      order    : 1

    resolver #4
      domain   : example-tailnet.ts.net.
      nameserver[0] : 100.100.100.100
      nameserver[1] : fd7a:115c:a1e0::53
      if_index : 24 (utun10)
      flags    : Supplemental, Request A records, Request AAAA records
      reach    : 0x00000003 (Reachable,Transient Connection)
      order    : 101001

    DNS configuration (for scoped queries)

    resolver #1
      search domain[0] : example-tailnet.ts.net
      nameserver[0] : 192.168.10.1
      if_index : 11 (en0)
      flags    : Scoped, Request A records

    resolver #2
      domain   : example-tailnet.ts.net.
      nameserver[0] : 100.100.100.100
      if_index : 24 (utun10)
      flags    : Scoped, Supplemental, Request A records
    """

    func testReadsADomainWithoutItsTrailingDotAndTheOrder() {
        let r = ScutilDNS.parse(tailscaleScutil)
        XCTAssertEqual(r[3].domain, "example-tailnet.ts.net")
        XCTAssertEqual(r[3].order, 101001)
        XCTAssertEqual(r[1].order, 1)
        XCTAssertNil(r[5].order)
    }

    func testOurOwnFileForTheSameDomainOutranksTailscalesResolver() {
        let r = ScutilDNS.parse(tailscaleScutil)
        XCTAssertEqual(ScutilDNS.shadowing("example-tailnet.ts.net", in: r), [], "the same domain with a trailing dot is not narrower")
        XCTAssertEqual(ScutilDNS.shadowing("ts.net", in: r), [], "our file for the tailnet comes first, so its names reach us")
    }

    func testAForeignResolverStillHidesPartOfAWildcard() {
        func resolvers(_ extra: String) -> [ScutilDNS.Resolver] {
            ScutilDNS.parse("""
            DNS configuration

            resolver #1
              domain   : example.com
              nameserver[0] : 127.0.0.1
              port     : 53530
              order    : 1

            resolver #2
              domain   : eu.example.com
              nameserver[0] : 10.9.0.53
              order    : 101000
            \(extra)
            """)
        }
        XCTAssertEqual(ScutilDNS.shadowing("example.com", in: resolvers("")), ["eu.example.com"], "no file of ours for it")
        let worse = """

            resolver #3
              domain   : eu.example.com
              nameserver[0] : 127.0.0.1
              port     : 53530
              order    : 200000
            """
        XCTAssertEqual(ScutilDNS.shadowing("example.com", in: resolvers(worse)), ["eu.example.com"], "ours for it comes after the foreign one")
        let unknown = """

            resolver #3
              domain   : eu.example.com
              nameserver[0] : 127.0.0.1
              port     : 53530
            """
        XCTAssertEqual(ScutilDNS.shadowing("example.com", in: resolvers(unknown)), ["eu.example.com"], "no order: we cannot say ours comes first")
        let narrower = """

            resolver #3
              domain   : x.eu.example.com
              nameserver[0] : 127.0.0.1
              port     : 53530
              order    : 1
            """
        XCTAssertEqual(ScutilDNS.shadowing("example.com", in: resolvers(narrower)), ["eu.example.com"], "ours covers only part of it")
        let dotted = """

            resolver #3
              domain   : EU.Example.com.
              nameserver[0] : 10.9.0.54
              order    : 101001
            """
        XCTAssertEqual(ScutilDNS.shadowing("example.com", in: resolvers(dotted)), ["eu.example.com"], "each domain once, however written")
        let sameDomain = """

            resolver #3
              domain   : example.com.
              nameserver[0] : 10.9.0.54
              order    : 101001
            """
        XCTAssertEqual(ScutilDNS.shadowing("example.com", in: resolvers(sameDomain)), ["eu.example.com"], "the wildcard's own domain with a dot is not narrower")
    }

    /// On a VPN connect the resolver list is read before the helper writes its files, so the
    /// list has Tailscale's resolver for the tailnet and none of ours.
    private let tailscaleBeforeOurFiles = """
    DNS configuration

    resolver #1
      nameserver[0] : 192.168.10.1
      if_index : 11 (en0)
      order    : 200000

    resolver #2
      domain   : example-tailnet.ts.net.
      nameserver[0] : 100.100.100.100
      if_index : 24 (utun10)
      flags    : Supplemental, Request A records, Request AAAA records
      order    : 100801
    """

    private func spec(_ suffix: String) -> WildcardSpec {
        WildcardSpec(suffix: suffix, gateway: "192.168.10.1", upstream: ["192.168.10.1"], interface: "en0")
    }

    func testSuffixesTheHelperServesCountAsOursBeforeTheirFilesAreListed() {
        let before = ScutilDNS.parse(tailscaleBeforeOurFiles)
        let specs = [spec("ts.net"), spec("example-tailnet.ts.net")]
        let first = WildcardEngine.shadowWarnings(specs: specs, served: ["ts.net", "example-tailnet.ts.net"],
                                                  resolvers: before, warned: [:])
        XCTAssertTrue(first.log.isEmpty, "the helper serves the tailnet, so its names reach us")
        XCTAssertEqual(first.warned, [:])

        // The next pass reads the list with our files in it: still nothing, and no flap.
        let after = ScutilDNS.parse(tailscaleScutil)
        let second = WildcardEngine.shadowWarnings(specs: specs, served: ["ts.net", "example-tailnet.ts.net"],
                                                   resolvers: after, warned: first.warned)
        XCTAssertTrue(second.log.isEmpty)
        XCTAssertEqual(second.warned, [:])
    }

    func testASuffixTheHelperDoesNotServeStillWarnsWhenHidden() {
        let before = ScutilDNS.parse(tailscaleBeforeOurFiles)
        let specs = [spec("ts.net"), spec("example-tailnet.ts.net")]
        // The tailnet's file is another program's, so the helper reports it unserved.
        let pass = WildcardEngine.shadowWarnings(specs: specs, served: ["ts.net"], resolvers: before, warned: [:])
        XCTAssertEqual(pass.log.map(\.suffix), ["ts.net"])
        XCTAssertEqual(pass.log.map(\.hidden), [["example-tailnet.ts.net"]])
        // Said once: the same layout on the next pass logs nothing more.
        let again = WildcardEngine.shadowWarnings(specs: specs, served: ["ts.net"], resolvers: before, warned: pass.warned)
        XCTAssertTrue(again.log.isEmpty)
        XCTAssertEqual(again.warned, pass.warned)
    }

    func testAForeignResolverUnderAServedWildcardStillWarns() {
        let r = ScutilDNS.parse("""
        DNS configuration

        resolver #1
          domain   : eu.example.com
          nameserver[0] : 10.9.0.53
          order    : 101000

        resolver #2
          domain   : corp.example.com
          nameserver[0] : 10.9.0.54
        """)
        let pass = WildcardEngine.shadowWarnings(specs: [spec("example.com")], served: ["example.com"], resolvers: r, warned: [:])
        XCTAssertEqual(pass.log.map(\.suffix), ["example.com"])
        XCTAssertEqual(pass.log.map(\.hidden), [["corp.example.com", "eu.example.com"]], "no served file for either")
        XCTAssertEqual(ScutilDNS.shadowing("example.com", in: r, served: ["example.com", "eu.example.com", "corp.example.com"]),
                       ["corp.example.com"], "ours for eu comes first; corp has no order, so we cannot say ours does")
    }

    func testAPassWithNothingToCheckKeepsWhatWasWarned() {
        let warned = ["example.com": ["eu.example.com"]]
        let pass = WildcardEngine.shadowWarnings(specs: [], served: [], resolvers: [], warned: warned)
        XCTAssertTrue(pass.log.isEmpty)
        XCTAssertEqual(pass.warned, warned)
    }

    func testReadsEstablishedTCPPeers() {
        let netstat = """
        Active Internet connections (including servers)
        Proto Recv-Q Send-Q  Local Address          Foreign Address        (state)
        tcp4       0      0  192.168.10.11.52314    34.149.66.165.443      ESTABLISHED
        tcp4       0      0  192.168.10.11.52315    34.149.66.166.443      TIME_WAIT
        tcp6       0      0  fe80::1%lo0.1024       fe80::1%lo0.1025       ESTABLISHED
        tcp46      0      0  *.22                   *.*                    LISTEN
        """
        XCTAssertEqual(OpenTCPPeers.parse(netstat), ["34.149.66.165"])
    }
}

// MARK: - Learned routes through an apply

@MainActor
final class LearnedWildcardRouteTests: XCTestCase {

    private var savedConfig = Config()

    private var savedKernelTable: (() -> [RouteKernel.KernelRoute]?)?

    override func setUp() {
        super.setUp()
        let rm = RouteManager.shared
        // A routing table where every stray waiting still has its route of ours through its
        // gateway (a stray with no route left is forgotten, not deleted); a test that needs
        // another table sets its own.
        let engine = rm.wildcards
        savedKernelTable = engine.kernelTable
        engine.kernelTable = { [weak engine] in
            (engine?.pendingStraysForTests ?? [:]).compactMap { ip, gw in
                guard let d = WildcardIPv4.parse(ip), let g = WildcardIPv4.parse(gw) else { return nil }
                return RouteKernel.KernelRoute(destination: d, prefix: nil, gatewayAddress: g,
                                               gatewayInterfaceIndex: nil, flags: RTF_PROTO1 | RTF_HOST)
            }
        }
        savedConfig = rm.config
        rm.config.manageHostsFile = false
        // The wildcard stays configured, so an engine pass the commit starts keeps its routes.
        rm.config.routingMode = .bypass
        rm.config.domains = [DomainEntry(domain: "*.example.com")]
        rm.activeRoutes = []
    }

    override func tearDown() {
        let rm = RouteManager.shared
        if let savedKernelTable { rm.wildcards.kernelTable = savedKernelTable }
        rm.removeRoutesBatchOverrideForTests = nil
        rm.isVPNConnected = false
        rm.activeRoutes = []
        rm.config = savedConfig
        super.tearDown()
    }

    /// An apply knows only the listed entries. It must neither delete a learned route as stale
    /// nor drop it from the model, including one whose address a listed entry used to share.
    func testAnApplyKeepsLearnedRoutes() async {
        let rm = RouteManager.shared
        var removed: [String] = []
        rm.removeRoutesBatchOverrideForTests = { dests in
            removed += dests
            return (dests.count, 0, [], nil)
        }
        rm.activeRoutes = [
            .init(destination: "34.1.1.1", gateway: "192.168.10.1", source: "old.example.org", timestamp: Date()),
            .init(destination: "34.9.9.9", gateway: "192.168.10.1", source: "gone.example.org", timestamp: Date()),
            .init(destination: "34.1.1.1", gateway: "192.168.10.1", source: "*.example.com", timestamp: Date()),
            .init(destination: "34.2.2.2", gateway: "192.168.10.1", source: "*.example.com", timestamp: Date()),
        ]
        let routes: [(destination: String, gateway: String, isNetwork: Bool, source: String)] = [
            (destination: "34.5.5.5", gateway: "192.168.10.1", isNetwork: false, source: "new.example.org"),
        ]
        let committed = await rm.commitAppliedRoutes(
            routesToAdd: routes,
            allSourceEntries: routes.map { (destination: $0.destination, gateway: $0.gateway, source: $0.source) },
            batchFailedDests: [], epoch: rm.routeEpochForTests, logLabel: "")
        XCTAssertTrue(committed)
        XCTAssertEqual(removed, ["34.9.9.9"], "only the listed entry nobody wants any more leaves the kernel")
        XCTAssertEqual(Set(rm.activeRoutes.map { "\($0.source)|\($0.destination)" }),
                       ["new.example.org|34.5.5.5", "*.example.com|34.1.1.1", "*.example.com|34.2.2.2"])
    }

    func testLearnedRoutesAreTellable() {
        XCTAssertTrue(RouteManager.isLearnedWildcardRoute(.init(destination: "34.1.1.1", gateway: "g", source: "*.example.com", timestamp: Date())))
        XCTAssertFalse(RouteManager.isLearnedWildcardRoute(.init(destination: "34.1.1.1", gateway: "g", source: "example.com", timestamp: Date())))
    }

    /// The engine records what the helper drained as ActiveRoutes under the wildcard.
    func testDrainedRoutesJoinActiveRoutesUnderTheirWildcard() async {
        let rm = RouteManager.shared
        let engine = rm.wildcards
        // An apply has committed in the test above or not; the engine must be live to record.
        engine.routesApplied()
        engine.record([LearnedWildcardRoute(ip: "34.7.7.7", suffix: "example.com", gateway: "192.168.10.1"),
                       LearnedWildcardRoute(ip: "34.7.7.7", suffix: "example.com", gateway: "192.168.10.1")])
        XCTAssertEqual(rm.activeRoutes.filter { $0.destination == "34.7.7.7" }.map(\.source), ["*.example.com"])
        XCTAssertNotNil(engine.ledger.seen["example.com"]?["34.7.7.7"])
        engine.record([LearnedWildcardRoute(ip: "34.7.7.7", suffix: "example.com", gateway: "iface:utun4")])
        XCTAssertEqual(rm.activeRoutes.filter { $0.destination == "34.7.7.7" }.map(\.gateway), ["iface:utun4"], "a new gateway replaces the old")
    }

    /// After a Remove All, drained routes no entry tracks are taken out. An address an add is
    /// still out for (listed or per-app) stays, and an entry that starts tracking one while the
    /// delete is out gets its route back.
    func testStraysKeepAddsStillOutAndRestoreAnOwnerThatJoinsDuringTheDelete() async {
        let rm = RouteManager.shared
        let engine = rm.wildcards
        await engine.routesCleared()
        XCTAssertTrue(engine.suspended)
        defer {
            rm.pendingKernelAdds = []
            rm.pendingAppKernelAdds = [:]
            rm.recentAppDeletes = [:]
            rm.reconcileTableForTests = nil
            rm.addRoutesBatchOverrideForTests = nil
        }
        rm.pendingKernelAdds = ["34.3.3.1"]
        rm.pendingAppKernelAdds = ["34.3.3.2": "192.168.10.1"]
        var removed: [String] = []
        var added: [String] = []
        let deleted = expectation(description: "the stray delete ran")
        rm.removeRoutesBatchOverrideForTests = { dests in
            removed += dests
            // A listed entry starts relying on the address while the first delete is out.
            if dests.contains("34.3.3.3") {
                rm.activeRoutes.append(.init(destination: "34.3.3.3", gateway: "192.168.10.1", source: "late.example.org", timestamp: Date()))
                deleted.fulfill()
            }
            return (dests.count, 0, [], nil)
        }
        rm.reconcileTableForTests = { [] }
        rm.addRoutesBatchOverrideForTests = { batch in
            added += batch.map(\.destination)
            return (batch.count, 0, [], nil)
        }
        engine.record(["34.3.3.1", "34.3.3.2", "34.3.3.3"].map {
            LearnedWildcardRoute(ip: $0, suffix: "example.com", gateway: "192.168.10.1")
        })
        await fulfillment(of: [deleted], timeout: 5)
        for _ in 0..<50 where added.isEmpty {
            await Task.yield()
            await rm.appDeleteRestore?.value
        }
        XCTAssertEqual(removed, ["34.3.3.3"], "an address an add is still out for was taken out")
        XCTAssertEqual(added, ["34.3.3.3"], "the owner that joined during the delete lost its route")
        XCTAssertEqual(engine.pendingStrayCount, 2, "a stray an add still out holds left the queue before the add ended")
        // Both adds fail: the route may be ours again, so the strays they held go now.
        rm.pendingKernelAdds = []
        rm.pendingAppKernelAdds = [:]
        await engine.strayRemovalForTests?.value
        XCTAssertEqual(Set(removed), ["34.3.3.1", "34.3.3.2", "34.3.3.3"])
        XCTAssertEqual(engine.pendingStrayCount, 0)
        XCTAssertTrue(rm.activeRoutes.filter { $0.source == "*.example.com" }.isEmpty, "a stray was adopted")
    }

    /// A VPN connects whose own gateway a wildcard learned before: that route goes, the others stay.
    func testALearnedRouteToTheVPNGatewayGoes() async {
        let rm = RouteManager.shared
        let engine = rm.wildcards
        let saved = (rm.vpnGateway, rm.defaultRouteGateway, rm.config, rm.activeRoutes)
        defer { (rm.vpnGateway, rm.defaultRouteGateway, rm.config, rm.activeRoutes) = saved; rm.recentAppDeletes = [:] }
        rm.config = RouteManager.Config()
        rm.config.domains = [DomainEntry(domain: "*.example.com")]
        rm.activeRoutes = ["34.6.6.1", "34.6.6.2"].map {
            .init(destination: $0, gateway: "192.168.10.1", source: "*.example.com", timestamp: Date())
        }
        var removed: [String] = []
        rm.removeRoutesBatchOverrideForTests = { dests in
            removed += dests
            return (dests.count, 0, [], nil)
        }
        await engine.routesCleared()
        await engine.syncForTests()
        await engine.strayRemovalForTests?.value
        XCTAssertEqual(removed, [])
        rm.vpnGateway = "34.6.6.1"
        await engine.syncForTests()
        await engine.strayRemovalForTests?.value
        XCTAssertEqual(removed, ["34.6.6.1"])
        XCTAssertEqual(rm.activeRoutes.map(\.destination), ["34.6.6.2"])
    }

    /// Stray removal decides under the route-operation gate, which every listed apply and
    /// per-app add holds: while another operation has it, nothing is removed, and an add that
    /// operation left pending keeps its address once the gate is free.
    func testStrayRemovalWaitsForTheRouteGate() async {
        let rm = RouteManager.shared
        let engine = rm.wildcards
        await engine.routesCleared()
        defer { rm.pendingAppKernelAdds = [:]; rm.recentAppDeletes = [:] }
        var removed: [String] = []
        rm.removeRoutesBatchOverrideForTests = { dests in
            removed += dests
            return (dests.count, 0, [], nil)
        }
        XCTAssertTrue(rm.acquireRouteOperation(), "the gate was free")
        engine.record(["34.4.4.1", "34.4.4.2"].map {
            LearnedWildcardRoute(ip: $0, suffix: "example.com", gateway: "192.168.10.1")
        })
        // Longer than two of the worker's 250 ms retries, so one that fell through would show.
        try? await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertTrue(removed.isEmpty, "a stray was removed under another operation's gate")
        // The operation holding the gate put a per-app add out for one of them.
        rm.pendingAppKernelAdds = ["34.4.4.2": "192.168.10.1"]
        rm.releaseRouteOperation()
        for _ in 0..<200 where removed.isEmpty { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(removed, ["34.4.4.1"])
        // The add commits: the address is its owner's, and the stray leaves the queue.
        rm.activeRoutes.append(.init(destination: "34.4.4.2", gateway: "192.168.10.1", source: "app:test", timestamp: Date()))
        rm.pendingAppKernelAdds = [:]
        await engine.strayRemovalForTests?.value
        XCTAssertEqual(removed, ["34.4.4.1"])
        XCTAssertEqual(engine.pendingStrayCount, 0)
        XCTAssertFalse(rm.isApplyingRoutes, "the stray removal kept the gate")
    }

    /// Quit does not wait for the stray task. Strays still waiting for the gate when it begins
    /// go in one call the quit waits for, and the task then finds nothing left to send.
    func testQuitSendsTheStraysStillWaiting() async {
        let rm = RouteManager.shared
        let engine = rm.wildcards
        await engine.routesCleared()
        var calls: [[String]] = []
        rm.removeRoutesBatchOverrideForTests = { dests in
            calls.append(dests.sorted())
            return (dests.count, 0, [], nil)
        }
        XCTAssertTrue(rm.acquireRouteOperation(), "the gate was free")
        defer {
            rm.resetShutdownStateForTests()
            rm.releaseRouteOperation()
            rm.recentAppDeletes = [:]
        }
        let ips = (1...40).map { "34.5.5.\($0)" }
        engine.record(ips.map { LearnedWildcardRoute(ip: $0, suffix: "example.com", gateway: "192.168.10.1") })
        rm.activeRoutes = [.init(destination: "34.5.5.40", gateway: "192.168.10.1", source: "kept.example.org", timestamp: Date())]
        // Longer than two of the worker's 250 ms retries, so one that fell through would show.
        try? await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertTrue(calls.isEmpty, "a stray was removed under another operation's gate")
        rm.beginShutdown()
        await engine.removeStraysForQuit()
        XCTAssertEqual(calls, [ips.dropLast().sorted()], "the quit did not send every stray left, in one call")
        await engine.strayRemovalForTests?.value
        XCTAssertEqual(calls.count, 1, "the stray task sent something again")
    }

    /// A delete the worker sent before the quit and that fails late is still tried again
    /// before the quit's sweep returns: the sweep waits for the worker's batch in flight.
    func testQuitWaitsForTheWorkersFailedDeleteToBeRetried() async {
        let rm = RouteManager.shared
        let engine = rm.wildcards
        await engine.routesCleared()
        defer { rm.resetShutdownStateForTests(); rm.recentAppDeletes = [:] }
        var calls: [[String]] = []
        rm.removeRoutesBatchOverrideForTests = { dests in
            calls.append(dests.sorted())
            guard calls.count == 1 else { return (dests.count, 0, [], nil) }
            // The worker's first batch answers late, and fails.
            try? await Task.sleep(nanoseconds: 300_000_000)
            return (0, dests.count, dests, "refused")
        }
        engine.record([LearnedWildcardRoute(ip: "34.7.8.1", suffix: "example.com", gateway: "192.168.10.1")])
        for _ in 0..<100 where calls.isEmpty { await Task.yield() }
        XCTAssertEqual(calls.count, 1, "the worker's batch was not in flight")
        rm.beginShutdown()
        await engine.removeStraysForQuit()
        XCTAssertEqual(calls, [["34.7.8.1"], ["34.7.8.1"]], "the quit returned before the failed delete was tried again")
        XCTAssertEqual(engine.pendingStrayCount, 0)
    }

    /// A stray's route of ours that now goes through another gateway was installed by a
    /// successor (a tunnel wildcard, say): a delete by destination would take it, so it stays.
    /// One through its own gateway is deleted; one with no host route left is forgotten (a delete
    /// could only take a route installed since the read). A delete still out is counted as
    /// pending.
    func testAStrayWhoseRouteMovedToAnotherGatewayIsLeftAlone() async {
        let rm = RouteManager.shared
        let engine = rm.wildcards
        await engine.routesCleared()
        let saved = engine.kernelTable
        defer { engine.kernelTable = saved; rm.recentAppDeletes = [:] }
        func ours(_ ip: String, _ gateway: String) -> RouteKernel.KernelRoute {
            RouteKernel.KernelRoute(destination: WildcardIPv4.parse(ip)!, prefix: nil,
                                    gatewayAddress: WildcardIPv4.parse(gateway)!,
                                    gatewayInterfaceIndex: nil, flags: RTF_PROTO1 | RTF_HOST)
        }
        engine.kernelTable = { [ours("34.9.9.1", "10.8.0.1"), ours("34.9.9.2", "192.168.10.1")] }
        var calls: [[String]] = []
        var pendingDuringDelete = -1
        rm.removeRoutesBatchOverrideForTests = { dests in
            calls.append(dests.sorted())
            pendingDuringDelete = engine.pendingStrayCount
            return (dests.count, 0, [], nil)
        }
        engine.record(["34.9.9.1", "34.9.9.2", "34.9.9.3"].map {
            LearnedWildcardRoute(ip: $0, suffix: "example.com", gateway: "192.168.10.1")
        })
        await engine.strayRemovalForTests?.value
        XCTAssertEqual(calls, [["34.9.9.2"]], "a successor's route through another gateway, or an absent one, was deleted")
        XCTAssertEqual(pendingDuringDelete, 1, "a delete still out was not counted as pending")
        XCTAssertEqual(engine.pendingStrayCount, 0)
    }

    /// With the routing table unreadable no gateway can be checked: the strays wait, and after
    /// `strayUnreadableLimit` failed reads in a row they are given up and reported, not deleted
    /// blind. A given-up address an add is still out for stays reported until the add commits.
    func testStraysWaitForAReadableTableAndAreGivenUpRatherThanDeletedBlind() async {
        let rm = RouteManager.shared
        let engine = rm.wildcards
        await engine.routesCleared()
        let saved = engine.kernelTable
        let savedLimit = WildcardEngine.strayUnreadableLimit
        defer {
            engine.kernelTable = saved
            WildcardEngine.strayUnreadableLimit = savedLimit
            rm.pendingKernelAdds = []
            rm.recentAppDeletes = [:]
        }
        engine.kernelTable = { nil }
        WildcardEngine.strayUnreadableLimit = 2
        var calls = 0
        rm.removeRoutesBatchOverrideForTests = { dests in
            calls += 1
            return (dests.count, 0, [], nil)
        }
        // 34.9.8.2 has a listed add still out when the strays are given up: it protects the
        // address from a delete but may fail, so the address is still reported.
        rm.pendingKernelAdds = ["34.9.8.2"]
        engine.record(["34.9.8.1", "34.9.8.2"].map { LearnedWildcardRoute(ip: $0, suffix: "example.com", gateway: "192.168.10.1") })
        await engine.strayRemovalForTests?.value
        XCTAssertEqual(calls, 0, "a stray was deleted with no gateway check")
        XCTAssertEqual(engine.pendingStrayCount, 0)
        XCTAssertEqual(engine.exhaustedStrayCount, 2, "a stray with only an add still out was dropped unreported")
        rm.pendingKernelAdds = []
        rm.activeRoutes = [.init(destination: "34.9.8.2", gateway: "192.168.10.1", source: "listed.example.org", timestamp: Date())]
        XCTAssertEqual(engine.exhaustedStrayCount, 1)
        // A listed add still out for the address protects it from a delete, but may fail:
        // the address stays reported until the add commits.
        rm.pendingKernelAdds = ["34.9.8.1"]
        XCTAssertEqual(engine.exhaustedStrayCount, 1)
        rm.activeRoutes = [.init(destination: "34.9.8.1", gateway: "192.168.10.1", source: "listed.example.org", timestamp: Date())]
        XCTAssertEqual(engine.exhaustedStrayCount, 0)
    }

    /// A stray given up earlier gets a last try at quit, when no successor exists; one a
    /// committed owner holds is left to it.
    func testQuitTriesTheStraysGivenUpEarlier() async {
        let rm = RouteManager.shared
        let engine = rm.wildcards
        await engine.routesCleared()
        let saved = engine.kernelTable
        let savedLimit = WildcardEngine.strayUnreadableLimit
        defer {
            engine.kernelTable = saved
            WildcardEngine.strayUnreadableLimit = savedLimit
            rm.resetShutdownStateForTests()
            rm.recentAppDeletes = [:]
        }
        engine.kernelTable = { nil }
        WildcardEngine.strayUnreadableLimit = 1
        var calls: [[String]] = []
        rm.removeRoutesBatchOverrideForTests = { dests in
            calls.append(dests.sorted())
            return (dests.count, 0, [], nil)
        }
        engine.record(["34.9.7.1", "34.9.7.2"].map { LearnedWildcardRoute(ip: $0, suffix: "example.com", gateway: "192.168.10.1") })
        await engine.strayRemovalForTests?.value
        XCTAssertTrue(calls.isEmpty)
        XCTAssertEqual(engine.exhaustedStrayCount, 2)
        rm.activeRoutes = [.init(destination: "34.9.7.2", gateway: "192.168.10.1", source: "listed.example.org", timestamp: Date())]
        // The table reads again by the quit (an unreadable one at quit: the next test).
        let left = RouteKernel.KernelRoute(destination: WildcardIPv4.parse("34.9.7.1")!, prefix: nil,
                                           gatewayAddress: WildcardIPv4.parse("192.168.10.1")!,
                                           gatewayInterfaceIndex: nil, flags: RTF_PROTO1 | RTF_HOST)
        engine.kernelTable = { [left] }
        rm.beginShutdown()
        await engine.removeStraysForQuit()
        XCTAssertEqual(calls, [["34.9.7.1"]], "a stray given up earlier was not tried at quit, or an owned one was")
        XCTAssertEqual(engine.exhaustedStrayCount, 0)
    }

    /// At quit with the routing table unreadable, nothing shows a route is still ours: only the
    /// guarded delete, which re-reads the table itself, goes ahead. A stray that would go by
    /// destination (here an interface route) is left for the next launch, never deleted blind.
    func testQuitWithAnUnreadableTableDeletesNothingByDestination() async {
        let rm = RouteManager.shared
        let engine = rm.wildcards
        await engine.routesCleared()
        let savedHelper = rm.appRoutes.helper
        let savedTable = engine.kernelTable
        let fake = FakeAppRoutesHelper()
        defer {
            rm.appRoutes.helper = savedHelper
            engine.kernelTable = savedTable
            rm.resetShutdownStateForTests()
            rm.recentAppDeletes = [:]
        }
        rm.appRoutes.helper = fake
        fake.ours = ["34.9.3.1": "192.168.10.1"]
        var byDestination: [[String]] = []
        rm.removeRoutesBatchOverrideForTests = { dests in
            byDestination.append(dests.sorted())
            return (dests.count, 0, [], nil)
        }
        // Queued under the gate, so the quit decides them.
        XCTAssertTrue(rm.acquireRouteOperation())
        engine.record([
            LearnedWildcardRoute(ip: "34.9.3.1", suffix: "example.com", gateway: "192.168.10.1"),
            LearnedWildcardRoute(ip: "34.9.3.2", suffix: "example.com", gateway: "iface:utun4"),
        ])
        engine.kernelTable = { nil }
        rm.beginShutdown()
        rm.releaseRouteOperation()
        await engine.removeStraysForQuit()
        XCTAssertEqual(fake.removes.map(\.ips), [["34.9.3.1"]], "the guarded delete did not go ahead at quit")
        XCTAssertTrue(byDestination.isEmpty, "a stray was deleted by destination with no table read")
        XCTAssertEqual(engine.exhaustedStrayCount, 1, "the interface stray was not reported as left")
        XCTAssertEqual(engine.pendingStrayCount, 0)
        // Leaves the shared engine clean: a committed owner takes the given-up address over.
        rm.activeRoutes.append(.init(destination: "34.9.3.2", gateway: "iface:utun4", source: "listed.example.org", timestamp: Date()))
        XCTAssertEqual(engine.exhaustedStrayCount, 0)
    }

    /// With the guarded per-app delete available, strays go through it, by gateway: one a
    /// running wildcard answered with since its last drain is kept and tried again, never
    /// deleted by destination. An interface route falls back to the delete by destination, and
    /// another program's untagged host route at the address drops the stray untouched.
    func testStraysGoThroughTheGuardedDeleteAndAKeptOneIsNotDeletedBlind() async {
        let rm = RouteManager.shared
        let engine = rm.wildcards
        await engine.routesCleared()
        let savedHelper = rm.appRoutes.helper
        let savedTable = engine.kernelTable
        let fake = FakeAppRoutesHelper()
        defer { rm.appRoutes.helper = savedHelper; engine.kernelTable = savedTable; rm.recentAppDeletes = [:] }
        rm.appRoutes.helper = fake
        fake.ours = ["34.9.6.1": "192.168.10.1", "34.9.6.2": "192.168.10.1"]
        // A wildcard answered with 34.9.6.2 since its last drain: kept on the first delete.
        fake.keepOnce = ["34.9.6.2"]
        let untagged = RouteKernel.KernelRoute(destination: WildcardIPv4.parse("34.9.6.4")!, prefix: nil,
                                               gatewayAddress: WildcardIPv4.parse("192.168.10.1")!,
                                               gatewayInterfaceIndex: nil, flags: RTF_HOST)
        // An interface route of ours (lo0 exists on every Mac, so its name resolves).
        let viaInterface = RouteKernel.KernelRoute(destination: WildcardIPv4.parse("34.9.6.3")!, prefix: nil,
                                                   gatewayAddress: nil, gatewayInterfaceIndex: UInt16(if_nametoindex("lo0")),
                                                   flags: RTF_PROTO1 | RTF_HOST)
        engine.kernelTable = { fake.table + [untagged, viaInterface] }
        var byDestination: [[String]] = []
        rm.removeRoutesBatchOverrideForTests = { dests in
            byDestination.append(dests.sorted())
            return (dests.count, 0, [], nil)
        }
        engine.record([
            LearnedWildcardRoute(ip: "34.9.6.1", suffix: "example.com", gateway: "192.168.10.1"),
            LearnedWildcardRoute(ip: "34.9.6.2", suffix: "example.com", gateway: "192.168.10.1"),
            LearnedWildcardRoute(ip: "34.9.6.3", suffix: "example.com", gateway: "iface:lo0"),
            LearnedWildcardRoute(ip: "34.9.6.4", suffix: "example.com", gateway: "192.168.10.1"),
        ])
        for _ in 0..<100 where engine.strayRemovalForTests != nil {
            await engine.strayRemovalForTests?.value
            await Task.yield()
        }
        XCTAssertEqual(fake.removes.map { $0.ips }, [["34.9.6.1", "34.9.6.2"], ["34.9.6.2"]],
                       "the guarded delete was not used, or the kept one was not tried again")
        XCTAssertEqual(fake.removes.map(\.gateway), ["192.168.10.1", "192.168.10.1"])
        XCTAssertEqual(byDestination, [["34.9.6.3"]], "only the interface route goes by destination")
        XCTAssertNil(fake.ours["34.9.6.2"])
        XCTAssertEqual(engine.pendingStrayCount, 0)
    }

    /// A stray the engine's plan would learn the same way (same wildcard, same gateway) may be a
    /// successor's route whose record a Remove All drain took: it is adopted, never deleted, on
    /// any delete path (here the delete by destination, as with an older helper or an `iface:`
    /// route). One with no route left is forgotten. A stray of another wildcard or through
    /// another gateway is deleted. While a Remove All still runs a match waits; once the engine
    /// is suspended (its plan cleared), a match is deleted like any other.
    func testAStrayThePlanWouldLearnTheSameWayIsAdoptedNotDeleted() async {
        let rm = RouteManager.shared
        let engine = rm.wildcards
        await engine.routesCleared()
        let saved = engine.kernelTable
        defer { engine.kernelTable = saved; rm.recentAppDeletes = [:] }
        func ours(_ ip: String, _ gateway: String) -> RouteKernel.KernelRoute {
            RouteKernel.KernelRoute(destination: WildcardIPv4.parse(ip)!, prefix: nil,
                                    gatewayAddress: WildcardIPv4.parse(gateway)!,
                                    gatewayInterfaceIndex: nil, flags: RTF_PROTO1 | RTF_HOST)
        }
        var table = [ours("34.9.5.1", "10.8.0.1"), ours("34.9.5.2", "10.8.0.1"), ours("34.9.5.3", "192.168.10.1"),
                     ours("34.9.5.9", "10.8.0.1")]
        engine.kernelTable = { table }
        var calls: [[String]] = []
        rm.removeRoutesBatchOverrideForTests = { dests in
            calls.append(dests.sorted())
            return (dests.count, 0, [], nil)
        }
        let tunnel = WildcardSpec(suffix: "example.com", gateway: "10.8.0.1", upstream: ["10.8.0.53"],
                                  interface: "utun4", intoTunnel: true)
        // Queued while suspended (a Remove All's drain), decided once the engine has resumed.
        XCTAssertTrue(rm.acquireRouteOperation())
        engine.record([
            LearnedWildcardRoute(ip: "34.9.5.1", suffix: "example.com", gateway: "10.8.0.1"),
            LearnedWildcardRoute(ip: "34.9.5.3", suffix: "example.com", gateway: "192.168.10.1"),
            LearnedWildcardRoute(ip: "34.9.5.4", suffix: "example.com", gateway: "10.8.0.1"),
            // One address, two wildcards: the plan still serves the first one.
            LearnedWildcardRoute(ip: "34.9.5.9", suffix: "example.com", gateway: "10.8.0.1"),
            LearnedWildcardRoute(ip: "34.9.5.9", suffix: "other.org", gateway: "10.8.0.1"),
        ])
        engine.resumeForTests(planned: [tunnel])
        rm.releaseRouteOperation()
        await engine.strayRemovalForTests?.value
        // Another wildcard's stray through the planned gateway: the next test.
        XCTAssertEqual(calls, [["34.9.5.3"]], "a route the plan learns the same way was deleted")
        XCTAssertEqual(rm.activeRoutes.filter { $0.source == "*.example.com" }.map(\.destination).sorted(), ["34.9.5.1", "34.9.5.9"],
                       "an address the plan learns under one of its wildcards was not adopted")
        XCTAssertFalse(rm.activeRoutes.contains { $0.source == "*.other.org" })
        XCTAssertEqual(rm.activeRoutes.first { $0.destination == "34.9.5.1" }?.gateway, "10.8.0.1")
        XCTAssertEqual(engine.pendingStrayCount, 0)
        XCTAssertEqual(engine.exhaustedStrayCount, 0)

        // A Remove All still running: a match waits for its end, then is adopted.
        table.append(ours("34.9.5.5", "10.8.0.1"))
        calls = []
        XCTAssertTrue(rm.acquireRouteOperation())
        engine.beginRemoveAll()
        engine.record([LearnedWildcardRoute(ip: "34.9.5.5", suffix: "example.com", gateway: "10.8.0.1")])
        engine.resumeForTests(planned: [tunnel])
        var passes = engine.strayPassesForTests
        rm.releaseRouteOperation()
        // A selection pass ran under the condition before it is released.
        for _ in 0..<300 where engine.strayPassesForTests < passes + 2 { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertGreaterThanOrEqual(engine.strayPassesForTests, passes + 2, "no selection ran during the Remove All")
        XCTAssertEqual(engine.pendingStrayCount, 1, "a match was decided while a Remove All still ran")
        XCTAssertTrue(calls.isEmpty)
        engine.endRemoveAll()
        await engine.strayRemovalForTests?.value
        XCTAssertTrue(calls.isEmpty, "a match was deleted once the Remove All ended")
        XCTAssertTrue(rm.activeRoutes.contains { $0.destination == "34.9.5.5" && $0.source == "*.example.com" })

        // Resumed with no pass yet to set the plan: nothing is decided. Once the plan is set, a
        // match whose address the planned guard refuses is deleted, not adopted.
        await engine.routesCleared()
        table.append(ours("34.9.5.8", "10.8.0.1"))
        calls = []
        XCTAssertTrue(rm.acquireRouteOperation())
        engine.record([LearnedWildcardRoute(ip: "34.9.5.8", suffix: "example.com", gateway: "10.8.0.1")])
        engine.resumeForTests(planned: nil)
        passes = engine.strayPassesForTests
        rm.releaseRouteOperation()
        for _ in 0..<300 where engine.strayPassesForTests < passes + 2 { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertGreaterThanOrEqual(engine.strayPassesForTests, passes + 2, "no selection ran before the plan")
        XCTAssertTrue(calls.isEmpty, "a stray was decided before the resumed engine had a plan")
        XCTAssertEqual(engine.pendingStrayCount, 1)
        engine.resumeForTests(planned: [tunnel], guard: WildcardSafetyGuard(excludedHosts: ["34.9.5.8"]))
        await engine.strayRemovalForTests?.value
        XCTAssertEqual(calls, [["34.9.5.8"]], "a route the planned guard refuses was adopted")
        XCTAssertFalse(rm.activeRoutes.contains { $0.destination == "34.9.5.8" })

        // Suspended, the plan is gone: a match is a stray like any other.
        await engine.routesCleared()
        calls = []
        table.append(ours("34.9.5.6", "10.8.0.1"))
        engine.record([LearnedWildcardRoute(ip: "34.9.5.6", suffix: "example.com", gateway: "10.8.0.1")])
        await engine.strayRemovalForTests?.value
        XCTAssertEqual(calls, [["34.9.5.6"]], "a stray was kept by a plan from before the suspension")
    }

    /// A stray going by destination (`iface:`, an older helper; here the test helper has no
    /// guarded delete) through a gateway another served wildcard uses is never deleted while
    /// that wildcard is served: it may answer from the route at any moment (the forwarder reuses
    /// a route by address and gateway), before a drain shows it. It waits, and is given up and
    /// reported rather than deleted; one a drain records as that wildcard's answer is its route.
    /// A stray through a gateway no served wildcard uses goes at once, and once the engine is
    /// suspended (nothing served) the rest go too.
    func testAStrayAnotherServedWildcardMayAnswerFromIsNeverDeletedByDestination() async {
        let rm = RouteManager.shared
        let engine = rm.wildcards
        await engine.routesCleared()
        let saved = engine.kernelTable
        let savedLimit = WildcardEngine.strayWaitLimit
        defer { engine.kernelTable = saved; rm.recentAppDeletes = [:]; WildcardEngine.strayWaitLimit = savedLimit }
        WildcardEngine.strayWaitLimit = 3
        func ours(_ ip: String, _ gateway: String) -> RouteKernel.KernelRoute {
            RouteKernel.KernelRoute(destination: WildcardIPv4.parse(ip)!, prefix: nil,
                                    gatewayAddress: WildcardIPv4.parse(gateway)!,
                                    gatewayInterfaceIndex: nil, flags: RTF_PROTO1 | RTF_HOST)
        }
        engine.kernelTable = { [ours("34.9.6.1", "10.8.0.1"), ours("34.9.6.2", "10.8.0.1"), ours("34.9.6.3", "192.168.10.1")] }
        var calls: [[String]] = []
        rm.removeRoutesBatchOverrideForTests = { dests in
            calls.append(dests.sorted())
            return (dests.count, 0, [], nil)
        }
        let tunnel = WildcardSpec(suffix: "example.com", gateway: "10.8.0.1", upstream: ["10.8.0.53"],
                                  interface: "utun4", intoTunnel: true)
        XCTAssertTrue(rm.acquireRouteOperation())
        engine.record([
            LearnedWildcardRoute(ip: "34.9.6.1", suffix: "old.net", gateway: "10.8.0.1"),
            LearnedWildcardRoute(ip: "34.9.6.2", suffix: "old.net", gateway: "10.8.0.1"),
            LearnedWildcardRoute(ip: "34.9.6.3", suffix: "old.net", gateway: "192.168.10.1"),
        ])
        engine.resumeForTests(planned: [tunnel])
        let passes = engine.strayPassesForTests
        rm.releaseRouteOperation()
        // After two selections both still wait in the queue: not deleted, not given up yet.
        for _ in 0..<300 where engine.strayPassesForTests < passes + 2 { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(Set(engine.pendingStraysForTests.keys), ["34.9.6.1", "34.9.6.2"], "a shared stray left the queue at once")
        XCTAssertEqual(engine.exhaustedStrayCount, 0)
        await engine.strayRemovalForTests?.value
        XCTAssertEqual(calls, [["34.9.6.3"]], "a stray the served tunnel wildcard may answer from was deleted by destination")
        XCTAssertEqual(engine.pendingStrayCount, 0)
        XCTAssertEqual(engine.exhaustedStrayCount, 2, "a stray left in place was not reported")
        // A drain shows example.com answered with 34.9.6.1: its route now, no longer reported.
        engine.record([LearnedWildcardRoute(ip: "34.9.6.1", suffix: "example.com", gateway: "10.8.0.1")])
        XCTAssertTrue(rm.activeRoutes.contains { $0.destination == "34.9.6.1" && $0.source == "*.example.com" })
        XCTAssertEqual(engine.exhaustedStrayCount, 1)
        XCTAssertEqual(calls, [["34.9.6.3"]])
        // Leaves no given-up stray behind for the next test: an owner takes it over.
        rm.activeRoutes.append(.init(destination: "34.9.6.2", gateway: "10.8.0.1", source: "*.example.com", timestamp: Date()))
        XCTAssertEqual(engine.exhaustedStrayCount, 0)
        rm.activeRoutes.removeAll { $0.destination == "34.9.6.2" }
        // Suspended, nothing is served: a stray through that gateway goes at once.
        await engine.routesCleared()
        calls = []
        engine.kernelTable = { [ours("34.9.6.4", "10.8.0.1")] }
        engine.record([LearnedWildcardRoute(ip: "34.9.6.4", suffix: "old.net", gateway: "10.8.0.1")])
        await engine.strayRemovalForTests?.value
        XCTAssertTrue(calls.contains(["34.9.6.4"]), "a stray was kept with nothing served")
        await engine.routesCleared()
    }

    /// A stray a tick has already committed under one wildcard is recorded under every other
    /// wildcard still served that learned the same address, so removing the first one later does
    /// not take the route the other answered with. A block on the address is left alone.
    func testAStrayCommittedForOneWildcardIsRecordedForTheOthersThatShareIt() async {
        let rm = RouteManager.shared
        let engine = rm.wildcards
        await engine.routesCleared()
        let saved = engine.kernelTable
        defer { engine.kernelTable = saved; rm.ruleBlocks = []; rm.recentAppDeletes = [:] }
        func ours(_ ip: String, _ gateway: String) -> RouteKernel.KernelRoute {
            RouteKernel.KernelRoute(destination: WildcardIPv4.parse(ip)!, prefix: nil,
                                    gatewayAddress: WildcardIPv4.parse(gateway)!,
                                    gatewayInterfaceIndex: nil, flags: RTF_PROTO1 | RTF_HOST)
        }
        engine.kernelTable = { [ours("34.9.2.1", "192.168.10.1"), ours("34.9.2.2", "192.168.10.1")] }
        var calls: [[String]] = []
        rm.removeRoutesBatchOverrideForTests = { dests in
            calls.append(dests.sorted())
            return (dests.count, 0, [], nil)
        }
        let plan = ["example.com", "other.org"].map {
            WildcardSpec(suffix: $0, gateway: "192.168.10.1", upstream: ["192.168.10.1"], interface: "en0")
        }
        XCTAssertTrue(rm.acquireRouteOperation())
        engine.record(["example.com", "other.org"].flatMap { suffix in
            ["34.9.2.1", "34.9.2.2"].map { LearnedWildcardRoute(ip: $0, suffix: suffix, gateway: "192.168.10.1") }
        })
        engine.resumeForTests(planned: plan)
        // A tick committed 34.9.2.1 under example.com; 34.9.2.2 is a block's.
        rm.activeRoutes.append(.init(destination: "34.9.2.1", gateway: "192.168.10.1", source: "*.example.com", timestamp: Date()))
        rm.ruleBlocks = [.init(destination: "34.9.2.2", gateway: "", source: "block.example.net", timestamp: Date())]
        rm.releaseRouteOperation()
        await engine.strayRemovalForTests?.value
        XCTAssertTrue(calls.isEmpty, "an owned stray was deleted")
        XCTAssertEqual(Set(rm.activeRoutes.filter { $0.destination == "34.9.2.1" }.map(\.source)), ["*.example.com", "*.other.org"],
                       "the other wildcard that shares the address was not recorded")
        XCTAssertTrue(rm.activeRoutes.filter { $0.destination == "34.9.2.2" }.isEmpty, "a block's address was adopted")
        XCTAssertEqual(engine.pendingStrayCount, 0)
        await engine.routesCleared()
    }

    /// Every stray delete call is sent before any reply is awaited: at quit a call that waited
    /// for the one before it could be cut off by the quit deadline.
    func testStrayDeletesAreAllSentBeforeAnyReplyIsAwaited() async {
        let rm = RouteManager.shared
        let engine = rm.wildcards
        await engine.routesCleared()
        let savedHelper = rm.appRoutes.helper
        let savedTable = engine.kernelTable
        let fake = FakeAppRoutesHelper()
        defer { rm.appRoutes.helper = savedHelper; engine.kernelTable = savedTable; rm.recentAppDeletes = [:] }
        rm.appRoutes.helper = fake
        fake.ours = ["34.9.4.1": "192.168.10.1", "34.9.4.2": "192.168.20.1"]
        engine.kernelTable = { fake.table }
        var sentDuringFirst = 0
        fake.duringRemove = {
            // Holds the first reply until the second call arrives, or 2 s: a serial dispatch
            // then fails without hanging.
            for _ in 0..<200 where fake.removes.count < 2 { try? await Task.sleep(nanoseconds: 10_000_000) }
            sentDuringFirst = fake.removes.count
        }
        engine.record([
            LearnedWildcardRoute(ip: "34.9.4.1", suffix: "example.com", gateway: "192.168.10.1"),
            LearnedWildcardRoute(ip: "34.9.4.2", suffix: "example.com", gateway: "192.168.20.1"),
        ])
        await engine.strayRemovalForTests?.value
        XCTAssertEqual(fake.removes.count, 2)
        XCTAssertEqual(sentDuringFirst, 2, "the second call waited for the first one's reply")
        XCTAssertTrue(fake.ours.isEmpty)
        XCTAssertEqual(engine.pendingStrayCount, 0)
    }

    /// A block on a stray's address is a reject route: a delete by destination would open it.
    /// A failed delete is tried again, with the owners checked afresh, up to three times.
    func testStraysLeaveBlocksAloneAndRetryAFailedDelete() async {
        let rm = RouteManager.shared
        let engine = rm.wildcards
        await engine.routesCleared()
        defer { rm.ruleBlocks = []; rm.blockedRoutes = []; rm.recentAppDeletes = [:] }
        rm.ruleBlocks = [.init(destination: "34.6.6.1", gateway: "", source: "block.example.org", timestamp: Date())]
        rm.blockedRoutes = [.init(destination: "34.6.6.2", gateway: "", source: "blocklist", timestamp: Date())]
        var calls: [[String]] = []
        rm.removeRoutesBatchOverrideForTests = { dests in
            calls.append(dests.sorted())
            // The first try fails for one address, the second goes through.
            return calls.count == 1 ? (dests.count - 1, 1, ["34.6.6.3"], "busy") : (dests.count, 0, [], nil)
        }
        engine.record(["34.6.6.1", "34.6.6.2", "34.6.6.3", "34.6.6.4"].map {
            LearnedWildcardRoute(ip: $0, suffix: "example.com", gateway: "192.168.10.1")
        })
        for _ in 0..<100 where calls.count < 2 {
            await engine.strayRemovalForTests?.value
            await Task.yield()
        }
        XCTAssertEqual(calls, [["34.6.6.3", "34.6.6.4"], ["34.6.6.3"]], "a block was deleted, or the failed delete was not tried again")
        XCTAssertEqual(engine.pendingStrayCount, 0)
    }

    /// A delete that keeps failing is given up after three tries, not retried for ever.
    func testAStrayDeleteThatKeepsFailingIsGivenUp() async {
        let rm = RouteManager.shared
        let engine = rm.wildcards
        await engine.routesCleared()
        defer { rm.recentAppDeletes = [:] }
        var calls = 0
        rm.removeRoutesBatchOverrideForTests = { dests in
            calls += 1
            return (0, dests.count, dests, "refused")
        }
        engine.record([LearnedWildcardRoute(ip: "34.7.7.9", suffix: "example.com", gateway: "192.168.10.1")])
        for _ in 0..<100 where engine.strayRemovalForTests != nil {
            await engine.strayRemovalForTests?.value
            await Task.yield()
        }
        XCTAssertEqual(calls, WildcardEngine.strayAttempts)
        XCTAssertEqual(engine.pendingStrayCount, 0)
        XCTAssertEqual(engine.exhaustedStrayCount, 1, "a route given up was not reported as left")
        // An owner that takes the address over makes it its own: not reported, even after it goes.
        rm.activeRoutes = [.init(destination: "34.7.7.9", gateway: "192.168.10.1", source: "listed.example.org", timestamp: Date())]
        XCTAssertEqual(engine.exhaustedStrayCount, 0)
        rm.activeRoutes = []
        XCTAssertEqual(engine.exhaustedStrayCount, 0, "a route an owner took over came back as left")
    }

    /// Remove All fences the wildcard engine before its first await, so before it lists the
    /// routes to delete: a drain reply after that is not adopted into the model.
    func testRemoveAllSuspendsTheWildcardEngineBeforeItsFirstAwait() async {
        let rm = RouteManager.shared
        let engine = rm.wildcards
        engine.routesApplied()
        XCTAssertFalse(engine.suspended)
        rm.activeRoutes = [.init(destination: "34.8.1.1", gateway: "192.168.10.1", source: "listed.example.org", timestamp: Date())]
        var suspendedDuringDelete: Bool?
        rm.removeRoutesBatchOverrideForTests = { dests in
            suspendedDuringDelete = engine.suspended
            return (dests.count, 0, [], nil)
        }
        await rm.removeAllRoutes()
        XCTAssertEqual(suspendedDuringDelete, true)
    }

    /// A restore whose add fails is not settled, so a late owner's watch stays for the retry.
    func testARestoreWhoseAddFailsIsNotSettled() async {
        let rm = RouteManager.shared
        defer { rm.reconcileTableForTests = nil; rm.addRoutesBatchOverrideForTests = nil }
        rm.activeRoutes = [.init(destination: "34.9.1.1", gateway: "192.168.10.1", source: "listed.example.org", timestamp: Date())]
        rm.reconcileTableForTests = { [] }
        rm.addRoutesBatchOverrideForTests = { batch in (0, batch.count, batch.map(\.destination), "refused") }
        let failed = await rm.reconcileMissingRoutes()
        XCTAssertFalse(failed)
        rm.addRoutesBatchOverrideForTests = { batch in (batch.count, 0, [], nil) }
        let settled = await rm.reconcileMissingRoutes()
        XCTAssertTrue(settled)
    }

    /// A day-old route whose kernel removal failed is still installed: it keeps its entry and
    /// its ledger line, so the next expiry pass tries again instead of forgetting it.
    func testAnExpiredRouteWhoseRemovalFailedIsKeptForTheNextPass() async {
        let rm = RouteManager.shared
        let engine = rm.wildcards
        engine.routesApplied()
        engine.record([LearnedWildcardRoute(ip: "34.8.8.8", suffix: "example.com", gateway: "192.168.10.1")])
        let later = Date().addingTimeInterval(2 * WildcardLedger.maxAge)

        rm.removeRoutesBatchOverrideForTests = { dests in (0, dests.count, dests, "busy") }
        await engine.expire(at: later)
        XCTAssertEqual(rm.activeRoutes.filter { $0.destination == "34.8.8.8" }.map(\.source), ["*.example.com"])
        XCTAssertNotNil(engine.ledger.seen["example.com"]?["34.8.8.8"], "still installed, so still expiring")

        rm.removeRoutesBatchOverrideForTests = { dests in (dests.count, 0, [], nil) }
        await engine.expire(at: later)
        XCTAssertTrue(rm.activeRoutes.filter { $0.destination == "34.8.8.8" }.isEmpty)
        XCTAssertNil(engine.ledger.seen["example.com"]?["34.8.8.8"])
    }

    /// A route the startup sweep kept for a still-configured wildcard is tracked again even
    /// when the helper serves nothing (here: no helper at all), so teardown and expiry can
    /// take it out. A failed table read is tried again at the next pass.
    func testLedgerRoutesAreAdoptedWhenTheHelperServesNothing() async {
        let rm = RouteManager.shared
        let engine = rm.wildcards
        let saved = engine.kernelTable
        defer { engine.kernelTable = saved }
        let ours = RouteKernel.KernelRoute(destination: WildcardIPv4.parse("34.6.6.6")!, prefix: nil,
                                           gatewayAddress: WildcardIPv4.parse("192.168.10.1")!,
                                           gatewayInterfaceIndex: nil, flags: RTF_PROTO1 | RTF_HOST)
        engine.kernelTable = { nil }
        await engine.routesCleared()
        engine.routesApplied()
        engine.record([LearnedWildcardRoute(ip: "34.6.6.6", suffix: "example.com", gateway: "192.168.10.1")])
        // As after a relaunch: the ledger and the kernel route are there, the model is empty.
        rm.activeRoutes = []

        await engine.syncForTests()
        XCTAssertTrue(rm.activeRoutes.isEmpty, "nothing read, nothing adopted")
        engine.kernelTable = { [ours] }
        await engine.syncForTests()
        XCTAssertEqual(rm.activeRoutes.map { "\($0.source)|\($0.destination)|\($0.gateway)" },
                       ["*.example.com|34.6.6.6|192.168.10.1"])
    }

    /// With no apply since launch (auto-apply off) or since Remove All Routes, a wildcard
    /// added while the VPN is up works at once, as a listed name does. Anything else leaves
    /// the engine suspended.
    func testAWildcardAddedWhileSuspendedWakesTheEngine() async {
        let rm = RouteManager.shared
        let engine = rm.wildcards
        rm.isVPNConnected = true
        await engine.routesCleared()
        await engine.syncForTests()
        XCTAssertTrue(engine.suspended, "the first pass only takes note of the list")

        rm.config.domains = []
        await engine.syncForTests()
        XCTAssertTrue(engine.suspended, "a wildcard removed wakes nothing")

        rm.config.domains = [DomainEntry(domain: "*.new.example.com")]
        await engine.syncForTests()
        XCTAssertFalse(engine.suspended)
    }
}

// MARK: - One lookup

/// The forwarder's decision for one query (`WildcardLookup.reply`), with the upstream, the
/// limiter and the kernel replaced by closures that record what they were asked.
final class WildcardLookupTests: XCTestCase {

    private let spec = WildcardSpec(suffix: "example.com", gateway: "192.168.10.1", upstream: ["1.1.1.1"], interface: "en0")
    private let tunnelSpec = WildcardSpec(suffix: "corp.example.net", gateway: "iface:utun4", upstream: ["10.0.0.53"],
                                          interface: "utun4", intoTunnel: true)

    private func labels(_ name: String) -> [[UInt8]] {
        name.split(separator: ".").map { Array($0.utf8) }
    }

    private func query(_ name: String, type: UInt16 = DNSWire.typeA) -> [UInt8] {
        DNSWire.encode(DNSWire.Message(id: 7, flags: 0x0100, questions: [.init(labels: labels(name), type: type, qclass: 1)],
                                       answers: [], authority: [], additional: []))!
    }

    private func upstreamAnswer(_ name: String, _ ips: [[UInt8]]) -> [UInt8] {
        let records = ips.map { DNSWire.Record(labels: labels(name), type: DNSWire.typeA, rclass: 1, ttl: 600, data: $0) }
        return DNSWire.encode(DNSWire.Message(id: 7, flags: 0x8180, questions: [.init(labels: labels(name), type: DNSWire.typeA, qclass: 1)],
                                              answers: records, authority: [], additional: []))!
    }

    private struct Calls {
        var forwarded = 0
        var checked: [String] = []
        var admitted: [String] = []
        var installed: [String] = []
    }

    private func reply(_ bytes: [UInt8], specs: [WildcardSpec]? = nil, guard g: WildcardSafetyGuard = WildcardSafetyGuard(),
                       upstream: [UInt8]?, routed: @escaping ([String]) -> Set<String> = { _ in [] },
                       admit: @escaping ([String]) -> [String] = { $0 },
                       install: @escaping ([String]) -> [String] = { $0 }) -> (DNSWire.Message?, Calls) {
        replyWithOutcome(bytes, specs: specs, guard: g, upstream: upstream, routed: routed, admit: admit,
                         install: { WildcardLookup.Install(installed: install($0)) })
    }

    private func replyWithOutcome(_ bytes: [UInt8], specs: [WildcardSpec]? = nil, guard g: WildcardSafetyGuard = WildcardSafetyGuard(),
                                  upstream: [UInt8]?, routed: @escaping ([String]) -> Set<String> = { _ in [] },
                                  admit: @escaping ([String]) -> [String] = { $0 },
                                  install: @escaping ([String]) -> WildcardLookup.Install) -> (DNSWire.Message?, Calls) {
        var calls = Calls()
        let out = WildcardLookup.reply(
            to: bytes, overTCP: false, specs: specs ?? [spec, tunnelSpec], guard: g, ttlCap: 300,
            forward: { _, _ in calls.forwarded += 1; return upstream },
            routed: { ips, _ in calls.checked += ips; return routed(ips) },
            admit: { ips, _ in calls.admitted += ips; return admit(ips) },
            install: { ips, _ in calls.installed += ips; return install(ips) })
        return (out.flatMap(DNSWire.parse), calls)
    }

    private func addresses(_ m: DNSWire.Message?) -> [String] {
        m.map(DNSWire.addresses(in:)) ?? []
    }

    func testTheDDRProbeIsAnsweredEmptyWithoutAskingUpstream() throws {
        let (m, calls) = reply(query(DNSWire.ddrName, type: DNSWire.typeSVCB), upstream: nil)
        XCTAssertEqual(m?.rcode, DNSWire.rcodeNoError)
        XCTAssertEqual(m?.answers.isEmpty, true)
        XCTAssertEqual(calls.forwarded, 0)
    }

    func testANameOutsideEveryWildcardIsRefused() {
        let (m, calls) = reply(query("example.org"), upstream: nil)
        XCTAssertEqual(m?.rcode, DNSWire.rcodeRefused)
        XCTAssertEqual(calls.forwarded, 0)
    }

    func testAAAAIsAnsweredEmptyUnderAWildcardOnly() {
        let (m, calls) = reply(query("api.example.com", type: DNSWire.typeAAAA), upstream: nil)
        XCTAssertEqual(m?.rcode, DNSWire.rcodeNoError)
        XCTAssertEqual(m?.answers.isEmpty, true)
        XCTAssertEqual(calls.forwarded, 0)
        XCTAssertEqual(reply(query("example.org", type: DNSWire.typeAAAA), upstream: nil).0?.rcode, DNSWire.rcodeRefused,
                       "the suffix is checked before the type")
    }

    func testNoUpstreamAnswerIsServFail() {
        XCTAssertEqual(reply(query("api.example.com"), upstream: nil).0?.rcode, DNSWire.rcodeServFail)
    }

    func testOnlyAddressesThatPassTheGuardReachTheLimiterAndTheKernel() {
        let (m, calls) = reply(query("api.example.com"), upstream: upstreamAnswer("api.example.com", [[34, 1, 1, 1], [10, 0, 0, 5]]))
        XCTAssertEqual(calls.admitted, ["34.1.1.1"])
        XCTAssertEqual(calls.installed, ["34.1.1.1"])
        // The private address is left to the routing table, as without the wildcard.
        XCTAssertEqual(addresses(m), ["34.1.1.1", "10.0.0.5"])
        XCTAssertEqual(m?.answers.map(\.ttl), [300, 300])
    }

    func testAnAddressThatMissedItsRouteIsTakenOut() {
        let up = upstreamAnswer("api.example.com", [[34, 1, 1, 1], [34, 2, 2, 2], [34, 3, 3, 3]])
        let (m, _) = reply(query("api.example.com"), upstream: up,
                           admit: { $0.filter { $0 != "34.2.2.2" } }, install: { $0.filter { $0 != "34.3.3.3" } })
        XCTAssertEqual(addresses(m), ["34.1.1.1"], "refused by the limiter, or not installed in time: never handed out")

        let (none, _) = reply(query("api.example.com"), upstream: up, install: { _ in [] })
        XCTAssertEqual(none?.rcode, DNSWire.rcodeServFail, "no address left: the client asks again")
    }

    func testATunnelWildcardRoutesPrivateAddresses() {
        let (m, calls) = reply(query("git.corp.example.net"), upstream: upstreamAnswer("git.corp.example.net", [[10, 20, 30, 40]]))
        XCTAssertEqual(calls.installed, ["10.20.30.40"])
        XCTAssertEqual(addresses(m), ["10.20.30.40"])
    }

    /// A name an earlier rule claims is answered as the upstream says, AAAA too, and nothing
    /// is learned for it.
    func testAnExcludedNameIsAnsweredWithoutARoute() {
        let excluding = WildcardSpec(suffix: "example.com", gateway: "192.168.10.1", upstream: ["1.1.1.1"], interface: "en0",
                                     excluded: ["example.com"])
        let up = upstreamAnswer("example.com", [[34, 1, 1, 1]])
        let (m, calls) = reply(query("example.com"), specs: [excluding], upstream: up)
        XCTAssertEqual(addresses(m), ["34.1.1.1"])
        XCTAssertEqual(m?.answers.map(\.ttl), [600], "the upstream's answer, untouched")
        XCTAssertEqual(calls.forwarded, 1)
        XCTAssertTrue(calls.checked.isEmpty && calls.admitted.isEmpty && calls.installed.isEmpty)

        let v6 = DNSWire.Record(labels: labels("example.com"), type: DNSWire.typeAAAA, rclass: 1, ttl: 600,
                                data: [0x26, 0x00, 0x19, 0x01] + [UInt8](repeating: 0, count: 11) + [1])
        let upV6 = DNSWire.encode(DNSWire.Message(id: 7, flags: 0x8180,
                                                  questions: [.init(labels: labels("example.com"), type: DNSWire.typeAAAA, qclass: 1)],
                                                  answers: [v6], authority: [], additional: []))!
        let (aaaa, aaaaCalls) = reply(query("example.com", type: DNSWire.typeAAAA), specs: [excluding], upstream: upV6)
        XCTAssertEqual(aaaa?.rcode, DNSWire.rcodeNoError)
        XCTAssertEqual(aaaa?.questions.map(\.type), [DNSWire.typeAAAA])
        XCTAssertEqual(aaaa?.answers.map(\.type), [DNSWire.typeAAAA], "the upstream's IPv6 answer, not the empty one wildcards give")
        XCTAssertEqual(aaaaCalls.forwarded, 1, "asked upstream, not answered empty")

        let (other, otherCalls) = reply(query("api.example.com"), specs: [excluding], upstream: upstreamAnswer("api.example.com", [[34, 2, 2, 2]]))
        XCTAssertEqual(addresses(other), ["34.2.2.2"])
        XCTAssertEqual(otherCalls.installed, ["34.2.2.2"], "the rest of the wildcard is still routed")
    }

    func testAResponseIsNotAQuery() {
        let (m, calls) = reply(upstreamAnswer("api.example.com", [[34, 1, 1, 1]]), upstream: nil)
        XCTAssertNil(m)
        XCTAssertEqual(calls.forwarded, 0)
    }

    // MARK: Already routed, and a busy route queue

    func testAnAddressThatAlreadyHasOurRouteIsAnsweredWithoutTheQueue() {
        let up = upstreamAnswer("api.example.com", [[34, 1, 1, 1], [34, 2, 2, 2]])
        let (m, calls) = reply(query("api.example.com"), upstream: up, routed: { _ in ["34.1.1.1"] })
        XCTAssertEqual(calls.checked, ["34.1.1.1", "34.2.2.2"])
        XCTAssertEqual(calls.admitted, ["34.2.2.2"], "the routed one skips the limiter")
        XCTAssertEqual(calls.installed, ["34.2.2.2"], "and the route queue")
        XCTAssertEqual(addresses(m), ["34.1.1.1", "34.2.2.2"])

        let (all, allCalls) = reply(query("api.example.com"), upstream: up, routed: { Set($0) },
                                    install: { _ in XCTFail("nothing to install"); return [] })
        XCTAssertEqual(addresses(all), ["34.1.1.1", "34.2.2.2"])
        XCTAssertTrue(allCalls.admitted.isEmpty)
    }

    func testABusyQueueHandsOutTheAddressAroundTheVPNButNotIntoATunnel() {
        let busy: ([String]) -> WildcardLookup.Install = { _ in WildcardLookup.Install(installed: [], timedOut: true) }
        let (around, _) = replyWithOutcome(query("api.example.com"), upstream: upstreamAnswer("api.example.com", [[34, 1, 1, 1]]),
                                           install: busy)
        XCTAssertEqual(around?.rcode, DNSWire.rcodeNoError)
        XCTAssertEqual(addresses(around), ["34.1.1.1"], "around the VPN: the connection takes the VPN, as without the wildcard")
        XCTAssertEqual(around?.answers.map(\.ttl), [WildcardLookup.unroutedTTL], "asked again soon, when the route can be in")
        let (routed, _) = replyWithOutcome(query("api.example.com"), upstream: upstreamAnswer("api.example.com", [[34, 1, 1, 1]]),
                                           install: { WildcardLookup.Install(installed: $0) })
        XCTAssertEqual(routed?.answers.map(\.ttl), [300], "a routed answer keeps the usual cap")

        let (into, _) = replyWithOutcome(query("git.corp.example.net"), upstream: upstreamAnswer("git.corp.example.net", [[10, 20, 30, 40]]),
                                         install: busy)
        XCTAssertEqual(into?.rcode, DNSWire.rcodeServFail, "into a tunnel: never out the physical interface")

        // The limiter's refusal still withholds, busy queue or not.
        let (limited, _) = replyWithOutcome(query("api.example.com"), upstream: upstreamAnswer("api.example.com", [[34, 1, 1, 1], [34, 2, 2, 2]]),
                                            admit: { $0.filter { $0 != "34.2.2.2" } }, install: busy)
        XCTAssertEqual(addresses(limited), ["34.1.1.1"])
    }

    func testOnlyOurHostRouteToTheSameGatewayCountsAsRouted() {
        func kr(_ ip: String, gateway: String? = nil, ifIndex: UInt16? = nil, flags: Int32 = RTF_UP | RTF_STATIC | RTF_HOST | RTF_PROTO1,
                prefix: Int? = nil) -> RouteKernel.KernelRoute {
            RouteKernel.KernelRoute(destination: WildcardIPv4.parse(ip)!, prefix: prefix,
                                    gatewayAddress: gateway.flatMap(WildcardIPv4.parse), gatewayInterfaceIndex: ifIndex, flags: flags)
        }
        let table = [
            kr("34.1.1.1", gateway: "192.168.10.1"),                                        // ours, right gateway
            kr("34.2.2.2", gateway: "192.168.10.254"),                                      // ours, other gateway
            kr("34.3.3.3", gateway: "192.168.10.1", flags: RTF_UP | RTF_STATIC | RTF_HOST), // someone else's
            kr("34.4.4.4", gateway: "192.168.10.1", prefix: 24),                            // not a host route
            kr("34.5.5.5", gateway: "192.168.10.1", flags: RTF_UP | RTF_HOST | RTF_PROTO1 | RTF_WASCLONED),
            kr("10.9.9.9", ifIndex: 24),
        ]
        let ips = ["34.1.1.1", "34.2.2.2", "34.3.3.3", "34.4.4.4", "34.5.5.5", "34.6.6.6", "10.9.9.9"]
        XCTAssertEqual(WildcardLookup.alreadyRouted(ips, gateway: "192.168.10.1", table: table, interfaceIndex: { _ in nil }),
                       ["34.1.1.1"])
        XCTAssertEqual(WildcardLookup.alreadyRouted(ips, gateway: "iface:utun4", table: table, interfaceIndex: { $0 == "utun4" ? 24 : nil }),
                       ["10.9.9.9"])
        XCTAssertEqual(WildcardLookup.alreadyRouted(ips, gateway: "iface:utun9", table: table, interfaceIndex: { _ in nil }), [],
                       "a tunnel that is gone has nothing routed into it")
    }

    // MARK: CNAME chains

    private func chainAnswer(_ name: String, to target: String, _ ips: [[UInt8]], type: UInt16 = DNSWire.typeA) -> [UInt8] {
        var records = [DNSWire.Record(labels: labels(name), type: DNSWire.typeCNAME, rclass: 1, ttl: 120,
                                      data: labels(target).flatMap { [UInt8($0.count)] + $0 } + [0])]
        records += ips.map { DNSWire.Record(labels: labels(target), type: DNSWire.typeA, rclass: 1, ttl: 600, data: $0) }
        return DNSWire.encode(DNSWire.Message(id: 7, flags: 0x8180, questions: [.init(labels: labels(name), type: type, qclass: 1)],
                                              answers: records, authority: [], additional: []))!
    }

    func testAChainOutOfTheWildcardIsAnsweredUnderTheAskedName() {
        let (m, calls) = reply(query("docs.example.com"), upstream: chainAnswer("docs.example.com", to: "d1.cdn.example.net", [[52, 1, 1, 1], [52, 2, 2, 2]]))
        XCTAssertEqual(calls.installed, ["52.1.1.1", "52.2.2.2"])
        XCTAssertEqual(m?.answers.map(\.type), [DNSWire.typeA, DNSWire.typeA], "no CNAME left for the client to follow elsewhere")
        XCTAssertEqual(m?.answers.map(\.name), ["docs.example.com", "docs.example.com"])
        XCTAssertEqual(m?.answers.map(\.ttl), [120, 120], "the shortest TTL along the chain")
        XCTAssertEqual(addresses(m), ["52.1.1.1", "52.2.2.2"])
    }
}

/// The wildcard lookup against a route queue held by a batch, as `addRoutesBatch` holds it:
/// the install waits on the queue exactly as `WildcardForwarder.installRoutes` does.
final class WildcardHeldQueueTests: XCTestCase {

    private let spec = WildcardSpec(suffix: "example.com", gateway: "192.168.10.1", upstream: ["1.1.1.1"], interface: "en0")
    private let tunnelSpec = WildcardSpec(suffix: "corp.example.net", gateway: "iface:utun4", upstream: ["10.0.0.53"],
                                          interface: "utun4", intoTunnel: true)

    private func labels(_ name: String) -> [[UInt8]] { name.split(separator: ".").map { Array($0.utf8) } }

    private func lookup(_ name: String, ip: [UInt8], queue: DispatchQueue, lane: RouteKernel.PriorityLane,
                        wait: TimeInterval) -> DNSWire.Message? {
        let q = DNSWire.encode(DNSWire.Message(id: 7, flags: 0x0100, questions: [.init(labels: labels(name), type: DNSWire.typeA, qclass: 1)],
                                               answers: [], authority: [], additional: []))!
        let up = DNSWire.encode(DNSWire.Message(id: 7, flags: 0x8180, questions: [.init(labels: labels(name), type: DNSWire.typeA, qclass: 1)],
                                                answers: [.init(labels: labels(name), type: DNSWire.typeA, rclass: 1, ttl: 60, data: ip)],
                                                authority: [], additional: []))!
        let out = WildcardLookup.reply(
            to: q, overTCP: false, specs: [spec, tunnelSpec], guard: WildcardSafetyGuard(), ttlCap: 300,
            forward: { _, _ in up }, admit: { ips, _ in ips },
            install: { ips, _ in
                let done = DispatchSemaphore(value: 0)
                lane.submit(on: queue) { done.signal() }
                return done.wait(timeout: .now() + wait) == .success
                    ? WildcardLookup.Install(installed: ips) : WildcardLookup.Install(installed: [], timedOut: true)
            })
        return out.flatMap(DNSWire.parse)
    }

    /// A batch on `queue`: `steps` writes of `stepMS` each, draining the lane between them
    /// when `yields`. Returns a semaphore signalled when the batch ends.
    private func holdQueue(_ queue: DispatchQueue, lane: RouteKernel.PriorityLane, steps: Int, stepMS: UInt32, yields: Bool) -> DispatchSemaphore {
        let started = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        queue.async {
            started.signal()
            for _ in 0..<steps {
                if yields { lane.drain() }
                usleep(stepMS * 1000)
            }
            finished.signal()
        }
        started.wait()
        return finished
    }

    func testALookupDuringABatchGetsItsRouteBetweenTwoWrites() {
        let queue = DispatchQueue(label: "test.routes")
        let lane = RouteKernel.PriorityLane()
        // 3 s of batch; the lookup waits 0.5 s.
        let finished = holdQueue(queue, lane: lane, steps: 150, stepMS: 20, yields: true)
        let start = DispatchTime.now()
        let m = lookup("api.example.com", ip: [34, 1, 1, 1], queue: queue, lane: lane, wait: 0.5)
        let tookMS = (DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
        XCTAssertEqual(m?.rcode, DNSWire.rcodeNoError)
        XCTAssertEqual(m.map(DNSWire.addresses(in:)), ["34.1.1.1"])
        XCTAssertLessThan(tookMS, 400, "answered between two writes, not after the batch")
        XCTAssertEqual(finished.wait(timeout: .now()), .timedOut, "the batch was still running")
        _ = finished.wait(timeout: .now() + 5)
    }

    func testAQueueHeldWithoutAPauseTimesOutByDirection() {
        let queue = DispatchQueue(label: "test.routes.held")
        let lane = RouteKernel.PriorityLane()
        let finished = holdQueue(queue, lane: lane, steps: 1, stepMS: 1500, yields: false)
        let around = lookup("api.example.com", ip: [34, 1, 1, 1], queue: queue, lane: lane, wait: 0.2)
        XCTAssertEqual(around.map(DNSWire.addresses(in:)), ["34.1.1.1"], "around the VPN: handed out, takes the VPN")
        let into = lookup("git.corp.example.net", ip: [10, 20, 30, 40], queue: queue, lane: lane, wait: 0.2)
        XCTAssertEqual(into?.rcode, DNSWire.rcodeServFail, "into a tunnel: withheld")
        _ = finished.wait(timeout: .now() + 5)
    }

    func testTheLaneRunsEachJobOnceInOrder() {
        let queue = DispatchQueue(label: "test.routes.order")
        let lane = RouteKernel.PriorityLane()
        var ran: [Int] = []
        let finished = holdQueue(queue, lane: lane, steps: 20, stepMS: 10, yields: true)
        for i in 0..<5 { lane.submit(on: queue) { ran.append(i) } }
        _ = finished.wait(timeout: .now() + 5)
        queue.sync {}
        XCTAssertEqual(ran, [0, 1, 2, 3, 4])
    }

    /// A batch reads the routing table again only after the lane ran something, so it never
    /// calls a route "already correct" that a wildcard install has just changed.
    func testTheLaneSaysWhetherItRanAnything() {
        let queue = DispatchQueue(label: "test.routes.ran")
        let lane = RouteKernel.PriorityLane()
        queue.sync { XCTAssertFalse(lane.drain(), "nothing waiting") }
        queue.suspend()
        lane.submit(on: queue) {}
        XCTAssertTrue(lane.drain(), "one job waiting")
        XCTAssertFalse(lane.drain())
        queue.resume()
        queue.sync {}
    }
}
