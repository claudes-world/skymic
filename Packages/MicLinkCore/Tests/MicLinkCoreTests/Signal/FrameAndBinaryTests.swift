// SPDX-License-Identifier: MIT

import Foundation
import XCTest
@testable import MicLinkCore

final class FrameAndBinaryTests: XCTestCase {
    func testFrameLengthBoundariesMinMaxAndMaxPlusOne() throws {
        // Min length = 1 (type byte only, empty body)
        let minEncoded = try FrameCodec.encode(type: .hello, body: Data())
        XCTAssertEqual(minEncoded.count, 5)
        XCTAssertEqual(Array(minEncoded), [0x00, 0x00, 0x00, 0x01, FrameType.hello.rawValue])
        let minDecoded = try FrameCodec.decodeSingle(minEncoded)
        XCTAssertEqual(minDecoded.rawType, FrameType.hello.rawValue)
        XCTAssertTrue(minDecoded.body.isEmpty)

        // Min - 1 = 0 must be rejected on header and decodeSingle
        let zeroHeader = Data([0x00, 0x00, 0x00, 0x00])
        XCTAssertThrowsError(try FrameCodec.parseHeader(zeroHeader)) { error in
            XCTAssertEqual(error as? FrameCodecError, .invalidLength(0))
        }
        XCTAssertThrowsError(try FrameCodec.decodeSingle(zeroHeader)) { error in
            XCTAssertEqual(error as? FrameCodecError, .invalidLength(0))
        }

        // Max length = 65536 (1 type + 65535 body bytes)
        let maxBody = Data(repeating: 0x41, count: Timing.maxFrameLength - 1)
        let maxEncoded = try FrameCodec.encode(type: .offer, body: maxBody)
        XCTAssertEqual(maxEncoded.count, 4 + Timing.maxFrameLength)
        let maxDecoded = try FrameCodec.decodeSingle(maxEncoded)
        XCTAssertEqual(maxDecoded.body.count, Timing.maxFrameLength - 1)

        // Max + 1 = 65537 must be rejected on encode, parseHeader, decodeSingle, and FrameReader immediately
        let maxPlusOneBody = Data(repeating: 0x41, count: Timing.maxFrameLength)
        XCTAssertThrowsError(try FrameCodec.encode(type: .offer, body: maxPlusOneBody)) { error in
            XCTAssertEqual(error as? FrameCodecError, .invalidLength(UInt32(Timing.maxFrameLength + 1)))
        }
        let oversizedHeader = Data([0x00, 0x01, 0x00, 0x01]) // 65537
        XCTAssertThrowsError(try FrameCodec.parseHeader(oversizedHeader)) { error in
            XCTAssertEqual(error as? FrameCodecError, .invalidLength(65_537))
        }
        var reader = FrameReader()
        XCTAssertThrowsError(try reader.append(oversizedHeader)) { error in
            XCTAssertEqual(error as? FrameCodecError, .invalidLength(65_537))
        }
    }

    func testFrameCodecRejectsTruncationTrailingBytesAndUnknownTypes() throws {
        let valid = try FrameCodec.encode(type: .pairReject, body: Data([1]))

        // Truncated header (3 bytes)
        XCTAssertThrowsError(try FrameCodec.decodeSingle(Data(valid.prefix(3)))) { error in
            XCTAssertEqual(error as? FrameCodecError, .truncated)
        }
        // Truncated body (missing last byte)
        XCTAssertThrowsError(try FrameCodec.decodeSingle(Data(valid.dropLast()))) { error in
            XCTAssertEqual(error as? FrameCodecError, .truncated)
        }
        // Trailing bytes after frame
        var withTrailing = valid
        withTrailing.append(0x00)
        XCTAssertThrowsError(try FrameCodec.decodeSingle(withTrailing)) { error in
            XCTAssertEqual(error as? FrameCodecError, .trailingBytes(1))
        }
        // Unknown frame type (0x06, 0x15, 0xFF)
        for unknown: UInt8 in [0x00, 0x06, 0x0E, 0x15, 0x99, 0xFF] {
            let wire = try FrameCodec.encode(rawType: unknown, body: Data([1]))
            XCTAssertThrowsError(try FrameCodec.decodeSingle(wire)) { error in
                XCTAssertEqual(error as? FrameCodecError, .unknownFrameType(unknown))
            }
        }
    }

