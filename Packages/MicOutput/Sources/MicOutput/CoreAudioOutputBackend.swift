// SPDX-License-Identifier: MIT

import AudioToolbox
import CMicOutputRT
import CoreAudio
import Foundation
import MicLinkCore
import os

// Core Audio HAL + AUHAL backend for BlackHole 2ch output only.
// Strictly binds by exact device UID, reads back the bound device before starting,
// never reads or modifies system routing selections, and requests a per-process 256-frame
// buffer on our own AUHAL (leaving other processes' device buffer size unchanged).

private struct PropertyListenerRegistration: @unchecked Sendable {
    let objectID: AudioObjectID
    let address: AudioObjectPropertyAddress
    let block: AudioObjectPropertyListenerBlock
}

private enum CoreAudioQuery {
    static let systemObject = AudioObjectID(kAudioObjectSystemObject)

    static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func getUInt32(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> UInt32? {
        var addr = address(selector, scope: scope)
        guard AudioObjectHasProperty(objectID, &addr) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    static func getFloat64(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> Float64? {
        var addr = address(selector, scope: scope)
        guard AudioObjectHasProperty(objectID, &addr) else { return nil }
        var value: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    static func getString(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> String? {
        var addr = address(selector, scope: scope)
        guard AudioObjectHasProperty(objectID, &addr) else { return nil }
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &value)
        guard status == noErr, let retained = value else { return nil }
        return retained.takeRetainedValue() as String
    }

    static func getObjectIDs(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> [AudioObjectID] {
        var addr = address(selector, scope: scope)
        guard AudioObjectHasProperty(objectID, &addr) else { return [] }
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(objectID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &ids)
        return status == noErr ? ids : []
    }

    static func outputChannelCount(for deviceID: AudioObjectID) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeOutput)
        guard AudioObjectHasProperty(deviceID, &addr) else { return 0 }
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, raw)
        guard status == noErr else { return 0 }
        let listPtr = raw.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(listPtr)
        var total = 0
        for buffer in buffers {
            total += Int(buffer.mNumberChannels)
        }
        return total
    }

    static func readOutputStreamFormatAndLatency(for deviceID: AudioObjectID) -> (valid: Bool, streamLatencyFrames: UInt32) {
        let streams = getObjectIDs(deviceID, selector: kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        guard let firstStream = streams.first else {
            return (false, 0)
        }

        var fmtAddr = address(kAudioStreamPropertyVirtualFormat, scope: kAudioObjectPropertyScopeGlobal)
        var asbd = AudioStreamBasicDescription()
        var fmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let fmtStatus = AudioObjectGetPropertyData(firstStream, &fmtAddr, 0, nil, &fmtSize, &asbd)
        let valid = fmtStatus == noErr && asbd.mSampleRate > 0 && asbd.mChannelsPerFrame > 0

        let streamLatency = getUInt32(firstStream, selector: kAudioStreamPropertyLatency) ?? 0
        return (valid, streamLatency)
    }

    static func readDeviceBufferFrameSizeRange(for deviceID: AudioObjectID) -> AudioValueRange? {
        for scope in [kAudioObjectPropertyScopeOutput, kAudioObjectPropertyScopeGlobal] {
            var addr = address(kAudioDevicePropertyBufferFrameSizeRange, scope: scope)
            guard AudioObjectHasProperty(deviceID, &addr) else { continue }
            var range = AudioValueRange(mMinimum: 0, mMaximum: 0)
            var size = UInt32(MemoryLayout<AudioValueRange>.size)
            if AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &range) == noErr,
               range.mMinimum > 0, range.mMaximum >= range.mMinimum {
                return range
            }
        }
        return nil
    }

    static func readDeviceBufferFrameSize(for deviceID: AudioObjectID) -> UInt32 {
        if let outputSize = getUInt32(
            deviceID,
            selector: kAudioDevicePropertyBufferFrameSize,
            scope: kAudioObjectPropertyScopeOutput
        ), outputSize > 0 {
            return outputSize
        }
        return getUInt32(
            deviceID,
            selector: kAudioDevicePropertyBufferFrameSize,
            scope: kAudioObjectPropertyScopeGlobal
        ) ?? 0
    }
}

private struct UnitBox: @unchecked Sendable {
    var unit: AudioUnit?
    #if DEBUG
    var started: Bool = false
    #endif
}

internal struct CoreAudioUnitOperations: @unchecked Sendable {
    let readBoundDeviceID: @Sendable (AudioUnit) -> AudioObjectID
    let readDeviceUID: @Sendable (AudioObjectID) -> String?
    let startUnit: @Sendable (AudioUnit) -> OSStatus
    let stopUnit: @Sendable (AudioUnit) -> OSStatus
    let uninitializeUnit: @Sendable (AudioUnit) -> OSStatus
    let disposeUnit: @Sendable (AudioUnit) -> OSStatus

    static let live = CoreAudioUnitOperations(
        readBoundDeviceID: { unit in
            var boundID = AudioObjectID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout<AudioObjectID>.size)
            let status = AudioUnitGetProperty(
                unit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &boundID,
                &size
            )
            return status == noErr ? boundID : AudioObjectID(kAudioObjectUnknown)
        },
        readDeviceUID: { deviceID in
            CoreAudioQuery.getString(deviceID, selector: kAudioDevicePropertyDeviceUID)
        },
        startUnit: { unit in
            AudioOutputUnitStart(unit)
        },
        stopUnit: { unit in
            AudioOutputUnitStop(unit)
        },
        uninitializeUnit: { unit in
            AudioUnitUninitialize(unit)
        },
        disposeUnit: { unit in
            AudioComponentInstanceDispose(unit)
        }
    )
}

final class CoreAudioOutputUnit: OutputUnitHandle, @unchecked Sendable {
    let deviceID: AudioObjectID
    let deviceUID: String
    let deviceSampleRate: Double
    let deviceBufferFrames: UInt32
    let timing: StreamTiming

