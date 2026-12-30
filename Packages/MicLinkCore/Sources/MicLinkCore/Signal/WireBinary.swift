// SPDX-License-Identifier: MIT

import CryptoKit
import Foundation
import Security

// MARK: - Secure Randomness

public enum RandomError: Error, Equatable, Sendable {
    case systemRandomFailed(Int32)
}

public protocol RandomSource: Sendable {
    func bytes(count: Int) throws -> Data
}

public struct SystemRandomSource: RandomSource, Sendable {
    public init() {}

    public func bytes(count: Int) throws -> Data {
        guard count >= 0 else {
            throw RandomError.systemRandomFailed(errSecParam)
        }
        if count == 0 {
            return Data()
        }
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { rawBuffer -> OSStatus in
            guard let base = rawBuffer.baseAddress else {
                return errSecAllocate
            }
            return SecRandomCopyBytes(kSecRandomDefault, count, base)
        }
        guard status == errSecSuccess else {
            throw RandomError.systemRandomFailed(status)
        }
        return data
    }
}

// MARK: - RFC 9562 UUIDv4 Utilities

public enum WireUUID {
    /// Generates a fresh RFC 9562 UUIDv4 using the provided secure random source.
    public static func randomV4(using random: any RandomSource = SystemRandomSource()) throws -> UUID {
        var bytes = try [UInt8](random.bytes(count: Timing.sessionIDBytes))
        // Version 4 (0100xxxx)
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        // RFC 9562 variant (10xxxxxx)
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return uuid(fromUncheckedBytes: bytes)
    }

    /// Returns the 16-byte RFC 9562 network-order representation of a UUID.
    public static func networkBytes(_ uuid: UUID) -> Data {
        let u = uuid.uuid
        return Data([
            u.0, u.1, u.2, u.3,
            u.4, u.5, u.6, u.7,
            u.8, u.9, u.10, u.11,
            u.12, u.13, u.14, u.15,
        ])
    }

    /// Validates that 16 network-order bytes represent an RFC 9562 UUIDv4.
    public static func isValidV4(_ data: Data) -> Bool {
        guard data.count == Timing.sessionIDBytes else { return false }
        let start = data.startIndex
        let versionNibble = data[data.index(start, offsetBy: 6)] & 0xF0
        let variantBits = data[data.index(start, offsetBy: 8)] & 0xC0
        return versionNibble == 0x40 && variantBits == 0x80
    }

    /// Validates that a Foundation UUID is an RFC 9562 UUIDv4.
    public static func isValidV4(_ uuid: UUID) -> Bool {
        let u = uuid.uuid
        return (u.6 & 0xF0) == 0x40 && (u.8 & 0xC0) == 0x80
    }

    /// Decodes a 16-byte network-order UUID, returning nil if length != 16 or (when requireV4) not UUIDv4.
    public static func decode(_ data: Data, requireV4: Bool) -> UUID? {
        guard data.count == Timing.sessionIDBytes else { return nil }
        if requireV4, !isValidV4(data) {
            return nil
        }
        return uuid(fromUncheckedBytes: Array(data))
    }

    private static func uuid(fromUncheckedBytes b: [UInt8]) -> UUID {
        UUID(uuid: (
            b[0], b[1], b[2], b[3],
            b[4], b[5], b[6], b[7],
            b[8], b[9], b[10], b[11],
            b[12], b[13], b[14], b[15]
        ))
    }
}

extension DeviceID {
    /// Generates a persistent random 16-byte DeviceID using system secure randomness.
    public static func random(using random: any RandomSource = SystemRandomSource()) throws -> DeviceID {
        let raw = try random.bytes(count: Timing.deviceIDBytes)
        guard let id = DeviceID(bytes: Array(raw)) else {
            throw WireBinaryError.invalidDeviceID
        }
        return id
    }
}

// MARK: - Strict Binary Encoding / Decoding

public enum WireBinaryError: Error, Equatable, Sendable {
    case truncated
    case trailingBytes
    case lengthOutOfRange
    case invalidUTF8
    case invalidUUIDv4
    case invalidDeviceID
}

