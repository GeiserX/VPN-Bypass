// PerAppSafetyNetTests.swift
// Issue #297: per-app routing beside another transparent proxy stopped all traffic. The safety
// net makes that fail open: connection tests that keep failing while the session runs, with a
// baseline and the network up, stop the session; a test that then passes turns per-app routing
// off for good (until the user turns it on), and one that fails means the network is down, so
// the session starts again and nothing is confirmed again for a while.

import XCTest
@testable import VPNBypassCore
import VPNBypassPolicy

final class PerAppSafetyNetTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 2_000_000_000)

    private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    /// A net with a baseline from turning on, watching a session.
    private func watching() -> PerAppSafetyNet {
        var net = PerAppSafetyNet()
        net.probedWithSessionDown(passed: true, at: t0)
        net.sessionStarted()
        return net
    }

    func testThreeFailuresOverThirtySecondsStartTheConfirmation() {
        var net = watching()
        XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(20)), .none)
        XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(40)), .none)
        XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(60)), .confirm)
        XCTAssertEqual(net.phase, .confirming)
        XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(80)), .none, "one confirmation at a time")
    }

    func testFailuresCloseTogetherOrBrokenByAPassDoNotCount() {
        var net = watching()
        for s in [20.0, 25, 30] { XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(s)), .none) }
        XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(55)), .confirm,
                       "the three newest failures span 30 s now")
        var other = watching()
        _ = other.probed(passed: false, networkUp: true, at: at(20))
        _ = other.probed(passed: false, networkUp: true, at: at(40))
        _ = other.probed(passed: true, networkUp: true, at: at(60))
        XCTAssertEqual(other.probed(passed: false, networkUp: true, at: at(80)), .none, "a pass starts the count over")
    }

    func testNothingCountsWithoutABaselineOrANetwork() {
        var noBaseline = PerAppSafetyNet()
        noBaseline.sessionStarted()
        for s in stride(from: 20.0, through: 200, by: 20) {
            XCTAssertEqual(noBaseline.probed(passed: false, networkUp: true, at: at(s)), .none,
                           "connections that never worked here say nothing about per-app routing")
        }
        var stale = PerAppSafetyNet()
        stale.probedWithSessionDown(passed: true, at: t0)
        stale.sessionStarted()
        for s in stride(from: 600.0, through: 700, by: 20) {
            XCTAssertEqual(stale.probed(passed: false, networkUp: true, at: at(s)), .none, "a baseline lasts 10 minutes")
        }
        var down = watching()
        for s in stride(from: 20.0, through: 200, by: 20) {
            XCTAssertEqual(down.probed(passed: false, networkUp: false, at: at(s)), .none, "no network, no count")
        }
        var sessionBaseline = PerAppSafetyNet()
        sessionBaseline.sessionStarted()
        _ = sessionBaseline.probed(passed: true, networkUp: true, at: at(20))
        _ = sessionBaseline.probed(passed: false, networkUp: true, at: at(40))
        _ = sessionBaseline.probed(passed: false, networkUp: true, at: at(60))
        XCTAssertEqual(sessionBaseline.probed(passed: false, networkUp: true, at: at(80)), .confirm,
                       "a pass earlier in this session is a baseline too")
    }

    func testAPassWithTheSessionStoppedTurnsItOffForGood() {
        var net = watching()
        for s in [20.0, 40, 60] { _ = net.probed(passed: false, networkUp: true, at: at(s)) }
        XCTAssertEqual(net.confirmed(passed: true, at: at(63)), .turnOff)
        XCTAssertEqual(net.phase, .tripped)
        net.sessionStarted()
        XCTAssertEqual(net.phase, .tripped, "latched")
        XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(80)), .none)
        net.reset()
        XCTAssertEqual(net.phase, .idle, "until the user turns it on again")
        XCTAssertTrue(net.hasBaseline(at: at(100)), "the confirming pass is a baseline")
    }

    func testANetworkThatIsDownRestartsAndBacksOffWithoutFlapping() {
        var net = watching()
        for s in [20.0, 40, 60] { _ = net.probed(passed: false, networkUp: true, at: at(s)) }
        XCTAssertEqual(net.confirmed(passed: false, at: at(63)), .restart)
        XCTAssertEqual(net.phase, .backingOff)
        net.sessionStarted()
        XCTAssertEqual(net.phase, .backingOff, "the restart keeps the backoff")
        for s in stride(from: 80.0, through: 1000, by: 20) {
            XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(s)), .none,
                           "no baseline left and a backoff: a down network never loops stops and starts")
        }
        XCTAssertEqual(net.probed(passed: true, networkUp: true, at: at(1020)), .none)
        XCTAssertEqual(net.phase, .watching, "the way out: a test that passes")
        _ = net.probed(passed: false, networkUp: true, at: at(1040))
        _ = net.probed(passed: false, networkUp: true, at: at(1060))
        XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(1080)), .confirm)
    }

    func testTheBackoffDoublesUpToHalfAnHour() {
        var net = PerAppSafetyNet()
        var t: TimeInterval = 0
        var waits: [TimeInterval] = []
        for _ in 0..<5 {
            net.probedWithSessionDown(passed: true, at: at(t))
            net.sessionStarted()
            _ = net.probed(passed: true, networkUp: true, at: at(t))
            for _ in 0..<3 { t += 20; _ = net.probed(passed: false, networkUp: true, at: at(t)) }
            XCTAssertEqual(net.phase, .confirming)
            _ = net.confirmed(passed: false, at: at(t))
            waits.append(net.backoffUntil!.timeIntervalSince(at(t)))
            // A pass does not end the backoff; its time does.
            _ = net.probed(passed: true, networkUp: true, at: at(t + 1))
            XCTAssertEqual(net.phase, .backingOff)
            t += waits.last! + 1
        }
        XCTAssertEqual(waits, [300, 600, 1200, 1800, 1800])
    }

    func testTheProbeTargetsAreAddressesTheExtensionSees() {
        // Literals, so no DNS; public, so the include rule sends them to the extension (a
        // protected range is excluded before the extension ever sees the connect).
        for target in ConnectivityProbe.targets {
            let address = ProtectedRanges.parse(target.host)
            XCTAssertNotNil(address, target.host)
            XCTAssertFalse(ProtectedRanges.contains(address ?? 0), target.host)
        }
        XCTAssertEqual(Set(ConnectivityProbe.targets.map(\.host)).count, 2, "two operators, so one outage is not a stall")
    }
}

