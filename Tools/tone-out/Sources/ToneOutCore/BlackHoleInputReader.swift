// SPDX-License-Identifier: MIT

import AudioToolbox
import CoreAudio
import CToneOutRT
import Foundation
import MicOutput

public enum BlackHoleInputReaderError: Error, CustomStringConvertible {
    case deviceNotFound(String)
    case audioComponentNotFound
    case audioUnitStatus(String, OSStatus)
    case bindingMismatch(expected: AudioObjectID, actual: AudioObjectID, uid: String?)
    case insufficientInputChannels(Int)
    case invalidSampleRate(Double)
    case bufferAllocationFailed

    public var description: String {
        switch self {
        case .deviceNotFound(let uid):
            return "BlackHole input device not found: \(uid)"
        case .audioComponentNotFound:
            return "AUHAL AudioComponent not found for input read-back"
        case .audioUnitStatus(let step, let status):
            return "BlackHole input AUHAL \(step) failed (OSStatus \(status))"
        case .bindingMismatch(let expected, let actual, let uid):
            return "BlackHole input AUHAL read-back mismatch (expected \(expected), got \(actual), uid=\(uid ?? "nil"))"
        case .insufficientInputChannels(let ch):
            return "BlackHole input has \(ch) channels (need at least 2)"
        case .invalidSampleRate(let rate):
            return "BlackHole input returned invalid sample rate \(rate)"
        case .bufferAllocationFailed:
            return "Failed to preallocate bounded read-back storage"
        }
    }
}

public struct CapturedReadbackSegment: Sendable {
    public let index: Int
    public let sampleRate: Double
    public let left: [Float]
    public let right: [Float]
}

/// Optional in-memory BlackHole 2ch input reader prepared behind `--verify-blackhole-input`.
/// NEVER instantiated unless the caller explicitly enables read-back (because opening BlackHole's
/// input triggers macOS microphone permission). Strictly binds by exact UID `BlackHole2ch_UID`
/// without touching any default-device selector, keeps all samples strictly in memory, uses a
/// lock-free and allocation-free pure-C audio callback writing into preallocated bounded storage,
/// and assembles segments off the audio thread strictly after unit stop and callback quiescence.
public final class BlackHoleInputReader: @unchecked Sendable {
    private static let requiredUID = BlackHoleOutput.requiredDeviceUID
    private static let sysObj = AudioObjectID(kAudioObjectSystemObject)
    public static let defaultMaxFramesPerSegment: UInt32 = 96_000 * 6

    private let controlQueue = DispatchQueue(label: "do.claude.skymic.tone-out.bh-input-reader")
    private let maxFramesPerSegment: UInt32

    // Owned exclusively by `controlQueue`.
    private var deviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var activeUnit: AudioUnit?
    private var activeRTState: ToneOutInputRTStateRef?
    private var currentSampleRate: Double = 0
    private var completedSegments: [CapturedReadbackSegment] = []
    private var rateListenerBlock: AudioObjectPropertyListenerBlock?
    private var running = false

    public init(maxFramesPerSegment: UInt32 = BlackHoleInputReader.defaultMaxFramesPerSegment) {
        self.maxFramesPerSegment = max(1, maxFramesPerSegment)
    }

    deinit {
        stop()
    }

    public func start() throws {
        try controlQueue.sync {
            guard !running else { return }
            guard let devID = Self.findDeviceID(exactUID: Self.requiredUID) else {
                throw BlackHoleInputReaderError.deviceNotFound(Self.requiredUID)
            }
            self.deviceID = devID
            self.completedSegments.removeAll()
            try startUnitOnControlQueue(deviceID: devID)
            installRateListenerOnControlQueue(deviceID: devID)
            running = true
        }
    }

    @discardableResult
    public func stop() -> [CapturedReadbackSegment] {
        controlQueue.sync {
            running = false
            removeRateListenerOnControlQueue()
            stopUnitOnControlQueue()
            let segments = completedSegments
            completedSegments.removeAll()
            return segments
        }
    }

    public func stopAndVerify(
        expectations: StereoSignalVerifier.Expectations
    ) -> [StereoVerificationReport] {
        let segments = stop()
        return segments.map { seg in
            StereoSignalVerifier.verify(
                label: String(format: "readback-seg%d-%.0f", seg.index, seg.sampleRate),
                left: seg.left,
                right: seg.right,
                sampleRate: seg.sampleRate,
                expectations: expectations
            )
        }
    }

