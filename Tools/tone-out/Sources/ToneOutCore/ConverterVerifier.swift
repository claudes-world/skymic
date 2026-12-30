// SPDX-License-Identifier: MIT

import AudioToolbox
import Foundation
import MicLinkCore
import MicOutput

public enum ConverterVerifierError: Error, CustomStringConvertible {
    case componentNotFound
    case audioUnitStatus(String, OSStatus)

    public var description: String {
        switch self {
        case .componentNotFound:
            return "AUConverter AudioComponent not found"
        case .audioUnitStatus(let step, let status):
            return "AUConverter \(step) failed (OSStatus \(status))"
        }
    }
}

/// Runs Core Audio's in-process `AUConverter` (the same format/sample-rate conversion engine
/// AUHAL uses) from the 48 kHz stereo Int16 client format to any target device rate
/// (44.1 / 48 / 96 kHz, 2 ch Float32) and verifies pitch and level on both channels AFTER conversion.
/// Never touches real audio hardware and never triggers macOS microphone permission.
public enum ConverterVerifier {
    private final class PullProvider: @unchecked Sendable {
        let format: PCMFormat
        let pull: PlayoutPull

        init(format: PCMFormat, pull: @escaping PlayoutPull) {
            self.format = format
            self.pull = pull
        }
    }

    private static let renderInputCallback: AURenderCallback = { inRefCon, _, _, _, inNumberFrames, ioData in
        guard let ioData else { return kAudioUnitErr_InvalidParameter }
        let provider = Unmanaged<PullProvider>.fromOpaque(inRefCon).takeUnretainedValue()
        let bufList = UnsafeMutableAudioBufferListPointer(ioData)
        guard !bufList.isEmpty, let raw = bufList[0].mData else {
            return kAudioUnitErr_InvalidParameter
        }
        let neededBytes = Int(inNumberFrames) * provider.format.channels * MemoryLayout<Int16>.size
        guard Int(bufList[0].mDataByteSize) >= neededBytes else {
            return kAudioUnitErr_TooManyFramesToProcess
        }
        let samples = raw.assumingMemoryBound(to: Int16.self)
        samples.initialize(repeating: 0, count: Int(inNumberFrames) * provider.format.channels)
        provider.pull(samples, Int(inNumberFrames), provider.format)
        bufList[0].mDataByteSize = UInt32(neededBytes)
        return noErr
    }

    /// Pulls `durationSeconds` of converted stereo Float32 audio through `AUConverter` at
    /// `outputSampleRate` and independently verifies left and right channel pitch and RMS.
    public static func renderAndVerify(
        label: String,
        clientFormat: PCMFormat = BlackHoleOutput.clientFormat,
        outputSampleRate: Double,
        durationSeconds: Double = 0.5,
        pull: @escaping PlayoutPull,
        expectations: StereoSignalVerifier.Expectations
    ) throws -> StereoVerificationReport {
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_FormatConverter,
            componentSubType: kAudioUnitSubType_AUConverter,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &desc) else {
            throw ConverterVerifierError.componentNotFound
        }

        var maybeUnit: AudioUnit?
        let newStatus = AudioComponentInstanceNew(component, &maybeUnit)
        guard newStatus == noErr, let unit = maybeUnit else {
            throw ConverterVerifierError.audioUnitStatus("AudioComponentInstanceNew", newStatus)
        }
        defer {
            _ = AudioUnitUninitialize(unit)
            _ = AudioComponentInstanceDispose(unit)
        }

