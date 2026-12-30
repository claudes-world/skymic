// SPDX-License-Identifier: MIT

import Foundation
import XCTest
@testable import MicLinkCore

final class PairingStoreTests: XCTestCase {
    private func makeRecord(
        idByte: UInt8 = 0x10,
        keyByte: UInt8 = 0xAA,
        name: String = "iPad",
        endpoint: String? = nil,
        revision: UUID = UUID()
    ) throws -> PeerRecord {
        let id = try XCTUnwrap(DeviceID(bytes: Array(repeating: idByte, count: 16)))
        return try XCTUnwrap(
            PeerRecord(
                id: id,
                revision: revision,
                name: name,
                key: Data(repeating: keyByte, count: 32),
                endpoint: endpoint
            )
        )
    }

    func testInMemoryStoreLifecycleExpiryFailedWritesAndConditionalRemove() throws {
        let clock = ManualWallClock()
        let store = InMemoryPairingStore(now: clock.provider())
        try runSharedStoreSuite(
            store: store,
            clock: clock,
            injectWriteFailure: { store.setWriteFailure($0) },
            purgeExpired: { try store.purgeExpiredPending(now: $0) }
        )
    }

    /// Tests KeychainPairingStore end-to-end using MockKeychainBackend (no OS keychain access / no ssh dialog).
    func testKeychainStoreLifecycleAtomicityExpiryAndCorruptionWithMockBackend() throws {
        let clock = ManualWallClock()
        let backend = MockKeychainBackend()
        let store = KeychainPairingStore(backend: backend, now: clock.provider())

        try runSharedStoreSuite(
            store: store,
            clock: clock,
            injectWriteFailure: { err in
                backend.setWriteError(err)
                backend.setDeleteError(err)
            },
            purgeExpired: { try store.purgeExpiredPending(now: $0) }
        )

        // When all records are removed, Keychain item is deleted cleanly.
        XCTAssertNil(backend.currentRawData())

        // Verify persisted blob round-trip across a fresh KeychainPairingStore instance
        // (simulating app relaunch with persisted expiry checked on load).
        let recA = try makeRecord(idByte: 0x01, keyByte: 0x11, name: "ActiveMac", endpoint: "100.64.0.1:47611")
        let recP = try makeRecord(idByte: 0x02, keyByte: 0x22, name: "PendingPad", endpoint: nil)
        try store.replaceLocal(recA)
        let expiry = clock.now.addingTimeInterval(600)
        try store.stage(recP, expires: expiry)

        let reloadedStore = KeychainPairingStore(backend: backend, now: clock.provider())
        let loadedBefore = try reloadedStore.load()
        XCTAssertEqual(loadedBefore.active.map(\.revision), [recA.revision])
        XCTAssertEqual(loadedBefore.active.first?.endpoint, "100.64.0.1:47611")
        XCTAssertEqual(loadedBefore.pending?.revision, recP.revision)
        XCTAssertEqual(loadedBefore.expiry, expiry)

        // Advance past persisted 10-minute expiry: load persists removal of pending without touching active!
        clock.advance(seconds: 600)
        let loadedAfter = try reloadedStore.load()
        XCTAssertEqual(loadedAfter.active.map(\.revision), [recA.revision])
        XCTAssertNil(loadedAfter.pending)
        XCTAssertNil(loadedAfter.expiry)

        // Rolling the wall clock back before the original expiry (even across relaunch)
        // must NEVER resurrect the expired pending credential.
        clock.set(expiry.addingTimeInterval(-300))
        let relaunchedAfterRollback = KeychainPairingStore(backend: backend, now: clock.provider())
        let loadedAfterRollback = try relaunchedAfterRollback.load()
        XCTAssertEqual(loadedAfterRollback.active.map(\.revision), [recA.revision])
        XCTAssertNil(loadedAfterRollback.pending)
        XCTAssertNil(loadedAfterRollback.expiry)

        // When no active credential exists, expired pending cleanup deletes the Keychain item,
        // and cleanup delete failure propagates out of load().
        let recOnlyPending = try makeRecord(idByte: 0x03, keyByte: 0x33, name: "OnlyPending")
        XCTAssertEqual(
            try relaunchedAfterRollback.remove(revision: recA.revision, clearPending: true),
            .removed(activeRevision: nil)
        )
        let pendingOnlyExpiry = clock.now.addingTimeInterval(600)
        try relaunchedAfterRollback.stage(recOnlyPending, expires: pendingOnlyExpiry)
        clock.advance(seconds: 600)
        backend.setDeleteError(.storageFailure("delete failed"))
        XCTAssertThrowsError(try relaunchedAfterRollback.load()) { err in
            XCTAssertEqual(err as? PairingStoreError, .storageFailure("delete failed"))
        }
        backend.setDeleteError(nil)
        let emptyAfterCleanup = try relaunchedAfterRollback.load()
        XCTAssertTrue(emptyAfterCleanup.active.isEmpty)
        XCTAssertNil(emptyAfterCleanup.pending)
        XCTAssertNil(backend.currentRawData())
        clock.set(pendingOnlyExpiry.addingTimeInterval(-300))
        XCTAssertNil(try KeychainPairingStore(backend: backend, now: clock.provider()).load().pending)

        // Corrupted Keychain payloads must throw corruptedData.
        for bad in [Data(), Data([0x02, 0x00, 0x00, 0x00]), Data([0x01, 0xFF]), Data([0x01, 0x00, 0x00, 0x02])] {
            backend.setStoredRawData(bad)
            XCTAssertThrowsError(try reloadedStore.load()) { err in
                XCTAssertEqual(err as? PairingStoreError, .corruptedData)
            }
        }
    }

