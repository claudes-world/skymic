// SPDX-License-Identifier: MIT

import Foundation

// MARK: - Pairing Store Errors

public enum PairingStoreError: Error, Equatable, Sendable {
    case pendingRevisionMismatch
    case pendingExpired
    case corruptedData
    case invalidRecord
    case storageFailure(String)
}

// MARK: - Internal Binary Snapshot Format (Zero Codable on Keys)

struct PairingStoreSnapshot: Sendable {
    var active: [PeerRecord]
    var pending: PeerRecord?
    var expiry: Date?

    static let empty = PairingStoreSnapshot(active: [], pending: nil, expiry: nil)
}

enum PairingStoreCodec {
    private static let formatVersion: UInt8 = 0x01
    private static let maxEndpointBytes = 256

    static func validateRecord(_ record: PeerRecord) throws {
        guard record.key.count == Timing.pairingKeyBytes,
              StrictUTF8.validateDeviceName(record.name) != nil else {
            throw PairingStoreError.invalidRecord
        }
        if let endpoint = record.endpoint {
            let bytes = Data(endpoint.utf8)
            guard !bytes.isEmpty, bytes.count <= maxEndpointBytes, StrictUTF8.isValid(bytes) else {
                throw PairingStoreError.invalidRecord
            }
        }
    }

    static func encode(_ snapshot: PairingStoreSnapshot) throws -> Data {
        var writer = ByteWriter(capacity: 256)
        writer.writeUInt8(formatVersion)
        guard snapshot.active.count <= Int(UInt16.max) else {
            throw PairingStoreError.invalidRecord
        }
        writer.writeUInt16BE(UInt16(snapshot.active.count))
        for record in snapshot.active {
            try writeRecord(record, to: &writer)
        }
        if let pending = snapshot.pending, let expiry = snapshot.expiry {
            guard expiry.timeIntervalSince1970.isFinite else {
                throw PairingStoreError.invalidRecord
            }
            writer.writeUInt8(1)
            try writeRecord(pending, to: &writer)
            writer.writeUInt64BE(expiry.timeIntervalSince1970.bitPattern)
        } else {
            writer.writeUInt8(0)
        }
        return writer.data
    }

    static func decode(_ data: Data) throws -> PairingStoreSnapshot {
        var reader = ByteReader(data)
        do {
            let version = try reader.readUInt8()
            guard version == formatVersion else {
                throw PairingStoreError.corruptedData
            }
            let activeCount = Int(try reader.readUInt16BE())
            var active: [PeerRecord] = []
            active.reserveCapacity(activeCount)
            for _ in 0..<activeCount {
                active.append(try readRecord(from: &reader))
            }
            let hasPending = try reader.readUInt8()
            let pending: PeerRecord?
            let expiry: Date?
            switch hasPending {
            case 0:
                pending = nil
                expiry = nil
            case 1:
                pending = try readRecord(from: &reader)
                let bits = try reader.readUInt64BE()
                let interval = Double(bitPattern: bits)
                guard interval.isFinite else {
                    throw PairingStoreError.corruptedData
                }
                expiry = Date(timeIntervalSince1970: interval)
            default:
                throw PairingStoreError.corruptedData
            }
            try reader.requireEnd()
            return PairingStoreSnapshot(active: active, pending: pending, expiry: expiry)
        } catch let error as PairingStoreError {
            throw error
        } catch {
            throw PairingStoreError.corruptedData
        }
    }

    private static func writeRecord(_ record: PeerRecord, to writer: inout ByteWriter) throws {
        try validateRecord(record)
        writer.writeDeviceID(record.id)
        try writer.writeUUID(record.revision, requireV4: false)
        try writer.writeLP(Data(record.name.utf8))
        writer.writeBytes(record.key)
        if let endpoint = record.endpoint {
            writer.writeUInt8(1)
            try writer.writeLP(Data(endpoint.utf8))
        } else {
            writer.writeUInt8(0)
        }
    }

    private static func readRecord(from reader: inout ByteReader) throws -> PeerRecord {
        let id = try reader.readDeviceID()
        let revision = try reader.readUUID(requireV4: false)
        let nameBytes = try reader.readLP(minBytes: Timing.minNameBytes, maxBytes: Timing.maxNameBytes)
        guard let name = StrictUTF8.decode(nameBytes) else {
            throw PairingStoreError.corruptedData
        }
        let key = try reader.readBytes(count: Timing.pairingKeyBytes)
        let hasEndpoint = try reader.readUInt8()
        let endpoint: String?
        switch hasEndpoint {
        case 0:
            endpoint = nil
        case 1:
            let epBytes = try reader.readLP(minBytes: 1, maxBytes: maxEndpointBytes)
            guard let ep = StrictUTF8.decode(epBytes) else {
                throw PairingStoreError.corruptedData
            }
            endpoint = ep
        default:
            throw PairingStoreError.corruptedData
        }
        guard let record = PeerRecord(id: id, revision: revision, name: name, key: key, endpoint: endpoint) else {
            throw PairingStoreError.corruptedData
        }
        return record
    }
}

// MARK: - In-Memory PairingStore (for Tests)

