// AppProcessIdentities.swift
// Who a running process is, for the Routes method of per-app routing: the signing identifier and
// team of its executable, read from the static signature on disk. Unprivileged, and read once per
// file: cached under the path, its modification time and its inode, so a binary replaced or signed
// again at the same path is read again (the `TunnelOwnerTeams` pattern).
// Design: docs/design/PER-APP-ROUTES-METHOD.md, B.2 and L9.

import Foundation
import Security

actor AppProcessIdentities {
    struct Identity: Equatable, Sendable {
        /// `kSecCodeInfoIdentifier`; nil for an unsigned binary.
        var signingID: String?
        /// `kSecCodeInfoTeamIdentifier`; nil for an unsigned or ad hoc signed binary.
        var team: String?
        /// The signature could not be read (the file is gone or not ours to read). Declined, as
        /// the extension declines a flow whose team it cannot read: it could be a VPN client's.
        var unreadable = false

        static let unreadableIdentity = Identity(signingID: nil, team: nil, unreadable: true)
    }

    static let shared = AppProcessIdentities()

    /// Path + mtime + inode -> identity. Bounded: a long session sees many short-lived binaries.
    private var cache: [String: Identity] = [:]
    private static let maxEntries = 4096
    private let read: @Sendable (String) -> Identity

    init(read: @escaping @Sendable (String) -> Identity = AppProcessIdentities.readSignature) {
        self.read = read
    }

    func identity(path: String) -> Identity {
        guard !path.isEmpty else { return .unreadableIdentity }
        var st = stat()
        guard stat(path, &st) == 0 else { return .unreadableIdentity }
        let key = "\(path)\n\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)\n\(st.st_ino)"
        if let hit = cache[key] { return hit }
        let found = read(path)
        // A failed read is tried again next time: the file may only be in the middle of a write.
        guard !found.unreadable else { return found }
        if cache.count >= Self.maxEntries { cache.removeAll(keepingCapacity: true) }
        cache[key] = found
        return found
    }

    /// The static signature's identifier and team. No Security call per process, only per file.
    nonisolated static func readSignature(path: String) -> Identity {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess,
              let code else { return .unreadableIdentity }
        var info: CFDictionary?
        let status = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
        guard status == errSecSuccess, let dict = info as? [String: Any] else {
            // Unsigned code answers with no signing information, which is not an error to us.
            return status == errSecCSUnsigned ? Identity(signingID: nil, team: nil) : .unreadableIdentity
        }
        let id = (dict[kSecCodeInfoIdentifier as String] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let team = (dict[kSecCodeInfoTeamIdentifier as String] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return Identity(signingID: id, team: team)
    }
}
