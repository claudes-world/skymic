// SPDX-License-Identifier: MIT AND Apache-2.0

import AudioToolbox
import CMicCaptureRT
import Foundation
import MicLinkCore

// Raw Core Audio unit lifecycle runner (VoiceProcessingIO / RemoteIO).
// Adapted from Sill (https://github.com/Saffsanity/sill, iOSClient/AudioOutput.swift,
// Copyright 2026 Noah Saffer, licensed under the Apache License, Version 2.0):
// post-start running-state verification and minimum voice-processing ducking configuration.
// Changed for SkyMic: added post-init stream format readback validation, silent output render
// bus handling, dynamic max-frames-per-slice resizing, and CMicCaptureRT integration.
// See LICENSE, LICENSES/Apache-2.0.txt, NOTICE, and THIRD-PARTY.md.

enum AudioUnitRunnerError: LocalizedError, Equatable {
    case componentNotFound
    case osStatus(step: String, status: OSStatus)
    case stoppedImmediatelyAfterStart
    case bufferResizeFailed(requestedFrames: UInt32)
    case unsupportedStreamFormat(String)

    var errorDescription: String? {
        switch self {
        case .componentNotFound:
            return "Audio capture unit is unavailable."
        case .osStatus(let step, let status):
            return "Audio unit \(step) failed (OSStatus \(status))."
        case .stoppedImmediatelyAfterStart:
            return "Audio unit stopped immediately after start."
        case .bufferResizeFailed(let requestedFrames):
            return "Unable to resize capture buffer to \(requestedFrames) frames."
        case .unsupportedStreamFormat(let detail):
            return "Unsupported audio input stream format: \(detail)"
        }
    }

    var osStatusCode: OSStatus? {
        if case .osStatus(_, let status) = self {
            return status
        }
        return nil
    }
}

struct AudioUnitStreamFormatDescription: Equatable, Sendable {
    let sampleRate: Double
    let formatID: AudioFormatID
    let formatFlags: AudioFormatFlags
    let bytesPerPacket: UInt32
    let framesPerPacket: UInt32
    let bytesPerFrame: UInt32
    let channelsPerFrame: UInt32
    let bitsPerChannel: UInt32

    init(_ asbd: AudioStreamBasicDescription) {
        self.sampleRate = asbd.mSampleRate
        self.formatID = asbd.mFormatID
        self.formatFlags = asbd.mFormatFlags
        self.bytesPerPacket = asbd.mBytesPerPacket
        self.framesPerPacket = asbd.mFramesPerPacket
        self.bytesPerFrame = asbd.mBytesPerFrame
        self.channelsPerFrame = asbd.mChannelsPerFrame
        self.bitsPerChannel = asbd.mBitsPerChannel
    }
}

struct AudioUnitConfigurationReport: Equatable, Sendable {
    let useVoiceProcessing: Bool
    let inputBusEnabled: Bool
    let outputBusEnabled: Bool
    let outputSilentRenderConfigured: Bool
    let inputClientFormatStatus: OSStatus
    let inputClientFormatByteSize: UInt32
    let inputClientFormat: AudioUnitStreamFormatDescription
    let inputClientSampleRate: Double
    let inputClientChannels: UInt32
    let outputClientSampleRate: Double?
    let outputClientChannels: UInt32?
    let requestedMaxFramesPerSlice: UInt32
    let maxFramesPerSliceSetStatus: OSStatus
    let effectiveMaxFramesPerSlice: UInt32?
    let bypassVoiceProcessing: UInt32?
    let muteUplinkSetStatus: OSStatus?
    let muteUplinkReadback: UInt32?
    let duckingSetStatus: OSStatus?
    let duckingAdvancedEnabledReadback: Bool?
    let duckingLevelReadback: String?

    func toDiagnostics(
        silentOutputCallbackCount: UInt64 = 0,
        sessionSilentOutputCallbackCount: UInt64? = nil
    ) -> AudioUnitDiagnostics {
        AudioUnitDiagnostics(
            useVoiceProcessing: useVoiceProcessing,
            outputBusEnabled: outputBusEnabled,
            silentOutputConfigured: outputSilentRenderConfigured,
            silentOutputCallbackCount: silentOutputCallbackCount,
            sessionSilentOutputCallbackCount: sessionSilentOutputCallbackCount ?? silentOutputCallbackCount,
            requestedMaxFramesPerSlice: requestedMaxFramesPerSlice,
            maxFramesPerSliceSetStatus: maxFramesPerSliceSetStatus,
            effectiveMaxFramesPerSlice: effectiveMaxFramesPerSlice,
            bypassVoiceProcessingReadback: bypassVoiceProcessing,
            muteUplinkSetStatus: muteUplinkSetStatus,
            muteUplinkReadback: muteUplinkReadback,
            duckingSetStatus: duckingSetStatus,
            duckingAdvancedEnabledReadback: duckingAdvancedEnabledReadback,
            duckingLevelReadback: duckingLevelReadback
        )
    }
}

