// ScopedLookup.swift
// Where a claimed connect-by-name flow's host name is looked up: on the physical interface, or,
// when that interface's resolvers do not answer, once through the system's own resolver.
//
// Design: docs/design/NETWORK-EXTENSION-DESIGN.md, 3.5 step 4. The relay looks the name up scoped
// to the interface it dials out of, so it asks that interface's resolvers. When those are a local
// resolver on loopback (dnscrypt-proxy on 127.0.0.54, issue #297), a lookup scoped to the
// physical interface never reaches them: it times out after 5 s, the flow was closed as
// unreachable, and two such flows marked the interface unusable for 30 s, so the listed app went
// back into the VPN. Now a scoped lookup that got no answer at all (a timeout or a failure, not a
// negative answer) is followed by one unscoped lookup. A second one on the same interface within
// `missWindowSeconds` shows the interface's resolvers do not answer at all: for `unscopedSeconds`
// that interface's names are then looked up unscoped from the start, so later flows skip the 5 s.
// One slow lookup alone (a Wi-Fi drop, a slow router) never does that, because while a VPN is up
// the system's resolver is usually the VPN's DNS, which sees the names and may answer a
// split-horizon name with a private address that the check then refuses. The answers are
// checked by `NameAnswer.check` either way, and the connection is still scoped to the interface:
// only the resolver changes. The extension cannot read an interface's resolvers through a public
// API, so the failure of the scoped lookup is the signal, whatever made it fail.
// Not thread-safe; the extension touches it on the relay's serial queue only.

import Foundation

public struct ScopedLookupMemory: Sendable {
    /// After a scoped lookup on an interface got no answer, that interface's names are looked up
    /// unscoped for this long; then a scoped lookup is tried again.
    public static let unscopedSeconds: TimeInterval = 300
    /// Two scoped lookups with no answer on one interface this close together make it unscoped.
    public static let missWindowSeconds: TimeInterval = 60

    /// Which resolver a lookup asks.
    public enum Scope: Equatable, Sendable {
        /// The physical interface's own resolvers (`DNSServiceGetAddrInfo` with its index).
        case interface
        /// The system's resolver (index 0): the one an app's own lookup would use.
        case system
    }

    /// What to do once a scoped lookup ended.
    public enum Next: Equatable, Sendable {
        /// Check its answers (`NameAnswer.check`): a resolver answered, even with no IPv4 record.
        case useAnswers
        /// No resolver answered: look the name up once more, unscoped.
        case lookUpUnscoped
    }

    private var unansweredAt: [String: Date] = [:]
    /// The last scoped lookup with no answer, per interface, before it went unscoped.
    private var lastMissAt: [String: Date] = [:]

    public init() {}

    /// The resolver the first lookup of a flow out `interface` asks.
    public func scope(for interface: String, at now: Date) -> Scope {
        guard let t = unansweredAt[interface] else { return .interface }
        let age = now.timeIntervalSince(t)
        return age >= 0 && age < Self.unscopedSeconds ? .system : .interface
    }

    /// A lookup scoped to `interface` ended; `answered` is false for a timeout or a failure.
    /// A negative answer is an answer: the name has no IPv4 address, and asking another resolver
    /// would only hand the flow to a different view of the same name.
    public mutating func scopedLookupEnded(on interface: String, answered: Bool, at now: Date) -> Next {
        if answered {
            unansweredAt[interface] = nil
            lastMissAt[interface] = nil
            return .useAnswers
        }
        if let last = lastMissAt[interface], now.timeIntervalSince(last) >= 0,
           now.timeIntervalSince(last) <= Self.missWindowSeconds {
            unansweredAt[interface] = now
            lastMissAt[interface] = nil
        } else {
            lastMissAt[interface] = now
        }
        return .lookUpUnscoped
    }
}
