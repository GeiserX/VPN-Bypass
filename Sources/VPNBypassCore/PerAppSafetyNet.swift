// PerAppSafetyNet.swift
// Turns per-app routing off by itself when connections stall while it runs and work once it
// stops: the case the coexistence guard (`ProxyCoexistence`) cannot see, such as another app's
// transparent proxy it does not recognise, or one that started later (issue #297).
//
// Design: docs/design/NETWORK-EXTENSION-DESIGN.md, 3.7. While the session runs, the app makes a
// short TCP connect to two public addresses every 20 s (`ConnectivityProbe`). The extension sees
// that connect and declines it as the app's own (FlowDecider step 2), so the test goes through
// the same decline path as every app the user did not list. Failures count only while the
// network is up and with a baseline: a test that passed with the session down in the last 10
// minutes, or one that passed since the session started. Three failures in a row, at least 30 s
// and at most 90 s from the first to the last (so failures from before a sleep do not count),
// start the confirmation: the app stops the session, waits for it to go down and tests again, up
// to three times. Passing then is checked once more the other way: the session starts again, and
// only if two tests fail again is per-app routing taken as the cause (a network that came back
// during the confirmation passes them). It is then turned off and stays off, with the reason in
// the log, the General page and `vpnb engine.status`, until the user turns it on. Failing with
// the session down means the network is down: the session starts again, and nothing is confirmed
// again for 5 minutes, then 10, 20 and 30 after each further such confirmation. The baseline is
// kept (a pass since the session started too, across that restart), so a stall whose
// confirmation failed by chance is still caught at the next one. A network that stays down
// restarts the session at most once every 30 minutes. Pure: the manager owns the timer and the
// connects.

import Foundation
import Network

struct PerAppSafetyNet: Equatable {
    /// How often the connection test runs while the session is up.
    static let probeSeconds: TimeInterval = 20
    /// Failed tests in a row that start the confirmation.
    static let failuresToConfirm = 3
    /// The least time from the first of those failures to the last.
    static let minFailingSpan: TimeInterval = 30
    /// The most: older failures (before a sleep, a long outage) are dropped.
    static let maxFailingSpan: TimeInterval = 90
    /// Tests with the session stopped, and how long to wait for it to go down first.
    static let confirmAttempts = 3
    static let sessionDownSeconds: TimeInterval = 10
    /// After the session-down test passed: the session runs again and this many tests in a row,
    /// this far apart, must fail again before per-app routing is turned off.
    static let rechecksToTrip = 2
    static let recheckSeconds: TimeInterval = 5
    /// How long a test that passed with the session down stays a baseline.
    static let baselineSeconds: TimeInterval = 600
    /// After a confirmation that found the network down: no confirmation for this long, then
    /// twice as long after the next one, up to `maxBackoff`.
    static let firstBackoff: TimeInterval = 300
    static let maxBackoff: TimeInterval = 1800

    enum Action: Equatable {
        case none
        /// Stop the session and test again (`confirmed`).
        case confirm
        /// Connections work with the session stopped: start it again and test (`probed`).
        case recheck
        /// Per-app routing stalled connections: turn it off and keep it off.
        case turnOff
        /// The network is down: start the session again.
        case restart
    }

    /// Where it stands; the raw value is `engine.status`'s `safetyNet`.
    enum Phase: String, Equatable {
        /// No session yet.
        case idle
        case watching
        /// The session is stopped for the test that decides.
        case confirming
        /// They worked with it stopped: the session runs again, and tests decide.
        case rechecking
        /// The network was down at the last confirmation: nothing is confirmed until the backoff ends.
        case backingOff
        /// It turned per-app routing off.
        case tripped
    }

    private(set) var phase: Phase = .idle
    private(set) var passedWithSessionDownAt: Date?
    private(set) var passedThisSession = false
    private(set) var failures: [Date] = []
    private(set) var backoffUntil: Date?
    private(set) var nextBackoff: TimeInterval = firstBackoff
    private(set) var recheckFailures = 0
    /// The session is starting again after a confirmation that failed (`.restart`): that start
    /// keeps `passedThisSession`, because it is still the same run of per-app routing.
    private var restartingAfterConfirm = false

    /// A test that passed shows connections work here: one with the session down in the last
    /// `baselineSeconds`, or one since this session started.
    func hasBaseline(at now: Date) -> Bool {
        if passedThisSession { return true }
        guard let t = passedWithSessionDownAt else { return false }
        let age = now.timeIntervalSince(t)
        return age >= 0 && age < Self.baselineSeconds
    }

