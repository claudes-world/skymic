// SPDX-License-Identifier: MIT

import Foundation

// MARK: - Frame Types

public enum FrameType: UInt8, CaseIterable, Sendable {
    // Pairing
    case pairInit = 0x01
    case pairResp = 0x02
    case pairConfirmI = 0x03
    case pairConfirmR = 0x04
    case pairDone = 0x05
    case pairReject = 0x0F

    // Session
    case hello = 0x10
    case challenge = 0x11
    case offer = 0x12
    case answer = 0x13
    case reject = 0x14
    case rejectPlain = 0x1F
}

// MARK: - Wire Frame

/// Raw framed message `u32(length) | type | body`, preserving exact received body bytes
/// for constant-time authentication and transcript hashing.
public struct WireFrame: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawType: UInt8
    public let body: Data

    public var frameType: FrameType? {
        FrameType(rawValue: rawType)
    }

    public init(type: FrameType, body: Data) {
        self.rawType = type.rawValue
        self.body = body
    }

    public init(rawType: UInt8, body: Data) {
        self.rawType = rawType
        self.body = body
    }

    public var description: String {
        "WireFrame(type: 0x\(String(rawType, radix: 16)), bodyBytes: \(body.count))"
    }

    public var debugDescription: String {
        description
    }
}

// MARK: - Frame Codec

public enum FrameCodecError: Error, Equatable, Sendable {
    case invalidLength(UInt32)
    case truncated
    case trailingBytes(Int)
    case unknownFrameType(UInt8)
}

public enum FrameCodec {
    public static let headerByteCount = 4

    /// Validates and returns the declared frame length (`1...65536`) from a 4-byte big-endian prefix.
    public static func parseHeader(_ header: Data) throws -> Int {
        guard header.count >= headerByteCount else {
            throw FrameCodecError.truncated
        }
        var reader = ByteReader(header)
        let declared = try reader.readUInt32BE()
        guard declared >= UInt32(Timing.minFrameLength),
              declared <= UInt32(Timing.maxFrameLength) else {
            throw FrameCodecError.invalidLength(declared)
        }
        return Int(declared)
    }

    /// Encodes a single `u32(length) | type | body` frame, rejecting out-of-range lengths.
    public static func encode(_ frame: WireFrame) throws -> Data {
        try encode(rawType: frame.rawType, body: frame.body)
    }

    public static func encode(type: FrameType, body: Data) throws -> Data {
        try encode(rawType: type.rawValue, body: body)
    }

    public static func encode(rawType: UInt8, body: Data) throws -> Data {
        let totalPayloadLength = 1 + body.count
        guard totalPayloadLength >= Timing.minFrameLength,
              totalPayloadLength <= Timing.maxFrameLength else {
            throw FrameCodecError.invalidLength(UInt32(clamping: totalPayloadLength))
        }
        var writer = ByteWriter(capacity: headerByteCount + totalPayloadLength)
        writer.writeUInt32BE(UInt32(totalPayloadLength))
        writer.writeUInt8(rawType)
        writer.writeBytes(body)
        return writer.data
    }

    /// Decodes exactly one complete frame from `data`. Rejects truncation, invalid length,
    /// unknown frame types (when `requireKnownType` is true), and trailing bytes.
    public static func decodeSingle(_ data: Data, requireKnownType: Bool = true) throws -> WireFrame {
        let declared = try parseHeader(data)
        let expectedTotal = headerByteCount + declared
        if data.count < expectedTotal {
            throw FrameCodecError.truncated
        }
        if data.count > expectedTotal {
            throw FrameCodecError.trailingBytes(data.count - expectedTotal)
        }
        let typeIndex = data.index(data.startIndex, offsetBy: headerByteCount)
        let rawType = data[typeIndex]
        if requireKnownType, FrameType(rawValue: rawType) == nil {
            throw FrameCodecError.unknownFrameType(rawType)
        }
        let bodyStart = data.index(after: typeIndex)
        let body = Data(data[bodyStart..<data.endIndex])
        return WireFrame(rawType: rawType, body: body)
    }
}

