// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import MicLinkCore
import MicLinkRTC
import MicLinkSignaling
import os

// MARK: - Receiver Effect Runner (Single Serialized Event Loop, Zero Rules of Its Own)

public struct ReceiverRunnerSnapshot: Sendable {
    public let generation: UInt64
    public let machine: ReceiverMachine
    public let nowMs: UInt64
    public let telemetry: AudioLinkTelemetry
    public let activeRemoteAddress: String?
    public let activeRouteCount: Int
    public let activeOutputCount: Int
    /// true when control expired, a mute request timed out, or arriving
    /// BlackHole audio contradicted a Muted state for longer than 250 ms (`Timing.receiverMutedAudioGraceMs`).
    public let isMuteStateUnknown: Bool
    /// true when a peer session `Hello` was refused due to protocol version mismatch.
    public let versionMismatch: Bool

    public static func initial(nowMs: UInt64 = 0) -> ReceiverRunnerSnapshot {
        ReceiverRunnerSnapshot(
            generation: 0,
            machine: ReceiverMachine(),
            nowMs: nowMs,
            telemetry: .empty,
            activeRemoteAddress: nil,
            activeRouteCount: 0,
            activeOutputCount: 0,
            isMuteStateUnknown: false,
            versionMismatch: false
        )
    }
}

public final class ReceiverEffectRunner: @unchecked Sendable {
    struct ActiveLinkEntry {
        let epoch: UInt64
        let id: UUID
        let session: UUID
        let boundary: LinkBoundary
        var rtcLink: (any ReceiverRTCLinkHandle)?
        var workTasks: [Task<Void, Never>] = []
    }

    private enum SignalingCommand: Sendable {
        case listen(token: UInt64, port: UInt16?, boundaries: [UUID: LinkBoundary])
        case cancelPairing
    }

    private enum ListenTaskSlot: Sendable {
        case reserved
        case running(Task<Void, Never>)
    }

    private struct CommandStreamState: Sendable {
        var invalidated: Bool = false
        var latestListenToken: UInt64 = 0
        var nextListenTaskID: UInt64 = 0
        var stopClearedUpToTaskID: UInt64 = 0
        var activeListenTasks: [UInt64: ListenTaskSlot] = [:]
        #if DEBUG
        var debugBeforeStoreListenTask: (@Sendable (_ token: UInt64) async -> Void)?
        var debugAfterStoreListenTask: (@Sendable (_ token: UInt64) -> Void)?
        #endif

        mutating func cancelAndClearListenTasks() -> [Task<Void, Never>] {
            stopClearedUpToTaskID = nextListenTaskID
            var tasks: [Task<Void, Never>] = []
            tasks.reserveCapacity(activeListenTasks.count)
            for slot in activeListenTasks.values {
                if case let .running(task) = slot {
                    tasks.append(task)
                }
            }
            activeListenTasks.removeAll()
            return tasks
        }
    }

    let runnerQueue = DispatchQueue(label: "do.claude.skymic.mac.effectrunner", qos: .userInitiated)
    private let runnerQueueKey = DispatchSpecificKey<UInt8>()
    private let teardownQueue = DispatchQueue(label: "do.claude.skymic.mac.teardown", qos: .utility)

    private let signaling: any ReceiverSignalingDriving
    private let rtcFactory: any ReceiverRTCLinkCreating
    private let router: any ReceiverPlayoutRouting
    private let output: any ReceiverOutputDriving
    let clock: any MonotonicClock
    private let alarmScheduler: any AlarmScheduling
    private let analyzer: OutputSampleAnalyzer?
    private let newID: @Sendable () -> UUID
    public let diagnostics: ReceiverDiagnosticsLog

    // Single ordered command stream for `.listen` and `.cancelPairing` effects.
    private let commandState = OSAllocatedUnfairLock<CommandStreamState>(initialState: CommandStreamState())
    private var commandContinuation: AsyncStream<SignalingCommand>.Continuation?
    private var commandConsumerTask: Task<Void, Never>?

    private struct PendingTicketMetadata {
        let linkID: UUID
        let session: UUID
        let boundary: LinkBoundary
        #if DEBUG
        let offerReceivedHostNs: UInt64
        #endif
    }

    // All mutable state below is accessed strictly on `runnerQueue`.
    var machine: ReceiverMachine
    #if DEBUG
    private let debugMutedAudioMonitorTicks = OSAllocatedUnfairLock<Int>(initialState: 0)
    var debugMutedAudioMonitorTickCount: Int {
        debugMutedAudioMonitorTicks.withLock { $0 }
    }
    #endif
    var links: [UUID: ActiveLinkEntry] = [:]
    var isShutDown: Bool = false
    private var runnerGeneration: UInt64 = 0
    private var snapshotGeneration: UInt64 = 0
    private var lastIssuedOutputToken: UInt64 = 0
    private var pendingTickets: [UUID: PendingTicketMetadata] = [:]
    /// Reserved ticket during `commitAnswerSynchronously` so due `.answer` alarms and `.answerReady`
    /// share one synchronous terminal decision and never trigger a second async rejection.
    private var reservedCommitTicket: UUID?
    private var capturedCommitDecision: AnswerCommitDecision?
    var currentOutputRunning: Bool = false
    private var currentRoutedLinkID: UUID?
    private var rttFreshnessTracker = RTTFreshnessTracker()
    private var onSnapshot: (@Sendable (ReceiverRunnerSnapshot) -> Void)?
    private var lastLoggedSummary: String = ""
    /// 5 (250 ms muted-audio contradiction tracking, accessed strictly on `runnerQueue`).
    /// Keyed on `machine.activeLastVerifiedStateSeq` so unrelated `ping` controls never clear it.
    private var mutedConfirmedAt: (linkID: UUID, sinceMs: UInt64)?
    private var fallbackNonSilentSinceMs: UInt64?
    private var contradictedMutedSnapshot: (linkID: UUID, stateSeq: UInt64)?
    private var mutedAudioCheckTimer: DispatchSourceTimer?
    private var mutedAudioCheckTimerIntervalMs: UInt64 = 0
    /// tracks protocol version mismatch refused at `Hello` until a compatible link connects or sleep/cred change.
    private var versionMismatchDetected: Bool = false