private final class MaxFramesListenerBox {
    let onChanged: @Sendable (UInt32) -> Void

    init(onChanged: @escaping @Sendable (UInt32) -> Void) {
        self.onChanged = onChanged
    }
}

private let maxFramesPerSlicePropertyListener: AudioUnitPropertyListenerProc = {
    inRefCon, inUnit, inID, inScope, inElement in
    guard inID == kAudioUnitProperty_MaximumFramesPerSlice else { return }
    var value: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    let status = AudioUnitGetProperty(inUnit, inID, inScope, inElement, &value, &size)
    guard status == noErr, value > 0 else { return }
    let box = Unmanaged<MaxFramesListenerBox>.fromOpaque(inRefCon).takeUnretainedValue()
    box.onChanged(value)
}

struct AudioUnitHooks {
    var createComponentInstance: (_ useVoiceProcessing: Bool) throws -> AudioUnit
    var setProperty: (
        _ unit: AudioUnit,
        _ id: AudioUnitPropertyID,
        _ scope: AudioUnitScope,
        _ element: AudioUnitElement,
        _ data: UnsafeRawPointer,
        _ dataSize: UInt32
    ) -> OSStatus
    var getProperty: (
        _ unit: AudioUnit,
        _ id: AudioUnitPropertyID,
        _ scope: AudioUnitScope,
        _ element: AudioUnitElement,
        _ data: UnsafeMutableRawPointer,
        _ dataSize: UnsafeMutablePointer<UInt32>
    ) -> OSStatus
    var initialize: (_ unit: AudioUnit) -> OSStatus
    var uninitialize: (_ unit: AudioUnit) -> OSStatus
    var start: (_ unit: AudioUnit) -> OSStatus
    var stop: (_ unit: AudioUnit) -> OSStatus
    var dispose: (_ unit: AudioUnit) -> OSStatus
    var addPropertyListener: (
        _ unit: AudioUnit,
        _ id: AudioUnitPropertyID,
        _ proc: AudioUnitPropertyListenerProc,
        _ refCon: UnsafeMutableRawPointer?
    ) -> OSStatus
    var removePropertyListener: (
        _ unit: AudioUnit,
        _ id: AudioUnitPropertyID,
        _ proc: AudioUnitPropertyListenerProc,
        _ refCon: UnsafeMutableRawPointer?
    ) -> OSStatus

    static let live = AudioUnitHooks(
        createComponentInstance: { useVoiceProcessing in
            var desc = AudioComponentDescription(
                componentType: kAudioUnitType_Output,
                componentSubType: useVoiceProcessing ? kAudioUnitSubType_VoiceProcessingIO : kAudioUnitSubType_RemoteIO,
                componentManufacturer: kAudioUnitManufacturer_Apple,
                componentFlags: 0,
                componentFlagsMask: 0
            )
            guard let component = AudioComponentFindNext(nil, &desc) else {
                throw AudioUnitRunnerError.componentNotFound
            }
            var instance: AudioUnit?
            let createStatus = AudioComponentInstanceNew(component, &instance)
            guard createStatus == noErr, let audioUnit = instance else {
                throw AudioUnitRunnerError.osStatus(step: "create", status: createStatus)
            }
            return audioUnit
        },
        setProperty: { unit, id, scope, element, data, size in
            AudioUnitSetProperty(unit, id, scope, element, data, size)
        },
        getProperty: { unit, id, scope, element, data, size in
            AudioUnitGetProperty(unit, id, scope, element, data, size)
        },
        initialize: { AudioUnitInitialize($0) },
        uninitialize: { AudioUnitUninitialize($0) },
        start: { AudioOutputUnitStart($0) },
        stop: { AudioOutputUnitStop($0) },
        dispose: { AudioComponentInstanceDispose($0) },
        addPropertyListener: { unit, id, proc, refCon in
            AudioUnitAddPropertyListener(unit, id, proc, refCon)
        },
        removePropertyListener: { unit, id, proc, refCon in
            AudioUnitRemovePropertyListenerWithUserData(unit, id, proc, refCon)
        }
    )
}

