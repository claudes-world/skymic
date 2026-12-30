// SPDX-License-Identifier: MIT

import Darwin
import Foundation
import LiveKitWebRTC
import MicLinkCore

/// Identifies which WebRTC statistics record supplied `RTCStatisticsSnapshot.roundTripTimeMs`.
public enum RTCRTTSource: String, Equatable, Sendable {
    case selectedCandidatePair = "selected_candidate_pair"
    case remoteInboundRTP = "remote_inbound_rtp"
    case none = "none"
}

/// Negotiated audio codec readback from WebRTC statistics
public struct NegotiatedAudioCodec: Equatable, Sendable {
    public let mimeType: String
    public let payloadType: Int?
    public let clockRate: Int?
    public let channels: Int?
    public let sdpFmtpLine: String?
    public let negotiatedPtimeMs: Int?
    public let targetBitrateBps: Double?
    public let measuredPacketTimeMs: Double?
    public let measuredBitrateBps: Double?

    public init(
        mimeType: String,
        payloadType: Int?,
        clockRate: Int?,
        channels: Int?,
        sdpFmtpLine: String?,
        negotiatedPtimeMs: Int?,
        targetBitrateBps: Double?,
        measuredPacketTimeMs: Double?,
        measuredBitrateBps: Double?
    ) {
        self.mimeType = mimeType
        self.payloadType = payloadType
        self.clockRate = clockRate
        self.channels = channels
        self.sdpFmtpLine = sdpFmtpLine
        self.negotiatedPtimeMs = negotiatedPtimeMs
        self.targetBitrateBps = targetBitrateBps
        self.measuredPacketTimeMs = measuredPacketTimeMs
        self.measuredBitrateBps = measuredBitrateBps
    }

    private static let allowedDiagnosticCodecs: Set<String> = [
        "audio/opus",
        "audio/pcmu",
        "audio/pcma",
        "audio/g722",
        "audio/l16",
        "audio/cn",
        "audio/telephone-event",
    ]

    /// True once sufficient media samples exist to report positive measured packet time and bitrate.
    public var hasMeasuredMedia: Bool {
        guard let ptime = measuredPacketTimeMs,
              let bitrate = measuredBitrateBps else {
            return false
        }
        return ptime.isFinite && ptime > 0 && bitrate.isFinite && bitrate > 0
    }

    /// Safe allowlisted diagnostic summary (never includes raw `sdpFmtpLine`, SDP, keys, or audio,
    /// and never disguises configured ptime or target bitrate as measured values).
    public var diagnosticSummary: String {
        let normalizedCodec = mimeType.lowercased()
        let safeCodec = Self.allowedDiagnosticCodecs.contains(normalizedCodec) ? normalizedCodec : "audio/other"
        let rateStr = clockRate.map { "\($0)Hz" } ?? "unavailable"
        let chStr = channels.map { "\($0)" } ?? "unavailable"
        let measuredPtimeStr: String
        if let measured = measuredPacketTimeMs, measured.isFinite, measured > 0 {
            measuredPtimeStr = String(format: "%.1fms", measured)
        } else {
            measuredPtimeStr = "unavailable"
        }
        let measuredBitrateStr: String
        if let measured = measuredBitrateBps, measured.isFinite, measured > 0 {
            measuredBitrateStr = String(format: "%.1fkbps", measured / 1000.0)
        } else {
            measuredBitrateStr = "unavailable"
        }
        return "codec=\(safeCodec) rate=\(rateStr) channels=\(chStr) measuredPtime=\(measuredPtimeStr) measuredBitrate=\(measuredBitrateStr)"
    }
}

/// Role-specific selected candidate pair validation policy.
public struct CandidatePairPolicy: Equatable, Sendable {
    public let role: RTCLinkRole
    public let boundary: LinkBoundary
    /// Exact local candidate port(s) from the authenticated Offer (sender) or Answer (receiver).
    public let expectedLocalPorts: Set<UInt16>
    /// Exact remote candidate port(s) from the authenticated Answer (sender) or Offer (receiver).
    public let expectedRemotePorts: Set<UInt16>

    public init(
        role: RTCLinkRole,
        boundary: LinkBoundary,
        expectedLocalPorts: Set<UInt16>,
        expectedRemotePorts: Set<UInt16>
    ) {
        self.role = role
        self.boundary = boundary
        self.expectedLocalPorts = expectedLocalPorts
        self.expectedRemotePorts = expectedRemotePorts
    }
}

