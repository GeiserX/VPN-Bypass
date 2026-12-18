import XCTest
@testable import VPNBypassPolicy

/// A claimed connect-by-name flow whose lookup on the physical interface gets no answer (a local
/// resolver on loopback, issue #297) is looked up once more through the system's resolver, and
/// that interface's names go unscoped for a while, instead of the flow failing into the VPN.
final class ScopedLookupTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testAFreshInterfaceIsLookedUpOnItsOwnResolvers() {
        XCTAssertEqual(ScopedLookupMemory().scope(for: "en0", at: t0), .interface)
    }

    func testAScopedLookupWithNoAnswerFallsBackOnceAndThenGoesUnscoped() {
        var m = ScopedLookupMemory()
        XCTAssertEqual(m.scopedLookupEnded(on: "en3", answered: false, at: t0), .lookUpUnscoped,
                       "a timeout or failure on the interface's resolvers is followed by an unscoped lookup")
        XCTAssertEqual(m.scope(for: "en3", at: t0.addingTimeInterval(1)), .system,
                       "the next flows skip the 5 s wait")
        XCTAssertEqual(m.scope(for: "en3", at: t0.addingTimeInterval(ScopedLookupMemory.unscopedSeconds - 1)), .system)
        XCTAssertEqual(m.scope(for: "en3", at: t0.addingTimeInterval(ScopedLookupMemory.unscopedSeconds)), .interface,
                       "then the interface's own resolvers are tried again")
        XCTAssertEqual(m.scope(for: "en0", at: t0.addingTimeInterval(1)), .interface, "per interface")
    }

    func testANegativeAnswerIsUsedAsItIsAndClearsTheMemory() {
        var m = ScopedLookupMemory()
        _ = m.scopedLookupEnded(on: "en0", answered: false, at: t0)
        XCTAssertEqual(m.scopedLookupEnded(on: "en0", answered: true, at: t0.addingTimeInterval(400)), .useAnswers,
                       "a resolver that answered, even with no record, is not asked again elsewhere")
        XCTAssertEqual(m.scope(for: "en0", at: t0.addingTimeInterval(401)), .interface)
    }

    func testAClockThatWentBackDoesNotKeepAnInterfaceUnscoped() {
        var m = ScopedLookupMemory()
        _ = m.scopedLookupEnded(on: "en0", answered: false, at: t0)
        XCTAssertEqual(m.scope(for: "en0", at: t0.addingTimeInterval(-10)), .interface)
    }
}
