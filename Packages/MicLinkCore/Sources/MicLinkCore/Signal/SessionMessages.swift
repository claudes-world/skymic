// SPDX-License-Identifier: MIT

import Foundation

// MARK: - Session Reject Reasons

public enum SessionRejectReason: UInt8, CaseIterable, Equatable, Sendable {
    case busy = 4
    case noCandidate = 7
    case internalError = 8

    public var signalFailure: SignalFailure {
        switch self {
        case .busy: return .busy
        case .noCandidate: return .noCandidate
        case .internalError: return .internalError
        }
    }
}

public enum PlainRejectReason: UInt8, CaseIterable, Equatable, Sendable {
    case notRecognised = 1
    case version = 2
    case busy = 4

    public var signalFailure: SignalFailure {
        switch self {
        case .notRecognised: return .notRecognised
        case .version: return .plainVersion
        case .busy: return .plainBusy
        }
    }
}

// MARK: - Session Key Schedule

public struct SessionKeys: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let d: Data
    public let kir: Data
    public let kri: Data

    public var description: String { "SessionKeys(redacted)" }
    public var debugDescription: String { description }

    public static let domainLabel = Data("MicLink-Sig-v1".utf8)
    public static let domainLabelLP = WireCrypto.lp(domainLabel)
    public static let initiatorToResponderInfo = Data("I to R".utf8)
    public static let responderToInitiatorInfo = Data("R to I".utf8)
    public static let zeroPrevHash = Data(repeating: 0, count: 32)

    public init(pairingKey: Data) throws {
        guard pairingKey.count == Timing.pairingKeyBytes else {
            throw WireCryptoError.invalidKeyLength
        }
        let d = WireCrypto.hkdfExtract(salt: Self.domainLabel, ikm: pairingKey)
        let kir = WireCrypto.hkdfExpand32(prk: d, info: Self.initiatorToResponderInfo)
        let kri = WireCrypto.hkdfExpand32(prk: d, info: Self.responderToInitiatorInfo)
        self.d = d
        self.kir = kir
        self.kri = kri
    }

    /// Builds `LP(L) | dir | type | idI | idR | C | S | prev | bodyWithoutTag`.
    public static func tagInput(
        directionByte: UInt8,
        frameType: FrameType,
        idI: DeviceID,
        idR: DeviceID,
        clientNonce: Data,
        serverNonce: Data,
        prevHash: Data,
        bodyWithoutTag: Data
    ) throws -> Data {
        guard clientNonce.count == Timing.nonceBytes,
              serverNonce.count == Timing.nonceBytes,
              prevHash.count == 32 else {
            throw WireBinaryError.lengthOutOfRange
        }
        var writer = ByteWriter(capacity: domainLabelLP.count + 2 + 16 + 16 + 16 + 16 + 32 + bodyWithoutTag.count)
        writer.writeBytes(domainLabelLP)
        writer.writeUInt8(directionByte)
        writer.writeUInt8(frameType.rawValue)
        writer.writeDeviceID(idI)
        writer.writeDeviceID(idR)
        writer.writeBytes(clientNonce)
        writer.writeBytes(serverNonce)
        writer.writeBytes(prevHash)
        writer.writeBytes(bodyWithoutTag)
        return writer.data
    }

    public func offerTag(
        idI: DeviceID,
        idR: DeviceID,
        clientNonce: Data,
        serverNonce: Data,
        bodyWithoutTag: Data
    ) throws -> Data {
        let input = try Self.tagInput(
            directionByte: 0x49, // "I"
            frameType: .offer,
            idI: idI,
            idR: idR,
            clientNonce: clientNonce,
            serverNonce: serverNonce,
            prevHash: Self.zeroPrevHash,
            bodyWithoutTag: bodyWithoutTag
        )
        return WireCrypto.hmacSHA256(key: kir, data: input)
    }

    public func verifyOfferTag(
        _ tag: Data,
        idI: DeviceID,
        idR: DeviceID,
        clientNonce: Data,
        serverNonce: Data,
        bodyWithoutTag: Data
    ) -> Bool {
        guard let input = try? Self.tagInput(
            directionByte: 0x49, // "I"
            frameType: .offer,
            idI: idI,
            idR: idR,
            clientNonce: clientNonce,
            serverNonce: serverNonce,
            prevHash: Self.zeroPrevHash,
            bodyWithoutTag: bodyWithoutTag
        ) else {
            return false
        }
        return WireCrypto.verifyHMACSHA256(tag: tag, key: kir, data: input)
    }

    public func replyTag(
        frameType: FrameType,
        idI: DeviceID,
        idR: DeviceID,
        clientNonce: Data,
        serverNonce: Data,
        offerBodyHash: Data,
        bodyWithoutTag: Data
    ) throws -> Data {
        precondition(frameType == .answer || frameType == .reject)
        let input = try Self.tagInput(
            directionByte: 0x52, // "R"
            frameType: frameType,
            idI: idI,
            idR: idR,
            clientNonce: clientNonce,
            serverNonce: serverNonce,
            prevHash: offerBodyHash,
            bodyWithoutTag: bodyWithoutTag
        )
        return WireCrypto.hmacSHA256(key: kri, data: input)
    }

    public func verifyReplyTag(
        _ tag: Data,
        frameType: FrameType,
        idI: DeviceID,
        idR: DeviceID,
        clientNonce: Data,
        serverNonce: Data,
        offerBodyHash: Data,
        bodyWithoutTag: Data
    ) -> Bool {
        guard frameType == .answer || frameType == .reject else { return false }
        guard let input = try? Self.tagInput(
            directionByte: 0x52, // "R"
            frameType: frameType,
            idI: idI,
            idR: idR,
            clientNonce: clientNonce,
            serverNonce: serverNonce,
            prevHash: offerBodyHash,
            bodyWithoutTag: bodyWithoutTag
        ) else {
            return false
        }
        return WireCrypto.verifyHMACSHA256(tag: tag, key: kri, data: input)
    }
}