    func testExpiredPendingCleanupFailureDeniesSessionAdmission() throws {
        let clock = ManualWallClock()
        let idI = try XCTUnwrap(DeviceID(bytes: Array(repeating: 0x41, count: 16)))
        let idR = try XCTUnwrap(DeviceID(bytes: Array(repeating: 0x42, count: 16)))
        let activeRec = try makeRecord(idByte: 0x41, keyByte: 0xA1, name: "ActivePad")
        let pendingRec = try makeRecord(idByte: 0x41, keyByte: 0xA2, name: "PendingPad")

        let backend = MockKeychainBackend()
        let store = KeychainPairingStore(backend: backend, now: clock.provider())
        try store.replaceLocal(activeRec)
        let pendingExpiry = clock.now.addingTimeInterval(600)
        try store.stage(pendingRec, expires: pendingExpiry)

        // Advance past pending expiry and inject cleanup write failure.
        clock.advance(seconds: 600)
        backend.setWriteError(.storageFailure("keychain locked during cleanup"))

        var sr = SessionResponder(localID: idR, store: store)
        _ = sr.begin(nowMs: 1_000)
        let helloBytes = try HelloMessage(idI: idI, clientNonce: Data(repeating: 0x01, count: 16)).encodeFrame()
        // Cleanup failure must propagate and deny admission instead of hiding the expired record.
        XCTAssertEqual(
            sr.receiveHello(rawFrame: helloBytes, nowMs: 1_010, wallNow: clock.now),
            .close(.internalError)
        )

        // Once storage recovers, load() persists removal and rolling the clock back cannot resurrect pendingRec.
        backend.setWriteError(nil)
        let cleaned = try store.load()
        XCTAssertEqual(cleaned.active.map(\.revision), [activeRec.revision])
        XCTAssertNil(cleaned.pending)
        clock.set(pendingExpiry.addingTimeInterval(-300))
        XCTAssertNil(try KeychainPairingStore(backend: backend, now: clock.provider()).load().pending)
    }