    private let unitLock: OSAllocatedUnfairLock<UnitBox>
    private let requiredUID: String
    private let operations: CoreAudioUnitOperations

    init(
        unit: AudioUnit,
        deviceID: AudioObjectID,
        deviceUID: String,
        requiredUID: String,
        deviceSampleRate: Double,
        deviceBufferFrames: UInt32,
        timing: StreamTiming,
        operations: CoreAudioUnitOperations = .live
    ) {
        self.deviceID = deviceID
        self.deviceUID = deviceUID
        self.requiredUID = requiredUID
        self.deviceSampleRate = deviceSampleRate
        self.deviceBufferFrames = deviceBufferFrames
        self.timing = timing
        self.operations = operations
        self.unitLock = OSAllocatedUnfairLock(initialState: UnitBox(unit: unit))
    }

    deinit {
        stopAndDispose()
    }

    func readBoundDeviceID() -> AudioObjectID {
        let box = unitLock.withLock { $0 }
        guard let unit = box.unit else { return AudioObjectID(kAudioObjectUnknown) }
        return operations.readBoundDeviceID(unit)
    }

    func start(beforeHardwareStart: @Sendable () -> Bool) throws {
        let box = unitLock.withLock { $0 }
        guard let unit = box.unit else {
            throw OutputBackendError.startRefusedUnbound(
                expected: deviceID,
                actual: AudioObjectID(kAudioObjectUnknown)
            )
        }

        // Defense-in-depth: never start an unbound AUHAL or a unit bound to any other device.
        let boundID = readBoundDeviceID()
        guard boundID != AudioObjectID(kAudioObjectUnknown), boundID == deviceID else {
            throw OutputBackendError.startRefusedUnbound(expected: deviceID, actual: boundID)
        }
        let actualUID = operations.readDeviceUID(boundID)
        guard actualUID == requiredUID else {
            throw OutputBackendError.bindingVerificationFailed(
                expected: deviceID,
                actual: boundID,
                uid: actualUID
            )
        }

        // Re-validate attempt ID and event generation AFTER synchronous binding and UID queries,
        // immediately before committing to AudioOutputUnitStart.
        guard beforeHardwareStart() else {
            throw OutputBackendError.startCancelled
        }

        let status = operations.startUnit(unit)
        guard status == noErr else {
            throw OutputBackendError.startFailed(status)
        }
        #if DEBUG
        let didMarkStarted = unitLock.withLock { box -> Bool in
            guard box.unit != nil, !box.started else { return false }
            box.started = true
            return true
        }
        if didMarkStarted {
            OutputResourceAccounting.shared.coreAudioUnitDidStart()
        }
        #endif
    }

