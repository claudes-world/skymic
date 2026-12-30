// SPDX-License-Identifier: MIT

import AudioToolbox
import AVFoundation
import Foundation
import MicLinkCore

// AVAudioSession configuration and route policy controller.
// Adapted from Remote Microphone (https://github.com/wherexml/remote-microphone,
// Copyright (c) 2026 Remote Microphone contributors, licensed under the MIT License):
// .playAndRecord with .mixWithOthers audio session baseline.
// Changed for SkyMic: added voice-processing mode switching, opt-in Bluetooth HFP input,
// bounded category-repair guard, and PreferredInputLoopGuard.
// See LICENSE, NOTICE, and THIRD-PARTY.md.

final class AudioSessionController: AudioSessionControlling {
    private static let maxCategoryRepairsInWindow = 5
    private static let categoryRepairWindowSeconds: Double = 10.0

    private let session: AVAudioSession
    private var preferredInputGuard = PreferredInputLoopGuard()
    private var recentCategoryRepairTimes: [Double] = []

    init(session: AVAudioSession = .sharedInstance()) {
        self.session = session
    }

    var recordPermissionDenied: Bool {
        AVAudioApplication.shared.recordPermission == .denied
    }

    var isInputAvailable: Bool {
        if !session.isInputAvailable {
            return false
        }
        if let available = session.availableInputs, available.isEmpty, session.currentRoute.inputs.isEmpty {
            return false
        }
        return true
    }

    var isSystemInputMuted: Bool {
        AVAudioApplication.shared.isInputMuted
    }

    var preferredInputSuppressedCount: Int {
        preferredInputGuard.suppressedCount
    }

    func requiredOptions(for settings: CaptureSettings) -> AVAudioSession.CategoryOptions {
        var options: AVAudioSession.CategoryOptions = [
            .mixWithOthers,
            .defaultToSpeaker,
            .allowBluetoothA2DP,
        ]
        if settings.bluetoothMic {
            options.insert(.bluetoothHandsFree)
        }
        return options
    }

    func resolveVoiceProcessing(for settings: CaptureSettings) -> Bool {
        settings.voiceProcessing.isEnabled
    }

    /// Configures AVAudioSession for capture and optionally activates it.
    /// Returns the resolved voice processing state and the actual hardware sample rate.
    @discardableResult
    func configure(
        settings: CaptureSettings,
        activate: Bool,
        now: Double
    ) throws -> (voiceProcessingActive: Bool, sampleRate: Double) {
        let vpActive = resolveVoiceProcessing(for: settings)
        let mode: AVAudioSession.Mode = vpActive ? .voiceChat : .default
        let options = requiredOptions(for: settings)

        try session.setCategory(.playAndRecord, mode: mode, options: options)
        // Preferred rate and IO buffer duration are hints only; 10.67 ms (512 frames @ 48 kHz) or other sizes are valid.
        try? session.setPreferredSampleRate(48_000)
        try? session.setPreferredIOBufferDuration(0.010)
        try? session.setPrefersNoInterruptionsFromSystemAlerts(true)

        if activate {
            try session.setActive(true)
        }

        _ = applyPreferredInput(
            settings: settings,
            voiceProcessingActive: vpActive,
            isTopologyChange: true,
            now: now
        )

        let rate = session.sampleRate > 0 ? session.sampleRate : 48_000
        return (vpActive, rate)
    }

