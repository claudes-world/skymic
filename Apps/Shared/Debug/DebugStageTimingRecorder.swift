// SPDX-License-Identifier: MIT

#if DEBUG
import Darwin
import Foundation
import os

// MARK: - DEBUG-Only Host-Clock Per-Stage Timing Recorder
// Excluded from Release builds as a whole file in `project.yml`.

public struct SenderStageTimingSnapshot: Sendable {
    public var epoch: UInt64 = 0
    public var linkID: UUID?
    public var sessionID: UUID?
    public var startAcceptedHostNs: UInt64?
    public var captureRunningHostNs: UInt64?
    public var openBeginHostNs: UInt64?
    public var tcpConnectedHostNs: UInt64?
    public var challengeVerifiedHostNs: UInt64?
    public var offerReadyHostNs: UInt64?
    public var negotiateBeginHostNs: UInt64?
    public var answerReceivedHostNs: UInt64?
    public var answerAppliedHostNs: UInt64?
    public var verifiedHostNs: UInt64?
    public var channelOpenHostNs: UInt64?
    public var gateOpenHostNs: UInt64?
    public var firstSelectedHealthAcceptedHostNs: UInt64?
    public var firstUISendingAppliedHostNs: UInt64?

    public func toDictionary() -> [String: Any] {
        var d: [String: Any] = ["epoch": epoch]
        if let linkID { d["linkID"] = linkID.uuidString }
        if let sessionID { d["sessionID"] = sessionID.uuidString }
        if let v = startAcceptedHostNs { d["startAcceptedHostNs"] = v }
        if let v = captureRunningHostNs { d["captureRunningHostNs"] = v }
        if let v = openBeginHostNs { d["openBeginHostNs"] = v }
        if let v = tcpConnectedHostNs { d["tcpConnectedHostNs"] = v }
        if let v = challengeVerifiedHostNs { d["challengeVerifiedHostNs"] = v }
        if let v = offerReadyHostNs { d["offerReadyHostNs"] = v }
        if let v = negotiateBeginHostNs { d["negotiateBeginHostNs"] = v }
        if let v = answerReceivedHostNs { d["answerReceivedHostNs"] = v }
        if let v = answerAppliedHostNs { d["answerAppliedHostNs"] = v }
        if let v = verifiedHostNs { d["verifiedHostNs"] = v }
        if let v = channelOpenHostNs { d["channelOpenHostNs"] = v }
        if let v = gateOpenHostNs { d["gateOpenHostNs"] = v }
        if let v = firstSelectedHealthAcceptedHostNs { d["firstSelectedHealthAcceptedHostNs"] = v }
        if let v = firstUISendingAppliedHostNs { d["firstUISendingAppliedHostNs"] = v }
        return d
    }
}

public struct SenderRevokeTimingSnapshot: Sendable {
    public var lastGateClosedHostNs: UInt64?
    public var lastCaptureStoppedHostNs: UInt64?
    public var lastCredentialRevokedHostNs: UInt64?
    /// Host-monotonic (`CLOCK_UPTIME_RAW`) timestamp of the last microphone PCM buffer
    /// delivered past the open gate into WebRTC's capture adapter (distinct from RTP transmission).
    public var lastDeliveredMicPCMHostNs: UInt64?

    public func toDictionary() -> [String: Any] {
        var d: [String: Any] = [:]
        if let v = lastGateClosedHostNs { d["lastGateClosedHostNs"] = v }
        if let v = lastCaptureStoppedHostNs { d["lastCaptureStoppedHostNs"] = v }
        if let v = lastCredentialRevokedHostNs { d["lastCredentialRevokedHostNs"] = v }
        if let v = lastDeliveredMicPCMHostNs { d["lastDeliveredMicPCMHostNs"] = v }
        return d
    }
}

public struct DebugLiveLinkOutboundMetrics: Equatable, Sendable {
    public let pcmDeliveredCallbacks: Int64
    public let pcmDeliveredFrames: Int64
    public let rtpPacketsSent: UInt64

    public init(pcmDeliveredCallbacks: Int64, pcmDeliveredFrames: Int64, rtpPacketsSent: UInt64) {
        self.pcmDeliveredCallbacks = pcmDeliveredCallbacks
        self.pcmDeliveredFrames = pcmDeliveredFrames
        self.rtpPacketsSent = rtpPacketsSent
    }
}