public struct ByteWriter: Sendable {
    public private(set) var data: Data

    public init(capacity: Int = 64) {
        self.data = Data()
        self.data.reserveCapacity(capacity)
    }

    public mutating func writeUInt8(_ value: UInt8) {
        data.append(value)
    }

    public mutating func writeUInt16BE(_ value: UInt16) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    public mutating func writeUInt32BE(_ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    public mutating func writeUInt64BE(_ value: UInt64) {
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8((value >> shift) & 0xFF))
        }
    }

    public mutating func writeBytes(_ bytes: Data) {
        data.append(bytes)
    }

    public mutating func writeBytes(_ bytes: [UInt8]) {
        data.append(contentsOf: bytes)
    }

    public mutating func writeASCII(_ literal: String) {
        data.append(contentsOf: literal.utf8)
    }

    /// Writes `LP(x) = u16(byte count) | x`.
    public mutating func writeLP(_ bytes: Data) throws {
        guard bytes.count <= Int(UInt16.max) else {
            throw WireBinaryError.lengthOutOfRange
        }
        writeUInt16BE(UInt16(bytes.count))
        data.append(bytes)
    }

    public mutating func writeLPASCII(_ literal: String) throws {
        try writeLP(Data(literal.utf8))
    }

    public mutating func writeDeviceID(_ id: DeviceID) {
        data.append(contentsOf: id.bytes)
    }

    public mutating func writeUUID(_ uuid: UUID, requireV4: Bool) throws {
        if requireV4, !WireUUID.isValidV4(uuid) {
            throw WireBinaryError.invalidUUIDv4
        }
        data.append(WireUUID.networkBytes(uuid))
    }
}

public struct ByteReader: Sendable {
    private let data: Data
    private var index: Data.Index

    public init(_ data: Data) {
        self.data = data
        self.index = data.startIndex
    }

    public var remainingCount: Int {
        data.distance(from: index, to: data.endIndex)
    }

    public var isAtEnd: Bool {
        index == data.endIndex
    }

    public mutating func readUInt8() throws -> UInt8 {
        guard remainingCount >= 1 else {
            throw WireBinaryError.truncated
        }
        let value = data[index]
        index = data.index(after: index)
        return value
    }

    public mutating func readUInt16BE() throws -> UInt16 {
        guard remainingCount >= 2 else {
            throw WireBinaryError.truncated
        }
        let b0 = UInt16(data[index])
        let next = data.index(after: index)
        let b1 = UInt16(data[next])
        index = data.index(after: next)
        return (b0 << 8) | b1
    }

    public mutating func readUInt32BE() throws -> UInt32 {
        guard remainingCount >= 4 else {
            throw WireBinaryError.truncated
        }
        var value: UInt32 = 0
        for _ in 0..<4 {
            value = (value << 8) | UInt32(data[index])
            index = data.index(after: index)
        }
        return value
    }

    public mutating func readUInt64BE() throws -> UInt64 {
        guard remainingCount >= 8 else {
            throw WireBinaryError.truncated
        }
        var value: UInt64 = 0
        for _ in 0..<8 {
            value = (value << 8) | UInt64(data[index])
            index = data.index(after: index)
        }
        return value
    }

    public mutating func readBytes(count: Int) throws -> Data {
        guard count >= 0, remainingCount >= count else {
            throw WireBinaryError.truncated
        }
        let end = data.index(index, offsetBy: count)
        let slice = Data(data[index..<end])
        index = end
        return slice
    }

    public mutating func readLP(minBytes: Int = 0, maxBytes: Int = Int(UInt16.max)) throws -> Data {
        let count = Int(try readUInt16BE())
        guard count >= minBytes, count <= maxBytes else {
            throw WireBinaryError.lengthOutOfRange
        }
        return try readBytes(count: count)
    }

    public mutating func readDeviceID() throws -> DeviceID {
        let raw = try readBytes(count: Timing.deviceIDBytes)
        guard let id = DeviceID(bytes: Array(raw)) else {
            throw WireBinaryError.invalidDeviceID
        }
        return id
    }

