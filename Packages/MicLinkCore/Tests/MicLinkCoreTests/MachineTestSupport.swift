// SPDX-License-Identifier: MIT

import Foundation
import XCTest
@testable import MicLinkCore

// MARK: - Deterministic Helpers for Machine Tests

final class DeterministicUUIDs {
    private var counter: UInt64 = 0

    func next() -> UUID {
        counter += 1
        var bytes = [UInt8](repeating: 0, count: 16)
        var v = counter.bigEndian
        withUnsafeBytes(of: &v) { raw in
            for i in 0..<8 {
                bytes[8 + i] = raw[i]
            }
        }
        // Set UUIDv4 version/variant bits for cleanliness.
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}

enum TestFixtures {
    static let peerID: DeviceID = DeviceID(bytes: Array(UInt8(0x10)..<UInt8(0x20)))!
    static let otherPeerID: DeviceID = DeviceID(bytes: Array(UInt8(0x30)..<UInt8(0x40)))!
    static let revision1 = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    static let revision2 = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
    static let boundary = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.2", index: 7)
    static let receiverBoundary = LinkBoundary(local: "100.64.0.2", remote: "100.64.0.1", index: 9)
    static let remoteMismatchBoundary = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.99", index: 7)
    static let localIPMismatchBoundary = LinkBoundary(local: "192.168.1.5", remote: "100.64.0.2", index: 7)
    static let localIndexMismatchBoundary = LinkBoundary(local: "100.64.0.1", remote: "100.64.0.2", index: 8)
    static let offerSDP = Data("v=0\r\no=- 1 1 IN IP4 100.64.0.1\r\ns=-\r\n".utf8)
    static let answerSDP = Data("v=0\r\no=- 2 1 IN IP4 100.64.0.2\r\ns=-\r\n".utf8)
    static let settings = CaptureSettings(voiceProcessing: .off, bluetoothMic: false)
}

/// Virtual clock + timer queue enforcing deterministic alarm ordering:
/// due deadlines before later events, ordered by `(dueMs, token)`.
/// Checks all four liveness and safety invariants after every single event.
struct MachineDriver<M: Machine> {
    var machine: M
    var nowMs: UInt64 = 0
    let uuids = DeterministicUUIDs()
    private var scheduled: [(epoch: UInt64, alarm: Alarm)] = []
    private var senderChecker = SenderInvariantChecker()
    private var receiverChecker = ReceiverInvariantChecker()

    init(_ machine: M, startMs: UInt64 = 0) {
        self.machine = machine
        self.nowMs = startMs
    }