// MARK: - Session Messages

public enum SessionMessageError: Error, Equatable, Sendable {
    case wrongFrameType
    case unsupportedVersion(UInt8)
    case malformed
}

public struct HelloMessage: Equatable, Sendable {
    public static let protocolVersion: UInt8 = 0x01
    public static let bodyLength = 1 + Timing.deviceIDBytes + Timing.nonceBytes // 33

    public let idI: DeviceID
    public let clientNonce: Data

    public init(idI: DeviceID, clientNonce: Data) throws {
        guard clientNonce.count == Timing.nonceBytes else {
            throw SessionMessageError.malformed
        }
        self.idI = idI
        self.clientNonce = clientNonce
    }

    public func encodeBody() -> Data {
        var writer = ByteWriter(capacity: Self.bodyLength)
        writer.writeUInt8(Self.protocolVersion)
        writer.writeDeviceID(idI)
        writer.writeBytes(clientNonce)
        return writer.data
    }

    public func encodeFrame() throws -> Data {
        try FrameCodec.encode(type: .hello, body: encodeBody())
    }

    public static func decode(_ frame: WireFrame) throws -> HelloMessage {
        guard frame.rawType == FrameType.hello.rawValue else {
            throw SessionMessageError.wrongFrameType
        }
        guard !frame.body.isEmpty else {
            throw SessionMessageError.malformed
        }
        var reader = ByteReader(frame.body)
        let version: UInt8
        do {
            version = try reader.readUInt8()
        } catch {
            throw SessionMessageError.malformed
        }
        guard version == protocolVersion else {
            throw SessionMessageError.unsupportedVersion(version)
        }
        guard frame.body.count == bodyLength else {
            throw SessionMessageError.malformed
        }
        do {
            let idI = try reader.readDeviceID()
            let nonce = try reader.readBytes(count: Timing.nonceBytes)
            try reader.requireEnd()
            return try HelloMessage(idI: idI, clientNonce: nonce)
        } catch {
            throw SessionMessageError.malformed
        }
    }
}

public struct ChallengeMessage: Equatable, Sendable {
    public static let bodyLength = Timing.deviceIDBytes + Timing.nonceBytes // 32

    public let idR: DeviceID
    public let serverNonce: Data

    public init(idR: DeviceID, serverNonce: Data) throws {
        guard serverNonce.count == Timing.nonceBytes else {
            throw SessionMessageError.malformed
        }
        self.idR = idR
        self.serverNonce = serverNonce
    }

    public func encodeBody() -> Data {
        var writer = ByteWriter(capacity: Self.bodyLength)
        writer.writeDeviceID(idR)
        writer.writeBytes(serverNonce)
        return writer.data
    }

    public func encodeFrame() throws -> Data {
        try FrameCodec.encode(type: .challenge, body: encodeBody())
    }

    public static func decode(_ frame: WireFrame) throws -> ChallengeMessage {
        guard frame.rawType == FrameType.challenge.rawValue else {
            throw SessionMessageError.wrongFrameType
        }
        guard frame.body.count == bodyLength else {
            throw SessionMessageError.malformed
        }
        var reader = ByteReader(frame.body)
        do {
            let idR = try reader.readDeviceID()
            let nonce = try reader.readBytes(count: Timing.nonceBytes)
            try reader.requireEnd()
            return try ChallengeMessage(idR: idR, serverNonce: nonce)
        } catch {
            throw SessionMessageError.malformed
        }
    }
}