/// Active candidate pair reported by WebRTC statistics.
public struct SelectedCandidatePairSnapshot: Equatable, Sendable {
    public let localAddress: String
    public let localPort: UInt16
    public let localProtocol: String
    public let localCandidateType: String
    public let localNetworkType: String?
    public let remoteAddress: String
    public let remotePort: UInt16
    public let remoteProtocol: String
    public let remoteCandidateType: String
    public let state: String?
    public let nominated: Bool
    public let currentRoundTripTimeMs: Double?
    public let totalRoundTripTimeMs: Double?
    public let responsesReceived: UInt64?
    public let requestsSent: UInt64?
    public let lastPacketReceivedTimestampMs: Double?
    public let lastPacketSentTimestampMs: Double?
    public let statTimestampUs: Double?

    public init(
        localAddress: String,
        localPort: UInt16,
        localProtocol: String,
        localCandidateType: String,
        localNetworkType: String?,
        remoteAddress: String,
        remotePort: UInt16,
        remoteProtocol: String,
        remoteCandidateType: String,
        state: String?,
        nominated: Bool,
        currentRoundTripTimeMs: Double?,
        totalRoundTripTimeMs: Double? = nil,
        responsesReceived: UInt64? = nil,
        requestsSent: UInt64? = nil,
        lastPacketReceivedTimestampMs: Double? = nil,
        lastPacketSentTimestampMs: Double? = nil,
        statTimestampUs: Double? = nil
    ) {
        self.localAddress = localAddress
        self.localPort = localPort
        self.localProtocol = localProtocol
        self.localCandidateType = localCandidateType
        self.localNetworkType = localNetworkType
        self.remoteAddress = remoteAddress
        self.remotePort = remotePort
        self.remoteProtocol = remoteProtocol
        self.remoteCandidateType = remoteCandidateType
        self.state = state
        self.nominated = nominated
        self.currentRoundTripTimeMs = currentRoundTripTimeMs
        self.totalRoundTripTimeMs = totalRoundTripTimeMs
        self.responsesReceived = responsesReceived
        self.requestsSent = requestsSent
        self.lastPacketReceivedTimestampMs = lastPacketReceivedTimestampMs
        self.lastPacketSentTimestampMs = lastPacketSentTimestampMs
        self.statTimestampUs = statTimestampUs
    }

    /// True iff `address` is WebRTC's redacted representation for a `prflx` remote candidate
    /// (`""` in `LKRTCStatisticsReport`, `"redacted-ip.invalid"` in `didChangeLocalCandidate`).
    public static func isRedactedAddress(_ address: String) -> Bool {
        address.isEmpty || address.lowercased() == "redacted-ip.invalid"
    }

    public var isSucceeded: Bool {
        state == "succeeded"
    }

    /// Strict host-to-host boundary match (used by sender and baseline assertions).
    public func matches(boundary: LinkBoundary) -> Bool {
        localProtocol == "udp"
            && remoteProtocol == "udp"
            && localCandidateType == "host"
            && remoteCandidateType == "host"
            && IPv4Address.isCanonical(localAddress)
            && IPv4Address.isCanonical(remoteAddress)
            && localAddress == boundary.localAddress
            && remoteAddress == boundary.remoteAddress
            && localPort != 0
            && remotePort != 0
    }

    /// Positive host-to-host authorization predicate (legacy convenience without port sets).
    public func isAuthorized(for boundary: LinkBoundary) -> Bool {
        isSucceeded && matches(boundary: boundary)
    }

