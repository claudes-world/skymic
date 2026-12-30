// SPDX-License-Identifier: MIT

import Foundation

/// Opus media encoding preferences
public struct OpusConfiguration: Equatable, Sendable {
    /// Target average bitrate in bits per second.
    public var bitrateBps: Int
    /// Preferred packet duration in milliseconds.
    public var ptimeMs: Int
    /// Minimum Opus packet duration in milliseconds.
    public var minPtimeMs: Int
    /// Enable Opus in-band forward error correction (`useinbandfec=1`).
    public var useInbandFEC: Bool
    /// Discontinuous transmission (`usedtx=0` by default).
    public var useDTX: Bool
    /// Stereo flag (`stereo=0` mono speech VoIP mode).
    public var stereo: Bool
    /// RTCP audio report interval in milliseconds.
    public var rtcpAudioReportIntervalMs: Int

    public static let production = OpusConfiguration()

    public init(
        bitrateBps: Int = 32_000,
        ptimeMs: Int = 20,
        minPtimeMs: Int = 10,
        useInbandFEC: Bool = true,
        useDTX: Bool = false,
        stereo: Bool = false,
        rtcpAudioReportIntervalMs: Int = 1_000
    ) {
        self.bitrateBps = max(6_000, bitrateBps)
        self.ptimeMs = max(10, ptimeMs)
        self.minPtimeMs = max(10, min(minPtimeMs, self.ptimeMs))
        self.useInbandFEC = useInbandFEC
        self.useDTX = useDTX
        self.stereo = stereo
        self.rtcpAudioReportIntervalMs = max(100, rtcpAudioReportIntervalMs)
    }

    /// Formats the RFC 7587 `a=fmtp:<pt> ...` parameter list.
    public var fmtpParameters: String {
        let fec = useInbandFEC ? 1 : 0
        let dtx = useDTX ? 1 : 0
        let st = stereo ? 1 : 0
        return "minptime=\(minPtimeMs);useinbandfec=\(fec);usedtx=\(dtx);stereo=\(st);sprop-stereo=\(st);maxaveragebitrate=\(bitrateBps)"
    }
}
