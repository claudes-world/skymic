// SPDX-License-Identifier: MIT

import Foundation

// MARK: - Direction & Errors

public enum ControlDirection: Equatable, Sendable {
    case initiatorToResponder
    case responderToInitiator
}

public enum ControlCodecError: Error, Equatable, Sendable {
    case empty
    case tooLarge(Int)
    case bomNotAllowed
    case invalidUTF8
    case invalidJSON
    case duplicateKey(String)
    case unsupportedVersion(UInt64)
    case unknownType(String)
    case wrongDirection
    case missingOrExtraFields
    case invalidFieldType(String)
    case invalidSequenceNumber
    case invalidRequestID
    case invalidCaptureState(String)
    case invalidByeReason(String)
    case testMessagesDisabled
    case futureAck(ack: UInt64, maxExpected: UInt64)
    case sequenceOverflow
}

// MARK: - CaptureState Wire Case Names

public enum CaptureStateWireName {
    public static let allNames: Set<String> = [
        "off",
        "starting",
        "recovering",
        "running",
        "permissionDenied",
        "noInputAvailable",
        "microphoneCoveredOrMuted",
        "interrupted",
        "needsForeground",
        "needsUserStart",
        "hardwareFailure",
    ]

    public static func name(for state: CaptureState) -> String {
        switch state {
        case .off: return "off"
        case .starting: return "starting"
        case .recovering: return "recovering"
        case .running: return "running"
        case .permissionDenied: return "permissionDenied"
        case .noInputAvailable: return "noInputAvailable"
        case .microphoneCoveredOrMuted: return "microphoneCoveredOrMuted"
        case .interrupted: return "interrupted"
        case .needsForeground: return "needsForeground"
        case .needsUserStart: return "needsUserStart"
        case .hardwareFailure: return "hardwareFailure"
        }
    }

    public static func name(forEvent event: CaptureEvent) -> String {
        switch event {
        case .off: return "off"
        case .starting: return "starting"
        case .recovering: return "recovering"
        case .running: return "running"
        case .permissionDenied: return "permissionDenied"
        case .noInputAvailable: return "noInputAvailable"
        case .microphoneCoveredOrMuted: return "microphoneCoveredOrMuted"
        case .interrupted: return "interrupted"
        case .needsForeground: return "needsForeground"
        case .needsUserStart: return "needsUserStart"
        case .hardwareFailure: return "hardwareFailure"
        }
    }
}

public enum ByeReason {
    public static let initiatorReasons: Set<String> = ["stop", "close"]
    public static let responderReasons: Set<String> = ["sleep", "revoked", "close"]

    public static func isValid(_ reason: String, direction: ControlDirection) -> Bool {
        switch direction {
        case .initiatorToResponder:
            return initiatorReasons.contains(reason)
        case .responderToInitiator:
            return responderReasons.contains(reason)
        }
    }
}

// MARK: - Control Codec (Strict Hand-Written JSON, No Synthesized Enum Encoding)

public struct ControlCodec: Sendable {
    public static let protocolVersion: UInt64 = 2

    public let allowTestMessages: Bool

    public init(allowTestMessages: Bool = false) {
        self.allowTestMessages = allowTestMessages
    }

