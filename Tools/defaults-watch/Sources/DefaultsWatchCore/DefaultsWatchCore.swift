// SPDX-License-Identifier: MIT

import CoreAudio
import Darwin
import Foundation
import os

// Read-only Core Audio default-device observer.
// Installs property listeners on default input, default output, default system output,
// and Core Audio service restart. Exits 1 if any default changed during the run,
// or 2 if required monitoring could not be established (initially or after a service restart).

public struct AudioDeviceInfo: Equatable, Sendable, CustomStringConvertible {
    public let id: AudioObjectID
    public let uid: String
    public let name: String

    public init(id: AudioObjectID, uid: String, name: String) {
        self.id = id
        self.uid = uid
        self.name = name
    }

    public var description: String {
        "id=\(id) uid=[\(uid)] name=[\(name)]"
    }
}

public struct DefaultsSnapshot: Equatable, Sendable, CustomStringConvertible {
    public var input: AudioDeviceInfo
    public var output: AudioDeviceInfo
    public var systemOutput: AudioDeviceInfo

    public init(input: AudioDeviceInfo, output: AudioDeviceInfo, systemOutput: AudioDeviceInfo) {
        self.input = input
        self.output = output
        self.systemOutput = systemOutput
    }

    public var description: String {
        "input=(\(input)) output=(\(output)) system=(\(systemOutput))"
    }
}

public enum DefaultDeviceKind: String, CaseIterable, Sendable {
    case input = "default_input"
    case output = "default_output"
    case systemOutput = "default_system_output"

    public var selector: AudioObjectPropertySelector {
        switch self {
        case .input: return kAudioHardwarePropertyDefaultInputDevice
        case .output: return kAudioHardwarePropertyDefaultOutputDevice
        case .systemOutput: return kAudioHardwarePropertyDefaultSystemOutputDevice
        }
    }
}

public enum DefaultsWatchListenerKind: Equatable, Hashable, Sendable {
    case defaultDevice(DefaultDeviceKind)
    case serviceRestarted

    public static let allRequired: [DefaultsWatchListenerKind] = [
        .defaultDevice(.input),
        .defaultDevice(.output),
        .defaultDevice(.systemOutput),
        .serviceRestarted,
    ]

    public var label: String {
        switch self {
        case .defaultDevice(let kind):
            return kind.rawValue
        case .serviceRestarted:
            return "coreaudiod_restarted"
        }
    }

    public var selector: AudioObjectPropertySelector {
        switch self {
        case .defaultDevice(let kind):
            return kind.selector
        case .serviceRestarted:
            return kAudioHardwarePropertyServiceRestarted
        }
    }
}

public struct DefaultsChangeRecord: Equatable, Sendable {
    public let timestamp: String
    public let kind: DefaultDeviceKind
    public let previous: AudioDeviceInfo
    public let current: AudioDeviceInfo
    public let reason: String?

    public init(
        timestamp: String,
        kind: DefaultDeviceKind,
        previous: AudioDeviceInfo,
        current: AudioDeviceInfo,
        reason: String? = nil
    ) {
        self.timestamp = timestamp
        self.kind = kind
        self.previous = previous
        self.current = current
        self.reason = reason
    }
}

/// Pure, testable state tracker for default-device changes and monitoring integrity.
public struct DefaultsChangeTracker: Sendable {
    public let initialSnapshot: DefaultsSnapshot
    public private(set) var currentSnapshot: DefaultsSnapshot
    public private(set) var changes: [DefaultsChangeRecord] = []
    public private(set) var monitoringFailures: [String] = []

    public init(initial: DefaultsSnapshot) {
        self.initialSnapshot = initial
        self.currentSnapshot = initial
    }

    public var changeCount: Int { changes.count }

    public mutating func recordMonitoringFailure(_ detail: String) {
        monitoringFailures.append(detail)
    }

    @discardableResult
    public mutating func observe(
        kind: DefaultDeviceKind,
        updated: AudioDeviceInfo,
        timestamp: String,
        reason: String? = nil
    ) -> DefaultsChangeRecord? {
        let previous: AudioDeviceInfo
        switch kind {
        case .input:
            previous = currentSnapshot.input
            currentSnapshot.input = updated
        case .output:
            previous = currentSnapshot.output
            currentSnapshot.output = updated
        case .systemOutput:
            previous = currentSnapshot.systemOutput
            currentSnapshot.systemOutput = updated
        }
        guard updated != previous else { return nil }
        let record = DefaultsChangeRecord(
            timestamp: timestamp,
            kind: kind,
            previous: previous,
            current: updated,
            reason: reason
        )
        changes.append(record)
        return record
    }

