// SPDX-License-Identifier: MIT

import Foundation

public struct InterruptionEvent: Equatable, Codable, Sendable, Identifiable {
    public let id: UUID
    public let timestamp: Date
    public let reason: String

    public init(id: UUID = UUID(), timestamp: Date, reason: String) {
        self.id = id
        self.timestamp = timestamp
        self.reason = reason
    }
}

public enum BackgroundTransitionKind: String, Equatable, Codable, Sendable {
    case enteredBackground
    case returnedToForeground

    public var label: String {
        switch self {
        case .enteredBackground: return "Entered background"
        case .returnedToForeground: return "Returned to foreground"
        }
    }
}

public struct BackgroundTransitionEvent: Equatable, Codable, Sendable, Identifiable {
    public let id: UUID
    public let timestamp: Date
    public let monotonicOffsetSeconds: Double
    public let kind: BackgroundTransitionKind
    public let callbackCount: UInt64
    public let renderedAudioSeconds: Double

    public init(
        id: UUID = UUID(),
        timestamp: Date,
        monotonicOffsetSeconds: Double,
        kind: BackgroundTransitionKind,
        callbackCount: UInt64,
        renderedAudioSeconds: Double = 0
    ) {
        self.id = id
        self.timestamp = timestamp
        self.monotonicOffsetSeconds = monotonicOffsetSeconds
        self.kind = kind
        self.callbackCount = callbackCount
        self.renderedAudioSeconds = renderedAudioSeconds
    }
}

public struct BackgroundIntervalRecord: Equatable, Codable, Sendable, Identifiable {
    public let id: UUID
    public let startedAt: Date
    public var endedAt: Date?
    public let startMonotonicOffsetSeconds: Double
    public var endMonotonicOffsetSeconds: Double?
    public var durationSeconds: Double
    public let startCallbackCount: UInt64
    public var endCallbackCount: UInt64
    public var callbackCount: UInt64
    public var renderedAudioSeconds: Double
    public var mutedDurationSeconds: Double
    public var longestGapSeconds: Double
    public var gapsOverOneSecond: UInt64
    public var exactZeroUnmutedSeconds: Double
    public var longestExactZeroRunSeconds: Double
    public var exactZeroRunsOverOneSecond: UInt64

    public init(
        id: UUID = UUID(),
        startedAt: Date,
        endedAt: Date? = nil,
        startMonotonicOffsetSeconds: Double,
        endMonotonicOffsetSeconds: Double? = nil,
        durationSeconds: Double = 0,
        startCallbackCount: UInt64 = 0,
        endCallbackCount: UInt64 = 0,
        callbackCount: UInt64 = 0,
        renderedAudioSeconds: Double = 0,
        mutedDurationSeconds: Double = 0,
        longestGapSeconds: Double = 0,
        gapsOverOneSecond: UInt64 = 0,
        exactZeroUnmutedSeconds: Double = 0,
        longestExactZeroRunSeconds: Double = 0,
        exactZeroRunsOverOneSecond: UInt64 = 0
    ) {
        self.id = id
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.startMonotonicOffsetSeconds = startMonotonicOffsetSeconds
        self.endMonotonicOffsetSeconds = endMonotonicOffsetSeconds
        self.durationSeconds = durationSeconds
        self.startCallbackCount = startCallbackCount
        self.endCallbackCount = endCallbackCount
        self.callbackCount = callbackCount
        self.renderedAudioSeconds = renderedAudioSeconds
        self.mutedDurationSeconds = mutedDurationSeconds
        self.longestGapSeconds = longestGapSeconds
        self.gapsOverOneSecond = gapsOverOneSecond
        self.exactZeroUnmutedSeconds = exactZeroUnmutedSeconds
        self.longestExactZeroRunSeconds = longestExactZeroRunSeconds
        self.exactZeroRunsOverOneSecond = exactZeroRunsOverOneSecond
    }

    private enum CodingKeys: String, CodingKey {
        case id, startedAt, endedAt, startMonotonicOffsetSeconds, endMonotonicOffsetSeconds
        case durationSeconds, startCallbackCount, endCallbackCount, callbackCount
        case renderedAudioSeconds, mutedDurationSeconds, longestGapSeconds, gapsOverOneSecond
        case exactZeroUnmutedSeconds, longestExactZeroRunSeconds, exactZeroRunsOverOneSecond
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        startedAt = try c.decode(Date.self, forKey: .startedAt)
        endedAt = try c.decodeIfPresent(Date.self, forKey: .endedAt)
        startMonotonicOffsetSeconds = try c.decodeIfPresent(Double.self, forKey: .startMonotonicOffsetSeconds) ?? 0
        endMonotonicOffsetSeconds = try c.decodeIfPresent(Double.self, forKey: .endMonotonicOffsetSeconds)
        durationSeconds = try c.decodeIfPresent(Double.self, forKey: .durationSeconds) ?? 0
        startCallbackCount = try c.decodeIfPresent(UInt64.self, forKey: .startCallbackCount) ?? 0
        endCallbackCount = try c.decodeIfPresent(UInt64.self, forKey: .endCallbackCount) ?? 0
        callbackCount = try c.decodeIfPresent(UInt64.self, forKey: .callbackCount) ?? 0
        renderedAudioSeconds = try c.decodeIfPresent(Double.self, forKey: .renderedAudioSeconds) ?? 0
        mutedDurationSeconds = try c.decodeIfPresent(Double.self, forKey: .mutedDurationSeconds) ?? 0
        longestGapSeconds = try c.decodeIfPresent(Double.self, forKey: .longestGapSeconds) ?? 0
        gapsOverOneSecond = try c.decodeIfPresent(UInt64.self, forKey: .gapsOverOneSecond) ?? 0
        exactZeroUnmutedSeconds = try c.decodeIfPresent(Double.self, forKey: .exactZeroUnmutedSeconds) ?? 0
        longestExactZeroRunSeconds = try c.decodeIfPresent(Double.self, forKey: .longestExactZeroRunSeconds) ?? 0
        exactZeroRunsOverOneSecond = try c.decodeIfPresent(UInt64.self, forKey: .exactZeroRunsOverOneSecond) ?? 0
    }

    public var hasGapFault: Bool {
        gapsOverOneSecond > 0
            || longestGapSeconds > GapStatistics.defaultGapThresholdSeconds
            || (callbackCount == 0 && durationSeconds > GapStatistics.defaultGapThresholdSeconds)
    }

    public var hasSilentInputFault: Bool {
        exactZeroRunsOverOneSecond > 0 || longestExactZeroRunSeconds > SilentInputStatistics.defaultFaultThresholdSeconds
    }

