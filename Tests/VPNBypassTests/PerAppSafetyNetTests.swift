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

    func testAPassWithTheSessionStoppedThenFailuresAgainTurnItOffForGood() {
        var net = watching()
        for s in [20.0, 40, 60] { _ = net.probed(passed: false, networkUp: true, at: at(s)) }
        XCTAssertEqual(net.confirmed(passed: true, at: at(63)), .recheck, "checked once more the other way")
        net.sessionStarted()
        XCTAssertEqual(net.phase, .rechecking, "the restarted session keeps the recheck")
        XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(64)), .none)
        XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(69)), .turnOff)
        XCTAssertEqual(net.phase, .tripped)
        net.sessionStarted()
        XCTAssertEqual(net.phase, .tripped, "latched")
        XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(80)), .none)
        net.reset()
        XCTAssertEqual(net.phase, .idle, "until the user turns it on again")
        XCTAssertTrue(net.hasBaseline(at: at(100)), "the confirming pass is a baseline")
    }

    /// An outage that ends during the confirmation (a VPN that finishes reconnecting, a captive
    /// portal, a flaky link) passes the session-down test, but the restarted session passes too.
    func testANetworkThatCameBackDuringTheConfirmationIsNotAStall() {
        var net = watching()
        for s in [20.0, 40, 60] { _ = net.probed(passed: false, networkUp: true, at: at(s)) }
        XCTAssertEqual(net.confirmed(passed: true, at: at(63)), .recheck)
        net.sessionStarted()
        XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(64)), .none)
        XCTAssertEqual(net.probed(passed: true, networkUp: true, at: at(69)), .none)
        XCTAssertEqual(net.phase, .watching, "connections work with the session up again: not per-app routing")
        var lost = watching()
        for s in [20.0, 40, 60] { _ = lost.probed(passed: false, networkUp: true, at: at(s)) }
        _ = lost.confirmed(passed: true, at: at(63))
        lost.sessionStarted()
        XCTAssertEqual(lost.probed(passed: false, networkUp: false, at: at(64)), .none)
        XCTAssertEqual(lost.phase, .watching, "a recheck with no network decides nothing")
    }

    func testFailuresFromBeforeASleepDoNotCount() {
        var net = watching()
        _ = net.probed(passed: false, networkUp: true, at: at(20))
        _ = net.probed(passed: false, networkUp: true, at: at(40))
        // The Mac slept; on wake the network is up but the VPN still reconnects.
        XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(400)), .none,
                       "the two failures before the sleep are too old to count")
        XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(420)), .none)
        XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(440)), .confirm, "three failures after the wake count")
    }

    func testANetworkThatIsDownRestartsAndBacksOffWithoutFlapping() {
        var net = watching()
        for s in [20.0, 40, 60] { _ = net.probed(passed: false, networkUp: true, at: at(s)) }
        XCTAssertEqual(net.confirmed(passed: false, at: at(63)), .restart)
        XCTAssertEqual(net.phase, .backingOff)
        net.sessionStarted()
        XCTAssertEqual(net.phase, .backingOff, "the restart keeps the backoff")
        for s in stride(from: 80.0, through: 360, by: 20) {
            XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(s)), .none, "nothing is confirmed in the backoff")
        }
        _ = net.probed(passed: false, networkUp: true, at: at(380))
        _ = net.probed(passed: false, networkUp: true, at: at(400))
        XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(420)), .confirm,
                       "the baseline is kept, so the next confirmation can still catch a stall")
        XCTAssertEqual(net.confirmed(passed: false, at: at(423)), .restart)
        net.sessionStarted()
        for s in stride(from: 440.0, through: 2000, by: 20) {
            XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(s)), .none,
                           "after the doubled backoff the turn-on baseline has aged out and no test passed in this session: nothing to compare against")
        }
        XCTAssertEqual(net.probed(passed: true, networkUp: true, at: at(2020)), .none)
        XCTAssertEqual(net.phase, .watching, "the way out: a test that passes")
        _ = net.probed(passed: false, networkUp: true, at: at(2040))
        _ = net.probed(passed: false, networkUp: true, at: at(2060))
        XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(2080)), .confirm)
        XCTAssertEqual(net.confirmed(passed: false, at: at(2083)), .restart)
        net.sessionStarted()
        var confirms = 0
        for s in stride(from: 2100.0, through: 2100 + 7200, by: 20) where net.probed(passed: false, networkUp: true, at: at(s)) == .confirm {
            confirms += 1
            XCTAssertEqual(net.confirmed(passed: false, at: at(s + 3)), .restart)
            net.sessionStarted()
        }
        XCTAssertGreaterThan(confirms, 0, "the pass from this session survives the restart, so it keeps checking")
        XCTAssertEqual(confirms, 5, "after recovery the waits start over at 5, 10, 20, 30 and 30 minutes")
    }

    /// A stall whose session-down test failed by chance (slow teardown, both addresses failing
    /// at that moment) is still caught: the baseline survives, and the next confirmation decides.
    func testAStallWhoseConfirmationFailedByChanceIsCaughtAtTheNextOne() {
        var net = watching()
        for s in [20.0, 40, 60] { _ = net.probed(passed: false, networkUp: true, at: at(s)) }
        XCTAssertEqual(net.confirmed(passed: false, at: at(63)), .restart)
        net.sessionStarted()
        var t = 80.0
        var action = PerAppSafetyNet.Action.none
        while action != .confirm, t < 600 {
            action = net.probed(passed: false, networkUp: true, at: at(t))
            t += 20
        }
        XCTAssertEqual(action, .confirm, "the stall goes on, and it is confirmed again after the backoff")
        XCTAssertEqual(net.confirmed(passed: true, at: at(t)), .recheck)
        net.sessionStarted()
        _ = net.probed(passed: false, networkUp: true, at: at(t + 1))
        XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(t + 6)), .turnOff)
    }

    /// A stall that starts long after turning on: the only baseline is a pass in this session.
    /// A confirmation that failed (slow teardown, both addresses failing at that moment) restarts
    /// the session, and that restart must keep the pass, or the net goes dormant while every
    /// connection stays stalled.
    func testALateStallIsStillCaughtAfterAFailedConfirmation() {
        var net = watching()
        XCTAssertEqual(net.probed(passed: true, networkUp: true, at: at(700)), .none)
        for s in [1000.0, 1020, 1040] { _ = net.probed(passed: false, networkUp: true, at: at(s)) }
        XCTAssertEqual(net.phase, .confirming)
        XCTAssertEqual(net.confirmed(passed: false, at: at(1043)), .restart)
        net.sessionStarted()
        var t = 1060.0
        var action = PerAppSafetyNet.Action.none
        while action != .confirm, t < 1060 + 7200 {
            action = net.probed(passed: false, networkUp: true, at: at(t))
            t += 20
        }
        XCTAssertEqual(action, .confirm, "the pass from this session survives the safety net's own restart")
    }

    func testTheBackoffDoublesUpToHalfAnHour() {
        var net = PerAppSafetyNet()
        var t: TimeInterval = 0
        var waits: [TimeInterval] = []
        for _ in 0..<5 {
            net.probedWithSessionDown(passed: true, at: at(t))
            net.sessionStarted()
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

    func testSequentialTimeoutsFitWithinTheSteadyWindow() {
        var net = PerAppSafetyNet()
        net.sessionStarted(at: t0)
        _ = net.probed(passed: true, networkUp: true, at: at(300))
        // Each wait lasts 120s, plus three five-second timeouts and 15s timer jitter.
        for s in [420.0, 570] { _ = net.probed(passed: false, networkUp: true, at: at(s)) }
        XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(720)), .confirm)
    }

    func testNetworkChangeAbandonsRecheck() {
        var net = watching()
        for s in [20.0, 40, 60] { _ = net.probed(passed: false, networkUp: true, at: at(s)) }
        _ = net.confirmed(passed: true, at: at(61))
        net.sessionStarted(at: at(62))
        _ = net.probed(passed: false, networkUp: true, at: at(63))
        net.networkChanged(at: at(64))
        XCTAssertEqual(net.phase, .watching)
        XCTAssertEqual(net.recheckFailures, 0)
        XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(65)), .none)
    }

    func testSteadyFailuresCanConfirm() {
        var net = PerAppSafetyNet()
        net.sessionStarted(at: t0)
        _ = net.probed(passed: true, networkUp: true, at: at(300))
        for s in [420.0, 540] {
            XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(s)), .none)
            XCTAssertEqual(net.probeInterval(at: at(s)), 120)
        }
        XCTAssertEqual(net.probed(passed: false, networkUp: true, at: at(660)), .confirm)
    }

    func testRecoveredNetworkResetsBackoff() {
        var net = watching()
        for s in [20.0, 40, 60] { _ = net.probed(passed: false, networkUp: true, at: at(s)) }
        _ = net.confirmed(passed: false, at: at(65))
        net.sessionStarted()
        _ = net.probed(passed: true, networkUp: true, at: at(400))
        XCTAssertEqual(net.nextBackoff, 300)
    }

    func testConfigRetainsCustomTargetsAndExplicitOptOut() throws {
        for targets in [[], ["9.9.9.9:443"]] {
            let data = try JSONSerialization.data(withJSONObject: ["safetyNetTargets": targets])
            let settings = try JSONDecoder().decode(FlowEngineSetting.self, from: data)
            let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any]
            XCTAssertEqual(json?["safetyNetTargets"] as? [String], targets)
        }
    }

    func testSequentialProbeStopsAtFirstSuccess() async {
        let targets = FlowEngineSetting().safetyNetTargets.compactMap(ConnectivityProbe.Target.init(rawValue:))
        for succeeds in ["1.1.1.1", "8.8.8.8", "neither"] {
            var dialled = [String]()
            let passed = await ConnectivityProbe.run(targets: targets) { target in
                dialled.append(target.host)
                return target.host == succeeds
            }
            XCTAssertEqual(passed, succeeds != "neither")
            XCTAssertEqual(dialled, succeeds == "1.1.1.1" ? [succeeds] : ["1.1.1.1", "8.8.8.8"])
        }
        for bad in ["host.test:443", "127.0.0.1:80", "1.1.1.1:0"] {
            XCTAssertNil(ConnectivityProbe.Target(rawValue: bad))
        }
    }

    func testTheProbeTargetsAreAddressesTheExtensionSees() {
        // Literals, so no DNS; public, so the include rule sends them to the extension (a
        // protected range is excluded before the extension ever sees the connect).
        let targets = FlowEngineSetting().safetyNetTargets.compactMap(ConnectivityProbe.Target.init(rawValue:))
        for target in targets {
            let address = ProtectedRanges.parse(target.host)
            XCTAssertNotNil(address, target.host)
            XCTAssertFalse(ProtectedRanges.contains(address ?? 0), target.host)
        }
        XCTAssertEqual(Set(targets.map(\.host)).count, 2, "two operators, so one outage is not a stall")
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
        e.configuredTargets = { FlowEngineSetting.defaultTargets }
        e.probe = { [unowned self] _ in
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
        XCTAssertEqual(system.starts, 3,
                       "stopped once more after the first backoff, while the baseline lasts; then never again")
        XCTAssertNotEqual(engine.status().safetyNet, "tripped")
        XCTAssertTrue(enabled)
    }

    /// The first confirmation failed by chance (the session was slow to go down, or both
    /// addresses failed at that moment) while the stall went on: the next one still catches it.
    func testAStallWhoseFirstConfirmationFailedIsStillCaught() async {
        var down = 0
        works = { sessionUp, _ in
            if sessionUp { return false }
            down += 1
            // The baseline passes; every test of the first confirmation fails; later ones pass.
            return down == 1 || down > 1 + PerAppSafetyNet.confirmAttempts
        }
        engine.setEnabled(true)
        await until("turned off at the second confirmation") { engine.state == .failed(.connectionsStalled) }
        XCTAssertFalse(enabled)
        XCTAssertEqual(system.starts, 3, "the first start, the restart after the failed confirmation, the recheck")
    }

    /// An outage that ends while the session is stopped (a VPN that finishes reconnecting after
    /// a wake): the session-down test passes, but so do the tests once the session runs again.
    func testAnOutageThatEndsDuringTheConfirmationDoesNotTurnItOff() async {
        works = { _, count in count == 1 || count > 1 + PerAppSafetyNet.failuresToConfirm }
        engine.setEnabled(true)
        await until("the session was stopped and started again") { self.system.starts >= 2 }
        await until("watching again") { engine.status().safetyNet == "watching" && engine.state == .active }
        XCTAssertTrue(enabled, "not turned off")
        XCTAssertEqual(system.starts, 2)
    }

    /// Turned on again by an import or a profile after a trip, not the switch: the safety net
    /// watches again instead of staying latched.
    func testTurnedOnAgainByAnImportItWatchesAgain() async {
        works = { sessionUp, _ in !sessionUp }
        engine.setEnabled(true)
        await until("tripped") { engine.state == .failed(.connectionsStalled) }
        works = { _, _ in true }
        enabled = true
        engine.inputsChanged()
        await until("on again") { engine.state == .active }
        XCTAssertEqual(engine.status().safetyNet, "watching", "not tripped while the session runs")
        XCTAssertEqual(engine.safetyNet.phase, .watching, "its tests count again")
    }

    /// A trip beside a proxy allowed with Turn On Anyway takes that choice back: the next
    /// turn-on asks again instead of stalling the Mac once more.
    func testATripWithdrawsTurnOnAnyway() async {
        let proxy = CoexistingExtension(kind: .appProxy, name: "Proxifier", provider: "com.initex.proxifier.v3.macos.ProxifierExtension",
                                        team: "NXELXU5YLW", enabled: true, running: true, configurationID: UUID().uuidString)
        engine.readCoexistence = { .complete(ProxyCoexistenceReport(extensions: [proxy])) }
        works = { sessionUp, _ in !sessionUp }
        engine.turnOnAnyway()
        await until("tripped") { engine.state == .failed(.connectionsStalled) }
        XCTAssertEqual(engine.allowedProxies, [], "the stall is the evidence against the allowance")
        XCTAssertNil(engine.status().coexistence, "nothing is said to run beside it while it is off")
        works = { _, _ in true }
        engine.setEnabled(true)
        await until("held by the guard") { engine.state == .blocked(.otherTransparentProxy) }
    }

    func testWithoutABaselineFailuresDoNothing() async {
        works = { _, _ in false }
        engine.setEnabled(true)
        await until("active") { engine.state == .active }
        await until("many tests ran") { self.probes > 20 }
        XCTAssertEqual(engine.status().safetyNet, "noBaseline")
        XCTAssertEqual(engine.state, .active)
        XCTAssertEqual(system.starts, 1, "the session was never stopped")
        XCTAssertTrue(enabled)
    }

    func testFailedSwitchSaveWarnsBeforeRelaunch() async {
        var messages = [String]()
        engine.log = { _, message in messages.append(message) }
        var attempts = 0
        engine.saveEnabled = { [unowned self] on in
            self.enabled = on
            guard !on else { return }
            attempts += 1
            throw CocoaError(.fileWriteNoPermission)
        }
        engine.setEnabled(true)
        await until("active") { self.engine.state == .active }
        engine.setEnabled(false)
        XCTAssertFalse(enabled)
        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(messages.contains { $0.contains("before relaunching") })
    }

    func testOnlyThreeValidTargetsAreUsedAndIgnoredEntriesAreReported() async {
        engine.configuredTargets = { ["9.9.9.9:443", "localhost:80", "1.1.1.1:443", "8.8.8.8:443", "8.8.4.4:443"] }
        var warnings = [String]()
        engine.log = { _, message in if message.contains("safetyNetTargets") { warnings.append(message) } }
        engine.setEnabled(true)
        await until("active") { self.engine.state == .active }
        engine.inputsChanged()
        XCTAssertEqual(engine.activeTargets.targets.map(\.host), ["9.9.9.9", "1.1.1.1", "8.8.8.8"])
        XCTAssertEqual(warnings.count, 1)
        let status = engine.status().textLines.joined()
        XCTAssertTrue(status.contains("1 invalid") && status.contains("1 extra"), status)
        XCTAssertEqual(engine.status().safetyNet, "watching")
    }

    func testNonPublicProbeTargetsCountAsInvalidWithoutUsingSlots() async {
        let invalid = ["0.1.2.3", "10.0.0.1", "100.64.0.1", "100.127.255.255", "127.0.0.1",
                       "169.254.0.1", "172.16.0.1", "172.31.255.255", "192.0.0.8", "192.0.0.170",
                       "192.0.2.1", "192.88.99.2", "192.168.1.1", "198.18.0.1", "198.19.255.255",
                       "198.51.100.1", "203.0.113.1", "224.0.0.1", "240.0.0.1", "255.255.255.255"]
        let valid = ["1.1.1.1", "192.0.0.9", "192.0.0.10"]
        engine.configuredTargets = { (invalid + valid).map { $0 + ":443" } }
        engine.setEnabled(true)
        await until("active") { engine.state == .active }
        XCTAssertEqual(engine.activeTargets.targets.map(\.host), valid)
        let status = engine.status().textLines.joined()
        XCTAssertTrue(status.contains("\(invalid.count) invalid and 0 extra"), status)
    }

    func testLooseIPv4FormsAreInvalidTargets() async {
        let loose = ["1.1", "16843009", "0x01010101", "1.1.1.1%en0", "01.1.1.1.1", "1.1.1.", "１.1.1.1"]
        engine.configuredTargets = { loose.map { $0 + ":443" } + ["8.8.8.8:443"] }
        engine.setEnabled(true)
        await until("active") { engine.state == .active }
        XCTAssertEqual(engine.activeTargets.targets.map(\.host), ["8.8.8.8"])
        let status = engine.status().textLines.joined()
        XCTAssertTrue(status.contains("\(loose.count) invalid and 0 extra"), status)
    }

    func testInvalidTargetsDifferFromOptOut() async {
        engine.configuredTargets = { ["9.9.9.9:abc", "127.0.0.1:80"] }
        var warnings = [String]()
        engine.log = { _, message in if message.contains("safetyNetTargets") { warnings.append(message) } }
        engine.setEnabled(true)
        await until("active") { self.engine.state == .active }
        engine.inputsChanged()
        XCTAssertEqual(probes, 0)
        XCTAssertEqual(engine.status().safetyNet, "invalidTargets")
        XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(warnings.first?.contains("2 invalid") == true)
        engine.configuredTargets = { [] }
        engine.inputsChanged()
        XCTAssertEqual(engine.status().safetyNet, "inactive")
        XCTAssertFalse(engine.status().textLines.joined().contains("invalid"))
    }

    func testChangingTargetsDuringStoppedSampleDropsItsBaseline() async {
        var targets = ["1.1.1.1:443"]
        engine.configuredTargets = { targets }
        works = { [unowned self] up, n in
            if !up && n > 1 {
                targets = ["8.8.8.8:443"]
                self.engine.inputsChanged()
            }
            return !up
        }
        engine.setEnabled(true)
        await until("restarted") { self.probes > 10 || !self.enabled }
        XCTAssertTrue(enabled)
        XCTAssertEqual(engine.status().safetyNet, "noBaseline")
        XCTAssertEqual(system.starts, 2)
    }

    func testNetworkChangeDuringStoppedSampleRestartsWithoutRechecking() async {
        works = { [unowned self] up, n in
            if n == 5 { self.engine.networkChanged(available: true) }
            return !up || n >= 8
        }
        engine.setEnabled(true)
        await until("resumed") { self.probes >= 9 || !self.enabled }
        XCTAssertTrue(enabled)
        XCTAssertEqual(system.starts, 2)
        XCTAssertEqual(engine.status().safetyNet, "watching")
    }

    func testNetworkChangeDuringBaselineDropsInFlightSuccess() async {
        works = { [unowned self] _, n in
            if n == 1 { self.engine.networkChanged(available: true) }
            return n == 1
        }
        engine.setEnabled(true)
        await until("monitoring") { self.probes > 10 }
        XCTAssertEqual(engine.status().safetyNet, "noBaseline")
        XCTAssertEqual(system.stops, 0)
    }

    func testNetworkChangeDropsInFlightSuccess() async {
        works = { [unowned self] _, n in
            if n == 2 { self.engine.networkChanged(available: true) }
            return n == 2
        }
        engine.setEnabled(true)
        await until("resumed") { self.probes > 10 }
        XCTAssertEqual(engine.status().safetyNet, "noBaseline")
        XCTAssertEqual(system.stops, 0)
    }

    private func approveProxy() {
        let proxy = CoexistingExtension(kind: .appProxy, name: "Proxy", provider: "test.proxy", enabled: true, running: true,
                                        configurationID: UUID().uuidString)
        engine.readCoexistence = { .complete(.init(extensions: [proxy])) }
        engine.turnOnAnyway()
    }

    func testApprovedRelaunchCanConfirmAStallWithoutABaseline() async {
        enabled = true
        system.configuration = true
        system.sessionOnLoad = .connected
        works = { up, _ in !up }
        // A fresh CLI approval during launch, before the guard's first scan completes.
        approveProxy()
        engine.begin()
        await until("stall or unattended probes") { self.engine.state == .failed(.connectionsStalled) || self.probes > 10 }
        XCTAssertEqual(engine.state, .failed(.connectionsStalled))
        XCTAssertFalse(enabled)
        XCTAssertTrue(engine.allowedProxies.isEmpty)
        XCTAssertEqual(system.starts, 1)
    }

    func testApprovedUnreachableTargetsStopOnlyOnce() async {
        var stopsAfterRestart: Int?
        works = { [unowned self] up, _ in
            if up && stopsAfterRestart == nil && self.system.starts == 2 { stopsAfterRestart = self.system.stops }
            return false
        }
        approveProxy()
        await until("60 samples with unreachable targets") { self.probes > 60 }
        XCTAssertTrue(engine.safetyNet.unbaselinedTestFailed)
        XCTAssertEqual(stopsAfterRestart, 1)
        XCTAssertEqual(system.stops - (stopsAfterRestart ?? 0), 0, "no further interruptions without a baseline")
        XCTAssertEqual(engine.status().safetyNet, "noBaseline")
        XCTAssertEqual(engine.state, .active)
    }

    func testApprovedRecoveryStatusBeforeFirstComparison() async {
        works = { _, _ in false }
        engine.probeWait = { _ in try? await Task.sleep(nanoseconds: 3_600_000_000_000) }
        approveProxy()
        await until("first running check") { self.probes >= 2 }
        XCTAssertFalse(engine.safetyNet.unbaselinedTestFailed)
        XCTAssertEqual(engine.status().safetyNet, "recoveryArmed")
        XCTAssertTrue(engine.status().textLines.joined().contains("recoveryArmed"))
        XCTAssertEqual(system.stops, 0)
    }

    func testNetworkChangeDuringComparisonKeepsRunningBaseline() async {
        works = { [unowned self] up, n in
            if n == 6 {
                XCTAssertFalse(up, "the session is stopped for comparison")
                self.engine.networkChanged(available: true)
            }
            return n == 2 || (!up && n >= 6)
        }
        engine.setEnabled(true)
        await until("new comparison or unattended probes") { self.engine.state == .failed(.connectionsStalled) || self.probes > 20 }
        XCTAssertEqual(engine.state, .failed(.connectionsStalled))
        XCTAssertEqual(system.starts, 3, "discard the interrupted comparison and confirm again on the new path")
    }

    private func checkNewComparison(after change: @escaping @MainActor () -> Void) async {
        var changed = false
        works = { [unowned self] up, n in
            if n == 30 {
                changed = true
                XCTAssertEqual(self.system.stops, 1)
                XCTAssertTrue(self.engine.safetyNet.unbaselinedTestFailed)
                change()
                XCTAssertFalse(self.engine.safetyNet.unbaselinedTestFailed)
            }
            return changed && !up
        }
        approveProxy()
        await until("new comparison or unattended probes") { self.engine.state == .failed(.connectionsStalled) || self.probes > 60 }
        XCTAssertTrue(changed)
        XCTAssertEqual(engine.state, .failed(.connectionsStalled))
    }

    func testNetworkChangeRearmsApprovedComparison() async {
        await checkNewComparison { [unowned self] in self.engine.networkChanged(available: true) }
    }

    func testTargetChangeRearmsApprovedComparison() async {
        await checkNewComparison { [unowned self] in
            self.engine.configuredTargets = { ["9.9.9.9:443"] }
            self.engine.inputsChanged()
        }
    }

    func testNewApprovalRearmsComparison() async {
        await checkNewComparison { [unowned self] in self.engine.turnOnAnyway() }
    }

    func testDisabledMakesNoConnections() async {
        engine.configuredTargets = { [] }
        engine.setEnabled(true)
        await until("active") { self.engine.state == .active }
        XCTAssertEqual(probes, 0)
        XCTAssertEqual(engine.status().safetyNet, "inactive")
    }

    func testRepeatedEnablePreservesMonitoring() async {
        engine.setEnabled(true)
        await until("active") { engine.state == .active && self.probes > 2 }
        engine.setEnabled(true)
        engine.turnOnAnyway()
        XCTAssertEqual(engine.status().safetyNet, "watching")
    }

    func testGuardAbortsRecheck() async {
        let proxy = CoexistingExtension(kind: .appProxy, name: "Proxifier", enabled: true, running: true)
        engine.readCoexistence = { [unowned self] in .complete(.init(extensions: self.system.stops > 0 ? [proxy] : [])) }
        works = { up, _ in !up }
        engine.setEnabled(true)
        await until("blocked") { self.engine.state == .blocked(.otherTransparentProxy) }
        XCTAssertNotEqual(engine.status().safetyNet, "rechecking")
        XCTAssertEqual(system.configuration, false)
    }

    func testFailedRestartAbortsRecheck() async {
        works = { [unowned self] up, n in
            if n > 1 && !up { self.system.connectOnStart = false }
            return !up
        }
        engine.setEnabled(true)
        await until("failed") { self.engine.state == .failed(.startFailed) }
        XCTAssertNotEqual(engine.status().safetyNet, "rechecking")
    }

    func testStopTimeoutIsNotASessionDownSample() async {
        system.ignoreStop = true
        works = { _, n in n == 1 || n == 5 }
        engine.setEnabled(true)
        await until("resumed") { self.probes > 10 || !self.enabled }
        XCTAssertTrue(enabled)
        XCTAssertNotEqual(engine.status().safetyNet, "tripped")
    }

    func testLateComparisonDisconnectPreservesTheCrashRetry() async {
        system.ignoreStop = true
        works = { _, n in n == 1 || n >= 5 }
        engine.probeWait = { [unowned self] seconds in
            if self.probes >= 5 { try? await Task.sleep(nanoseconds: 3_600_000_000_000); return }
            self.clock.addTimeInterval(seconds)
            await Task.yield()
        }
        engine.setEnabled(true)
        await until("adopted after timeout") { probes == 5 && engine.state == .active }
        XCTAssertEqual(system.stops, 1)
        XCTAssertEqual(system.starts, 1)

        system.ignoreStop = false
        system.session = .disconnected
        system.onSessionChange?()
        system.onSessionChange?() // Two queued notifications can both read the same down status.
        await until("recovered from the delayed stop") { system.starts == 2 && engine.state == .active }

        system.crash()
        await until("first real crash handled") { !enabled || (system.starts == 3 && engine.state == .active) }
        XCTAssertTrue(enabled)
        XCTAssertEqual(engine.state, .active)
        XCTAssertEqual(system.starts, 3)

        system.crash()
        await until("second real crash still turns it off") { engine.state == .failed(.stoppedTwice) }
    }

    func testSteadyCadenceAndNetworkChange() async {
        var intervals = [TimeInterval]()
        engine.probeWait = { [unowned self] seconds in
            intervals.append(seconds)
            if intervals.count > 17 { try? await Task.sleep(nanoseconds: 3_600_000_000_000); return }
            self.clock.addTimeInterval(seconds)
            if intervals.count == 16 {
                self.engine.networkChanged(available: true)
                try? await Task.sleep(nanoseconds: 3_600_000_000_000)
            }
            await Task.yield()
        }
        engine.setEnabled(true)
        await until("steady and changed") { intervals.count >= 17 }
        XCTAssertEqual(Array(intervals.prefix(17)), Array(repeating: 20.0, count: 15) + [120, 20])
        engine.setEnabled(false)
    }
}
