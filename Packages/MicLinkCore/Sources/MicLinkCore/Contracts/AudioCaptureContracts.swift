// SPDX-License-Identifier: MIT

import Foundation

// Audio, iPad. The sink runs on the IO thread: no locks, no allocation.

public struct PCMFormat: Equatable, Codable, Sendable {
    public var sampleRate: Double
    public var channels: Int

    public init(sampleRate: Double, channels: Int) {
        self.sampleRate = sampleRate
        self.channels = channels
    }
}

public typealias CaptureSink = @Sendable (UnsafePointer<Int16>, _ frames: Int, PCMFormat, _ hostTime: UInt64) -> Void

public enum VoiceProcessing: String, Codable, CaseIterable, Sendable {
    case off
    case on

    public var isEnabled: Bool {
        self == .on
    }
}

public struct CaptureSettings: Equatable, Codable, Sendable {
    public var voiceProcessing: VoiceProcessing
    public var bluetoothMic: Bool

    public init(voiceProcessing: VoiceProcessing = .off, bluetoothMic: Bool = false) {
        self.voiceProcessing = voiceProcessing
        self.bluetoothMic = bluetoothMic
    }
}

public enum CaptureState: Equatable, Codable, Sendable {
    case off
    case starting
    case recovering
    case running
    case permissionDenied
    case noInputAvailable
    case microphoneCoveredOrMuted(String)
    case interrupted(String)
    case needsForeground
    case needsUserStart
    case hardwareFailure(String)
}

public enum CategoryGuardOutcome: Equatable, Sendable {
    case unchanged
    case repaired
    case failed(String)
    case suppressed(String)
}

public struct AudioSessionSnapshot: Equatable, Codable, Sendable, Identifiable {
    public let id: UUID
    public let timestamp: Date
    public let trigger: String
    public let category: String
    public let mode: String
    public let options: [String]
    public let inputPort: String
    public let outputPort: String
    public let sampleRate: Double
    public let ioBufferDurationSeconds: Double
    public let channelCount: Int

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        trigger: String,
        category: String,
        mode: String,
        options: [String],
        inputPort: String,
        outputPort: String,
        sampleRate: Double,
        ioBufferDurationSeconds: Double,
        channelCount: Int
    ) {
        self.id = id
        self.timestamp = timestamp
        self.trigger = trigger
        self.category = category
        self.mode = mode
        self.options = options
        self.inputPort = inputPort
        self.outputPort = outputPort
        self.sampleRate = sampleRate
        self.ioBufferDurationSeconds = ioBufferDurationSeconds
        self.channelCount = channelCount
    }

    public var ioBufferDurationMs: Double {
        ioBufferDurationSeconds * 1000.0
    }

    public var formattedOptions: String {
        options.isEmpty ? "none" : options.joined(separator: ", ")
    }

    public var formattedBufferDuration: String {
        guard ioBufferDurationSeconds > 0 else { return "—" }
        return String(format: "%.2f ms", ioBufferDurationMs)
    }

    public var formattedSampleRate: String {
        guard sampleRate > 0 else { return "—" }
        return "\(Int(sampleRate.rounded())) Hz"
    }
}

public struct AudioUnitDiagnostics: Equatable, Codable, Sendable {
    public var useVoiceProcessing: Bool
    public var outputBusEnabled: Bool
    public var silentOutputConfigured: Bool
    public var silentOutputCallbackCount: UInt64
    public var sessionSilentOutputCallbackCount: UInt64
    public var requestedMaxFramesPerSlice: UInt32
    public var maxFramesPerSliceSetStatus: Int32?
    public var effectiveMaxFramesPerSlice: UInt32?
    public var bypassVoiceProcessingReadback: UInt32?
    public var muteUplinkSetStatus: Int32?
    public var muteUplinkReadback: UInt32?
    public var duckingSetStatus: Int32?
    public var duckingAdvancedEnabledReadback: Bool?
    public var duckingLevelReadback: String?