    @discardableResult
    public mutating func reconcile(
        snapshot: DefaultsSnapshot,
        timestamp: String,
        reason: String
    ) -> [DefaultsChangeRecord] {
        var newRecords: [DefaultsChangeRecord] = []
        if let r = observe(kind: .input, updated: snapshot.input, timestamp: timestamp, reason: reason) {
            newRecords.append(r)
        }
        if let r = observe(kind: .output, updated: snapshot.output, timestamp: timestamp, reason: reason) {
            newRecords.append(r)
        }
        if let r = observe(kind: .systemOutput, updated: snapshot.systemOutput, timestamp: timestamp, reason: reason) {
            newRecords.append(r)
        }
        return newRecords
    }

    /// Exit codes:
    /// - `2`: required monitoring registration failed (initially or after service restart).
    /// - `1`: any default device changed or drifted from initial snapshot.
    /// - `0`: monitoring stayed intact and zero default changes occurred.
    public func exitCode(finalSnapshot: DefaultsSnapshot) -> Int32 {
        if !monitoringFailures.isEmpty {
            return 2
        }
        let drifted = finalSnapshot != initialSnapshot
        return (changeCount > 0 || drifted) ? 1 : 0
    }
}

public protocol DefaultsWatchHAL: AnyObject, Sendable {
    func readSnapshot() -> DefaultsSnapshot
    func readDeviceInfo(for kind: DefaultDeviceKind) -> AudioDeviceInfo
    func addListener(
        kind: DefaultsWatchListenerKind,
        queue: DispatchQueue,
        handler: @escaping @Sendable () -> Void
    ) -> OSStatus
    func removeAllListeners()
}

private final class CoreAudioDefaultsWatchHAL: DefaultsWatchHAL, @unchecked Sendable {
    private static let systemObject = AudioObjectID(kAudioObjectSystemObject)

    private struct Registration: @unchecked Sendable {
        let address: AudioObjectPropertyAddress
        let queue: DispatchQueue
        let block: AudioObjectPropertyListenerBlock
    }

    private let lock = OSAllocatedUnfairLock<[Registration]>(initialState: [])

    private static func makeAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func getUInt32(_ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        var addr = makeAddress(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &value)
        return status == noErr ? value : UInt32(kAudioObjectUnknown)
    }

    private static func getString(_ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
        guard objectID != AudioObjectID(kAudioObjectUnknown) else { return "<none>" }
        var addr = makeAddress(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &value)
        guard status == noErr, let retained = value else { return "?" }
        return retained.takeRetainedValue() as String
    }

    func readDeviceInfo(for kind: DefaultDeviceKind) -> AudioDeviceInfo {
        let deviceID = AudioObjectID(Self.getUInt32(Self.systemObject, kind.selector))
        let uid = Self.getString(deviceID, kAudioDevicePropertyDeviceUID)
        let name = Self.getString(deviceID, kAudioObjectPropertyName)
        return AudioDeviceInfo(id: deviceID, uid: uid, name: name)
    }

    func readSnapshot() -> DefaultsSnapshot {
        DefaultsSnapshot(
            input: readDeviceInfo(for: .input),
            output: readDeviceInfo(for: .output),
            systemOutput: readDeviceInfo(for: .systemOutput)
        )
    }

    func addListener(
        kind: DefaultsWatchListenerKind,
        queue: DispatchQueue,
        handler: @escaping @Sendable () -> Void
    ) -> OSStatus {
        var addr = Self.makeAddress(kind.selector)
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            handler()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            Self.systemObject,
            &addr,
            queue,
            block
        )
        if status == noErr {
            let reg = Registration(address: addr, queue: queue, block: block)
            lock.withLock { $0.append(reg) }
        }
        return status
    }

    func removeAllListeners() {
        let existing: [Registration] = lock.withLock { regs in
            let copy = regs
            regs.removeAll()
            return copy
        }
        for reg in existing {
            var addr = reg.address
            _ = AudioObjectRemovePropertyListenerBlock(
                Self.systemObject,
                &addr,
                reg.queue,
                reg.block
            )
        }
    }
}

