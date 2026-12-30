// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore
import MicLinkSignaling
import os

// MARK: - Shared Monotonic Clock & Alarm Scheduler

public protocol MonotonicClock: Sendable {
    func nowMs() -> UInt64
}

public typealias SenderMonotonicClock = MonotonicClock
public typealias ReceiverMonotonicClock = MonotonicClock

public struct ContinuousMonotonicClock: MonotonicClock {
    private let base = ContinuousSignalingClock()

    public init() {}

    public func nowMs() -> UInt64 {
        base.nowMs()
    }
}

public typealias ContinuousSenderClock = ContinuousMonotonicClock
public typealias ContinuousReceiverClock = ContinuousMonotonicClock

public struct ScheduledAlarm: Hashable, Sendable {
    public let epoch: UInt64
    public let alarm: Alarm

    public init(epoch: UInt64, alarm: Alarm) {
        self.epoch = epoch
        self.alarm = alarm
    }
}

public typealias ScheduledSenderAlarm = ScheduledAlarm
public typealias ScheduledReceiverAlarm = ScheduledAlarm

public protocol AlarmScheduling: AnyObject, Sendable {
    /// Arms `alarm` under `epoch`. When the deadline is reached, invokes `onWake()` WITHOUT
    /// removing the alarm entry so the runner can atomically drain all due alarms in
    /// `(dueMs, token)` order before processing any concurrent event.
    func arm(epoch: UInt64, alarm: Alarm, onWake: @escaping @Sendable () -> Void)
    func cancel(epoch: UInt64, alarm: Alarm)
    func drainDueAlarms(nowMs: UInt64) -> [ScheduledAlarm]
    func cancelAll()
}

public typealias SenderAlarmScheduling = AlarmScheduling
public typealias ReceiverAlarmScheduling = AlarmScheduling

/// Real monotonic DispatchSourceTimer alarm scheduler shared by both `SenderEffectRunner`
/// and `ReceiverEffectRunner`.
///
/// Invariant: Timer callbacks NEVER remove their entries from `entries`.
/// They only wake the runner; the runner atomically drains the complete due set
/// (`alarm.dueMs <= nowMs`) in strict `(dueMs, token, epoch)` order before stepping any event.
public final class DispatchAlarmScheduler: AlarmScheduling, @unchecked Sendable {
    private struct Entry {
        let id: UInt64
        let scheduled: ScheduledAlarm
        let timer: DispatchSourceTimer
    }

    private struct Storage {
        var nextEntryID: UInt64 = 1
        var entries: [ScheduledAlarm: Entry] = [:]
        #if DEBUG
        var testingBeforeWakeDelivery: (@Sendable (ScheduledAlarm) -> Void)?
        #endif
    }

    private let clock: any MonotonicClock
    private let queue: DispatchQueue
    private let lock = OSAllocatedUnfairLock<Storage>(initialState: Storage())

    public init(clock: any MonotonicClock, label: String = "do.claude.skymic.alarms") {
        self.clock = clock
        self.queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    deinit {
        cancelAll()
    }

    #if DEBUG
    /// Deterministic test hook invoked on the timer queue after a deadline is reached and
    /// immediately before `onWake()` notifies the runner. Compiled out in Release builds.
    internal var testingBeforeWakeDelivery: (@Sendable (ScheduledAlarm) -> Void)? {
        get { lock.withLock { $0.testingBeforeWakeDelivery } }
        set { lock.withLock { $0.testingBeforeWakeDelivery = newValue } }
    }
    #endif

    public func arm(epoch: UInt64, alarm: Alarm, onWake: @escaping @Sendable () -> Void) {
        let key = ScheduledAlarm(epoch: epoch, alarm: alarm)
        let now = clock.nowMs()
        let delayMs: UInt64 = alarm.dueMs > now ? (alarm.dueMs - now) : 0

        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        let entryID: UInt64 = lock.withLock { s in
            let id = s.nextEntryID
            s.nextEntryID &+= 1
            return id
        }

        timer.schedule(deadline: .now() + .milliseconds(Int(clamping: delayMs)), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let nowMs = self.clock.nowMs()
            if nowMs < alarm.dueMs {
                // Guard against slight clock/timer skew: reschedule without removing entry.
                let remaining = alarm.dueMs - nowMs
                let stillLive = self.lock.withLock { s -> Bool in
                    s.entries[key]?.id == entryID
                }
                if stillLive {
                    timer.schedule(deadline: .now() + .milliseconds(Int(clamping: remaining)), leeway: .milliseconds(1))
                }
                return
            }

            // Do NOT remove `key` from `entries` here! Leave it for atomic `drainDueAlarms(nowMs:)`
            // on the runner queue so any concurrent event (e.g. synchronous answer commit or late
            // health packet) sees and drains this due alarm first.
            #if DEBUG
            let wakeCheck: (shouldWake: Bool, hook: (@Sendable (ScheduledAlarm) -> Void)?) = self.lock.withLock { s in
                guard s.entries[key]?.id == entryID else {
                    return (false, nil)
                }
                return (true, s.testingBeforeWakeDelivery)
            }
            timer.cancel()
            guard wakeCheck.shouldWake else { return }
            wakeCheck.hook?(key)
            #else
            let shouldWake: Bool = self.lock.withLock { s in
                s.entries[key]?.id == entryID
            }
            timer.cancel()
            guard shouldWake else { return }
            #endif
            onWake()
        }

        let prior = lock.withLock { s -> Entry? in
            let old = s.entries.removeValue(forKey: key)
            s.entries[key] = Entry(id: entryID, scheduled: key, timer: timer)
            return old
        }
        prior?.timer.cancel()
        timer.resume()
    }

    public func cancel(epoch: UInt64, alarm: Alarm) {
        let key = ScheduledAlarm(epoch: epoch, alarm: alarm)
        let removed = lock.withLock { $0.entries.removeValue(forKey: key) }
        removed?.timer.cancel()
    }

    public func drainDueAlarms(nowMs: UInt64) -> [ScheduledAlarm] {
        let drained: [Entry] = lock.withLock { s in
            let dueKeys = s.entries.keys
                .filter { $0.alarm.dueMs <= nowMs }
                .sorted { lhs, rhs in
                    if lhs.alarm.dueMs != rhs.alarm.dueMs {
                        return lhs.alarm.dueMs < rhs.alarm.dueMs
                    }
                    if lhs.alarm.token != rhs.alarm.token {
                        return lhs.alarm.token < rhs.alarm.token
                    }
                    return lhs.epoch < rhs.epoch
                }
            var removed: [Entry] = []
            removed.reserveCapacity(dueKeys.count)
            for key in dueKeys {
                if let entry = s.entries.removeValue(forKey: key) {
                    removed.append(entry)
                }
            }
            return removed
        }
        for entry in drained {
            entry.timer.cancel()
        }
        return drained.map(\.scheduled)
    }

    public func cancelAll() {
        let all: [Entry] = lock.withLock { s in
            let values = Array(s.entries.values)
            s.entries.removeAll()
            return values
        }
        for entry in all {
            entry.timer.cancel()
        }
    }
}

public typealias DispatchSenderAlarmScheduler = DispatchAlarmScheduler
public typealias DispatchReceiverAlarmScheduler = DispatchAlarmScheduler