    public func encode(_ message: Control, direction: ControlDirection) throws -> Data {
        let json: String
        switch message {
        case let .state(seq, ack, capture, muted, muteRev):
            guard direction == .initiatorToResponder else {
                throw ControlCodecError.wrongDirection
            }
            guard seq >= 1 else {
                throw ControlCodecError.invalidSequenceNumber
            }
            guard CaptureStateWireName.allNames.contains(capture) else {
                throw ControlCodecError.invalidCaptureState(capture)
            }
            json = #"{"v":2,"t":"state","seq":\#(seq),"ack":\#(ack),"capture":"\#(capture)","muted":\#(muted ? "true" : "false"),"muteRev":\#(muteRev)}"#

        case let .health(seq, ack, rx, selected, output):
            guard direction == .responderToInitiator else {
                throw ControlCodecError.wrongDirection
            }
            guard seq >= 1 else {
                throw ControlCodecError.invalidSequenceNumber
            }
            json = #"{"v":2,"t":"health","seq":\#(seq),"ack":\#(ack),"rx":\#(rx),"selected":\#(selected ? "true" : "false"),"output":\#(output ? "true" : "false")}"#

        case let .muteRequest(seq, id, muted, muteRev):
            guard direction == .responderToInitiator else {
                throw ControlCodecError.wrongDirection
            }
            guard seq >= 1 else {
                throw ControlCodecError.invalidSequenceNumber
            }
            guard id >= 1 else {
                throw ControlCodecError.invalidRequestID
            }
            json = #"{"v":2,"t":"mute","seq":\#(seq),"id":\#(id),"muted":\#(muted ? "true" : "false"),"muteRev":\#(muteRev)}"#

        case let .bye(seq, reason):
            guard seq >= 1 else {
                throw ControlCodecError.invalidSequenceNumber
            }
            guard ByeReason.isValid(reason, direction: direction) else {
                throw ControlCodecError.invalidByeReason(reason)
            }
            json = #"{"v":2,"t":"bye","seq":\#(seq),"reason":"\#(reason)"}"#

        case let .ping(seq, ns):
            guard allowTestMessages else {
                throw ControlCodecError.testMessagesDisabled
            }
            guard direction == .initiatorToResponder else {
                throw ControlCodecError.wrongDirection
            }
            guard seq >= 1 else {
                throw ControlCodecError.invalidSequenceNumber
            }
            json = #"{"v":2,"t":"ping","seq":\#(seq),"ns":\#(ns)}"#

        case let .pong(seq, ns):
            guard allowTestMessages else {
                throw ControlCodecError.testMessagesDisabled
            }
            guard direction == .responderToInitiator else {
                throw ControlCodecError.wrongDirection
            }
            guard seq >= 1 else {
                throw ControlCodecError.invalidSequenceNumber
            }
            json = #"{"v":2,"t":"pong","seq":\#(seq),"ns":\#(ns)}"#
        }

        let data = Data(json.utf8)
        guard data.count <= Timing.maxControlMessageBytes else {
            throw ControlCodecError.tooLarge(data.count)
        }
        return data
    }