    /// Returns `true` iff this selected pair violates `policy` and MUST close the link immediately.
    ///
    /// - Local candidate (both roles): MUST be `host`/`udp`, canonical IPv4 equal to `boundary.localAddress`,
    ///   non-zero port, and matching `expectedLocalPorts` whenever known (non-empty).
    /// - Remote candidate on **sender**: MUST be `host`/`udp`, canonical IPv4
    ///   equal to `boundary.remoteAddress` (never `prflx`, never redacted), non-zero port, and matching
    ///   `expectedRemotePorts` whenever known.
    /// - Remote candidate on **receiver**: MUST be `udp`, non-zero port matching
    ///   `expectedRemotePorts` whenever known, AND either:
    ///   - `prflx` with a redacted address (`""` or `"redacted-ip.invalid"`) OR an address equal to
    ///     `boundary.remoteAddress`, OR
    ///   - `host` with exact canonical IPv4 equal to `boundary.remoteAddress`.
    ///   Everything else violates the policy and closes immediately.
    public func violates(policy: CandidatePairPolicy) -> Bool {
        guard localProtocol == "udp",
              remoteProtocol == "udp",
              localCandidateType == "host",
              IPv4Address.isCanonical(localAddress),
              localAddress == policy.boundary.localAddress,
              localPort != 0,
              remotePort != 0 else {
            return true
        }

        if !policy.expectedLocalPorts.isEmpty && !policy.expectedLocalPorts.contains(localPort) {
            return true
        }
        if !policy.expectedRemotePorts.isEmpty && !policy.expectedRemotePorts.contains(remotePort) {
            return true
        }

        switch policy.role {
        case .sender:
            guard remoteCandidateType == "host",
                  IPv4Address.isCanonical(remoteAddress),
                  remoteAddress == policy.boundary.remoteAddress else {
                return true
            }
            return false

        case .receiver:
            if remoteCandidateType == "host" {
                guard IPv4Address.isCanonical(remoteAddress),
                      remoteAddress == policy.boundary.remoteAddress else {
                    return true
                }
                return false
            }
            if remoteCandidateType == "prflx" {
                if Self.isRedactedAddress(remoteAddress) {
                    return false
                }
                guard IPv4Address.isCanonical(remoteAddress),
                      remoteAddress == policy.boundary.remoteAddress else {
                    return true
                }
                return false
            }
            return true
        }
    }

    /// Positive role-specific authorization predicate: requires `state == "succeeded"`,
    /// known (non-empty) authenticated local and remote port sets, and zero policy violations.
    public func isAuthorized(for policy: CandidatePairPolicy) -> Bool {
        guard isSucceeded,
              !policy.expectedLocalPorts.isEmpty,
              !policy.expectedRemotePorts.isEmpty else {
            return false
        }
        return !violates(policy: policy)
    }
}

/// DTLS/ICE transport statistics snapshot.
public struct TransportStatsSnapshot: Equatable, Sendable {
    public let dtlsState: String?
    public let iceState: String?
    public let srtpCipher: String?
    public let tlsVersion: String?
    public let localCertificateFingerprint: String?
    public let remoteCertificateFingerprint: String?
    public let selectedPair: SelectedCandidatePairSnapshot?
    public let bytesSent: UInt64
    public let bytesReceived: UInt64

    public var isDTLSConnected: Bool {
        dtlsState == "connected"
    }

    public var isICEConnected: Bool {
        iceState == "connected" || iceState == "completed"
    }
}

/// Inbound audio RTP statistics (Mac receiver).
public struct AudioInboundStats: Equatable, Sendable {
    /// Cumulative newly received authenticated audio RTP packets (`packetsReceived`).
    public let packetsReceived: UInt64
    public let packetsLost: Int64
    public let packetsDiscarded: UInt64
    public let bytesReceived: UInt64
    public let jitterMs: Double?
    public let jitterBufferDelaySeconds: Double
    public let jitterBufferEmittedCount: UInt64
    public let jitterBufferTargetDelaySeconds: Double
    public let jitterBufferMinimumDelaySeconds: Double
    public let concealedSamples: UInt64
    public let silentConcealedSamples: UInt64
    public let totalSamplesReceived: UInt64
    public let totalSamplesDurationSeconds: Double
    public let fecPacketsReceived: UInt64
    public let fecPacketsDiscarded: UInt64
    public let audioLevel: Double?
    public let codecID: String?

    public var averageJitterBufferDelayMs: Double? {
        guard jitterBufferEmittedCount > 0 else { return nil }
        return (jitterBufferDelaySeconds / Double(jitterBufferEmittedCount)) * 1000.0
    }
}

/// Outbound audio RTP statistics (iPad sender).
public struct AudioOutboundStats: Equatable, Sendable {
    public let packetsSent: UInt64
    public let bytesSent: UInt64
    public let targetBitrateBps: Double?
    public let active: Bool
    public let codecID: String?
}

