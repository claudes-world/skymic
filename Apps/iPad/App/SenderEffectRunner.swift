// SPDX-License-Identifier: MIT

import AVFoundation
import Foundation
import MicCapture
import MicLinkCore
import MicLinkRTC
import MicLinkSignaling
import os

// MARK: - Sender Effect Runner (Single Serialized Event Loop, Zero Rules of Its Own)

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

    let runnerQueue = DispatchQueue(label: "do.claude.skymic.sender.effectrunner", qos: .userInitiated)
    private let runnerQueueKey = DispatchSpecificKey<UInt8>()
    private let teardownQueue = DispatchQueue(label: "do.claude.skymic.sender.teardown", qos: .utility)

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
    public let diagnostics: SenderDiagnosticsLog

    // All mutable state below is accessed strictly on `runnerQueue`.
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

    public init(
        localID: DeviceID,
        store: any PairingStore,
        capture: any SenderCaptureDriving,
        signaling: any SenderSignalingClientDriving,
        rtcFactory: any SenderRTCLinkCreating,
        clock: any MonotonicClock = ContinuousMonotonicClock(),
        alarmScheduler: (any AlarmScheduling)? = nil,
        newID: @escaping @Sendable () -> UUID = UUID.init,
        requestRecordPermission: @escaping @Sendable () async -> Bool = {
            if MicrophoneCapture.isSimulatorToneEnabled {
                return true
            }
            return await AVAudioApplication.requestRecordPermission()
        },
        checkRecordPermissionStatus: @escaping @Sendable () -> CapturePermission = {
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
        },
        diagnostics: SenderDiagnosticsLog = SenderDiagnosticsLog(),
        initialMachine: SenderMachine = SenderMachine()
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
        self.diagnostics = diagnostics
        self.machine = initialMachine
        self.runnerQueue.setSpecific(key: runnerQueueKey, value: 1)
    }

    deinit {
        alarmScheduler.cancelAll()
    }

    public func setObserver(_ observer: (@Sendable (SenderRunnerSnapshot) -> Void)?) {
        runnerQueue.async {
            guard !self.isShutDown else { return }
            self.onSnapshot = observer
            self.publishSnapshotLocked(nowMs: self.clock.nowMs())
        }
    }

    /// Asynchronously requests a fresh generation-numbered snapshot (never blocks caller / MainActor).
    public func requestTelemetryRefreshAsync() {
        runnerQueue.async {
            guard !self.isShutDown else { return }
            self.publishSnapshotLocked(nowMs: self.clock.nowMs())
        }
    }

    /// Asynchronously captures a diagnostics snapshot off the MainActor.
    public func diagnosticsSnapshotAsync(_ completion: @escaping @Sendable (SenderDiagnosticsSnapshot) -> Void) {
        runnerQueue.async {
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
        runnerQueue.async {
            guard !self.isShutDown else { return }
            self.storeErrorMessage = nil
            self.publishSnapshotLocked(nowMs: self.clock.nowMs())
        }
    }

    public func clearHaltReason() {
        runnerQueue.async {
            guard !self.isShutDown else { return }
            self.haltReason = nil
            self.publishSnapshotLocked(nowMs: self.clock.nowMs())
        }
    }

    /// Feeds one event asynchronously into the serialized runner loop.
    public func send(_ event: Event) {
        runnerQueue.async {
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

    /// Serializes a mute toggle on `runnerQueue`, computing the inverse directly from the runner's
    /// authoritative `machine.state.muted` so rapid taps never rely on a delayed UI snapshot.
    public func toggleMute() {
        runnerQueue.async {
            guard !self.isShutDown else { return }
            self.processEventOnQueue(.mute(!self.machine.state.muted))
        }
    }

    /// One definitive, idempotent shutdown: steps `Event.shutdown` and drains all returned
    /// cleanup effects in exact order before marking the runner closed, cancelling residual tasks
    /// and alarms, and disposing any residual links.
    public func shutdown() {
        performOnRunnerSync {
            guard !self.isShutDown else { return }
            self.processEventOnQueue(.shutdown)
            self.isShutDown = true
            self.runnerGeneration &+= 1
            self.pendingPermissionEpoch = nil
            self.permissionTask?.cancel()
            self.permissionTask = nil
            self.alarmScheduler.cancelAll()
            if self.activeCaptureEpoch != nil {
                self.activeCaptureEpoch = nil
                self.capture.onState = nil
                self.capture.stop()
            }
            let allIDs = Array(self.links.keys)
            for id in allIDs {
                self.disposeLinkLocked(id: id, reason: .cancelled)
            }
            self.onSnapshot = nil
        }
    }

    // MARK: - Core Serialized Step Loop

    func performOnRunnerSync<T>(_ work: () -> T) -> T {
        if DispatchQueue.getSpecific(key: runnerQueueKey) != nil {
            return work()
        }
        return runnerQueue.sync(execute: work)
    }

    private func wakeForDueAlarms() {
        runnerQueue.async {
            guard !self.isShutDown else { return }
            let nowMs = self.clock.nowMs()
            self.drainAndExecuteDueAlarmsLocked(nowMs: nowMs)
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

        if case let .fired(ep, al) = event {
            if ep == machine.state.epoch && machine.state.alarms.contains(al) {
                stepAndExecuteLocked(event, nowMs: nowMs)
            }
        } else {
            stepAndExecuteLocked(event, nowMs: nowMs)
        }
        publishSnapshotLocked(nowMs: nowMs)
    }

    private func stepAndExecuteLocked(_ event: Event, nowMs: UInt64) {
        let prevWanted = machine.state.wanted
        let prevActiveID = machine.state.active?.id
        let prevStagedID = machine.state.staged?.id

        observeIncomingEventForUIContextLocked(event, nowMs: nowMs)

        let effects = machine.step(event, nowMs: nowMs, newID: newID)

        // Execute every effect in exact order returned by SenderMachine.
        for effect in effects {
            executeEffectLocked(effect, nowMs: nowMs)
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
                self.runnerQueue.async {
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
            runnerQueue.async { [weak self] in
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
            self.runnerQueue.async {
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
            runnerQueue.async { [weak self] in
                guard let self, !self.isShutDown, self.runnerGeneration == startGen, self.pendingPermissionEpoch == epoch else { return }
                self.pendingPermissionEpoch = nil
                self.processEventOnQueue(.permission(epoch, granted: true))
            }
            return
        }

        let currentStatus = checkRecordPermissionStatus()
        switch currentStatus {
        case .granted:
            runnerQueue.async { [weak self] in
                guard let self, !self.isShutDown, self.runnerGeneration == startGen, self.pendingPermissionEpoch == epoch else { return }
                self.pendingPermissionEpoch = nil
                self.permissionTask?.cancel()
                self.permissionTask = nil
                self.processEventOnQueue(.permission(epoch, granted: true))
            }
        case .denied:
            runnerQueue.async { [weak self] in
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
        diagnostics.record(monotonicMs: nowMs, category: "capture", detail: "start epoch=\(epoch) simTone=\(capture.isSimulatorToneEnabled)")

        capture.muted = muted
        #if DEBUG
        debugRecordCaptureMuteLocked(muted)
        #endif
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
                    self?.runnerQueue.async {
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
                    self?.runnerQueue.async {
                        guard let self, !self.isShutDown, self.runnerGeneration == gen,
                              self.links[id]?.epoch == epoch
                        else { return }
                        self.processEventOnQueue(.link(epoch: epoch, id: id, .opened(.failure(.cancelled))))
                    }
                    return
                }
                self?.runnerQueue.async {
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
                self.runnerQueue.async {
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
                    self.runnerQueue.async {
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
            let task = Task { [weak self] in
                let result = await rtcLink.prepareOffer()
                guard let self else { return }
                self.runnerQueue.async {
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
            let task = Task { [weak self] in
                let result = await channel.negotiate(
                    session: session,
                    offerSDP: offer,
                    timeoutMs: Timing.senderNegotiationTimeoutMs
                )
                guard let self else { return }
                self.runnerQueue.async {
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
            let task = Task { [weak self] in
                let result = await rtcLink.applyAnswer(answerData)
                guard let self else { return }
                self.runnerQueue.async {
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
            Task { await channel.close() }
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
            // Run blocking WebRTC teardown off `runnerQueue` so event serialization never stalls.
            teardownQueue.async { [weak self] in
                rtcLink.close(reason: reason)
                #if DEBUG
                let postClose = DebugLiveLinkOutboundMetrics(
                    pcmDeliveredCallbacks: rtcLink.deliveredPCMCallbacks,
                    pcmDeliveredFrames: rtcLink.deliveredPCMFrames,
                    rtpPacketsSent: rtcLink.outboundRTPPacketsSent
                )
                self?.runnerQueue.async {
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
        return SenderRunnerSnapshot(
            generation: snapshotGeneration,
            machine: machine,
            nowMs: nowMs,
            recoveryReason: recoveryReason,
            haltReason: haltReason,
            storeErrorMessage: storeErrorMessage,
            networkQuality: stats.quality,
            txAudioPackets: stats.txPackets,
            inputLevelDBFS: capture.levelDBFS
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