/// Testable session controller for `defaults-watch`.
public final class DefaultsWatchSession: @unchecked Sendable {
    private let hal: any DefaultsWatchHAL
    private let queue = DispatchQueue(label: "do.claude.skymic.defaults-watch")
    private let logOut: @Sendable (String) -> Void
    private let logErr: @Sendable (String) -> Void

    private var tracker: DefaultsChangeTracker
    private var finished = false

    public init(
        hal: any DefaultsWatchHAL,
        logOut: @escaping @Sendable (String) -> Void = { print($0) },
        logErr: @escaping @Sendable (String) -> Void = { fputs("\($0)\n", stderr) }
    ) {
        self.hal = hal
        self.logOut = logOut
        self.logErr = logErr
        self.tracker = DefaultsChangeTracker(initial: hal.readSnapshot())
    }

    /// Installs all required listeners (default input, default output, default system output, and
    /// service restarted), reconciles the post-install snapshot, and optionally writes `readyFile`.
    /// Returns `false` (verification error -> exit code 2) if ANY required listener registration fails.
    @discardableResult
    public func start(readyFile: String? = nil) -> Bool {
        queue.sync {
            logOut("[\(DefaultsWatchRunner.timestampUTC())] start \(tracker.initialSnapshot)")

            guard installRequiredListenersOnQueue(context: "startup") else {
                return false
            }

            reconcileAllOnQueue(reason: "post-install")

            if let readyFile {
                do {
                    try "ready\n".write(toFile: readyFile, atomically: true, encoding: .utf8)
                } catch {
                    let msg = "failed to write ready file \(readyFile): \(error)"
                    tracker.recordMonitoringFailure(msg)
                    logErr("[\(DefaultsWatchRunner.timestampUTC())] ERROR: \(msg)")
                    hal.removeAllListeners()
                    return false
                }
            }
            return true
        }
    }

    public func finish(reason: String) -> Int32 {
        queue.sync {
            if finished {
                return tracker.exitCode(finalSnapshot: hal.readSnapshot())
            }
            finished = true
            reconcileAllOnQueue(reason: "shutdown")
            hal.removeAllListeners()

            let finalSnapshot = hal.readSnapshot()
            let drifted = finalSnapshot != tracker.initialSnapshot
            let exitCode = tracker.exitCode(finalSnapshot: finalSnapshot)
            logOut(
                "[\(DefaultsWatchRunner.timestampUTC())] stop reason=\(reason) changes=\(tracker.changeCount) monitoring_failures=\(tracker.monitoringFailures.count) drifted=\(drifted) exit=\(exitCode)"
            )
            logOut("[\(DefaultsWatchRunner.timestampUTC())] initial \(tracker.initialSnapshot)")
            logOut("[\(DefaultsWatchRunner.timestampUTC())] final   \(finalSnapshot)")
            return exitCode
        }
    }

    public var monitoringFailures: [String] {
        queue.sync { tracker.monitoringFailures }
    }

    public var changeCount: Int {
        queue.sync { tracker.changeCount }
    }

    private func installRequiredListenersOnQueue(context: String) -> Bool {
        hal.removeAllListeners()

        for listenerKind in DefaultsWatchListenerKind.allRequired {
            let status = hal.addListener(kind: listenerKind, queue: queue) { [weak self] in
                guard let self else { return }
                switch listenerKind {
                case .defaultDevice(let kind):
                    self.handleDefaultEventOnQueue(kind)
                case .serviceRestarted:
                    self.handleServiceRestartedOnQueue()
                }
            }

            if status != noErr {
                let msg = "failed to install listener for \(listenerKind.label) during \(context) (OSStatus \(status))"
                tracker.recordMonitoringFailure(msg)
                logErr("[\(DefaultsWatchRunner.timestampUTC())] ERROR: \(msg)")
                // Roll back partial registrations so no broken monitoring state remains installed.
                hal.removeAllListeners()
                return false
            }
        }
        return true
    }