    @discardableResult
    mutating func send(
        _ event: Event,
        at timeMs: UInt64? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> [Effect] {
        let target = timeMs ?? nowMs
        precondition(target >= nowMs, "Virtual clock must be monotonic")
        // Process due deadlines strictly <= target before the event.
        _ = advanceTo(target, file: file, line: line)
        let effects = stepAndVerify(event, file: file, line: line)
        applyTimerEffects(effects)
        return effects
    }

    /// Sends an event at `target` without auto-firing scheduled timers (for direct row / early / late tests).
    @discardableResult
    mutating func sendRaw(
        _ event: Event,
        at timeMs: UInt64? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> [Effect] {
        if let timeMs {
            precondition(timeMs >= nowMs, "Virtual clock must be monotonic")
            nowMs = timeMs
        }
        let effects = stepAndVerify(event, file: file, line: line)
        applyTimerEffects(effects)
        return effects
    }

    /// Advances the virtual clock to `targetMs`, firing all due alarms in `(dueMs, token)` order.
    @discardableResult
    mutating func advanceTo(
        _ targetMs: UInt64,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> [(timeMs: UInt64, alarm: Alarm, effects: [Effect])] {
        precondition(targetMs >= nowMs, "Virtual clock must be monotonic")
        var fired: [(UInt64, Alarm, [Effect])] = []
        while let nextIndex = nextDueIndex(upTo: targetMs) {
            let item = scheduled.remove(at: nextIndex)
            nowMs = max(nowMs, item.alarm.dueMs)
            let effects = stepAndVerify(.fired(epoch: item.epoch, item.alarm), file: file, line: line)
            applyTimerEffects(effects)
            fired.append((nowMs, item.alarm, effects))
        }
        nowMs = targetMs
        return fired
    }

    private mutating func stepAndVerify(
        _ event: Event,
        file: StaticString,
        line: UInt
    ) -> [Effect] {
        let effects = machine.step(event, nowMs: nowMs, newID: uuids.next)
        if let aSender = machine as? any InspectableSender {
            if let violation = checkInspectableSender(aSender, event: event, effects: effects) {
                XCTFail("Sender invariant violation at t=\(nowMs)ms: \(violation) [event=\(event)]", file: file, line: line)
            }
        } else if let aReceiver = machine as? any InspectableReceiver {
            if let violation = checkInspectableReceiver(aReceiver, event: event, effects: effects) {
                XCTFail("Receiver invariant violation at t=\(nowMs)ms: \(violation) [event=\(event)]", file: file, line: line)
            }
        }
        return effects
    }

    private mutating func checkInspectableSender<S: InspectableSender>(
        _ after: S,
        event: Event,
        effects: [Effect]
    ) -> String? {
        senderChecker.check(event: event, nowMs: nowMs, after: after, effects: effects)
    }

    private mutating func checkInspectableReceiver<R: InspectableReceiver>(
        _ after: R,
        event: Event,
        effects: [Effect]
    ) -> String? {
        receiverChecker.check(event: event, nowMs: nowMs, after: after, effects: effects)
    }

    private func nextDueIndex(upTo limitMs: UInt64) -> Int? {
        var bestIdx: Int?
        for (i, entry) in scheduled.enumerated() where entry.alarm.dueMs <= limitMs {
            if let currentBest = bestIdx {
                let best = scheduled[currentBest].alarm
                if entry.alarm.dueMs < best.dueMs
                    || (entry.alarm.dueMs == best.dueMs && entry.alarm.token < best.token)
                {
                    bestIdx = i
                }
            } else {
                bestIdx = i
            }
        }
        return bestIdx
    }

    private mutating func applyTimerEffects(_ effects: [Effect]) {
        for effect in effects {
            switch effect {
            case let .arm(epoch, alarm):
                scheduled.append((epoch, alarm))
            case let .cancel(epoch, alarm):
                scheduled.removeAll { $0.epoch == epoch && $0.alarm == alarm }
            default:
                break
            }
        }
    }

    var pendingAlarms: [Alarm] {
        scheduled
            .map(\.alarm)
            .sorted { lhs, rhs in
                if lhs.dueMs != rhs.dueMs { return lhs.dueMs < rhs.dueMs }
                return lhs.token < rhs.token
            }
    }
}

// MARK: - Effect Inspection Helpers

struct RouteChange: Equatable {
    let from: UUID?
    let to: UUID?
}

struct ReplyRecord: Equatable {
    let id: UUID
    let ticket: UUID
    let reply: Reply
}

extension Array where Element == Effect {
    func armedAlarms(kind: TimerKind? = nil, link: UUID? = nil, matchAnyLink: Bool = true) -> [Alarm] {
        compactMap { effect in
            guard case let .arm(_, alarm) = effect else { return nil }
            if let kind, alarm.kind != kind { return nil }
            if !matchAnyLink && alarm.link != link { return nil }
            return alarm
        }
    }

    func cancelledAlarms(kind: TimerKind? = nil) -> [Alarm] {
        compactMap { effect in
            guard case let .cancel(_, alarm) = effect else { return nil }
            if let kind, alarm.kind != kind { return nil }
            return alarm
        }
    }

    func sentControls(for linkID: UUID? = nil) -> [Control] {
        compactMap { effect in
            guard case let .link(_, id, .send(control)) = effect else { return nil }
            if let linkID, id != linkID { return nil }
            return control
        }
    }

    func linkEffects(for linkID: UUID? = nil) -> [(epoch: UInt64, id: UUID, effect: LinkEffect)] {
        compactMap { effect in
            guard case let .link(epoch, id, linkEffect) = effect else { return nil }
            if let linkID, id != linkID { return nil }
            return (epoch, id, linkEffect)
        }
    }

    func routes() -> [RouteChange] {
        compactMap { effect in
            guard case let .route(from, to) = effect else { return nil }
            return RouteChange(from: from, to: to)
        }
    }

    func replies() -> [ReplyRecord] {
        compactMap { effect in
            guard case let .reply(id, ticket, reply) = effect else { return nil }
            return ReplyRecord(id: id, ticket: ticket, reply: reply)
        }
    }
}