    public var hasFault: Bool {
        hasGapFault || hasSilentInputFault
    }

    public var unmutedDurationSeconds: Double {
        max(0, durationSeconds - mutedDurationSeconds)
    }

    public var isMostlyMuted: Bool {
        durationSeconds > 0 && mutedDurationSeconds > (durationSeconds * 0.5)
    }

    public var qualifiesForPass: Bool {
        !hasFault
            && callbackCount > 0
            && !isMostlyMuted
            && unmutedDurationSeconds >= CaptureVerdict.targetBackgroundSeconds
    }
}

public enum CaptureVerdictKind: String, Equatable, Codable, Sendable {
    case noRun
    case incomplete
    case passed
    case tooShort
    case failed
}

public struct CaptureVerdict: Equatable, Codable, Sendable {
    public static let targetBackgroundSeconds: Double = 1800.0

    public let kind: CaptureVerdictKind
    public let summary: String

    public init(kind: CaptureVerdictKind, summary: String) {
        self.kind = kind
        self.summary = summary
    }
}

/// Persisted numeric and state summary for a capture session.
/// Contains only counts, timestamps, route metadata, and states — never audio samples.
public struct CaptureDiagnosticsSnapshot: Equatable, Codable, Sendable {
    public static let maxSessionHistoryEntries = 200
    public static let maxBackgroundEventEntries = 200

    public var sessionID: UUID
    public var startedAt: Date?
    public var endedAt: Date?
    public var lastUpdatedAt: Date?
    public var lastConfirmedCallbackAt: Date?
    public var elapsedSeconds: Double
    public var renderedAudioSeconds: Double
    public var startupLatencySeconds: Double?
    public var timeSinceLastCallbackSeconds: Double?
    public var wasActiveOnSave: Bool
    public var endedBySystem: Bool
    public var captureState: CaptureState
    public var muted: Bool
    public var wasMutedDuringSession: Bool
    public var mutedDurationSeconds: Double
    public var voiceProcessingSetting: VoiceProcessing
    public var voiceProcessingActive: Bool
    public var voiceProcessingSilentOutputRender: Bool?
    public var audioUnitDiagnostics: AudioUnitDiagnostics?
    public var format: PCMFormat
    public var callbackCount: UInt64
    public var longestGapSeconds: Double
    public var gapsOverOneSecond: UInt64
    public var callbackSizeSpread: CallbackSizeSpread
    public var silentInput: SilentInputStatistics
    public var renderErrorCount: UInt64
    public var lastRenderError: Int32?
    public var lastRenderErrorAt: Date?
    public var oversizedBufferCount: UInt64
    public var lastRejectedFrameCount: UInt32?
    public var restartCount: Int
    public var scheduledRetryCount: Int
    public var cancelledRetryCount: Int
    public var successfulRecoveryCount: Int
    public var mediaResetCount: Int
    public var categoryGuardCount: Int
    public var categoryRepairSuccessCount: Int
    public var categoryRepairFailureCount: Int
    public var categoryRepairSuppressedCount: Int
    public var lastCategoryRepairError: String?
    public var preferredInputGuardSuppressedCount: Int
    public var lastActivationError: String?
    public var lastPersistenceError: String?
    public var interruptions: [InterruptionEvent]
    public var backgroundEvents: [BackgroundTransitionEvent]
    public var backgroundIntervals: [BackgroundIntervalRecord]
    public var latestSession: AudioSessionSnapshot?
    public var sessionHistory: [AudioSessionSnapshot]
    public var droppedSessionHistoryCount: Int
    public var otherAudioPlayingNow: Bool
    public var otherAudioEverPlaying: Bool
    public var otherAudioSampledPlayingCount: Int
    public var otherAudioSampleCount: Int
    public var otherAudioExpectedSampleCount: Int
    public var otherAudioMissingIntervalCount: Int
    public var otherAudioMissingSamplingSeconds: Double
    public var otherAudioLongestObservedAbsenceSeconds: Double
    public var otherAudioLongestSamplingGapSeconds: Double