    /// Assembles a `CapturedReadbackSegment` off the audio thread after the real-time state
    /// has been stopped and quiesced.
    public static func assembleSegment(
        from state: ToneOutInputRTStateRef,
        index: Int
    ) -> CapturedReadbackSegment? {
        let written = Int(tone_out_input_rt_written_frames(state))
        let rate = tone_out_input_rt_sample_rate(state)
        guard written > 0, rate > 0 else { return nil }
        let left = Array(UnsafeBufferPointer(start: tone_out_input_rt_left_samples(state), count: written))
        let right = Array(UnsafeBufferPointer(start: tone_out_input_rt_right_samples(state), count: written))
        return CapturedReadbackSegment(
            index: index,
            sampleRate: rate,
            left: left,
            right: right
        )
    }

    private func startUnitOnControlQueue(deviceID: AudioObjectID) throws {
        let sampleRate = Self.getNominalSampleRate(deviceID) ?? 0
        guard sampleRate > 0 else {
            throw BlackHoleInputReaderError.invalidSampleRate(sampleRate)
        }

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &desc) else {
            throw BlackHoleInputReaderError.audioComponentNotFound
        }

        var maybeUnit: AudioUnit?
        let newStatus = AudioComponentInstanceNew(component, &maybeUnit)
        guard newStatus == noErr, let unit = maybeUnit else {
            throw BlackHoleInputReaderError.audioUnitStatus("AudioComponentInstanceNew", newStatus)
        }

        var keepUnit = false
        var maybeRTState: ToneOutInputRTStateRef? = nil
        defer {
            if !keepUnit {
                if let rt = maybeRTState {
                    tone_out_input_rt_set_active(rt, false)
                }
                _ = AudioOutputUnitStop(unit)
                _ = AudioUnitUninitialize(unit)
                _ = AudioComponentInstanceDispose(unit)
                if let rt = maybeRTState {
                    tone_out_input_rt_wait_quiescent(rt)
                    tone_out_input_rt_destroy(rt)
                }
            }
        }