    public func decode(_ data: Data, direction: ControlDirection) throws -> Control {
        guard !data.isEmpty else {
            throw ControlCodecError.empty
        }
        guard data.count <= Timing.maxControlMessageBytes else {
            throw ControlCodecError.tooLarge(data.count)
        }
        // Reject UTF-8 BOM (EF BB BF).
        if data.count >= 3 {
            let s = data.startIndex
            if data[s] == 0xEF,
               data[data.index(s, offsetBy: 1)] == 0xBB,
               data[data.index(s, offsetBy: 2)] == 0xBF {
                throw ControlCodecError.bomNotAllowed
            }
        }
        guard StrictUTF8.isValid(data) else {
            throw ControlCodecError.invalidUTF8
        }

        var parser = StrictControlJSONParser(bytes: Array(data))
        let fields = try parser.parseObject()

        guard let versionVal = fields["v"] else {
            throw ControlCodecError.missingOrExtraFields
        }
        guard case let .uint64(version) = versionVal else {
            throw ControlCodecError.invalidFieldType("v")
        }
        guard version == Self.protocolVersion else {
            throw ControlCodecError.unsupportedVersion(version)
        }

        guard let typeVal = fields["t"] else {
            throw ControlCodecError.missingOrExtraFields
        }
        guard case let .string(typeName) = typeVal else {
            throw ControlCodecError.invalidFieldType("t")
        }

        switch typeName {
        case "state":
            guard direction == .initiatorToResponder else {
                throw ControlCodecError.wrongDirection
            }
            guard fields.count == 7 else {
                throw ControlCodecError.missingOrExtraFields
            }
            let seq = try requireUInt64(fields, key: "seq")
            guard seq >= 1 else { throw ControlCodecError.invalidSequenceNumber }
            let ack = try requireUInt64(fields, key: "ack")
            let capture = try requireString(fields, key: "capture")
            guard CaptureStateWireName.allNames.contains(capture) else {
                throw ControlCodecError.invalidCaptureState(capture)
            }
            let muted = try requireBool(fields, key: "muted")
            let muteRev = try requireUInt64(fields, key: "muteRev")
            return .state(seq: seq, ack: ack, capture: capture, muted: muted, muteRev: muteRev)

        case "health":
            guard direction == .responderToInitiator else {
                throw ControlCodecError.wrongDirection
            }
            guard fields.count == 7 else {
                throw ControlCodecError.missingOrExtraFields
            }
            let seq = try requireUInt64(fields, key: "seq")
            guard seq >= 1 else { throw ControlCodecError.invalidSequenceNumber }
            let ack = try requireUInt64(fields, key: "ack")
            let rx = try requireUInt64(fields, key: "rx")
            let selected = try requireBool(fields, key: "selected")
            let output = try requireBool(fields, key: "output")
            return .health(seq: seq, ack: ack, rx: rx, selected: selected, output: output)

        case "mute":
            guard direction == .responderToInitiator else {
                throw ControlCodecError.wrongDirection
            }
            guard fields.count == 6 else {
                throw ControlCodecError.missingOrExtraFields
            }
            let seq = try requireUInt64(fields, key: "seq")
            guard seq >= 1 else { throw ControlCodecError.invalidSequenceNumber }
            let id = try requireUInt64(fields, key: "id")
            guard id >= 1 else { throw ControlCodecError.invalidRequestID }
            let muted = try requireBool(fields, key: "muted")
            let muteRev = try requireUInt64(fields, key: "muteRev")
            return .muteRequest(seq: seq, id: id, muted: muted, muteRev: muteRev)

        case "bye":
            guard fields.count == 4 else {
                throw ControlCodecError.missingOrExtraFields
            }
            let seq = try requireUInt64(fields, key: "seq")
            guard seq >= 1 else { throw ControlCodecError.invalidSequenceNumber }
            let reason = try requireString(fields, key: "reason")
            guard ByeReason.isValid(reason, direction: direction) else {
                throw ControlCodecError.invalidByeReason(reason)
            }
            return .bye(seq: seq, reason: reason)

        case "ping":
            guard allowTestMessages else {
                throw ControlCodecError.testMessagesDisabled
            }
            guard direction == .initiatorToResponder else {
                throw ControlCodecError.wrongDirection
            }
            guard fields.count == 4 else {
                throw ControlCodecError.missingOrExtraFields
            }
            let seq = try requireUInt64(fields, key: "seq")
            guard seq >= 1 else { throw ControlCodecError.invalidSequenceNumber }
            let ns = try requireUInt64(fields, key: "ns")
            return .ping(seq: seq, ns: ns)

        case "pong":
            guard allowTestMessages else {
                throw ControlCodecError.testMessagesDisabled
            }
            guard direction == .responderToInitiator else {
                throw ControlCodecError.wrongDirection
            }
            guard fields.count == 4 else {
                throw ControlCodecError.missingOrExtraFields
            }
            let seq = try requireUInt64(fields, key: "seq")
            guard seq >= 1 else { throw ControlCodecError.invalidSequenceNumber }
            let ns = try requireUInt64(fields, key: "ns")
            return .pong(seq: seq, ns: ns)

        default:
            throw ControlCodecError.unknownType(typeName)
        }
    }

    private func requireUInt64(_ fields: [String: StrictJSONScalar], key: String) throws -> UInt64 {
        guard let value = fields[key] else {
            throw ControlCodecError.missingOrExtraFields
        }
        guard case let .uint64(n) = value else {
            throw ControlCodecError.invalidFieldType(key)
        }
        return n
    }

    private func requireString(_ fields: [String: StrictJSONScalar], key: String) throws -> String {
        guard let value = fields[key] else {
            throw ControlCodecError.missingOrExtraFields
        }
        guard case let .string(s) = value else {
            throw ControlCodecError.invalidFieldType(key)
        }
        return s
    }

    private func requireBool(_ fields: [String: StrictJSONScalar], key: String) throws -> Bool {
        guard let value = fields[key] else {
            throw ControlCodecError.missingOrExtraFields
        }
        guard case let .bool(b) = value else {
            throw ControlCodecError.invalidFieldType(key)
        }
        return b
    }
}

// MARK: - Per-Link Control Sequence & Ack State

public enum ControlReceiveResult: Equatable, Sendable {
    case accepted(Control)
    case droppedStale(seq: UInt64)
}

/// Pure per-link sequence/ack tracker enforcing wire-protocol Control rules:
/// - outgoing seq starts at 1 and increments without wrap
/// - ack echoes the latest opposite state/health seq received (initially 0)
/// - future acks are rejected
/// - stale incoming sequence numbers are dropped
public struct ControlChannelState: Sendable {
    public let localDirection: ControlDirection
    public let codec: ControlCodec