    public init(
        sessionID: UUID = UUID(),
        startedAt: Date? = nil,
        endedAt: Date? = nil,
        lastUpdatedAt: Date? = nil,
        lastConfirmedCallbackAt: Date? = nil,
        elapsedSeconds: Double = 0,
        renderedAudioSeconds: Double = 0,
        startupLatencySeconds: Double? = nil,
        timeSinceLastCallbackSeconds: Double? = nil,
        wasActiveOnSave: Bool = false,
        endedBySystem: Bool = false,
        captureState: CaptureState = .off,
        muted: Bool = false,
        wasMutedDuringSession: Bool = false,
        mutedDurationSeconds: Double = 0,
        voiceProcessingSetting: VoiceProcessing = .off,
        voiceProcessingActive: Bool = false,
        voiceProcessingSilentOutputRender: Bool? = nil,
        audioUnitDiagnostics: AudioUnitDiagnostics? = nil,
        format: PCMFormat = PCMFormat(sampleRate: 48_000, channels: 1),
        callbackCount: UInt64 = 0,
        longestGapSeconds: Double = 0,
        gapsOverOneSecond: UInt64 = 0,
        callbackSizeSpread: CallbackSizeSpread = CallbackSizeSpread(),
        silentInput: SilentInputStatistics = SilentInputStatistics(),
        renderErrorCount: UInt64 = 0,
        lastRenderError: Int32? = nil,
        lastRenderErrorAt: Date? = nil,
        oversizedBufferCount: UInt64 = 0,
        lastRejectedFrameCount: UInt32? = nil,
        restartCount: Int = 0,
        scheduledRetryCount: Int = 0,
        cancelledRetryCount: Int = 0,
        successfulRecoveryCount: Int = 0,
        mediaResetCount: Int = 0,
        categoryGuardCount: Int = 0,
        categoryRepairSuccessCount: Int = 0,
        categoryRepairFailureCount: Int = 0,
        categoryRepairSuppressedCount: Int = 0,
        lastCategoryRepairError: String? = nil,
        preferredInputGuardSuppressedCount: Int = 0,
        lastActivationError: String? = nil,
        lastPersistenceError: String? = nil,
        interruptions: [InterruptionEvent] = [],
        backgroundEvents: [BackgroundTransitionEvent] = [],
        backgroundIntervals: [BackgroundIntervalRecord] = [],
        latestSession: AudioSessionSnapshot? = nil,
        sessionHistory: [AudioSessionSnapshot] = [],
        droppedSessionHistoryCount: Int = 0,
        otherAudioPlayingNow: Bool = false,
        otherAudioEverPlaying: Bool = false,
        otherAudioSampledPlayingCount: Int = 0,
        otherAudioSampleCount: Int = 0,
        otherAudioExpectedSampleCount: Int = 0,
        otherAudioMissingIntervalCount: Int = 0,
        otherAudioMissingSamplingSeconds: Double = 0,
        otherAudioLongestObservedAbsenceSeconds: Double = 0,
        otherAudioLongestSamplingGapSeconds: Double = 0
    ) {
        self.sessionID = sessionID
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.lastUpdatedAt = lastUpdatedAt
        self.lastConfirmedCallbackAt = lastConfirmedCallbackAt
        self.elapsedSeconds = elapsedSeconds
        self.renderedAudioSeconds = renderedAudioSeconds
        self.startupLatencySeconds = startupLatencySeconds
        self.timeSinceLastCallbackSeconds = timeSinceLastCallbackSeconds
        self.wasActiveOnSave = wasActiveOnSave
        self.endedBySystem = endedBySystem
        self.captureState = captureState
        self.muted = muted
        self.wasMutedDuringSession = wasMutedDuringSession || muted || mutedDurationSeconds > 0
        self.mutedDurationSeconds = mutedDurationSeconds
        self.voiceProcessingSetting = voiceProcessingSetting
        self.voiceProcessingActive = voiceProcessingActive
        self.voiceProcessingSilentOutputRender = voiceProcessingSilentOutputRender
        self.audioUnitDiagnostics = audioUnitDiagnostics
        self.format = format
        self.callbackCount = callbackCount
        self.longestGapSeconds = longestGapSeconds
        self.gapsOverOneSecond = gapsOverOneSecond
        self.callbackSizeSpread = callbackSizeSpread
        self.silentInput = silentInput
        self.renderErrorCount = renderErrorCount
        self.lastRenderError = lastRenderError
        self.lastRenderErrorAt = lastRenderErrorAt
        self.oversizedBufferCount = oversizedBufferCount
        self.lastRejectedFrameCount = lastRejectedFrameCount
        self.restartCount = restartCount
        self.scheduledRetryCount = scheduledRetryCount
        self.cancelledRetryCount = cancelledRetryCount
        self.successfulRecoveryCount = successfulRecoveryCount
        self.mediaResetCount = mediaResetCount
        self.categoryGuardCount = categoryGuardCount
        self.categoryRepairSuccessCount = categoryRepairSuccessCount
        self.categoryRepairFailureCount = categoryRepairFailureCount
        self.categoryRepairSuppressedCount = categoryRepairSuppressedCount
        self.lastCategoryRepairError = lastCategoryRepairError
        self.preferredInputGuardSuppressedCount = preferredInputGuardSuppressedCount
        self.lastActivationError = lastActivationError
        self.lastPersistenceError = lastPersistenceError
        self.interruptions = interruptions
        self.backgroundEvents = backgroundEvents
        self.backgroundIntervals = backgroundIntervals
        self.latestSession = latestSession
        self.sessionHistory = sessionHistory
        self.droppedSessionHistoryCount = droppedSessionHistoryCount
        self.otherAudioPlayingNow = otherAudioPlayingNow
        self.otherAudioEverPlaying = otherAudioEverPlaying
        self.otherAudioSampledPlayingCount = otherAudioSampledPlayingCount
        self.otherAudioSampleCount = otherAudioSampleCount
        self.otherAudioExpectedSampleCount = otherAudioExpectedSampleCount
        self.otherAudioMissingIntervalCount = otherAudioMissingIntervalCount
        self.otherAudioMissingSamplingSeconds = otherAudioMissingSamplingSeconds
        self.otherAudioLongestObservedAbsenceSeconds = otherAudioLongestObservedAbsenceSeconds
        self.otherAudioLongestSamplingGapSeconds = otherAudioLongestSamplingGapSeconds
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID, startedAt, endedAt, lastUpdatedAt, lastConfirmedCallbackAt
        case elapsedSeconds, renderedAudioSeconds, startupLatencySeconds, timeSinceLastCallbackSeconds
        case wasActiveOnSave, endedBySystem, captureState, muted, wasMutedDuringSession, mutedDurationSeconds
        case voiceProcessingSetting, voiceProcessingActive, voiceProcessingSilentOutputRender, audioUnitDiagnostics
        case format, callbackCount, longestGapSeconds, gapsOverOneSecond, callbackSizeSpread, silentInput
        case renderErrorCount, lastRenderError, lastRenderErrorAt, oversizedBufferCount, lastRejectedFrameCount
        case restartCount, scheduledRetryCount, cancelledRetryCount, successfulRecoveryCount, mediaResetCount
        case categoryGuardCount, categoryRepairSuccessCount, categoryRepairFailureCount, categoryRepairSuppressedCount, lastCategoryRepairError
        case preferredInputGuardSuppressedCount, lastActivationError, lastPersistenceError
        case interruptions, backgroundEvents, backgroundIntervals
        case latestSession, sessionHistory, droppedSessionHistoryCount
        case otherAudioPlayingNow, otherAudioEverPlaying, otherAudioSampledPlayingCount, otherAudioSampleCount
        case otherAudioExpectedSampleCount, otherAudioMissingIntervalCount, otherAudioMissingSamplingSeconds
        case otherAudioLongestObservedAbsenceSeconds, otherAudioLongestSamplingGapSeconds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionID = try c.decodeIfPresent(UUID.self, forKey: .sessionID) ?? UUID()
        startedAt = try c.decodeIfPresent(Date.self, forKey: .startedAt)
        endedAt = try c.decodeIfPresent(Date.self, forKey: .endedAt)
        lastUpdatedAt = try c.decodeIfPresent(Date.self, forKey: .lastUpdatedAt)
        lastConfirmedCallbackAt = try c.decodeIfPresent(Date.self, forKey: .lastConfirmedCallbackAt)
        elapsedSeconds = try c.decodeIfPresent(Double.self, forKey: .elapsedSeconds) ?? 0
        renderedAudioSeconds = try c.decodeIfPresent(Double.self, forKey: .renderedAudioSeconds) ?? 0
        startupLatencySeconds = try c.decodeIfPresent(Double.self, forKey: .startupLatencySeconds)
        timeSinceLastCallbackSeconds = try c.decodeIfPresent(Double.self, forKey: .timeSinceLastCallbackSeconds)
        wasActiveOnSave = try c.decodeIfPresent(Bool.self, forKey: .wasActiveOnSave) ?? false
        endedBySystem = try c.decodeIfPresent(Bool.self, forKey: .endedBySystem) ?? false
        captureState = try c.decodeIfPresent(CaptureState.self, forKey: .captureState) ?? .off
        muted = try c.decodeIfPresent(Bool.self, forKey: .muted) ?? false
        mutedDurationSeconds = try c.decodeIfPresent(Double.self, forKey: .mutedDurationSeconds) ?? 0
        let decodedWasMuted = try c.decodeIfPresent(Bool.self, forKey: .wasMutedDuringSession) ?? false
        wasMutedDuringSession = decodedWasMuted || muted || mutedDurationSeconds > 0
        voiceProcessingSetting = try c.decodeIfPresent(VoiceProcessing.self, forKey: .voiceProcessingSetting) ?? .off
        voiceProcessingActive = try c.decodeIfPresent(Bool.self, forKey: .voiceProcessingActive) ?? false
        voiceProcessingSilentOutputRender = try c.decodeIfPresent(Bool.self, forKey: .voiceProcessingSilentOutputRender)
        audioUnitDiagnostics = try c.decodeIfPresent(AudioUnitDiagnostics.self, forKey: .audioUnitDiagnostics)
        format = try c.decodeIfPresent(PCMFormat.self, forKey: .format) ?? PCMFormat(sampleRate: 48_000, channels: 1)
        callbackCount = try c.decodeIfPresent(UInt64.self, forKey: .callbackCount) ?? 0
        longestGapSeconds = try c.decodeIfPresent(Double.self, forKey: .longestGapSeconds) ?? 0
        gapsOverOneSecond = try c.decodeIfPresent(UInt64.self, forKey: .gapsOverOneSecond) ?? 0
        callbackSizeSpread = try c.decodeIfPresent(CallbackSizeSpread.self, forKey: .callbackSizeSpread) ?? CallbackSizeSpread()
        silentInput = try c.decodeIfPresent(SilentInputStatistics.self, forKey: .silentInput) ?? SilentInputStatistics()
        renderErrorCount = try c.decodeIfPresent(UInt64.self, forKey: .renderErrorCount) ?? 0
        lastRenderError = try c.decodeIfPresent(Int32.self, forKey: .lastRenderError)
        lastRenderErrorAt = try c.decodeIfPresent(Date.self, forKey: .lastRenderErrorAt)
        oversizedBufferCount = try c.decodeIfPresent(UInt64.self, forKey: .oversizedBufferCount) ?? 0
        lastRejectedFrameCount = try c.decodeIfPresent(UInt32.self, forKey: .lastRejectedFrameCount)
        restartCount = try c.decodeIfPresent(Int.self, forKey: .restartCount) ?? 0
        scheduledRetryCount = try c.decodeIfPresent(Int.self, forKey: .scheduledRetryCount) ?? 0
        cancelledRetryCount = try c.decodeIfPresent(Int.self, forKey: .cancelledRetryCount) ?? 0
        successfulRecoveryCount = try c.decodeIfPresent(Int.self, forKey: .successfulRecoveryCount) ?? 0
        mediaResetCount = try c.decodeIfPresent(Int.self, forKey: .mediaResetCount) ?? 0
        categoryGuardCount = try c.decodeIfPresent(Int.self, forKey: .categoryGuardCount) ?? 0
        categoryRepairSuccessCount = try c.decodeIfPresent(Int.self, forKey: .categoryRepairSuccessCount) ?? 0
        categoryRepairFailureCount = try c.decodeIfPresent(Int.self, forKey: .categoryRepairFailureCount) ?? 0
        categoryRepairSuppressedCount = try c.decodeIfPresent(Int.self, forKey: .categoryRepairSuppressedCount) ?? 0
        lastCategoryRepairError = try c.decodeIfPresent(String.self, forKey: .lastCategoryRepairError)
        preferredInputGuardSuppressedCount = try c.decodeIfPresent(Int.self, forKey: .preferredInputGuardSuppressedCount) ?? 0
        lastActivationError = try c.decodeIfPresent(String.self, forKey: .lastActivationError)
        lastPersistenceError = try c.decodeIfPresent(String.self, forKey: .lastPersistenceError)
        interruptions = try c.decodeIfPresent([InterruptionEvent].self, forKey: .interruptions) ?? []
        backgroundEvents = try c.decodeIfPresent([BackgroundTransitionEvent].self, forKey: .backgroundEvents) ?? []
        backgroundIntervals = try c.decodeIfPresent([BackgroundIntervalRecord].self, forKey: .backgroundIntervals) ?? []
        latestSession = try c.decodeIfPresent(AudioSessionSnapshot.self, forKey: .latestSession)
        sessionHistory = try c.decodeIfPresent([AudioSessionSnapshot].self, forKey: .sessionHistory) ?? []
        droppedSessionHistoryCount = try c.decodeIfPresent(Int.self, forKey: .droppedSessionHistoryCount) ?? 0
        otherAudioPlayingNow = try c.decodeIfPresent(Bool.self, forKey: .otherAudioPlayingNow) ?? false
        otherAudioEverPlaying = try c.decodeIfPresent(Bool.self, forKey: .otherAudioEverPlaying) ?? false
        otherAudioSampledPlayingCount = try c.decodeIfPresent(Int.self, forKey: .otherAudioSampledPlayingCount) ?? 0
        otherAudioSampleCount = try c.decodeIfPresent(Int.self, forKey: .otherAudioSampleCount) ?? 0
        otherAudioExpectedSampleCount = try c.decodeIfPresent(Int.self, forKey: .otherAudioExpectedSampleCount) ?? 0
        otherAudioMissingIntervalCount = try c.decodeIfPresent(Int.self, forKey: .otherAudioMissingIntervalCount) ?? 0
        otherAudioMissingSamplingSeconds = try c.decodeIfPresent(Double.self, forKey: .otherAudioMissingSamplingSeconds) ?? 0
        otherAudioLongestObservedAbsenceSeconds = try c.decodeIfPresent(Double.self, forKey: .otherAudioLongestObservedAbsenceSeconds) ?? 0
        otherAudioLongestSamplingGapSeconds = try c.decodeIfPresent(Double.self, forKey: .otherAudioLongestSamplingGapSeconds) ?? 0
    }