// MARK: - Incremental Frame Reader (Pure State, No Sockets)

/// Streaming frame reassembler that validates lengths immediately upon receiving 4 header bytes
/// so oversized frames (> 65536) or zero-length frames are rejected before buffering their body.
public struct FrameReader: Sendable {
    private var buffer: Data = Data()
    private var expectedLength: Int?
    private var failed: Bool = false

    public init() {}

    public var bufferedByteCount: Int {
        buffer.count
    }

    public var hasBufferedBytes: Bool {
        !buffer.isEmpty
    }

    /// Appends an incoming TCP chunk and validates the next frame header immediately if available.
    public mutating func append(_ chunk: Data) throws {
        if failed {
            throw FrameCodecError.invalidLength(0)
        }
        guard !chunk.isEmpty else { return }
        buffer.append(chunk)
        try validateHeaderIfNeeded()
    }

    /// Pops the next complete frame if all bytes have arrived, or returns `nil` while waiting for more.
    public mutating func nextFrame(requireKnownType: Bool = true) throws -> WireFrame? {
        if failed {
            throw FrameCodecError.invalidLength(0)
        }
        try validateHeaderIfNeeded()
        guard let declared = expectedLength else {
            return nil
        }
        let total = FrameCodec.headerByteCount + declared
        guard buffer.count >= total else {
            return nil
        }
        let frameStart = buffer.startIndex
        let typeIndex = buffer.index(frameStart, offsetBy: FrameCodec.headerByteCount)
        let rawType = buffer[typeIndex]
        let bodyStart = buffer.index(after: typeIndex)
        let frameEnd = buffer.index(frameStart, offsetBy: total)
        let body = Data(buffer[bodyStart..<frameEnd])

        if frameEnd == buffer.endIndex {
            buffer.removeAll(keepingCapacity: true)
        } else {
            buffer = Data(buffer[frameEnd..<buffer.endIndex])
        }
        expectedLength = nil

        if requireKnownType, FrameType(rawValue: rawType) == nil {
            failed = true
            throw FrameCodecError.unknownFrameType(rawType)
        }

        // Eagerly validate next header if already buffered.
        if buffer.count >= FrameCodec.headerByteCount {
            try validateHeaderIfNeeded()
        }

        return WireFrame(rawType: rawType, body: body)
    }

    private mutating func validateHeaderIfNeeded() throws {
        guard expectedLength == nil, buffer.count >= FrameCodec.headerByteCount else {
            return
        }
        do {
            expectedLength = try FrameCodec.parseHeader(buffer)
        } catch {
            failed = true
            throw error
        }
    }
}

// MARK: - Pending Connection Quota Tracker

/// Tracks pending signalling/pairing connections against wire-protocol limits:
/// max 8 pending connections total, max 2 per source address.
public struct ConnectionQuotaTracker: Sendable {
    public let maxTotal: Int
    public let maxPerSource: Int
    private var connections: [UUID: String] = [:]
    private var countBySource: [String: Int] = [:]

    public init(
        maxTotal: Int = Timing.maxPendingConnections,
        maxPerSource: Int = Timing.maxPendingConnectionsPerSource
    ) {
        self.maxTotal = maxTotal
        self.maxPerSource = maxPerSource
    }

    public var totalCount: Int {
        connections.count
    }

    public func count(forSource source: String) -> Int {
        countBySource[source, default: 0]
    }

    public mutating func admit(id: UUID, source: String) -> Bool {
        guard connections[id] == nil else { return false }
        guard connections.count < maxTotal else { return false }
        let current = countBySource[source, default: 0]
        guard current < maxPerSource else { return false }
        connections[id] = source
        countBySource[source] = current + 1
        return true
    }

    public mutating func release(id: UUID) {
        guard let source = connections.removeValue(forKey: id) else { return }
        if let current = countBySource[source], current > 1 {
            countBySource[source] = current - 1
        } else {
            countBySource.removeValue(forKey: source)
        }
    }
}