    #if DEBUG
    var debugSeveredLinks: Set<UUID> = []
    var debugStageTimingsByLink: [UUID: ReceiverStageTimingSnapshot] = [:]
    var debugRecentStageTimings: [ReceiverStageTimingSnapshot] = []
    var debugRevokeTiming = ReceiverRevokeTimingSnapshot()
    #endif

    public init(
        signaling: any ReceiverSignalingDriving,
        rtcFactory: any ReceiverRTCLinkCreating,
        router: any ReceiverPlayoutRouting,
        output: any ReceiverOutputDriving,
        clock: any MonotonicClock = ContinuousMonotonicClock(),
        alarmScheduler: (any AlarmScheduling)? = nil,
        analyzer: OutputSampleAnalyzer? = nil,
        newID: @escaping @Sendable () -> UUID = UUID.init,
        diagnostics: ReceiverDiagnosticsLog = ReceiverDiagnosticsLog(),
        initialMachine: ReceiverMachine = ReceiverMachine()
    ) {
        self.signaling = signaling
        self.rtcFactory = rtcFactory
        self.router = router
        self.output = output
        self.clock = clock
        self.alarmScheduler = alarmScheduler ?? DispatchAlarmScheduler(clock: clock, label: "do.claude.skymic.mac.alarms")
        self.analyzer = analyzer
        self.newID = newID
        self.diagnostics = diagnostics
        self.machine = initialMachine
        self.runnerQueue.setSpecific(key: runnerQueueKey, value: 1)

        output.onState = { [weak self] token, state in
            self?.send(.output(token: token, state))
        }
        output.onDeviceReturned = { [weak self] in
            self?.send(.deviceReturned)
        }

        let (stream, continuation) = AsyncStream<SignalingCommand>.makeStream(bufferingPolicy: .unbounded)
        self.commandContinuation = continuation
        let signalingRef = self.signaling
        let cmdState = self.commandState
        self.commandConsumerTask = Task {
            for await command in stream {
                guard !Task.isCancelled else { break }
                let invalidated = cmdState.withLock { $0.invalidated }
                guard !invalidated else { break }
                switch command {
                case let .listen(token, port, boundaries):
                    if let port {
                        // Non-stop reconcile: skip if superseded by a newer token; run detached from
                        // the consumer loop so a slow identity query never blocks a sleep stop barrier.
                        // Do NOT cancel prior non-stop tasks here: let `SignalingListener.beginReconcile`
                        // accept the newer token and advance its generation before cancelling the previous
                        // identity request so a cancelled predecessor never invalidates a healthy identity.
                        let taskID: UInt64? = cmdState.withLock { s in
                            guard !s.invalidated, token >= s.latestListenToken else { return nil }
                            s.nextListenTaskID &+= 1
                            let id = s.nextListenTaskID
                            s.activeListenTasks[id] = .reserved
                            return id
                        }
                        guard let taskID else {
                            continue
                        }
                        let task = Task<Void, Never> {
                            defer {
                                cmdState.withLock { _ = $0.activeListenTasks.removeValue(forKey: taskID) }
                            }
                            guard !Task.isCancelled else { return }
                            let shouldRun = cmdState.withLock { s -> Bool in
                                !s.invalidated && s.stopClearedUpToTaskID < taskID && token >= s.latestListenToken
                            }
                            guard shouldRun else { return }
                            await signalingRef.reconcile(token: token, port: port, activeLinkBoundaries: boundaries)
                        }
                        #if DEBUG
                        let beforeStoreHook = cmdState.withLock { $0.debugBeforeStoreListenTask }
                        if let beforeStoreHook {
                            await beforeStoreHook(token)
                        }
                        #endif
                        let shouldCancel = cmdState.withLock { s -> Bool in
                            guard case .reserved = s.activeListenTasks[taskID] else {
                                return s.invalidated || s.stopClearedUpToTaskID >= taskID
                            }
                            s.activeListenTasks[taskID] = .running(task)
                            return false
                        }
                        if shouldCancel {
                            task.cancel()
                        }
                        #if DEBUG
                        let afterStoreHook = cmdState.withLock { $0.debugAfterStoreListenTask }
                        afterStoreHook?(token)
                        #endif
                    } else {
                        // Sleep/quit stop barrier: NEVER skipped even if wake already advanced
                        // `latestListenToken`; immediately supersedes any running reconcile without
                        // waiting for it and completes teardown before any subsequent wake starts.
                        let priors = cmdState.withLock { $0.cancelAndClearListenTasks() }
                        for prior in priors {
                            prior.cancel()
                        }
                        await signalingRef.reconcile(token: token, port: nil, activeLinkBoundaries: boundaries)
                    }
                case .cancelPairing:
                    await signalingRef.cancelAllPairing()
                }
            }
            let trailing = cmdState.withLock { $0.cancelAndClearListenTasks() }
            for task in trailing {
                task.cancel()
            }
        }
    }

    deinit {
        invalidateSignalingCommandStream()
        alarmScheduler.cancelAll()
    }

    private func invalidateSignalingCommandStream() {
        let active = commandState.withLock { s -> [Task<Void, Never>] in
            s.invalidated = true
            return s.cancelAndClearListenTasks()
        }
        for task in active {
            task.cancel()
        }
        commandContinuation?.finish()
        commandContinuation = nil
        commandConsumerTask?.cancel()
        commandConsumerTask = nil
    }