    public private(set) var lastSentSeq: UInt64 = 0
    public private(set) var lastSentStatusSeq: UInt64 = 0
    public private(set) var lastReceivedSeq: UInt64 = 0
    public private(set) var lastReceivedStatusSeq: UInt64 = 0

    public var incomingDirection: ControlDirection {
        localDirection == .initiatorToResponder ? .responderToInitiator : .initiatorToResponder
    }

    public init(localDirection: ControlDirection, allowTestMessages: Bool = false) {
        self.localDirection = localDirection
        self.codec = ControlCodec(allowTestMessages: allowTestMessages)
    }

    private func candidateOutgoingSeq() throws -> UInt64 {
        guard lastSentSeq < UInt64.max else {
            throw ControlCodecError.sequenceOverflow
        }
        return lastSentSeq + 1
    }

    public mutating func nextOutgoingSeq() throws -> UInt64 {
        let seq = try candidateOutgoingSeq()
        lastSentSeq = seq
        return seq
    }

    public mutating func encodeOutgoingState(
        capture: String,
        muted: Bool,
        muteRev: UInt64 = 0
    ) throws -> (Control, Data) {
        guard localDirection == .initiatorToResponder else {
            throw ControlCodecError.wrongDirection
        }
        let seq = try candidateOutgoingSeq()
        let msg = Control.state(
            seq: seq,
            ack: lastReceivedStatusSeq,
            capture: capture,
            muted: muted,
            muteRev: muteRev
        )
        let data = try codec.encode(msg, direction: localDirection)
        lastSentSeq = seq
        lastSentStatusSeq = seq
        return (msg, data)
    }

    public mutating func encodeOutgoingHealth(rx: UInt64, selected: Bool, output: Bool) throws -> (Control, Data) {
        guard localDirection == .responderToInitiator else {
            throw ControlCodecError.wrongDirection
        }
        let seq = try candidateOutgoingSeq()
        let msg = Control.health(seq: seq, ack: lastReceivedStatusSeq, rx: rx, selected: selected, output: output)
        let data = try codec.encode(msg, direction: localDirection)
        lastSentSeq = seq
        lastSentStatusSeq = seq
        return (msg, data)
    }

    public mutating func encodeOutgoingMuteRequest(
        id: UInt64,
        muted: Bool,
        muteRev: UInt64 = 0
    ) throws -> (Control, Data) {
        guard localDirection == .responderToInitiator else {
            throw ControlCodecError.wrongDirection
        }
        let seq = try candidateOutgoingSeq()
        let msg = Control.muteRequest(seq: seq, id: id, muted: muted, muteRev: muteRev)
        let data = try codec.encode(msg, direction: localDirection)
        lastSentSeq = seq
        return (msg, data)
    }

    public mutating func encodeOutgoingBye(reason: String) throws -> (Control, Data) {
        let seq = try candidateOutgoingSeq()
        let msg = Control.bye(seq: seq, reason: reason)
        let data = try codec.encode(msg, direction: localDirection)
        lastSentSeq = seq
        return (msg, data)
    }

    public mutating func encodeOutgoingPing(ns: UInt64) throws -> (Control, Data) {
        guard localDirection == .initiatorToResponder else {
            throw ControlCodecError.wrongDirection
        }
        let seq = try candidateOutgoingSeq()
        let msg = Control.ping(seq: seq, ns: ns)
        let data = try codec.encode(msg, direction: localDirection)
        lastSentSeq = seq
        return (msg, data)
    }

    public mutating func encodeOutgoingPong(ns: UInt64) throws -> (Control, Data) {
        guard localDirection == .responderToInitiator else {
            throw ControlCodecError.wrongDirection
        }
        let seq = try candidateOutgoingSeq()
        let msg = Control.pong(seq: seq, ns: ns)
        let data = try codec.encode(msg, direction: localDirection)
        lastSentSeq = seq
        return (msg, data)
    }