    /// A test made before the session started (turning per-app routing on).
    mutating func probedWithSessionDown(passed: Bool, at now: Date) {
        if passed { passedWithSessionDownAt = now }
    }

    /// The session connected (again).
    mutating func sessionStarted() {
        if restartingAfterConfirm {
            restartingAfterConfirm = false
        } else {
            passedThisSession = false
        }
        failures = []
        recheckFailures = 0
        if phase != .tripped, phase != .rechecking { phase = backoffUntil == nil ? .watching : .backingOff }
    }

    /// A test made while the session runs.
    mutating func probed(passed: Bool, networkUp: Bool, at now: Date) -> Action {
        if phase == .rechecking { return rechecked(passed: passed, networkUp: networkUp) }
        guard phase == .watching || phase == .backingOff else { return .none }
        if let until = backoffUntil, now >= until || now < until.addingTimeInterval(-Self.maxBackoff) {
            backoffUntil = nil
            phase = .watching
        }
        if passed {
            passedThisSession = true
            failures = []
            return .none
        }
        guard backoffUntil == nil, networkUp, hasBaseline(at: now) else {
            failures = []
            return .none
        }
        failures = Array((failures.filter { now.timeIntervalSince($0) <= Self.maxFailingSpan } + [now])
            .suffix(Self.failuresToConfirm))
        guard failures.count == Self.failuresToConfirm,
              now.timeIntervalSince(failures[0]) >= Self.minFailingSpan else { return .none }
        failures = []
        phase = .confirming
        return .confirm
    }

    /// The test made with the session stopped.
    mutating func confirmed(passed: Bool, at now: Date) -> Action {
        guard phase == .confirming else { return .none }
        if passed {
            passedWithSessionDownAt = now
            phase = .rechecking
            return .recheck
        }
        // The network is down, or the test failed by chance: a pause before the next
        // confirmation, so a down network never stops and starts the session in a loop. The
        // baseline stays, the pass from this session too: a real stall is still caught at the
        // next confirmation, however long after turning on it started.
        restartingAfterConfirm = true
        backoffUntil = now.addingTimeInterval(nextBackoff)
        nextBackoff = min(nextBackoff * 2, Self.maxBackoff)
        phase = .backingOff
        return .restart
    }

    /// A test with the session running again after the session-down test passed: failing again
    /// confirms the stall; passing means the network had only come back meanwhile.
    private mutating func rechecked(passed: Bool, networkUp: Bool) -> Action {
        if passed || !networkUp {
            if passed { passedThisSession = true }
            phase = .watching
            recheckFailures = 0
            return .none
        }
        recheckFailures += 1
        guard recheckFailures >= Self.rechecksToTrip else { return .none }
        phase = .tripped
        return .turnOff
    }

    /// Turned on by hand: starts over, keeping only a recent baseline.
    mutating func reset() {
        let baseline = passedWithSessionDownAt
        self = PerAppSafetyNet()
        passedWithSessionDownAt = baseline
    }
}

/// The safety net's connection test: a TCP connect, no DNS and no data, to two public addresses
/// on port 443; either one getting through within 5 s passes. Made from the app, so the extension
/// declines it as the app's own connection (FlowDecider step 2): the decline path every unlisted
/// app's connection takes.
enum ConnectivityProbe {
    static let targets: [(host: String, port: UInt16)] = [("1.1.1.1", 443), ("8.8.8.8", 443)]
    static let timeoutSeconds: Double = 5

    static func run() async -> Bool {
        await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "com.geiserx.vpn-bypass.connectivity-probe")
            queue.async {
                var done = false
                var failed = 0
                var connections: [NWConnection] = []
                func finish(_ ok: Bool) {
                    guard !done else { return }
                    done = true
                    connections.forEach { $0.cancel() }
                    continuation.resume(returning: ok)
                }
                for target in targets {
                    guard let port = NWEndpoint.Port(rawValue: target.port) else { continue }
                    let connection = NWConnection(host: NWEndpoint.Host(target.host), port: port, using: .tcp)
                    connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            finish(true)
                        case .failed:
                            failed += 1
                            if failed == targets.count { finish(false) }
                        default:
                            break
                        }
                    }
                    connections.append(connection)
                    connection.start(queue: queue)
                }
                queue.asyncAfter(deadline: .now() + timeoutSeconds) { finish(false) }
            }
        }
    }
}