    public func setObserver(_ observer: (@Sendable (ReceiverRunnerSnapshot) -> Void)?) {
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

    /// Captures runner state and lock-free output level/continuity metrics asynchronously off MainActor.
    public func diagnosticsSnapshotAsync(
        completion: @escaping @Sendable (ReceiverDiagnosticsSnapshot) -> Void
    ) {
        runnerQueue.async {
            let nowMs = self.clock.nowMs()
            let analysis = self.analyzer?.snapshot() ?? .empty
            let snap = self.diagnostics.snapshot(
                monotonicMs: nowMs,
                machine: self.machine,
                activeRouteCount: self.router.activeRouteCount,
                activeOutputCount: self.output.runningOutputUnitCount,
                maxObservedRoutesOverride: self.router.maxObservedRouteCount,
                maxObservedOutputsOverride: self.output.maxRunningOutputUnitCount,
                telemetry: self.buildTelemetryLocked(),
                outputAnalysis: analysis
            )
            completion(snap)
        }
    }

    internal var testingActiveLinkEntryCount: Int {
        performOnRunnerSync { self.links.count }
    }

    internal var testingPendingTicketCount: Int {
        performOnRunnerSync { self.pendingTickets.count }
    }

    internal var testingActiveListenTaskCount: Int {
        commandState.withLock { $0.activeListenTasks.count }
    }

    #if DEBUG
    internal var testingDebugStageTimingEntryCount: Int {
        performOnRunnerSync { self.debugStageTimingsByLink.count }
    }

    internal func setDebugListenTaskStoreHooks(
        beforeStore: (@Sendable (_ token: UInt64) async -> Void)? = nil,
        afterStore: (@Sendable (_ token: UInt64) -> Void)? = nil
    ) {
        commandState.withLock {
            $0.debugBeforeStoreListenTask = beforeStore
            $0.debugAfterStoreListenTask = afterStore
        }
    }
    #endif

    public func currentSnapshot() -> ReceiverRunnerSnapshot {
        performOnRunnerSync {
            self.buildSnapshotLocked(nowMs: self.clock.nowMs())
        }
    }

    public func diagnosticsSnapshot() -> ReceiverDiagnosticsSnapshot {
        performOnRunnerSync {
            let nowMs = self.clock.nowMs()
            let analysis = self.analyzer?.snapshot() ?? .empty
            return self.diagnostics.snapshot(
                monotonicMs: nowMs,
                machine: self.machine,
                activeRouteCount: self.router.activeRouteCount,
                activeOutputCount: self.output.runningOutputUnitCount,
                maxObservedRoutesOverride: self.router.maxObservedRouteCount,
                maxObservedOutputsOverride: self.output.maxRunningOutputUnitCount,
                telemetry: self.buildTelemetryLocked(),
                outputAnalysis: analysis
            )
        }
    }

    public func send(_ event: Event) {
        runnerQueue.async {
            guard !self.isShutDown else { return }
            self.processEventOnQueue(event)
        }
    }

    public func sendSync(_ event: Event) {
        performOnRunnerSync {
            guard !self.isShutDown else { return }
            self.processEventOnQueue(event)
        }
    }

    /// Records a protocol version mismatch observed on session `Hello` refusal.
    public func recordVersionMismatch() {
        runnerQueue.async {
            guard !self.isShutDown else { return }
            let nowMs = self.clock.nowMs()
            self.versionMismatchDetected = true
            self.diagnostics.record(monotonicMs: nowMs, category: "connect", detail: "version_mismatch")
            self.publishSnapshotLocked(nowMs: nowMs)
        }
    }

    /// Requests an explicit remote mute value on the paired iPad.
    public func requestMute(_ muted: Bool) {
        requestMute(ExplicitMuteRequest(desiredMuted: muted))
    }

    /// Validates press-time link identity and mute revision on the serialized `runnerQueue`
    /// before submitting the explicit target value.
    /// Never inverts live machine state after press time.
    public func requestMute(_ request: ExplicitMuteRequest) {
        runnerQueue.async {
            guard !self.isShutDown,
                  self.machine.canRequestMute(desiredMuted: request.desiredMuted),
                  let active = self.machine.state.active
            else { return }

            if let expectedLinkID = request.expectedLinkID, active.id != expectedLinkID {
                return
            }
            if let expectedRev = request.expectedMuteRevision,
               active.muteRevision != expectedRev,
               !request.desiredMuted
            {
                // 2: Refuse stale unmute immediately if observed revision already advanced.
                // Explicit MUTE (`desiredMuted == true`) is always allowed per the MUTE exception
                // even when stored `active.muted == true` (e.g. during audio-contradiction Mute unknown).
                return
            }
            self.processEventOnQueue(.requestMute(request.desiredMuted))
        }
    }

    /// One definitive, idempotent shutdown: invalidates the background signaling command stream,
    /// steps `Event.shutdown` and drains all returned effects in exact order, marks the runner closed,
    /// detaches output observers, cancels residual alarms/links, and returns BOTH the machine's final
    /// `listenerToken` (for `listener.stop(token:)`) and a strictly fresher `outputStopToken`
    /// (for `BlackHoleOutput.stopAndWait(token:)`).
    @discardableResult
    public func shutdown() -> ReceiverShutdownTokens? {
        performOnRunnerSync {
            guard !self.isShutDown else { return nil }
            // Invalidate the async signaling command stream BEFORE stepping `.shutdown` so shutdown
            // never enqueues background listener/pairing commands; `MacAppComposer.beginDefinitiveShutdown`
            // explicitly stops `listener` with `shutdownListenerToken` and stops `executor` directly.
            self.invalidateSignalingCommandStream()
            self.processEventOnQueue(.shutdown)
            self.isShutDown = true
            self.runnerGeneration &+= 1
            self.output.onState = nil
            self.output.onDeviceReturned = nil
            self.cancelMutedAudioCheckTimerLocked()
            self.alarmScheduler.cancelAll()
            _ = self.router.route(to: nil)
            self.currentRoutedLinkID = nil
            self.currentOutputRunning = false
            let allIDs = Array(self.links.keys)
            for id in allIDs {
                self.disposeLinkLocked(id: id, reason: .cancelled)
            }
            self.pendingTickets.removeAll()
            self.onSnapshot = nil
            let shutdownListenerToken = self.machine.state.listenerToken
            let freshStopToken = max(self.machine.state.outputToken, self.lastIssuedOutputToken) &+ 1
            self.lastIssuedOutputToken = freshStopToken
            return ReceiverShutdownTokens(
                listenerToken: shutdownListenerToken,
                outputStopToken: freshStopToken
            )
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
    /// each still-current alarm once. Used by both normal stepping and synchronous answer commit.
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
        let prevActiveID = machine.state.active?.id
        let prevActiveMuted = machine.state.active?.muted ?? false
        recordEventMetadataBeforeStepLocked(event, nowMs: nowMs)

        let effects = machine.step(event, nowMs: nowMs, newID: newID)

        for effect in effects {
            executeEffectLocked(effect, nowMs: nowMs)
        }

        // clear version-mismatch notice once a compatible link connects, on sleep, or on credential change.
        if machine.state.active != nil || machine.state.staged != nil || machine.state.asleep {
            versionMismatchDetected = false
        } else if case .credential = event {
            versionMismatchDetected = false
        }

        // 5: track exact monotonic onset when active link becomes confirmed Muted
        // (never reset on repeated `muted == true` snapshots so continuous sound cannot hide behind refresh!).
        // Clear any contradiction latch ONLY on a newer verified `state` snapshot (`activeLastVerifiedStateSeq`)
        // or link change — never on unrelated `ping` controls.
        if let active = machine.state.active, active.phase == .receiving, active.muted {
            if prevActiveID != active.id || !prevActiveMuted || mutedConfirmedAt?.linkID != active.id {
                mutedConfirmedAt = (linkID: active.id, sinceMs: nowMs)
            }
            let verifiedStateSeq = machine.activeLastVerifiedStateSeq
            if let contradicted = contradictedMutedSnapshot {
                if contradicted.linkID != active.id || verifiedStateSeq > contradicted.stateSeq {
                    contradictedMutedSnapshot = nil
                }
            }
            reconcileMutedAudioMonitorLocked(nowMs: nowMs)
        } else {
            mutedConfirmedAt = nil
            fallbackNonSilentSinceMs = nil
            contradictedMutedSnapshot = nil
            cancelMutedAudioCheckTimerLocked()
        }

        let settled = machine.state
        let outputInactive: Bool
        switch settled.output {
        case .stopped, .deviceMissing, .failed: outputInactive = true
        case .starting, .running: outputInactive = false
        }
        if settled.active == nil && settled.staged == nil && outputInactive {
            output.syncIdleOutputAttachment(isIdle: true)
        }

        logStateChangesLocked(nowMs: nowMs)
    }

    private func recordEventMetadataBeforeStepLocked(_ event: Event, nowMs: UInt64) {
        switch event {
        case let .offer(id, ticket, _, _, session, boundary, sdp):
            // Track only pending ticket metadata until `.link(..., .create)`
            // admits the offer; never allocate `links[id]` or `debugStageTimingsByLink[id]` before admission.
            #if DEBUG
            pendingTickets[ticket] = PendingTicketMetadata(
                linkID: id,
                session: session,
                boundary: boundary,
                offerReceivedHostNs: DebugHostClock.nowNs()
            )
            #else
            pendingTickets[ticket] = PendingTicketMetadata(linkID: id, session: session, boundary: boundary)
            #endif
            diagnostics.record(
                monotonicMs: nowMs,
                category: "connect",
                detail: "link=\(diagnostics.alias(for: id)) offer_received bytes=\(sdp.count)"
            )
        case let .cancelled(id, ticket):
            pendingTickets.removeValue(forKey: ticket)
            diagnostics.record(
                monotonicMs: nowMs,
                category: "connect",
                detail: "link=\(diagnostics.alias(for: id)) ticket_cancelled"
            )
        case let .replied(id, ticket, result):
            pendingTickets.removeValue(forKey: ticket)
            let ok = (try? result.get()) != nil
            diagnostics.record(
                monotonicMs: nowMs,
                category: "connect",
                detail: "link=\(diagnostics.alias(for: id)) replied ok=\(ok)"
            )
        case let .output(token, state):
            if token == machine.state.outputToken {
                currentOutputRunning = (state == .running)
                #if DEBUG
                let nowHost = DebugHostClock.nowNs()
                if state == .running {
                    if let targetID = currentRoutedLinkID ?? machine.state.active?.id ?? machine.state.staged?.id,
                       var t = debugStageTimingsByLink[targetID],
                       t.outputRunningHostNs == nil
                    {
                        t.outputRunningHostNs = nowHost
                        debugStageTimingsByLink[targetID] = t
                    }
                } else if state == .stopped {
                    debugRevokeTiming.lastOutputStoppedHostNs = nowHost
                }
                #endif
                diagnostics.observeRouteAndOutputCounts(
                    routes: router.activeRouteCount,
                    outputs: output.runningOutputUnitCount
                )
            }
            diagnostics.record(monotonicMs: nowMs, category: "output", detail: "token=\(token) state=\(DiagnosticsSanitizer.outputStateName(state))")
        case .deviceReturned:
            diagnostics.record(monotonicMs: nowMs, category: "output", detail: "device_returned")
        case let .blackHolePresent(present):
            diagnostics.record(monotonicMs: nowMs, category: "output", detail: "blackhole_present=\(present)")
        case let .listener(token, state, invalidLinks):
            diagnostics.record(monotonicMs: nowMs, category: "listener", detail: "token=\(token) state=\(DiagnosticsSanitizer.listenerStateName(state)) invalid=\(invalidLinks.count)")
        case let .credential(active):
            diagnostics.record(monotonicMs: nowMs, category: "credential", detail: "present=\(active != nil)")
        case .storeFailed:
            diagnostics.record(monotonicMs: nowMs, category: "store", detail: "store_failed")
        case .pathChanged:
            diagnostics.record(monotonicMs: nowMs, category: "connect", detail: "path_changed")
        case let .requestMute(muted):
            diagnostics.record(monotonicMs: nowMs, category: "mute", detail: "request muted=\(muted)")
        default:
            break
        }
    }

    private func commitAnswerSynchronously(
        epoch: UInt64,
        linkID: UUID,
        ticket: UUID,
        revision: UUID,
        sdp: Data
    ) -> AnswerCommitDecision {
        performOnRunnerSync {
            guard !self.isShutDown else {
                return .refuse(reply: .close, failure: .cancelled)
            }
            let nowMs = self.clock.nowMs()

            // Reserve `ticket` BEFORE draining due alarms so a due `.answer`
            // alarm firing right at commit start captures its real `.internalError` refusal for this
            // synchronous transaction instead of dispatching a second asynchronous `signaling.reject`.
            self.pendingTickets.removeValue(forKey: ticket)
            self.reservedCommitTicket = ticket
            self.capturedCommitDecision = nil
            defer {
                self.reservedCommitTicket = nil
                self.capturedCommitDecision = nil
            }

            self.drainAndExecuteDueAlarmsLocked(nowMs: nowMs)

            let event: Event = .link(
                epoch: epoch,
                id: linkID,
                .answerReady(ticket: ticket, revision: revision, .success(sdp))
            )
            let effects = self.machine.step(event, nowMs: nowMs, newID: self.newID)
            for effect in effects {
                self.executeEffectLocked(effect, nowMs: nowMs)
            }

            let decision = self.capturedCommitDecision ?? .refuse(reply: .close, failure: .cancelled)
            #if DEBUG
            if case .commit = decision,
               var t = self.debugStageTimingsByLink[linkID],
               t.answerCommittedHostNs == nil
            {
                t.answerCommittedHostNs = DebugHostClock.nowNs()
                self.debugStageTimingsByLink[linkID] = t
            }
            #endif

            self.logStateChangesLocked(nowMs: nowMs)
            self.publishSnapshotLocked(nowMs: nowMs)
            let decisionName: String
            switch decision {
            case .commit:
                decisionName = "commit"
            case .refuse(_, let failure):
                decisionName = "refuse(\(DiagnosticsSanitizer.signalFailureName(failure)))"
            }
            self.diagnostics.record(
                monotonicMs: nowMs,
                category: "connect",
                detail: "link=\(self.diagnostics.alias(for: linkID)) answer_commit decision=\(decisionName)"
            )
            return decision
        }
    }

    private func executeEffectLocked(_ effect: Effect, nowMs: UInt64) {
        switch effect {
        case let .listen(token, port):
            var boundaries: [UUID: LinkBoundary] = [:]
            if let active = machine.state.active, let b = active.boundary {
                boundaries[active.id] = b
            }
            if let staged = machine.state.staged, let b = staged.boundary {
                boundaries[staged.id] = b
            }
            let priorsToCancel = commandState.withLock { s -> [Task<Void, Never>] in
                if !s.invalidated && token > s.latestListenToken {
                    s.latestListenToken = token
                }
                if port == nil {
                    return s.cancelAndClearListenTasks()
                }
                return []
            }
            for prior in priorsToCancel {
                prior.cancel()
            }
            commandContinuation?.yield(.listen(token: token, port: port, boundaries: boundaries))

        case .cancelPairing:
            commandContinuation?.yield(.cancelPairing)

        case let .output(token, run):
            if token > lastIssuedOutputToken {
                lastIssuedOutputToken = token
            }
            if !run {
                currentOutputRunning = false
                #if DEBUG
                debugRevokeTiming.lastOutputStopRequestedHostNs = DebugHostClock.nowNs()
                #endif
            }
            diagnostics.record(monotonicMs: nowMs, category: "output", detail: "cmd token=\(token) run=\(run)")
            output.setRunning(run, token: token)
            diagnostics.observeRouteAndOutputCounts(
                routes: router.activeRouteCount,
                outputs: output.runningOutputUnitCount
            )

        case let .route(from, to):
            let result: RouteResult
            if let toID = to {
                if let targetLink = links[toID]?.rtcLink {
                    result = router.route(to: targetLink)
                } else {
                    result = .failed
                }
            } else {
                result = router.route(to: nil)
            }
            if let toID = to {
                if result == .switched {
                    currentRoutedLinkID = toID
                } else {
                    let failedEpoch = links[toID]?.epoch ?? machine.state.epoch
                    disposeLinkLocked(id: toID, reason: .unavailable)
                    send(.link(epoch: failedEpoch, id: toID, .closed(.unavailable)))
                }
            } else if result == .cleared {
                currentRoutedLinkID = nil
            }
            #if DEBUG
            let nowHost = DebugHostClock.nowNs()
            if let toID = to, result == .switched {
                if var t = debugStageTimingsByLink[toID] {
                    // Record `outputAlreadyRunningAtRoute` explicitly rather than
                    // copying a route timestamp into `outputRunningHostNs`.
                    if currentOutputRunning && t.outputRunningHostNs == nil {
                        t.outputAlreadyRunningAtRoute = true
                    }
                    debugStageTimingsByLink[toID] = t
                }
            } else if to == nil {
                debugRevokeTiming.lastRouteDetachedHostNs = nowHost
            }
            #endif
            diagnostics.observeRouteAndOutputCounts(
                routes: router.activeRouteCount,
                outputs: output.runningOutputUnitCount
            )
            diagnostics.record(
                monotonicMs: nowMs,
                category: "route",
                detail: "from=\(diagnostics.alias(forOptional: from) ?? "none") to=\(diagnostics.alias(forOptional: to) ?? "none") result=\(result) activeRoutes=\(router.activeRouteCount)"
            )

        case let .reply(id, ticket, reply):
            // If `ticket` is reserved by the active synchronous commit
            // transaction, capture the first matching reply as the commit decision and suppress
            // any asynchronous `signaling.reject` call.
            if reservedCommitTicket == ticket {
                if capturedCommitDecision == nil {
                    switch reply {
                    case .answer:
                        capturedCommitDecision = .commit
                    default:
                        let nonAnswer = NonAnswerReply(reply) ?? .close
                        capturedCommitDecision = .refuse(reply: nonAnswer, failure: Self.signalFailure(for: nonAnswer))
                    }
                }
                return
            }
            // Consume ticket on first terminal operation; avoids unbounded consumed-ticket history.
            guard let pending = pendingTickets.removeValue(forKey: ticket) else { return }
            guard let nonAnswer = NonAnswerReply(reply) else {
                diagnostics.record(
                    monotonicMs: nowMs,
                    category: "connect",
                    detail: "link=\(diagnostics.alias(for: id)) unexpected_async_answer_reply"
                )
                return
            }
            let signaling = self.signaling
            let session = pending.session
            Task {
                _ = await signaling.reject(linkID: id, ticket: ticket, session: session, reply: nonAnswer)
            }

        case let .arm(epoch, alarm):
            alarmScheduler.arm(epoch: epoch, alarm: alarm) { [weak self] in
                self?.wakeForDueAlarms()
            }

        case let .cancel(epoch, alarm):
            alarmScheduler.cancel(epoch: epoch, alarm: alarm)

        case let .link(epoch, id, linkEffect):
            executeLinkEffectLocked(epoch: epoch, id: id, effect: linkEffect, nowMs: nowMs)

        case let .notify(message):
            diagnostics.record(monotonicMs: nowMs, category: "notify", detail: message)

        case .requestPermission, .checkPermissionStatus, .applySettings, .start, .stop, .retryCapture, .mute, .remoteMuteRequest:
            break
        }
    }

    private func executeLinkEffectLocked(
        epoch: UInt64,
        id: UUID,
        effect: LinkEffect,
        nowMs: UInt64
    ) {
        let linkAlias = diagnostics.alias(for: id)
        switch effect {
        case let .create(boundary):
            diagnostics.record(monotonicMs: nowMs, category: "connect", detail: "link=\(linkAlias) create")
            do {
                let rtcLink = try rtcFactory.makeReceiverLink(id: id, boundary: boundary)
                rtcLink.onEvent = { [weak self] linkEvent in
                    guard let self else { return }
                    self.runnerQueue.async {
                        guard !self.isShutDown, let current = self.links[id], current.epoch == epoch else { return }
                        #if DEBUG
                        if var t = self.debugStageTimingsByLink[id] {
                            switch linkEvent {
                            case .transport(let ice, let dtls, let selected) where ice && dtls && selected != nil:
                                if t.verifiedHostNs == nil { t.verifiedHostNs = DebugHostClock.nowNs() }
                            case .channelOpen:
                                if t.channelOpenHostNs == nil { t.channelOpenHostNs = DebugHostClock.nowNs() }
                            case .packets(let count) where count > 0:
                                if t.firstVerifiedPacketsEventHostNs == nil { t.firstVerifiedPacketsEventHostNs = DebugHostClock.nowNs() }
                            default:
                                break
                            }
                            self.debugStageTimingsByLink[id] = t
                        }
                        if self.debugSeveredLinks.contains(id) {
                            switch linkEvent {
                            case .packets, .control:
                                return
                            default:
                                break
                            }
                        }
                        #endif
                        switch linkEvent {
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
                        self.processEventOnQueue(.link(epoch: epoch, id: id, linkEvent))
                    }
                }
                let pendingMeta = pendingTickets.values.first(where: { $0.linkID == id })
                let session = links[id]?.session
                    ?? pendingMeta?.session
                    ?? machine.state.staged?.session
                    ?? machine.state.active?.session
                    ?? UUID()
                var entry = links[id] ?? ActiveLinkEntry(epoch: epoch, id: id, session: session, boundary: boundary)
                entry.rtcLink = rtcLink
                links[id] = entry
                #if DEBUG
                if debugStageTimingsByLink[id] == nil {
                    var timing = ReceiverStageTimingSnapshot(linkID: id, sessionID: session)
                    timing.offerReceivedHostNs = pendingMeta?.offerReceivedHostNs ?? DebugHostClock.nowNs()
                    debugStageTimingsByLink[id] = timing
                }
                #endif
                send(.link(epoch: epoch, id: id, .created(.success(()))))
            } catch let failure as SignalFailure {
                diagnostics.record(monotonicMs: nowMs, category: "connect", detail: "link=\(linkAlias) create_failed \(DiagnosticsSanitizer.signalFailureName(failure))")
                send(.link(epoch: epoch, id: id, .created(.failure(failure))))
            } catch {
                diagnostics.record(monotonicMs: nowMs, category: "connect", detail: "link=\(linkAlias) create_failed internal")
                send(.link(epoch: epoch, id: id, .created(.failure(.internalError))))
            }

        case let .answer(ticket, revision, offer):
            guard var entry = links[id], entry.epoch == epoch, let rtcLink = entry.rtcLink else {
                send(.link(epoch: epoch, id: id, .answerReady(ticket: ticket, revision: revision, .failure(.cancelled))))
                return
            }
            let session = entry.session
            let signaling = self.signaling
            diagnostics.record(monotonicMs: nowMs, category: "connect", detail: "link=\(linkAlias) prepare_answer")
            let task = Task { [weak self] in
                let answerResult = await rtcLink.acceptOfferAndPrepareAnswer(offer)
                guard let self else { return }
                switch answerResult {
                case .failure(let err):
                    self.send(.link(epoch: epoch, id: id, .answerReady(ticket: ticket, revision: revision, .failure(err))))

                case .success(let answerSDP):
                    let commitRan = OSAllocatedUnfairLock(initialState: false)
                    let replyResult = await signaling.commitAnswer(
                        linkID: id,
                        ticket: ticket,
                        session: session,
                        sdp: answerSDP
                    ) { [weak self] context in
                        commitRan.withLock { $0 = true }
                        guard let self else {
                            return .refuse(reply: .close, failure: .cancelled)
                        }
                        return self.commitAnswerSynchronously(
                            epoch: epoch,
                            linkID: id,
                            ticket: ticket,
                            revision: context.revision,
                            sdp: answerSDP
                        )
                    }
                    let didCommitRun = commitRan.withLock { $0 }
                    if !didCommitRun {
                        let failure: SignalFailure
                        if case .failure(let err) = replyResult {
                            failure = err
                        } else {
                            failure = .cancelled
                        }
                        self.runnerQueue.async {
                            guard !self.isShutDown else { return }
                            self.pendingTickets.removeValue(forKey: ticket)
                            let rev: UUID? = (failure == .notRecognised) ? nil : revision
                            self.processEventOnQueue(
                                .link(epoch: epoch, id: id, .answerReady(ticket: ticket, revision: rev, .failure(failure)))
                            )
                        }
                    }
                }
            }
            entry.workTasks.append(task)
            links[id] = entry

        case let .send(control):
            guard let entry = links[id], entry.epoch == epoch, let rtcLink = entry.rtcLink else { return }
            #if DEBUG
            if debugSeveredLinks.contains(id) {
                return
            }
            #endif
            _ = rtcLink.sendControl(control)

        case .recheckBoundary:
            guard let entry = links[id], entry.epoch == epoch else { return }
            entry.rtcLink?.recheckBoundary()

        case .close:
            disposeLinkLocked(id: id, reason: .cancelled)
            diagnostics.record(monotonicMs: nowMs, category: "connect", detail: "link=\(linkAlias) close")

        case .open, .prepare, .negotiate, .applyAnswer, .gate:
            break
        }
    }

    private func disposeLinkLocked(id: UUID, reason: SignalFailure) {
        #if DEBUG
        debugSeveredLinks.remove(id)
        if var completed = debugStageTimingsByLink.removeValue(forKey: id) {
            if completed.firstNonSilentPullHostNs == nil,
               let gen = completed.routeGeneration,
               let probe = analyzer?.debugObserver as? DebugOutputAudioProbe
            {
                completed.firstNonSilentPullHostNs = probe.firstNonSilentHostNs(forRouteGeneration: gen)
            }
            debugRecentStageTimings.append(completed)
            if debugRecentStageTimings.count > 40 {
                debugRecentStageTimings.removeFirst(debugRecentStageTimings.count - 40)
            }
        }
        #endif
        pendingTickets = pendingTickets.filter { $0.value.linkID != id }
        guard let removed = links.removeValue(forKey: id) else { return }
        for task in removed.workTasks {
            task.cancel()
        }
        if currentRoutedLinkID == id {
            _ = router.route(to: nil)
            currentRoutedLinkID = nil
            #if DEBUG
            debugRevokeTiming.lastRouteDetachedHostNs = DebugHostClock.nowNs()
            #endif
        }
        if let rtcLink = removed.rtcLink {
            rtcLink.onEvent = nil
            teardownQueue.async {
                rtcLink.close(reason: reason)
            }
        }
    }

    // MARK: -, 5 & 8: 250 ms Muted-Audio Contradiction Guard (Off-Main Runner Queue)

    private static let mutedAudioWatchPollIntervalMs: UInt64 = 80

    private var shouldMonitorMutedAudioContradictionLocked: Bool {
        guard !isShutDown,
              !machine.state.asleep,
              let active = machine.state.active,
              active.phase == .receiving,
              active.muted,
              machine.state.output == .running
        else { return false }
        let verifiedStateSeq = machine.activeLastVerifiedStateSeq
        if let contradicted = contradictedMutedSnapshot,
           contradicted.linkID == active.id,
           verifiedStateSeq <= contradicted.stateSeq
        {
            return false
        }
        return true
    }

    private func cancelMutedAudioCheckTimerLocked() {
        mutedAudioCheckTimer?.cancel()
        mutedAudioCheckTimer = nil
        mutedAudioCheckTimerIntervalMs = 0
    }

    private func reconcileMutedAudioMonitorLocked(nowMs: UInt64) {
        guard shouldMonitorMutedAudioContradictionLocked else {
            cancelMutedAudioCheckTimerLocked()
            return
        }
        _ = evaluateMutedAudioContradictionLocked(nowMs: nowMs)
        if shouldMonitorMutedAudioContradictionLocked && mutedAudioCheckTimer == nil {
            armMutedAudioRepeatingMonitorLocked(intervalMs: Self.mutedAudioWatchPollIntervalMs)
        }
    }

    private func armMutedAudioRepeatingMonitorLocked(intervalMs: UInt64) {
        let clampedMs = max(5, intervalMs)
        if mutedAudioCheckTimer != nil && mutedAudioCheckTimerIntervalMs == clampedMs {
            return
        }
        cancelMutedAudioCheckTimerLocked()
        let timer = DispatchSource.makeTimerSource(queue: runnerQueue)
        timer.schedule(
            deadline: .now() + .milliseconds(Int(clamping: clampedMs)),
            repeating: .milliseconds(Int(clamping: clampedMs)),
            leeway: .milliseconds(min(10, Int(clamping: clampedMs / 2)))
        )
        timer.setEventHandler { [weak self] in
            guard let self, !self.isShutDown else { return }
            guard self.shouldMonitorMutedAudioContradictionLocked else {
                self.cancelMutedAudioCheckTimerLocked()
                return
            }
            let nowMs = self.clock.nowMs()
            let becameContradicted = self.evaluateMutedAudioContradictionLocked(nowMs: nowMs)
            if becameContradicted {
                self.publishSnapshotLocked(nowMs: nowMs)
            }
            #if DEBUG
            self.debugMutedAudioMonitorTicks.withLock { $0 += 1 }
            #endif
        }
        mutedAudioCheckTimer = timer
        mutedAudioCheckTimerIntervalMs = clampedMs
        timer.resume()
    }

    private func armMutedAudioOneShotCheckLocked(delayMs: UInt64) {
        cancelMutedAudioCheckTimerLocked()
        let clampedMs = max(5, delayMs)
        let timer = DispatchSource.makeTimerSource(queue: runnerQueue)
        timer.schedule(deadline: .now() + .milliseconds(Int(clamping: clampedMs)), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            guard let self, !self.isShutDown else { return }
            self.cancelMutedAudioCheckTimerLocked()
            let nowMs = self.clock.nowMs()
            let becameContradicted = self.evaluateMutedAudioContradictionLocked(nowMs: nowMs)
            if becameContradicted {
                self.publishSnapshotLocked(nowMs: nowMs)
            } else if self.shouldMonitorMutedAudioContradictionLocked && self.mutedAudioCheckTimer == nil {
                self.armMutedAudioRepeatingMonitorLocked(intervalMs: Self.mutedAudioWatchPollIntervalMs)
            }
            #if DEBUG
            self.debugMutedAudioMonitorTicks.withLock { $0 += 1 }
            #endif
        }
        mutedAudioCheckTimer = timer
        mutedAudioCheckTimerIntervalMs = 0
        timer.resume()
    }

    private func evaluateMutedAudioContradictionLocked(nowMs: UInt64) -> Bool {
        guard !machine.state.asleep,
              let active = machine.state.active,
              active.phase == .receiving,
              active.muted,
              machine.state.output == .running
        else {
            fallbackNonSilentSinceMs = nil
            cancelMutedAudioCheckTimerLocked()
            return false
        }

        let verifiedStateSeq = machine.activeLastVerifiedStateSeq
        if let contradicted = contradictedMutedSnapshot,
           contradicted.linkID == active.id,
           verifiedStateSeq <= contradicted.stateSeq
        {
            cancelMutedAudioCheckTimerLocked()
            return true
        }

        let currentLevel = analyzer?.fastLevelDBFS ?? output.levelDBFS
        let isNonSilentNow = currentLevel.isFinite && currentLevel > IslandWaveEngine.silenceFloorDBFS
        guard isNonSilentNow else {
            fallbackNonSilentSinceMs = nil
            if shouldMonitorMutedAudioContradictionLocked && mutedAudioCheckTimerIntervalMs != Self.mutedAudioWatchPollIntervalMs {
                armMutedAudioRepeatingMonitorLocked(intervalMs: Self.mutedAudioWatchPollIntervalMs)
            }
            return false
        }

        let audioStartMs: UInt64
        if let analyzerStart = analyzer?.nonSilentAudioRunStartMs {
            audioStartMs = analyzerStart
        } else {
            if fallbackNonSilentSinceMs == nil {
                fallbackNonSilentSinceMs = nowMs
            }
            audioStartMs = fallbackNonSilentSinceMs!
        }

        let muteStartMs = (mutedConfirmedAt?.linkID == active.id) ? mutedConfirmedAt!.sinceMs : nowMs
        let overlapStartMs = max(muteStartMs, audioStartMs)
        let elapsedMs = nowMs >= overlapStartMs ? (nowMs - overlapStartMs) : 0
        if elapsedMs >= Timing.receiverMutedAudioGraceMs {
            contradictedMutedSnapshot = (linkID: active.id, stateSeq: verifiedStateSeq)
            cancelMutedAudioCheckTimerLocked()
            return true
        }

        // Schedule a precise one-shot re-check at `overlapStartMs + 250 ms` so we never exceed 250 ms.
        let remainingMs = Timing.receiverMutedAudioGraceMs - elapsedMs
        if mutedAudioCheckTimer == nil || mutedAudioCheckTimerIntervalMs == Self.mutedAudioWatchPollIntervalMs {
            armMutedAudioOneShotCheckLocked(delayMs: remainingMs)
        }
        return false
    }

    private func isMuteStateUnknownLocked(nowMs: UInt64) -> Bool {
        if machine.isMuteStateUnknown(at: nowMs) {
            return true
        }
        return evaluateMutedAudioContradictionLocked(nowMs: nowMs)
    }

    // MARK: - Telemetry & Snapshot Building

    private func buildTelemetryLocked(muteUnknown: Bool? = nil) -> AudioLinkTelemetry {
        guard let active = machine.state.active,
              let rtcLink = links[active.id]?.rtcLink
        else {
            rttFreshnessTracker.reset()
            return .empty
        }
        let nowMs = clock.nowMs()
        let effectiveMuteUnknown = muteUnknown ?? isMuteStateUnknownLocked(nowMs: nowMs)
        let stats = rtcLink.lastStatistics
        let freshness = rttFreshnessTracker.observe(linkID: active.id, stats: stats, nowMs: nowMs)
        let lossPercent: Double?
        if let inbound = stats?.inboundAudio {
            let received = Double(inbound.packetsReceived)
            let lost = max(0.0, Double(inbound.packetsLost))
            let total = received + lost
            lossPercent = total > 0 ? min(100.0, (lost / total) * 100.0) : 0.0
        } else {
            lossPercent = nil
        }
        let level: Double?
        if active.phase == .receiving && (!active.muted || effectiveMuteUnknown) && machine.state.output == .running {
            // Strictly lock-free atomic level read — also active while Mute unknown
            // so both the island waves and menu bar meter show the real arriving sound.
            let analyzed = analyzer?.fastLevelDBFS ?? output.levelDBFS
            level = Double(analyzed)
        } else {
            level = nil
        }
        return AudioLinkTelemetry(
            levelDBFS: level,
            roundTripMs: stats?.roundTripTimeMs,
            roundTripStale: freshness.isOld,
            jitterMs: stats?.jitterMs,
            packetLossPercent: lossPercent
        )
    }

    #if DEBUG
    func debugObserveRTTFreshnessLocked(linkID: UUID, stats: RTCStatisticsSnapshot?) -> (isOld: Bool, responseAgeMs: UInt64?) {
        rttFreshnessTracker.observe(linkID: linkID, stats: stats, nowMs: clock.nowMs())
    }
    #endif

    private func buildSnapshotLocked(nowMs: UInt64) -> ReceiverRunnerSnapshot {
        snapshotGeneration &+= 1
        let remoteAddr = machine.state.active?.boundary?.remoteAddress ?? machine.state.staged?.boundary?.remoteAddress
        let muteUnknown = isMuteStateUnknownLocked(nowMs: nowMs)
        return ReceiverRunnerSnapshot(
            generation: snapshotGeneration,
            machine: machine,
            nowMs: nowMs,
            telemetry: buildTelemetryLocked(muteUnknown: muteUnknown),
            activeRemoteAddress: remoteAddr,
            activeRouteCount: router.activeRouteCount,
            activeOutputCount: output.runningOutputUnitCount,
            isMuteStateUnknown: muteUnknown,
            versionMismatch: versionMismatchDetected
        )
    }

    private func publishSnapshotLocked(nowMs: UInt64) {
        guard let observer = onSnapshot else { return }
        observer(buildSnapshotLocked(nowMs: nowMs))
    }

    private func logStateChangesLocked(nowMs: UInt64) {
        let summary = "listener=\(DiagnosticsSanitizer.listenerStateName(machine.state.listener)) output=\(DiagnosticsSanitizer.outputStateName(machine.state.output)) active=\(machine.state.active?.phase.descriptionForDiag ?? "none") staged=\(machine.state.staged?.phase.descriptionForDiag ?? "none") routed=\(diagnostics.alias(forOptional: machine.routedLinkID) ?? "none") delayed=\(machine.isControlDelayed) muted=\(machine.state.active?.muted ?? false) mutePending=\(machine.pendingMuteRequest != nil)"
        if summary != lastLoggedSummary {
            lastLoggedSummary = summary
            diagnostics.record(monotonicMs: nowMs, category: "state", detail: summary)
        }
    }

    private static func signalFailure(for reply: NonAnswerReply) -> SignalFailure {
        switch reply {
        case .busy: return .busy
        case .noCandidate: return .noCandidate
        case .internalError: return .internalError
        case .notRecognised: return .notRecognised
        case .close: return .cancelled
        }
    }
}

extension Slot.Phase {
    var descriptionForDiag: String {
        switch self {
        case .opening: return "opening"
        case .creating: return "creating"
        case .preparing: return "preparing"
        case .negotiating: return "negotiating"
        case .applying: return "applying"
        case .answering: return "answering"
        case .verifying: return "verifying"
        case .receiving: return "receiving"
        case .paused: return "paused"
        case .stalled: return "stalled"
        }
    }
}