    func testFrameReaderHandlesChunkedAndBackToBackFrames() throws {
        let f1 = try FrameCodec.encode(type: .pairReject, body: Data([1]))
        let f2 = try FrameCodec.encode(type: .rejectPlain, body: Data([2]))
        var combined = f1
        combined.append(f2)

        var reader = FrameReader()
        // Feed 1 byte at a time
        var extracted: [WireFrame] = []
        for byte in combined {
            try reader.append(Data([byte]))
            while let frame = try reader.nextFrame() {
                extracted.append(frame)
            }
        }
        XCTAssertEqual(extracted.count, 2)
        XCTAssertEqual(extracted[0], WireFrame(type: .pairReject, body: Data([1])))
        XCTAssertEqual(extracted[1], WireFrame(type: .rejectPlain, body: Data([2])))
        XCTAssertFalse(reader.hasBufferedBytes)
    }

    func testMalformedIDsDeviceIDAndSessionUUIDv4() throws {
        // DeviceID wrong lengths
        for badLen in [0, 1, 15, 17, 32] {
            XCTAssertNil(DeviceID(bytes: Array(repeating: 0xAA, count: badLen)))
        }

        // Valid RFC 9562 UUIDv4
        let validV4 = try WireUUID.randomV4()
        XCTAssertTrue(WireUUID.isValidV4(validV4))
        let encodedV4 = WireUUID.networkBytes(validV4)
        XCTAssertEqual(encodedV4.count, 16)
        XCTAssertEqual(WireUUID.decode(encodedV4, requireV4: true), validV4)

        // Worked vector UUIDv4
        let vecBytes = TestHex.decode("00112233445546778899aabbccddeeff")
        XCTAssertTrue(WireUUID.isValidV4(vecBytes))
        XCTAssertNotNil(WireUUID.decode(vecBytes, requireV4: true))

        // Malformed UUIDs: nil/all-zero, wrong version (v1, v3, v5, v6, v7), wrong variant (00xx, 01xx, 11xx), wrong length
        let badUUIDHexes = [
            "00000000000000000000000000000000", // all-zero
            "00112233445516778899aabbccddeeff", // version 1
            "00112233445566778899aabbccddeeff", // version 6
            "00112233445576778899aabbccddeeff", // version 7
            "00112233445546770899aabbccddeeff", // variant 00xx
            "00112233445546774899aabbccddeeff", // variant 01xx
            "0011223344554677c899aabbccddeeff", // variant 110x
            "0011223344554677e899aabbccddeeff", // variant 111x
        ]
        for hex in badUUIDHexes {
            let bytes = TestHex.decode(hex)
            XCTAssertFalse(WireUUID.isValidV4(bytes), "Expected invalid v4 for \(hex)")
            XCTAssertNil(WireUUID.decode(bytes, requireV4: true))
            let nonV4UUID = try XCTUnwrap(WireUUID.decode(bytes, requireV4: false))
            XCTAssertThrowsError(try AuthenticatedSDPMessage(session: nonV4UUID, sdp: Data("v=0\r\n".utf8)))
            XCTAssertThrowsError(try AuthenticatedRejectMessage(session: nonV4UUID, reason: .busy))
        }
        // Wrong byte lengths for UUID decode
        XCTAssertNil(WireUUID.decode(Data(repeating: 0x44, count: 15), requireV4: false))
        XCTAssertNil(WireUUID.decode(Data(repeating: 0x44, count: 17), requireV4: false))
    }