/// Manages a single raw AudioUnit (`VoiceProcessingIO` or `RemoteIO`) with an input callback.
/// Uses raw Core Audio callbacks directly rather than AVAudioEngine node taps.
final class AudioUnitRunner: AudioUnitRunning {
    static let maxFramesPerSlice: UInt32 = 8192

    private let hooks: AudioUnitHooks
    private var unit: AudioUnit?
    private var maxFramesListenerBox: Unmanaged<MaxFramesListenerBox>?
    private(set) var lastDiagnostics: AudioUnitDiagnostics?
    var onMaxFramesPerSliceChanged: (@Sendable (UInt32) -> Void)?

    init(hooks: AudioUnitHooks = .live) {
        self.hooks = hooks
    }

    deinit {
        if let audioUnit = unit {
            unit = nil
            removeMaxFramesListener(from: audioUnit)
            _ = hooks.stop(audioUnit)
            _ = hooks.uninitialize(audioUnit)
            _ = hooks.dispose(audioUnit)
            releaseMaxFramesListenerBox()
            #if DEBUG
            CaptureResourceAccounting.shared.unitDidStop()
            #endif
        }
    }

    var isActive: Bool { unit != nil }

    func start(
        useVoiceProcessing: Bool,
        sampleRate: Double,
        rtState: MicRTStateRef,
        onWillStart: (_ format: PCMFormat, _ unitLatencySeconds: Double, _ onDevice: Bool) -> Bool,
        onWillStopBeforeCleanup: () -> Void
    ) throws -> AudioUnitStartOutcome {
        stop(rtState: rtState)

        guard sampleRate.isFinite, sampleRate > 0 else {
            throw AudioUnitRunnerError.unsupportedStreamFormat("Invalid requested sample rate (\(sampleRate) Hz).")
        }

        let audioUnit = try createComponentInstance(useVoiceProcessing: useVoiceProcessing)
        var didEmitWillStart = false
        var didAttemptStart = false

        do {
            let preInitReport = try configure(
                audioUnit: audioUnit,
                useVoiceProcessing: useVoiceProcessing,
                sampleRate: sampleRate,
                rtState: rtState
            )

            guard mic_rt_attach_unit(rtState, audioUnit, sampleRate, 1) else {
                throw AudioUnitRunnerError.unsupportedStreamFormat("Runtime rejected initial mono format at \(sampleRate) Hz.")
            }

            let initStatus = hooks.initialize(audioUnit)
            guard initStatus == noErr else {
                throw AudioUnitRunnerError.osStatus(step: "initialize", status: initStatus)
            }

            // Read back negotiated MaximumFramesPerSlice and stream format AFTER AudioUnitInitialize (Apple QA1777).
            var postInitReport = readBackReport(
                audioUnit: audioUnit,
                useVoiceProcessing: useVoiceProcessing,
                expectedOutputEnabled: preInitReport.outputBusEnabled,
                requestedMaxFrames: preInitReport.requestedMaxFramesPerSlice,
                maxFramesSetStatus: preInitReport.maxFramesPerSliceSetStatus,
                muteUplinkSetStatus: preInitReport.muteUplinkSetStatus,
                duckingSetStatus: preInitReport.duckingSetStatus
            )

            // If negotiated maximum frames per slice exceeds our pre-allocated PCM buffer,
            // uninitialize, resize off the audio thread, and re-initialize before starting.
            if let effectiveMax = postInitReport.effectiveMaxFramesPerSlice,
               effectiveMax > mic_rt_buffer_capacity_frames(rtState) {
                _ = hooks.uninitialize(audioUnit)
                mic_rt_detach_unit(rtState)
                guard mic_rt_resize_buffer(rtState, effectiveMax) else {
                    throw AudioUnitRunnerError.bufferResizeFailed(requestedFrames: effectiveMax)
                }
                guard mic_rt_attach_unit(rtState, audioUnit, sampleRate, 1) else {
                    throw AudioUnitRunnerError.unsupportedStreamFormat("Runtime rejected mono format after buffer resize at \(sampleRate) Hz.")
                }
                let reInitStatus = hooks.initialize(audioUnit)
                guard reInitStatus == noErr else {
                    throw AudioUnitRunnerError.osStatus(step: "re-initialize after resize", status: reInitStatus)
                }
                postInitReport = readBackReport(
                    audioUnit: audioUnit,
                    useVoiceProcessing: useVoiceProcessing,
                    expectedOutputEnabled: preInitReport.outputBusEnabled,
                    requestedMaxFrames: effectiveMax,
                    maxFramesSetStatus: preInitReport.maxFramesPerSliceSetStatus,
                    muteUplinkSetStatus: preInitReport.muteUplinkSetStatus,
                    duckingSetStatus: preInitReport.duckingSetStatus
                )
            }

            // Only validated mono Int16 PCM at a successfully read-back sample rate may start.
            let unitFormat = try Self.validatePostInitInputFormat(
                status: postInitReport.inputClientFormatStatus,
                byteSize: postInitReport.inputClientFormatByteSize,
                format: postInitReport.inputClientFormat
            )
            guard mic_rt_set_format(rtState, unitFormat.sampleRate, Int32(unitFormat.channels)) else {
                throw AudioUnitRunnerError.unsupportedStreamFormat(
                    "Runtime rejected negotiated format (\(unitFormat.sampleRate) Hz, \(unitFormat.channels) ch)."
                )
            }
            let unitLatencySeconds = readAudioUnitLatency(audioUnit: audioUnit)

            installMaxFramesListener(on: audioUnit)

            didEmitWillStart = true
            let shouldProceed = onWillStart(unitFormat, unitLatencySeconds, true)
            guard shouldProceed else {
                onWillStopBeforeCleanup()
                removeMaxFramesListener(from: audioUnit)
                _ = hooks.uninitialize(audioUnit)
                _ = hooks.dispose(audioUnit)
                releaseMaxFramesListenerBox()
                mic_rt_detach_unit(rtState)
                return .cancelledBeforeStart
            }

            let silentCountBeforeStart = mic_rt_snapshot(rtState).silentOutputCallbackCount
            didAttemptStart = true
            let startStatus = hooks.start(audioUnit)
            guard startStatus == noErr else {
                throw AudioUnitRunnerError.osStatus(step: "start", status: startStatus)
            }

            // Verify the unit stayed running after start (adapted from Sill: a start can succeed
            // and stop immediately on route configuration transitions).
            var isRunning: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            let runningStatus = hooks.getProperty(
                audioUnit,
                kAudioOutputUnitProperty_IsRunning,
                kAudioUnitScope_Global,
                0,
                &isRunning,
                &size
            )
            if runningStatus == noErr && isRunning == 0 {
                throw AudioUnitRunnerError.stoppedImmediatelyAfterStart
            }

            self.unit = audioUnit
            #if DEBUG
            CaptureResourceAccounting.shared.unitDidStart()
            #endif
            let totalSilentCount = mic_rt_snapshot(rtState).silentOutputCallbackCount
            let unitSilentCount = totalSilentCount >= silentCountBeforeStart
                ? (totalSilentCount - silentCountBeforeStart)
                : 0
            let diagnostics = postInitReport.toDiagnostics(
                silentOutputCallbackCount: unitSilentCount,
                sessionSilentOutputCallbackCount: totalSilentCount
            )
            self.lastDiagnostics = diagnostics
            return .started(
                AudioUnitStartResult(
                    format: unitFormat,
                    diagnostics: diagnostics
                )
            )
        } catch {
            if didEmitWillStart {
                onWillStopBeforeCleanup()
            }
            removeMaxFramesListener(from: audioUnit)
            if didAttemptStart {
                _ = hooks.stop(audioUnit)
            }
            _ = hooks.uninitialize(audioUnit)
            _ = hooks.dispose(audioUnit)
            releaseMaxFramesListenerBox()
            mic_rt_detach_unit(rtState)
            throw error
        }
    }