    private func runSharedStoreSuite(
        store: any PairingStore,
        clock: ManualWallClock,
        injectWriteFailure: (PairingStoreError?) -> Void,
        purgeExpired: (Date) throws -> UUID?
    ) throws {
        // Initially empty
        let initial = try store.load()
        XCTAssertTrue(initial.active.isEmpty)
        XCTAssertNil(initial.pending)
        XCTAssertNil(initial.expiry)

        // Stage pending #1 and promote it to active
        let rec1 = try makeRecord(idByte: 0x11, keyByte: 0xA1, name: "iPad 1")
        let exp1 = clock.now.addingTimeInterval(600)
        try store.stage(rec1, expires: exp1)

        var snap = try store.load()
        XCTAssertTrue(snap.active.isEmpty)
        XCTAssertEqual(snap.pending?.revision, rec1.revision)

        // Wrong pending revision rejected
        XCTAssertThrowsError(try store.promote(pendingRevision: UUID(), now: clock.now)) { err in
            XCTAssertEqual(err as? PairingStoreError, .pendingRevisionMismatch)
        }

        let promoted1 = try store.promote(pendingRevision: rec1.revision, now: clock.now)
        XCTAssertEqual(promoted1.revision, rec1.revision)
        snap = try store.load()
        XCTAssertEqual(snap.active.map(\.revision), [rec1.revision])
        XCTAssertNil(snap.pending)

        // Stage pending #2 while active #1 stays intact
        let rec2 = try makeRecord(idByte: 0x11, keyByte: 0xA2, name: "iPad 1 Re-paired")
        let exp2 = clock.now.addingTimeInterval(600)

        // Failed stage write leaves active #1 and pending nil intact
        injectWriteFailure(.storageFailure("disk full"))
        XCTAssertThrowsError(try store.stage(rec2, expires: exp2))
        injectWriteFailure(nil)
        snap = try store.load()
        XCTAssertEqual(snap.active.map(\.revision), [rec1.revision])
        XCTAssertNil(snap.pending)

        // Succeed staging rec2
        try store.stage(rec2, expires: exp2)
        snap = try store.load()
        XCTAssertEqual(snap.active.map(\.revision), [rec1.revision])
        XCTAssertEqual(snap.pending?.revision, rec2.revision)

        // Failed promote write leaves BOTH active #1 and pending #2 intact!
        injectWriteFailure(.storageFailure("keychain locked"))
        XCTAssertThrowsError(try store.promote(pendingRevision: rec2.revision, now: clock.now))
        injectWriteFailure(nil)
        snap = try store.load()
        XCTAssertEqual(snap.active.map(\.revision), [rec1.revision])
        XCTAssertEqual(snap.pending?.revision, rec2.revision)

        // Pending expires at exact 10 min (600 s) without touching active #1.
        // Cleanup write failure on load() must propagate instead of hiding the expired record.
        clock.advance(seconds: 599.999)
        XCTAssertNotNil(try store.load().pending)
        clock.advance(seconds: 0.001)
        injectWriteFailure(.storageFailure("cleanup failed"))
        XCTAssertThrowsError(try store.load()) { err in
            XCTAssertEqual(err as? PairingStoreError, .storageFailure("cleanup failed"))
        }
        injectWriteFailure(nil)

        // Successful load() persists removal of expired pending while preserving active #1.
        snap = try store.load()
        XCTAssertEqual(snap.active.map(\.revision), [rec1.revision])
        XCTAssertNil(snap.pending)
        XCTAssertNil(snap.expiry)

        // Rolling the wall clock back before exp2 must NEVER make rec2 eligible again!
        clock.set(exp2.addingTimeInterval(-300))
        snap = try store.load()
        XCTAssertEqual(snap.active.map(\.revision), [rec1.revision])
        XCTAssertNil(snap.pending)
        XCTAssertThrowsError(try store.promote(pendingRevision: rec2.revision, now: clock.now)) { err in
            XCTAssertEqual(err as? PairingStoreError, .pendingRevisionMismatch)
        }
        clock.set(exp2)

        // Calling promote() directly after expiry (without a prior load()) throws .pendingExpired,
        // removes expired pending, preserves active #1, and resists clock rollback.
        let rec2b = try makeRecord(idByte: 0x11, keyByte: 0xA5, name: "iPad 1 ExpPromote")
        let exp2b = clock.now.addingTimeInterval(600)
        try store.stage(rec2b, expires: exp2b)
        clock.advance(seconds: 600)
        XCTAssertThrowsError(try store.promote(pendingRevision: rec2b.revision, now: clock.now)) { err in
            XCTAssertEqual(err as? PairingStoreError, .pendingExpired)
        }
        clock.set(exp2b.addingTimeInterval(-300))
        snap = try store.load()
        XCTAssertEqual(snap.active.map(\.revision), [rec1.revision])
        XCTAssertNil(snap.pending)
        clock.set(exp2b)

        // Explicit purgeExpiredPending when called before load() purges expired pending alone.
        let rec2c = try makeRecord(idByte: 0x11, keyByte: 0xA6, name: "iPad 1 ExplicitPurge")
        try store.stage(rec2c, expires: clock.now.addingTimeInterval(600))
        clock.advance(seconds: 600)
        XCTAssertEqual(try purgeExpired(clock.now), rec2c.revision)
        XCTAssertEqual(try store.load().active.map(\.revision), [rec1.revision])
        XCTAssertNil(try store.load().pending)

        // Stage rec3 and promote to replace rec1 (same-ID replacement)
        let rec3 = try makeRecord(idByte: 0x11, keyByte: 0xA3, name: "iPad 1 Rev3")
        try store.stage(rec3, expires: clock.now.addingTimeInterval(600))
        let promoted3 = try store.promote(pendingRevision: rec3.revision, now: clock.now)
        XCTAssertEqual(promoted3.revision, rec3.revision)
        XCTAssertEqual(try store.load().active.map(\.revision), [rec3.revision])

        // Stage pending rec4 alongside active rec3
        let rec4 = try makeRecord(idByte: 0x22, keyByte: 0xA4, name: "iPad 2")
        try store.stage(rec4, expires: clock.now.addingTimeInterval(600))

        // Conditional remove with STALE revision (rec1) must preserve BOTH rec3 and pending rec4
        // and explicitly report .notFound with the surviving active revision rec3!
        let staleResult = try store.remove(revision: rec1.revision, clearPending: true)
        XCTAssertEqual(staleResult, .notFound(activeRevision: rec3.revision))
        XCTAssertFalse(staleResult.didRemove)
        XCTAssertEqual(staleResult.activeRevision, rec3.revision)
        snap = try store.load()
        XCTAssertEqual(snap.active.map(\.revision), [rec3.revision])
        XCTAssertEqual(snap.pending?.revision, rec4.revision)

        // Failed remove leaves BOTH active rec3 and pending rec4 intact
        injectWriteFailure(.storageFailure("write failed"))
        XCTAssertThrowsError(try store.remove(revision: rec3.revision, clearPending: true))
        injectWriteFailure(nil)
        snap = try store.load()
        XCTAssertEqual(snap.active.map(\.revision), [rec3.revision])
        XCTAssertEqual(snap.pending?.revision, rec4.revision)

        // Conditional remove on active rec3 with clearPending: true clears BOTH in one transaction
        // and returns .removed(activeRevision: nil).
        let activeRemoveResult = try store.remove(revision: rec3.revision, clearPending: true)
        XCTAssertEqual(activeRemoveResult, .removed(activeRevision: nil))
        XCTAssertTrue(activeRemoveResult.didRemove)
        XCTAssertNil(activeRemoveResult.activeRevision)
        snap = try store.load()
        XCTAssertTrue(snap.active.isEmpty)
        XCTAssertNil(snap.pending)

        // replaceLocal preserves previous record on write failure
        let local1 = try makeRecord(idByte: 0x33, keyByte: 0xB1, name: "Mac1", endpoint: "100.64.0.1:47611")
        let local2 = try makeRecord(idByte: 0x33, keyByte: 0xB2, name: "Mac2", endpoint: "100.64.0.2:47611")
        try store.replaceLocal(local1)
        injectWriteFailure(.storageFailure("write failed"))
        XCTAssertThrowsError(try store.replaceLocal(local2))
        injectWriteFailure(nil)
        XCTAssertEqual(try store.load().active.map(\.revision), [local1.revision])

        // Clean up to empty state
        XCTAssertEqual(
            try store.remove(revision: local1.revision, clearPending: true),
            .removed(activeRevision: nil)
        )
        XCTAssertTrue(try store.load().active.isEmpty)
    }

