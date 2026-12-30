// SPDX-License-Identifier: MIT

import Foundation
import XCTest
@testable import MicLinkCore

final class ControlCodecTests: XCTestCase {
    func testExactSpecJSONExamplesRoundTrip() throws {
        let codec = ControlCodec(allowTestMessages: false)
        let testCodec = ControlCodec(allowTestMessages: true)

        let stateJSON = #"{"v":2,"t":"state","seq":1,"ack":0,"capture":"running","muted":false,"muteRev":0}"#
        let stateMsg = Control.state(seq: 1, ack: 0, capture: "running", muted: false, muteRev: 0)
        XCTAssertEqual(try codec.encode(stateMsg, direction: .initiatorToResponder), Data(stateJSON.utf8))
        XCTAssertEqual(try codec.decode(Data(stateJSON.utf8), direction: .initiatorToResponder), stateMsg)

        let healthJSON = #"{"v":2,"t":"health","seq":1,"ack":0,"rx":0,"selected":false,"output":false}"#
        let healthMsg = Control.health(seq: 1, ack: 0, rx: 0, selected: false, output: false)
        XCTAssertEqual(try codec.encode(healthMsg, direction: .responderToInitiator), Data(healthJSON.utf8))
        XCTAssertEqual(try codec.decode(Data(healthJSON.utf8), direction: .responderToInitiator), healthMsg)

        let byeJSON = #"{"v":2,"t":"bye","seq":2,"reason":"stop"}"#
        let byeMsg = Control.bye(seq: 2, reason: "stop")
        XCTAssertEqual(try codec.encode(byeMsg, direction: .initiatorToResponder), Data(byeJSON.utf8))
        XCTAssertEqual(try codec.decode(Data(byeJSON.utf8), direction: .initiatorToResponder), byeMsg)

        // Test build ping/pong
        let pingJSON = #"{"v":2,"t":"ping","seq":3,"ns":123}"#
        let pingMsg = Control.ping(seq: 3, ns: 123)
        XCTAssertThrowsError(try codec.decode(Data(pingJSON.utf8), direction: .initiatorToResponder)) { err in
            XCTAssertEqual(err as? ControlCodecError, .testMessagesDisabled)
        }
        XCTAssertEqual(try testCodec.encode(pingMsg, direction: .initiatorToResponder), Data(pingJSON.utf8))
        XCTAssertEqual(try testCodec.decode(Data(pingJSON.utf8), direction: .initiatorToResponder), pingMsg)

        let pongJSON = #"{"v":2,"t":"pong","seq":1,"ns":123}"#
        let pongMsg = Control.pong(seq: 1, ns: 123)
        XCTAssertEqual(try testCodec.encode(pongMsg, direction: .responderToInitiator), Data(pongJSON.utf8))
        XCTAssertEqual(try testCodec.decode(Data(pongJSON.utf8), direction: .responderToInitiator), pongMsg)
    }

