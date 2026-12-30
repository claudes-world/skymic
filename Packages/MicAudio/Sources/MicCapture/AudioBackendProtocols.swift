// SPDX-License-Identifier: MIT

import AVFoundation
import CMicCaptureRT
import Foundation
import MicLinkCore
import UIKit

struct AudioUnitStartResult: Equatable, Sendable {
    let format: PCMFormat
    let diagnostics: AudioUnitDiagnostics
}

protocol BackgroundTaskControlling: AnyObject {
    func begin(
        name: String,
        expirationHandler: @escaping @Sendable () -> Void,
        completion: @escaping @Sendable (Bool) -> Void
    )
    func end()
}

final class UIApplicationBackgroundTaskController: BackgroundTaskControlling {
    private var taskID: UIBackgroundTaskIdentifier = .invalid
    private let beginSystemTask: @MainActor (String, @escaping () -> Void) -> UIBackgroundTaskIdentifier
    private let endSystemTask: @MainActor (UIBackgroundTaskIdentifier) -> Void

    init(
        beginSystemTask: @escaping @MainActor (String, @escaping () -> Void) -> UIBackgroundTaskIdentifier = { name, handler in
            UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: handler)
        },
        endSystemTask: @escaping @MainActor (UIBackgroundTaskIdentifier) -> Void = { id in
            UIApplication.shared.endBackgroundTask(id)
        }
    ) {
        self.beginSystemTask = beginSystemTask
        self.endSystemTask = endSystemTask
    }

    func begin(
        name: String,
        expirationHandler: @escaping @Sendable () -> Void,
        completion: @escaping @Sendable (Bool) -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                completion(false)
                return
            }
            if self.taskID == .invalid {
                self.taskID = MainActor.assumeIsolated {
                    self.beginSystemTask(name) { [weak self] in
                        // UIKit invokes expiration handlers on the main thread; end synchronously.
                        if let self, self.taskID != .invalid {
                            let expiringID = self.taskID
                            self.taskID = .invalid
                            MainActor.assumeIsolated {
                                self.endSystemTask(expiringID)
                            }
                        }
                        expirationHandler()
                    }
                }
            }
            completion(self.taskID != .invalid)
        }
    }

    func end() {
        DispatchQueue.main.async {
            guard self.taskID != .invalid else { return }
            let idToEnd = self.taskID
            self.taskID = .invalid
            MainActor.assumeIsolated {
                self.endSystemTask(idToEnd)
            }
        }
    }
}

final class NoOpBackgroundTaskController: BackgroundTaskControlling {
    func begin(
        name: String,
        expirationHandler: @escaping @Sendable () -> Void,
        completion: @escaping @Sendable (Bool) -> Void
    ) {
        completion(true)
    }
    func end() {}
}

protocol AudioSessionControlling: AnyObject {
    var recordPermissionDenied: Bool { get }
    var isInputAvailable: Bool { get }
    var isSystemInputMuted: Bool { get }
    var currentSampleRate: Double { get }
    var currentIOBufferDurationSeconds: Double { get }
    var currentInputLatencySeconds: Double { get }
    var isOtherAudioPlaying: Bool { get }
    var currentInputDescription: String { get }
    var preferredInputSuppressedCount: Int { get }

    @discardableResult
    func configure(
        settings: CaptureSettings,
        activate: Bool,
        now: Double
    ) throws -> (voiceProcessingActive: Bool, sampleRate: Double)

    @discardableResult
    func applyPreferredInput(
        settings: CaptureSettings,
        voiceProcessingActive: Bool,
        isTopologyChange: Bool,
        now: Double
    ) -> Bool

    func guardCategory(
        settings: CaptureSettings,
        voiceProcessingActive: Bool,
        now: Double
    ) -> CategoryGuardOutcome

    func snapshot(trigger: String) -> AudioSessionSnapshot
    func deactivate()
    func resetAfterMediaServicesReset()
}

enum AudioUnitStartOutcome: Equatable, Sendable {
    case started(AudioUnitStartResult)
    case cancelledBeforeStart
}

protocol AudioUnitRunning: AnyObject {
    var isActive: Bool { get }
    var lastDiagnostics: AudioUnitDiagnostics? { get }
    var onMaxFramesPerSliceChanged: (@Sendable (UInt32) -> Void)? { get set }

    func start(
        useVoiceProcessing: Bool,
        sampleRate: Double,
        rtState: MicRTStateRef,
        onWillStart: (_ format: PCMFormat, _ unitLatencySeconds: Double, _ onDevice: Bool) -> Bool,
        onWillStopBeforeCleanup: () -> Void
    ) throws -> AudioUnitStartOutcome

    func stop(rtState: MicRTStateRef)
    func abandon(rtState: MicRTStateRef)
}