    /// Verifies KeychainPairingStore and InMemoryPairingStore conditional removal
    /// outcomes across replaced, missing, pending-only, failing read/write/delete, and post-remove
    /// reload failure scenarios without ever returning silent success.
    func testConditionalRemovalOutcomes_ReplacedMissingPendingAndFailingStore() throws {
        // 1. KeychainPairingStore with MockKeychainBackend (verifying exact write/delete counts too).
        do {
            let clock = ManualWallClock()
            let backend = MockKeychainBackend()
            let store = KeychainPairingStore(backend: backend, now: clock.provider())

            let recA = try makeRecord(idByte: 0x11, keyByte: 0xA1, name: "Mac A", endpoint: "100.64.0.1:47611")
            let recB = try makeRecord(idByte: 0x22, keyByte: 0xB2, name: "Mac B", endpoint: "100.64.0.2:47611")
            let recP = try makeRecord(idByte: 0x33, keyByte: 0xC3, name: "Pending C")

            // Missing store (empty Keychain): returns .notFound(activeRevision: nil) with zero writes/deletes.
            let missingEmpty = try store.remove(revision: recA.revision, clearPending: true)
            XCTAssertEqual(missingEmpty, .notFound(activeRevision: nil))
            XCTAssertFalse(missingEmpty.didRemove)
            XCTAssertNil(missingEmpty.activeRevision)
            XCTAssertEqual(backend.writeCount, 0)
            XCTAssertEqual(backend.deleteCount, 0)

            // Replace A with B, then attempt stale conditional removal of A ->
            // returns .notFound(activeRevision: recB.revision) and performs zero writes/deletes!
            try store.replaceLocal(recA)
            try store.replaceLocal(recB)
            try store.stage(recP, expires: clock.now.addingTimeInterval(600))
            let writesBeforeStale = backend.writeCount
            let deletesBeforeStale = backend.deleteCount

            let replacedResult = try store.remove(revision: recA.revision, clearPending: true)
            XCTAssertEqual(replacedResult, .notFound(activeRevision: recB.revision))
            XCTAssertFalse(replacedResult.didRemove)
            XCTAssertEqual(replacedResult.activeRevision, recB.revision)
            XCTAssertEqual(backend.writeCount, writesBeforeStale, "Conditional no-op must not write Keychain")
            XCTAssertEqual(backend.deleteCount, deletesBeforeStale, "Conditional no-op must not delete Keychain")
            let afterStale = try store.load()
            XCTAssertEqual(afterStale.active.map(\.revision), [recB.revision])
            XCTAssertEqual(afterStale.pending?.revision, recP.revision)

            // Removing pending revision P while active B exists -> returns .removed(activeRevision: recB.revision)
            // and preserves active B!
            let pendingRemove = try store.remove(revision: recP.revision, clearPending: true)
            XCTAssertEqual(pendingRemove, .removed(activeRevision: recB.revision))
            XCTAssertTrue(pendingRemove.didRemove)
            XCTAssertEqual(pendingRemove.activeRevision, recB.revision)
            let afterPendingRemove = try store.load()
            XCTAssertEqual(afterPendingRemove.active.map(\.revision), [recB.revision])
            XCTAssertNil(afterPendingRemove.pending)

            // Failing store on read during remove -> throws storageFailure, zero mutations, B intact!
            let writesBeforeReadErr = backend.writeCount
            let deletesBeforeReadErr = backend.deleteCount
            backend.setReadError(.storageFailure("keychain read locked"))
            XCTAssertThrowsError(try store.remove(revision: recB.revision, clearPending: true)) { err in
                XCTAssertEqual(err as? PairingStoreError, .storageFailure("keychain read locked"))
            }
            backend.setReadError(nil)
            XCTAssertEqual(backend.writeCount, writesBeforeReadErr)
            XCTAssertEqual(backend.deleteCount, deletesBeforeReadErr)
            XCTAssertEqual(try store.load().active.map(\.revision), [recB.revision])

            // Failing store on write during remove (pending remains -> writeData path) -> throws and preserves both!
            try store.stage(recP, expires: clock.now.addingTimeInterval(600))
            backend.setWriteError(.storageFailure("keychain write locked"))
            XCTAssertThrowsError(try store.remove(revision: recP.revision, clearPending: true)) { err in
                XCTAssertEqual(err as? PairingStoreError, .storageFailure("keychain write locked"))
            }
            backend.setWriteError(nil)
            XCTAssertEqual(try store.load().active.map(\.revision), [recB.revision])
            XCTAssertEqual(try store.load().pending?.revision, recP.revision)

            // Failing store on delete during remove (removing active B + pending P empties item -> deleteData path) ->
            // throws and leaves both B and P intact!
            backend.setDeleteError(.storageFailure("keychain delete failed"))
            XCTAssertThrowsError(try store.remove(revision: recB.revision, clearPending: true)) { err in
                XCTAssertEqual(err as? PairingStoreError, .storageFailure("keychain delete failed"))
            }
            backend.setDeleteError(nil)
            XCTAssertEqual(try store.load().active.map(\.revision), [recB.revision])
            XCTAssertEqual(try store.load().pending?.revision, recP.revision)

            // Corrupted data on read during remove -> throws .corruptedData without modifying stored blob!
            let savedRaw = backend.currentRawData()
            backend.setStoredRawData(Data([0xFF, 0x00]))
            XCTAssertThrowsError(try store.remove(revision: recB.revision, clearPending: true)) { err in
                XCTAssertEqual(err as? PairingStoreError, .corruptedData)
            }
            backend.setStoredRawData(savedRaw)

            // Successful removal returns authoritative .removed(activeRevision: nil) immediately, even if a
            // subsequent store.load() fails.
            let removedB = try store.remove(revision: recB.revision, clearPending: true)
            XCTAssertEqual(removedB, .removed(activeRevision: nil))
            XCTAssertTrue(removedB.didRemove)
            XCTAssertNil(removedB.activeRevision)
            XCTAssertNil(backend.currentRawData())

            backend.setReadError(.storageFailure("post-remove reload failed"))
            XCTAssertThrowsError(try store.load())
            backend.setReadError(nil)

            // Removing B again now that store is empty -> .notFound(activeRevision: nil).
            XCTAssertEqual(
                try store.remove(revision: recB.revision, clearPending: true),
                .notFound(activeRevision: nil)
            )
        }

        // 2. InMemoryPairingStore parity across missing, replaced, pending-only, read-failure, and write-failure.
        do {
            let clock = ManualWallClock()
            let store = InMemoryPairingStore(now: clock.provider())

            let recA = try makeRecord(idByte: 0x41, keyByte: 0xD1, name: "Mac A")
            let recB = try makeRecord(idByte: 0x42, keyByte: 0xD2, name: "Mac B")
            let recP = try makeRecord(idByte: 0x43, keyByte: 0xD3, name: "Pending C")

            // Missing on empty store.
            XCTAssertEqual(try store.remove(revision: recA.revision, clearPending: true), .notFound(activeRevision: nil))

            // Replaced A -> B: conditional removal of A returns .notFound(activeRevision: recB.revision).
            try store.replaceLocal(recA)
            try store.replaceLocal(recB)
            try store.stage(recP, expires: clock.now.addingTimeInterval(600))
            XCTAssertEqual(try store.remove(revision: recA.revision, clearPending: true), .notFound(activeRevision: recB.revision))

            // Failing read propagates out of remove() and preserves state.
            store.setLoadFailure(.storageFailure("read boom"))
            XCTAssertThrowsError(try store.remove(revision: recB.revision, clearPending: true)) { err in
                XCTAssertEqual(err as? PairingStoreError, .storageFailure("read boom"))
            }
            store.setLoadFailure(nil)

            // Pending-only removal returns .removed(activeRevision: recB.revision).
            XCTAssertEqual(try store.remove(revision: recP.revision, clearPending: true), .removed(activeRevision: recB.revision))
            XCTAssertEqual(try store.load().active.map(\.revision), [recB.revision])
            XCTAssertNil(try store.load().pending)

            // Failing write propagates out of remove() and preserves recB.
            store.failNextWrite(.storageFailure("write boom"))
            XCTAssertThrowsError(try store.remove(revision: recB.revision, clearPending: true)) { err in
                XCTAssertEqual(err as? PairingStoreError, .storageFailure("write boom"))
            }
            XCTAssertEqual(try store.load().active.map(\.revision), [recB.revision])

            // Removing active B returns .removed(activeRevision: nil).
            XCTAssertEqual(try store.remove(revision: recB.revision, clearPending: true), .removed(activeRevision: nil))
            XCTAssertEqual(try store.remove(revision: recB.revision, clearPending: true), .notFound(activeRevision: nil))
        }
    }