    func stopAndDispose() {
        let box: UnitBox = unitLock.withLock { current in
            let existing = current
            current.unit = nil
            #if DEBUG
            current.started = false
            #endif
            return existing
        }
        guard let unit = box.unit else { return }
        _ = operations.stopUnit(unit)
        #if DEBUG
        if box.started {
            OutputResourceAccounting.shared.coreAudioUnitDidStop()
        }
        #endif
        _ = operations.uninitializeUnit(unit)
        _ = operations.disposeUnit(unit)
    }
}

final class CoreAudioOutputBackend: OutputBackend, @unchecked Sendable {
    private let listenerQueue = DispatchQueue(
        label: "do.claude.skymic.micoutput.hal-listeners",
        qos: .userInitiated
    )

    private struct DeviceListenerRecord: @unchecked Sendable {
        let deviceID: AudioObjectID
        let serviceGeneration: UInt64
        let active: OSAllocatedUnfairLock<Bool>
        let registrations: [PropertyListenerRegistration]
    }

    private struct ListenerState: @unchecked Sendable {
        var system: [PropertyListenerRegistration] = []
        var nextDeviceRegistrationID: UInt64 = 1
        var device: [DeviceListenerRegistration: DeviceListenerRecord] = [:]
    }

    private let listenerLock = OSAllocatedUnfairLock<ListenerState>(initialState: ListenerState())

    deinit {
        removeAllListeners()
    }

    func findDevice(exactUID: String) -> AudioDeviceDescriptor? {
        findDevice(orderedUIDs: [exactUID])
    }

    func findDevice(orderedUIDs: [String]) -> AudioDeviceDescriptor? {
        let matched = Self.queryDescriptors(orderedUIDs: orderedUIDs)
        return KnownOutputDevices.selectPreferred(from: matched, orderedUIDs: orderedUIDs)
    }

    /// Strictly read-only descriptor enumeration for `orderedUIDs` shared by both
    /// `CoreAudioOutputBackend` and `KnownOutputDevices.preferredUsableDevice(orderedUIDs:)`.
    internal static func queryDescriptors(orderedUIDs: [String]) -> [AudioDeviceDescriptor] {
        guard !orderedUIDs.isEmpty else { return [] }
        let wanted = Set(orderedUIDs)
        let deviceIDs = CoreAudioQuery.getObjectIDs(
            CoreAudioQuery.systemObject,
            selector: kAudioHardwarePropertyDevices
        )

        var matched: [AudioDeviceDescriptor] = []
        for id in deviceIDs {
            guard let uid = CoreAudioQuery.getString(id, selector: kAudioDevicePropertyDeviceUID),
                  wanted.contains(uid) else {
                continue
            }

            let isAlive = (CoreAudioQuery.getUInt32(id, selector: kAudioDevicePropertyDeviceIsAlive) ?? 0) != 0
            let outputChannels = CoreAudioQuery.outputChannelCount(for: id)
            let sampleRate = CoreAudioQuery.getFloat64(id, selector: kAudioDevicePropertyNominalSampleRate) ?? 0
            let streamInfo = CoreAudioQuery.readOutputStreamFormatAndLatency(for: id)
            let bufferFrameSize = CoreAudioQuery.readDeviceBufferFrameSize(for: id)
            let deviceLatency = CoreAudioQuery.getUInt32(
                id,
                selector: kAudioDevicePropertyLatency,
                scope: kAudioObjectPropertyScopeOutput
            ) ?? 0
            let safetyOffset = CoreAudioQuery.getUInt32(
                id,
                selector: kAudioDevicePropertySafetyOffset,
                scope: kAudioObjectPropertyScopeOutput
            ) ?? 0

            matched.append(AudioDeviceDescriptor(
                deviceID: id,
                uid: uid,
                isAlive: isAlive,
                outputChannels: outputChannels,
                sampleRate: sampleRate,
                streamFormatValid: streamInfo.valid,
                bufferFrameSize: bufferFrameSize,
                deviceLatencyFrames: deviceLatency,
                safetyOffsetFrames: safetyOffset,
                streamLatencyFrames: streamInfo.streamLatencyFrames
            ))
        }

        return matched
    }

