// SPDX-License-Identifier: MIT

import Foundation

// MARK: - PairReject Reason

public enum PairRejectReason: UInt8, CaseIterable, Equatable, Sendable {
    case busy = 1
    case expiredOrNoCode = 2
    case failed = 3
    case storage = 4
}

// MARK: - Pairing Message Errors

public enum PairingMessageError: Error, Equatable, Sendable {
    case wrongFrameType
    case unsupportedVersion(UInt8)
    case malformed
    case invalidName
}

// MARK: - Participant Payload (A or B)

/// Represents `A = idI | LP(nameI) | epkI | nI` or `B = idR | LP(nameR) | epkR | nR`,
/// preserving exact wire bytes so transcript hash `TH` is computed without re-encoding or normalization.
public struct PairingParticipantPayload: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: DeviceID
    public let name: String
    public let ephemeralPublicKey: Data
    public let nonce: Data
    public let rawBytes: Data

    public var description: String {
        "PairingParticipantPayload(nameBytes: \(name.utf8.count))"
    }

    public var debugDescription: String { description }

    public init(id: DeviceID, name: String, ephemeralPublicKey: Data, nonce: Data) throws {
        guard let nameBytes = StrictUTF8.validateDeviceName(name) else {
            throw PairingMessageError.invalidName
        }
        guard ephemeralPublicKey.count == Timing.ephemeralKeyBytes,
              nonce.count == Timing.nonceBytes else {
            throw PairingMessageError.malformed
        }
        var writer = ByteWriter(capacity: Timing.deviceIDBytes + 2 + nameBytes.count + Timing.ephemeralKeyBytes + Timing.nonceBytes)
        writer.writeDeviceID(id)
        try writer.writeLP(nameBytes)
        writer.writeBytes(ephemeralPublicKey)
        writer.writeBytes(nonce)

        self.id = id
        self.name = name
        self.ephemeralPublicKey = ephemeralPublicKey
        self.nonce = nonce
        self.rawBytes = writer.data
    }

    public static func decode(rawBytes: Data) throws -> PairingParticipantPayload {
        var reader = ByteReader(rawBytes)
        do {
            let id = try reader.readDeviceID()
            let nameData = try reader.readLP(minBytes: Timing.minNameBytes, maxBytes: Timing.maxNameBytes)
            guard let name = StrictUTF8.decode(nameData) else {
                throw PairingMessageError.invalidName
            }
            let epk = try reader.readBytes(count: Timing.ephemeralKeyBytes)
            let nonce = try reader.readBytes(count: Timing.nonceBytes)
            try reader.requireEnd()
            return PairingParticipantPayload(
                id: id,
                name: name,
                ephemeralPublicKey: epk,
                nonce: nonce,
                rawBytes: rawBytes
            )
        } catch let error as PairingMessageError {
            throw error
        } catch {
            throw PairingMessageError.malformed
        }
    }

    private init(id: DeviceID, name: String, ephemeralPublicKey: Data, nonce: Data, rawBytes: Data) {
        self.id = id
        self.name = name
        self.ephemeralPublicKey = ephemeralPublicKey
        self.nonce = nonce
        self.rawBytes = rawBytes
    }
}

// MARK: - Pairing Wire Messages

public struct PairInitMessage: Equatable, Sendable {
    public static let protocolVersion: UInt8 = 0x01
    public let payload: PairingParticipantPayload

    public init(payload: PairingParticipantPayload) {
        self.payload = payload
    }

    public func encodeBody() -> Data {
        var writer = ByteWriter(capacity: 1 + payload.rawBytes.count)
        writer.writeUInt8(Self.protocolVersion)
        writer.writeBytes(payload.rawBytes)
        return writer.data
    }

    public func encodeFrame() throws -> Data {
        try FrameCodec.encode(type: .pairInit, body: encodeBody())
    }

    public static func decode(_ frame: WireFrame) throws -> PairInitMessage {
        guard frame.rawType == FrameType.pairInit.rawValue else {
            throw PairingMessageError.wrongFrameType
        }
        guard !frame.body.isEmpty else {
            throw PairingMessageError.malformed
        }
        let version = frame.body[frame.body.startIndex]
        guard version == protocolVersion else {
            throw PairingMessageError.unsupportedVersion(version)
        }
        let rawA = Data(frame.body[frame.body.index(after: frame.body.startIndex)..<frame.body.endIndex])
        let payload = try PairingParticipantPayload.decode(rawBytes: rawA)
        return PairInitMessage(payload: payload)
    }
}