    /// Conditional removal evaluates pending expiry inside the locked
    /// transaction in both KeychainPairingStore and InMemoryPairingStore, treats an expired pending
    /// target as `.notFound` (preserving active and resisting clock rollback), and propagates cleanup failures.
    func testExpiredPendingTargetIsUnmatchedInBothStores() throws {
        func verifyStore(
            name: String,
            makeStore: (ManualWallClock) -> (store: any PairingStore, setWriteFailure: (PairingStoreError?) -> Void, assertEmpty: () -> Void)
        ) throws {
            let clock = ManualWallClock()
            let (store, setWriteFailure, assertEmpty) = makeStore(clock)

            let activeRec = try makeRecord(idByte: 0x51, keyByte: 0xE1, name: "Active \(name)")
            let expiredPending = try makeRecord(idByte: 0x52, keyByte: 0xE2, name: "ExpiredPending \(name)")
            try store.replaceLocal(activeRec)
            let expiry = clock.now.addingTimeInterval(600)
            try store.stage(expiredPending, expires: expiry)

            // Advance clock directly to expiry WITHOUT calling load() beforehand.
            clock.advance(seconds: 600)

            // Cleanup write failure during direct remove on expired pending propagates without lying.
            setWriteFailure(.storageFailure("cleanup write blocked"))
            XCTAssertThrowsError(try store.remove(revision: expiredPending.revision, clearPending: true)) { err in
                XCTAssertEqual(err as? PairingStoreError, .storageFailure("cleanup write blocked"))
            }
            setWriteFailure(nil)

            // Direct remove targeting the expired pending revision returns .notFound with surviving active,
            // and purges the expired pending record atomically.
            let res = try store.remove(revision: expiredPending.revision, clearPending: true)
            XCTAssertEqual(res, .notFound(activeRevision: activeRec.revision), "\(name): expired pending must not match")
            XCTAssertFalse(res.didRemove)

            // Rolling clock back before original expiry must NOT resurrect expiredPending.
            clock.set(expiry.addingTimeInterval(-300))
            let afterRollback = try store.load()
            XCTAssertEqual(afterRollback.active.map(\.revision), [activeRec.revision])
            XCTAssertNil(afterRollback.pending, "\(name): expired pending must stay purged across clock rollback")

            // Pending-only store (no active): expired pending remove returns .notFound(activeRevision: nil)
            // and deletes the emptied store entry.
            XCTAssertEqual(
                try store.remove(revision: activeRec.revision, clearPending: true),
                .removed(activeRevision: nil)
            )
            let pendingOnly = try makeRecord(idByte: 0x53, keyByte: 0xE3, name: "PendingOnly \(name)")
            let expiry2 = clock.now.addingTimeInterval(600)
            try store.stage(pendingOnly, expires: expiry2)
            clock.advance(seconds: 600)
            let pendingOnlyRes = try store.remove(revision: pendingOnly.revision, clearPending: true)
            XCTAssertEqual(pendingOnlyRes, .notFound(activeRevision: nil))
            assertEmpty()
            clock.set(expiry2.addingTimeInterval(-300))
            XCTAssertNil(try store.load().pending)
        }

        try verifyStore(name: "InMemory") { clock in
            let store = InMemoryPairingStore(now: clock.provider())
            return (
                store,
                { store.setWriteFailure($0) },
                { XCTAssertTrue(((try? store.load().active.isEmpty) ?? false)) }
            )
        }

        try verifyStore(name: "Keychain") { clock in
            let backend = MockKeychainBackend()
            let store = KeychainPairingStore(backend: backend, now: clock.provider())
            return (
                store,
                { err in
                    backend.setWriteError(err)
                    backend.setDeleteError(err)
                },
                { XCTAssertNil(backend.currentRawData(), "Keychain item should be deleted when empty") }
            )
        }
    }
}