    func isDeviceAlive(deviceID: AudioObjectID) -> Bool {
        guard deviceID != AudioObjectID(kAudioObjectUnknown) else { return false }
        return (CoreAudioQuery.getUInt32(deviceID, selector: kAudioDevicePropertyDeviceIsAlive) ?? 0) != 0
    }

    func openUnit(
        for device: AudioDeviceDescriptor,
        requiredUID: String,
        clientFormat: PCMFormat,
        rtState: SendableRTStateRef
    ) throws -> any OutputUnitHandle {
        guard device.uid == requiredUID else {
            throw OutputBackendError.deviceNotFound(uid: requiredUID)
        }
        guard device.isAlive else {
            throw OutputBackendError.deviceNotAlive(uid: requiredUID)
        }
        guard device.outputChannels >= 2 else {
            throw OutputBackendError.insufficientOutputChannels(found: device.outputChannels, required: 2)
        }
        guard device.sampleRate > 0, device.streamFormatValid else {
            throw OutputBackendError.invalidStreamFormat(
                "sampleRate=\(device.sampleRate), streamFormatValid=\(device.streamFormatValid)"
            )
        }

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &desc) else {
            throw OutputBackendError.audioComponentNotFound
        }

        var maybeUnit: AudioUnit?
        let newStatus = AudioComponentInstanceNew(component, &maybeUnit)
        guard newStatus == noErr, let unit = maybeUnit else {
            throw OutputBackendError.audioUnitCreationFailed(newStatus)
        }

        var keepUnit = false
        defer {
            if !keepUnit {
                _ = AudioUnitUninitialize(unit)
                _ = AudioComponentInstanceDispose(unit)
            }
        }

        // Disable input bus (element 1) and enable output bus (element 0).
        var disableInput: UInt32 = 0
        let disableStatus = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Input,
            1,
            &disableInput,
            UInt32(MemoryLayout<UInt32>.size)
        )
        guard disableStatus == noErr else {
            throw OutputBackendError.propertySetFailed(property: "EnableIO(input=0)", status: disableStatus)
        }