/// Independent per-link outbound accounting retained through teardown.
/// Keeps PCM delivery counters (adapter -> WebRTC) strictly separate from outbound RTP packet counters.
public struct DebugLinkOutboundAccounting: Equatable, Sendable {
    public let linkID: UUID
    public let pcmDeliveredCallbacks: Int64
    public let pcmDeliveredFrames: Int64
    public let rtpPacketsSent: UInt64
    public let disposed: Bool
    public let teardownComplete: Bool
    public let linkDeallocated: Bool

    public init(
        linkID: UUID,
        pcmDeliveredCallbacks: Int64,
        pcmDeliveredFrames: Int64,
        rtpPacketsSent: UInt64,
        disposed: Bool,
        teardownComplete: Bool,
        linkDeallocated: Bool
    ) {
        self.linkID = linkID
        self.pcmDeliveredCallbacks = pcmDeliveredCallbacks
        self.pcmDeliveredFrames = pcmDeliveredFrames
        self.rtpPacketsSent = rtpPacketsSent
        self.disposed = disposed
        self.teardownComplete = teardownComplete
        self.linkDeallocated = linkDeallocated
    }

    public func toDictionary() -> [String: Any] {
        [
            "linkID": linkID.uuidString,
            "pcmDeliveredCallbacks": pcmDeliveredCallbacks,
            "pcmDeliveredFrames": pcmDeliveredFrames,
            "rtpPacketsSent": rtpPacketsSent,
            "disposed": disposed,
            "teardownComplete": teardownComplete,
            "linkDeallocated": linkDeallocated,
        ]
    }
}

public struct ReceiverStageTimingSnapshot: Sendable {
    public var linkID: UUID
    public var sessionID: UUID
    public var offerReceivedHostNs: UInt64?
    public var answerCommittedHostNs: UInt64?
    public var verifiedHostNs: UInt64?
    public var channelOpenHostNs: UInt64?
    public var firstVerifiedPacketsEventHostNs: UInt64?
    public var routeInstalledHostNs: UInt64?
    public var routeGeneration: UInt64?
    public var outputAlreadyRunningAtRoute: Bool = false
    public var outputRunningHostNs: UInt64?
    public var firstNonSilentPullHostNs: UInt64?

    public init(linkID: UUID, sessionID: UUID) {
        self.linkID = linkID
        self.sessionID = sessionID
    }

    public func toDictionary() -> [String: Any] {
        var d: [String: Any] = [
            "linkID": linkID.uuidString,
            "sessionID": sessionID.uuidString,
            "outputAlreadyRunningAtRoute": outputAlreadyRunningAtRoute,
        ]
        if let v = offerReceivedHostNs { d["offerReceivedHostNs"] = v }
        if let v = answerCommittedHostNs { d["answerCommittedHostNs"] = v }
        if let v = verifiedHostNs { d["verifiedHostNs"] = v }
        if let v = channelOpenHostNs { d["channelOpenHostNs"] = v }
        if let v = firstVerifiedPacketsEventHostNs { d["firstVerifiedPacketsEventHostNs"] = v }
        if let v = routeInstalledHostNs { d["routeInstalledHostNs"] = v }
        if let v = routeGeneration { d["routeGeneration"] = v }
        if let v = outputRunningHostNs { d["outputRunningHostNs"] = v }
        if let v = firstNonSilentPullHostNs { d["firstNonSilentPullHostNs"] = v }
        return d
    }
}

public struct ReceiverRevokeTimingSnapshot: Sendable {
    public var lastRouteDetachedHostNs: UInt64?
    public var lastOutputStopRequestedHostNs: UInt64?
    public var lastOutputStoppedHostNs: UInt64?
    public var lastRevokeRequestedHostNs: UInt64?

    public func toDictionary() -> [String: Any] {
        var d: [String: Any] = [:]
        if let v = lastRouteDetachedHostNs { d["lastRouteDetachedHostNs"] = v }
        if let v = lastOutputStopRequestedHostNs { d["lastOutputStopRequestedHostNs"] = v }
        if let v = lastOutputStoppedHostNs { d["lastOutputStoppedHostNs"] = v }
        if let v = lastRevokeRequestedHostNs { d["lastRevokeRequestedHostNs"] = v }
        return d
    }
}

public enum DebugHostClock {
    @inline(__always)
    public static func nowNs() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }
}
#endif