public final class InMemoryPairingStore: PairingStore, @unchecked Sendable {
    private let lock = NSLock()
    private let clock: @Sendable () -> Date
    private var snapshot: PairingStoreSnapshot

    private var persistentWriteError: PairingStoreError?
    private var oneShotWriteError: PairingStoreError?
    private var persistentLoadError: PairingStoreError?

    public init(
        active: [PeerRecord] = [],
        pending: PeerRecord? = nil,
        expiry: Date? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.snapshot = PairingStoreSnapshot(active: active, pending: pending, expiry: expiry)
        self.clock = now
    }

    public func setWriteFailure(_ error: PairingStoreError?) {
        lock.lock()
        defer { lock.unlock() }
        persistentWriteError = error
    }

    public func failNextWrite(_ error: PairingStoreError) {
        lock.lock()
        defer { lock.unlock() }
        oneShotWriteError = error
    }

    public func setLoadFailure(_ error: PairingStoreError?) {
        lock.lock()
        defer { lock.unlock() }
        persistentLoadError = error
    }

    public func load() throws -> (active: [PeerRecord], pending: PeerRecord?, expiry: Date?) {
        lock.lock()
        defer { lock.unlock() }
        if let err = persistentLoadError {
            throw err
        }
        let now = clock()
        if let pending = snapshot.pending {
            if let expiry = snapshot.expiry, now < expiry {
                return (snapshot.active, pending, expiry)
            }
            // Persist removal of expired pending alone without touching active;
            // propagate cleanup failures without mutating snapshot.
            try checkWriteFailureLocked()
            snapshot.pending = nil
            snapshot.expiry = nil
        }
        return (snapshot.active, nil, nil)
    }

    public func stage(_ record: PeerRecord, expires: Date) throws {
        try PairingStoreCodec.validateRecord(record)
        lock.lock()
        defer { lock.unlock() }
        try checkWriteFailureLocked()
        // Atomically replace only pending; active remains intact.
        snapshot.pending = record
        snapshot.expiry = expires
    }

    public func promote(pendingRevision: UUID, now: Date) throws -> PeerRecord {
        lock.lock()
        defer { lock.unlock() }
        guard let pending = snapshot.pending, pending.revision == pendingRevision else {
            throw PairingStoreError.pendingRevisionMismatch
        }
        guard let expiry = snapshot.expiry, now < expiry else {
            // Persist removal of expired pending alone without touching active.
            try checkWriteFailureLocked()
            snapshot.pending = nil
            snapshot.expiry = nil
            throw PairingStoreError.pendingExpired
        }
        try checkWriteFailureLocked()
        // Atomically replace active (one paired device in v1, list format) and clear pending.
        snapshot.active = [pending]
        snapshot.pending = nil
        snapshot.expiry = nil
        return pending
    }

    public func replaceLocal(_ record: PeerRecord) throws {
        try PairingStoreCodec.validateRecord(record)
        lock.lock()
        defer { lock.unlock() }
        try checkWriteFailureLocked()
        snapshot.active = [record]
        snapshot.pending = nil
        snapshot.expiry = nil
    }

    public func remove(revision: UUID, clearPending: Bool) throws -> PairingRemovalResult {
        lock.lock()
        defer { lock.unlock() }
        if let err = persistentLoadError {
            throw err
        }
        let now = clock()
        var next = snapshot
        let pendingExpired: Bool
        if next.pending != nil {
            if let expiry = next.expiry, now < expiry {
                pendingExpired = false
            } else {
                pendingExpired = true
                next.pending = nil
                next.expiry = nil
            }
        } else {
            pendingExpired = false
        }

        let matchedActive = next.active.contains(where: { $0.revision == revision })
        let matchedPending = next.pending?.revision == revision
        guard matchedActive || matchedPending else {
            // Conditional removal: stale or expired revision does not match;
            // still persist removal of expired pending if present.
            if pendingExpired {
                try checkWriteFailureLocked()
                snapshot = next
            }
            return .notFound(activeRevision: next.active.first?.revision)
        }
        try checkWriteFailureLocked()
        if matchedActive {
            next.active.removeAll(where: { $0.revision == revision })
            if clearPending {
                next.pending = nil
                next.expiry = nil
            }
        } else if matchedPending {
            next.pending = nil
            next.expiry = nil
        }
        snapshot = next
        return .removed(activeRevision: next.active.first?.revision)
    }

    /// Explicitly purges expired pending record alone, preserving active.
    @discardableResult
    public func purgeExpiredPending(now: Date) throws -> UUID? {
        lock.lock()
        defer { lock.unlock() }
        guard let pending = snapshot.pending else { return nil }
        if let expiry = snapshot.expiry, now < expiry {
            return nil
        }
        try checkWriteFailureLocked()
        let expiredRevision = pending.revision
        snapshot.pending = nil
        snapshot.expiry = nil
        return expiredRevision
    }

    private func checkWriteFailureLocked() throws {
        if let err = oneShotWriteError {
            oneShotWriteError = nil
            throw err
        }
        if let err = persistentWriteError {
            throw err
        }
    }
}