/// Complete typed snapshot parsed from `LKRTCStatisticsReport`.
public struct RTCStatisticsSnapshot: Equatable, Sendable {
    public let timestampUs: Double
    public let inboundAudio: AudioInboundStats?
    public let outboundAudio: AudioOutboundStats?
    public let negotiatedCodec: NegotiatedAudioCodec?
    public let transport: TransportStatsSnapshot?
    public let roundTripTimeMs: Double?
    public let rttSource: RTCRTTSource
    public let selectedPairCurrentRTTMs: Double?
    public let remoteInboundRTTMs: Double?
    public let remoteInboundTimestampUs: Double?
    public let capturedHostNs: UInt64
    public let jitterMs: Double?
    public let remotePacketsLost: Int64?
    public let remoteFractionLost: Double?

    public init(
        timestampUs: Double,
        inboundAudio: AudioInboundStats?,
        outboundAudio: AudioOutboundStats?,
        negotiatedCodec: NegotiatedAudioCodec?,
        transport: TransportStatsSnapshot?,
        roundTripTimeMs: Double?,
        jitterMs: Double?,
        remotePacketsLost: Int64?,
        remoteFractionLost: Double?,
        rttSource: RTCRTTSource? = nil,
        selectedPairCurrentRTTMs: Double? = nil,
        remoteInboundRTTMs: Double? = nil,
        remoteInboundTimestampUs: Double? = nil,
        capturedHostNs: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    ) {
        self.timestampUs = timestampUs
        self.inboundAudio = inboundAudio
        self.outboundAudio = outboundAudio
        self.negotiatedCodec = negotiatedCodec
        self.transport = transport
        self.roundTripTimeMs = roundTripTimeMs
        let pairRTT = selectedPairCurrentRTTMs ?? transport?.selectedPair?.currentRoundTripTimeMs
        self.selectedPairCurrentRTTMs = pairRTT
        self.remoteInboundRTTMs = remoteInboundRTTMs
        self.remoteInboundTimestampUs = remoteInboundTimestampUs
        if let rttSource {
            self.rttSource = rttSource
        } else if pairRTT != nil {
            self.rttSource = .selectedCandidatePair
        } else if remoteInboundRTTMs != nil || roundTripTimeMs != nil {
            self.rttSource = .remoteInboundRTP
        } else {
            self.rttSource = .none
        }
        self.capturedHostNs = capturedHostNs
        self.jitterMs = jitterMs
        self.remotePacketsLost = remotePacketsLost
        self.remoteFractionLost = remoteFractionLost
    }

    /// Age of this parsed snapshot relative to `nowHostNs` in milliseconds.
    public func ageMs(atHostNs nowHostNs: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) -> Double {
        guard nowHostNs >= capturedHostNs else { return 0 }
        return Double(nowHostNs - capturedHostNs) / 1_000_000.0
    }

    /// Actual authenticated audio RTP packets received (0 if none or sender-only).
    public var inboundAudioPacketsReceived: UInt64 {
        inboundAudio?.packetsReceived ?? 0
    }
}

/// Lightweight value representation for deterministic unit testing of `RTCStatisticsParser`.
internal enum RawRTCStatValue: Sendable {
    case string(String)
    case bool(Bool)
    case int64(Int64)
    case uint64(UInt64)
    case double(Double)

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var boolValue: Bool? {
        switch self {
        case .bool(let b): return b
        case .int64(let n): return n != 0
        case .uint64(let n): return n != 0
        case .double(let d): return d != 0
        case .string: return nil
        }
    }

    var intValue: Int? {
        switch self {
        case .int64(let n): return Int(exactly: n)
        case .uint64(let n): return Int(exactly: n)
        case .double(let d): return d.isFinite ? Int(d) : nil
        case .bool, .string: return nil
        }
    }

    var int64Value: Int64? {
        switch self {
        case .int64(let n): return n
        case .uint64(let n): return Int64(exactly: n)
        case .double(let d): return d.isFinite ? Int64(d) : nil
        case .bool, .string: return nil
        }
    }

    var uint64Value: UInt64? {
        switch self {
        case .uint64(let n): return n
        case .int64(let n): return n >= 0 ? UInt64(n) : nil
        case .double(let d): return (d.isFinite && d >= 0) ? UInt64(d) : nil
        case .bool, .string: return nil
        }
    }

    var uint16Value: UInt16? {
        guard let v = intValue, v >= 0 && v <= Int(UInt16.max) else { return nil }
        return UInt16(v)
    }

