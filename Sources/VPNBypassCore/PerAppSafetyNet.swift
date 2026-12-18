// PerAppSafetyNet.swift
// Turns per-app routing off by itself when connections stall while it runs and work once it
// stops: the case the coexistence guard (`ProxyCoexistence`) cannot see, such as another app's
// transparent proxy it does not recognise, or one that started later (issue #297).
//
// Design: docs/design/NETWORK-EXTENSION-DESIGN.md, 3.7. While the session runs, the app makes a
// short TCP connect to a configured address (`ConnectivityProbe`). The extension sees
// that connect and declines it as the app's own (FlowDecider step 2), so the test goes through
// the same decline path as every app the user did not list. Failures count only while the
// network is up. Normally they need a baseline: a test that passed with the session down in the last 10
// minutes, or one that passed since the session started. A session approved beside another proxy
// may already be stalled, so it gets one stopped comparison without a baseline. If that fails,
// wait for a pass, a network or target change, or fresh approval before interrupting it again.
// Three failures in a row, at least 30 s apart overall and within two waits plus probe time and jitter,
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
    /// After the first five minutes, check every two minutes.
    static let steadyProbeSeconds: TimeInterval = 120
    static let frequentProbeWindow: TimeInterval = 300
    /// Failed tests in a row that start the confirmation.
    static let failuresToConfirm = 3
    /// The least time from the first of those failures to the last.
    static let minFailingSpan: TimeInterval = 30
    /// Allow for timer jitter in addition to the connection timeouts across two waits.
    static let sampleSlack: TimeInterval = 50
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
    /// No target answered even with the session down. Approval alone cannot justify another stop.
    private(set) var unbaselinedTestFailed = false
    private(set) var failures: [Date] = []
    private(set) var backoffUntil: Date?
    private(set) var nextBackoff: TimeInterval = firstBackoff
    private(set) var recheckFailures = 0
    private(set) var sessionStartedAt: Date?
    /// The session is starting again after a failed or interrupted confirmation. That start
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
    mutating func sessionStarted(at now: Date = Date()) {
        if restartingAfterConfirm {
            restartingAfterConfirm = false
        } else {
            passedThisSession = false
        }
        failures = []
        recheckFailures = 0
        sessionStartedAt = now
        if phase != .tripped, phase != .rechecking { phase = backoffUntil == nil ? .watching : .backingOff }
    }

    func canCheckWithoutBaseline(approvedProxy: Bool) -> Bool {
        approvedProxy && !unbaselinedTestFailed
    }

    mutating func approvalGranted() {
        unbaselinedTestFailed = false
    }

    mutating func networkChanged(at now: Date) {
        unbaselinedTestFailed = false
        // Keep ordinary monitoring history, but a stopped/running comparison must be
        // completed on one path. The manager still owns restarting the stopped session.
        if phase == .confirming {
            phase = .watching
            restartingAfterConfirm = true
        }
        abortRecheck()
        sessionStartedAt = now
        failures = []
    }

    func probeInterval(at now: Date) -> TimeInterval {
        guard let started = sessionStartedAt,
              now.timeIntervalSince(started) >= 0,
              now.timeIntervalSince(started) < Self.frequentProbeWindow else { return Self.steadyProbeSeconds }
        return Self.probeSeconds
    }

    mutating func abortRecheck() {
        guard phase == .rechecking else { return }
        phase = .watching
        recheckFailures = 0
        restartingAfterConfirm = false
    }

    /// A test made while the session runs.
    mutating func probed(passed: Bool, networkUp: Bool, at now: Date,
                         approvedProxy: Bool = false, targetCount: Int = ConnectivityProbe.maxTargets) -> Action {
        if phase == .rechecking { return rechecked(passed: passed, networkUp: networkUp) }
        guard phase == .watching || phase == .backingOff else { return .none }
        if let until = backoffUntil, now >= until || now < until.addingTimeInterval(-Self.maxBackoff) {
            backoffUntil = nil
            phase = .watching
        }
        if passed {
            passedThisSession = true
            failures = []
            if backoffUntil == nil { nextBackoff = Self.firstBackoff }
            return .none
        }
        guard backoffUntil == nil, networkUp,
              hasBaseline(at: now) || canCheckWithoutBaseline(approvedProxy: approvedProxy) else {
            failures = []
            return .none
        }
        let round = probeInterval(at: now) + Double(targetCount) * ConnectivityProbe.timeoutSeconds
        let maxSpan = Double(Self.failuresToConfirm - 1) * round + Self.sampleSlack
        failures = Array((failures.filter { (0...maxSpan).contains(now.timeIntervalSince($0)) } + [now])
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
        if !hasBaseline(at: now) { unbaselinedTestFailed = true }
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
            if passed { passedThisSession = true; nextBackoff = Self.firstBackoff }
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

/// A TCP handshake, with no DNS or application data. A local or protected destination
/// would never reach the extension's decline path.
enum ConnectivityProbe {
    struct Target: Equatable, Sendable {
        let host: String
        let port: UInt16

        init?(rawValue: String) {
            let pieces = rawValue.split(separator: ":", omittingEmptySubsequences: false)
            guard pieces.count == 2, let port = UInt16(pieces[1]), port > 0,
                  let address = Self.strictIPv4(pieces[0]), Self.isPublic(address) else { return nil }
            self.host = address.rawValue.map(String.init).joined(separator: ".")
            self.port = port
        }

        /// Four dotted decimal octets only. `IPv4Address` also takes `1.1`, `16843009`, hex
        /// and `%scope` forms, so a typo could probe a host other than the one written.
        private static func strictIPv4(_ text: Substring) -> IPv4Address? {
            let parts = text.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 4, parts.allSatisfy({ !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) && UInt8($0) != nil })
            else { return nil }
            return IPv4Address(String(text))
        }

        /// Public unicast only. IANA's IPv4 Special-Purpose Address Registry lists two
        /// globally reachable anycast exceptions in the protocol assignment block.
        private static func isPublic(_ address: IPv4Address) -> Bool {
            let b = address.rawValue
            switch (b[0], b[1], b[2], b[3]) {
            case (192, 0, 0, 9), (192, 0, 0, 10): return true
            case (0, _, _, _), (10, _, _, _), (100, 64...127, _, _), (127, _, _, _),
                 (169, 254, _, _), (172, 16...31, _, _), (192, 168, _, _),
                 (192, 0, 0, _), (192, 88, 99, _), (198, 18...19, _, _),
                 (192, 0, 2, _), (198, 51, 100, _), (203, 0, 113, _),
                 (224...255, _, _, _):
                return false
            default: return true
            }
        }
    }

    static let timeoutSeconds: Double = 5
    static let maxTargets = 3

    /// Keep invalid input (which may contain private names) out of logs and diagnostics.
    struct Configuration {
        let targets: [Target]
        let warning: String?

        init(_ entries: [String]) {
            var valid = [Target]()
            var invalid = 0
            var extra = 0
            for entry in entries {
                guard let target = Target(rawValue: entry) else { invalid += 1; continue }
                if valid.count < maxTargets { valid.append(target) } else { extra += 1 }
            }
            targets = valid
            warning = invalid + extra == 0 ? nil
                : "safetyNetTargets ignored \(invalid) invalid and \(extra) extra entries (limit \(maxTargets) public IPv4:port targets)"
        }
    }

    static func run(targets: [Target], connect: (Target) async -> Bool = runOne) async -> Bool {
        for target in targets {
            guard !Task.isCancelled else { return false }
            if await connect(target) { return true }
        }
        return false
    }

    private static func runOne(_ target: Target) async -> Bool {
        guard let port = NWEndpoint.Port(rawValue: target.port) else { return false }
        let connection = NWConnection(host: NWEndpoint.Host(target.host), port: port, using: .tcp)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let queue = DispatchQueue(label: "com.geiserx.vpn-bypass.connectivity-probe")
                queue.async {
                    var done = false
                    func finish(_ ok: Bool) {
                        guard !done else { return }
                        done = true
                        connection.stateUpdateHandler = nil
                        connection.cancel()
                        continuation.resume(returning: ok)
                    }
                    connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready: finish(true)
                        case .failed, .cancelled: finish(false)
                        default: break
                        }
                    }
                    connection.start(queue: queue)
                    queue.asyncAfter(deadline: .now() + timeoutSeconds) { finish(false) }
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }
}