    public mutating func receive(_ data: Data) throws -> ControlReceiveResult {
        let msg = try codec.decode(data, direction: incomingDirection)
        let seq: UInt64
        let ack: UInt64?
        let isStatus: Bool

        switch msg {
        case let .state(s, a, _, _, _):
            seq = s
            ack = a
            isStatus = true
        case let .health(s, a, _, _, _):
            seq = s
            ack = a
            isStatus = true
        case let .muteRequest(s, _, _, _):
            seq = s
            ack = nil
            isStatus = false
        case let .bye(s, _):
            seq = s
            ack = nil
            isStatus = false
        case let .ping(s, _), let .pong(s, _):
            seq = s
            ack = nil
            isStatus = false
        }

        if let ack, ack > lastSentStatusSeq {
            throw ControlCodecError.futureAck(ack: ack, maxExpected: lastSentStatusSeq)
        }

        if seq <= lastReceivedSeq {
            return .droppedStale(seq: seq)
        }

        lastReceivedSeq = seq
        if isStatus {
            lastReceivedStatusSeq = seq
        }
        return .accepted(msg)
    }
}

// MARK: - Strict RFC 8259 Flat-Object JSON Parser

private enum StrictJSONScalar {
    case string(String)
    case uint64(UInt64)
    case bool(Bool)
}

private struct StrictControlJSONParser {
    private let bytes: [UInt8]
    private var pos: Int = 0

    init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    mutating func parseObject() throws -> [String: StrictJSONScalar] {
        skipWhitespace()
        guard consume(0x7B) else { // '{'
            throw ControlCodecError.invalidJSON
        }
        skipWhitespace()
        var result: [String: StrictJSONScalar] = [:]
        if consume(0x7D) { // '}'
            skipWhitespace()
            guard pos == bytes.count else {
                throw ControlCodecError.invalidJSON
            }
            return result
        }

        while true {
            skipWhitespace()
            let key = try parseString()
            guard result[key] == nil else {
                throw ControlCodecError.duplicateKey(key)
            }
            skipWhitespace()
            guard consume(0x3A) else { // ':'
                throw ControlCodecError.invalidJSON
            }
            skipWhitespace()
            let value = try parseScalar()
            result[key] = value
            skipWhitespace()
            if consume(0x2C) { // ','
                continue
            }
            if consume(0x7D) { // '}'
                break
            }
            throw ControlCodecError.invalidJSON
        }

        skipWhitespace()
        guard pos == bytes.count else {
            throw ControlCodecError.invalidJSON
        }
        return result
    }

    private mutating func skipWhitespace() {
        while pos < bytes.count {
            switch bytes[pos] {
            case 0x20, 0x09, 0x0A, 0x0D:
                pos += 1
            default:
                return
            }
        }
    }

    private mutating func consume(_ expected: UInt8) -> Bool {
        guard pos < bytes.count, bytes[pos] == expected else { return false }
        pos += 1
        return true
    }

    private mutating func parseScalar() throws -> StrictJSONScalar {
        guard pos < bytes.count else {
            throw ControlCodecError.invalidJSON
        }
        let ch = bytes[pos]
        if ch == 0x22 { // '"'
            return .string(try parseString())
        }
        if ch == 0x74 { // 't'
            try expectLiteral([0x74, 0x72, 0x75, 0x65]) // true
            return .bool(true)
        }
        if ch == 0x66 { // 'f'
            try expectLiteral([0x66, 0x61, 0x6C, 0x73, 0x65]) // false
            return .bool(false)
        }
        if ch >= 0x30 && ch <= 0x39 {
            return .uint64(try parseUnsignedInteger())
        }
        // Reject negative numbers ('-'), null, arrays, nested objects, etc.
        throw ControlCodecError.invalidJSON
    }

    private mutating func expectLiteral(_ literal: [UInt8]) throws {
        guard pos + literal.count <= bytes.count else {
            throw ControlCodecError.invalidJSON
        }
        for i in 0..<literal.count {
            guard bytes[pos + i] == literal[i] else {
                throw ControlCodecError.invalidJSON
            }
        }
        pos += literal.count
    }

