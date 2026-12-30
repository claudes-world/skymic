// SPDX-License-Identifier: MIT

import Foundation
import MicLinkRTC

/// Tracks whether a WebRTC selected-candidate-pair round-trip reading's underlying response count
/// has remained unchanged past `staleThresholdMs`, separating response-count age from report age
/// without making claims about causes.
public struct RTTFreshnessTracker: Sendable {
    public static let staleThresholdMs: UInt64 = 10_000

    private var trackedLinkID: UUID?
    private var selectedPairKey: String?
    private var lastResponsesReceived: UInt64?
    private var lastResponseChangedMs: UInt64?

    public init() {}

    public mutating func observe(
        linkID: UUID,
        stats: RTCStatisticsSnapshot?,
        nowMs: UInt64
    ) -> (isOld: Bool, responseAgeMs: UInt64?) {
        guard let stats, let pair = stats.transport?.selectedPair else {
            return observe(linkID: linkID, rttSource: stats?.rttSource ?? .none, pairKey: nil, responsesReceived: nil, nowMs: nowMs)
        }
        let pairKey = "\(pair.localAddress):\(pair.localPort)->\(pair.remoteAddress):\(pair.remotePort)"
        return observe(
            linkID: linkID,
            rttSource: stats.rttSource,
            pairKey: pairKey,
            responsesReceived: pair.responsesReceived,
            nowMs: nowMs
        )
    }

    public mutating func observe(
        linkID: UUID,
        rttSource: RTCRTTSource,
        pairKey: String?,
        responsesReceived: UInt64?,
        nowMs: UInt64
    ) -> (isOld: Bool, responseAgeMs: UInt64?) {
        if trackedLinkID != linkID {
            trackedLinkID = linkID
            selectedPairKey = nil
            lastResponsesReceived = nil
            lastResponseChangedMs = nil
        }
        guard rttSource == .selectedCandidatePair, let pairKey else {
            return (false, nil)
        }
        if selectedPairKey != pairKey || responsesReceived != lastResponsesReceived || lastResponseChangedMs == nil {
            selectedPairKey = pairKey
            lastResponsesReceived = responsesReceived
            lastResponseChangedMs = nowMs
        }
        guard let changedMs = lastResponseChangedMs, nowMs >= changedMs else {
            return (false, 0)
        }
        let ageMs = nowMs - changedMs
        return (ageMs >= Self.staleThresholdMs, ageMs)
    }

    public mutating func reset() {
        trackedLinkID = nil
        selectedPairKey = nil
        lastResponsesReceived = nil
        lastResponseChangedMs = nil
    }
}
