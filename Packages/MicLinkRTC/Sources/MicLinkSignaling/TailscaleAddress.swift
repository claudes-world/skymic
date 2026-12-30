// SPDX-License-Identifier: MIT

import Foundation
import Network

/// Canonical IPv4 and Tailscale CGNAT (`100.64.0.0/10`) address validation helpers.
public enum TailscaleAddress: Sendable {
    /// Parses a strictly canonical dotted-decimal IPv4 address (`a.b.c.d`, no leading zeros,
    /// no whitespace, no interface scope suffix, ASCII digits only).
    public static func parseCanonicalIPv4(_ string: String) -> IPv4Address? {
        guard let octets = parseCanonicalOctets(string) else { return nil }
        return IPv4Address(Data([octets.0, octets.1, octets.2, octets.3]))
    }

    /// Returns `true` iff `string` is a canonical dotted-decimal IPv4 address inside Tailscale's
    /// RFC 6598 CGNAT range (`100.64.0.0/10`: `100.64.0.0` through `100.127.255.255`).
    public static func isTailscaleIPv4(_ string: String) -> Bool {
        guard let octets = parseCanonicalOctets(string) else { return false }
        return octets.0 == 100 && (octets.1 & 0xC0) == 64
    }

    /// Returns `true` iff the interface name belongs to a Darwin `utun` tunnel interface.
    public static func isTailscaleInterfaceName(_ name: String) -> Bool {
        guard name.hasPrefix("utun"), name.count > 4 else { return false }
        return name.dropFirst(4).utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }

    /// Formats the 4 raw IPv4 octets as canonical dotted-decimal IPv4 without any interface scope.
    public static func canonicalIPv4String(from address: IPv4Address) -> String {
        let raw = address.rawValue
        guard raw.count == 4 else { return "" }
        let i0 = raw.startIndex
        let i1 = raw.index(after: i0)
        let i2 = raw.index(after: i1)
        let i3 = raw.index(after: i2)
        return "\(raw[i0]).\(raw[i1]).\(raw[i2]).\(raw[i3])"
    }

    /// Extracts canonical IPv4 string and port from an `NWEndpoint`, rejecting IPv6 and unresolved names.
    public static func extractIPv4(from endpoint: NWEndpoint) -> (address: String, port: UInt16)? {
        guard case .hostPort(let host, let port) = endpoint else { return nil }
        switch host {
        case .ipv4(let ipv4):
            let str = canonicalIPv4String(from: ipv4)
            guard !str.isEmpty else { return nil }
            return (str, port.rawValue)
        case .ipv6, .name:
            return nil
        @unknown default:
            return nil
        }
    }

    static func parseCanonicalOctets(_ string: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        let bytes = Array(string.utf8)
        // Minimum "0.0.0.0" (7 bytes), maximum "255.255.255.255" (15 bytes).
        guard bytes.count >= 7, bytes.count <= 15 else { return nil }

        var octets: [UInt8] = []
        octets.reserveCapacity(4)

        var idx = 0
        while idx < bytes.count {
            let start = idx
            var value = 0
            while idx < bytes.count && bytes[idx] != 0x2E { // '.'
                let ch = bytes[idx]
                guard ch >= 0x30 && ch <= 0x39 else { return nil }
                value = value * 10 + Int(ch - 0x30)
                idx += 1
                if idx - start > 3 { return nil }
            }
            let len = idx - start
            guard len >= 1, value <= 255 else { return nil }
            // Reject leading zeros (e.g. "00", "01", "0100").
            if len > 1 && bytes[start] == 0x30 { return nil }
            octets.append(UInt8(value))

            if idx < bytes.count {
                // Must be a '.' and not trailing at end of string.
                guard bytes[idx] == 0x2E, idx + 1 < bytes.count else { return nil }
                idx += 1
            }
        }

        guard octets.count == 4 else { return nil }
        return (octets[0], octets[1], octets[2], octets[3])
    }
}