    var doubleValue: Double? {
        switch self {
        case .double(let d): return d
        case .int64(let n): return Double(n)
        case .uint64(let n): return Double(n)
        case .bool, .string: return nil
        }
    }

    static func fromObjC(_ raw: NSObject) -> RawRTCStatValue? {
        if let s = raw as? String {
            return .string(s)
        }
        if let num = raw as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            let objCType = String(cString: num.objCType)
            switch objCType {
            case "f", "d":
                return .double(num.doubleValue)
            case "C", "S", "I", "L", "Q":
                return .uint64(num.uint64Value)
            default:
                return .int64(num.int64Value)
            }
        }
        return nil
    }
}

internal struct RawRTCStatistic: Sendable {
    let id: String
    let type: String
    let timestampUs: Double?
    let values: [String: RawRTCStatValue]

    init(id: String, type: String, timestampUs: Double? = nil, values: [String: RawRTCStatValue]) {
        self.id = id
        self.type = type
        self.timestampUs = timestampUs
        self.values = values
    }
}

/// Parses `LKRTCStatisticsReport` into `RTCStatisticsSnapshot`.
public enum RTCStatisticsParser: Sendable {
    public static func parse(
        report: LKRTCStatisticsReport,
        previous: RTCStatisticsSnapshot? = nil,
        negotiatedPtimeMs: Int? = nil
    ) -> RTCStatisticsSnapshot {
        var records: [String: RawRTCStatistic] = [:]
        records.reserveCapacity(report.statistics.count)
        for (id, stat) in report.statistics {
            var converted: [String: RawRTCStatValue] = [:]
            converted.reserveCapacity(stat.values.count)
            for (k, v) in stat.values {
                if let parsed = RawRTCStatValue.fromObjC(v) {
                    converted[k] = parsed
                }
            }
            records[id] = RawRTCStatistic(id: stat.id, type: stat.type, timestampUs: stat.timestamp_us, values: converted)
        }
        return parse(
            timestampUs: report.timestamp_us,
            records: records,
            previous: previous,
            negotiatedPtimeMs: negotiatedPtimeMs
        )
    }

