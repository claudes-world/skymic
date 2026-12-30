// SPDX-License-Identifier: MIT

import AudioToolbox
import CMicOutputRT
import CoreAudio
import Foundation
import MicLinkCore

struct AudioDeviceDescriptor: Equatable, Sendable {
    let deviceID: AudioObjectID
    let uid: String
    let isAlive: Bool
    let outputChannels: Int
    let sampleRate: Double
    let streamFormatValid: Bool
    let bufferFrameSize: UInt32
    let deviceLatencyFrames: UInt32
    let safetyOffsetFrames: UInt32
    let streamLatencyFrames: UInt32
}

enum BackendEvent: Equatable, Sendable {
    case deviceListChanged
    case deviceIsAliveChanged(AudioObjectID)
    case sampleRateChanged(AudioObjectID)
    case bufferFrameSizeChanged(AudioObjectID)
    case audioServiceRestarted
}

enum OutputBackendError: Error, Equatable, Sendable, CustomStringConvertible {
    case deviceNotFound(uid: String)
    case deviceNotAlive(uid: String)
    case insufficientOutputChannels(found: Int, required: Int)
    case invalidStreamFormat(String)
    case audioComponentNotFound
    case audioUnitCreationFailed(OSStatus)
    case propertySetFailed(property: String, status: OSStatus)
    case propertyGetFailed(property: String, status: OSStatus)
    case bindingVerificationFailed(expected: AudioObjectID, actual: AudioObjectID, uid: String?)
    case formatVerificationFailed(String)
    case initializeFailed(OSStatus)
    case startRefusedUnbound(expected: AudioObjectID, actual: AudioObjectID)
    case startCancelled
    case startFailed(OSStatus)
    case listenerInstallationFailed(scope: String, property: String, status: OSStatus)

    var description: String {
        switch self {
        case .deviceNotFound(let uid):
            return "Audio device not found: \(uid)"
        case .deviceNotAlive(let uid):
            return "Audio device is not alive: \(uid)"
        case .insufficientOutputChannels(let found, let required):
            return "Audio device has \(found) output channels (need at least \(required))"
        case .invalidStreamFormat(let detail):
            return "Unreadable or invalid device stream format: \(detail)"
        case .audioComponentNotFound:
            return "AUHAL AudioComponent not found"
        case .audioUnitCreationFailed(let status):
            return "AudioComponentInstanceNew failed (OSStatus \(status))"
        case .propertySetFailed(let property, let status):
            return "Failed to set \(property) (OSStatus \(status))"
        case .propertyGetFailed(let property, let status):
            return "Failed to read \(property) (OSStatus \(status))"
        case .bindingVerificationFailed(let expected, let actual, let uid):
            return "AUHAL device read-back mismatch (expected \(expected), got \(actual), uid=\(uid ?? "nil"))"
        case .formatVerificationFailed(let detail):
            return "AUHAL client format verification failed: \(detail)"
        case .initializeFailed(let status):
            return "AudioUnitInitialize failed (OSStatus \(status))"
        case .startRefusedUnbound(let expected, let actual):
            return "Refused to start unbound AUHAL (expected \(expected), got \(actual))"
        case .startCancelled:
            return "Attempt invalidated before AudioOutputUnitStart"
        case .startFailed(let status):
            return "AudioOutputUnitStart failed (OSStatus \(status))"
        case .listenerInstallationFailed(let scope, let property, let status):
            return "Failed to install \(scope) HAL listener for \(property) (OSStatus \(status))"
        }
    }
}

protocol OutputUnitHandle: AnyObject, Sendable {
    var deviceID: AudioObjectID { get }
    var deviceUID: String { get }
    var deviceSampleRate: Double { get }
    var deviceBufferFrames: UInt32 { get }
    var timing: StreamTiming { get }

    func readBoundDeviceID() -> AudioObjectID
    func start(beforeHardwareStart: @Sendable () -> Bool) throws
    func stopAndDispose()
}

struct SendableRTStateRef: @unchecked Sendable {
    let raw: MicOutputRTStateRef
}

struct DeviceListenerRegistration: Hashable, Sendable {
    let id: UInt64
    let deviceID: AudioObjectID
    let serviceGeneration: UInt64
}

protocol OutputBackend: AnyObject, Sendable {
    func findDevice(exactUID: String) -> AudioDeviceDescriptor?
    func findDevice(orderedUIDs: [String]) -> AudioDeviceDescriptor?
    func isDeviceAlive(deviceID: AudioObjectID) -> Bool
    func openUnit(
        for device: AudioDeviceDescriptor,
        requiredUID: String,
        clientFormat: PCMFormat,
        rtState: SendableRTStateRef
    ) throws -> any OutputUnitHandle
    func installSystemListeners(handler: @escaping @Sendable (BackendEvent) -> Void) throws
    func removeSystemListeners()
    func installDeviceListeners(
        deviceID: AudioObjectID,
        serviceGeneration: UInt64,
        handler: @escaping @Sendable (BackendEvent) -> Void
    ) throws -> DeviceListenerRegistration
    func removeDeviceListeners(_ registration: DeviceListenerRegistration)
}

extension OutputBackend {
    func findDevice(orderedUIDs: [String]) -> AudioDeviceDescriptor? {
        var firstPresent: AudioDeviceDescriptor?
        for uid in orderedUIDs {
            guard let match = findDevice(exactUID: uid) else { continue }
            if match.isAlive && match.outputChannels >= 2 && match.sampleRate > 0 && match.streamFormatValid {
                return match
            }
            if firstPresent == nil {
                firstPresent = match
            }
        }
        return firstPresent
    }
}
