// SPDX-License-Identifier: MIT

import AVFoundation
import Foundation
import MicCapture
import MicLinkCore
import MicLinkRTC
import MicLinkSignaling
import os

// MARK: - Sender Effect Runner (Single Serialized Event Loop, Zero Rules of Its Own)

/// Origin of a mute or unmute request serialized on `SenderEffectRunner`'s queue.
public enum SenderMuteOrigin: Equatable, Sendable {
    /// Normal Mute / Unmute button in the main app (or debug mute command).
    case appButton
    /// Floating Picture-in-Picture Pause (`setPlaying(false)`).
    case floatingWindowPause
    /// Floating Picture-in-Picture Play (`setPlaying(true)`), carrying two-tap confirmation and known interruption generation.
    case floatingWindowPlay(twoTapConfirmed: Bool, knownCaptureInterruptionGeneration: UInt64)
    /// Session-scoped surface such as Dynamic Island / Live Activity (`setMuteIfCurrentSession`).
    case sessionSurface
    /// Authenticated remote mute/unmute request from the paired Mac over the `ctl` channel.
    case remoteMac(linkID: UUID)
}

#if DEBUG
/// Internal serialization seam for deterministic 100,000-sequence property tests.
/// Release builds use `SenderEffectRunner.runnerQueue` directly with zero indirection.
protocol RunnerSerialExecuting: AnyObject, Sendable {
    func async(_ work: @escaping @Sendable () -> Void)
    func sync<T>(_ work: () -> T) -> T
}

final class DispatchQueueRunnerExecutor: RunnerSerialExecuting, @unchecked Sendable {
    let queue = DispatchQueue(label: "do.claude.skymic.sender.effectrunner", qos: .userInitiated)
    private let key = DispatchSpecificKey<UInt8>()

    init() {
        queue.setSpecific(key: key, value: 1)
    }

    func async(_ work: @escaping @Sendable () -> Void) {
        queue.async(execute: work)
    }

    func sync<T>(_ work: () -> T) -> T {
        if DispatchQueue.getSpecific(key: key) != nil {
            return work()
        }
        return queue.sync(execute: work)
    }
}

/// Optional synchronous test-only seams avoiding Swift `Task` creation during 100,000-sequence property runs.
/// Excluded from Release builds; production adapters never conform to these protocols.
protocol SyncSenderSignalingChannelHandle: SenderSignalingChannelHandle {
    func negotiateSync(session: UUID, offerSDP: Data) -> Result<Data, SignalFailure>
    func closeSync()
}

protocol SyncSenderSignalingClientDriving: SenderSignalingClientDriving {
    func openSessionSync(
        peer: PeerRecord,
        localID: DeviceID,
        store: any PairingStore
    ) -> Result<any SenderSignalingChannelHandle, SignalFailure>
}

protocol SyncSenderRTCLinkHandle: SenderRTCLinkHandle {
    func prepareOfferSync() -> Result<Data, SignalFailure>
    func applyAnswerSync(_ answerData: Data) -> Result<Void, SignalFailure>
    func closeSync(reason: SignalFailure)
}
#endif

public struct SenderRunnerSnapshot: Sendable {
    public let generation: UInt64
    public let machine: SenderMachine
    public let nowMs: UInt64
    public let recoveryReason: RecoveryReason?
    public let haltReason: HaltReason?
    public let storeErrorMessage: String?
    public let networkQuality: NetworkQualityMetrics
    public let txAudioPackets: UInt64
    public let inputLevelDBFS: Float
    public let confirmedCaptureMuted: Bool
    public let requiresTwoTapUnmute: Bool
    public let isAudioInterrupted: Bool
    public let captureInterruptionGeneration: UInt64
    public let muteOrder: UInt64

    public init(
        generation: UInt64,
        machine: SenderMachine,
        nowMs: UInt64,
        recoveryReason: RecoveryReason?,
        haltReason: HaltReason?,
        storeErrorMessage: String?,
        networkQuality: NetworkQualityMetrics,
        txAudioPackets: UInt64,
        inputLevelDBFS: Float,
        confirmedCaptureMuted: Bool = false,
        requiresTwoTapUnmute: Bool = false,
        isAudioInterrupted: Bool = false,
        captureInterruptionGeneration: UInt64 = 0,
        muteOrder: UInt64 = 0
    ) {
        self.generation = generation
        self.machine = machine
        self.nowMs = nowMs
        self.recoveryReason = recoveryReason
        self.haltReason = haltReason
        self.storeErrorMessage = storeErrorMessage
        self.networkQuality = networkQuality
        self.txAudioPackets = txAudioPackets
        self.inputLevelDBFS = inputLevelDBFS
        self.confirmedCaptureMuted = confirmedCaptureMuted
        self.requiresTwoTapUnmute = requiresTwoTapUnmute
        self.isAudioInterrupted = isAudioInterrupted
        self.captureInterruptionGeneration = captureInterruptionGeneration
        self.muteOrder = muteOrder
    }

    public static func initial(nowMs: UInt64 = 0) -> SenderRunnerSnapshot {
        SenderRunnerSnapshot(
            generation: 0,
            machine: SenderMachine(),
            nowMs: nowMs,
            recoveryReason: nil,
            haltReason: nil,
            storeErrorMessage: nil,
            networkQuality: .empty,
            txAudioPackets: 0,
            inputLevelDBFS: -120.0
        )
    }
}

public final class SenderEffectRunner: @unchecked Sendable {
    struct ActiveLinkEntry {
        let epoch: UInt64
        let id: UUID
        var openHandle: SignalingOpenHandle?
        var openTask: Task<Void, Never>?
        var channel: (any SenderSignalingChannelHandle)?
        var rtcLink: (any SenderRTCLinkHandle)?
        var workTasks: [Task<Void, Never>] = []
        var didEmitPrepared: Bool = false
        var didEmitApplied: Bool = false
        var isGateOpen: Bool = false
    }

    #if DEBUG
    private static let fallbackDebugQueue = DispatchQueue(label: "do.claude.skymic.sender.fallback", qos: .userInitiated)
    private var runnerExecutor: any RunnerSerialExecuting = DispatchQueueRunnerExecutor()
    var runnerQueue: DispatchQueue {
        (runnerExecutor as? DispatchQueueRunnerExecutor)?.queue ?? Self.fallbackDebugQueue
    }
    #else
    let runnerQueue = DispatchQueue(label: "do.claude.skymic.sender.effectrunner", qos: .userInitiated)
    private let runnerQueueKey = DispatchSpecificKey<UInt8>()
    #endif
    private lazy var teardownQueue = DispatchQueue(label: "do.claude.skymic.sender.teardown", qos: .utility)

    private let localID: DeviceID
    private let store: any PairingStore
    private let capture: any SenderCaptureDriving
    private let signaling: any SenderSignalingClientDriving
    private let rtcFactory: any SenderRTCLinkCreating
    let clock: any MonotonicClock
    private let alarmScheduler: any AlarmScheduling
    private let newID: @Sendable () -> UUID
    private let requestRecordPermission: @Sendable () async -> Bool
    private let checkRecordPermissionStatus: @Sendable () -> CapturePermission
    private let muteStateStore: (any MuteStatePersisting)?
    private let backgroundStopCoordinator: BackgroundStopAssertionCoordinator?
    public let diagnostics: SenderDiagnosticsLog

    // All mutable state below is accessed strictly on `runnerExecutor` (`runnerQueue`).
    var machine: SenderMachine
    var links: [UUID: ActiveLinkEntry] = [:]
    var isShutDown: Bool = false
    private var runnerGeneration: UInt64 = 0
    private var snapshotGeneration: UInt64 = 0
    private var pendingPermissionEpoch: UInt64?
    private var activeCaptureEpoch: UInt64?
    private var permissionTask: Task<Void, Never>?
    private var recoveryReason: RecoveryReason?
    private var haltReason: HaltReason?
    private var storeErrorMessage: String?
    private var rttFreshnessTracker = RTTFreshnessTracker()
    private var onSnapshot: (@Sendable (SenderRunnerSnapshot) -> Void)?
    private var lastLoggedStatus: SenderConnectionStatus = .stopped
    private var lastLoggedCapture: String = CaptureStateWireName.name(for: .off)
    private var lastLoggedSending: Bool = false

    // Authoritative mute ownership, persistence, and interruption tracking
    // — accessed strictly on `runnerQueue`, never on the audio thread.
    private var requiresTwoTapUnmute: Bool
    private var lastPersistedMuteState: PersistedMuteState
    private var isExternalAudioInterrupted: Bool = false
    private var externalInterruptionEpoch: UInt64?
    private var latestCaptureInterruptionGen: UInt64 = 0
    private var captureInterruptionGeneration: UInt64 = 0
    /// Single authoritative mute counter shared by the runner (`muteOrder`) and wire protocol (`muteRev` / `machine.state.muteRevision`).
    /// Advances exactly once per accepted mute/unmute transition and never advances on rejection.
    private var muteOrder: UInt64 {
        machine.state.muteRevision
    }

    #if DEBUG
    struct DebugControlEchoState {
        var outboundSeqOffset: UInt64 = 0
        var lastMachineSeq: UInt64 = 0
        var wireToMachineSeq: [(wire: UInt64, machine: UInt64)] = []
        var pendingPings: [UInt64: CheckedContinuation<Double?, Never>] = [:]
    }

    struct DebugTrackedLinkOutbound {
        let linkID: UUID
        let readLive: @Sendable () -> DebugLiveLinkOutboundMetrics?
        var pcmDeliveredCallbacks: Int64 = 0
        var pcmDeliveredFrames: Int64 = 0
        var rtpPacketsSent: UInt64 = 0
        var disposed: Bool = false
        var teardownComplete: Bool = false
        var linkDeallocated: Bool = false

        mutating func refreshLive() {
            if let live = readLive() {
                pcmDeliveredCallbacks = max(pcmDeliveredCallbacks, live.pcmDeliveredCallbacks)
                pcmDeliveredFrames = max(pcmDeliveredFrames, live.pcmDeliveredFrames)
                rtpPacketsSent = max(rtpPacketsSent, live.rtpPacketsSent)
                linkDeallocated = false
            } else {
                linkDeallocated = true
            }
        }

        mutating func snapshot() -> DebugLinkOutboundAccounting {
            refreshLive()
            return DebugLinkOutboundAccounting(
                linkID: linkID,
                pcmDeliveredCallbacks: pcmDeliveredCallbacks,
                pcmDeliveredFrames: pcmDeliveredFrames,
                rtpPacketsSent: rtpPacketsSent,
                disposed: disposed,
                teardownComplete: teardownComplete,
                linkDeallocated: linkDeallocated
            )
        }
    }