    func testAllTenCaptureStatesAcceptedAndUnknownRejected() throws {
        let codec = ControlCodec()
        let states: [CaptureState] = [
            .off, .starting, .recovering, .running, .permissionDenied, .noInputAvailable,
            .microphoneCoveredOrMuted("x"), .interrupted("y"), .needsForeground,
            .needsUserStart, .hardwareFailure("z"),
        ]
        XCTAssertEqual(Set(states.map(CaptureStateWireName.name(for:))), CaptureStateWireName.allNames)
        for state in states {
            let name = CaptureStateWireName.name(for: state)
            let msg = Control.state(seq: 1, ack: 0, capture: name, muted: true, muteRev: 4)
            let data = try codec.encode(msg, direction: .initiatorToResponder)
            XCTAssertEqual(try codec.decode(data, direction: .initiatorToResponder), msg)
        }

        let badCapture = Data(#"{"v":2,"t":"state","seq":1,"ack":0,"capture":"unknownState","muted":false,"muteRev":0}"#.utf8)
        XCTAssertThrowsError(try codec.decode(badCapture, direction: .initiatorToResponder))
    }

    func testMax512AndMaxPlusOne513BytesAndBOMAndInvalidUTF8() throws {
        let codec = ControlCodec()
        let core = #"{"v":2,"t":"bye","seq":1,"reason":"stop"}"#
        let pad512 = String(repeating: " ", count: Timing.maxControlMessageBytes - core.utf8.count)
        let exact512 = Data((core + pad512).utf8)
        XCTAssertEqual(exact512.count, 512)
        XCTAssertEqual(try codec.decode(exact512, direction: .initiatorToResponder), .bye(seq: 1, reason: "stop"))

        let exact513 = Data((core + pad512 + " ").utf8)
        XCTAssertEqual(exact513.count, 513)
        XCTAssertThrowsError(try codec.decode(exact513, direction: .initiatorToResponder)) { err in
            XCTAssertEqual(err as? ControlCodecError, .tooLarge(513))
        }

        // UTF-8 BOM must be rejected
        var withBOM = Data([0xEF, 0xBB, 0xBF])
        withBOM.append(Data(core.utf8))
        XCTAssertThrowsError(try codec.decode(withBOM, direction: .initiatorToResponder)) { err in
            XCTAssertEqual(err as? ControlCodecError, .bomNotAllowed)
        }

        // Invalid UTF-8 rejected
        XCTAssertThrowsError(try codec.decode(Data([0x7B, 0xFF, 0x7D]), direction: .initiatorToResponder)) { err in
            XCTAssertEqual(err as? ControlCodecError, .invalidUTF8)
        }

        // Lone UTF-16 surrogate in JSON escape rejected
        let loneSurrogate = Data(#"{"v":2,"t":"bye","seq":1,"reason":"\uD800"}"#.utf8)
        XCTAssertThrowsError(try codec.decode(loneSurrogate, direction: .initiatorToResponder))
    }

    func testStrictJSONRejectsDuplicatesExtrasNumbersBooleansAndWrongDirection() throws {
        let codec = ControlCodec(allowTestMessages: true)

        // Duplicate key
        let dupKey = Data(#"{"v":2,"v":2,"t":"bye","seq":1,"reason":"stop"}"#.utf8)
        XCTAssertThrowsError(try codec.decode(dupKey, direction: .initiatorToResponder)) { err in
            XCTAssertEqual(err as? ControlCodecError, .duplicateKey("v"))
        }

        // Extra field
        let extra = Data(#"{"v":2,"t":"bye","seq":1,"reason":"stop","extra":true}"#.utf8)
        XCTAssertThrowsError(try codec.decode(extra, direction: .initiatorToResponder)) { err in
            XCTAssertEqual(err as? ControlCodecError, .missingOrExtraFields)
        }

        // Strict UInt64 bounds: UInt64.max succeeds; UInt64.max + 1, negative, float, exponent, leading zero, bool-as-int all fail!
        let maxUInt = Data(#"{"v":2,"t":"health","seq":18446744073709551615,"ack":0,"rx":18446744073709551615,"selected":true,"output":true}"#.utf8)
        XCTAssertEqual(
            try codec.decode(maxUInt, direction: .responderToInitiator),
            .health(seq: UInt64.max, ack: 0, rx: UInt64.max, selected: true, output: true)
        )

        let badNumericPayloads = [
            #"{"v":2,"t":"bye","seq":18446744073709551616,"reason":"stop"}"#, // overflow
            #"{"v":2,"t":"bye","seq":0,"reason":"stop"}"#,                    // seq starts at 1
            #"{"v":2,"t":"bye","seq":-1,"reason":"stop"}"#,                   // negative
            #"{"v":2,"t":"bye","seq":1.0,"reason":"stop"}"#,                  // fraction
            #"{"v":2,"t":"bye","seq":1e0,"reason":"stop"}"#,                  // exponent
            #"{"v":2,"t":"bye","seq":01,"reason":"stop"}"#,                   // leading zero
            #"{"v":2,"t":"state","seq":1,"ack":0,"capture":"running","muted":1,"muteRev":0}"#,   // int instead of bool
            #"{"v":2,"t":"state","seq":1,"ack":false,"capture":"running","muted":false,"muteRev":0}"#, // bool instead of int
            #"{"v":2,"t":"state","seq":1,"ack":0,"capture":"running","muted":false}"#,           // missing muteRev
            #"{"v":2,"t":"state","seq":1,"ack":0,"capture":"running","muted":false,"muteRev":"0"}"#, // wrong type muteRev
            #"{"v":2,"t":"bye","seq":1,"reason":"stop"} trailing"#,           // trailing garbage
            #"{"v":1,"t":"bye","seq":1,"reason":"stop"}"#,                    // old protocol version v1 rejected!
            #"{"v":3,"t":"bye","seq":1,"reason":"stop"}"#,                    // unknown future version rejected!
        ]
        for payload in badNumericPayloads {
            XCTAssertThrowsError(
                try codec.decode(Data(payload.utf8), direction: .initiatorToResponder),
                "Expected rejection for: \(payload)"
            )
        }

        // Wrong direction messages & bye reasons
        let stateData = try codec.encode(.state(seq: 1, ack: 0, capture: "running", muted: false, muteRev: 0), direction: .initiatorToResponder)
        XCTAssertThrowsError(try codec.decode(stateData, direction: .responderToInitiator)) { err in
            XCTAssertEqual(err as? ControlCodecError, .wrongDirection)
        }
        let healthData = try codec.encode(.health(seq: 1, ack: 0, rx: 0, selected: false, output: false), direction: .responderToInitiator)
        XCTAssertThrowsError(try codec.decode(healthData, direction: .initiatorToResponder)) { err in
            XCTAssertEqual(err as? ControlCodecError, .wrongDirection)
        }
        let pingData = try codec.encode(.ping(seq: 1, ns: 5), direction: .initiatorToResponder)
        XCTAssertThrowsError(try codec.decode(pingData, direction: .responderToInitiator))
        let pongData = try codec.encode(.pong(seq: 1, ns: 5), direction: .responderToInitiator)
        XCTAssertThrowsError(try codec.decode(pongData, direction: .initiatorToResponder))

        // Bye reasons are direction-specific: I("stop","close"), R("sleep","revoked","close")
        XCTAssertThrowsError(try codec.encode(.bye(seq: 1, reason: "sleep"), direction: .initiatorToResponder))
        XCTAssertThrowsError(try codec.encode(.bye(seq: 1, reason: "revoked"), direction: .initiatorToResponder))
        XCTAssertThrowsError(try codec.encode(.bye(seq: 1, reason: "stop"), direction: .responderToInitiator))
        _ = try codec.encode(.bye(seq: 1, reason: "close"), direction: .initiatorToResponder)
        _ = try codec.encode(.bye(seq: 1, reason: "close"), direction: .responderToInitiator)
        _ = try codec.encode(.bye(seq: 1, reason: "sleep"), direction: .responderToInitiator)
        _ = try codec.encode(.bye(seq: 1, reason: "revoked"), direction: .responderToInitiator)
    }

    func testControlChannelStateDropsStaleSeqAndRejectsFutureAck() throws {
        var iState = ControlChannelState(localDirection: .initiatorToResponder, allowTestMessages: true)
        var rState = ControlChannelState(localDirection: .responderToInitiator, allowTestMessages: true)

        let (_, s1) = try iState.encodeOutgoingState(capture: "running", muted: false, muteRev: 0)
        let (_, s2) = try iState.encodeOutgoingState(capture: "running", muted: true, muteRev: 1)

        XCTAssertEqual(try rState.receive(s2), .accepted(.state(seq: 2, ack: 0, capture: "running", muted: true, muteRev: 1)))
        // Stale seq 1 dropped
        XCTAssertEqual(try rState.receive(s1), .droppedStale(seq: 1))
        // Duplicate seq 2 dropped
        XCTAssertEqual(try rState.receive(s2), .droppedStale(seq: 2))

        // Responder health echoes ack = 2
        let (h1Msg, h1Data) = try rState.encodeOutgoingHealth(rx: 5, selected: true, output: true)
        XCTAssertEqual(h1Msg, .health(seq: 1, ack: 2, rx: 5, selected: true, output: true))
        XCTAssertEqual(try iState.receive(h1Data), .accepted(h1Msg))

        // Future ack (ack = 99 when I only sent up to status seq 2) rejected!
        let badAck = Data(#"{"v":2,"t":"health","seq":2,"ack":99,"rx":6,"selected":true,"output":true}"#.utf8)
        XCTAssertThrowsError(try iState.receive(badAck)) { err in
            XCTAssertEqual(err as? ControlCodecError, .futureAck(ack: 99, maxExpected: 2))
        }

        // Duplicate key with escaped equivalent name or extra whitespace still rejected
        let escapedDup = Data(#"{"v":2,"t":"bye","seq":1,"reason":"stop","re\u0061son":"close"}"#.utf8)
        XCTAssertThrowsError(try ControlCodec().decode(escapedDup, direction: .initiatorToResponder)) { err in
            XCTAssertEqual(err as? ControlCodecError, .duplicateKey("reason"))
        }
    }

    func testFailedEncodingDoesNotConsumeSequenceNumbers() throws {
        var iState = ControlChannelState(localDirection: .initiatorToResponder, allowTestMessages: false)
        XCTAssertThrowsError(try iState.encodeOutgoingState(capture: "notAValidState", muted: false)) { err in
            XCTAssertEqual(err as? ControlCodecError, .invalidCaptureState("notAValidState"))
        }
        XCTAssertEqual(iState.lastSentSeq, 0)
        XCTAssertEqual(iState.lastSentStatusSeq, 0)

        XCTAssertThrowsError(try iState.encodeOutgoingBye(reason: "sleep")) { err in
            XCTAssertEqual(err as? ControlCodecError, .invalidByeReason("sleep"))
        }
        XCTAssertEqual(iState.lastSentSeq, 0)

        XCTAssertThrowsError(try iState.encodeOutgoingPing(ns: 123)) { err in
            XCTAssertEqual(err as? ControlCodecError, .testMessagesDisabled)
        }
        XCTAssertEqual(iState.lastSentSeq, 0)

        let (firstState, _) = try iState.encodeOutgoingState(capture: "running", muted: false, muteRev: 0)
        XCTAssertEqual(firstState, .state(seq: 1, ack: 0, capture: "running", muted: false, muteRev: 0))
        XCTAssertEqual(iState.lastSentSeq, 1)
        XCTAssertEqual(iState.lastSentStatusSeq, 1)

        var rState = ControlChannelState(localDirection: .responderToInitiator, allowTestMessages: false)
        XCTAssertThrowsError(try rState.encodeOutgoingBye(reason: "stop")) { err in
            XCTAssertEqual(err as? ControlCodecError, .invalidByeReason("stop"))
        }
        XCTAssertEqual(rState.lastSentSeq, 0)

        XCTAssertThrowsError(try rState.encodeOutgoingPong(ns: 456)) { err in
            XCTAssertEqual(err as? ControlCodecError, .testMessagesDisabled)
        }
        XCTAssertEqual(rState.lastSentSeq, 0)

        let (firstHealth, _) = try rState.encodeOutgoingHealth(rx: 0, selected: false, output: false)
        XCTAssertEqual(firstHealth, .health(seq: 1, ack: 0, rx: 0, selected: false, output: false))
        XCTAssertEqual(rState.lastSentSeq, 1)
        XCTAssertEqual(rState.lastSentStatusSeq, 1)
    }

    func testProtocolV2MuteRequestAndStrictUnknownTypeAndV1Rejection() throws {
        let codec = ControlCodec(allowTestMessages: false)

        // Exact v2 wire JSON round-trip (R -> I only) with muteRev.
        let muteTrueJSON = #"{"v":2,"t":"mute","seq":3,"id":1,"muted":true,"muteRev":7}"#
        let muteTrueMsg = Control.muteRequest(seq: 3, id: 1, muted: true, muteRev: 7)
        XCTAssertEqual(try codec.encode(muteTrueMsg, direction: .responderToInitiator), Data(muteTrueJSON.utf8))
        XCTAssertEqual(try codec.decode(Data(muteTrueJSON.utf8), direction: .responderToInitiator), muteTrueMsg)

        let muteFalseJSON = #"{"v":2,"t":"mute","seq":4,"id":2,"muted":false,"muteRev":8}"#
        let muteFalseMsg = Control.muteRequest(seq: 4, id: 2, muted: false, muteRev: 8)
        XCTAssertEqual(try codec.encode(muteFalseMsg, direction: .responderToInitiator), Data(muteFalseJSON.utf8))
        XCTAssertEqual(try codec.decode(Data(muteFalseJSON.utf8), direction: .responderToInitiator), muteFalseMsg)

        // Wrong direction rejected (I -> R).
        XCTAssertThrowsError(try codec.encode(muteTrueMsg, direction: .initiatorToResponder)) { err in
            XCTAssertEqual(err as? ControlCodecError, .wrongDirection)
        }
        XCTAssertThrowsError(try codec.decode(Data(muteTrueJSON.utf8), direction: .initiatorToResponder)) { err in
            XCTAssertEqual(err as? ControlCodecError, .wrongDirection)
        }

        // Invalid id == 0, seq == 0, wrong types, extra/missing fields rejected.
        XCTAssertThrowsError(try codec.encode(.muteRequest(seq: 1, id: 0, muted: true, muteRev: 0), direction: .responderToInitiator)) { err in
            XCTAssertEqual(err as? ControlCodecError, .invalidRequestID)
        }
        XCTAssertThrowsError(try codec.decode(Data(#"{"v":2,"t":"mute","seq":1,"id":0,"muted":true,"muteRev":0}"#.utf8), direction: .responderToInitiator)) { err in
            XCTAssertEqual(err as? ControlCodecError, .invalidRequestID)
        }
        XCTAssertThrowsError(try codec.decode(Data(#"{"v":2,"t":"mute","seq":0,"id":1,"muted":true,"muteRev":0}"#.utf8), direction: .responderToInitiator)) { err in
            XCTAssertEqual(err as? ControlCodecError, .invalidSequenceNumber)
        }
        XCTAssertThrowsError(try codec.decode(Data(#"{"v":2,"t":"mute","seq":1,"id":1,"muted":true}"#.utf8), direction: .responderToInitiator)) { err in
            XCTAssertEqual(err as? ControlCodecError, .missingOrExtraFields)
        }
        XCTAssertThrowsError(try codec.decode(Data(#"{"v":2,"t":"mute","seq":1,"id":1,"muted":true,"muteRev":0,"extra":1}"#.utf8), direction: .responderToInitiator)) { err in
            XCTAssertEqual(err as? ControlCodecError, .missingOrExtraFields)
        }
        XCTAssertThrowsError(try codec.decode(Data(#"{"v":2,"t":"mute","seq":1,"id":"1","muted":true,"muteRev":0}"#.utf8), direction: .responderToInitiator)) { err in
            XCTAssertEqual(err as? ControlCodecError, .invalidFieldType("id"))
        }
        XCTAssertThrowsError(try codec.decode(Data(#"{"v":2,"t":"mute","seq":1,"id":1,"muted":1,"muteRev":0}"#.utf8), direction: .responderToInitiator)) { err in
            XCTAssertEqual(err as? ControlCodecError, .invalidFieldType("muted"))
        }
        XCTAssertThrowsError(try codec.decode(Data(#"{"v":2,"t":"mute","seq":1,"id":1,"muted":true,"muteRev":"0"}"#.utf8), direction: .responderToInitiator)) { err in
            XCTAssertEqual(err as? ControlCodecError, .invalidFieldType("muteRev"))
        }

        // ControlChannelState encodes outgoing muteRequest without advancing lastSentStatusSeq.
        var rState = ControlChannelState(localDirection: .responderToInitiator)
        var iState = ControlChannelState(localDirection: .initiatorToResponder)

        XCTAssertThrowsError(try rState.encodeOutgoingMuteRequest(id: 0, muted: true, muteRev: 0)) { err in
            XCTAssertEqual(err as? ControlCodecError, .invalidRequestID)
        }
        XCTAssertEqual(rState.lastSentSeq, 0)

        let (h1, h1Data) = try rState.encodeOutgoingHealth(rx: 10, selected: true, output: true)
        XCTAssertEqual(rState.lastSentSeq, 1)
        XCTAssertEqual(rState.lastSentStatusSeq, 1)
        XCTAssertEqual(try iState.receive(h1Data), .accepted(h1))

        let (m1, m1Data) = try rState.encodeOutgoingMuteRequest(id: 1, muted: true, muteRev: 5)
        XCTAssertEqual(m1, .muteRequest(seq: 2, id: 1, muted: true, muteRev: 5))
        XCTAssertEqual(rState.lastSentSeq, 2)
        XCTAssertEqual(rState.lastSentStatusSeq, 1, "muteRequest is non-status and must not change lastSentStatusSeq")
        XCTAssertEqual(try iState.receive(m1Data), .accepted(m1))
        XCTAssertEqual(iState.lastReceivedSeq, 2)
        XCTAssertEqual(iState.lastReceivedStatusSeq, 1)

        // No per-feature negotiation — strict schema rejects unknown types AND v1 frames!
        let unknownFuture = Data(#"{"v":2,"t":"gainBoost","seq":3,"db":6,"enabled":true}"#.utf8)
        XCTAssertThrowsError(try iState.receive(unknownFuture)) { err in
            XCTAssertEqual(err as? ControlCodecError, .unknownType("gainBoost"))
        }
        let oldV1State = Data(#"{"v":1,"t":"state","seq":1,"ack":0,"capture":"running","muted":false}"#.utf8)
        XCTAssertThrowsError(try rState.receive(oldV1State)) { err in
            XCTAssertEqual(err as? ControlCodecError, .unsupportedVersion(1))
        }
        let oldV1Health = Data(#"{"v":1,"t":"health","seq":1,"ack":0,"rx":0,"selected":false,"output":false}"#.utf8)
        XCTAssertThrowsError(try iState.receive(oldV1Health)) { err in
            XCTAssertEqual(err as? ControlCodecError, .unsupportedVersion(1))
        }
    }
}