    public mutating func recordOtherAudioSample(
        isPlaying: Bool,
        expectedSamples: Int? = nil,
        samplingGapSeconds: Double? = nil,
        currentAbsenceSeconds: Double? = nil
    ) {
        otherAudioPlayingNow = isPlaying
        otherAudioSampleCount += 1
        if isPlaying {
            otherAudioEverPlaying = true
            otherAudioSampledPlayingCount += 1
        }
        if let expectedSamples {
            otherAudioExpectedSampleCount = max(otherAudioSampleCount, expectedSamples)
        } else {
            otherAudioExpectedSampleCount = max(otherAudioExpectedSampleCount + 1, otherAudioSampleCount)
        }
        if let samplingGapSeconds, samplingGapSeconds.isFinite, samplingGapSeconds > 0 {
            if samplingGapSeconds > otherAudioLongestSamplingGapSeconds {
                otherAudioLongestSamplingGapSeconds = samplingGapSeconds
            }
            if samplingGapSeconds > 1.5 {
                otherAudioMissingIntervalCount += 1
                otherAudioMissingSamplingSeconds += samplingGapSeconds
            }
        }
        if let currentAbsenceSeconds, currentAbsenceSeconds.isFinite, currentAbsenceSeconds > otherAudioLongestObservedAbsenceSeconds {
            otherAudioLongestObservedAbsenceSeconds = currentAbsenceSeconds
        }
    }

