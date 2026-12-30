// SPDX-License-Identifier: MIT

import Foundation
import XCTest
@testable import MicLinkCore

final class AlarmAndSlotTests: XCTestCase {
    func testAlarmAndSlotInternalConstructionAndEquatable() throws {
        let linkID = UUID()
        let alarm1 = Alarm(kind: .report, link: linkID, token: 1, dueMs: 3_000)
        let alarm2 = Alarm(kind: .report, link: linkID, token: 1, dueMs: 3_000)
        let alarm3 = Alarm(kind: .report, link: linkID, token: 2, dueMs: 3_000)
        XCTAssertEqual(alarm1, alarm2)
        XCTAssertNotEqual(alarm1, alarm3)
        XCTAssertEqual(Set([alarm1, alarm2, alarm3]).count, 2)

        let firedEvent = Event.fired(epoch: 1, alarm1)
        if case let .fired(epoch, firedAlarm) = firedEvent {
            XCTAssertEqual(epoch, 1)
            XCTAssertEqual(firedAlarm, alarm1)
        } else {
            XCTFail("Expected .fired")
        }

        XCTAssertEqual(Effect.arm(epoch: 1, alarm1), .arm(epoch: 1, alarm2))
        XCTAssertEqual(Effect.cancel(epoch: 1, alarm1), .cancel(epoch: 1, alarm2))

        let peer = try XCTUnwrap(DeviceID(bytes: Array(UInt8(0)..<UInt8(16))))
        let session = UUID()
        let revision = UUID()
        let slot1 = Slot(id: linkID, session: session, revision: revision, peer: peer, phase: .opening)
        var slot2 = Slot(id: linkID, session: session, revision: revision, peer: peer, phase: .opening)
        XCTAssertEqual(slot1, slot2)
        XCTAssertFalse(slot1.ice)
        XCTAssertFalse(slot1.dtls)
        XCTAssertFalse(slot1.channel)
        XCTAssertFalse(slot1.committed)
        XCTAssertEqual(slot1.rx, 0)
        XCTAssertEqual(slot1.baseline, 0)
        XCTAssertEqual(slot1.sent, 0)
        XCTAssertEqual(slot1.seen, 0)
        XCTAssertEqual(slot1.ack, 0)
        XCTAssertEqual(slot1.proofFloor, 0)
        XCTAssertTrue(slot1.sentAt.isEmpty)

        slot2.phase = .verifying
        XCTAssertNotEqual(slot1, slot2)

        var state1 = MachineState()
        state1.active = slot1
        state1.alarms.insert(alarm1)
        var state2 = MachineState()
        state2.active = slot1
        state2.alarms.insert(alarm2)
        XCTAssertEqual(state1, state2)
    }
}
