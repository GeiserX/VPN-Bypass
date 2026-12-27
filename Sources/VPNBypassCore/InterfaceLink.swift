// InterfaceLink.swift
// Whether a network interface carries a network now, from what macOS itself keeps about it.

import Foundation
import SystemConfiguration

enum InterfaceLink {
    /// False when the interface is gone, its cable or Wi-Fi is off, or it has no IPv4 network.
    /// True when that cannot be read, so nothing is changed on a doubt.
    static func isLive(_ index: UInt16) -> Bool {
        var buffer = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        guard if_indextoname(UInt32(index), &buffer) != nil else { return false }
        let name = String(cString: buffer)
        guard let store = SCDynamicStoreCreate(nil, "VPNBypass" as CFString, nil, nil) else { return true }
        let link = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(name)/Link" as CFString) as? [String: Any]
        if link?["Active"] as? Bool == false { return false }
        return SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(name)/IPv4" as CFString) != nil
    }
}