public struct PairRespMessage: Equatable, Sendable {
    public let payload: PairingParticipantPayload

    public init(payload: PairingParticipantPayload) {
        self.payload = payload
    }

    public func encodeBody() -> Data {
        payload.rawBytes
    }

    public func encodeFrame() throws -> Data {
        try FrameCodec.encode(type: .pairResp, body: encodeBody())
    }

    public static func decode(_ frame: WireFrame) throws -> PairRespMessage {
        guard frame.rawType == FrameType.pairResp.rawValue else {
            throw PairingMessageError.wrongFrameType
        }
        let payload = try PairingParticipantPayload.decode(rawBytes: frame.body)
        return PairRespMessage(payload: payload)
    }
}

public struct PairConfirmIMessage: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let tagI: Data

    public var description: String { "PairConfirmIMessage(redacted)" }
    public var debugDescription: String { description }

    public init(tagI: Data) throws {
        guard tagI.count == Timing.tagBytes else {
            throw PairingMessageError.malformed
        }
        self.tagI = tagI
    }

    public func encodeFrame() throws -> Data {
        try FrameCodec.encode(type: .pairConfirmI, body: tagI)
    }

    public static func decode(_ frame: WireFrame) throws -> PairConfirmIMessage {
        guard frame.rawType == FrameType.pairConfirmI.rawValue else {
            throw PairingMessageError.wrongFrameType
        }
        return try PairConfirmIMessage(tagI: frame.body)
    }
}

public struct PairConfirmRMessage: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let tagR: Data
    public let tagKR: Data

    public var description: String { "PairConfirmRMessage(redacted)" }
    public var debugDescription: String { description }

    public init(tagR: Data, tagKR: Data) throws {
        guard tagR.count == Timing.tagBytes, tagKR.count == Timing.tagBytes else {
            throw PairingMessageError.malformed
        }
        self.tagR = tagR
        self.tagKR = tagKR
    }

    public func encodeBody() -> Data {
        var body = Data(capacity: Timing.tagBytes * 2)
        body.append(tagR)
        body.append(tagKR)
        return body
    }

    public func encodeFrame() throws -> Data {
        try FrameCodec.encode(type: .pairConfirmR, body: encodeBody())
    }

    public static func decode(_ frame: WireFrame) throws -> PairConfirmRMessage {
        guard frame.rawType == FrameType.pairConfirmR.rawValue else {
            throw PairingMessageError.wrongFrameType
        }
        guard frame.body.count == Timing.tagBytes * 2 else {
            throw PairingMessageError.malformed
        }
        let mid = frame.body.index(frame.body.startIndex, offsetBy: Timing.tagBytes)
        let tagR = Data(frame.body[frame.body.startIndex..<mid])
        let tagKR = Data(frame.body[mid..<frame.body.endIndex])
        return try PairConfirmRMessage(tagR: tagR, tagKR: tagKR)
    }
}

public struct PairDoneMessage: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let tagKI: Data

    public var description: String { "PairDoneMessage(redacted)" }
    public var debugDescription: String { description }

    public init(tagKI: Data) throws {
        guard tagKI.count == Timing.tagBytes else {
            throw PairingMessageError.malformed
        }
        self.tagKI = tagKI
    }

    public func encodeFrame() throws -> Data {
        try FrameCodec.encode(type: .pairDone, body: tagKI)
    }

    public static func decode(_ frame: WireFrame) throws -> PairDoneMessage {
        guard frame.rawType == FrameType.pairDone.rawValue else {
            throw PairingMessageError.wrongFrameType
        }
        return try PairDoneMessage(tagKI: frame.body)
    }
}

public struct PairRejectMessage: Equatable, Sendable {
    public let reason: PairRejectReason

    public init(reason: PairRejectReason) {
        self.reason = reason
    }

    public func encodeBody() -> Data {
        Data([reason.rawValue])
    }

    public func encodeFrame() throws -> Data {
        try FrameCodec.encode(type: .pairReject, body: encodeBody())
    }

