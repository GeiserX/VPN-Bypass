import Foundation
import Network
import NetworkExtension
import VPNBypassPolicy

/// Carries one claimed TCP flow over an `nw_connection_t` scoped to the physical interface
/// (design 3.5, ported from the spike's `TCPRelay.swift`). One read in flight per direction, so
/// each direction buffers at most one chunk (unbounded buffering gets a provider jetsam-killed).
/// No idle timeout: a long-lived connection stays up as long as both ends keep it.
@available(macOS 15, *)
final class TCPRelay {
    typealias Count = (FlowLedger.Counter, Int) -> Void
    /// Called once: true when the outbound connection got ready, false when it never did.
    typealias Egress = (Bool) -> Void

    /// A connection that never gets ready (waiting for a route, an interface gone) is given up
    /// after this long; the TCP connect timeout covers the plain refusals.
    static let giveUpSeconds: Double = 10
    /// The most one read takes from the server at once.
    static let chunk = 65536
    /// A claimed name's answer that is not ready this long after its connect started gives way
    /// to the next answer, while there is one: a blackholed address may never fail by itself.
    static let nextAnswerSeconds: Double = 3

    /// Where the flow goes: an address, or a host name that is looked up on the interface and
    /// checked first (design 3.5 step 4, `NameAnswer`).
    enum Target {
        case endpoint(nw_endpoint_t)
        case name(String, port: String)
    }

    private let flow: NEAppProxyTCPFlow
    private let target: Target
    private let parameters: nw_parameters_t
    private var connection: nw_connection_t?
    private var lookup: NameLookup?
    /// A claimed name's answers not tried yet, all of them safe (`NameAnswer.check`), and its port.
    private var nextAnswers: [UInt32] = []
    private var answerPort = ""
    /// Counts connect attempts, so a timer or a handler of an attempt given up does nothing.
    private var attempt = 0
    private let queue: DispatchQueue
    private let interfaceName: String
    /// Which resolver a claimed name is looked up on, shared by every relay (`ScopedLookupMemory`).
    private let scopes: LookupScopes
    /// Raised each time the give-up timer is set again, so an earlier timer does nothing.
    private var giveUpRound = 0
    private let count: Count
    private var onEgress: Egress?
    private var opened = false
    /// The outbound connection got ready; the flow's own open may still be pending. From here
    /// on no next answer is tried: the connection that got ready is the flow's.
    private var readied = false
    /// A connect of this flow was refused or reset by its server, so the interface reaches it,
    /// even when a later answer's connect timed out.
    private var serverReached = false
    private var finished = false
    private var upDone = false
    private var downDone = false
    private var bytesUp = 0
    private var bytesDown = 0
    private var retainSelf: TCPRelay?

    /// `parameters` must already carry the flow's metadata (`flow.setMetadata`): only a
    /// connection created from them afterwards is attributed to the original app.
    init(flow: NEAppProxyTCPFlow, target: Target, parameters: nw_parameters_t, interfaceName: String,
         queue: DispatchQueue, scopes: LookupScopes, count: @escaping Count, onEgress: @escaping Egress) {
        self.flow = flow
        self.target = target
        self.parameters = parameters
        self.queue = queue
        self.interfaceName = interfaceName
        self.scopes = scopes
        self.count = count
        self.onEgress = onEgress
    }

    private func reportEgress(_ ok: Bool) {
        onEgress?(ok)
        onEgress = nil
    }

    func start() {
        retainSelf = self
        count(.active, 1)
        scheduleGiveUp()
        queue.async {
            guard !self.finished else { return }
            switch self.target {
            case .endpoint(let endpoint): self.connect(endpoint)
            case .name(let name, let port): self.resolve(name, port: port)
            }
        }
    }

    /// Waiting (no route, interface down) never turns into failed by itself; a lookup that
    /// hangs is covered too. Set again, from then, when a name is looked up a second time.
    private func scheduleGiveUp() {
        giveUpRound += 1
        let round = giveUpRound
        queue.asyncAfter(deadline: .now() + Self.giveUpSeconds) { [weak self] in
            guard let self, self.giveUpRound == round, !self.opened, !self.finished else { return }
            self.fail(nil)
        }
    }

    /// Looks the name up on the egress interface and dials the first answer, unless any answer
    /// is protected: then the flow is closed, since a claimed flow cannot be handed back, and the
    /// app sees a failed connect. A name that points into a private network is never reached
    /// past the VPN: one the app resolves itself arrives by address, which the excluded ranges keep.
    /// When the interface's resolvers do not answer (a local resolver on loopback, issue #297),
    /// the name is looked up once through the system's resolver instead (`ScopedLookupMemory`);
    /// its answers pass the same check, and the connection still leaves on the interface.
    private func resolve(_ name: String, port: String) {
        // An interface that is gone fails the connect: the connection is scoped to it.
        let index = if_nametoindex(interfaceName)
        guard index != 0 else { fail(nil); return }
        let scoped = scopes.memory.scope(for: interfaceName, at: Date()) == .interface
        lookUp(name, port: port, interfaceIndex: scoped ? index : 0)
    }