    private func handleDefaultEventOnQueue(_ kind: DefaultDeviceKind) {
        guard !finished else { return }
        let ts = DefaultsWatchRunner.timestampUTC()
        let updated = hal.readDeviceInfo(for: kind)
        if let change = tracker.observe(kind: kind, updated: updated, timestamp: ts) {
            logOut("[\(change.timestamp)] CHANGE \(change.kind.rawValue): (\(change.previous)) -> (\(change.current))")
        } else {
            logOut("[\(ts)] event \(kind.rawValue): unchanged (\(updated))")
        }
    }

    private func handleServiceRestartedOnQueue() {
        guard !finished else { return }
        logOut("[\(DefaultsWatchRunner.timestampUTC())] event coreaudiod_restarted")
        _ = installRequiredListenersOnQueue(context: "coreaudiod_restarted")
        reconcileAllOnQueue(reason: "coreaudiod_restarted")
    }

    private func reconcileAllOnQueue(reason: String) {
        let now = hal.readSnapshot()
        let ts = DefaultsWatchRunner.timestampUTC()
        for change in tracker.reconcile(snapshot: now, timestamp: ts, reason: reason) {
            let suffix = change.reason.map { " (\($0))" } ?? ""
            logOut("[\(change.timestamp)] CHANGE\(suffix) \(change.kind.rawValue): (\(change.previous)) -> (\(change.current))")
        }
    }
}

public enum DefaultsWatchRunner {
    private static let systemObject = AudioObjectID(kAudioObjectSystemObject)

    public static func timestampUTC(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func enableCoreAudioInternalRunLoop() {
        var runLoop: UnsafeMutableRawPointer? = nil
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyRunLoop,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectSetPropertyData(
            systemObject,
            &addr,
            0,
            nil,
            UInt32(MemoryLayout<UnsafeMutableRawPointer?>.size),
            &runLoop
        )
    }

    public static func run(arguments: [String] = Array(CommandLine.arguments.dropFirst())) -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        setvbuf(stderr, nil, _IOLBF, 0)

        var durationSeconds: Double?
        var readyFile: String?

        var idx = 0
        while idx < arguments.count {
            switch arguments[idx] {
            case "--duration":
                guard idx + 1 < arguments.count, let val = Double(arguments[idx + 1]), val > 0 else {
                    fputs("usage: defaults-watch [--duration <seconds>] [--ready-file <path>]\n", stderr)
                    exit(2)
                }
                durationSeconds = val
                idx += 2
            case "--ready-file":
                guard idx + 1 < arguments.count else {
                    fputs("usage: defaults-watch [--duration <seconds>] [--ready-file <path>]\n", stderr)
                    exit(2)
                }
                readyFile = arguments[idx + 1]
                idx += 2
            case "-h", "--help":
                print("usage: defaults-watch [--duration <seconds>] [--ready-file <path>]")
                exit(0)
            default:
                fputs("unknown argument: \(arguments[idx])\n", stderr)
                exit(2)
            }
        }

        enableCoreAudioInternalRunLoop()

        let session = DefaultsWatchSession(hal: CoreAudioDefaultsWatchHAL())
        guard session.start(readyFile: readyFile) else {
            fflush(stdout)
            fflush(stderr)
            exit(2)
        }

        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        let sigQueue = DispatchQueue(label: "do.claude.skymic.defaults-watch.signals")
        let finishAndExit: @Sendable (String) -> Never = { reason in
            let code = session.finish(reason: reason)
            fflush(stdout)
            fflush(stderr)
            exit(code)
        }

        let sigIntSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: sigQueue)
        sigIntSource.setEventHandler {
            finishAndExit("SIGINT")
        }
        sigIntSource.resume()

        let sigTermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: sigQueue)
        sigTermSource.setEventHandler {
            finishAndExit("SIGTERM")
        }
        sigTermSource.resume()

        var durationTimer: DispatchSourceTimer?
        if let durationSeconds {
            let timer = DispatchSource.makeTimerSource(queue: sigQueue)
            timer.schedule(deadline: .now() + durationSeconds)
            timer.setEventHandler {
                finishAndExit("duration")
            }
            timer.resume()
            durationTimer = timer
        }

        withExtendedLifetime((sigIntSource, sigTermSource, durationTimer)) {
            dispatchMain()
        }
    }
}
