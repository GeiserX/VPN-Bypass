// LearnedHandoverTests.swift
// The helper keeps each route a wildcard learned until the app's receipt confirms it has it
// (design R17): a drain reply the app never got is handed out again, and until the receipt the
// route keeps a per-app release off it. Pure value type, compiled into the helper too.

import XCTest
@testable import VPNBypassCore

final class LearnedHandoverTests: XCTestCase {

    private let a = LearnedWildcardRoute(ip: "151.101.1.1", suffix: "cdn.example", gateway: "192.168.1.254")
    private let b = LearnedWildcardRoute(ip: "151.101.1.2", suffix: "cdn.example", gateway: "192.168.1.254")

    func testAReceiptDropsWhatItCoversAndNothingElse() {
        var h = LearnedHandover(instance: "run-1")
        h.record(a)
        let first = h.hand(acknowledging: nil)
        XCTAssertEqual(first.routes, [a])
        XCTAssertEqual(first.ack, WildcardDrainAck(instance: "run-1", last: 1))
        h.record(b)
        let second = h.hand(acknowledging: first.ack)
        XCTAssertEqual(second.routes, [b], "a confirmed route was handed out again")
        XCTAssertFalse(h.holds(ip: a.ip, gateway: a.gateway))
        XCTAssertTrue(h.holds(ip: b.ip, gateway: b.gateway))
        _ = h.hand(acknowledging: second.ack)
        XCTAssertTrue(h.isEmpty)
    }

    /// The reply was lost: the app sends its old receipt, and gets the routes again.
    func testALostReplyIsHandedOutAgain() {
        var h = LearnedHandover(instance: "run-1")
        h.record(a)
        _ = h.hand(acknowledging: nil)   // never reached the app
        XCTAssertTrue(h.holds(ip: a.ip, gateway: a.gateway), "the helper dropped its protection before the receipt")
        XCTAssertEqual(h.hand(acknowledging: nil).routes, [a])
    }

    /// A receipt from an earlier helper run confirms nothing in this one.
    func testAReceiptFromAnotherRunConfirmsNothing() {
        var h = LearnedHandover(instance: "run-2")
        h.record(a)
        let handed = h.hand(acknowledging: WildcardDrainAck(instance: "run-1", last: 99))
        XCTAssertEqual(handed.routes, [a])
        XCTAssertEqual(handed.ack.instance, "run-2")
    }

    /// A route learned again while it waits for its receipt keeps one record.
    func testARouteWaitingForItsReceiptIsNotRecordedTwice() {
        var h = LearnedHandover(instance: "run-1")
        h.record(a)
        let first = h.hand(acknowledging: nil)
        h.record(a)
        XCTAssertEqual(h.hand(acknowledging: nil).routes, [a])
        _ = h.hand(acknowledging: first.ack)
        XCTAssertTrue(h.isEmpty)
        h.record(a)
        XCTAssertEqual(h.hand(acknowledging: nil).routes, [a], "a route learned after its receipt was lost")
    }

    /// An app without receipts gets everything and the helper forgets it, as before 2.12.0.
    func testTheDrainWithoutReceiptsForgetsWhatItHandsOut() {
        var h = LearnedHandover(instance: "run-1")
        h.record(a)
        h.record(b)
        XCTAssertEqual(h.handAll(), [a, b])
        XCTAssertTrue(h.isEmpty)
        XCTAssertFalse(h.holds(ip: a.ip, gateway: a.gateway))
    }
}
