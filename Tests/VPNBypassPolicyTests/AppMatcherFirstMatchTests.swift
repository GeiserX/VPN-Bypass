// AppMatcherFirstMatchTests.swift
// `AppMatcher.firstMatch` is the one matcher both per-app routing methods use (issue #297, design
// B.2 and R13): the extension through `FlowDecider.firstMatch`, the Routes method directly. These
// are the cases the extension's matching always had.

import XCTest
@testable import VPNBypassPolicy

final class AppMatcherFirstMatchTests: XCTestCase {
    private func m(_ id: String, _ pattern: String, _ egress: FlowEgress = .direct(interface: nil)) -> AppMatcher {
        AppMatcher(ruleID: id, kind: AppMatcher.kind(of: pattern), pattern: pattern, egress: egress)
    }

    func testABundleIDMatchesItselfAndItsDotChildrenOnly() {
        let matchers = [m("a", "com.example.App")]
        XCTAssertEqual(AppMatcher.firstMatch(matchers, signingIdentifier: "com.example.App", executablePath: { nil })?.ruleID, "a")
        XCTAssertEqual(AppMatcher.firstMatch(matchers, signingIdentifier: "com.example.App.helper", executablePath: { nil })?.ruleID, "a")
        XCTAssertNil(AppMatcher.firstMatch(matchers, signingIdentifier: "com.example.AppX", executablePath: { nil }))
        XCTAssertNil(AppMatcher.firstMatch(matchers, signingIdentifier: "com.example", executablePath: { nil }))
    }

    func testADotlessNameMatchesTheExecutablesLastPathComponent() {
        let matchers = [m("v", "vlc")]
        XCTAssertEqual(AppMatcher.firstMatch(matchers, signingIdentifier: "org.videolan.vlc",
                                             executablePath: { "/Applications/VLC.app/Contents/MacOS/vlc" })?.ruleID, "v")
        XCTAssertNil(AppMatcher.firstMatch(matchers, signingIdentifier: "org.videolan.vlc",
                                           executablePath: { "/Applications/VLC.app/Contents/MacOS/VLC" }))
        XCTAssertNil(AppMatcher.firstMatch(matchers, signingIdentifier: "x", executablePath: { nil }))
    }

    func testTheFirstMatcherWinsWhateverItsRoute() {
        let matchers = [m("vpn", "com.example", .vpnDefault), m("direct", "com.example.App")]
        XCTAssertEqual(AppMatcher.firstMatch(matchers, signingIdentifier: "com.example.App", executablePath: { nil })?.ruleID, "vpn")
    }

    func testThePathIsReadOnceAndOnlyForANameMatcher() {
        var reads = 0
        let path = { () -> String? in reads += 1; return "/usr/bin/curl" }
        _ = AppMatcher.firstMatch([m("a", "com.example.App")], signingIdentifier: "com.example.App", executablePath: path)
        XCTAssertEqual(reads, 0)
        _ = AppMatcher.firstMatch([m("a", "wget"), m("b", "ssh"), m("c", "curl")], signingIdentifier: "", executablePath: path)
        XCTAssertEqual(reads, 1)
    }

    func testAnEmptyPatternMatchesNothing() {
        XCTAssertNil(AppMatcher.firstMatch([m("a", "")], signingIdentifier: "", executablePath: { "/x/" }))
    }

    /// The extension's decision still reads the same matcher.
    func testTheDecidersFirstMatchIsTheSharedOne() {
        let matchers = [m("a", "com.example"), m("b", "curl")]
        let flows: [(String, String?)] = [("com.example.App", nil), ("com.other", "/usr/bin/curl"), ("com.other", "/bin/sh")]
        for (sid, path) in flows {
            let f = FlowFacts(signingIdentifier: sid, remote: .ipv4(0x0808_0808), isBound: false, transport: .tcp,
                              executablePath: { path }, team: { .none })
            XCTAssertEqual(FlowDecider.firstMatch(matchers, f)?.ruleID,
                           AppMatcher.firstMatch(matchers, signingIdentifier: sid, executablePath: { path })?.ruleID)
        }
    }

    func testTheDeclineListsArePublic() {
        XCTAssertTrue(FlowDecider.systemIdentifiers.contains("com.apple.mDNSResponder"))
        XCTAssertTrue(FlowDecider.ownIdentifiers.contains("com.geiserx.vpn-bypass"))
        XCTAssertTrue(FlowDecider.protectedTeams.contains("NXELXU5YLW"))
    }
}
