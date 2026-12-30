// SPDX-License-Identifier: MIT

import Foundation

// MARK: - Errors

public enum PairingCodeError: Error, Equatable, Sendable {
    case nonASCII
    case invalidEndpoint
    case invalidIPv4
    case notTailnetIPv4
    case invalidPort
    case invalidCodeLength
    case invalidCodeSymbol
    case invalidPasteFormat
    case randomFailure
}

// MARK: - Canonical Tailnet IPv4 Endpoint

public struct PairingEndpoint: Equatable, Hashable, Sendable {
    public let host: String
    public let port: UInt16

    public var canonicalString: String {
        "\(host):\(port)"
    }

    public init(host: String, port: UInt16 = Timing.defaultPort) throws {
        guard port >= Timing.minPort, port <= Timing.maxPort else {
            throw PairingCodeError.invalidPort
        }
        let parsedHost = try Self.parseCanonicalTailnetIPv4(host)
        self.host = parsedHost
        self.port = port
    }

    /// Parses a typed or pasted endpoint (`IPv4:port`, or `IPv4` defaulting to 47611 when `allowDefaultPort` is true).
    /// Rejects non-ASCII before any processing, requires canonical dotted-decimal tailnet IPv4 (`100.64.0.0/10`),
    /// and decimal port `1...65535` without leading zeros.
    public static func parse(_ raw: String, allowDefaultPort: Bool = true) throws -> PairingEndpoint {
        try requireASCII(raw)
        guard !raw.isEmpty else {
            throw PairingCodeError.invalidEndpoint
        }

        let bytes = Array(raw.utf8)
        var colonIndex: Int?
        for i in bytes.indices {
            if bytes[i] == 0x3A { // ':'
                if colonIndex != nil {
                    // Reject IPv6 or extra colons.
                    throw PairingCodeError.invalidEndpoint
                }
                colonIndex = i
            }
        }

        if let colon = colonIndex {
            let hostBytes = bytes[0..<colon]
            let portBytes = bytes[(colon + 1)..<bytes.count]
            guard !hostBytes.isEmpty, !portBytes.isEmpty else {
                throw PairingCodeError.invalidEndpoint
            }
            let host = String(decoding: hostBytes, as: UTF8.self)
            let port = try parseCanonicalPort(Array(portBytes))
            return try PairingEndpoint(host: host, port: port)
        } else {
            guard allowDefaultPort else {
                throw PairingCodeError.invalidPort
            }
            return try PairingEndpoint(host: raw, port: Timing.defaultPort)
        }
    }

    public static func parseCanonicalTailnetIPv4(_ raw: String) throws -> String {
        try requireASCII(raw)
        let bytes = Array(raw.utf8)
        guard !bytes.isEmpty else {
            throw PairingCodeError.invalidIPv4
        }

        var octets: [UInt8] = []
        octets.reserveCapacity(4)
        var start = 0
        for i in 0...bytes.count {
            let isEnd = (i == bytes.count)
            if isEnd || bytes[i] == 0x2E { // '.'
                let slice = bytes[start..<i]
                guard !slice.isEmpty, slice.count <= 3 else {
                    throw PairingCodeError.invalidIPv4
                }
                // Canonical dotted decimal: no leading zeros (except single "0").
                if slice.count > 1 && slice[slice.startIndex] == 0x30 {
                    throw PairingCodeError.invalidIPv4
                }
                var val = 0
                for b in slice {
                    guard b >= 0x30 && b <= 0x39 else {
                        throw PairingCodeError.invalidIPv4
                    }
                    val = val * 10 + Int(b - 0x30)
                }
                guard val >= 0 && val <= 255 else {
                    throw PairingCodeError.invalidIPv4
                }
                octets.append(UInt8(val))
                start = i + 1
            }
        }

        guard octets.count == 4 else {
            throw PairingCodeError.invalidIPv4
        }
        // Tailscale CGNAT space: 100.64.0.0/10 (100.64.0.0 .. 100.127.255.255).
        guard octets[0] == 100 && octets[1] >= 64 && octets[1] <= 127 else {
            throw PairingCodeError.notTailnetIPv4
        }
        return "\(octets[0]).\(octets[1]).\(octets[2]).\(octets[3])"
    }

    private static func parseCanonicalPort(_ bytes: [UInt8]) throws -> UInt16 {
        guard !bytes.isEmpty, bytes.count <= 5 else {
            throw PairingCodeError.invalidPort
        }
        // Reject leading zeros including "0" and "047611".
        guard bytes[0] >= 0x31 && bytes[0] <= 0x39 else {
            throw PairingCodeError.invalidPort
        }
        var value = 0
        for b in bytes {
            guard b >= 0x30 && b <= 0x39 else {
                throw PairingCodeError.invalidPort
            }
            value = value * 10 + Int(b - 0x30)
        }
        guard value >= Int(Timing.minPort) && value <= Int(Timing.maxPort) else {
            throw PairingCodeError.invalidPort
        }
        return UInt16(value)
    }

    fileprivate static func requireASCII(_ string: String) throws {
        for scalar in string.unicodeScalars {
            guard scalar.value < 0x80 else {
                throw PairingCodeError.nonASCII
            }
        }
    }
}