        let channels = UInt32(clientFormat.channels)
        let inBytesPerFrame = channels * UInt32(MemoryLayout<Int16>.size)
        var inputASBD = AudioStreamBasicDescription(
            mSampleRate: clientFormat.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: inBytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: inBytesPerFrame,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        var outputASBD = AudioStreamBasicDescription(
            mSampleRate: outputSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: UInt32(MemoryLayout<Float>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(MemoryLayout<Float>.size),
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        let inStatus = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            0,
            &inputASBD,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard inStatus == noErr else {
            throw ConverterVerifierError.audioUnitStatus("SetInputFormat", inStatus)
        }

        let outStatus = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Output,
            0,
            &outputASBD,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard outStatus == noErr else {
            throw ConverterVerifierError.audioUnitStatus("SetOutputFormat", outStatus)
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
            throw ConverterVerifierError.audioUnitStatus("SetMaximumFramesPerSlice", maxStatus)
        }

        let provider = PullProvider(format: clientFormat, pull: pull)
        let providerPtr = Unmanaged.passRetained(provider).toOpaque()
        defer { Unmanaged<PullProvider>.fromOpaque(providerPtr).release() }

        var cb = AURenderCallbackStruct(
            inputProc: renderInputCallback,
            inputProcRefCon: providerPtr
        )
        let cbStatus = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input,
            0,
            &cb,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        guard cbStatus == noErr else {
            throw ConverterVerifierError.audioUnitStatus("SetRenderCallback", cbStatus)
        }

        let initStatus = AudioUnitInitialize(unit)
        guard initStatus == noErr else {
            throw ConverterVerifierError.audioUnitStatus("AudioUnitInitialize", initStatus)
        }

        let totalFrames = max(512, Int((outputSampleRate * durationSeconds).rounded()))
        let blockFrames = 512
        var capturedLeft: [Float] = []
        var capturedRight: [Float] = []
        capturedLeft.reserveCapacity(totalFrames)
        capturedRight.reserveCapacity(totalFrames)

        var scratchLeft = [Float](repeating: 0, count: blockFrames)
        var scratchRight = [Float](repeating: 0, count: blockFrames)
        var rendered = 0
        var sampleTime = 0.0

        while rendered < totalFrames {
            let chunk = min(blockFrames, totalFrames - rendered)
            var flags: AudioUnitRenderActionFlags = []
            var ts = AudioTimeStamp()
            ts.mFlags = .sampleTimeValid
            ts.mSampleTime = sampleTime

            let status: OSStatus = scratchLeft.withUnsafeMutableBytes { lBytes in
                scratchRight.withUnsafeMutableBytes { rBytes in
                    let listPtr = AudioBufferList.allocate(maximumBuffers: 2)
                    defer { free(listPtr.unsafeMutablePointer) }
                    listPtr[0] = AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: UInt32(chunk * MemoryLayout<Float>.size),
                        mData: lBytes.baseAddress
                    )
                    listPtr[1] = AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: UInt32(chunk * MemoryLayout<Float>.size),
                        mData: rBytes.baseAddress
                    )
                    return AudioUnitRender(
                        unit,
                        &flags,
                        &ts,
                        0,
                        UInt32(chunk),
                        listPtr.unsafeMutablePointer
                    )
                }
            }
            guard status == noErr else {
                throw ConverterVerifierError.audioUnitStatus("AudioUnitRender", status)
            }

            capturedLeft.append(contentsOf: scratchLeft[0..<chunk])
            capturedRight.append(contentsOf: scratchRight[0..<chunk])
            rendered += chunk
            sampleTime += Double(chunk)
        }

        return StereoSignalVerifier.verify(
            label: label,
            left: capturedLeft,
            right: capturedRight,
            sampleRate: outputSampleRate,
            expectations: expectations
        )
    }

    /// Verifies conversion at fixed rates (44.1, 48, 96 kHz) and across a simulated live rate switch
    /// (48 kHz -> 96 kHz) using the same continuous `StereoToneGenerator`.
    public static func verifyRatesAndLiveSwitch(
        rates: [Double] = [44_100, 48_000, 96_000],
        liveSwitch: (Double, Double)? = (48_000, 96_000),
        leftFreqHz: Double = 440.0,
        rightFreqHz: Double = 880.0,
        amplitude: Double = 0.25,
        durationPerSegmentSeconds: Double = 0.4
    ) throws -> [StereoVerificationReport] {
        let expectations = StereoSignalVerifier.Expectations(
            leftFreqHz: leftFreqHz,
            rightFreqHz: rightFreqHz,
            minRMSdBFS: -30.0
        )
        var reports: [StereoVerificationReport] = []

        for rate in rates {
            let gen = StereoToneGenerator(leftFreqHz: leftFreqHz, rightFreqHz: rightFreqHz, amplitude: amplitude)
            let report = try renderAndVerify(
                label: String(format: "converter-fixed-%.0f", rate),
                outputSampleRate: rate,
                durationSeconds: durationPerSegmentSeconds,
                pull: { samples, frames, format in
                    gen.fill(samples, frames: frames, format: format)
                },
                expectations: expectations
            )
            reports.append(report)
        }

        if let (beforeRate, afterRate) = liveSwitch {
            let liveGen = StereoToneGenerator(leftFreqHz: leftFreqHz, rightFreqHz: rightFreqHz, amplitude: amplitude)
            let beforeReport = try renderAndVerify(
                label: String(format: "converter-live-before-%.0f", beforeRate),
                outputSampleRate: beforeRate,
                durationSeconds: durationPerSegmentSeconds,
                pull: { samples, frames, format in
                    liveGen.fill(samples, frames: frames, format: format)
                },
                expectations: expectations
            )
            let afterReport = try renderAndVerify(
                label: String(format: "converter-live-after-%.0f", afterRate),
                outputSampleRate: afterRate,
                durationSeconds: durationPerSegmentSeconds,
                pull: { samples, frames, format in
                    liveGen.fill(samples, frames: frames, format: format)
                },
                expectations: expectations
            )
            reports.append(beforeReport)
            reports.append(afterReport)
        }

        return reports
    }
}