    static func validatePostInitInputFormat(
        status: OSStatus,
        byteSize: UInt32,
        format: AudioUnitStreamFormatDescription
    ) throws -> PCMFormat {
        guard status == noErr else {
            throw AudioUnitRunnerError.osStatus(step: "read input stream format", status: status)
        }
        let expectedSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard byteSize == expectedSize else {
            throw AudioUnitRunnerError.unsupportedStreamFormat(
                "Incomplete stream format readback (\(byteSize) of \(expectedSize) bytes)."
            )
        }
        guard format.sampleRate.isFinite, format.sampleRate > 0 else {
            throw AudioUnitRunnerError.unsupportedStreamFormat(
                "Invalid negotiated sample rate (\(format.sampleRate) Hz)."
            )
        }
        guard format.formatID == kAudioFormatLinearPCM else {
            throw AudioUnitRunnerError.unsupportedStreamFormat(
                "Expected Linear PCM (formatID \(format.formatID))."
            )
        }
        guard format.channelsPerFrame == 1 else {
            throw AudioUnitRunnerError.unsupportedStreamFormat(
                "Expected mono input (got \(format.channelsPerFrame) channels)."
            )
        }
        guard format.bitsPerChannel == 16,
              format.framesPerPacket == 1,
              format.bytesPerFrame == 2,
              format.bytesPerPacket == 2 else {
            throw AudioUnitRunnerError.unsupportedStreamFormat(
                "Expected 16-bit packed mono PCM (bits=\(format.bitsPerChannel), frames/pkt=\(format.framesPerPacket), bytes/frame=\(format.bytesPerFrame), bytes/pkt=\(format.bytesPerPacket))."
            )
        }
        let requiredFlags: AudioFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
        let disallowedFlags: AudioFormatFlags = kAudioFormatFlagIsFloat
            | kAudioFormatFlagIsBigEndian
            | kAudioFormatFlagIsAlignedHigh
            | kAudioFormatFlagIsNonInterleaved
            | kLinearPCMFormatFlagsSampleFractionMask
        guard (format.formatFlags & requiredFlags) == requiredFlags,
              (format.formatFlags & disallowedFlags) == 0 else {
            throw AudioUnitRunnerError.unsupportedStreamFormat(
                "Unsupported Linear PCM format flags (0x\(String(format.formatFlags, radix: 16)))."
            )
        }
        return PCMFormat(sampleRate: format.sampleRate, channels: 1)
    }