/// Authenticated SDP payload (`Offer` or `Answer`): `session | LP(sdp) | tag`.
public struct AuthenticatedSDPMessage: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let session: UUID
    public let sdp: Data

    public var description: String {
        "AuthenticatedSDPMessage(session: \(session.uuidString), sdpBytes: \(sdp.count))"
    }

    public var debugDescription: String { description }

    public init(session: UUID, sdp: Data) throws {
        guard WireUUID.isValidV4(session), StrictUTF8.isValidSDP(sdp) else {
            throw SessionMessageError.malformed
        }
        self.session = session
        self.sdp = sdp
    }

    public func encodeBodyWithoutTag() throws -> Data {
        var writer = ByteWriter(capacity: Timing.sessionIDBytes + 2 + sdp.count)
        try writer.writeUUID(session, requireV4: true)
        try writer.writeLP(sdp)
        return writer.data
    }

    /// Splits a raw authenticated frame body into `(bodyWithoutTag, tag)` before any SDP parsing.
    public static func splitTaggedBody(_ body: Data) throws -> (bodyWithoutTag: Data, tag: Data) {
        guard body.count >= Timing.tagBytes else {
            throw SessionMessageError.malformed
        }
        let split = body.index(body.endIndex, offsetBy: -Timing.tagBytes)
        return (Data(body[body.startIndex..<split]), Data(body[split..<body.endIndex]))
    }

    /// Strictly parses `session | LP(sdp)` after tag authentication succeeds.
    public static func parseBodyWithoutTag(_ bodyWithoutTag: Data) throws -> AuthenticatedSDPMessage {
        var reader = ByteReader(bodyWithoutTag)
        do {
            let session = try reader.readUUID(requireV4: true)
            let sdp = try reader.readLP(minBytes: Timing.minSDPBytes, maxBytes: Timing.maxSDPBytes)
            try reader.requireEnd()
            guard StrictUTF8.isValidSDP(sdp) else {
                throw SessionMessageError.malformed
            }
            return try AuthenticatedSDPMessage(session: session, sdp: sdp)
        } catch {
            throw SessionMessageError.malformed
        }
    }
}

/// Authenticated `Reject`: `session | reason | tag`.
public struct AuthenticatedRejectMessage: Equatable, Sendable {
    public static let bodyWithoutTagLength = Timing.sessionIDBytes + 1 // 17

    public let session: UUID
    public let reason: SessionRejectReason

    public init(session: UUID, reason: SessionRejectReason) throws {
        guard WireUUID.isValidV4(session) else {
            throw SessionMessageError.malformed
        }
        self.session = session
        self.reason = reason
    }

    public func encodeBodyWithoutTag() throws -> Data {
        var writer = ByteWriter(capacity: Self.bodyWithoutTagLength)
        try writer.writeUUID(session, requireV4: true)
        writer.writeUInt8(reason.rawValue)
        return writer.data
    }

    public static func parseBodyWithoutTag(_ bodyWithoutTag: Data) throws -> AuthenticatedRejectMessage {
        guard bodyWithoutTag.count == bodyWithoutTagLength else {
            throw SessionMessageError.malformed
        }
        var reader = ByteReader(bodyWithoutTag)
        do {
            let session = try reader.readUUID(requireV4: true)
            let rawReason = try reader.readUInt8()
            try reader.requireEnd()
            guard let reason = SessionRejectReason(rawValue: rawReason) else {
                throw SessionMessageError.malformed
            }
            return try AuthenticatedRejectMessage(session: session, reason: reason)
        } catch {
            throw SessionMessageError.malformed
        }
    }
}

public struct RejectPlainMessage: Equatable, Sendable {
    public let reason: PlainRejectReason

    public init(reason: PlainRejectReason) {
        self.reason = reason
    }

    public func encodeBody() -> Data {
        Data([reason.rawValue])
    }

    public func encodeFrame() throws -> Data {
        try FrameCodec.encode(type: .rejectPlain, body: encodeBody())
    }

    public static func decode(_ frame: WireFrame) throws -> RejectPlainMessage {
        guard frame.rawType == FrameType.rejectPlain.rawValue else {
            throw SessionMessageError.wrongFrameType
        }
        guard frame.body.count == 1,
              let reason = PlainRejectReason(rawValue: frame.body[frame.body.startIndex]) else {
            throw SessionMessageError.malformed
        }
        return RejectPlainMessage(reason: reason)
    }
}