    public init(
        useVoiceProcessing: Bool = false,
        outputBusEnabled: Bool = false,
        silentOutputConfigured: Bool = false,
        silentOutputCallbackCount: UInt64 = 0,
        sessionSilentOutputCallbackCount: UInt64? = nil,
        requestedMaxFramesPerSlice: UInt32 = 8192,
        maxFramesPerSliceSetStatus: Int32? = nil,
        effectiveMaxFramesPerSlice: UInt32? = nil,
        bypassVoiceProcessingReadback: UInt32? = nil,
        muteUplinkSetStatus: Int32? = nil,
        muteUplinkReadback: UInt32? = nil,
        duckingSetStatus: Int32? = nil,
        duckingAdvancedEnabledReadback: Bool? = nil,
        duckingLevelReadback: String? = nil
    ) {
        self.useVoiceProcessing = useVoiceProcessing
        self.outputBusEnabled = outputBusEnabled
        self.silentOutputConfigured = silentOutputConfigured
        self.silentOutputCallbackCount = silentOutputCallbackCount
        self.sessionSilentOutputCallbackCount = sessionSilentOutputCallbackCount ?? silentOutputCallbackCount
        self.requestedMaxFramesPerSlice = requestedMaxFramesPerSlice
        self.maxFramesPerSliceSetStatus = maxFramesPerSliceSetStatus
        self.effectiveMaxFramesPerSlice = effectiveMaxFramesPerSlice
        self.bypassVoiceProcessingReadback = bypassVoiceProcessingReadback
        self.muteUplinkSetStatus = muteUplinkSetStatus
        self.muteUplinkReadback = muteUplinkReadback
        self.duckingSetStatus = duckingSetStatus
        self.duckingAdvancedEnabledReadback = duckingAdvancedEnabledReadback
        self.duckingLevelReadback = duckingLevelReadback
    }

    private enum CodingKeys: String, CodingKey {
        case useVoiceProcessing, outputBusEnabled, silentOutputConfigured
        case silentOutputCallbackCount, sessionSilentOutputCallbackCount
        case requestedMaxFramesPerSlice, maxFramesPerSliceSetStatus, effectiveMaxFramesPerSlice
        case bypassVoiceProcessingReadback, muteUplinkSetStatus, muteUplinkReadback
        case duckingSetStatus, duckingAdvancedEnabledReadback, duckingLevelReadback
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        useVoiceProcessing = try c.decodeIfPresent(Bool.self, forKey: .useVoiceProcessing) ?? false
        outputBusEnabled = try c.decodeIfPresent(Bool.self, forKey: .outputBusEnabled) ?? false
        silentOutputConfigured = try c.decodeIfPresent(Bool.self, forKey: .silentOutputConfigured) ?? false
        let currentCount = try c.decodeIfPresent(UInt64.self, forKey: .silentOutputCallbackCount) ?? 0
        silentOutputCallbackCount = currentCount
        sessionSilentOutputCallbackCount = try c.decodeIfPresent(UInt64.self, forKey: .sessionSilentOutputCallbackCount) ?? currentCount
        requestedMaxFramesPerSlice = try c.decodeIfPresent(UInt32.self, forKey: .requestedMaxFramesPerSlice) ?? 8192
        maxFramesPerSliceSetStatus = try c.decodeIfPresent(Int32.self, forKey: .maxFramesPerSliceSetStatus)
        effectiveMaxFramesPerSlice = try c.decodeIfPresent(UInt32.self, forKey: .effectiveMaxFramesPerSlice)
        bypassVoiceProcessingReadback = try c.decodeIfPresent(UInt32.self, forKey: .bypassVoiceProcessingReadback)
        muteUplinkSetStatus = try c.decodeIfPresent(Int32.self, forKey: .muteUplinkSetStatus)
        muteUplinkReadback = try c.decodeIfPresent(UInt32.self, forKey: .muteUplinkReadback)
        duckingSetStatus = try c.decodeIfPresent(Int32.self, forKey: .duckingSetStatus)
        duckingAdvancedEnabledReadback = try c.decodeIfPresent(Bool.self, forKey: .duckingAdvancedEnabledReadback)
        duckingLevelReadback = try c.decodeIfPresent(String.self, forKey: .duckingLevelReadback)
    }

    public var silentOutputSummary: String {
        if !silentOutputConfigured {
            return "Not configured (input-only)"
        }
        if sessionSilentOutputCallbackCount > silentOutputCallbackCount {
            return "Configured (\(silentOutputCallbackCount) callbacks on current unit, \(sessionSilentOutputCallbackCount) session total)"
        }
        if silentOutputCallbackCount > 0 {
            return "Configured (\(silentOutputCallbackCount) callbacks observed)"
        }
        return "Configured (0 callbacks observed)"
    }