// MARK: - The safety net in the manager

@MainActor
final class SafetyNetManagerTests: XCTestCase {
    private var system: FakeFlowEngineSystem!
    private var engine: FlowEngineManager!
    private var enabled = false
    private var clock = Date(timeIntervalSince1970: 2_000_000_000)
    /// The connection test's answer, from whether the session runs and how many tests ran.
    private var works: (_ sessionUp: Bool, _ count: Int) -> Bool = { _, _ in true }
    private var probes = 0
    private let ruleID = UUID()
    private let directID = UUID()

    override func setUp() async throws {
        system = FakeFlowEngineSystem()
        enabled = false
        probes = 0
        clock = Date(timeIntervalSince1970: 2_000_000_000)
        let e = FlowEngineManager(system: system)
        let input = FlowPolicyCompiler.Input(
            mode: .custom,
            processRules: [.init(id: ruleID, pattern: "com.example.App", routeID: directID, order: 0)],
            routes: [.init(id: directID, kind: .direct)],
            physicalInterface: "en0")
        e.inputs = { input }
        e.isEnabled = { [unowned self] in self.enabled }
        e.saveEnabled = { [unowned self] in self.enabled = $0 }
        e.wasActivated = { false }
        e.saveActivated = { _ in }
        e.now = { [unowned self] in self.clock }
        e.sleep = { _ in await Task.yield() }
        e.heartbeatWait = { _ in try? await Task.sleep(nanoseconds: 3_600_000_000_000) }
        e.retryWait = { _ in try? await Task.sleep(nanoseconds: 3_600_000_000_000) }
        e.probe = { [unowned self] in
            self.probes += 1
            return self.works(self.system.session == .connected, self.probes)
        }
        // Each wait moves the clock on by the interval; after 60 tests it stops, so no test
        // leaves a loop spinning.
        e.probeWait = { [unowned self] seconds in
            if self.probes > 60 { try? await Task.sleep(nanoseconds: 3_600_000_000_000) }
            self.clock = self.clock.addingTimeInterval(seconds)
            await Task.yield()
        }
        e.appVersion = "6.6.0"
        e.networkChanged(available: true)
        engine = e
    }

    private func until(_ what: String, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition(), what, file: file, line: line)
    }

    /// The reporter's case: connections work before, stall while the session runs, and work
    /// again once it stops.
    func testStalledConnectionsTurnPerAppRoutingOffAndKeepItOff() async {
        works = { sessionUp, _ in !sessionUp }
        engine.setEnabled(true)
        await until("turned off by the safety net") { engine.state == .failed(.connectionsStalled) }
        XCTAssertFalse(enabled, "the switch is saved off: it stays off until the user turns it on")
        XCTAssertEqual(system.configuration, false, "the configuration is disabled, not left enabled")
        XCTAssertNotEqual(system.session, .connected)
        XCTAssertEqual(engine.status().state, "failed")
        XCTAssertEqual(engine.status().reason, "connectionsStalled")
        XCTAssertEqual(engine.status().safetyNet, "tripped")
        XCTAssertEqual(engine.state.ruleReason, .perAppRoutingFailed)
        let starts = system.starts
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(system.starts, starts, "it does not start again by itself")

        // Turning it on by hand starts over.
        works = { _, _ in true }
        engine.setEnabled(true)
        await until("on again by hand") { engine.state == .active }
        XCTAssertEqual(engine.status().safetyNet, "watching")
    }

    func testADownNetworkRestartsTheSessionInsteadOfTurningItOff() async {
        // Only the baseline before the turn-on passes: the network then goes down for good.
        works = { _, count in count == 1 }
        engine.setEnabled(true)
        await until("the session was stopped and started again") { self.system.starts >= 2 }
        await until("back to active") { engine.state == .active }
        XCTAssertTrue(enabled, "never turned off for a down network")
        await until("the tests ran on") { self.probes > 60 }
        XCTAssertEqual(system.starts, 2, "with no baseline left, the session is not stopped again")
        XCTAssertNotEqual(engine.status().safetyNet, "tripped")
    }

    func testWithoutABaselineFailuresDoNothing() async {
        works = { _, _ in false }
        engine.setEnabled(true)
        await until("active") { engine.state == .active }
        await until("many tests ran") { self.probes > 20 }
        XCTAssertEqual(engine.state, .active)
        XCTAssertEqual(system.starts, 1, "the session was never stopped")
        XCTAssertTrue(enabled)
    }
}