    var debugSeveredLinks: Set<UUID> = []
    var debugDropInboundHealthLinks: Set<UUID> = []
    var debugDropInboundRevokedBye: Bool = false
    var debugPermissionRequesterOverride: (@Sendable () async -> Bool)?
    var debugControlEchoByLink: [UUID: DebugControlEchoState] = [:]
    var debugCurrentStageTiming: SenderStageTimingSnapshot?
    var debugRecentStageTimings: [SenderStageTimingSnapshot] = []
    var debugRevokeTiming = SenderRevokeTimingSnapshot()
    var debugLastTCPConnectedHostNsProvider: (@Sendable () -> UInt64?)?
    var debugOutboundAccountingByLink: [UUID: DebugTrackedLinkOutbound] = [:]
    var debugOutboundAccountingOrder: [UUID] = []
    var debugLastDeliveredMicPCMHostNsProvider: @Sendable () -> UInt64? = {
        CaptureFanOut.debugLastDeliveredMicHostNs
    }
    var debugResetLastDeliveredMicPCMHostNs: @Sendable () -> Void = {
        CaptureFanOut.resetDebugLastDeliveredMicHostNs()
    }
    var debugCaptureMuteHistory: [Bool] = []
    #endif

    public static func defaultRequestRecordPermission() async -> Bool {
        if MicrophoneCapture.isSimulatorToneEnabled {
            return true
        }
        return await AVAudioApplication.requestRecordPermission()
    }