    /// One lookup; index 0 asks the system's resolver (the VPN's, or a local one), any other
    /// index that interface's resolvers.
    private func lookUp(_ name: String, port: String, interfaceIndex: UInt32) {
        lookup = NameLookup.start(name, interfaceIndex: interfaceIndex, queue: queue) { [weak self] answers, answered in
            guard let self, !self.finished else { return }
            self.lookup = nil
            if interfaceIndex != 0,
               self.scopes.memory.scopedLookupEnded(on: self.interfaceName, answered: answered, at: Date()) == .lookUpUnscoped {
                // Not the interface's fault, and the flow has not failed: its health is left alone.
                self.count(.nameLookupUnscoped, 1)
                self.scheduleGiveUp()
                self.lookUp(name, port: port, interfaceIndex: 0)
                return
            }
            // Without the interfaces a tunnel's own network cannot be checked: fail, never dial.
            // A failed read of this Mac's addresses says nothing of the interface's health.
            guard let addresses = NameLookup.interfaceAddresses() else {
                self.onEgress = nil
                self.fail(nil)
                return
            }
            switch NameAnswer.check(answers, tunnelNetworks: NameAnswer.tunnelNetworks(addresses)) {
            case .dial(let safe):
                self.answerPort = port
                self.nextAnswers = safe
                self.connectNextAnswer()
            case .protected:
                // Not a failure of the interface: its health is left alone.
                self.onEgress = nil
                self.count(.nameProtected, 1)
                self.closeAll(NSError(domain: NEAppProxyErrorDomain, code: NEAppProxyFlowError.hostUnreachable.rawValue))
            case .noAnswer:
                // The lookup asks for A records only: an IPv6-only or unknown name has none, and
                // the interface whose resolver answered works, so its health is left alone. A
                // lookup that timed out or failed counts against it.
                if answered { self.onEgress = nil }
                self.fail(nil)
            }
        }
    }

    /// Dials the next of a claimed name's answers, all of them checked safe; the relay never
    /// dials an answer `NameAnswer.check` did not pass, so a protected one is never tried.
    private func connectNextAnswer() {
        guard !nextAnswers.isEmpty else { fail(nil); return }
        let address = nextAnswers.removeFirst()
        self.connect(nw_endpoint_create_host(ProtectedRanges.dotted(address), answerPort))
        guard !nextAnswers.isEmpty else { return }
        let thisAttempt = attempt
        queue.asyncAfter(deadline: .now() + Self.nextAnswerSeconds) { [weak self] in
            guard let self, self.attempt == thisAttempt, !self.readied, !self.finished else { return }
            self.connectFailed(nil)
        }
    }

    /// A connect that failed before it got ready: on to the next answer of a claimed name
    /// when one is left, otherwise the flow fails. The connection given up is cancelled without
    /// ending the relay.
    private func connectFailed(_ error: nw_error_t?) {
        if Self.reachedServer(error) { serverReached = true }
        guard !readied, !finished, !nextAnswers.isEmpty, let old = connection else { fail(error); return }
        attempt += 1
        connection = nil
        nw_connection_cancel(old)
        connectNextAnswer()
    }

    private func connect(_ endpoint: nw_endpoint_t) {
        let connection = nw_connection_create(endpoint, parameters)
        self.connection = connection
        let thisAttempt = attempt
        nw_connection_set_queue(connection, queue)
        nw_connection_set_state_changed_handler(connection) { [weak self] state, error in
            // A connection given up for the next answer reports its own cancel: not the relay's.
            guard let self, self.attempt == thisAttempt else { return }
            switch state {
            case nw_connection_state_ready: self.ready()
            case nw_connection_state_failed: self.connectFailed(error)
            // Waiting before it ever got ready means no route out the interface: try the next
            // answer, or fail now rather than hold the app's connect until the give-up timer.
            case nw_connection_state_waiting where !self.opened: self.connectFailed(error)
            case nw_connection_state_cancelled: self.finish()
            default: break
            }
        }
        nw_connection_start(connection)
    }