    internal static func parse(
        timestampUs: Double,
        records statsByID: [String: RawRTCStatistic],
        previous: RTCStatisticsSnapshot? = nil,
        negotiatedPtimeMs: Int? = nil
    ) -> RTCStatisticsSnapshot {
        var inboundStat: RawRTCStatistic?
        var outboundStat: RawRTCStatistic?
        var remoteInboundStat: RawRTCStatistic?
        var transportStat: RawRTCStatistic?

        for stat in statsByID.values {
            switch stat.type {
            case "inbound-rtp":
                if stringValue(stat, "kind") == "audio" || stringValue(stat, "mediaType") == "audio" {
                    inboundStat = stat
                }
            case "outbound-rtp":
                if stringValue(stat, "kind") == "audio" || stringValue(stat, "mediaType") == "audio" {
                    outboundStat = stat
                }
            case "remote-inbound-rtp":
                if stringValue(stat, "kind") == "audio" || stringValue(stat, "mediaType") == "audio" {
                    remoteInboundStat = stat
                }
            case "transport":
                if transportStat == nil || stringValue(stat, "dtlsState")?.lowercased() == "connected" {
                    transportStat = stat
                }
            default:
                break
            }
        }

        // Prefer the transport explicitly referenced by the active audio RTP stream if present.
        let rtpTransportStat: RawRTCStatistic? = (inboundStat ?? outboundStat)
            .flatMap { stringValue($0, "transportId") }
            .flatMap { statsByID[$0] }
            .flatMap { $0.type == "transport" ? $0 : nil }
        let effectiveTransportStat = rtpTransportStat ?? transportStat

        let inbound: AudioInboundStats? = inboundStat.map { st in
            AudioInboundStats(
                packetsReceived: uint64Value(st, "packetsReceived") ?? 0,
                packetsLost: int64Value(st, "packetsLost") ?? 0,
                packetsDiscarded: uint64Value(st, "packetsDiscarded") ?? 0,
                bytesReceived: uint64Value(st, "bytesReceived") ?? 0,
                jitterMs: doubleValue(st, "jitter").map { $0 * 1000.0 },
                jitterBufferDelaySeconds: doubleValue(st, "jitterBufferDelay") ?? 0,
                jitterBufferEmittedCount: uint64Value(st, "jitterBufferEmittedCount") ?? 0,
                jitterBufferTargetDelaySeconds: doubleValue(st, "jitterBufferTargetDelay") ?? 0,
                jitterBufferMinimumDelaySeconds: doubleValue(st, "jitterBufferMinimumDelay") ?? 0,
                concealedSamples: uint64Value(st, "concealedSamples") ?? 0,
                silentConcealedSamples: uint64Value(st, "silentConcealedSamples") ?? 0,
                totalSamplesReceived: uint64Value(st, "totalSamplesReceived") ?? 0,
                totalSamplesDurationSeconds: doubleValue(st, "totalSamplesDuration") ?? 0,
                fecPacketsReceived: uint64Value(st, "fecPacketsReceived") ?? 0,
                fecPacketsDiscarded: uint64Value(st, "fecPacketsDiscarded") ?? 0,
                audioLevel: doubleValue(st, "audioLevel"),
                codecID: stringValue(st, "codecId")
            )
        }

        let outbound: AudioOutboundStats? = outboundStat.map { st in
            AudioOutboundStats(
                packetsSent: uint64Value(st, "packetsSent") ?? 0,
                bytesSent: uint64Value(st, "bytesSent") ?? 0,
                targetBitrateBps: doubleValue(st, "targetBitrate"),
                active: boolValue(st, "active") ?? true,
                codecID: stringValue(st, "codecId")
            )
        }

        let transport: TransportStatsSnapshot? = parseTransport(
            transportStat: effectiveTransportStat,
            statsByID: statsByID
        )

        let codecID = inbound?.codecID ?? outbound?.codecID
        let codecStat: RawRTCStatistic? = codecID.flatMap { statsByID[$0] }
            ?? statsByID.values.first(where: {
                $0.type == "codec" && (stringValue($0, "mimeType")?.lowercased().hasPrefix("audio/") == true)
            })

        let negotiatedCodec: NegotiatedAudioCodec? = codecStat.map { st in
            let mimeType = stringValue(st, "mimeType") ?? "audio/unknown"
            let payloadType = intValue(st, "payloadType")
            let clockRate = intValue(st, "clockRate")
            let channels = intValue(st, "channels")
            let fmtp = stringValue(st, "sdpFmtpLine")

            // Estimate steady-state measured packet time from interval deltas when enough packets have flowed.
            var measuredPtimeMs: Double?
            let effectiveRate = Double(clockRate ?? 48_000)
            if let curIn = inbound, let prevIn = previous?.inboundAudio,
               let prevTs = previous?.timestampUs,
               timestampUs > prevTs,
               curIn.packetsReceived >= prevIn.packetsReceived + 5 {
                let dPkts = Double(curIn.packetsReceived - prevIn.packetsReceived)
                let curDecoded = curIn.totalSamplesReceived >= curIn.concealedSamples
                    ? (curIn.totalSamplesReceived - curIn.concealedSamples) : 0
                let prevDecoded = prevIn.totalSamplesReceived >= prevIn.concealedSamples
                    ? (prevIn.totalSamplesReceived - prevIn.concealedSamples) : 0
                if curDecoded > prevDecoded && effectiveRate > 0 {
                    measuredPtimeMs = (Double(curDecoded - prevDecoded) / effectiveRate / dPkts) * 1000.0
                } else {
                    let dtMs = (timestampUs - prevTs) / 1000.0
                    if dtMs >= 100 { measuredPtimeMs = dtMs / dPkts }
                }
            } else if let curOut = outbound, let prevOut = previous?.outboundAudio,
                      let prevTs = previous?.timestampUs,
                      timestampUs > prevTs,
                      curOut.packetsSent >= prevOut.packetsSent + 5 {
                let dtMs = (timestampUs - prevTs) / 1000.0
                let dPkts = Double(curOut.packetsSent - prevOut.packetsSent)
                if dtMs >= 100 {
                    measuredPtimeMs = dtMs / dPkts
                }
            }

            // Compute measured bitrate over the interval since `previous`.
            var measuredBitrateBps: Double?
            if let prev = previous, timestampUs > prev.timestampUs {
                let dtSec = (timestampUs - prev.timestampUs) / 1_000_000.0
                if dtSec >= 0.05 {
                    if let curOut = outbound, let prevOut = prev.outboundAudio, curOut.bytesSent >= prevOut.bytesSent {
                        measuredBitrateBps = Double(curOut.bytesSent - prevOut.bytesSent) * 8.0 / dtSec
                    } else if let curIn = inbound, let prevIn = prev.inboundAudio, curIn.bytesReceived >= prevIn.bytesReceived {
                        measuredBitrateBps = Double(curIn.bytesReceived - prevIn.bytesReceived) * 8.0 / dtSec
                    }
                }
            }

            let targetBitrate = outbound?.targetBitrateBps ?? parseMaxAverageBitrate(fromFmtp: fmtp)

            return NegotiatedAudioCodec(
                mimeType: mimeType,
                payloadType: payloadType,
                clockRate: clockRate,
                channels: channels,
                sdpFmtpLine: fmtp,
                negotiatedPtimeMs: negotiatedPtimeMs,
                targetBitrateBps: targetBitrate,
                measuredPacketTimeMs: measuredPtimeMs,
                measuredBitrateBps: measuredBitrateBps
            )
        }

        let remoteRTTMs = remoteInboundStat.flatMap { doubleValue($0, "roundTripTime").map { $0 * 1000.0 } }
        let remoteTimestampUs = remoteInboundStat?.timestampUs
        let remoteJitterMs = remoteInboundStat.flatMap { doubleValue($0, "jitter").map { $0 * 1000.0 } }
        let remoteLost = remoteInboundStat.flatMap { int64Value($0, "packetsLost") }
        let remoteFractionLost = remoteInboundStat.flatMap { doubleValue($0, "fractionLost") }

        let pairRTTMs = transport?.selectedPair?.currentRoundTripTimeMs
        let rttSource: RTCRTTSource
        let rttMs: Double?
        if let pairRTTMs {
            rttSource = .selectedCandidatePair
            rttMs = pairRTTMs
        } else if let remoteRTTMs {
            rttSource = .remoteInboundRTP
            rttMs = remoteRTTMs
        } else {
            rttSource = .none
            rttMs = nil
        }
        let jitterMs = inbound?.jitterMs ?? remoteJitterMs

        return RTCStatisticsSnapshot(
            timestampUs: timestampUs,
            inboundAudio: inbound,
            outboundAudio: outbound,
            negotiatedCodec: negotiatedCodec,
            transport: transport,
            roundTripTimeMs: rttMs,
            jitterMs: jitterMs,
            remotePacketsLost: remoteLost,
            remoteFractionLost: remoteFractionLost,
            rttSource: rttSource,
            selectedPairCurrentRTTMs: pairRTTMs,
            remoteInboundRTTMs: remoteRTTMs,
            remoteInboundTimestampUs: remoteTimestampUs,
            capturedHostNs: clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        )
    }