        var enableInput: UInt32 = 1
        let inStatus = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Input,
            1,
            &enableInput,
            UInt32(MemoryLayout<UInt32>.size)
        )
        guard inStatus == noErr else {
            throw BlackHoleInputReaderError.audioUnitStatus("EnableIO(input=1)", inStatus)
        }

        var disableOutput: UInt32 = 0
        let outStatus = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Output,
            0,
            &disableOutput,
            UInt32(MemoryLayout<UInt32>.size)
        )
        guard outStatus == noErr else {
            throw BlackHoleInputReaderError.audioUnitStatus("EnableIO(output=0)", outStatus)
        }

        var targetID = deviceID
        let bindStatus = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &targetID,
            UInt32(MemoryLayout<AudioObjectID>.size)
        )
        guard bindStatus == noErr else {
            throw BlackHoleInputReaderError.audioUnitStatus("SetCurrentDevice", bindStatus)
        }

        var readBackID = AudioObjectID(kAudioObjectUnknown)
        var readBackSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let getBindStatus = AudioUnitGetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &readBackID,
            &readBackSize
        )
        let readBackUID = Self.getDeviceUID(readBackID)
        guard getBindStatus == noErr, readBackID == deviceID, readBackUID == Self.requiredUID else {
            throw BlackHoleInputReaderError.bindingMismatch(
                expected: deviceID,
                actual: readBackID,
                uid: readBackUID
            )
        }

        var hwFormat = AudioStreamBasicDescription()
        var hwFmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let hwFmtStatus = AudioUnitGetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            1,
            &hwFormat,
            &hwFmtSize
        )
        guard hwFmtStatus == noErr else {
            throw BlackHoleInputReaderError.audioUnitStatus("GetInputHardwareFormat", hwFmtStatus)
        }
        guard hwFormat.mChannelsPerFrame >= 2 else {
            throw BlackHoleInputReaderError.insufficientInputChannels(Int(hwFormat.mChannelsPerFrame))
        }

        let effectiveRate = hwFormat.mSampleRate > 0 ? hwFormat.mSampleRate : sampleRate
        var clientASBD = AudioStreamBasicDescription(
            mSampleRate: effectiveRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: UInt32(MemoryLayout<Float>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(MemoryLayout<Float>.size),
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let setFmtStatus = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Output,
            1,
            &clientASBD,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard setFmtStatus == noErr else {
            throw BlackHoleInputReaderError.audioUnitStatus("SetClientFormat", setFmtStatus)
        }

        var maxFrames: UInt32 = 4096
        let maxStatus = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global,
            0,
            &maxFrames,
            UInt32(MemoryLayout<UInt32>.size)
        )
        guard maxStatus == noErr else {
            throw BlackHoleInputReaderError.audioUnitStatus("SetMaximumFramesPerSlice", maxStatus)
        }

        // Preallocate bounded storage, scratch buffers, and 2-channel AudioBufferList BEFORE starting.
        guard let rtState = tone_out_input_rt_create(
            unit,
            effectiveRate,
            maxFrames,
            maxFramesPerSegment,
            nil
        ) else {
            throw BlackHoleInputReaderError.bufferAllocationFailed
        }
        maybeRTState = rtState

        var cb = AURenderCallbackStruct(
            inputProc: tone_out_input_rt_callback,
            inputProcRefCon: UnsafeMutableRawPointer(rtState)
        )
        let cbStatus = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_SetInputCallback,
            kAudioUnitScope_Global,
            0,
            &cb,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        guard cbStatus == noErr else {
            throw BlackHoleInputReaderError.audioUnitStatus("SetInputCallback", cbStatus)
        }

        let initStatus = AudioUnitInitialize(unit)
        guard initStatus == noErr else {
            throw BlackHoleInputReaderError.audioUnitStatus("AudioUnitInitialize", initStatus)
        }

        tone_out_input_rt_set_active(rtState, true)

        let startStatus = AudioOutputUnitStart(unit)
        guard startStatus == noErr else {
            throw BlackHoleInputReaderError.audioUnitStatus("AudioOutputUnitStart", startStatus)
        }

        keepUnit = true
        self.activeUnit = unit
        self.activeRTState = rtState
        self.currentSampleRate = effectiveRate
    }

    private func stopUnitOnControlQueue() {
        if let rtState = activeRTState {
            tone_out_input_rt_set_active(rtState, false)
        }
        if let unit = activeUnit {
            _ = AudioOutputUnitStop(unit)
            _ = AudioUnitUninitialize(unit)
            _ = AudioComponentInstanceDispose(unit)
            activeUnit = nil
        }
        if let rtState = activeRTState {
            // Wait for any in-flight real-time callback to exit before reading and freeing storage.
            tone_out_input_rt_wait_quiescent(rtState)
            if let seg = Self.assembleSegment(from: rtState, index: completedSegments.count) {
                completedSegments.append(seg)
            }
            tone_out_input_rt_destroy(rtState)
            activeRTState = nil
        }
        currentSampleRate = 0
    }

    private func installRateListenerOnControlQueue(deviceID: AudioObjectID) {
        var addr = Self.addr(kAudioDevicePropertyNominalSampleRate)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleRateChangedOnControlQueue()
        }
        if AudioObjectAddPropertyListenerBlock(deviceID, &addr, controlQueue, block) == noErr {
            rateListenerBlock = block
        }
    }

    private func removeRateListenerOnControlQueue() {
        guard let block = rateListenerBlock, deviceID != AudioObjectID(kAudioObjectUnknown) else {
            rateListenerBlock = nil
            return
        }
        var addr = Self.addr(kAudioDevicePropertyNominalSampleRate)
        _ = AudioObjectRemovePropertyListenerBlock(deviceID, &addr, controlQueue, block)
        rateListenerBlock = nil
    }

    private func handleRateChangedOnControlQueue() {
        guard running, deviceID != AudioObjectID(kAudioObjectUnknown) else { return }
        guard let newRate = Self.getNominalSampleRate(deviceID), newRate > 0 else { return }
        guard abs(newRate - currentSampleRate) >= 1.0 else { return }
        stopUnitOnControlQueue()
        try? startUnitOnControlQueue(deviceID: deviceID)
    }

    // MARK: - HAL Helpers (strictly UID-scoped, zero default-device selectors)

    private static func addr(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func getDeviceUID(_ id: AudioObjectID) -> String? {
        guard id != AudioObjectID(kAudioObjectUnknown) else { return nil }
        var a = addr(kAudioDevicePropertyDeviceUID)
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &cfStr) == noErr, let retained = cfStr else {
            return nil
        }
        return retained.takeRetainedValue() as String
    }

    private static func getNominalSampleRate(_ id: AudioObjectID) -> Double? {
        var a = addr(kAudioDevicePropertyNominalSampleRate)
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &rate) == noErr ? rate : nil
    }

    private static func findDeviceID(exactUID: String) -> AudioObjectID? {
        var listAddr = addr(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(sysObj, &listAddr, 0, nil, &size) == noErr, size > 0 else {
            return nil
        }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sysObj, &listAddr, 0, nil, &size, &ids) == noErr else {
            return nil
        }
        for id in ids where getDeviceUID(id) == exactUID {
            return id
        }
        return nil
    }
}