    private func ready() {
        readied = true
        reportEgress(true)
        guard let connection else { return }
        var onInterface = false
        if let path = nw_connection_copy_current_path(connection) {
            nw_path_enumerate_interfaces(path) { iface in
                if String(cString: nw_interface_get_name(iface)) == self.interfaceName { onInterface = true }
                return true
            }
        }
        if !onInterface { count(.egressOffInterface, 1) }
        flow.open(withLocalFlowEndpoint: nil) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                guard !self.finished else { return }
                if error != nil {
                    self.count(.flowOpenFailed, 1)
                    self.closeAll(Self.aborted)
                    return
                }
                self.opened = true
                self.pumpUp()
                self.pumpDown()
            }
        }
    }

    private func fail(_ error: nw_error_t?) {
        guard !finished else { return }
        if !opened {
            // A server that refused or reset the connect was reached: the interface has a route,
            // so it counts as a working interface, and one app's refused connects never stop
            // every listed app using it (`EgressHealth`).
            reportEgress(serverReached || Self.reachedServer(error))
            count(.egressFailed, 1)
            ProxyLog.event(.egressFailed, error.map { Int(nw_error_get_error_code($0)) } ?? -1)
            // A claimed flow cannot be handed back: close it so the app sees a failed connect.
            closeAll(NSError(domain: NEAppProxyErrorDomain, code: NEAppProxyFlowError.hostUnreachable.rawValue))
            return
        }
        count(.aborted, 1)
        closeAll(Self.aborted)
    }

    /// The connect failed because the server answered it (refused or reset), not for want of a
    /// route out the interface.
    static func reachedServer(_ error: nw_error_t?) -> Bool {
        guard let error, nw_error_get_error_domain(error) == nw_error_domain_posix else { return false }
        let code = nw_error_get_error_code(error)
        return code == ECONNREFUSED || code == ECONNRESET
    }

    /// App to server.
    private func pumpUp() {
        guard let connection else { return }
        flow.readData { [weak self] data, error in
            guard let self else { return }
            self.queue.async {
                guard !self.finished else { return }
                if error != nil { self.count(.appReset, 1); self.closeAll(Self.aborted); return }
                guard let data, !data.isEmpty else {
                    // EOF from the app: half-close towards the server, and finish only once that
                    // final send is done, so the connection is not cancelled under it.
                    nw_connection_send(connection, nil, _nw_content_context_final_send, true) { sendError in
                        self.queue.async {
                            guard !self.finished else { return }
                            // The half-close did not reach the server, so the request may be
                            // incomplete: the app sees an abort, never a clean end.
                            if sendError != nil { self.count(.aborted, 1); self.closeAll(Self.aborted); return }
                            self.upDone = true
                            self.finishIfDone()
                        }
                    }
                    return
                }
                let content = data.withUnsafeBytes { DispatchData(bytes: $0) }
                nw_connection_send(connection, content as __DispatchData, _nw_content_context_default_message,
                                   false) { sendError in
                    self.queue.async {
                        // Late, after the relay closed: no second count and no read on a closed flow.
                        guard !self.finished else { return }
                        if sendError != nil { self.count(.aborted, 1); self.closeAll(Self.aborted); return }
                        self.bytesUp += data.count
                        self.pumpUp()
                    }
                }
            }
        }
    }

    /// Server to app.
    private func pumpDown() {
        guard let connection else { return }
        nw_connection_receive(connection, 1, UInt32(Self.chunk)) { [weak self] content, _, isComplete, error in
            guard let self, !self.finished else { return }
            if let content, (content as DispatchData).count > 0 {
                let data = Data(content as DispatchData)
                self.flow.write(data) { writeError in
                    self.queue.async {
                        guard !self.finished else { return }
                        if writeError != nil { self.count(.appReset, 1); self.closeAll(Self.aborted); return }
                        self.bytesDown += data.count
                        // A last chunk can come with an error: the app must see the abort, not a clean end.
                        if error != nil { self.count(.aborted, 1); self.closeAll(Self.aborted); return }
                        if isComplete { self.endDown() } else { self.pumpDown() }
                    }
                }
                return
            }
            if error != nil { self.count(.aborted, 1); self.closeAll(Self.aborted); return }
            if isComplete { self.endDown(); return }
            self.pumpDown()
        }
    }

    private func endDown() {
        flow.closeWriteWithError(nil)
        downDone = true
        finishIfDone()
    }

    private func finishIfDone() {
        if upDone && downDone { closeAll() }
    }

    /// A transport failure after the flow opened: the app must see an error, not a clean end that
    /// would pass a truncated response off as complete.
    private static let aborted = NSError(domain: NEAppProxyErrorDomain, code: NEAppProxyFlowError.aborted.rawValue)

    /// Closes both directions of the flow, with `error` when the relay broke (nil only for a clean end).
    private func closeAll(_ error: Error? = nil) {
        guard !finished else { return }
        flow.closeReadWithError(error)
        flow.closeWriteWithError(error)
        lookup?.cancel()
        lookup = nil
        if let connection { nw_connection_cancel(connection) }
        finish()
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        count(.active, -1)
        count(.bytesUp, bytesUp)
        count(.bytesDown, bytesDown)
        ProxyLog.event(.flowClosed, bytesUp, bytesDown)
        retainSelf = nil
    }
}