    public mutating func readUUID(requireV4: Bool) throws -> UUID {
        let raw = try readBytes(count: Timing.sessionIDBytes)
        guard let uuid = WireUUID.decode(raw, requireV4: requireV4) else {
            throw WireBinaryError.invalidUUIDv4
        }
        return uuid
    }

    public func requireEnd() throws {
        guard isAtEnd else {
            throw WireBinaryError.trailingBytes
        }
    }
}

// MARK: - Strict UTF-8 Validation (No Normalization)

public enum StrictUTF8 {
    /// Strictly validates RFC 3629 UTF-8 (Unicode Table 3-7) without performing any Unicode normalization.
    public static func decode(_ data: Data) -> String? {
        guard isValid(data) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Returns true iff `data` is strictly valid RFC 3629 UTF-8 (no overlongs, no surrogates, <= U+10FFFF).
    public static func isValid(_ data: Data) -> Bool {
        var i = data.startIndex
        let end = data.endIndex
        while i < end {
            let b0 = data[i]
            if b0 <= 0x7F {
                i = data.index(after: i)
            } else if b0 >= 0xC2 && b0 <= 0xDF {
                let i1 = data.index(after: i)
                guard i1 < end else { return false }
                let b1 = data[i1]
                guard (b1 & 0xC0) == 0x80 else { return false }
                i = data.index(after: i1)
            } else if b0 >= 0xE0 && b0 <= 0xEF {
                let i1 = data.index(after: i)
                guard i1 < end else { return false }
                let i2 = data.index(after: i1)
                guard i2 < end else { return false }
                let b1 = data[i1]
                let b2 = data[i2]
                guard (b2 & 0xC0) == 0x80 else { return false }
                if b0 == 0xE0 {
                    guard b1 >= 0xA0 && b1 <= 0xBF else { return false }
                } else if b0 == 0xED {
                    // Reject UTF-16 surrogates U+D800...U+DFFF (ED A0 80 ... ED BF BF).
                    guard b1 >= 0x80 && b1 <= 0x9F else { return false }
                } else {
                    guard (b1 & 0xC0) == 0x80 else { return false }
                }
                i = data.index(after: i2)
            } else if b0 >= 0xF0 && b0 <= 0xF4 {
                let i1 = data.index(after: i)
                guard i1 < end else { return false }
                let i2 = data.index(after: i1)
                guard i2 < end else { return false }
                let i3 = data.index(after: i2)
                guard i3 < end else { return false }
                let b1 = data[i1]
                let b2 = data[i2]
                let b3 = data[i3]
                guard (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else { return false }
                if b0 == 0xF0 {
                    guard b1 >= 0x90 && b1 <= 0xBF else { return false }
                } else if b0 == 0xF4 {
                    guard b1 >= 0x80 && b1 <= 0x8F else { return false }
                } else {
                    guard (b1 & 0xC0) == 0x80 else { return false }
                }
                i = data.index(after: i3)
            } else {
                return false
            }
        }
        return true
    }

    /// Validates a device name (1...64 UTF-8 bytes) without normalizing it.
    public static func validateDeviceName(_ name: String) -> Data? {
        let raw = Data(name.utf8)
        guard raw.count >= Timing.minNameBytes, raw.count <= Timing.maxNameBytes else {
            return nil
        }
        guard isValid(raw) else {
            return nil
        }
        return raw
    }

    /// Validates exact SDP bytes (1...65485 UTF-8 bytes) without normalizing line endings or Unicode.
    public static func isValidSDP(_ data: Data) -> Bool {
        guard data.count >= Timing.minSDPBytes, data.count <= Timing.maxSDPBytes else {
            return false
        }
        return isValid(data)
    }
}

// MARK: - CryptoKit Primitives

public enum WireCryptoError: Error, Equatable, Sendable {
    case invalidKeyLength
    case invalidPublicKey
    case allZeroSharedSecret
    case keyAgreementFailed
}

public enum WireCrypto {
    public static func sha256(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    public static func hmacSHA256(key: Data, data: Data) -> Data {
        let symKey = SymmetricKey(data: key)
        return Data(HMAC<SHA256>.authenticationCode(for: data, using: symKey))
    }

    /// Verifies a full 32-byte HMAC-SHA256 tag in constant time.
    public static func verifyHMACSHA256(tag: Data, key: Data, data: Data) -> Bool {
        guard tag.count == Timing.tagBytes else { return false }
        let symKey = SymmetricKey(data: key)
        return HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: data, using: symKey)
    }

    /// HKDF-SHA256 Extract(salt, ikm) = HMAC-SHA256(salt, ikm).
    public static func hkdfExtract(salt: Data, ikm: Data) -> Data {
        let prk = HKDF<SHA256>.extract(inputKeyMaterial: SymmetricKey(data: ikm), salt: salt)
        return prk.withUnsafeBytes { Data($0) }
    }

    /// HKDF-SHA256 Expand(prk, info, 32) = HMAC-SHA256(prk, info | 0x01).
    public static func hkdfExpand32(prk: Data, info: Data) -> Data {
        let derived = HKDF<SHA256>.expand(
            pseudoRandomKey: prk,
            info: info,
            outputByteCount: 32
        )
        return derived.withUnsafeBytes { Data($0) }
    }

    /// Constant-time equality over equal-length byte buffers.
    public static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        var i = lhs.startIndex
        var j = rhs.startIndex
        while i < lhs.endIndex {
            diff |= lhs[i] ^ rhs[j]
            i = lhs.index(after: i)
            j = rhs.index(after: j)
        }
        return diff == 0
    }

    /// Constant-time check for an all-zero buffer.
    public static func isAllZero(_ data: Data) -> Bool {
        var acc: UInt8 = 0
        for byte in data {
            acc |= byte
        }
        return acc == 0
    }

    /// Computes raw 32-byte X25519 public key from a 32-byte raw private key (RFC 7748 little-endian).
    public static func x25519PublicKey(rawPrivateKey: Data) throws -> Data {
        guard rawPrivateKey.count == Timing.ephemeralKeyBytes else {
            throw WireCryptoError.invalidKeyLength
        }
        do {
            let privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: rawPrivateKey)
            return privateKey.publicKey.rawRepresentation
        } catch {
            throw WireCryptoError.invalidKeyLength
        }
    }