    /// Instantiates and configures the Core Audio unit without calling `AudioUnitInitialize`,
    /// reading back bus enablement, stream formats, max frames per slice, and VPIO properties for verification in tests.
    func validateConfiguration(
        useVoiceProcessing: Bool,
        sampleRate: Double,
        rtState: MicRTStateRef
    ) throws -> AudioUnitConfigurationReport {
        let audioUnit = try createComponentInstance(useVoiceProcessing: useVoiceProcessing)
        defer {
            _ = hooks.dispose(audioUnit)
        }
        return try configure(
            audioUnit: audioUnit,
            useVoiceProcessing: useVoiceProcessing,
            sampleRate: sampleRate,
            rtState: rtState
        )
    }

    func stop(rtState: MicRTStateRef) {
        guard let audioUnit = unit else { return }
        unit = nil
        removeMaxFramesListener(from: audioUnit)
        _ = hooks.stop(audioUnit)
        _ = hooks.uninitialize(audioUnit)
        _ = hooks.dispose(audioUnit)
        releaseMaxFramesListenerBox()
        mic_rt_detach_unit(rtState)
        #if DEBUG
        CaptureResourceAccounting.shared.unitDidStop()
        #endif
    }

    /// Discards the audio unit after `mediaServicesWereResetNotification`.
    func abandon(rtState: MicRTStateRef) {
        guard let audioUnit = unit else { return }
        unit = nil
        lastDiagnostics = nil
        removeMaxFramesListener(from: audioUnit)
        _ = hooks.dispose(audioUnit)
        releaseMaxFramesListenerBox()
        mic_rt_detach_unit(rtState)
        #if DEBUG
        CaptureResourceAccounting.shared.unitDidStop()
        #endif
    }

    private func installMaxFramesListener(on audioUnit: AudioUnit) {
        guard let callback = onMaxFramesPerSliceChanged else { return }
        releaseMaxFramesListenerBox()
        let box = Unmanaged.passRetained(MaxFramesListenerBox(onChanged: callback))
        let status = hooks.addPropertyListener(
            audioUnit,
            kAudioUnitProperty_MaximumFramesPerSlice,
            maxFramesPerSlicePropertyListener,
            box.toOpaque()
        )
        if status == noErr {
            maxFramesListenerBox = box
        } else {
            box.release()
        }
    }

    private func removeMaxFramesListener(from audioUnit: AudioUnit) {
        guard let box = maxFramesListenerBox else { return }
        _ = hooks.removePropertyListener(
            audioUnit,
            kAudioUnitProperty_MaximumFramesPerSlice,
            maxFramesPerSlicePropertyListener,
            box.toOpaque()
        )
    }

    private func releaseMaxFramesListenerBox() {
        if let box = maxFramesListenerBox {
            box.release()
            maxFramesListenerBox = nil
        }
    }