    // MARK: - Internal helpers

    private static func parseTransport(
        transportStat: RawRTCStatistic?,
        statsByID: [String: RawRTCStatistic]
    ) -> TransportStatsSnapshot? {
        guard let transportStat else { return nil }

        // Require the current transport's own resolved `selectedCandidatePairId` — never fall back
        // to an arbitrary nominated candidate-pair record when the selected pair is missing/unresolved.
        let selectedPairStat: RawRTCStatistic?
        if let pairID = stringValue(transportStat, "selectedCandidatePairId"),
           !pairID.isEmpty,
           let found = statsByID[pairID],
           found.type == "candidate-pair" {
            selectedPairStat = found
        } else {
            selectedPairStat = nil
        }

        let selectedPair = selectedPairStat.flatMap { parseCandidatePair($0, statsByID: statsByID) }

        let localCertFP = stringValue(transportStat, "localCertificateId")
            .flatMap { statsByID[$0] }
            .flatMap { parseCertificateFingerprint($0) }

        let remoteCertFP = stringValue(transportStat, "remoteCertificateId")
            .flatMap { statsByID[$0] }
            .flatMap { parseCertificateFingerprint($0) }

        return TransportStatsSnapshot(
            dtlsState: stringValue(transportStat, "dtlsState")?.lowercased(),
            iceState: stringValue(transportStat, "iceState")?.lowercased(),
            srtpCipher: stringValue(transportStat, "srtpCipher"),
            tlsVersion: stringValue(transportStat, "tlsVersion"),
            localCertificateFingerprint: localCertFP,
            remoteCertificateFingerprint: remoteCertFP,
            selectedPair: selectedPair,
            bytesSent: uint64Value(transportStat, "bytesSent") ?? 0,
            bytesReceived: uint64Value(transportStat, "bytesReceived") ?? 0
        )
    }