    /// Computes raw 32-byte X25519 shared secret and rejects all-zero results (low-order points).
    public static func x25519SharedSecret(rawPrivateKey: Data, peerPublicKey: Data) throws -> Data {
        guard rawPrivateKey.count == Timing.ephemeralKeyBytes else {
            throw WireCryptoError.invalidKeyLength
        }
        guard peerPublicKey.count == Timing.ephemeralKeyBytes else {
            throw WireCryptoError.invalidPublicKey
        }
        let privateKey: Curve25519.KeyAgreement.PrivateKey
        do {
            privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: rawPrivateKey)
        } catch {
            throw WireCryptoError.invalidKeyLength
        }
        let publicKey: Curve25519.KeyAgreement.PublicKey
        do {
            publicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublicKey)
        } catch {
            throw WireCryptoError.invalidPublicKey
        }
        let shared: SharedSecret
        do {
            shared = try privateKey.sharedSecretFromKeyAgreement(with: publicKey)
        } catch {
            throw WireCryptoError.allZeroSharedSecret
        }
        let raw = shared.withUnsafeBytes { Data($0) }
        guard raw.count == Timing.ephemeralKeyBytes, !isAllZero(raw) else {
            throw WireCryptoError.allZeroSharedSecret
        }
        return raw
    }

    /// Convenience LP(x) helper returning `u16(len) | x`.
    public static func lp(_ data: Data) -> Data {
        precondition(data.count <= Int(UInt16.max))
        var writer = ByteWriter(capacity: 2 + data.count)
        writer.writeUInt16BE(UInt16(data.count))
        writer.writeBytes(data)
        return writer.data
    }
}