    public static func decode(_ frame: WireFrame) throws -> PairRejectMessage {
        guard frame.rawType == FrameType.pairReject.rawValue else {
            throw PairingMessageError.wrongFrameType
        }
        guard frame.body.count == 1,
              let reason = PairRejectReason(rawValue: frame.body[frame.body.startIndex]) else {
            throw PairingMessageError.malformed
        }
        return PairRejectMessage(reason: reason)
    }
}

// MARK: - Pairing Key Schedule

public struct PairingKeySchedule: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let domainLabel = Data("MicLink-Pair-v1".utf8)
    public static let domainLabelLP = WireCrypto.lp(domainLabel)
    private static let confirmILabel = Data("confirm I".utf8)
    private static let confirmRLabel = Data("confirm R".utf8)
    private static let pairingKeyLabel = Data("pairing key".utf8)
    private static let keyRLabel = Data("key R".utf8)
    private static let keyILabel = Data("key I".utf8)

    public let sharedSecretZ: Data
    public let transcriptHash: Data
    public let prk: Data
    public let kcI: Data
    public let kcR: Data
    public let pairingKey: Data
    public let tagI: Data
    public let tagR: Data
    public let tagKR: Data
    public let tagKI: Data

    public var description: String { "PairingKeySchedule(redacted)" }
    public var debugDescription: String { description }

    /// Derives the complete wire-protocol pairing key schedule from raw X25519 private key, peer public key,
    /// exact wire payloads `A` and `B`, and `code12`. Rejects all-zero X25519 shared secrets.
    public init(
        ownPrivateKey: Data,
        peerPublicKey: Data,
        rawA: Data,
        rawB: Data,
        code: PairingCode
    ) throws {
        let z = try WireCrypto.x25519SharedSecret(
            rawPrivateKey: ownPrivateKey,
            peerPublicKey: peerPublicKey
        )

        var thInput = Data(capacity: Self.domainLabelLP.count + 2 + rawA.count + rawB.count)
        thInput.append(Self.domainLabelLP)
        thInput.append(0x49) // "I"
        thInput.append(rawA)
        thInput.append(0x52) // "R"
        thInput.append(rawB)
        let th = WireCrypto.sha256(thInput)

        var saltInput = Data(capacity: Self.domainLabelLP.count + code.code12.count)
        saltInput.append(Self.domainLabelLP)
        saltInput.append(code.code12)
        let salt = WireCrypto.sha256(saltInput)

        let prk = WireCrypto.hkdfExtract(salt: salt, ikm: z)

        var infoKcI = Self.confirmILabel
        infoKcI.append(th)
        let kcI = WireCrypto.hkdfExpand32(prk: prk, info: infoKcI)

        var infoKcR = Self.confirmRLabel
        infoKcR.append(th)
        let kcR = WireCrypto.hkdfExpand32(prk: prk, info: infoKcR)

        var infoK = Self.pairingKeyLabel
        infoK.append(th)
        let k = WireCrypto.hkdfExpand32(prk: prk, info: infoK)

        let tagI = WireCrypto.hmacSHA256(key: kcI, data: th)

        var tagRInput = Data(capacity: th.count + tagI.count)
        tagRInput.append(th)
        tagRInput.append(tagI)
        let tagR = WireCrypto.hmacSHA256(key: kcR, data: tagRInput)

        var tagKRInput = Self.keyRLabel
        tagKRInput.append(th)
        let tagKR = WireCrypto.hmacSHA256(key: k, data: tagKRInput)

        var tagKIInput = Self.keyILabel
        tagKIInput.append(th)
        let tagKI = WireCrypto.hmacSHA256(key: k, data: tagKIInput)

        self.sharedSecretZ = z
        self.transcriptHash = th
        self.prk = prk
        self.kcI = kcI
        self.kcR = kcR
        self.pairingKey = k
        self.tagI = tagI
        self.tagR = tagR
        self.tagKR = tagKR
        self.tagKI = tagKI
    }

    public func verifyTagI(_ candidate: Data) -> Bool {
        WireCrypto.constantTimeEqual(candidate, tagI)
    }

    public func verifyResponderTags(tagR candidateR: Data, tagKR candidateKR: Data) -> Bool {
        let okR = WireCrypto.constantTimeEqual(candidateR, tagR)
        let okKR = WireCrypto.constantTimeEqual(candidateKR, tagKR)
        return okR && okKR
    }

    public func verifyTagKI(_ candidate: Data) -> Bool {
        WireCrypto.constantTimeEqual(candidate, tagKI)
    }
}