    private static func parseCertificateFingerprint(_ stat: RawRTCStatistic) -> String? {
        guard stringValue(stat, "fingerprintAlgorithm")?.lowercased() == "sha-256",
              let raw = stringValue(stat, "fingerprint") else {
            return nil
        }
        return SDPProcessor.normalizeSHA256Fingerprint(raw)
    }

    private static func parseCandidatePair(
        _ pairStat: RawRTCStatistic,
        statsByID: [String: RawRTCStatistic]
    ) -> SelectedCandidatePairSnapshot? {
        guard let localID = stringValue(pairStat, "localCandidateId"),
              let remoteID = stringValue(pairStat, "remoteCandidateId"),
              let localStat = statsByID[localID],
              let remoteStat = statsByID[remoteID] else {
            return nil
        }

        let localIP = stringValue(localStat, "ip") ?? stringValue(localStat, "address") ?? ""
        let remoteIP = stringValue(remoteStat, "ip") ?? stringValue(remoteStat, "address") ?? ""
        let localPort = uint16Value(localStat, "port") ?? 0
        let remotePort = uint16Value(remoteStat, "port") ?? 0
        let localProto = (stringValue(localStat, "protocol") ?? "").lowercased()
        let remoteProto = (stringValue(remoteStat, "protocol") ?? "").lowercased()
        let localType = (stringValue(localStat, "candidateType") ?? "").lowercased()
        let remoteType = (stringValue(remoteStat, "candidateType") ?? "").lowercased()

        return SelectedCandidatePairSnapshot(
            localAddress: localIP,
            localPort: localPort,
            localProtocol: localProto,
            localCandidateType: localType,
            localNetworkType: stringValue(localStat, "networkType")?.lowercased(),
            remoteAddress: remoteIP,
            remotePort: remotePort,
            remoteProtocol: remoteProto,
            remoteCandidateType: remoteType,
            state: stringValue(pairStat, "state")?.lowercased(),
            nominated: boolValue(pairStat, "nominated") ?? false,
            currentRoundTripTimeMs: doubleValue(pairStat, "currentRoundTripTime").map { $0 * 1000.0 },
            totalRoundTripTimeMs: doubleValue(pairStat, "totalRoundTripTime").map { $0 * 1000.0 },
            responsesReceived: uint64Value(pairStat, "responsesReceived"),
            requestsSent: uint64Value(pairStat, "requestsSent"),
            lastPacketReceivedTimestampMs: doubleValue(pairStat, "lastPacketReceivedTimestamp"),
            lastPacketSentTimestampMs: doubleValue(pairStat, "lastPacketSentTimestamp"),
            statTimestampUs: pairStat.timestampUs
        )
    }

    private static func parseMaxAverageBitrate(fromFmtp fmtp: String?) -> Double? {
        guard let fmtp else { return nil }
        for param in fmtp.split(separator: ";") {
            let trimmed = param.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("maxaveragebitrate=") {
                let raw = trimmed.dropFirst("maxaveragebitrate=".count)
                if let val = Double(raw) {
                    return val
                }
            }
        }
        return nil
    }

    private static func stringValue(_ stat: RawRTCStatistic, _ key: String) -> String? {
        stat.values[key]?.stringValue
    }

    private static func boolValue(_ stat: RawRTCStatistic, _ key: String) -> Bool? {
        stat.values[key]?.boolValue
    }

    private static func intValue(_ stat: RawRTCStatistic, _ key: String) -> Int? {
        stat.values[key]?.intValue
    }

    private static func int64Value(_ stat: RawRTCStatistic, _ key: String) -> Int64? {
        stat.values[key]?.int64Value
    }

    private static func uint64Value(_ stat: RawRTCStatistic, _ key: String) -> UInt64? {
        stat.values[key]?.uint64Value
    }

    private static func uint16Value(_ stat: RawRTCStatistic, _ key: String) -> UInt16? {
        stat.values[key]?.uint16Value
    }

    private static func doubleValue(_ stat: RawRTCStatistic, _ key: String) -> Double? {
        stat.values[key]?.doubleValue
    }
}
