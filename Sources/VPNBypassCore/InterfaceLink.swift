// InterfaceLink.swift
// Whether a network interface carries a network now, from what macOS itself keeps about it.

import Foundation
import SystemConfiguration

enum InterfaceLink {
    static func name(_ index: UInt16) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        return if_indextoname(UInt32(index), &buffer).map { String(cString: $0) }
    }

    /// False when the interface is gone, its cable or Wi-Fi is off, or it has no IPv4 network.
    /// True when that cannot be read, so nothing is changed on a doubt.
    static func isLive(_ index: UInt16) -> Bool {
        guard let name = name(index) else { return false }
        guard let store = SCDynamicStoreCreate(nil, "VPNBypass" as CFString, nil, nil) else { return true }
        let link = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(name)/Link" as CFString) as? [String: Any]
        if link?["Active"] as? Bool == false { return false }
        if SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(name)/IPv4" as CFString) != nil { return true }
        return SCError() != kSCStatusNoKey
    }
}