        var enableOutput: UInt32 = 1
        let enableStatus = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Output,
            0,
            &enableOutput,
            UInt32(MemoryLayout<UInt32>.size)
        )
        guard enableStatus == noErr else {
            throw OutputBackendError.propertySetFailed(property: "EnableIO(output=1)", status: enableStatus)
        }

        // Bind explicitly to BlackHole 2ch by AudioObjectID.
        var targetDeviceID = device.deviceID
        let bindStatus = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &targetDeviceID,
            UInt32(MemoryLayout<AudioObjectID>.size)
        )
        guard bindStatus == noErr else {
            throw OutputBackendError.propertySetFailed(property: "CurrentDevice", status: bindStatus)
        }

        // Read back the bound device and verify both AudioObjectID and exact UID.
        var readBackID = AudioObjectID(kAudioObjectUnknown)
        var readBackSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let readBackStatus = AudioUnitGetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &readBackID,
            &readBackSize
        )
        guard readBackStatus == noErr else {
            throw OutputBackendError.propertyGetFailed(property: "CurrentDevice", status: readBackStatus)
        }
        let readBackUID = CoreAudioQuery.getString(readBackID, selector: kAudioDevicePropertyDeviceUID)
        guard readBackID != AudioObjectID(kAudioObjectUnknown),
              readBackID == device.deviceID,
              readBackUID == requiredUID else {
            throw OutputBackendError.bindingVerificationFailed(
                expected: device.deviceID,
                actual: readBackID,
                uid: readBackUID
            )
        }

        // Verify AUHAL output-side format is readable and has at least 2 channels.
        var deviceSideFormat = AudioStreamBasicDescription()
        var deviceSideSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let outFmtStatus = AudioUnitGetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Output,
            0,
            &deviceSideFormat,
            &deviceSideSize
        )
        guard outFmtStatus == noErr else {
            throw OutputBackendError.propertyGetFailed(property: "StreamFormat(output)", status: outFmtStatus)
        }
        guard deviceSideFormat.mSampleRate > 0, deviceSideFormat.mChannelsPerFrame >= 2 else {
            throw OutputBackendError.invalidStreamFormat(
                "AUHAL output format rate=\(deviceSideFormat.mSampleRate) ch=\(deviceSideFormat.mChannelsPerFrame)"
            )
        }

        // Request a 256-frame buffer on OUR OWN AUHAL for this process only (Point 7).
        // Core Audio HAL applies kAudioDevicePropertyBufferFrameSize per client process without
        // altering other applications' buffer frame size or firing notifications in other processes.
        let desiredFrames: UInt32 = 256
        var targetFrames = desiredFrames
        if let range = CoreAudioQuery.readDeviceBufferFrameSizeRange(for: device.deviceID) {
            let minF = UInt32(ceil(range.mMinimum))
            let maxF = UInt32(floor(range.mMaximum))
            if maxF >= minF {
                targetFrames = min(max(desiredFrames, minF), maxF)
            }
        }
        var requestFrames = targetFrames
        _ = AudioUnitSetProperty(
            unit,
            kAudioDevicePropertyBufferFrameSize,
            kAudioUnitScope_Global,
            0,
            &requestFrames,
            UInt32(MemoryLayout<UInt32>.size)
        )
        var actualBufferFrames = device.bufferFrameSize
        var actualBufferSize = UInt32(MemoryLayout<UInt32>.size)
        var unitReadBackFrames: UInt32 = 0
        if AudioUnitGetProperty(
            unit,
            kAudioDevicePropertyBufferFrameSize,
            kAudioUnitScope_Global,
            0,
            &unitReadBackFrames,
            &actualBufferSize
        ) == noErr, unitReadBackFrames > 0 {
            actualBufferFrames = unitReadBackFrames
        } else {
            let queried = CoreAudioQuery.readDeviceBufferFrameSize(for: device.deviceID)
            if queried > 0 {
                actualBufferFrames = queried
            }
        }

        // Configure AUHAL MaximumFramesPerSlice (unit-internal ceiling covering any runtime resize).
        let rateRatio = max(1.0, clientFormat.sampleRate / max(device.sampleRate, 8_000.0))
        let scaledFrames = UInt32(ceil(Double(max(max(device.bufferFrameSize, actualBufferFrames), 512)) * rateRatio)) + 256
        var maxFramesPerSlice = max(UInt32(4096), scaledFrames)
        let maxFramesStatus = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global,
            0,
            &maxFramesPerSlice,
            UInt32(MemoryLayout<UInt32>.size)
        )
        guard maxFramesStatus == noErr else {
            throw OutputBackendError.propertySetFailed(
                property: "MaximumFramesPerSlice",
                status: maxFramesStatus
            )
        }

        // Set client format on Input scope, element 0: 48 kHz, stereo, interleaved signed Int16.
        let channels = UInt32(clientFormat.channels)
        let bytesPerFrame = channels * UInt32(MemoryLayout<Int16>.size)
        var clientASBD = AudioStreamBasicDescription(
            mSampleRate: clientFormat.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        let setClientFmtStatus = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            0,
            &clientASBD,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard setClientFmtStatus == noErr else {
            throw OutputBackendError.propertySetFailed(
                property: "StreamFormat(input)",
                status: setClientFmtStatus
            )
        }

        // Read back client format to verify AUHAL accepted 48 kHz stereo Int16 interleaved.
        var verifyClientASBD = AudioStreamBasicDescription()
        var verifyClientSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let getClientFmtStatus = AudioUnitGetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            0,
            &verifyClientASBD,
            &verifyClientSize
        )
        guard getClientFmtStatus == noErr else {
            throw OutputBackendError.propertyGetFailed(
                property: "StreamFormat(input-readback)",
                status: getClientFmtStatus
            )
        }
        let isInterleaved = (verifyClientASBD.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
        guard verifyClientASBD.mFormatID == kAudioFormatLinearPCM,
              verifyClientASBD.mSampleRate == clientFormat.sampleRate,
              verifyClientASBD.mChannelsPerFrame == channels,
              verifyClientASBD.mBitsPerChannel == 16,
              isInterleaved else {
            throw OutputBackendError.formatVerificationFailed(
                "got rate=\(verifyClientASBD.mSampleRate) ch=\(verifyClientASBD.mChannelsPerFrame) bits=\(verifyClientASBD.mBitsPerChannel) flags=\(verifyClientASBD.mFormatFlags)"
            )
        }

        // Install pure-C lock-free render callback.
        var callbackStruct = AURenderCallbackStruct(
            inputProc: mic_output_rt_render_callback,
            inputProcRefCon: UnsafeMutableRawPointer(rtState.raw)
        )
        let cbStatus = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input,
            0,
            &callbackStruct,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        guard cbStatus == noErr else {
            throw OutputBackendError.propertySetFailed(property: "SetRenderCallback", status: cbStatus)
        }

        // Initialize unit (do NOT start it yet).
        let initStatus = AudioUnitInitialize(unit)
        guard initStatus == noErr else {
            throw OutputBackendError.initializeFailed(initStatus)
        }

        // Read AUHAL unit latency (seconds, includes internal converter latency if resampling).
        var unitLatencySeconds: Float64 = 0
        var latencySize = UInt32(MemoryLayout<Float64>.size)
        if AudioUnitGetProperty(
            unit,
            kAudioUnitProperty_Latency,
            kAudioUnitScope_Global,
            0,
            &unitLatencySeconds,
            &latencySize
        ) != noErr {
            unitLatencySeconds = 0
        }

        let effectiveRate = deviceSideFormat.mSampleRate > 0 ? deviceSideFormat.mSampleRate : device.sampleRate
        let ioBufferSeconds = effectiveRate > 0 ? Double(actualBufferFrames) / effectiveRate : 0
        let totalLatencyFrames = UInt64(device.deviceLatencyFrames)
            + UInt64(device.safetyOffsetFrames)
            + UInt64(device.streamLatencyFrames)
        let deviceLatencySeconds = effectiveRate > 0 ? Double(totalLatencyFrames) / effectiveRate : 0
        let timing = StreamTiming(
            clientFormat,
            buffer: ioBufferSeconds,
            latency: deviceLatencySeconds + max(0, unitLatencySeconds)
        )

        keepUnit = true
        return CoreAudioOutputUnit(
            unit: unit,
            deviceID: device.deviceID,
            deviceUID: device.uid,
            requiredUID: requiredUID,
            deviceSampleRate: effectiveRate,
            deviceBufferFrames: actualBufferFrames,
            timing: timing
        )
    }

    func installSystemListeners(handler: @escaping @Sendable (BackendEvent) -> Void) throws {
        removeSystemListeners()

        let entries: [(AudioObjectPropertySelector, String, BackendEvent)] = [
            (kAudioHardwarePropertyDevices, "Devices", .deviceListChanged),
            (kAudioHardwarePropertyServiceRestarted, "ServiceRestarted", .audioServiceRestarted),
        ]

        var installed: [PropertyListenerRegistration] = []
        for (selector, name, event) in entries {
            var addr = CoreAudioQuery.address(selector, scope: kAudioObjectPropertyScopeGlobal)
            let block: AudioObjectPropertyListenerBlock = { _, _ in
                handler(event)
            }
            let status = AudioObjectAddPropertyListenerBlock(
                CoreAudioQuery.systemObject,
                &addr,
                listenerQueue,
                block
            )
            guard status == noErr else {
                rollback(installed)
                throw OutputBackendError.listenerInstallationFailed(
                    scope: "system",
                    property: name,
                    status: status
                )
            }
            installed.append(
                PropertyListenerRegistration(
                    objectID: CoreAudioQuery.systemObject,
                    address: addr,
                    block: block
                )
            )
        }

        let finalInstalled = installed
        listenerLock.withLock { state in
            state.system = finalInstalled
        }
    }

    func removeSystemListeners() {
        let toRemove: [PropertyListenerRegistration] = listenerLock.withLock { state in
            let existing = state.system
            state.system = []
            return existing
        }
        rollback(toRemove)
    }

    func installDeviceListeners(
        deviceID: AudioObjectID,
        serviceGeneration: UInt64,
        handler: @escaping @Sendable (BackendEvent) -> Void
    ) throws -> DeviceListenerRegistration {
        var outputBufferAddr = CoreAudioQuery.address(
            kAudioDevicePropertyBufferFrameSize,
            scope: kAudioObjectPropertyScopeOutput
        )
        let bufferScope: AudioObjectPropertyScope = AudioObjectHasProperty(deviceID, &outputBufferAddr)
            ? kAudioObjectPropertyScopeOutput
            : kAudioObjectPropertyScopeGlobal

        let entries: [(AudioObjectPropertySelector, AudioObjectPropertyScope, String, BackendEvent)] = [
            (kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal, "DeviceIsAlive", .deviceIsAliveChanged(deviceID)),
            (kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, "NominalSampleRate", .sampleRateChanged(deviceID)),
            (kAudioDevicePropertyBufferFrameSize, bufferScope, "BufferFrameSize", .bufferFrameSizeChanged(deviceID)),
        ]

        let active = OSAllocatedUnfairLock<Bool>(initialState: true)
        var installed: [PropertyListenerRegistration] = []
        for (selector, scope, name, event) in entries {
            var addr = CoreAudioQuery.address(selector, scope: scope)
            let block: AudioObjectPropertyListenerBlock = { _, _ in
                guard active.withLock({ $0 }) else { return }
                handler(event)
            }
            let status = AudioObjectAddPropertyListenerBlock(
                deviceID,
                &addr,
                listenerQueue,
                block
            )
            guard status == noErr else {
                active.withLock { $0 = false }
                rollback(installed)
                throw OutputBackendError.listenerInstallationFailed(
                    scope: "device(\(deviceID))",
                    property: name,
                    status: status
                )
            }
            installed.append(
                PropertyListenerRegistration(
                    objectID: deviceID,
                    address: addr,
                    block: block
                )
            )
        }

        let finalInstalled = installed
        return listenerLock.withLock { state in
            let id = state.nextDeviceRegistrationID
            state.nextDeviceRegistrationID &+= 1
            if state.nextDeviceRegistrationID == 0 {
                state.nextDeviceRegistrationID = 1
            }
            let registration = DeviceListenerRegistration(
                id: id,
                deviceID: deviceID,
                serviceGeneration: serviceGeneration
            )
            state.device[registration] = DeviceListenerRecord(
                deviceID: deviceID,
                serviceGeneration: serviceGeneration,
                active: active,
                registrations: finalInstalled
            )
            return registration
        }
    }

    func removeDeviceListeners(_ registration: DeviceListenerRegistration) {
        let record: DeviceListenerRecord? = listenerLock.withLock { state in
            state.device.removeValue(forKey: registration)
        }
        guard let record else { return }
        record.active.withLock { $0 = false }
        rollback(record.registrations)
    }

    internal var installedSystemListenerCount: Int {
        listenerLock.withLock { $0.system.count }
    }

    internal var installedDeviceListenerRegistrationCount: Int {
        listenerLock.withLock { $0.device.count }
    }

    internal func installedDeviceListenerCount(deviceID: AudioObjectID) -> Int {
        listenerLock.withLock { state in
            state.device.values
                .filter { $0.deviceID == deviceID }
                .reduce(0) { $0 + $1.registrations.count }
        }
    }

    private func rollback(_ registrations: [PropertyListenerRegistration]) {
        for reg in registrations {
            var addr = reg.address
            _ = AudioObjectRemovePropertyListenerBlock(reg.objectID, &addr, listenerQueue, reg.block)
        }
    }

    private func removeAllListeners() {
        let (systemRegs, deviceRecords): ([PropertyListenerRegistration], [DeviceListenerRecord]) =
            listenerLock.withLock { state in
                let sys = state.system
                let dev = Array(state.device.values)
                state.system = []
                state.device = [:]
                return (sys, dev)
            }
        for record in deviceRecords {
            record.active.withLock { $0 = false }
            rollback(record.registrations)
        }
        rollback(systemRegs)
    }
}