    public mutating func appendBackgroundEvent(
        _ event: BackgroundTransitionEvent,
        maxEntries: Int = CaptureDiagnosticsSnapshot.maxBackgroundEventEntries
    ) {
        backgroundEvents.append(event)
        if backgroundEvents.count > maxEntries {
            backgroundEvents.removeFirst(backgroundEvents.count - maxEntries)
        }
    }

    public mutating func appendSessionSnapshot(
        _ entry: AudioSessionSnapshot,
        maxEntries: Int = CaptureDiagnosticsSnapshot.maxSessionHistoryEntries
    ) {
        latestSession = entry
        sessionHistory.append(entry)
        if sessionHistory.count > maxEntries {
            let overflow = sessionHistory.count - maxEntries
            sessionHistory.removeFirst(overflow)
            droppedSessionHistoryCount += overflow
        }
    }

    public var hasSessionData: Bool {
        startedAt != nil
            || callbackCount > 0
            || !interruptions.isEmpty
            || !sessionHistory.isEmpty
            || !backgroundIntervals.isEmpty
            || restartCount > 0
            || categoryGuardCount > 0
            || mediaResetCount > 0
            || renderErrorCount > 0
    }

    private static func compareIntervalsForLongest(
        _ lhs: BackgroundIntervalRecord,
        _ rhs: BackgroundIntervalRecord
    ) -> Bool {
        if lhs.durationSeconds != rhs.durationSeconds {
            return lhs.durationSeconds < rhs.durationSeconds
        }
        if lhs.unmutedDurationSeconds != rhs.unmutedDurationSeconds {
            return lhs.unmutedDurationSeconds < rhs.unmutedDurationSeconds
        }
        return lhs.startedAt < rhs.startedAt
    }

    public var longestBackgroundInterval: BackgroundIntervalRecord? {
        backgroundIntervals.max(by: Self.compareIntervalsForLongest)
    }

    /// The single background interval evaluated for the verdict and displayed beside it.
    public var verdictBackgroundInterval: BackgroundIntervalRecord? {
        guard !backgroundIntervals.isEmpty else { return nil }
        let qualifying = backgroundIntervals.filter { $0.qualifiesForPass }
        if let bestQualifying = qualifying.max(by: Self.compareIntervalsForLongest) {
            return bestQualifying
        }
        return longestBackgroundInterval
    }

    public var longestUninterruptedBackgroundSeconds: Double {
        longestBackgroundInterval?.durationSeconds ?? 0
    }

    public func formattedVerdictBackgroundTime() -> String {
        guard let bg = verdictBackgroundInterval else { return "00:00" }
        if bg.mutedDurationSeconds > 0 {
            return "\(Self.formatClockDuration(bg.durationSeconds)) (\(Self.formatClockDuration(bg.unmutedDurationSeconds)) unmuted)"
        }
        return Self.formatClockDuration(bg.durationSeconds)
    }

    public func formattedVerdictLongestGap() -> String {
        if let bg = verdictBackgroundInterval {
            if bg.callbackCount == 0 {
                return bg.durationSeconds > 0 ? "No callbacks (\(Self.formatGapDuration(bg.longestGapSeconds)))" : "—"
            }
            guard bg.longestGapSeconds > 0 || bg.callbackCount >= 2 else { return "—" }
            return Self.formatGapDuration(bg.longestGapSeconds)
        }
        if hasSessionData && callbackCount == 0 && elapsedSeconds > 0 {
            return "No callbacks"
        }
        return "—"
    }

    public var verdictGapsOverOneSecond: UInt64 {
        verdictBackgroundInterval?.gapsOverOneSecond ?? 0
    }

    public func verdictHasGapFault(isActive: Bool = false) -> Bool {
        if let bg = verdictBackgroundInterval {
            return bg.hasGapFault || (bg.callbackCount == 0 && !isActive && bg.durationSeconds > 0)
        }
        return hasSessionData && callbackCount == 0 && (!isActive || elapsedSeconds > 2.0)
    }

    public var verdictHasSilentInputFault: Bool {
        verdictBackgroundInterval?.hasSilentInputFault ?? false
    }

    public func formattedVerdictSilentInputSummary() -> String {
        guard let bg = verdictBackgroundInterval, bg.exactZeroUnmutedSeconds > 0 else {
            return "0.0 s"
        }
        let base = "\(silentInput.formattedDuration(bg.exactZeroUnmutedSeconds)) (longest \(silentInput.formattedDuration(bg.longestExactZeroRunSeconds)))"
        return bg.hasSilentInputFault ? "\(base) — Fault" : base
    }

    public static func formatClockDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    public static func formatGapDuration(_ seconds: Double) -> String {
        if seconds >= 60.0 {
            let total = Int(seconds.rounded(.down))
            let minutes = total / 60
            let secs = total % 60
            return String(format: "%dm %02ds", minutes, secs)
        }
        if seconds >= 1.0 {
            return String(format: "%.2f s", seconds)
        }
        return String(format: "%.1f ms", seconds * 1000.0)
    }

    public func formattedElapsedTime() -> String {
        Self.formatClockDuration(elapsedSeconds)
    }

    public func formattedLongestBackgroundTime() -> String {
        Self.formatClockDuration(longestUninterruptedBackgroundSeconds)
    }

    public func formattedRenderedAudioDuration() -> String {
        Self.formatClockDuration(renderedAudioSeconds)
    }

    public func formattedLongestGap() -> String {
        if callbackCount == 0 {
            return hasSessionData && elapsedSeconds > 0 ? "No callbacks" : "—"
        }
        guard longestGapSeconds > 0 || callbackCount >= 2 else { return "—" }
        return Self.formatGapDuration(longestGapSeconds)
    }

    public func formattedTimeSinceLastCallback() -> String {
        guard let timeSinceLastCallbackSeconds else {
            return callbackCount == 0 && hasSessionData ? "No callbacks" : "—"
        }
        return Self.formatGapDuration(timeSinceLastCallbackSeconds)
    }