    public var duckingSummary: String {
        guard useVoiceProcessing else { return "N/A" }
        var parts: [String] = []
        if let setStatus = duckingSetStatus {
            parts.append(setStatus == 0 ? "set OK" : "set OSStatus \(setStatus)")
        }
        if let level = duckingLevelReadback {
            if let adv = duckingAdvancedEnabledReadback {
                parts.append("readback \(level), advanced \(adv ? "on" : "off")")
            } else {
                parts.append("readback \(level)")
            }
        }
        return parts.isEmpty ? "Unconfirmed" : parts.joined(separator: "; ")
    }
}

public struct CallbackSizeBucket: Equatable, Codable, Sendable {
    public let frames: UInt32
    public let sampleRateHz: UInt32
    public let count: UInt64

    public init(frames: UInt32, sampleRateHz: UInt32 = 0, count: UInt64) {
        self.frames = frames
        self.sampleRateHz = sampleRateHz
        self.count = count
    }

    private enum CodingKeys: String, CodingKey {
        case frames
        case sampleRateHz
        case count
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.frames = try container.decode(UInt32.self, forKey: .frames)
        self.sampleRateHz = try container.decodeIfPresent(UInt32.self, forKey: .sampleRateHz) ?? 0
        self.count = try container.decode(UInt64.self, forKey: .count)
    }

    public var durationMs: Double? {
        guard sampleRateHz > 0 else { return nil }
        return (Double(frames) / Double(sampleRateHz)) * 1000.0
    }
}

public struct CallbackSizeSpread: Equatable, Codable, Sendable {
    public var minFrames: UInt32
    public var maxFrames: UInt32
    public var lastFrames: UInt32
    public var totalFrames: UInt64
    public var callbackCount: UInt64
    public var buckets: [CallbackSizeBucket]
    public var overflowCount: UInt64

    public init(
        minFrames: UInt32 = 0,
        maxFrames: UInt32 = 0,
        lastFrames: UInt32 = 0,
        totalFrames: UInt64 = 0,
        callbackCount: UInt64 = 0,
        buckets: [CallbackSizeBucket] = [],
        overflowCount: UInt64 = 0
    ) {
        self.minFrames = minFrames
        self.maxFrames = maxFrames
        self.lastFrames = lastFrames
        self.totalFrames = totalFrames
        self.callbackCount = callbackCount
        self.buckets = buckets
        self.overflowCount = overflowCount
    }

    public var averageFrames: Double {
        guard callbackCount > 0 else { return 0 }
        return Double(totalFrames) / Double(callbackCount)
    }

    public var distinctSampleRatesHz: [UInt32] {
        Array(Set(buckets.compactMap { $0.sampleRateHz > 0 ? $0.sampleRateHz : nil })).sorted()
    }

    public func durationMs(forFrames frames: Double, sampleRate: Double) -> Double {
        guard sampleRate > 0 else { return 0 }
        return (frames / sampleRate) * 1000.0
    }

    public func formattedSummary(sampleRate: Double = 0) -> String {
        guard callbackCount > 0, maxFrames > 0 else { return "—" }
        let rates = distinctSampleRatesHz

        // If historical callbacks span multiple sample rates, never convert all frames using one rate.
        if rates.count > 1 {
            let durations = buckets.compactMap(\.durationMs)
            let frameText = minFrames == maxFrames ? "\(minFrames) fr" : "\(minFrames)–\(maxFrames) fr"
            if let minMs = durations.min(), let maxMs = durations.max() {
                return String(
                    format: "%@ (%.2f–%.2f ms across %d rates)",
                    frameText,
                    minMs,
                    maxMs,
                    rates.count
                )
            }
            return "\(frameText) (across \(rates.count) rates)"
        }

        // If buckets carry their own single sample rate, use that rate; otherwise only use fallback if provided.
        let effectiveRate: Double
        if let bucketRate = rates.first {
            effectiveRate = Double(bucketRate)
        } else if sampleRate > 0 {
            effectiveRate = sampleRate
        } else {
            effectiveRate = 0
        }

        guard effectiveRate > 0 else {
            if minFrames == maxFrames {
                return "\(minFrames) fr"
            }
            return String(format: "%u–%u fr (avg %.1f fr)", minFrames, maxFrames, averageFrames)
        }

        if minFrames == maxFrames {
            let ms = durationMs(forFrames: Double(minFrames), sampleRate: effectiveRate)
            return String(format: "%u fr (%.2f ms)", minFrames, ms)
        }
        let minMs = durationMs(forFrames: Double(minFrames), sampleRate: effectiveRate)
        let maxMs = durationMs(forFrames: Double(maxFrames), sampleRate: effectiveRate)
        let avgMs = durationMs(forFrames: averageFrames, sampleRate: effectiveRate)
        return String(
            format: "%u–%u fr (%.2f–%.2f ms, avg %.1f fr / %.2f ms)",
            minFrames,
            maxFrames,
            minMs,
            maxMs,
            averageFrames,
            avgMs
        )
    }