    /// Mode `.voiceChat` implicitly enables `.allowBluetoothHFP`. When the user has not enabled
    /// Bluetooth microphone capture, avoid Bluetooth HFP input by preferring the built-in mic
    /// (without overriding wired headsets or USB microphones, and guarded against route-change loops).
    @discardableResult
    func applyPreferredInput(
        settings: CaptureSettings,
        voiceProcessingActive: Bool,
        isTopologyChange: Bool,
        now: Double
    ) -> Bool {
        let currentInput = session.currentRoute.inputs.first
        let currentPreferred = session.preferredInput

        if settings.bluetoothMic {
            guard preferredInputGuard.shouldApply(
                desiredUID: nil,
                currentInputUID: currentInput?.uid,
                currentPreferredUID: currentPreferred?.uid,
                isTopologyChange: isTopologyChange,
                now: now
            ) else {
                return false
            }
            try? session.setPreferredInput(nil)
            return true
        }

        // Respect wired headsets and USB microphones when they are active; only override Bluetooth HFP
        // (or proactively select built-in mic on voiceChat when HFP is available and no external wired/USB mic is active).
        let isExternalNonBluetoothInput: Bool
        if let portType = currentInput?.portType {
            isExternalNonBluetoothInput = portType != .builtInMic && portType != .bluetoothHFP
        } else {
            isExternalNonBluetoothInput = false
        }
        guard !isExternalNonBluetoothInput else {
            return false
        }

        let bluetoothHFPActiveOrAvailable = (currentInput?.portType == .bluetoothHFP)
            || (voiceProcessingActive && (session.availableInputs?.contains(where: { $0.portType == .bluetoothHFP }) ?? false))

        guard bluetoothHFPActiveOrAvailable else {
            return false
        }

        guard let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else {
            return false
        }

        guard preferredInputGuard.shouldApply(
            desiredUID: builtIn.uid,
            currentInputUID: currentInput?.uid,
            currentPreferredUID: currentPreferred?.uid,
            isTopologyChange: isTopologyChange,
            now: now
        ) else {
            return false
        }

        try? session.setPreferredInput(builtIn)
        return true
    }

    /// Verifies that the audio session still has `.playAndRecord`, expected mode, and all required options
    /// (notably `.mixWithOthers`), without triggering on `.voiceChat`'s documented side effect
    /// of adding `.allowBluetoothHFP`. Bounds repeated repair attempts, checks errors, and verifies readback.
    func guardCategory(
        settings: CaptureSettings,
        voiceProcessingActive: Bool,
        now: Double
    ) -> CategoryGuardOutcome {
        let required = requiredOptions(for: settings)
        let expectedMode: AVAudioSession.Mode = voiceProcessingActive ? .voiceChat : .default

        func sessionMatchesExpected() -> Bool {
            let actual = session.categoryOptions
            return session.category == .playAndRecord
                && session.mode == expectedMode
                && required.isSubset(of: actual)
                && !actual.contains(.duckOthers)
        }

        if sessionMatchesExpected() {
            return .unchanged
        }

        if now.isFinite {
            recentCategoryRepairTimes.removeAll { now - $0 >= Self.categoryRepairWindowSeconds }
            guard recentCategoryRepairTimes.count < Self.maxCategoryRepairsInWindow else {
                return .suppressed("Category repair rate limit reached (\(Self.maxCategoryRepairsInWindow) attempts in \(Int(Self.categoryRepairWindowSeconds)) s)")
            }
            recentCategoryRepairTimes.append(now)
        }

        do {
            try session.setCategory(.playAndRecord, mode: expectedMode, options: required)
            try? session.setPreferredSampleRate(48_000)
            try? session.setPreferredIOBufferDuration(0.010)
            try? session.setPrefersNoInterruptionsFromSystemAlerts(true)
            _ = applyPreferredInput(
                settings: settings,
                voiceProcessingActive: voiceProcessingActive,
                isTopologyChange: false,
                now: now
            )
        } catch {
            return .failed(Self.describeError(error))
        }

        guard sessionMatchesExpected() else {
            let actualCat = Self.formatCategory(session.category)
            let actualMode = Self.formatMode(session.mode)
            let actualOpts = Self.formatOptions(session.categoryOptions).joined(separator: ", ")
            return .failed("Readback mismatch after setCategory (category=\(actualCat), mode=\(actualMode), options=[\(actualOpts)])")
        }

        return .repaired
    }

    func snapshot(trigger: String) -> AudioSessionSnapshot {
        let route = session.currentRoute
        let inputPort = Self.formatPorts(route.inputs)
        let outputPort = Self.formatPorts(route.outputs)
        let channels = session.inputNumberOfChannels > 0
            ? session.inputNumberOfChannels
            : (route.inputs.first?.channels?.count ?? 0)

        return AudioSessionSnapshot(
            timestamp: Date(),
            trigger: trigger,
            category: Self.formatCategory(session.category),
            mode: Self.formatMode(session.mode),
            options: Self.formatOptions(session.categoryOptions),
            inputPort: inputPort,
            outputPort: outputPort,
            sampleRate: session.sampleRate,
            ioBufferDurationSeconds: session.ioBufferDuration,
            channelCount: channels
        )
    }

    func deactivate() {
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }

    func resetAfterMediaServicesReset() {
        preferredInputGuard.reset()
        recentCategoryRepairTimes.removeAll()
    }