    public func formattedStartupLatency() -> String {
        guard let startupLatencySeconds else {
            return callbackCount == 0 && hasSessionData ? "No callbacks" : "—"
        }
        return Self.formatGapDuration(startupLatencySeconds)
    }

    public func formattedCallbackSizes() -> String {
        let rate = (latestSession?.sampleRate ?? 0) > 0 ? (latestSession?.sampleRate ?? format.sampleRate) : format.sampleRate
        return callbackSizeSpread.formattedSummary(sampleRate: rate)
    }

    public func formattedOtherAudioSummary(isRunning: Bool) -> String {
        guard otherAudioSampleCount > 0 else {
            return "Not sampled (0 samples)"
        }
        let expected = max(otherAudioExpectedSampleCount, otherAudioSampleCount)
        let missingText = otherAudioMissingIntervalCount > 0
            ? ", \(otherAudioMissingIntervalCount) missed intervals (\(Self.formatGapDuration(otherAudioMissingSamplingSeconds)) unsampled)"
            : ""
        let absenceText = otherAudioLongestObservedAbsenceSeconds > 0
            ? ", max absence \(Self.formatGapDuration(otherAudioLongestObservedAbsenceSeconds))"
            : ""

        if otherAudioSampledPlayingCount == 0 {
            return "No (0/\(otherAudioSampleCount), expected \(expected)\(missingText)\(absenceText))"
        }
        if otherAudioSampledPlayingCount == otherAudioSampleCount && otherAudioMissingIntervalCount == 0 {
            let nowSuffix = isRunning ? (otherAudioPlayingNow ? ", playing now" : ", not playing now") : ""
            return "Yes (\(otherAudioSampledPlayingCount)/\(otherAudioSampleCount), expected \(expected)\(nowSuffix))"
        }
        let nowSuffix = isRunning ? (otherAudioPlayingNow ? ", now playing" : ", now silent") : ""
        return "Partial (\(otherAudioSampledPlayingCount)/\(otherAudioSampleCount), expected \(expected)\(missingText)\(absenceText)\(nowSuffix))"
    }

    /// Computes a one-line verdict in precedence order:
    /// 1. Unexpected termination -> Incomplete
    /// 2. Fault inside the evaluated background interval -> Failed
    /// 3. Interval mostly muted or under 30 minutes unmuted -> Too short or muted (not a failure)
    /// 4. Otherwise -> Passed
    public func verdict(isActive: Bool = false) -> CaptureVerdict {
        guard hasSessionData || isActive else {
            return CaptureVerdict(kind: .noRun, summary: "No capture run recorded yet.")
        }

        if endedBySystem && !isActive {
            return CaptureVerdict(
                kind: .incomplete,
                summary: "Incomplete — session ended unexpectedly; results through last checkpoint."
            )
        }

        if let bgInterval = verdictBackgroundInterval {
            let hasGapFault = bgInterval.hasGapFault
            let hasSilentFault = bgInterval.hasSilentInputFault

            if bgInterval.callbackCount == 0 && (!isActive || bgInterval.durationSeconds > GapStatistics.defaultGapThresholdSeconds) {
                return CaptureVerdict(
                    kind: .failed,
                    summary: "Failed — no audio callbacks received in background."
                )
            }
            if hasGapFault && hasSilentFault {
                return CaptureVerdict(
                    kind: .failed,
                    summary: "Failed — gap over 1 second (\(Self.formatGapDuration(bgInterval.longestGapSeconds))) and silent microphone fault in background."
                )
            }
            if hasGapFault {
                return CaptureVerdict(
                    kind: .failed,
                    summary: "Failed — gap over 1 second (\(Self.formatGapDuration(bgInterval.longestGapSeconds))) in background."
                )
            }
            if hasSilentFault {
                return CaptureVerdict(
                    kind: .failed,
                    summary: "Failed — silent microphone fault (\(silentInput.formattedDuration(bgInterval.longestExactZeroRunSeconds)) exact zero) in background."
                )
            }

            let bgFormatted = Self.formatClockDuration(bgInterval.durationSeconds)
            let bgMutedFormatted = Self.formatClockDuration(bgInterval.mutedDurationSeconds)
            let bgUnmutedFormatted = Self.formatClockDuration(bgInterval.unmutedDurationSeconds)

            if bgInterval.isMostlyMuted {
                if isActive {
                    return CaptureVerdict(
                        kind: .tooShort,
                        summary: "Muted so far — \(bgMutedFormatted) muted of \(bgFormatted) in background (\(bgUnmutedFormatted) unmuted; need 30:00 unmuted)."
                    )
                }
                return CaptureVerdict(
                    kind: .tooShort,
                    summary: "Too short or muted — \(bgMutedFormatted) muted of \(bgFormatted) in background (\(bgUnmutedFormatted) unmuted; need 30:00 unmuted; not a failure)."
                )
            }

            if bgInterval.unmutedDurationSeconds >= CaptureVerdict.targetBackgroundSeconds {
                let passDurationText = bgInterval.mutedDurationSeconds > 0 ? "\(bgUnmutedFormatted) unmuted" : bgFormatted
                return CaptureVerdict(
                    kind: .passed,
                    summary: "Passed — \(passDurationText) in background, no gaps over 1 s, no silent mic fault."
                )
            }

            if bgInterval.mutedDurationSeconds > 0 {
                if isActive {
                    return CaptureVerdict(
                        kind: .tooShort,
                        summary: "Too short so far — \(bgUnmutedFormatted) unmuted of \(bgFormatted) in background (\(bgMutedFormatted) muted; need 30:00 unmuted)."
                    )
                }
                return CaptureVerdict(
                    kind: .tooShort,
                    summary: "Too short or muted — \(bgUnmutedFormatted) unmuted of \(bgFormatted) in background (\(bgMutedFormatted) muted; need 30:00 unmuted; not a failure)."
                )
            }

            if isActive {
                return CaptureVerdict(
                    kind: .tooShort,
                    summary: "Too short so far — \(bgFormatted) in background (need 30:00)."
                )
            }
            return CaptureVerdict(
                kind: .tooShort,
                summary: "Too short — \(bgFormatted) in background (need 30:00; not a failure)."
            )
        }

        if callbackCount == 0 && (!isActive || elapsedSeconds > 2.0) {
            return CaptureVerdict(kind: .failed, summary: "Failed — no audio callbacks received.")
        }

        if isActive {
            return CaptureVerdict(
                kind: .tooShort,
                summary: "Too short so far — 00:00 in background (need 30:00)."
            )
        }
        return CaptureVerdict(
            kind: .tooShort,
            summary: "Too short — 00:00 in background (need 30:00; not a failure)."
        )
    }