    private func readAudioUnitLatency(audioUnit: AudioUnit) -> Double {
        var latency: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = hooks.getProperty(
            audioUnit,
            kAudioUnitProperty_Latency,
            kAudioUnitScope_Global,
            0,
            &latency,
            &size
        )
        guard status == noErr, latency.isFinite, latency >= 0 else {
            return 0
        }
        return latency
    }

    private func createComponentInstance(useVoiceProcessing: Bool) throws -> AudioUnit {
        try hooks.createComponentInstance(useVoiceProcessing)
    }

    private func configure(
        audioUnit: AudioUnit,
        useVoiceProcessing: Bool,
        sampleRate: Double,
        rtState: MicRTStateRef
    ) throws -> AudioUnitConfigurationReport {
        // Enable input on bus 1.
        var enableInput: UInt32 = 1
        let enableInStatus = hooks.setProperty(
            audioUnit,
            kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Input,
            1,
            &enableInput,
            UInt32(MemoryLayout<UInt32>.size)
        )
        guard enableInStatus == noErr else {
            throw AudioUnitRunnerError.osStatus(step: "enable input", status: enableInStatus)
        }

        // Configure output bus 0:
        // - For RemoteIO (Voice Processing Off): disable output bus 0 cleanly (input-only).
        // - For VoiceProcessingIO (Voice Processing On): keep output bus 0 enabled with a matching
        //   client stream format and a lock-free silent render callback (zeroes buffers and sets
        //   kAudioUnitRenderAction_OutputIsSilence), because VoiceProcessingIO expects duplex bus
        //   configuration for reliable initialization and echo-cancellation operation on iOS.
        let outputBusEnabled: Bool
        if useVoiceProcessing {
            var enableOutput: UInt32 = 1
            let enableOutStatus = hooks.setProperty(
                audioUnit,
                kAudioOutputUnitProperty_EnableIO,
                kAudioUnitScope_Output,
                0,
                &enableOutput,
                UInt32(MemoryLayout<UInt32>.size)
            )
            guard enableOutStatus == noErr else {
                throw AudioUnitRunnerError.osStatus(step: "enable VPIO output bus", status: enableOutStatus)
            }
            outputBusEnabled = true
        } else {
            var disableOutput: UInt32 = 0
            let disableOutStatus = hooks.setProperty(
                audioUnit,
                kAudioOutputUnitProperty_EnableIO,
                kAudioUnitScope_Output,
                0,
                &disableOutput,
                UInt32(MemoryLayout<UInt32>.size)
            )
            guard disableOutStatus == noErr else {
                throw AudioUnitRunnerError.osStatus(step: "disable output", status: disableOutStatus)
            }
            outputBusEnabled = false
        }

        var streamFormat = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        // Client format on output scope of input bus (bus 1): Int16 mono.
        let formatStatus = hooks.setProperty(
            audioUnit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Output,
            1,
            &streamFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard formatStatus == noErr else {
            throw AudioUnitRunnerError.osStatus(step: "input stream format", status: formatStatus)
        }

        if outputBusEnabled {
            // Matching client format on input scope of output bus (bus 0) + silent render callback.
            let outFormatStatus = hooks.setProperty(
                audioUnit,
                kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Input,
                0,
                &streamFormat,
                UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            )
            guard outFormatStatus == noErr else {
                throw AudioUnitRunnerError.osStatus(step: "VPIO silent output stream format", status: outFormatStatus)
            }

            var silentCallback = AURenderCallbackStruct(
                inputProc: mic_rt_silent_output_callback,
                inputProcRefCon: UnsafeMutableRawPointer(rtState)
            )
            let outCbStatus = hooks.setProperty(
                audioUnit,
                kAudioUnitProperty_SetRenderCallback,
                kAudioUnitScope_Input,
                0,
                &silentCallback,
                UInt32(MemoryLayout<AURenderCallbackStruct>.size)
            )
            guard outCbStatus == noErr else {
                throw AudioUnitRunnerError.osStatus(step: "VPIO silent output render callback", status: outCbStatus)
            }
        }

        var muteUplinkSetStatus: OSStatus?
        var duckingSetStatus: OSStatus?
        if useVoiceProcessing {
            // Ensure voice processing is active (not bypassed).
            var bypass: UInt32 = 0
            let bypassStatus = hooks.setProperty(
                audioUnit,
                kAUVoiceIOProperty_BypassVoiceProcessing,
                kAudioUnitScope_Global,
                0,
                &bypass,
                UInt32(MemoryLayout<UInt32>.size)
            )
            guard bypassStatus == noErr else {
                throw AudioUnitRunnerError.osStatus(step: "VPIO bypass property", status: bypassStatus)
            }

            // Explicitly ensure uplink mute is OFF (kAUVoiceIOProperty_MuteOutput=1 mutes the captured mic uplink).
            var muteUplink: UInt32 = 0
            let muteStatus = hooks.setProperty(
                audioUnit,
                kAUVoiceIOProperty_MuteOutput,
                kAudioUnitScope_Global,
                0,
                &muteUplink,
                UInt32(MemoryLayout<UInt32>.size)
            )
            guard muteStatus == noErr else {
                throw AudioUnitRunnerError.osStatus(step: "VPIO uplink mute property", status: muteStatus)
            }
            muteUplinkSetStatus = muteStatus

            // Minimum ducking with advanced ducking off (iOS 17+); record actual set status.
            var ducking = AUVoiceIOOtherAudioDuckingConfiguration(
                mEnableAdvancedDucking: false,
                mDuckingLevel: .min
            )
            duckingSetStatus = hooks.setProperty(
                audioUnit,
                kAUVoiceIOProperty_OtherAudioDuckingConfiguration,
                kAudioUnitScope_Global,
                0,
                &ducking,
                UInt32(MemoryLayout<AUVoiceIOOtherAudioDuckingConfiguration>.size)
            )
        }

        // Request maximum frames per slice matching our pre-allocated buffer capacity, and record the status.
        let requestedMaxFrames = max(Self.maxFramesPerSlice, mic_rt_buffer_capacity_frames(rtState))
        var maxFrames = requestedMaxFrames
        let maxFramesSetStatus = hooks.setProperty(
            audioUnit,
            kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global,
            0,
            &maxFrames,
            UInt32(MemoryLayout<UInt32>.size)
        )

        // We supply our own pre-allocated buffer to AudioUnitRender.
        var shouldAllocate: UInt32 = 0
        _ = hooks.setProperty(
            audioUnit,
            kAudioUnitProperty_ShouldAllocateBuffer,
            kAudioUnitScope_Output,
            1,
            &shouldAllocate,
            UInt32(MemoryLayout<UInt32>.size)
        )

        // Attach the C real-time input callback (zero locks, zero allocation).
        var callbackStruct = AURenderCallbackStruct(
            inputProc: mic_rt_input_callback,
            inputProcRefCon: UnsafeMutableRawPointer(rtState)
        )
        let cbStatus = hooks.setProperty(
            audioUnit,
            kAudioOutputUnitProperty_SetInputCallback,
            kAudioUnitScope_Global,
            0,
            &callbackStruct,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        guard cbStatus == noErr else {
            throw AudioUnitRunnerError.osStatus(step: "set input callback", status: cbStatus)
        }

        return readBackReport(
            audioUnit: audioUnit,
            useVoiceProcessing: useVoiceProcessing,
            expectedOutputEnabled: outputBusEnabled,
            requestedMaxFrames: requestedMaxFrames,
            maxFramesSetStatus: maxFramesSetStatus,
            muteUplinkSetStatus: muteUplinkSetStatus,
            duckingSetStatus: duckingSetStatus
        )
    }

    private func readBackReport(
        audioUnit: AudioUnit,
        useVoiceProcessing: Bool,
        expectedOutputEnabled: Bool,
        requestedMaxFrames: UInt32,
        maxFramesSetStatus: OSStatus,
        muteUplinkSetStatus: OSStatus?,
        duckingSetStatus: OSStatus?
    ) -> AudioUnitConfigurationReport {
        var actualInEnabled: UInt32 = 0
        var u32Size = UInt32(MemoryLayout<UInt32>.size)
        _ = hooks.getProperty(
            audioUnit,
            kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Input,
            1,
            &actualInEnabled,
            &u32Size
        )

        var actualOutEnabled: UInt32 = expectedOutputEnabled ? 1 : 0
        u32Size = UInt32(MemoryLayout<UInt32>.size)
        _ = hooks.getProperty(
            audioUnit,
            kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Output,
            0,
            &actualOutEnabled,
            &u32Size
        )

        var actualInFormat = AudioStreamBasicDescription()
        var inFormatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let inFormatStatus = hooks.getProperty(
            audioUnit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Output,
            1,
            &actualInFormat,
            &inFormatSize
        )

        var actualOutRate: Double?
        var actualOutChannels: UInt32?
        if actualOutEnabled != 0 {
            var actualOutFormat = AudioStreamBasicDescription()
            var outFormatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            if hooks.getProperty(
                audioUnit,
                kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Input,
                0,
                &actualOutFormat,
                &outFormatSize
            ) == noErr {
                actualOutRate = actualOutFormat.mSampleRate
                actualOutChannels = actualOutFormat.mChannelsPerFrame
            }
        }

        var effectiveMaxFrames: UInt32?
        var readMaxFrames: UInt32 = 0
        u32Size = UInt32(MemoryLayout<UInt32>.size)
        if hooks.getProperty(
            audioUnit,
            kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global,
            0,
            &readMaxFrames,
            &u32Size
        ) == noErr && readMaxFrames > 0 {
            effectiveMaxFrames = readMaxFrames
        }

        var actualBypass: UInt32?
        var actualMuteUplink: UInt32?
        var actualDuckingAdvanced: Bool?
        var actualDuckingLevel: String?
        if useVoiceProcessing {
            var value: UInt32 = 99
            u32Size = UInt32(MemoryLayout<UInt32>.size)
            if hooks.getProperty(
                audioUnit,
                kAUVoiceIOProperty_BypassVoiceProcessing,
                kAudioUnitScope_Global,
                0,
                &value,
                &u32Size
            ) == noErr && u32Size == UInt32(MemoryLayout<UInt32>.size) {
                actualBypass = value
            }

            var muteVal: UInt32 = 99
            u32Size = UInt32(MemoryLayout<UInt32>.size)
            if hooks.getProperty(
                audioUnit,
                kAUVoiceIOProperty_MuteOutput,
                kAudioUnitScope_Global,
                0,
                &muteVal,
                &u32Size
            ) == noErr && u32Size == UInt32(MemoryLayout<UInt32>.size) && (muteVal == 0 || muteVal == 1) {
                actualMuteUplink = muteVal
            }

            var duckingReadback = AUVoiceIOOtherAudioDuckingConfiguration(
                mEnableAdvancedDucking: false,
                mDuckingLevel: .default
            )
            var duckSize = UInt32(MemoryLayout<AUVoiceIOOtherAudioDuckingConfiguration>.size)
            if hooks.getProperty(
                audioUnit,
                kAUVoiceIOProperty_OtherAudioDuckingConfiguration,
                kAudioUnitScope_Global,
                0,
                &duckingReadback,
                &duckSize
            ) == noErr && duckSize == UInt32(MemoryLayout<AUVoiceIOOtherAudioDuckingConfiguration>.size) {
                actualDuckingAdvanced = duckingReadback.mEnableAdvancedDucking.boolValue
                actualDuckingLevel = Self.formatDuckingLevel(duckingReadback.mDuckingLevel)
            }
        }

        return AudioUnitConfigurationReport(
            useVoiceProcessing: useVoiceProcessing,
            inputBusEnabled: actualInEnabled != 0,
            outputBusEnabled: actualOutEnabled != 0,
            outputSilentRenderConfigured: actualOutEnabled != 0,
            inputClientFormatStatus: inFormatStatus,
            inputClientFormatByteSize: inFormatSize,
            inputClientFormat: AudioUnitStreamFormatDescription(actualInFormat),
            inputClientSampleRate: actualInFormat.mSampleRate,
            inputClientChannels: actualInFormat.mChannelsPerFrame,
            outputClientSampleRate: actualOutRate,
            outputClientChannels: actualOutChannels,
            requestedMaxFramesPerSlice: requestedMaxFrames,
            maxFramesPerSliceSetStatus: maxFramesSetStatus,
            effectiveMaxFramesPerSlice: effectiveMaxFrames,
            bypassVoiceProcessing: actualBypass,
            muteUplinkSetStatus: muteUplinkSetStatus,
            muteUplinkReadback: actualMuteUplink,
            duckingSetStatus: duckingSetStatus,
            duckingAdvancedEnabledReadback: actualDuckingAdvanced,
            duckingLevelReadback: actualDuckingLevel
        )
    }

    private static func formatDuckingLevel(_ level: AUVoiceIOOtherAudioDuckingLevel) -> String {
        switch level {
        case .default: return "default"
        case .min: return "min"
        case .mid: return "mid"
        case .max: return "max"
        @unknown default: return "raw(\(level.rawValue))"
        }
    }
}