    var currentSampleRate: Double {
        session.sampleRate > 0 ? session.sampleRate : 48_000
    }

    var currentIOBufferDurationSeconds: Double {
        let value = session.ioBufferDuration
        return (value.isFinite && value > 0) ? value : 0.010
    }

    var currentInputLatencySeconds: Double {
        let value = session.inputLatency
        return (value.isFinite && value >= 0) ? value : 0.0
    }

    var isOtherAudioPlaying: Bool {
        session.isOtherAudioPlaying
    }

    var currentInputDescription: String {
        guard let port = session.currentRoute.inputs.first else {
            return "No input"
        }
        switch port.portType {
        case .builtInMic:
            return "Built-in Microphone"
        case .headsetMic:
            return "Wired Headset"
        case .bluetoothHFP:
            return "Bluetooth Headset"
        case .usbAudio:
            return "USB Microphone"
        default:
            return port.portName.isEmpty ? "External Input" : port.portName
        }
    }

    // MARK: - Formatting & Classification Helpers

    static func formatCategory(_ category: AVAudioSession.Category) -> String {
        switch category {
        case .playAndRecord: return "playAndRecord"
        case .playback: return "playback"
        case .record: return "record"
        case .ambient: return "ambient"
        case .soloAmbient: return "soloAmbient"
        case .multiRoute: return "multiRoute"
        default:
            return category.rawValue.replacingOccurrences(of: "AVAudioSessionCategory", with: "")
        }
    }

    static func formatMode(_ mode: AVAudioSession.Mode) -> String {
        switch mode {
        case .default: return "default"
        case .voiceChat: return "voiceChat"
        case .videoChat: return "videoChat"
        case .measurement: return "measurement"
        case .voicePrompt: return "voicePrompt"
        case .spokenAudio: return "spokenAudio"
        case .gameChat: return "gameChat"
        case .moviePlayback: return "moviePlayback"
        case .videoRecording: return "videoRecording"
        default:
            return mode.rawValue.replacingOccurrences(of: "AVAudioSessionMode", with: "")
        }
    }

    static func formatOptions(_ options: AVAudioSession.CategoryOptions) -> [String] {
        var result: [String] = []
        if options.contains(.mixWithOthers) { result.append("mixWithOthers") }
        if options.contains(.duckOthers) { result.append("duckOthers") }
        if options.contains(.bluetoothHandsFree) { result.append("allowBluetoothHFP") }
        if options.contains(.defaultToSpeaker) { result.append("defaultToSpeaker") }
        if options.contains(.interruptSpokenAudioAndMixWithOthers) { result.append("interruptSpokenAudioAndMixWithOthers") }
        if options.contains(.allowBluetoothA2DP) { result.append("allowBluetoothA2DP") }
        if options.contains(.allowAirPlay) { result.append("allowAirPlay") }
        if options.contains(.overrideMutedMicrophoneInterruption) { result.append("overrideMutedMicrophoneInterruption") }
        return result
    }

    static func formatPorts(_ ports: [AVAudioSessionPortDescription]) -> String {
        guard !ports.isEmpty else { return "None" }
        return ports.map { port in
            let typeLabel = formatPortType(port.portType)
            let name = port.portName.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty || name.caseInsensitiveCompare(typeLabel) == .orderedSame {
                return typeLabel
            }
            return "\(name) (\(typeLabel))"
        }.joined(separator: ", ")
    }

    static func formatPortType(_ portType: AVAudioSession.Port) -> String {
        switch portType {
        case .builtInMic: return "builtInMic"
        case .builtInSpeaker: return "builtInSpeaker"
        case .builtInReceiver: return "builtInReceiver"
        case .headphones: return "headphones"
        case .headsetMic: return "headsetMic"
        case .bluetoothA2DP: return "bluetoothA2DP"
        case .bluetoothHFP: return "bluetoothHFP"
        case .bluetoothLE: return "bluetoothLE"
        case .usbAudio: return "usbAudio"
        case .lineIn: return "lineIn"
        case .lineOut: return "lineOut"
        case .airPlay: return "airPlay"
        case .HDMI: return "HDMI"
        case .carAudio: return "carAudio"
        default:
            return portType.rawValue
        }
    }