    public static func stateDescription(_ state: CaptureState, muted: Bool) -> String {
        switch state {
        case .off:
            return "Stopped"
        case .starting:
            return "Starting"
        case .recovering:
            return "Recovering"
        case .running:
            return muted ? "Capturing (Muted)" : "Capturing"
        case .permissionDenied:
            return "Permission Denied"
        case .noInputAvailable:
            return "No Input Available"
        case .microphoneCoveredOrMuted(let reason):
            return reason.isEmpty ? "Microphone Covered or Muted" : "Microphone Covered or Muted — \(reason)"
        case .interrupted(let reason):
            return reason.isEmpty ? "Interrupted" : "Interrupted — \(reason)"
        case .needsForeground:
            return "Needs Foreground — Open SkyMic to resume"
        case .needsUserStart:
            return "Needs Start — Audio service restarted"
        case .hardwareFailure:
            return "Hardware Failure"
        }
    }

    public func formattedReport(timeZone: TimeZone = .current) -> String {
        let dateFormatter = ISO8601DateFormatter()
        dateFormatter.timeZone = timeZone
        dateFormatter.formatOptions = [.withInternetDateTime]

        let timeOnlyFormatter = DateFormatter()
        timeOnlyFormatter.timeZone = timeZone
        timeOnlyFormatter.locale = Locale(identifier: "en_US_POSIX")
        timeOnlyFormatter.dateFormat = "HH:mm:ss"

        let effectiveRate = (latestSession?.sampleRate ?? 0) > 0 ? (latestSession?.sampleRate ?? format.sampleRate) : format.sampleRate
        let computedVerdict = verdict(isActive: wasActiveOnSave)

        var lines: [String] = []
        lines.append("SkyMic Capture Results")
        lines.append("Verdict: \(computedVerdict.summary)")
        lines.append("Longest uninterrupted time in background: \(formattedVerdictBackgroundTime())")
        lines.append("Longest callback gap: \(formattedVerdictLongestGap())")
        lines.append("Gaps over 1 second: \(verdictGapsOverOneSecond)")
        lines.append("Silent microphone time (unmuted exact zero): \(formattedVerdictSilentInputSummary())")
        lines.append("")
        lines.append("Status: \(Self.stateDescription(captureState, muted: muted))")
        if endedBySystem {
            lines.append("Termination: Session ended unexpectedly; results through last checkpoint.")
        }
        if let startedAt {
            lines.append("Started: \(dateFormatter.string(from: startedAt))")
        }
        if let endedAt {
            lines.append("Ended: \(dateFormatter.string(from: endedAt))")
        }
        if let lastUpdatedAt {
            lines.append("Last checkpoint: \(dateFormatter.string(from: lastUpdatedAt))")
        }
        if let lastConfirmedCallbackAt {
            lines.append("Last confirmed callback: \(dateFormatter.string(from: lastConfirmedCallbackAt))")
        }
        if let lastPersistenceError, !lastPersistenceError.isEmpty {
            lines.append("Persistence error: \(lastPersistenceError)")
        }

        lines.append("Total session duration (monotonic): \(formattedElapsedTime())")
        lines.append("Rendered audio duration: \(formattedRenderedAudioDuration()) (\(String(format: "%.2f s", renderedAudioSeconds)))")
        lines.append("Muted duration (session): \(Self.formatClockDuration(mutedDurationSeconds))\(wasMutedDuringSession ? " (muted during session)" : "")")
        lines.append("Session longest callback gap: \(formattedLongestGap())")
        lines.append("Session gaps over 1 second: \(gapsOverOneSecond)")
        lines.append("Startup latency (first callback): \(formattedStartupLatency())")
        lines.append("Time since last successful callback: \(formattedTimeSinceLastCallback())")

        if let longestBG = longestBackgroundInterval {
            let bgGapText = longestBG.callbackCount == 0 && longestBG.durationSeconds > 0
                ? "No callbacks (\(Self.formatGapDuration(longestBG.longestGapSeconds)))"
                : (longestBG.longestGapSeconds > 0 ? Self.formatGapDuration(longestBG.longestGapSeconds) : "—")
            lines.append(
                "Longest background interval: \(Self.formatClockDuration(longestBG.durationSeconds)) "
                + "(callbacks: \(longestBG.callbackCount), rendered: \(Self.formatClockDuration(longestBG.renderedAudioSeconds)), "
                + "muted: \(Self.formatClockDuration(longestBG.mutedDurationSeconds)), "
                + "unmuted: \(Self.formatClockDuration(longestBG.unmutedDurationSeconds)), "
                + "longest gap: \(bgGapText), gaps > 1 s: \(longestBG.gapsOverOneSecond), "
                + "zero-input: \(silentInput.formattedDuration(longestBG.exactZeroUnmutedSeconds)), "
                + "zero-input fault: \(longestBG.hasSilentInputFault ? "YES" : "No"))"
            )
        } else {
            lines.append("Longest background interval: None (00:00)")
        }

        if !backgroundIntervals.isEmpty {
            lines.append("Background intervals (\(backgroundIntervals.count)):")
            for interval in backgroundIntervals {
                let endText = interval.endedAt.map { timeOnlyFormatter.string(from: $0) } ?? "ongoing"
                lines.append(
                    "- \(timeOnlyFormatter.string(from: interval.startedAt))–\(endText): "
                    + "\(Self.formatClockDuration(interval.durationSeconds)), callbacks=\(interval.callbackCount), "
                    + "rendered=\(String(format: "%.2f s", interval.renderedAudioSeconds)), "
                    + "muted=\(String(format: "%.2f s", interval.mutedDurationSeconds)), "
                    + "longestGap=\(Self.formatGapDuration(interval.longestGapSeconds)), "
                    + "gaps>1s=\(interval.gapsOverOneSecond), zeroFault=\(interval.hasSilentInputFault ? "YES" : "No")"
                )
            }
        }

        if !backgroundEvents.isEmpty {
            lines.append("Background transitions (\(backgroundEvents.count)):")
            for event in backgroundEvents {
                lines.append(
                    "- \(timeOnlyFormatter.string(from: event.timestamp)) (+\(Self.formatClockDuration(event.monotonicOffsetSeconds))): "
                    + "\(event.kind.label) [callbacks=\(event.callbackCount), rendered=\(String(format: "%.2f s", event.renderedAudioSeconds))]"
                )
            }
        }

        var vpLine = "Voice processing: \(voiceProcessingSetting.rawValue.capitalized) (active: \(voiceProcessingActive ? "On" : "Off"))"
        if let diag = audioUnitDiagnostics {
            vpLine += " [silent output: \(diag.silentOutputSummary)]"
        } else if let silentRender = voiceProcessingSilentOutputRender {
            vpLine += " [VPIO silent output configured: \(silentRender ? "Yes" : "No")]"
        }
        lines.append(vpLine)

        if let diag = audioUnitDiagnostics {
            if let effMax = diag.effectiveMaxFramesPerSlice {
                let setStatusText = diag.maxFramesPerSliceSetStatus.map { $0 == 0 ? "OK" : "OSStatus \($0)" } ?? "unknown"
                lines.append("Negotiated max frames per slice: \(effMax) (requested \(diag.requestedMaxFramesPerSlice), set \(setStatusText))")
            }
            if diag.useVoiceProcessing {
                let bypassText = diag.bypassVoiceProcessingReadback.map(String.init) ?? "unknown"
                let muteText = diag.muteUplinkReadback.map(String.init) ?? "unknown"
                lines.append("VPIO verification: bypass=\(bypassText), muteUplink=\(muteText), ducking=\(diag.duckingSummary)")
                lines.append("VPIO silent output callbacks observed: \(diag.silentOutputCallbackCount) current unit (\(diag.sessionSilentOutputCallbackCount) session total)")
            }
        }

        lines.append("Capture client format: \(Int(format.sampleRate.rounded())) Hz, \(format.channels) ch")

        if let latest = latestSession {
            lines.append("Latest session (\(latest.trigger)):")
            lines.append("  Category: \(latest.category)")
            lines.append("  Mode: \(latest.mode)")
            lines.append("  Options: \(latest.formattedOptions)")
            lines.append("  Input port: \(latest.inputPort)")
            lines.append("  Output port: \(latest.outputPort)")
            lines.append("  Sample rate: \(latest.formattedSampleRate)")
            lines.append("  IO buffer duration: \(latest.formattedBufferDuration)")
            lines.append("  Channel count: \(latest.channelCount)")
        } else {
            lines.append("Latest session: None")
        }

        lines.append("Audio callbacks: \(callbackCount)\(callbackCount == 0 && hasSessionData ? " (ZERO successful callbacks)" : "")")
        lines.append("Callback sizes: \(callbackSizeSpread.formattedSummary(sampleRate: effectiveRate))")
        if !callbackSizeSpread.buckets.isEmpty {
            lines.append("Callback size distribution: \(callbackSizeSpread.formattedDistribution(sampleRate: effectiveRate))")
        }

        var renderErrLine = "Render errors: \(renderErrorCount)"
        if let lastErr = lastRenderError, renderErrorCount > 0 {
            renderErrLine += " (last OSStatus: \(lastErr)"
            if let ts = lastRenderErrorAt {
                renderErrLine += " at \(dateFormatter.string(from: ts))"
            }
            renderErrLine += ")"
        }
        lines.append(renderErrLine)

        var oversizedLine = "Oversized buffers rejected: \(oversizedBufferCount)"
        if let rejected = lastRejectedFrameCount, oversizedBufferCount > 0 {
            oversizedLine += " (last rejected: \(rejected) fr)"
        }
        lines.append(oversizedLine)

        lines.append(
            "Exact-zero input (unmuted): \(silentInput.formattedDuration(silentInput.totalExactZeroSeconds)) "
            + "(longest run: \(silentInput.formattedDuration(silentInput.longestExactZeroRunSeconds)), "
            + "runs > 1 s: \(silentInput.runsOverOneSecond), "
            + "zero callbacks: \(silentInput.exactZeroCallbacks))"
        )
        lines.append("Silent-input fault: \(silentInput.hasFault ? "YES" : "No")")
        lines.append(
            "Restarts: \(restartCount) (scheduled retries: \(scheduledRetryCount), "
            + "cancelled retries: \(cancelledRetryCount), successful recoveries: \(successfulRecoveryCount))"
        )
        lines.append("Media service resets: \(mediaResetCount)")
        var catLine = "Category guard drift triggers: \(categoryGuardCount) "
            + "(repaired: \(categoryRepairSuccessCount), failed: \(categoryRepairFailureCount), suppressed: \(categoryRepairSuppressedCount))"
        if let lastCatErr = lastCategoryRepairError, !lastCatErr.isEmpty {
            catLine += " [last error: \(lastCatErr)]"
        }
        lines.append(catLine)
        lines.append("Preferred-input loop guard suppressions: \(preferredInputGuardSuppressedCount)")
        if let lastActivationError, !lastActivationError.isEmpty {
            lines.append("Last activation error: \(lastActivationError)")
        }

        let otherAudioText: String
        if otherAudioSampleCount > 0 {
            let expected = max(otherAudioExpectedSampleCount, otherAudioSampleCount)
            otherAudioText = "\(otherAudioSampledPlayingCount)/\(otherAudioSampleCount) positive "
                + "(expected: \(expected), missing intervals: \(otherAudioMissingIntervalCount), "
                + "missing sampling time: \(Self.formatGapDuration(otherAudioMissingSamplingSeconds)), "
                + "longest absence: \(Self.formatGapDuration(otherAudioLongestObservedAbsenceSeconds)), "
                + "longest sampling gap: \(Self.formatGapDuration(otherAudioLongestSamplingGapSeconds)), "
                + "now: \(otherAudioPlayingNow ? "Yes" : "No"))"
        } else {
            otherAudioText = "Not sampled (0 samples)"
        }
        lines.append("Other audio playing: \(otherAudioText)")

        if interruptions.isEmpty {
            lines.append("Interruptions: None")
        } else {
            lines.append("Interruptions (\(interruptions.count)):")
            for event in interruptions {
                lines.append("- \(timeOnlyFormatter.string(from: event.timestamp)) (\(dateFormatter.string(from: event.timestamp))): \(event.reason)")
            }
        }

        if sessionHistory.isEmpty {
            lines.append("Session & route history: None")
        } else {
            var header = "Session & route history (\(sessionHistory.count))"
            if droppedSessionHistoryCount > 0 {
                header += " (\(droppedSessionHistoryCount) older entries omitted)"
            }
            lines.append("\(header):")
            for entry in sessionHistory {
                lines.append(
                    "- \(timeOnlyFormatter.string(from: entry.timestamp)) [\(entry.trigger)] "
                    + "cat=\(entry.category) mode=\(entry.mode) opts=[\(entry.formattedOptions)] "
                    + "in=\(entry.inputPort) out=\(entry.outputPort) "
                    + "rate=\(entry.formattedSampleRate) buf=\(entry.formattedBufferDuration) ch=\(entry.channelCount)"
                )
            }
        }

        return lines.joined(separator: "\n")
    }
}