    public func formattedDistribution(sampleRate: Double = 0) -> String {
        guard callbackCount > 0, !buckets.isEmpty else { return "None" }
        let rates = distinctSampleRatesHz
        let multiRate = rates.count > 1
        let sorted = buckets.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            if lhs.sampleRateHz != rhs.sampleRateHz { return lhs.sampleRateHz > rhs.sampleRateHz }
            return lhs.frames < rhs.frames
        }
        var parts = sorted.map { bucket -> String in
            if bucket.sampleRateHz > 0, let ms = bucket.durationMs {
                if multiRate {
                    return String(format: "%u fr @ %u Hz (%.2f ms): %llu", bucket.frames, bucket.sampleRateHz, ms, bucket.count)
                }
                return String(format: "%u fr (%.2f ms): %llu", bucket.frames, ms, bucket.count)
            }
            if !multiRate && sampleRate > 0 && rates.isEmpty {
                let ms = durationMs(forFrames: Double(bucket.frames), sampleRate: sampleRate)
                return String(format: "%u fr (%.2f ms): %llu", bucket.frames, ms, bucket.count)
            }
            return "\(bucket.frames) fr: \(bucket.count)"
        }
        if overflowCount > 0 {
            parts.append("other sizes: \(overflowCount)")
        }
        return parts.joined(separator: ", ")
    }
}

public struct SilentInputStatistics: Equatable, Codable, Sendable {
    public static let defaultFaultThresholdSeconds: Double = 1.0

    public var exactZeroCallbacks: UInt64
    public var totalExactZeroSeconds: Double
    public var currentExactZeroRunSeconds: Double
    public var longestExactZeroRunSeconds: Double
    public var runsOverOneSecond: UInt64

    public init(
        exactZeroCallbacks: UInt64 = 0,
        totalExactZeroSeconds: Double = 0,
        currentExactZeroRunSeconds: Double = 0,
        longestExactZeroRunSeconds: Double = 0,
        runsOverOneSecond: UInt64 = 0
    ) {
        self.exactZeroCallbacks = exactZeroCallbacks
        self.totalExactZeroSeconds = totalExactZeroSeconds
        self.currentExactZeroRunSeconds = currentExactZeroRunSeconds
        self.longestExactZeroRunSeconds = longestExactZeroRunSeconds
        self.runsOverOneSecond = runsOverOneSecond
    }

    public var isFaultActive: Bool {
        currentExactZeroRunSeconds > Self.defaultFaultThresholdSeconds
    }

    public var hasFault: Bool {
        runsOverOneSecond > 0 || longestExactZeroRunSeconds > Self.defaultFaultThresholdSeconds
    }

    public func formattedDuration(_ seconds: Double) -> String {
        if seconds <= 0 {
            return "0.0 s"
        }
        if seconds < 1.0 {
            return String(format: "%.0f ms", seconds * 1000.0)
        }
        return String(format: "%.2f s", seconds)
    }

    public func formattedSummary() -> String {
        if totalExactZeroSeconds <= 0 {
            return "0.0 s"
        }
        let base = "\(formattedDuration(totalExactZeroSeconds)) (longest \(formattedDuration(longestExactZeroRunSeconds)))"
        return hasFault ? "\(base) — Fault" : base
    }
}

public protocol AudioCapture: AnyObject {
    var format: PCMFormat { get }
    var state: CaptureState { get }
    var onState: (@MainActor (CaptureState) -> Void)? { get set }
    var onFormatChange: (@Sendable (PCMFormat) -> Void)? { get set }
    var sink: CaptureSink? { get set }
    var muted: Bool { get set }             // zeros to the sink; capture keeps running
    var levelDBFS: Float { get }            // measured before mute
    var categoryGuardCount: Int { get }
    func start(_ settings: CaptureSettings) throws   // foreground only
    func apply(_ settings: CaptureSettings)
    func retryNow()
    func stop()
}
