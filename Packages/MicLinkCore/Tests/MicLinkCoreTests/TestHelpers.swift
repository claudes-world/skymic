// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore

// MARK: - Hex Helpers for Test Vectors

enum TestHex {
    static func decode(_ hex: String) -> Data {
        precondition(hex.count.isMultiple(of: 2))
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var i = hex.startIndex
        while i < hex.endIndex {
            let next = hex.index(i, offsetBy: 2)
            let byte = UInt8(hex[i..<next], radix: 16)!
            bytes.append(byte)
            i = next
        }
        return Data(bytes)
    }

    static func encode(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Deterministic Random Source

final class QueueRandomSource: RandomSource, @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data]
    private var fallbackByte: UInt8

    init(chunks: [Data], fallbackByte: UInt8 = 0xA5) {
        self.chunks = chunks
        self.fallbackByte = fallbackByte
    }

    func bytes(count: Int) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        if !chunks.isEmpty {
            let next = chunks.removeFirst()
            precondition(next.count == count, "Expected \(count) random bytes, queued \(next.count)")
            return next
        }
        let b = fallbackByte
        fallbackByte = fallbackByte &+ 1
        return Data(repeating: b, count: count)
    }
}

final class SequenceRandomSource: RandomSource, @unchecked Sendable {
    private let lock = NSLock()
    private var counter: UInt8

    init(start: UInt8 = 1) {
        self.counter = start
    }

    func bytes(count: Int) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        var out = [UInt8]()
        out.reserveCapacity(count)
        for _ in 0..<count {
            out.append(counter)
            counter = counter &+ 1
        }
        return Data(out)
    }
}

// MARK: - Controllable Wall Clock

final class ManualWallClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        self.current = start
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(seconds: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        current = current.addingTimeInterval(seconds)
    }

    func set(_ date: Date) {
        lock.lock()
        defer { lock.unlock() }
        current = date
    }

    func provider() -> @Sendable () -> Date {
        { [self] in self.now }
    }
}

// MARK: - Mock Keychain Backend (Never Touches OS Keychain)

final class MockKeychainBackend: KeychainStorageBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data?
    private var writeError: PairingStoreError?
    private var readError: PairingStoreError?
    private var deleteError: PairingStoreError?
    private(set) var writeCount = 0
    private(set) var deleteCount = 0

    func setStoredRawData(_ data: Data?) {
        lock.lock()
        defer { lock.unlock() }
        stored = data
    }

    func currentRawData() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func setWriteError(_ error: PairingStoreError?) {
        lock.lock()
        defer { lock.unlock() }
        writeError = error
    }

    func setReadError(_ error: PairingStoreError?) {
        lock.lock()
        defer { lock.unlock() }
        readError = error
    }

    func setDeleteError(_ error: PairingStoreError?) {
        lock.lock()
        defer { lock.unlock() }
        deleteError = error
    }

    func readData() throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        if let err = readError { throw err }
        return stored
    }

    func writeData(_ data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        if let err = writeError { throw err }
        stored = data
        writeCount += 1
    }

    func deleteData() throws {
        lock.lock()
        defer { lock.unlock() }
        if let err = deleteError { throw err }
        stored = nil
        deleteCount += 1
    }
}