    func testStrictUTF8RejectsInvalidSequencesAndNeverNormalizes() throws {
        // Invalid UTF-8 byte sequences: overlong, lone surrogate, truncated multibyte, stray continuation, > U+10FFFF
        let invalidSequences: [Data] = [
            Data([0xC0, 0xAF]),             // overlong '/'
            Data([0xE0, 0x80, 0xAF]),       // overlong 3-byte
            Data([0xED, 0xA0, 0x80]),       // UTF-16 high surrogate U+D800
            Data([0xED, 0xBF, 0xBF]),       // UTF-16 low surrogate U+DFFF
            Data([0xE2, 0x82]),             // truncated 3-byte
            Data([0x80]),                   // stray continuation byte
            Data([0xF4, 0x90, 0x80, 0x80]), // U+110000 (> U+10FFFF)
            Data([0xFF]),                   // invalid byte
        ]
        for bad in invalidSequences {
            XCTAssertNil(StrictUTF8.decode(bad))
            XCTAssertFalse(StrictUTF8.isValid(bad))
            XCTAssertFalse(StrictUTF8.isValidSDP(bad))
        }

        // NFC vs NFD must NEVER be normalized.
        let nfcBytes = Data([0x63, 0x61, 0x66, 0xC3, 0xA9])         // "caf\u{00E9}" (5 bytes)
        let nfdBytes = Data([0x63, 0x61, 0x66, 0x65, 0xCC, 0x81])   // "cafe\u{0301}" (6 bytes)
        let nfc = try XCTUnwrap(StrictUTF8.decode(nfcBytes))
        let nfd = try XCTUnwrap(StrictUTF8.decode(nfdBytes))
        XCTAssertEqual(Data(nfc.utf8), nfcBytes)
        XCTAssertEqual(Data(nfd.utf8), nfdBytes)
        XCTAssertNotEqual(Data(nfc.utf8), Data(nfd.utf8))

        // Device name byte-length boundaries (1..64 UTF-8 bytes, NOT Character count)
        XCTAssertNil(StrictUTF8.validateDeviceName(""))
        XCTAssertNotNil(StrictUTF8.validateDeviceName("A"))
        XCTAssertNotNil(StrictUTF8.validateDeviceName(String(repeating: "a", count: 64)))
        XCTAssertNil(StrictUTF8.validateDeviceName(String(repeating: "a", count: 65)))

        // 16 x 4-byte emoji = 64 UTF-8 bytes (accepted); 16 emoji + "a" = 65 UTF-8 bytes (rejected)
        let emoji64 = String(repeating: "🎙", count: 16)
        XCTAssertEqual(emoji64.utf8.count, 64)
        XCTAssertNotNil(StrictUTF8.validateDeviceName(emoji64))
        XCTAssertNil(StrictUTF8.validateDeviceName(emoji64 + "a"))
    }

    func testConnectionQuotaTrackerEnforces8TotalAnd4PerSource() {
        var tracker = ConnectionQuotaTracker()
        let s1a = UUID(), s1b = UUID(), s1c = UUID(), s1d = UUID(), s1e = UUID()
        XCTAssertTrue(tracker.admit(id: s1a, source: "100.64.0.1"))
        XCTAssertTrue(tracker.admit(id: s1b, source: "100.64.0.1"))
        XCTAssertTrue(tracker.admit(id: s1c, source: "100.64.0.1"))
        XCTAssertTrue(tracker.admit(id: s1d, source: "100.64.0.1"))
        // 5th from same source rejected (max 4 per source to accommodate up to 3 staggered parallel connects)
        XCTAssertFalse(tracker.admit(id: s1e, source: "100.64.0.1"))
        XCTAssertEqual(tracker.count(forSource: "100.64.0.1"), Timing.maxPendingConnectionsPerSource)

        // Fill up to 8 total across a 2nd source
        var others: [UUID] = []
        for _ in 1...4 {
            let id = UUID()
            XCTAssertTrue(tracker.admit(id: id, source: "100.64.0.2"))
            others.append(id)
        }
        XCTAssertEqual(tracker.totalCount, Timing.maxPendingConnections)
        // 9th from a fresh source rejected (max 8 total)
        XCTAssertFalse(tracker.admit(id: UUID(), source: "100.64.0.99"))

        // Releasing one frees both total and per-source slot
        tracker.release(id: s1a)
        XCTAssertEqual(tracker.totalCount, 7)
        XCTAssertEqual(tracker.count(forSource: "100.64.0.1"), 3)
        XCTAssertTrue(tracker.admit(id: s1e, source: "100.64.0.1"))
        XCTAssertEqual(tracker.totalCount, 8)
    }