    static func formatRouteChangeReason(_ reason: AVAudioSession.RouteChangeReason?) -> String {
        guard let reason else { return "Unknown" }
        switch reason {
        case .newDeviceAvailable: return "New device available"
        case .oldDeviceUnavailable: return "Old device unavailable"
        case .categoryChange: return "Category change"
        case .override: return "Override"
        case .wakeFromSleep: return "Wake from sleep"
        case .noSuitableRouteForCategory: return "No suitable route"
        case .routeConfigurationChange: return "Route configuration change"
        case .unknown: return "Unknown"
        @unknown default: return "Other (\(reason.rawValue))"
        }
    }

    static func interruptionReason(from rawReason: AVAudioSession.InterruptionReason?) -> String {
        guard let reason = rawReason else {
            return "System interruption"
        }
        switch reason {
        case .default:
            return "Another app or call"
        case .builtInMicMuted:
            return "Built-in microphone muted or iPad cover closed"
        case .routeDisconnected:
            return "Audio route disconnected"
        default:
            return "System interruption"
        }
    }

    static func interruptionReason(from userInfo: [AnyHashable: Any]?) -> (reason: AVAudioSession.InterruptionReason?, text: String) {
        let parsed = (userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt)
            .flatMap(AVAudioSession.InterruptionReason.init(rawValue:))
        return (parsed, interruptionReason(from: parsed))
    }

    static func extractOSStatus(from error: Error) -> OSStatus? {
        if let runnerError = error as? AudioUnitRunnerError, let status = runnerError.osStatusCode {
            return status
        }
        let nsError = error as NSError
        if nsError.domain == NSOSStatusErrorDomain || nsError.domain == AVFoundationErrorDomain {
            return OSStatus(nsError.code)
        }
        return nil
    }

    /// Returns `true` when iOS explicitly refused recording/activation because the app is in the background.
    /// Does NOT classify `.isBusy` or `.siriIsRecording` as permanent background denial during ongoing interruptions.
    static func isBackgroundRecordingRefused(_ error: Error, isAppActive: Bool) -> Bool {
        guard !isAppActive else { return false }
        guard let code = extractOSStatus(from: error) else { return false }
        let intCode = Int(code)
        return intCode == AVAudioSession.ErrorCode.cannotStartRecording.rawValue
            || intCode == AVAudioSession.ErrorCode.cannotStartPlaying.rawValue
            || intCode == AVAudioSession.ErrorCode.cannotInterruptOthers.rawValue
            || intCode == AVAudioSession.ErrorCode.insufficientPriority.rawValue
            || code == kAudioUnitErr_CannotDoInCurrentContext
    }

    /// Returns `true` when another app or Siri still holds the audio session during an ongoing interruption.
    static func isSessionBusyDuringInterruption(_ error: Error) -> Bool {
        guard let code = extractOSStatus(from: error) else { return false }
        let intCode = Int(code)
        return intCode == AVAudioSession.ErrorCode.isBusy.rawValue
            || intCode == AVAudioSession.ErrorCode.siriIsRecording.rawValue
    }

    static func describeError(_ error: Error) -> String {
        if let code = extractOSStatus(from: error) {
            let intCode = Int(code)
            if intCode == AVAudioSession.ErrorCode.cannotStartRecording.rawValue {
                return "Background recording refused (cannotStartRecording / \(code))"
            }
            if intCode == AVAudioSession.ErrorCode.cannotInterruptOthers.rawValue {
                return "Background activation refused (cannotInterruptOthers / \(code))"
            }
            if intCode == AVAudioSession.ErrorCode.insufficientPriority.rawValue {
                return "Insufficient audio priority (\(code))"
            }
            if intCode == AVAudioSession.ErrorCode.cannotStartPlaying.rawValue {
                return "Background audio refused (cannotStartPlaying / \(code))"
            }
            if intCode == AVAudioSession.ErrorCode.isBusy.rawValue {
                return "Audio session busy (\(code))"
            }
            if intCode == AVAudioSession.ErrorCode.siriIsRecording.rawValue {
                return "Siri is recording (\(code))"
            }
            return "\(error.localizedDescription) (OSStatus \(code))"
        }
        return error.localizedDescription
    }
}

extension AVAudioSession.CategoryOptions {
    /// Hands-free Bluetooth microphone. Xcode 26 renamed `.allowBluetooth` to `.allowBluetoothHFP`; the value is the same.
    static var bluetoothHandsFree: AVAudioSession.CategoryOptions {
        #if compiler(>=6.2)
        return .allowBluetoothHFP
        #else
        return .allowBluetooth
        #endif
    }
}
