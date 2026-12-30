// SPDX-License-Identifier: MIT

import Foundation
import Security

// MARK: - Keychain Storage Backend

/// Low-level atomic single-item storage backend used by `KeychainPairingStore`.
public protocol KeychainStorageBackend: Sendable {
    func readData() throws -> Data?
    func writeData(_ data: Data) throws
    func deleteData() throws
}

public struct SystemKeychainBackend: KeychainStorageBackend, Sendable {
    public let service: String
    public let account: String
    public let accessGroup: String?

    public init(
        service: String = "do.claude.skymic.pairing",
        account: String = "credentials-v1",
        accessGroup: String? = nil
    ) {
        self.service = service
        self.account = account
        self.accessGroup = accessGroup
    }

    public func readData() throws -> Data? {
        var query = baseQuery()
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw PairingStoreError.storageFailure("Keychain read failed (\(status))")
        }
        guard let data = result as? Data else {
            throw PairingStoreError.corruptedData
        }
        return data
    }

    public func writeData(_ data: Data) throws {
        let query = baseQuery()
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw PairingStoreError.storageFailure("Keychain update failed (\(updateStatus))")
        }

        var addQuery = baseQuery()
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw PairingStoreError.storageFailure("Keychain add failed (\(addStatus))")
        }
    }

    public func deleteData() throws {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            return
        }
        throw PairingStoreError.storageFailure("Keychain delete failed (\(status))")
    }

    private func baseQuery() -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }
}

// MARK: - Keychain PairingStore

/// Atomic single-item Keychain implementation of `PairingStore`.
/// Stores the active peer list and separate pending record + expiry in one Keychain item so
/// stage, promote, replaceLocal and conditional remove execute as single atomic updates and
/// leave prior credentials intact on write failure.
public final class KeychainPairingStore: PairingStore, @unchecked Sendable {
    private let lock = NSLock()
    private let backend: any KeychainStorageBackend
    private let clock: @Sendable () -> Date

    public init(
        service: String = "do.claude.skymic.pairing",
        account: String = "credentials-v1",
        accessGroup: String? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.backend = SystemKeychainBackend(service: service, account: account, accessGroup: accessGroup)
        self.clock = now
    }

    public init(
        backend: any KeychainStorageBackend,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.backend = backend
        self.clock = now
    }

    public func load() throws -> (active: [PeerRecord], pending: PeerRecord?, expiry: Date?) {
        lock.lock()
        defer { lock.unlock() }
        var snapshot = try readSnapshotLocked()
        let now = clock()
        if let pending = snapshot.pending {
            if let expiry = snapshot.expiry, now < expiry {
                return (snapshot.active, pending, expiry)
            }
            // Persist removal of expired pending alone without touching active;
            // propagate cleanup failures so callers deny admission.
            snapshot.pending = nil
            snapshot.expiry = nil
            try persistSnapshotLocked(snapshot)
        }
        return (snapshot.active, nil, nil)
    }

    public func stage(_ record: PeerRecord, expires: Date) throws {
        try PairingStoreCodec.validateRecord(record)
        lock.lock()
        defer { lock.unlock() }
        var snapshot = try readSnapshotLocked()
        snapshot.pending = record
        snapshot.expiry = expires
        try persistSnapshotLocked(snapshot)
    }

    public func promote(pendingRevision: UUID, now: Date) throws -> PeerRecord {
        lock.lock()
        defer { lock.unlock() }
        var snapshot = try readSnapshotLocked()
        guard let pending = snapshot.pending, pending.revision == pendingRevision else {
            throw PairingStoreError.pendingRevisionMismatch
        }
        guard let expiry = snapshot.expiry, now < expiry else {
            snapshot.pending = nil
            snapshot.expiry = nil
            try persistSnapshotLocked(snapshot)
            throw PairingStoreError.pendingExpired
        }
        snapshot.active = [pending]
        snapshot.pending = nil
        snapshot.expiry = nil
        try persistSnapshotLocked(snapshot)
        return pending
    }

    public func replaceLocal(_ record: PeerRecord) throws {
        try PairingStoreCodec.validateRecord(record)
        lock.lock()
        defer { lock.unlock() }
        let next = PairingStoreSnapshot(active: [record], pending: nil, expiry: nil)
        try persistSnapshotLocked(next)
    }

    public func remove(revision: UUID, clearPending: Bool) throws -> PairingRemovalResult {
        lock.lock()
        defer { lock.unlock() }
        var snapshot = try readSnapshotLocked()
        let now = clock()
        let pendingExpired: Bool
        if snapshot.pending != nil {
            if let expiry = snapshot.expiry, now < expiry {
                pendingExpired = false
            } else {
                pendingExpired = true
                snapshot.pending = nil
                snapshot.expiry = nil
            }
        } else {
            pendingExpired = false
        }

        let matchedActive = snapshot.active.contains(where: { $0.revision == revision })
        let matchedPending = snapshot.pending?.revision == revision
        guard matchedActive || matchedPending else {
            if pendingExpired {
                try persistSnapshotLocked(snapshot)
            }
            return .notFound(activeRevision: snapshot.active.first?.revision)
        }
        if matchedActive {
            snapshot.active.removeAll(where: { $0.revision == revision })
            if clearPending {
                snapshot.pending = nil
                snapshot.expiry = nil
            }
        } else if matchedPending {
            snapshot.pending = nil
            snapshot.expiry = nil
        }
        try persistSnapshotLocked(snapshot)
        return .removed(activeRevision: snapshot.active.first?.revision)
    }

    @discardableResult
    public func purgeExpiredPending(now: Date) throws -> UUID? {
        lock.lock()
        defer { lock.unlock() }
        var snapshot = try readSnapshotLocked()
        guard let pending = snapshot.pending else { return nil }
        if let expiry = snapshot.expiry, now < expiry {
            return nil
        }
        let expiredRevision = pending.revision
        snapshot.pending = nil
        snapshot.expiry = nil
        try persistSnapshotLocked(snapshot)
        return expiredRevision
    }

    private func readSnapshotLocked() throws -> PairingStoreSnapshot {
        guard let raw = try backend.readData() else {
            return .empty
        }
        return try PairingStoreCodec.decode(raw)
    }

    private func persistSnapshotLocked(_ snapshot: PairingStoreSnapshot) throws {
        if snapshot.active.isEmpty && snapshot.pending == nil {
            try backend.deleteData()
            return
        }
        let encoded = try PairingStoreCodec.encode(snapshot)
        try backend.writeData(encoded)
    }
}