    public static func defaultCheckRecordPermissionStatus() -> CapturePermission {
        if MicrophoneCapture.isSimulatorToneEnabled {
            return .granted
        }
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return .granted
        case .denied:
            return .denied
        case .undetermined:
            return .undetermined
        @unknown default:
            return .undetermined
        }
    }

    public init(
        localID: DeviceID,
        store: any PairingStore,
        capture: any SenderCaptureDriving,
        signaling: any SenderSignalingClientDriving,
        rtcFactory: any SenderRTCLinkCreating,
        clock: any MonotonicClock = ContinuousMonotonicClock(),
        alarmScheduler: (any AlarmScheduling)? = nil,
        newID: @escaping @Sendable () -> UUID = UUID.init,
        requestRecordPermission: @escaping @Sendable () async -> Bool = SenderEffectRunner.defaultRequestRecordPermission,
        checkRecordPermissionStatus: @escaping @Sendable () -> CapturePermission = SenderEffectRunner.defaultCheckRecordPermissionStatus,
        diagnostics: SenderDiagnosticsLog = SenderDiagnosticsLog(),
        initialMachine: SenderMachine = SenderMachine(),
        muteStateStore: (any MuteStatePersisting)? = nil,
        initialRequiresTwoTapUnmute: Bool = false,
        backgroundStopCoordinator: BackgroundStopAssertionCoordinator? = nil
    ) {
        self.localID = localID
        self.store = store
        self.capture = capture
        self.signaling = signaling
        self.rtcFactory = rtcFactory
        self.clock = clock
        self.alarmScheduler = alarmScheduler ?? DispatchAlarmScheduler(clock: clock, label: "do.claude.skymic.sender.alarms")
        self.newID = newID
        self.requestRecordPermission = requestRecordPermission
        self.checkRecordPermissionStatus = checkRecordPermissionStatus
        self.muteStateStore = muteStateStore
        self.backgroundStopCoordinator = backgroundStopCoordinator
        self.diagnostics = diagnostics
        self.machine = initialMachine
        self.requiresTwoTapUnmute = initialRequiresTwoTapUnmute
        self.lastPersistedMuteState = PersistedMuteState(
            muted: initialMachine.state.muted,
            requiresTwoTapUnmute: initialRequiresTwoTapUnmute
        )
        #if !DEBUG
        self.runnerQueue.setSpecific(key: runnerQueueKey, value: 1)
        #endif
        self.capture.muted = initialMachine.state.muted
    }

    #if DEBUG
    convenience init(
        localID: DeviceID,
        store: any PairingStore,
        capture: any SenderCaptureDriving,
        signaling: any SenderSignalingClientDriving,
        rtcFactory: any SenderRTCLinkCreating,
        clock: any MonotonicClock = ContinuousMonotonicClock(),
        alarmScheduler: (any AlarmScheduling)? = nil,
        newID: @escaping @Sendable () -> UUID = UUID.init,
        requestRecordPermission: @escaping @Sendable () async -> Bool = SenderEffectRunner.defaultRequestRecordPermission,
        checkRecordPermissionStatus: @escaping @Sendable () -> CapturePermission = SenderEffectRunner.defaultCheckRecordPermissionStatus,
        diagnostics: SenderDiagnosticsLog = SenderDiagnosticsLog(),
        initialMachine: SenderMachine = SenderMachine(),
        muteStateStore: (any MuteStatePersisting)? = nil,
        initialRequiresTwoTapUnmute: Bool = false,
        backgroundStopCoordinator: BackgroundStopAssertionCoordinator? = nil,
        runnerExecutor: (any RunnerSerialExecuting)?
    ) {
        self.init(
            localID: localID,
            store: store,
            capture: capture,
            signaling: signaling,
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: alarmScheduler,
            newID: newID,
            requestRecordPermission: requestRecordPermission,
            checkRecordPermissionStatus: checkRecordPermissionStatus,
            diagnostics: diagnostics,
            initialMachine: initialMachine,
            muteStateStore: muteStateStore,
            initialRequiresTwoTapUnmute: initialRequiresTwoTapUnmute,
            backgroundStopCoordinator: backgroundStopCoordinator
        )
        if let runnerExecutor {
            self.runnerExecutor = runnerExecutor
        }
    }
    #endif

    deinit {
        alarmScheduler.cancelAll()
    }

    private func enqueueOnRunner(_ work: @escaping @Sendable () -> Void) {
        #if DEBUG
        runnerExecutor.async(work)
        #else
        runnerQueue.async(execute: work)
        #endif
    }

    public func setObserver(_ observer: (@Sendable (SenderRunnerSnapshot) -> Void)?) {
        enqueueOnRunner {
            guard !self.isShutDown else { return }
            self.onSnapshot = observer
            self.publishSnapshotLocked(nowMs: self.clock.nowMs())
        }
    }

    /// Asynchronously requests a fresh generation-numbered snapshot (never blocks caller / MainActor).
    public func requestTelemetryRefreshAsync() {
        enqueueOnRunner {
            guard !self.isShutDown else { return }
            self.publishSnapshotLocked(nowMs: self.clock.nowMs())
        }
    }

    /// Asynchronously captures a diagnostics snapshot off the MainActor.
    public func diagnosticsSnapshotAsync(_ completion: @escaping @Sendable (SenderDiagnosticsSnapshot) -> Void) {
        enqueueOnRunner {
            let nowMs = self.clock.nowMs()
            let stats = self.activeLinkStatsLocked()
            let snap = self.diagnostics.snapshot(
                monotonicMs: nowMs,
                simulatorToneEnabled: self.capture.isSimulatorToneEnabled,
                machine: self.machine,
                txAudioPackets: stats.txPackets,
                roundTripMs: stats.quality.roundTripMs,
                roundTripStale: stats.quality.roundTripStale,
                packetLossPercent: stats.quality.packetLossPercent,
                inputLevelDBFS: self.capture.levelDBFS,
                runningCaptureUnits: self.capture.runningCaptureUnitCount,
                maxRunningCaptureUnits: self.capture.maxRunningCaptureUnitCount
            )
            completion(snap)
        }
    }

    public func currentSnapshot() -> SenderRunnerSnapshot {
        performOnRunnerSync {
            self.buildSnapshotLocked(nowMs: self.clock.nowMs())
        }
    }

    public func diagnosticsSnapshot() -> SenderDiagnosticsSnapshot {
        performOnRunnerSync {
            let nowMs = self.clock.nowMs()
            let stats = self.activeLinkStatsLocked()
            return self.diagnostics.snapshot(
                monotonicMs: nowMs,
                simulatorToneEnabled: self.capture.isSimulatorToneEnabled,
                machine: self.machine,
                txAudioPackets: stats.txPackets,
                roundTripMs: stats.quality.roundTripMs,
                roundTripStale: stats.quality.roundTripStale,
                packetLossPercent: stats.quality.packetLossPercent,
                inputLevelDBFS: self.capture.levelDBFS,
                runningCaptureUnits: self.capture.runningCaptureUnitCount,
                maxRunningCaptureUnits: self.capture.maxRunningCaptureUnitCount
            )
        }
    }

    public func dismissStoreError() {
        enqueueOnRunner {
            guard !self.isShutDown else { return }
            self.storeErrorMessage = nil
            self.publishSnapshotLocked(nowMs: self.clock.nowMs())
        }
    }

    public func clearHaltReason() {
        enqueueOnRunner {
            guard !self.isShutDown else { return }
            self.haltReason = nil
            self.publishSnapshotLocked(nowMs: self.clock.nowMs())
        }
    }

    /// Feeds one event asynchronously into the serialized runner loop.
    public func send(_ event: Event) {
        enqueueOnRunner {
            guard !self.isShutDown else { return }
            self.processEventOnQueue(event)
        }
    }

    /// Synchronously feeds one event (used in deterministic fake-backed unit tests).
    public func sendSync(_ event: Event) {
        performOnRunnerSync {
            guard !self.isShutDown else { return }
            self.processEventOnQueue(event)
        }
    }

    /// Serializes an explicit mute request (`true` = mute) unconditionally on `runnerQueue`
    /// in exact FIFO order without dropping unchanged values. Never toggles against stale state.
    /// UI surfaces MUST route unmute (`false`) through `setMuteIfCurrentSession` (or
    /// `setUnmuteWhileStopped` for the main app button while stopped) so every unmute is epoch-checked.
    public func setMute(
        _ muted: Bool,
        origin: SenderMuteOrigin = .appButton,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        enqueueOnRunner {
            guard !self.isShutDown else {
                completion?(false)
                return
            }
            let nowMs = self.clock.nowMs()
            self.drainAndExecuteDueAlarmsLocked(nowMs: nowMs)
            self.applyMuteTransitionLocked(muted: muted, nowMs: nowMs)
            completion?(true)
        }
    }

    /// Processes a session-scoped mute/unmute request (e.g. from Floating Control, App button while
    /// running, or Live Activity / Dynamic Island) directly on `runnerQueue` after checking the
    /// expected capture epoch, `activeCaptureEpoch`, `wanted`, `captureStarted`, capture state,
    /// and optional `expectedMuteOrder` (for unmute).
    public func setMuteIfCurrentSession(
        expectedEpoch: UInt64,
        muted: Bool,
        expectedMuteOrder: UInt64? = nil,
        requireActiveAudioPath: Bool = false,
        origin: SenderMuteOrigin = .sessionSurface,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        enqueueOnRunner {
            let accepted = self.applySessionScopedMuteLocked(
                expectedEpoch: expectedEpoch,
                muted: muted,
                expectedMuteOrder: expectedMuteOrder,
                requireActiveAudioPath: requireActiveAudioPath,
                origin: origin
            )
            completion?(accepted)
        }
    }

    #if DEBUG
    /// Synchronous variant of `setMuteIfCurrentSession` for deterministic unit tests.
    @discardableResult
    public func setMuteIfCurrentSessionSync(
        expectedEpoch: UInt64,
        muted: Bool,
        expectedMuteOrder: UInt64? = nil,
        requireActiveAudioPath: Bool = false,
        origin: SenderMuteOrigin = .sessionSurface
    ) -> Bool {
        performOnRunnerSync {
            self.applySessionScopedMuteLocked(
                expectedEpoch: expectedEpoch,
                muted: muted,
                expectedMuteOrder: expectedMuteOrder,
                requireActiveAudioPath: requireActiveAudioPath,
                origin: origin
            )
        }
    }
    #endif

    /// Deliberate unmute from the normal app button while the user sees Stopped state:
    /// checks that `expectedEpoch` (and optional `expectedMuteOrder`) is still current and the
    /// session is still stopped (`!wanted`), then clears saved mute for the next Start.
    public func setUnmuteWhileStopped(
        expectedEpoch: UInt64,
        expectedMuteOrder: UInt64? = nil,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        enqueueOnRunner {
            let accepted = self.applyAppButtonUnmuteWhileStoppedLocked(
                expectedEpoch: expectedEpoch,
                expectedMuteOrder: expectedMuteOrder
            )
            completion?(accepted)
        }
    }

    /// Records an interruption onset emitted directly by the capture owner (including
    /// `.microphoneCoveredOrMuted` / `.builtInMicMuted` and `.needsUserStart`) on `runnerQueue`
    /// independently of whether Floating Control is enabled, saving immediately.
    public func recordCaptureInterruptionOnset(epoch: UInt64, captureGen: UInt64 = 0) {
        enqueueOnRunner {
            guard !self.isShutDown else { return }
            let nowMs = self.clock.nowMs()
            self.drainAndExecuteDueAlarmsLocked(nowMs: nowMs)
            guard self.machine.state.epoch == epoch,
                  self.activeCaptureEpoch == epoch,
                  self.machine.state.wanted,
                  self.machine.state.captureStarted
            else { return }
            if captureGen > self.latestCaptureInterruptionGen {
                self.latestCaptureInterruptionGen = captureGen
            }
            self.recordInterruptionOnsetLocked(nowMs: nowMs)
            self.publishSnapshotLocked(nowMs: nowMs)
        }
    }

    /// Clears a latched external interruption when capture authoritatively recovers to `.running`
    /// with a matching generation (or on a new capture epoch) without receiving an `.ended`
    /// notification. Preserves `requiresTwoTapUnmute`.
    public func recordCaptureRecovered(epoch: UInt64, captureGen: UInt64) {
        enqueueOnRunner {
            guard !self.isShutDown else { return }
            let nowMs = self.clock.nowMs()
            self.drainAndExecuteDueAlarmsLocked(nowMs: nowMs)
            guard self.machine.state.epoch == epoch,
                  self.activeCaptureEpoch == epoch,
                  self.machine.state.wanted,
                  self.machine.state.captureStarted,
                  self.isExternalAudioInterrupted
            else { return }
            let isNewStart = (self.externalInterruptionEpoch != epoch)
            let isMatchingRecovery = (self.externalInterruptionEpoch == epoch)
                && captureGen > 0
                && captureGen == self.latestCaptureInterruptionGen
            guard isNewStart || isMatchingRecovery else { return }
            self.clearExternalAudioInterruptionLatchLocked()
            self.publishSnapshotLocked(nowMs: nowMs)
        }
    }

    /// Records an audio session interruption onset on `runnerQueue` whether Floating Control is
    /// enabled or disabled, persisting the two-tap requirement immediately.
    public func recordAudioInterruptionBegan() {
        enqueueOnRunner {
            guard !self.isShutDown else { return }
            let nowMs = self.clock.nowMs()
            self.drainAndExecuteDueAlarmsLocked(nowMs: nowMs)
            self.isExternalAudioInterrupted = true
            self.externalInterruptionEpoch = self.activeCaptureEpoch
            self.recordInterruptionOnsetLocked(nowMs: nowMs)
            self.publishSnapshotLocked(nowMs: nowMs)
        }
    }

    /// Records audio session interruption end on `runnerQueue`, keeping the two-tap requirement
    /// persisted until an accepted deliberate unmute.
    public func recordAudioInterruptionEnded() {
        enqueueOnRunner {
            guard !self.isShutDown else { return }
            let nowMs = self.clock.nowMs()
            self.drainAndExecuteDueAlarmsLocked(nowMs: nowMs)
            self.clearExternalAudioInterruptionLatchLocked()
            self.requiresTwoTapUnmute = true
            self.persistMuteStateIfNeededLocked()
            self.publishSnapshotLocked(nowMs: nowMs)
        }
    }

    /// Records media services reset on `runnerQueue`, persisting the two-tap requirement
    /// whether Floating Control is enabled or disabled.
    public func recordMediaServicesReset() {
        enqueueOnRunner {
            guard !self.isShutDown else { return }
            let nowMs = self.clock.nowMs()
            self.drainAndExecuteDueAlarmsLocked(nowMs: nowMs)
            self.recordInterruptionOnsetLocked(nowMs: nowMs, isMediaReset: true)
            self.publishSnapshotLocked(nowMs: nowMs)
        }
    }

    /// Records an external two-tap requirement (such as PiP window suspension) on `runnerQueue`,
    /// saving `(muted, requiresTwoTapUnmute: true)` together immediately.
    public func recordRequiresTwoTapUnmute() {
        enqueueOnRunner {
            guard !self.isShutDown else { return }
            let nowMs = self.clock.nowMs()
            self.drainAndExecuteDueAlarmsLocked(nowMs: nowMs)
            self.requiresTwoTapUnmute = true
            self.persistMuteStateIfNeededLocked()
            self.publishSnapshotLocked(nowMs: nowMs)
        }
    }

    /// One definitive, idempotent shutdown: drains all queued events on `runnerQueue` first,
    /// steps `Event.shutdown`, persists final authoritative `(muted, requiresTwoTapUnmute)`
    /// directly from `runnerQueue`, and disposes all residual resources.
    public func shutdown() {
        performOnRunnerSync {
            guard !self.isShutDown else { return }
            self.processEventOnQueue(.shutdown)
            self.persistMuteStateIfNeededLocked(force: true)
            self.isShutDown = true
            self.runnerGeneration &+= 1
            self.pendingPermissionEpoch = nil
            self.permissionTask?.cancel()
            self.permissionTask = nil
            self.alarmScheduler.cancelAll()
            if let remainingEpoch = self.activeCaptureEpoch {
                self.activeCaptureEpoch = nil
                self.capture.onState = nil
                self.capture.onInterruptionOnset = nil
                self.capture.onCaptureRecovered = nil
                self.backgroundStopCoordinator?.acquireBeforeCaptureStop(epoch: remainingEpoch)
                self.capture.stop()
            }
            let allIDs = Array(self.links.keys)
            for id in allIDs {
                self.disposeLinkLocked(id: id, reason: .cancelled)
            }
            self.onSnapshot = nil
        }
    }

    // MARK: - Authoritative Mute Ownership, Persistence & Interruption Helpers (`runnerQueue` Only)

    static func isInterruptedCaptureState(_ state: CaptureState) -> Bool {
        switch state {
        case .interrupted, .microphoneCoveredOrMuted:
            return true
        default:
            return false
        }
    }

    private func isAudioPathActiveToMacLocked(nowMs: UInt64) -> Bool {
        guard machine.state.wanted,
              machine.state.captureStarted,
              machine.state.capture == .running,
              let active = machine.state.active,
              active.healthy,
              active.committed,
              active.ice,
              active.dtls,
              let boundary = active.boundary,
              active.selected == boundary,
              active.chosen,
              active.output,
              let lastAudio = active.lastAudio,
              nowMs >= lastAudio,
              (nowMs - lastAudio) <= Timing.senderSendingIndicatorMaxAudioAgeMs
        else {
            return false
        }
        return true
    }

    private func persistMuteStateIfNeededLocked(force: Bool = false) {
        guard let muteStateStore else { return }
        let next = PersistedMuteState(
            muted: machine.state.muted,
            requiresTwoTapUnmute: requiresTwoTapUnmute
        )
        guard force || next != lastPersistedMuteState else { return }
        lastPersistedMuteState = next
        muteStateStore.save(muted: next.muted, requiresTwoTapUnmute: next.requiresTwoTapUnmute)
    }

    private func clearExternalAudioInterruptionLatchLocked() {
        isExternalAudioInterrupted = false
        externalInterruptionEpoch = nil
    }

    private func recordInterruptionOnsetLocked(nowMs: UInt64, isMediaReset: Bool = false) {
        requiresTwoTapUnmute = true
        captureInterruptionGeneration &+= 1
        if isMediaReset {
            clearExternalAudioInterruptionLatchLocked()
        }
        persistMuteStateIfNeededLocked()
    }

    private func applyMuteTransitionLocked(
        muted: Bool,
        nowMs: UInt64,
        publishSnapshot: Bool = true
    ) {
        let prevActiveID = machine.state.active?.id
        let prevStagedID = machine.state.staged?.id
        let wasMuted = machine.state.muted

        // Step SenderMachine once (advances the single `muteRevision`/`muteOrder` counter exactly once).
        let effects = machine.step(.mute(muted), nowMs: nowMs, newID: newID)

        // Apply capture mute FIRST, then update two-tap and persist BEFORE sending
        // any wire `.state(...)` confirmation or publishing UI confirmation!
        for effect in effects {
            if case .mute = effect {
                executeEffectLocked(effect, nowMs: nowMs)
            }
        }
        if muted, activeCaptureEpoch == machine.state.epoch, !capture.muted {
            capture.muted = true
            #if DEBUG
            debugRecordCaptureMuteLocked(true)
            #endif
        }

        let nowMuted = machine.state.muted
        if !muted,
           wasMuted,
           !nowMuted,
           !isExternalAudioInterrupted,
           !Self.isInterruptedCaptureState(machine.state.capture)
        {
            requiresTwoTapUnmute = false
        }

        // Persist authoritative (muted, requiresTwoTapUnmute) on runnerQueue BEFORE confirmation goes out.
        persistMuteStateIfNeededLocked()

        // Now send wire confirmation `.state(...)` (and any other non-mute effects).
        for effect in effects {
            if case .mute = effect {
                continue
            }
            executeEffectLocked(effect, nowMs: nowMs)
        }

        logStateChangesLocked(
            prevActiveID: prevActiveID,
            prevStagedID: prevStagedID,
            nowMs: nowMs
        )
        if publishSnapshot {
            publishSnapshotLocked(nowMs: nowMs)
        }
    }

    private func applySessionScopedMuteLocked(
        expectedEpoch: UInt64,
        muted: Bool,
        expectedMuteOrder: UInt64?,
        requireActiveAudioPath: Bool,
        origin: SenderMuteOrigin,
        drainAlarms: Bool = true,
        publishSnapshot: Bool = true
    ) -> Bool {
        guard !isShutDown else { return false }
        let nowMs = clock.nowMs()
        if drainAlarms {
            drainAndExecuteDueAlarmsLocked(nowMs: nowMs)
        }

        guard machine.state.epoch == expectedEpoch,
              activeCaptureEpoch == expectedEpoch,
              machine.state.wanted,
              machine.state.captureStarted
        else {
            return false
        }

        if case let .remoteMac(expectedLinkID) = origin {
            guard let active = machine.state.active,
                  active.id == expectedLinkID,
                  active.revision == machine.state.revision
            else {
                return false
            }
        }

        if muted {
            switch machine.state.capture {
            case .permissionDenied, .needsUserStart, .hardwareFailure:
                return false
            case .off, .starting, .recovering, .running, .interrupted,
                 .noInputAvailable, .microphoneCoveredOrMuted, .needsForeground:
                break
            }
            applyMuteTransitionLocked(muted: true, nowMs: nowMs, publishSnapshot: publishSnapshot)
            return true
        } else {
            guard iPadSenderModel.canUnmuteWhileRunning(
                wanted: machine.state.wanted,
                captureStarted: machine.state.captureStarted && activeCaptureEpoch == expectedEpoch,
                capture: machine.state.capture,
                isAudioInterrupted: isExternalAudioInterrupted,
                muted: machine.state.muted,
                confirmedCaptureMuted: capture.muted
            ) else {
                return false
            }

            if let expectedMuteOrder, muteOrder != expectedMuteOrder {
                return false
            }

            if requireActiveAudioPath {
                guard isAudioPathActiveToMacLocked(nowMs: nowMs) else {
                    return false
                }
            }

            // Delayed-snapshot defense: PiP Play must satisfy authoritative
            // `requiresTwoTapUnmute` and `captureInterruptionGeneration` directly on runnerQueue.
            if case let .floatingWindowPlay(twoTapConfirmed, knownGen) = origin {
                guard knownGen == captureInterruptionGeneration else {
                    return false
                }
                if requiresTwoTapUnmute && !twoTapConfirmed {
                    return false
                }
            }

            applyMuteTransitionLocked(muted: false, nowMs: nowMs, publishSnapshot: publishSnapshot)
            return true
        }
    }

    /// Synchronously processes a validated remote mute/unmute request from the paired Mac directly on
    /// `runnerQueue` through the single authoritative mute owner.
    private func handleRemoteMuteRequestLocked(
        epoch: UInt64,
        linkID: UUID,
        muted: Bool,
        observedMuteRev: UInt64,
        nowMs: UInt64
    ) {
        guard !isShutDown else { return }
        guard machine.state.epoch == epoch,
              activeCaptureEpoch == epoch,
              machine.state.wanted,
              machine.state.captureStarted,
              let active = machine.state.active,
              active.id == linkID,
              active.revision == machine.state.revision
        else {
            return
        }

        if muted {
            // Remote Mac MUTE always acts regardless of observed order, including when already muted
            // or during a capture pause, advancing the single counter once and persisting before confirming.
            applyMuteTransitionLocked(muted: true, nowMs: nowMs, publishSnapshot: false)
            return
        }

        // Remote Mac UNMUTE requires current link + credential + epoch + exact observed mute order +
        // running, non-interrupted, currently muted capture + active audio path (never substitutes current order).
        let accepted = applySessionScopedMuteLocked(
            expectedEpoch: epoch,
            muted: false,
            expectedMuteOrder: observedMuteRev,
            requireActiveAudioPath: true,
            origin: .remoteMac(linkID: linkID),
            drainAlarms: false,
            publishSnapshot: false
        )
        if !accepted {
            // On rejection, return the current authoritative state on `linkID` without advancing the counter.
            stepAndExecuteLocked(.publishStateSnapshot(epoch: epoch, linkID: linkID), nowMs: nowMs)
        }
    }

    private func applyAppButtonUnmuteWhileStoppedLocked(
        expectedEpoch: UInt64,
        expectedMuteOrder: UInt64?
    ) -> Bool {
        guard !isShutDown else { return false }
        let nowMs = clock.nowMs()
        drainAndExecuteDueAlarmsLocked(nowMs: nowMs)

        guard machine.state.epoch == expectedEpoch,
              !machine.state.wanted,
              iPadSenderModel.canUnmuteInApp(
                  wanted: machine.state.wanted,
                  captureStarted: machine.state.captureStarted,
                  capture: machine.state.capture,
                  isAudioInterrupted: isExternalAudioInterrupted,
                  muted: machine.state.muted,
                  confirmedCaptureMuted: capture.muted
              )
        else {
            return false
        }

        if let expectedMuteOrder, muteOrder != expectedMuteOrder {
            return false
        }

        applyMuteTransitionLocked(muted: false, nowMs: nowMs)
        return true
    }

    // MARK: - Core Serialized Step Loop

    func performOnRunnerSync<T>(_ work: () -> T) -> T {
        #if DEBUG
        return runnerExecutor.sync(work)
        #else
        if DispatchQueue.getSpecific(key: runnerQueueKey) != nil {
            return work()
        }
        return runnerQueue.sync(execute: work)
        #endif
    }

    private func wakeForDueAlarms() {
        enqueueOnRunner {
            guard !self.isShutDown else { return }
            let nowMs = self.clock.nowMs()
            self.drainAndExecuteDueAlarmsLocked(nowMs: nowMs)
            self.persistMuteStateIfNeededLocked()
            self.publishSnapshotLocked(nowMs: nowMs)
        }
    }

    /// Atomically drains the complete due alarm set in `(dueMs, token, epoch)` order and executes
    /// each still-current alarm once.
    private func drainAndExecuteDueAlarmsLocked(nowMs: UInt64) {
        let dueAlarms = alarmScheduler.drainDueAlarms(nowMs: nowMs)
        for due in dueAlarms {
            guard due.epoch == machine.state.epoch,
                  machine.state.alarms.contains(due.alarm)
            else {
                continue
            }
            stepAndExecuteLocked(.fired(epoch: due.epoch, due.alarm), nowMs: nowMs)
        }
    }

    private func processEventOnQueue(_ event: Event) {
        let nowMs = clock.nowMs()
        drainAndExecuteDueAlarmsLocked(nowMs: nowMs)

        if case let .mute(newMuted) = event {
            applyMuteTransitionLocked(muted: newMuted, nowMs: nowMs)
            return
        }

        if case let .fired(ep, al) = event {
            if ep == machine.state.epoch && machine.state.alarms.contains(al) {
                stepAndExecuteLocked(event, nowMs: nowMs)
            }
        } else {
            stepAndExecuteLocked(event, nowMs: nowMs)
        }
        persistMuteStateIfNeededLocked()
        publishSnapshotLocked(nowMs: nowMs)
    }

    private func stepAndExecuteLocked(_ event: Event, nowMs: UInt64) {
        let prevWanted = machine.state.wanted
        let prevEpoch = machine.state.epoch
        let prevCaptureStarted = machine.state.captureStarted
        let prevActiveID = machine.state.active?.id
        let prevStagedID = machine.state.staged?.id

        // Record onset of every capture interruption (including `.microphoneCoveredOrMuted`
        // and `.needsUserStart`) on `runnerQueue` whether Floating Control is enabled or disabled,
        // and persist together with mute before any confirmation snapshot goes out.
        if case let .capture(ep, capEvent) = event,
           ep == prevEpoch,
           activeCaptureEpoch == ep,
           prevWanted,
           prevCaptureStarted
        {
            switch capEvent {
            case .interrupted, .microphoneCoveredOrMuted:
                recordInterruptionOnsetLocked(nowMs: nowMs, isMediaReset: false)
            case .needsUserStart:
                recordInterruptionOnsetLocked(nowMs: nowMs, isMediaReset: true)
            default:
                break
            }
        }

        observeIncomingEventForUIContextLocked(event, nowMs: nowMs)

        let effects = machine.step(event, nowMs: nowMs, newID: newID)

        // Execute every effect in exact order returned by SenderMachine.
        for effect in effects {
            executeEffectLocked(effect, nowMs: nowMs)
        }

        // Clear a latched external interruption on a new successful capture start (different epoch)
        // without waiting for an `.ended` notification. Same-session recovery clears the latch
        // exclusively via the generation-bearing `recordCaptureRecovered(epoch:captureGen:)`.
        // Two-tap requirement stays.
        if case let .capture(ep, .running) = event,
           ep == machine.state.epoch,
           activeCaptureEpoch == ep,
           machine.state.wanted,
           machine.state.captureStarted,
           machine.state.capture == .running,
           isExternalAudioInterrupted,
           externalInterruptionEpoch != ep
        {
            clearExternalAudioInterruptionLatchLocked()
        }

        // Derive UI halt/recovery state strictly from structured `SenderMachine.terminalReason`
        // without comparing message text.
        if !prevWanted && machine.state.wanted {
            haltReason = nil
            recoveryReason = nil
        }
        if machine.isConnected {
            recoveryReason = nil
        }
        #if DEBUG
        if machine.isSending(at: nowMs),
           var t = debugCurrentStageTiming,
           t.epoch == machine.state.epoch,
           t.firstSelectedHealthAcceptedHostNs == nil
        {
            t.firstSelectedHealthAcceptedHostNs = DebugHostClock.nowNs()
            debugCurrentStageTiming = t
        }
        #endif
        if prevWanted && !machine.state.wanted {
            recoveryReason = nil
            haltReason = Self.mapTerminalReason(machine.terminalReason)
        } else if !prevWanted && !machine.state.wanted,
                  case let .start(_, revision) = event
        {
            if !machine.state.foreground {
                haltReason = .foregroundRequired
            } else if machine.state.revision != revision {
                haltReason = .pairingRequired
            }
        }

        logStateChangesLocked(
            prevActiveID: prevActiveID,
            prevStagedID: prevStagedID,
            nowMs: nowMs
        )
    }

    private static func mapTerminalReason(_ reason: SenderTerminalReason?) -> HaltReason? {
        guard let reason else { return nil }
        switch reason {
        case .userStopped:
            return nil
        case .revokedByMac:
            return .pairingRevoked
        case .repeatedlyRefused:
            return .notRecognisedRepeated
        case .permissionDenied:
            return .permissionDenied
        case .credentialRemoved:
            return .pairingRemoved
        case .credentialChanged:
            return .pairingChanged(newMacName: nil)
        case .needsUserStart:
            return .audioServicesReset
        case .failure(.hardwareFailure(let failure)):
            return .hardwareFailure(failure)
        case .failure(.captureStoppedUnexpectedly):
            return .unexpectedMicrophoneStop
        case .failure(.captureStartFailed(let failure)):
            return .microphoneStartFailed(failure)
        case .failure(.localBoundaryViolation):
            return .localBoundaryViolation
        }
    }

    private func observeIncomingEventForUIContextLocked(_ event: Event, nowMs: UInt64) {
        switch event {
        case .stop:
            haltReason = nil
            recoveryReason = nil
        case .start:
            haltReason = nil
            storeErrorMessage = nil
            #if DEBUG
            if let prev = debugCurrentStageTiming {
                debugRecentStageTimings.append(prev)
                if debugRecentStageTimings.count > 40 {
                    debugRecentStageTimings.removeFirst(debugRecentStageTimings.count - 40)
                }
            }
            var timing = SenderStageTimingSnapshot()
            timing.epoch = machine.state.epoch &+ 1
            timing.startAcceptedHostNs = DebugHostClock.nowNs()
            debugCurrentStageTiming = timing
            #endif
        case .pathChanged:
            diagnostics.record(monotonicMs: nowMs, category: "connect", detail: "path_changed")
        case let .storeFailed(msg):
            storeErrorMessage = msg
            diagnostics.record(monotonicMs: nowMs, category: "store", detail: "store_failed")
        case let .credential(active):
            if machine.state.wanted && active != machine.state.revision {
                #if DEBUG
                debugRevokeTiming.lastCredentialRevokedHostNs = DebugHostClock.nowNs()
                #endif
            }
            diagnostics.record(monotonicMs: nowMs, category: "credential", detail: "present=\(active != nil)")
        case let .startFailed(_, failure):
            diagnostics.record(monotonicMs: nowMs, category: "capture", detail: "start_failed \(failure.diagnosticSummary)")
        case let .capture(ep, capEvent):
            #if DEBUG
            if capEvent == .running, var t = debugCurrentStageTiming, t.epoch == ep, t.captureRunningHostNs == nil {
                t.captureRunningHostNs = DebugHostClock.nowNs()
                debugCurrentStageTiming = t
            }
            #endif
            if case let .hardwareFailure(failure) = capEvent {
                diagnostics.record(monotonicMs: nowMs, category: "capture", detail: "hardware_failure \(failure.diagnosticSummary)")
            }
        case let .fired(ep, alarm):
            if ep == machine.state.epoch && machine.state.wanted {
                if alarm.link == machine.state.active?.id {
                    if alarm.kind == .audio {
                        recoveryReason = .audioStalled
                    } else if alarm.kind == .report {
                        recoveryReason = .reportsStalled
                    }
                } else if alarm.kind == .verify && alarm.link == machine.state.staged?.id {
                    recoveryReason = .udpMayBeRestricted
                }
            }
        case let .link(ep, id, linkEvent):
            guard ep == machine.state.epoch else { return }
            switch linkEvent {
            case .opened(.failure(let failure)),
                 .created(.failure(let failure)),
                 .prepared(.failure(let failure)),
                 .negotiated(.failure(let failure)),
                 .applied(.failure(let failure)),
                 .closed(let failure):
                switch failure {
                case .busy, .plainBusy:
                    recoveryReason = .macBusy
                case .plainVersion:
                    recoveryReason = .versionMismatch
                case .noCandidate:
                    recoveryReason = .noTailscalePath
                case .internalError:
                    recoveryReason = .macInternalError
                case .notRecognised:
                    recoveryReason = .notRecognisedRetrying
                case .boundaryViolation:
                    recoveryReason = .remoteBoundaryMismatch
                default:
                    if id == machine.state.active?.id {
                        recoveryReason = .connectionDropped
                    }
                }
            case .control(.bye(_, let reason)):
                if reason != "revoked" && id == machine.state.active?.id {
                    recoveryReason = .connectionDropped
                }
            case .transport(_, _, let selected):
                if let boundary = (machine.state.active?.id == id ? machine.state.active?.boundary : machine.state.staged?.boundary),
                   let selected,
                   selected != boundary
                {
                    if selected.localAddress == boundary.localAddress
                        && selected.localInterfaceIndex == boundary.localInterfaceIndex
                    {
                        recoveryReason = .remoteBoundaryMismatch
                    }
                }
            default:
                break
            }
        default:
            break
        }
    }

    private func executeEffectLocked(_ effect: Effect, nowMs: UInt64) {
        switch effect {
        case let .requestPermission(epoch):
            executeRequestPermissionLocked(epoch: epoch, nowMs: nowMs)

        case let .checkPermissionStatus(epoch):
            executeCheckPermissionStatusLocked(epoch: epoch, nowMs: nowMs)

        case let .start(epoch, settings, muted):
            executeStartCaptureLocked(epoch: epoch, settings: settings, muted: muted, nowMs: nowMs)

        case let .stop(epoch):
            executeStopCaptureLocked(epoch: epoch, nowMs: nowMs)

        case let .retryCapture(epoch):
            guard activeCaptureEpoch == epoch else { return }
            capture.retryNow()

        case let .mute(epoch, muted):
            guard activeCaptureEpoch == epoch else { return }
            capture.muted = muted
            #if DEBUG
            debugRecordCaptureMuteLocked(muted)
            #endif

        case let .remoteMuteRequest(epoch, linkID, muted, observedMuteRev):
            handleRemoteMuteRequestLocked(
                epoch: epoch,
                linkID: linkID,
                muted: muted,
                observedMuteRev: observedMuteRev,
                nowMs: nowMs
            )

        case let .applySettings(epoch, settings):
            guard activeCaptureEpoch == epoch else { return }
            capture.apply(settings)

        case let .arm(epoch, alarm):
            alarmScheduler.arm(epoch: epoch, alarm: alarm) { [weak self] in
                self?.wakeForDueAlarms()
            }

        case let .cancel(epoch, alarm):
            alarmScheduler.cancel(epoch: epoch, alarm: alarm)

        case let .link(epoch, id, linkEffect):
            executeLinkEffectLocked(epoch: epoch, id: id, effect: linkEffect, nowMs: nowMs)

        case .notify:
            // Never record arbitrary unfiltered message text into diagnostics;
            // log only structured sanitized terminal-reason tokens.
            let token = machine.terminalReason?.diagnosticSummary ?? "status_notice"
            diagnostics.record(monotonicMs: nowMs, category: "notify", detail: token)

        // Receiver-only effects never occur on SenderMachine.
        case .reply, .route, .listen, .cancelPairing, .output:
            break
        }
    }

    // MARK: - Explicit Permission & Capture Effects

    private func executeRequestPermissionLocked(epoch: UInt64, nowMs: UInt64) {
        permissionTask?.cancel()
        permissionTask = nil
        pendingPermissionEpoch = epoch
        diagnostics.record(monotonicMs: nowMs, category: "permission", detail: "request epoch=\(epoch)")

        let startGen = runnerGeneration
        #if DEBUG
        if let debugOverride = debugPermissionRequesterOverride {
            permissionTask = Task { [weak self] in
                let granted = await debugOverride()
                guard let self, !Task.isCancelled else { return }
                self.enqueueOnRunner {
                    guard !self.isShutDown, self.runnerGeneration == startGen, self.pendingPermissionEpoch == epoch else { return }
                    self.pendingPermissionEpoch = nil
                    self.permissionTask = nil
                    self.processEventOnQueue(.permission(epoch, granted: granted))
                }
            }
            return
        }
        #endif

        if capture.isSimulatorToneEnabled {
            enqueueOnRunner { [weak self] in
                guard let self, !self.isShutDown, self.runnerGeneration == startGen, self.pendingPermissionEpoch == epoch else { return }
                self.pendingPermissionEpoch = nil
                self.processEventOnQueue(.permission(epoch, granted: true))
            }
            return
        }

        let requester = self.requestRecordPermission
        permissionTask = Task { [weak self] in
            let granted = await requester()
            guard let self, !Task.isCancelled else { return }
            self.enqueueOnRunner {
                guard !self.isShutDown, self.runnerGeneration == startGen, self.pendingPermissionEpoch == epoch else { return }
                self.pendingPermissionEpoch = nil
                self.permissionTask = nil
                self.processEventOnQueue(.permission(epoch, granted: granted))
            }
        }
    }

    private func executeCheckPermissionStatusLocked(epoch: UInt64, nowMs: UInt64) {
        pendingPermissionEpoch = epoch
        diagnostics.record(monotonicMs: nowMs, category: "permission", detail: "check epoch=\(epoch)")
        let startGen = runnerGeneration

        if capture.isSimulatorToneEnabled {
            #if DEBUG
            if debugPermissionRequesterOverride != nil {
                return
            }
            #endif
            enqueueOnRunner { [weak self] in
                guard let self, !self.isShutDown, self.runnerGeneration == startGen, self.pendingPermissionEpoch == epoch else { return }
                self.pendingPermissionEpoch = nil
                self.processEventOnQueue(.permission(epoch, granted: true))
            }
            return
        }

        let currentStatus = checkRecordPermissionStatus()
        switch currentStatus {
        case .granted:
            enqueueOnRunner { [weak self] in
                guard let self, !self.isShutDown, self.runnerGeneration == startGen, self.pendingPermissionEpoch == epoch else { return }
                self.pendingPermissionEpoch = nil
                self.permissionTask?.cancel()
                self.permissionTask = nil
                self.processEventOnQueue(.permission(epoch, granted: true))
            }
        case .denied:
            enqueueOnRunner { [weak self] in
                guard let self, !self.isShutDown, self.runnerGeneration == startGen, self.pendingPermissionEpoch == epoch else { return }
                self.pendingPermissionEpoch = nil
                self.permissionTask?.cancel()
                self.permissionTask = nil
                self.processEventOnQueue(.permission(epoch, granted: false))
            }
        case .undetermined, .pending:
            break
        }
    }

    private func executeStartCaptureLocked(
        epoch: UInt64,
        settings: CaptureSettings,
        muted: Bool,
        nowMs: UInt64
    ) {
        permissionTask?.cancel()
        permissionTask = nil
        pendingPermissionEpoch = nil
        activeCaptureEpoch = epoch
        latestCaptureInterruptionGen = 0
        diagnostics.record(monotonicMs: nowMs, category: "capture", detail: "start epoch=\(epoch) simTone=\(capture.isSimulatorToneEnabled)")

        capture.muted = muted
        #if DEBUG
        debugRecordCaptureMuteLocked(muted)
        #endif
        capture.onInterruptionOnset = { [weak self] captureGen in
            // Record every capture interruption onset directly on runnerQueue,
            // never dropped by MainActor state-delivery coalescing and independent of PiP option.
            self?.recordCaptureInterruptionOnset(epoch: epoch, captureGen: captureGen)
        }
        capture.onCaptureRecovered = { [weak self] captureGen in
            self?.recordCaptureRecovered(epoch: epoch, captureGen: captureGen)
        }
        capture.onState = { [weak self] newState in
            // Never forward raw CaptureState failure strings into SenderMachine.
            self?.send(.capture(epoch, CaptureEvent(sanitizing: newState)))
        }
        do {
            try capture.start(settings)
        } catch let captureErr as MicrophoneCaptureError {
            switch captureErr {
            case .permissionDenied:
                send(.capture(epoch, .permissionDenied))
            case .foregroundRequired:
                send(.startFailed(epoch, CaptureFailure(category: .foregroundRequired, error: captureErr)))
            case .noInputAvailable:
                send(.startFailed(epoch, CaptureFailure(category: .noInputAvailable, error: captureErr)))
            case .realTimeAllocationFailed:
                send(.startFailed(epoch, CaptureFailure(category: .audioUnitFailed, error: captureErr)))
            }
        } catch {
            // Classify into finite category + allowlisted (domain, code) only;
            // NEVER pass `error.localizedDescription`!
            send(.startFailed(epoch, CaptureFailure.from(error: error, defaultCategory: .startFailed)))
        }
    }

    private func executeStopCaptureLocked(epoch: UInt64, nowMs: UInt64) {
        if pendingPermissionEpoch == epoch {
            permissionTask?.cancel()
            permissionTask = nil
            pendingPermissionEpoch = nil
        }
        guard activeCaptureEpoch == epoch else { return }
        activeCaptureEpoch = nil
        capture.onState = nil
        capture.onInterruptionOnset = nil
        capture.onCaptureRecovered = nil
        // 6: Acquire bounded background execution time tagged with `epoch` strictly
        // BEFORE `capture.stop()` releases the audio background mode.
        backgroundStopCoordinator?.acquireBeforeCaptureStop(epoch: epoch)
        capture.stop()
        #if DEBUG
        debugRevokeTiming.lastCaptureStoppedHostNs = DebugHostClock.nowNs()
        #endif
        diagnostics.record(monotonicMs: nowMs, category: "capture", detail: "stop epoch=\(epoch)")
    }

    // MARK: - Link Effects

    private func executeLinkEffectLocked(
        epoch: UInt64,
        id: UUID,
        effect: LinkEffect,
        nowMs: UInt64
    ) {
        let linkAlias = diagnostics.alias(for: id)
        switch effect {
        case let .open(device, revision):
            diagnostics.record(monotonicMs: nowMs, category: "connect", detail: "link=\(linkAlias) open")
            #if DEBUG
            if var t = debugCurrentStageTiming, t.epoch == epoch {
                if t.linkID != id {
                    t.linkID = id
                    t.sessionID = nil
                    t.openBeginHostNs = DebugHostClock.nowNs()
                    t.tcpConnectedHostNs = nil
                    t.challengeVerifiedHostNs = nil
                    t.offerReadyHostNs = nil
                    t.negotiateBeginHostNs = nil
                    t.answerReceivedHostNs = nil
                    t.answerAppliedHostNs = nil
                    t.verifiedHostNs = nil
                    t.channelOpenHostNs = nil
                    t.gateOpenHostNs = nil
                } else if t.openBeginHostNs == nil {
                    t.openBeginHostNs = DebugHostClock.nowNs()
                }
                debugCurrentStageTiming = t
            }
            #endif
            let handle = SignalingOpenHandle()
            var entry = links[id] ?? ActiveLinkEntry(epoch: epoch, id: id)
            entry.openHandle = handle

            #if DEBUG
            // Optional synchronous test-only fast path avoiding Task creation in 100k property tests.
            if let syncSignaling = self.signaling as? any SyncSenderSignalingClientDriving {
                links[id] = entry
                let loadedPeer: PeerRecord?
                do {
                    let loaded = try self.store.load()
                    loadedPeer = loaded.active.first { $0.id == device && $0.revision == revision }
                } catch {
                    enqueueOnRunner { [weak self] in
                        guard let self, !self.isShutDown, self.links[id]?.epoch == epoch else { return }
                        self.processEventOnQueue(.storeFailed("Could not read paired Mac from Keychain"))
                        self.processEventOnQueue(.link(epoch: epoch, id: id, .opened(.failure(.internalError))))
                    }
                    return
                }
                guard let peer = loadedPeer else {
                    enqueueOnRunner { [weak self] in
                        guard let self, !self.isShutDown, self.links[id]?.epoch == epoch else { return }
                        self.processEventOnQueue(.link(epoch: epoch, id: id, .opened(.failure(.cancelled))))
                    }
                    return
                }
                let result = syncSignaling.openSessionSync(peer: peer, localID: self.localID, store: self.store)
                enqueueOnRunner { [weak self] in
                    guard let self, !self.isShutDown, var current = self.links[id], current.epoch == epoch else {
                        if case .success(let ch) = result, let syncCh = ch as? any SyncSenderSignalingChannelHandle {
                            syncCh.closeSync()
                        }
                        return
                    }
                    current.openHandle = nil
                    current.openTask = nil
                    switch result {
                    case .success(let channel):
                        current.channel = channel
                        self.links[id] = current
                        self.processEventOnQueue(.link(epoch: epoch, id: id, .opened(.success(channel.boundary))))
                    case .failure(let failure):
                        self.links[id] = current
                        self.processEventOnQueue(.link(epoch: epoch, id: id, .opened(.failure(failure))))
                    }
                }
                return
            }
            #endif

            // Perform Keychain store read inside the async Task (off runnerQueue and MainActor).
            let signaling = self.signaling
            let localID = self.localID
            let store = self.store
            let gen = self.runnerGeneration
            let task = Task { [weak self] in
                guard !Task.isCancelled else { return }
                let loadedPeer: PeerRecord?
                do {
                    let loaded = try store.load()
                    loadedPeer = loaded.active.first { $0.id == device && $0.revision == revision }
                } catch {
                    self?.enqueueOnRunner {
                        guard let self, !self.isShutDown, self.runnerGeneration == gen,
                              self.links[id]?.epoch == epoch
                        else { return }
                        self.processEventOnQueue(.storeFailed("Could not read paired Mac from Keychain"))
                        self.processEventOnQueue(.link(epoch: epoch, id: id, .opened(.failure(.internalError))))
                    }
                    return
                }
                guard !Task.isCancelled else { return }
                guard let peer = loadedPeer else {
                    self?.enqueueOnRunner {
                        guard let self, !self.isShutDown, self.runnerGeneration == gen,
                              self.links[id]?.epoch == epoch
                        else { return }
                        self.processEventOnQueue(.link(epoch: epoch, id: id, .opened(.failure(.cancelled))))
                    }
                    return
                }
                self?.enqueueOnRunner {
                    guard let self, !self.isShutDown, self.storeErrorMessage != nil else { return }
                    let lower = self.storeErrorMessage?.lowercased() ?? ""
                    if lower.contains("read") || lower.contains("load") || lower.contains("reload") {
                        self.storeErrorMessage = nil
                        self.publishSnapshotLocked(nowMs: self.clock.nowMs())
                    }
                }

                let result = await signaling.openSession(
                    peer: peer,
                    localID: localID,
                    store: store,
                    timeoutMs: Timing.senderOpenTimeoutMs,
                    handle: handle
                )
                guard let self else {
                    if case .success(let ch) = result {
                        await ch.close()
                    }
                    return
                }
                self.enqueueOnRunner {
                    guard !self.isShutDown, var current = self.links[id], current.epoch == epoch else {
                        if case .success(let ch) = result {
                            Task { await ch.close() }
                        }
                        return
                    }
                    current.openHandle = nil
                    current.openTask = nil
                    switch result {
                    case .success(let channel):
                        current.channel = channel
                        self.links[id] = current
                        #if DEBUG
                        if var t = self.debugCurrentStageTiming, t.epoch == epoch, t.linkID == id {
                            let nowHost = DebugHostClock.nowNs()
                            t.tcpConnectedHostNs = self.debugLastTCPConnectedHostNsProvider?() ?? t.tcpConnectedHostNs ?? nowHost
                            t.challengeVerifiedHostNs = nowHost
                            self.debugCurrentStageTiming = t
                        }
                        #endif
                        self.diagnostics.record(
                            monotonicMs: self.clock.nowMs(),
                            category: "connect",
                            detail: "link=\(linkAlias) opened"
                        )
                        self.processEventOnQueue(.link(epoch: epoch, id: id, .opened(.success(channel.boundary))))
                    case .failure(let failure):
                        self.links[id] = current
                        self.diagnostics.record(
                            monotonicMs: self.clock.nowMs(),
                            category: "connect",
                            detail: "link=\(linkAlias) open_failed \(DiagnosticsSanitizer.signalFailureName(failure))"
                        )
                        self.processEventOnQueue(.link(epoch: epoch, id: id, .opened(.failure(failure))))
                    }
                }
            }
            entry.openTask = task
            links[id] = entry

        case let .create(boundary):
            diagnostics.record(monotonicMs: nowMs, category: "connect", detail: "link=\(linkAlias) create")
            do {
                let rtcLink = try rtcFactory.makeSenderLink(id: id, boundary: boundary)
                rtcLink.onEvent = { [weak self] linkEvent in
                    guard let self else { return }
                    self.enqueueOnRunner {
                        guard !self.isShutDown, let current = self.links[id], current.epoch == epoch else { return }
                        #if DEBUG
                        if self.debugSeveredLinks.contains(id) {
                            if case .control = linkEvent {
                                return
                            }
                        }
                        if self.debugDropInboundHealthLinks.contains(id) {
                            if case .control(.health) = linkEvent {
                                return
                            }
                        }
                        if self.debugDropInboundRevokedBye,
                           case .control(.bye(_, "revoked")) = linkEvent
                        {
                            return
                        }
                        var effectiveEvent = linkEvent
                        if case let .control(ctrl) = linkEvent {
                            effectiveEvent = .control(self.handleDebugInboundControlLocked(linkID: id, control: ctrl))
                        }
                        if var t = self.debugCurrentStageTiming, t.epoch == epoch, t.linkID == id {
                            switch effectiveEvent {
                            case .transport(let ice, let dtls, let selected) where ice && dtls && selected != nil:
                                if t.verifiedHostNs == nil { t.verifiedHostNs = DebugHostClock.nowNs() }
                            case .channelOpen:
                                if t.channelOpenHostNs == nil { t.channelOpenHostNs = DebugHostClock.nowNs() }
                            default:
                                break
                            }
                            self.debugCurrentStageTiming = t
                        }
                        #else
                        let effectiveEvent = linkEvent
                        #endif
                        switch effectiveEvent {
                        case .prepared(let result):
                            self.deliverPreparedOnceLocked(epoch: epoch, id: id, result: result)
                            return
                        case .applied(let result):
                            self.deliverAppliedOnceLocked(epoch: epoch, id: id, result: result)
                            return
                        case .transport(let ice, let dtls, let selected):
                            self.diagnostics.record(
                                monotonicMs: self.clock.nowMs(),
                                category: "connect",
                                detail: "link=\(linkAlias) transport ice=\(ice) dtls=\(dtls) verified=\(selected != nil)"
                            )
                        case .channelOpen:
                            self.diagnostics.record(
                                monotonicMs: self.clock.nowMs(),
                                category: "connect",
                                detail: "link=\(linkAlias) ctl_open"
                            )
                        case .closed(let reason):
                            self.diagnostics.record(
                                monotonicMs: self.clock.nowMs(),
                                category: "connect",
                                detail: "link=\(linkAlias) rtc_closed \(DiagnosticsSanitizer.signalFailureName(reason))"
                            )
                        default:
                            break
                        }
                        self.processEventOnQueue(.link(epoch: epoch, id: id, effectiveEvent))
                    }
                }
                var entry = links[id] ?? ActiveLinkEntry(epoch: epoch, id: id)
                entry.rtcLink = rtcLink
                links[id] = entry
                #if DEBUG
                debugRegisterLinkOutboundLocked(id: id, link: rtcLink)
                #endif
                send(.link(epoch: epoch, id: id, .created(.success(()))))
            } catch let failure as SignalFailure {
                diagnostics.record(monotonicMs: nowMs, category: "connect", detail: "link=\(linkAlias) create_failed \(DiagnosticsSanitizer.signalFailureName(failure))")
                send(.link(epoch: epoch, id: id, .created(.failure(failure))))
            } catch {
                diagnostics.record(monotonicMs: nowMs, category: "connect", detail: "link=\(linkAlias) create_failed internal")
                send(.link(epoch: epoch, id: id, .created(.failure(.internalError))))
            }

        case .prepare:
            guard var entry = links[id], entry.epoch == epoch, let rtcLink = entry.rtcLink else { return }
            diagnostics.record(monotonicMs: nowMs, category: "connect", detail: "link=\(linkAlias) prepare")
            #if DEBUG
            if let syncLink = rtcLink as? any SyncSenderRTCLinkHandle {
                let result = syncLink.prepareOfferSync()
                enqueueOnRunner { [weak self] in
                    self?.deliverPreparedOnceLocked(epoch: epoch, id: id, result: result)
                }
                return
            }
            #endif
            let task = Task { [weak self] in
                let result = await rtcLink.prepareOffer()
                guard let self else { return }
                self.enqueueOnRunner {
                    self.deliverPreparedOnceLocked(epoch: epoch, id: id, result: result)
                }
            }
            entry.workTasks.append(task)
            links[id] = entry

        case let .negotiate(session, offer):
            guard var entry = links[id], entry.epoch == epoch, let channel = entry.channel else {
                send(.link(epoch: epoch, id: id, .negotiated(.failure(.cancelled))))
                return
            }
            entry.channel = nil
            #if DEBUG
            if var t = debugCurrentStageTiming, t.epoch == epoch, t.linkID == id {
                t.sessionID = session
                t.negotiateBeginHostNs = DebugHostClock.nowNs()
                debugCurrentStageTiming = t
            }
            #endif
            diagnostics.record(monotonicMs: nowMs, category: "connect", detail: "link=\(linkAlias) negotiate offerBytes=\(offer.count)")
            #if DEBUG
            if let syncChannel = channel as? any SyncSenderSignalingChannelHandle {
                links[id] = entry
                let result = syncChannel.negotiateSync(session: session, offerSDP: offer)
                enqueueOnRunner { [weak self] in
                    guard let self, !self.isShutDown, let current = self.links[id], current.epoch == epoch else { return }
                    self.processEventOnQueue(.link(epoch: epoch, id: id, .negotiated(result)))
                }
                return
            }
            #endif
            let task = Task { [weak self] in
                let result = await channel.negotiate(
                    session: session,
                    offerSDP: offer,
                    timeoutMs: Timing.senderNegotiationTimeoutMs
                )
                guard let self else { return }
                self.enqueueOnRunner {
                    guard !self.isShutDown, let current = self.links[id], current.epoch == epoch else { return }
                    switch result {
                    case .success(let answer):
                        #if DEBUG
                        if var t = self.debugCurrentStageTiming, t.epoch == epoch, t.linkID == id, t.answerReceivedHostNs == nil {
                            t.answerReceivedHostNs = DebugHostClock.nowNs()
                            self.debugCurrentStageTiming = t
                        }
                        #endif
                        self.diagnostics.record(
                            monotonicMs: self.clock.nowMs(),
                            category: "connect",
                            detail: "link=\(linkAlias) negotiated answerBytes=\(answer.count)"
                        )
                    case .failure(let failure):
                        self.diagnostics.record(
                            monotonicMs: self.clock.nowMs(),
                            category: "connect",
                            detail: "link=\(linkAlias) negotiate_failed \(DiagnosticsSanitizer.signalFailureName(failure))"
                        )
                    }
                    self.processEventOnQueue(.link(epoch: epoch, id: id, .negotiated(result)))
                }
            }
            entry.workTasks.append(task)
            links[id] = entry

        case let .applyAnswer(answerData):
            guard var entry = links[id], entry.epoch == epoch, let rtcLink = entry.rtcLink else { return }
            diagnostics.record(monotonicMs: nowMs, category: "connect", detail: "link=\(linkAlias) apply_answer")
            #if DEBUG
            if let syncLink = rtcLink as? any SyncSenderRTCLinkHandle {
                let result = syncLink.applyAnswerSync(answerData)
                enqueueOnRunner { [weak self] in
                    self?.deliverAppliedOnceLocked(epoch: epoch, id: id, result: result)
                }
                return
            }
            #endif
            let task = Task { [weak self] in
                let result = await rtcLink.applyAnswer(answerData)
                guard let self else { return }
                self.enqueueOnRunner {
                    self.deliverAppliedOnceLocked(epoch: epoch, id: id, result: result)
                }
            }
            entry.workTasks.append(task)
            links[id] = entry

        case let .gate(open):
            guard var entry = links[id], entry.epoch == epoch, let rtcLink = entry.rtcLink else { return }
            #if DEBUG
            if open && debugSeveredLinks.contains(id) {
                return
            }
            #endif
            let wasOpen = entry.isGateOpen
            entry.isGateOpen = open
            links[id] = entry
            rtcLink.setGate(open)
            #if DEBUG
            let nowHost = DebugHostClock.nowNs()
            if open {
                if var t = debugCurrentStageTiming, t.epoch == epoch, t.linkID == id, t.gateOpenHostNs == nil {
                    t.gateOpenHostNs = nowHost
                    debugCurrentStageTiming = t
                }
            } else if wasOpen {
                debugRevokeTiming.lastGateClosedHostNs = nowHost
            }
            #endif
            diagnostics.record(monotonicMs: nowMs, category: "connect", detail: "link=\(linkAlias) gate=\(open)")

        case let .send(control):
            guard let entry = links[id], entry.epoch == epoch, let rtcLink = entry.rtcLink else { return }
            #if DEBUG
            if debugSeveredLinks.contains(id) {
                return
            }
            let wireControl = translateDebugOutboundControlLocked(linkID: id, control: control)
            _ = rtcLink.sendControl(wireControl)
            #else
            _ = rtcLink.sendControl(control)
            #endif

        case .recheckBoundary:
            guard let entry = links[id], entry.epoch == epoch else { return }
            entry.rtcLink?.recheckBoundary()

        case .close:
            disposeLinkLocked(id: id, reason: .cancelled)
            diagnostics.record(monotonicMs: nowMs, category: "connect", detail: "link=\(linkAlias) close")

        case .answer:
            break
        }
    }

    /// Single deduplicated delivery point for `.prepared` from either `prepareOffer()` Task or `onEvent` callback.
    private func deliverPreparedOnceLocked(
        epoch: UInt64,
        id: UUID,
        result: Result<Data, SignalFailure>
    ) {
        guard !isShutDown, var current = links[id], current.epoch == epoch else { return }
        guard !current.didEmitPrepared else { return }
        current.didEmitPrepared = true
        links[id] = current
        #if DEBUG
        if (try? result.get()) != nil, var t = debugCurrentStageTiming, t.epoch == epoch, t.linkID == id, t.offerReadyHostNs == nil {
            t.offerReadyHostNs = DebugHostClock.nowNs()
            debugCurrentStageTiming = t
        }
        #endif
        let linkAlias = diagnostics.alias(for: id)
        diagnostics.record(
            monotonicMs: clock.nowMs(),
            category: "connect",
            detail: "link=\(linkAlias) prepared ok=\((try? result.get()) != nil)"
        )
        processEventOnQueue(.link(epoch: epoch, id: id, .prepared(result)))
    }

    /// Single deduplicated delivery point for `.applied` from either `applyAnswer()` Task or `onEvent` callback.
    private func deliverAppliedOnceLocked(
        epoch: UInt64,
        id: UUID,
        result: Result<Void, SignalFailure>
    ) {
        guard !isShutDown, var current = links[id], current.epoch == epoch else { return }
        guard !current.didEmitApplied else { return }
        current.didEmitApplied = true
        links[id] = current
        #if DEBUG
        if (try? result.get()) != nil, var t = debugCurrentStageTiming, t.epoch == epoch, t.linkID == id, t.answerAppliedHostNs == nil {
            t.answerAppliedHostNs = DebugHostClock.nowNs()
            debugCurrentStageTiming = t
        }
        #endif
        let linkAlias = diagnostics.alias(for: id)
        diagnostics.record(
            monotonicMs: clock.nowMs(),
            category: "connect",
            detail: "link=\(linkAlias) applied ok=\((try? result.get()) != nil)"
        )
        processEventOnQueue(.link(epoch: epoch, id: id, .applied(result)))
    }

    private func disposeLinkLocked(id: UUID, reason: SignalFailure) {
        #if DEBUG
        debugSeveredLinks.remove(id)
        if let echo = debugControlEchoByLink.removeValue(forKey: id) {
            for (_, cont) in echo.pendingPings {
                cont.resume(returning: nil)
            }
        }
        #endif
        guard let removed = links.removeValue(forKey: id) else { return }
        #if DEBUG
        if removed.isGateOpen {
            debugRevokeTiming.lastGateClosedHostNs = DebugHostClock.nowNs()
        }
        #endif
        removed.openHandle?.close()
        removed.openTask?.cancel()
        for task in removed.workTasks {
            task.cancel()
        }
        if let channel = removed.channel {
            #if DEBUG
            if let syncCh = channel as? any SyncSenderSignalingChannelHandle {
                syncCh.closeSync()
            } else {
                Task { await channel.close() }
            }
            #else
            Task { await channel.close() }
            #endif
        }
        if let rtcLink = removed.rtcLink {
            #if DEBUG
            if var tracked = debugOutboundAccountingByLink[id] {
                tracked.disposed = true
                tracked.refreshLive()
                debugOutboundAccountingByLink[id] = tracked
            }
            #endif
            rtcLink.onEvent = nil
            #if DEBUG
            if let syncLink = rtcLink as? any SyncSenderRTCLinkHandle {
                syncLink.closeSync(reason: reason)
                if var tracked = debugOutboundAccountingByLink[id] {
                    tracked.teardownComplete = true
                    debugOutboundAccountingByLink[id] = tracked
                }
                return
            }
            #endif
            // Run blocking WebRTC teardown off `runnerQueue` so event serialization never stalls.
            teardownQueue.async { [weak self] in
                rtcLink.close(reason: reason)
                #if DEBUG
                let postClose = DebugLiveLinkOutboundMetrics(
                    pcmDeliveredCallbacks: rtcLink.deliveredPCMCallbacks,
                    pcmDeliveredFrames: rtcLink.deliveredPCMFrames,
                    rtpPacketsSent: rtcLink.outboundRTPPacketsSent
                )
                self?.enqueueOnRunner {
                    guard let self, var tracked = self.debugOutboundAccountingByLink[id] else { return }
                    tracked.pcmDeliveredCallbacks = max(tracked.pcmDeliveredCallbacks, postClose.pcmDeliveredCallbacks)
                    tracked.pcmDeliveredFrames = max(tracked.pcmDeliveredFrames, postClose.pcmDeliveredFrames)
                    tracked.rtpPacketsSent = max(tracked.rtpPacketsSent, postClose.rtpPacketsSent)
                    tracked.teardownComplete = true
                    self.debugOutboundAccountingByLink[id] = tracked
                }
                #endif
            }
        } else {
            #if DEBUG
            if var tracked = debugOutboundAccountingByLink[id] {
                tracked.disposed = true
                tracked.teardownComplete = true
                tracked.refreshLive()
                debugOutboundAccountingByLink[id] = tracked
            }
            #endif
        }
    }

    // MARK: - Telemetry & Snapshot Building

    private func activeLinkStatsLocked() -> (txPackets: UInt64, quality: NetworkQualityMetrics) {
        guard let activeID = machine.state.active?.id,
              let rtcLink = links[activeID]?.rtcLink
        else {
            rttFreshnessTracker.reset()
            return (0, .empty)
        }
        #if DEBUG
        if var tracked = debugOutboundAccountingByLink[activeID] {
            tracked.refreshLive()
            debugOutboundAccountingByLink[activeID] = tracked
        }
        #endif
        guard let stats = rtcLink.lastStatistics else {
            rttFreshnessTracker.reset()
            return (rtcLink.outboundRTPPacketsSent, .empty)
        }
        let freshness = rttFreshnessTracker.observe(linkID: activeID, stats: stats, nowMs: clock.nowMs())
        let txPackets = stats.outboundAudio?.packetsSent ?? rtcLink.outboundRTPPacketsSent
        let lossPercent: Double?
        if let frac = stats.remoteFractionLost, frac.isFinite, frac >= 0 {
            lossPercent = min(100.0, frac * 100.0)
        } else {
            lossPercent = nil
        }
        return (
            txPackets,
            NetworkQualityMetrics(
                roundTripMs: stats.roundTripTimeMs,
                roundTripStale: freshness.isOld,
                packetLossPercent: lossPercent
            )
        )
    }

    #if DEBUG
    private func debugRegisterLinkOutboundLocked(id: UUID, link: any SenderRTCLinkHandle) {
        var tracked = DebugTrackedLinkOutbound(
            linkID: id,
            readLive: link.makeDebugLiveOutboundReader()
        )
        tracked.refreshLive()
        debugOutboundAccountingByLink[id] = tracked
        if !debugOutboundAccountingOrder.contains(id) {
            debugOutboundAccountingOrder.append(id)
        }
        // Keep bounded history of recent links, preserving active and in-teardown links.
        let maxRetained = 16
        while debugOutboundAccountingOrder.count > maxRetained {
            if let evictIndex = debugOutboundAccountingOrder.firstIndex(where: { candidateID in
                guard candidateID != id, links[candidateID] == nil else { return false }
                return debugOutboundAccountingByLink[candidateID]?.teardownComplete == true
            }) {
                let evicted = debugOutboundAccountingOrder.remove(at: evictIndex)
                debugOutboundAccountingByLink.removeValue(forKey: evicted)
            } else {
                break
            }
        }
    }

    public func resetDebugRevokeTiming() {
        performOnRunnerSync {
            self.debugResetLastDeliveredMicPCMHostNs()
            self.debugRevokeTiming = SenderRevokeTimingSnapshot()
        }
    }

    public func debugPerLinkOutboundAccounting() -> [DebugLinkOutboundAccounting] {
        performOnRunnerSync {
            var result: [DebugLinkOutboundAccounting] = []
            result.reserveCapacity(self.debugOutboundAccountingOrder.count)
            for id in self.debugOutboundAccountingOrder {
                guard var tracked = self.debugOutboundAccountingByLink[id] else { continue }
                let snap = tracked.snapshot()
                self.debugOutboundAccountingByLink[id] = tracked
                result.append(snap)
            }
            return result
        }
    }

    func debugActiveLinkOutboundMetrics() -> DebugLiveLinkOutboundMetrics {
        performOnRunnerSync {
            guard let activeID = self.machine.state.active?.id,
                  let rtcLink = self.links[activeID]?.rtcLink
            else {
                return DebugLiveLinkOutboundMetrics(
                    pcmDeliveredCallbacks: 0,
                    pcmDeliveredFrames: 0,
                    rtpPacketsSent: 0
                )
            }
            if var tracked = self.debugOutboundAccountingByLink[activeID] {
                tracked.refreshLive()
                self.debugOutboundAccountingByLink[activeID] = tracked
            }
            return DebugLiveLinkOutboundMetrics(
                pcmDeliveredCallbacks: rtcLink.deliveredPCMCallbacks,
                pcmDeliveredFrames: rtcLink.deliveredPCMFrames,
                rtpPacketsSent: rtcLink.outboundRTPPacketsSent
            )
        }
    }

    func debugObserveRTTFreshnessLocked(linkID: UUID, stats: RTCStatisticsSnapshot?) -> (isOld: Bool, responseAgeMs: UInt64?) {
        rttFreshnessTracker.observe(linkID: linkID, stats: stats, nowMs: clock.nowMs())
    }

    private func debugRecordCaptureMuteLocked(_ muted: Bool) {
        debugCaptureMuteHistory.append(muted)
        if debugCaptureMuteHistory.count > 64 {
            debugCaptureMuteHistory.removeFirst(debugCaptureMuteHistory.count - 64)
        }
    }

    public func resetDebugCaptureMuteHistory(seedCurrent: Bool = true) {
        performOnRunnerSync {
            self.debugCaptureMuteHistory = seedCurrent ? [self.capture.muted] : []
        }
    }

    public func debugCaptureMuteHistorySnapshot() -> [Bool] {
        performOnRunnerSync {
            self.debugCaptureMuteHistory
        }
    }
    #endif

    private func buildSnapshotLocked(nowMs: UInt64) -> SenderRunnerSnapshot {
        snapshotGeneration &+= 1
        let stats = activeLinkStatsLocked()
        let confirmedMuted = (activeCaptureEpoch == machine.state.epoch)
            ? capture.muted
            : machine.state.muted
        return SenderRunnerSnapshot(
            generation: snapshotGeneration,
            machine: machine,
            nowMs: nowMs,
            recoveryReason: recoveryReason,
            haltReason: haltReason,
            storeErrorMessage: storeErrorMessage,
            networkQuality: stats.quality,
            txAudioPackets: stats.txPackets,
            inputLevelDBFS: capture.levelDBFS,
            confirmedCaptureMuted: confirmedMuted,
            requiresTwoTapUnmute: requiresTwoTapUnmute,
            isAudioInterrupted: isExternalAudioInterrupted || Self.isInterruptedCaptureState(machine.state.capture),
            captureInterruptionGeneration: captureInterruptionGeneration,
            muteOrder: muteOrder
        )
    }

    private func publishSnapshotLocked(nowMs: UInt64) {
        guard let observer = onSnapshot else { return }
        let snap = buildSnapshotLocked(nowMs: nowMs)
        observer(snap)
    }

    private func logStateChangesLocked(
        prevActiveID: UUID?,
        prevStagedID: UUID?,
        nowMs: UInt64
    ) {
        let status = machine.connectionStatus
        let capName = CaptureStateWireName.name(for: machine.state.capture)
        let sending = machine.isSending(at: nowMs)
        let activeID = machine.state.active?.id
        let stagedID = machine.state.staged?.id

        if status != lastLoggedStatus
            || capName != lastLoggedCapture
            || sending != lastLoggedSending
            || activeID != prevActiveID
            || stagedID != prevStagedID
        {
            lastLoggedStatus = status
            lastLoggedCapture = capName
            lastLoggedSending = sending
            diagnostics.record(
                monotonicMs: nowMs,
                category: "state",
                detail: "status=\(DiagnosticsSanitizer.senderStatusName(status)) capture=\(capName) sending=\(sending) active=\(diagnostics.alias(forOptional: activeID) ?? "none") staged=\(diagnostics.alias(forOptional: stagedID) ?? "none") rx=\(machine.state.active?.rx ?? 0)"
            )
        }
    }
}