    private mutating func parseUnsignedInteger() throws -> UInt64 {
        let start = pos
        guard pos < bytes.count else {
            throw ControlCodecError.invalidJSON
        }
        let first = bytes[pos]
        if first == 0x30 { // '0'
            pos += 1
            // No leading zeros (e.g. 01), no fraction ('.'), no exponent ('e'/'E').
            if pos < bytes.count {
                let next = bytes[pos]
                if (next >= 0x30 && next <= 0x39) || next == 0x2E || next == 0x65 || next == 0x45 {
                    throw ControlCodecError.invalidJSON
                }
            }
            return 0
        }
        guard first >= 0x31 && first <= 0x39 else {
            throw ControlCodecError.invalidJSON
        }
        var value: UInt64 = 0
        while pos < bytes.count {
            let b = bytes[pos]
            if b >= 0x30 && b <= 0x39 {
                let digit = UInt64(b - 0x30)
                let (mul, mulOverflow) = value.multipliedReportingOverflow(by: 10)
                if mulOverflow { throw ControlCodecError.invalidJSON }
                let (sum, addOverflow) = mul.addingReportingOverflow(digit)
                if addOverflow { throw ControlCodecError.invalidJSON }
                value = sum
                pos += 1
            } else if b == 0x2E || b == 0x65 || b == 0x45 {
                // Reject fractional or exponent forms.
                throw ControlCodecError.invalidJSON
            } else {
                break
            }
        }
        guard pos > start else {
            throw ControlCodecError.invalidJSON
        }
        return value
    }

    private mutating func parseString() throws -> String {
        guard consume(0x22) else { // '"'
            throw ControlCodecError.invalidJSON
        }
        var output: [UInt8] = []
        while pos < bytes.count {
            let b = bytes[pos]
            pos += 1
            if b == 0x22 { // '"'
                guard let decoded = StrictUTF8.decode(Data(output)) else {
                    throw ControlCodecError.invalidUTF8
                }
                return decoded
            }
            if b < 0x20 {
                // Unescaped control characters are illegal in RFC 8259 strings.
                throw ControlCodecError.invalidJSON
            }
            if b == 0x5C { // '\\'
                guard pos < bytes.count else {
                    throw ControlCodecError.invalidJSON
                }
                let esc = bytes[pos]
                pos += 1
                switch esc {
                case 0x22: output.append(0x22) // \"
                case 0x5C: output.append(0x5C) // \\
                case 0x2F: output.append(0x2F) // \/
                case 0x62: output.append(0x08) // \b
                case 0x66: output.append(0x0C) // \f
                case 0x6E: output.append(0x0A) // \n
                case 0x72: output.append(0x0D) // \r
                case 0x74: output.append(0x09) // \t
                case 0x75: // \uXXXX
                    let codeUnit = try parseHex4()
                    if (0xD800...0xDBFF).contains(codeUnit) {
                        // High surrogate must be followed by \uXXXX low surrogate.
                        guard pos + 2 <= bytes.count,
                              bytes[pos] == 0x5C,
                              bytes[pos + 1] == 0x75 else {
                            throw ControlCodecError.invalidJSON
                        }
                        pos += 2
                        let low = try parseHex4()
                        guard (0xDC00...0xDFFF).contains(low) else {
                            throw ControlCodecError.invalidJSON
                        }
                        let scalarValue = 0x10000 + ((UInt32(codeUnit - 0xD800) << 10) | UInt32(low - 0xDC00))
                        guard let scalar = UnicodeScalar(scalarValue) else {
                            throw ControlCodecError.invalidJSON
                        }
                        output.append(contentsOf: String(scalar).utf8)
                    } else if (0xDC00...0xDFFF).contains(codeUnit) {
                        // Lone low surrogate is illegal.
                        throw ControlCodecError.invalidJSON
                    } else {
                        guard let scalar = UnicodeScalar(codeUnit) else {
                            throw ControlCodecError.invalidJSON
                        }
                        output.append(contentsOf: String(scalar).utf8)
                    }
                default:
                    throw ControlCodecError.invalidJSON
                }
            } else {
                output.append(b)
            }
        }
        throw ControlCodecError.invalidJSON
    }

    private mutating func parseHex4() throws -> UInt16 {
        guard pos + 4 <= bytes.count else {
            throw ControlCodecError.invalidJSON
        }
        var value: UInt16 = 0
        for _ in 0..<4 {
            let b = bytes[pos]
            pos += 1
            let nibble: UInt16
            switch b {
            case 0x30...0x39: nibble = UInt16(b - 0x30)
            case 0x41...0x46: nibble = UInt16(b - 0x41 + 10)
            case 0x61...0x66: nibble = UInt16(b - 0x61 + 10)
            default: throw ControlCodecError.invalidJSON
            }
            value = (value << 4) | nibble
        }
        return value
    }
}
