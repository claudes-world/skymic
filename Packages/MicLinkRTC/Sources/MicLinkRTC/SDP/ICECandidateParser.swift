// SPDX-License-Identifier: MIT

import Foundation

/// Parsed RFC 5245 / RFC 8839 ICE candidate attribute.
public struct ParsedICECandidate: Equatable, Sendable {
    public let foundation: String
    public let component: Int
    public let transport: String
    public let priority: UInt64
    public let address: String
    public let port: UInt16
    public let type: String
    public let extensions: [(key: String, value: String)]

    public static func == (lhs: ParsedICECandidate, rhs: ParsedICECandidate) -> Bool {
        lhs.foundation == rhs.foundation
            && lhs.component == rhs.component
            && lhs.transport == rhs.transport
            && lhs.priority == rhs.priority
            && lhs.address == rhs.address
            && lhs.port == rhs.port
            && lhs.type == rhs.type
            && lhs.extensions.count == rhs.extensions.count
            && zip(lhs.extensions, rhs.extensions).allSatisfy { $0.key == $1.key && $0.value == $1.value }
    }

    /// Parses either an SDP line (`a=candidate:...`) or a bare candidate string (`candidate:...`).
    /// When `requireAttributePrefix` is true, strictly requires the `a=candidate:` prefix.
    public static func parse(_ raw: String, requireAttributePrefix: Bool = false) -> ParsedICECandidate? {
        let body: Substring
        if raw.hasPrefix("a=candidate:") {
            body = raw.dropFirst("a=candidate:".count)
        } else if !requireAttributePrefix, raw.hasPrefix("candidate:") {
            body = raw.dropFirst("candidate:".count)
        } else {
            return nil
        }

        // Split strictly on ASCII space (no empty tokens or control chars).
        guard !body.contains("\r"), !body.contains("\n"), !body.contains("\t") else { return nil }
        let parts = body.split(separator: " ", omittingEmptySubsequences: false)
        // Minimum: foundation component transport priority address port "typ" type (8 fields)
        guard parts.count >= 8, (parts.count - 8) % 2 == 0 else { return nil }
        guard parts.allSatisfy({ !$0.isEmpty }) else { return nil }

        let foundation = String(parts[0])
        guard let component = Int(parts[1]), component >= 1 else { return nil }
        let transport = parts[2].lowercased()
        guard let priority = UInt64(parts[3]) else { return nil }
        let address = String(parts[4])
        guard let port = UInt16(parts[5]), port != 0 else { return nil }
        guard parts[6].lowercased() == "typ" else { return nil }
        let candType = parts[7].lowercased()

        var extensions: [(key: String, value: String)] = []
        var idx = 8
        while idx + 1 < parts.count {
            extensions.append((key: parts[idx].lowercased(), value: String(parts[idx + 1])))
            idx += 2
        }

        return ParsedICECandidate(
            foundation: foundation,
            component: component,
            transport: transport,
            priority: priority,
            address: address,
            port: port,
            type: candType,
            extensions: extensions
        )
    }

    /// True iff this candidate is a component-1 UDP IPv4 host candidate on `expectedIPv4`
    /// with no alternate-address or TCP extensions (`raddr`, `rport`, `tcptype`).
    public func conformsToBoundary(expectedIPv4: String) -> Bool {
        guard component == 1,
              transport == "udp",
              type == "host",
              port != 0,
              IPv4Address.isCanonical(address),
              address == expectedIPv4 else {
            return false
        }
        for ext in extensions {
            if ext.key == "raddr" || ext.key == "rport" || ext.key == "tcptype" {
                return false
            }
        }
        return true
    }

    /// Renders a clean local `a=candidate:` line retaining safe standard attributes
    /// (`generation`, `ufrag`, `network-cost`) while stripping `network-id` and any alternate-address extensions.
    /// Preserving `network-cost` keeps SDP and STUN `GOOG_NETWORK_INFO` costs consistent so ICE
    /// compares candidates by priority rather than switching to a lower-priority `prflx` pair.
    public func renderedLocalAttributeLine() -> String {
        var tokens: [String] = [
            "a=candidate:\(foundation)",
            "\(component)",
            "udp",
            "\(priority)",
            address,
            "\(port)",
            "typ",
            "host",
        ]
        for ext in extensions where ext.key == "generation" || ext.key == "ufrag" || ext.key == "network-cost" {
            tokens.append(ext.key)
            tokens.append(ext.value)
        }
        return tokens.joined(separator: " ")
    }
}
