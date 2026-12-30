// SPDX-License-Identifier: MIT

import Foundation

public struct DeviceID: Hashable, Codable, Sendable {
    public let bytes: [UInt8]
    public init?(bytes: [UInt8]) {
        guard bytes.count == 16 else { return nil }
        self.bytes = bytes
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        guard let id = DeviceID(bytes: try c.decode([UInt8].self)) else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Expected 16 bytes")
        }
        self = id
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(bytes)
    }
}

public struct PeerRecord: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: DeviceID
    public let revision: UUID
    public let name: String
    public let key: Data
    public let endpoint: String?
    public var description: String { "PeerRecord(redacted)" }
    public var debugDescription: String { description }
    public init?(id: DeviceID, revision: UUID, name: String, key: Data, endpoint: String?) {
        guard key.count == 32 else { return nil }
        self.id = id
        self.revision = revision
        self.name = name
        self.key = key
        self.endpoint = endpoint
    }
}

/// Authoritative outcome of a conditional `PairingStore.remove(revision:clearPending:)` operation.
public enum PairingRemovalResult: Equatable, Sendable {
    /// The targeted revision matched and was removed atomically.
    /// `activeRevision` is the authoritative active revision remaining in the store afterwards (`nil` if none).
    case removed(activeRevision: UUID?)
    /// The targeted revision was absent (already missing or replaced); the store was not modified.
    /// `activeRevision` is the authoritative active revision currently in the store (`nil` if none).
    case notFound(activeRevision: UUID?)

    /// The authoritative active revision in the store after the call completes.
    public var activeRevision: UUID? {
        switch self {
        case let .removed(activeRevision), let .notFound(activeRevision):
            activeRevision
        }
    }

    /// `true` iff the targeted revision was present and removed by this operation.
    public var didRemove: Bool {
        if case .removed = self { return true }
        return false
    }
}

public protocol PairingStore: AnyObject {
    func load() throws -> (active: [PeerRecord], pending: PeerRecord?, expiry: Date?)
    func stage(_ record: PeerRecord, expires: Date) throws
    func promote(pendingRevision: UUID, now: Date) throws -> PeerRecord
    func replaceLocal(_ record: PeerRecord) throws
    func remove(revision: UUID, clearPending: Bool) throws -> PairingRemovalResult
}
