// SPDX-License-Identifier: MIT

import Foundation

public struct LinkBoundary: Equatable, Sendable {
    public var localAddress, remoteAddress: String
    public var localInterfaceIndex: UInt32
    public init(local: String, remote: String, index: UInt32) {
        localAddress = local
        remoteAddress = remote
        localInterfaceIndex = index
    }
}

public enum SignalFailure: Error, Equatable, Sendable {
    case plainBusy, plainVersion, notRecognised, badTag, malformed, timeout
    case busy, noCandidate, unavailable, cancelled, internalError, boundaryViolation
}

public enum Control: Equatable, Sendable {
    case state(seq: UInt64, ack: UInt64, capture: String, muted: Bool, muteRev: UInt64)
    case health(seq: UInt64, ack: UInt64, rx: UInt64, selected: Bool, output: Bool)
    case muteRequest(seq: UInt64, id: UInt64, muted: Bool, muteRev: UInt64)
    case bye(seq: UInt64, reason: String)
    case ping(seq: UInt64, ns: UInt64), pong(seq: UInt64, ns: UInt64)
}

public enum ListenerState: Equatable, Sendable {
    case stopped, listening(address: String, index: UInt32, port: UInt16)
    case unavailable(String), portInUse(UInt16)
}

public enum Reply: Equatable, Sendable {
    case answer(Data), busy, noCandidate, internalError, notRecognised, close
}