    func testRejectsUInt32MaxHeaderInvalidEnumReasonsAndRedactsSecrets() throws {
        // UInt32.max header rejected immediately
        let maxU32Header = Data([0xFF, 0xFF, 0xFF, 0xFF])
        XCTAssertThrowsError(try FrameCodec.parseHeader(maxU32Header)) { err in
            XCTAssertEqual(err as? FrameCodecError, .invalidLength(UInt32.max))
        }
        var reader = FrameReader()
        XCTAssertThrowsError(try reader.append(maxU32Header)) { err in
            XCTAssertEqual(err as? FrameCodecError, .invalidLength(UInt32.max))
        }

        // Invalid enum values for PairReject (valid: 1,2,3,4), RejectPlain (valid: 1,2,4), Reject (valid: 4,7,8)
        for bad: UInt8 in [0, 5, 6, 9, 255] {
            XCTAssertThrowsError(try PairRejectMessage.decode(WireFrame(type: .pairReject, body: Data([bad]))))
        }
        for bad: UInt8 in [0, 3, 5, 7, 8, 255] {
            XCTAssertThrowsError(try RejectPlainMessage.decode(WireFrame(type: .rejectPlain, body: Data([bad]))))
        }
        let session = try WireUUID.randomV4()
        for bad: UInt8 in [0, 1, 2, 3, 5, 6, 9, 255] {
            var body = WireUUID.networkBytes(session)
            body.append(bad)
            XCTAssertThrowsError(try AuthenticatedRejectMessage.parseBodyWithoutTag(body))
        }

        // Random DeviceID generation
        let r1 = try DeviceID.random()
        let r2 = try DeviceID.random()
        XCTAssertEqual(r1.bytes.count, 16)
        XCTAssertEqual(r2.bytes.count, 16)
        XCTAssertNotEqual(r1, r2)

        // Secret redaction check: descriptions never expose keys, tags, or SDP content
        let secretKey = Data(repeating: 0xAB, count: 32)
        let sessionKeys = try SessionKeys(pairingKey: secretKey)
        XCTAssertEqual(sessionKeys.description, "SessionKeys(redacted)")
        XCTAssertEqual(sessionKeys.debugDescription, "SessionKeys(redacted)")

        let secretSDP = Data("v=0\r\na=ice-pwd:supersecretpassword\r\n".utf8)
        let authSDP = try AuthenticatedSDPMessage(session: session, sdp: secretSDP)
        XCTAssertFalse(authSDP.description.contains("supersecretpassword"))
        XCTAssertFalse(authSDP.debugDescription.contains("supersecretpassword"))

        let wire = WireFrame(type: .offer, body: secretSDP)
        XCTAssertFalse(wire.description.contains("supersecretpassword"))
        XCTAssertFalse(wire.debugDescription.contains("supersecretpassword"))

        let c1 = try PairConfirmIMessage(tagI: Data(repeating: 0xCD, count: 32))
        let c2 = try PairConfirmRMessage(tagR: Data(repeating: 0xCD, count: 32), tagKR: Data(repeating: 0xEF, count: 32))
        let c3 = try PairDoneMessage(tagKI: Data(repeating: 0x12, count: 32))
        XCTAssertEqual(c1.description, "PairConfirmIMessage(redacted)")
        XCTAssertEqual(c2.description, "PairConfirmRMessage(redacted)")
        XCTAssertEqual(c3.description, "PairDoneMessage(redacted)")
    }
}