// MARK: - Crockford 12-Symbol Pairing Code

public struct PairingCode: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let alphabet: [UInt8] = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)
    private static let alphabetSet: Set<UInt8> = Set(alphabet)

    /// Exact 12 ASCII bytes from `0123456789ABCDEFGHJKMNPQRSTVWXYZ`.
    public let code12: Data

    public var description: String { "PairingCode(redacted)" }
    public var debugDescription: String { description }

    /// Display format `XXXX-XXXX-XXXX` for UI and QR payload.
    public var formatted: String {
        let chars = Array(code12)
        let g1 = String(decoding: chars[0..<4], as: UTF8.self)
        let g2 = String(decoding: chars[4..<8], as: UTF8.self)
        let g3 = String(decoding: chars[8..<12], as: UTF8.self)
        return "\(g1)-\(g2)-\(g3)"
    }

    public static func == (lhs: PairingCode, rhs: PairingCode) -> Bool {
        WireCrypto.constantTimeEqual(lhs.code12, rhs.code12)
    }

    /// Uniformly generates 12 symbols from the 32-symbol alphabet using system secure randomness.
    /// Since 32 divides 256 evenly (`256 / 32 = 8`), `byte & 0x1F` has zero modulo bias.
    public static func generate(using random: any RandomSource = SystemRandomSource()) throws -> PairingCode {
        let raw: Data
        do {
            raw = try random.bytes(count: Timing.pairingCodeLength)
        } catch {
            throw PairingCodeError.randomFailure
        }
        guard raw.count == Timing.pairingCodeLength else {
            throw PairingCodeError.randomFailure
        }
        var symbols = [UInt8]()
        symbols.reserveCapacity(Timing.pairingCodeLength)
        for byte in raw {
            symbols.append(alphabet[Int(byte & 0x1F)])
        }
        return PairingCode(uncheckedCode12: Data(symbols))
    }

    /// Parses a user-entered or pasted pairing code:
    /// - Rejects non-ASCII BEFORE folding case.
    /// - Removes ASCII spaces and ASCII hyphens.
    /// - Uppercases ASCII a-z.
    /// - Maps O->0 and I/L->1.
    /// - Requires exactly 12 symbols from `0123456789ABCDEFGHJKMNPQRSTVWXYZ`.
    public static func parse(_ raw: String) throws -> PairingCode {
        try PairingEndpoint.requireASCII(raw)
        var normalized = [UInt8]()
        normalized.reserveCapacity(Timing.pairingCodeLength)

        for b in raw.utf8 {
            if b == 0x20 || b == 0x2D { // ASCII space or hyphen
                continue
            }
            // ASCII uppercase
            var upper = b
            if upper >= 0x61 && upper <= 0x7A { // 'a'...'z'
                upper -= 32
            }
            // Map O->0, I->1, L->1
            switch upper {
            case 0x4F: upper = 0x30 // 'O' -> '0'
            case 0x49, 0x4C: upper = 0x31 // 'I', 'L' -> '1'
            default: break
            }
            guard alphabetSet.contains(upper) else {
                throw PairingCodeError.invalidCodeSymbol
            }
            normalized.append(upper)
        }

        guard normalized.count == Timing.pairingCodeLength else {
            throw PairingCodeError.invalidCodeLength
        }
        return PairingCode(uncheckedCode12: Data(normalized))
    }

    private init(uncheckedCode12: Data) {
        self.code12 = uncheckedCode12
    }
}

// MARK: - Combined Paste / QR Payload (`IPv4:port XXXX-XXXX-XXXX`)

public struct PairingPayload: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let endpoint: PairingEndpoint
    public let code: PairingCode

    public var displayString: String {
        "\(endpoint.canonicalString) \(code.formatted)"
    }

    public var description: String {
        "PairingPayload(endpoint: \(endpoint.canonicalString), code: redacted)"
    }

    public var debugDescription: String { description }

    public init(endpoint: PairingEndpoint, code: PairingCode) {
        self.endpoint = endpoint
        self.code = code
    }

    /// Splits paste/QR payload at the first ASCII space after rejecting non-ASCII input.
    public static func parsePaste(_ raw: String, allowDefaultPort: Bool = true) throws -> PairingPayload {
        try PairingEndpoint.requireASCII(raw)
        let bytes = Array(raw.utf8)
        guard let spaceIdx = bytes.firstIndex(of: 0x20) else {
            throw PairingCodeError.invalidPasteFormat
        }
        let endpointSlice = bytes[0..<spaceIdx]
        let codeSlice = bytes[(spaceIdx + 1)..<bytes.count]
        guard !endpointSlice.isEmpty, !codeSlice.isEmpty else {
            throw PairingCodeError.invalidPasteFormat
        }
        let endpointStr = String(decoding: endpointSlice, as: UTF8.self)
        let codeStr = String(decoding: codeSlice, as: UTF8.self)
        let endpoint = try PairingEndpoint.parse(endpointStr, allowDefaultPort: allowDefaultPort)
        let code = try PairingCode.parse(codeStr)
        return PairingPayload(endpoint: endpoint, code: code)
    }
}
