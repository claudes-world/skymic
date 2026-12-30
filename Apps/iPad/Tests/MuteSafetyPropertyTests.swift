// SPDX-License-Identifier: MIT
import Foundation
import MicCapture
import MicLinkCore
import MicLinkRTC
import MicLinkSignaling
import XCTest
@testable import MicLink

// MARK: - Deterministic Zero-Queue Infrastructure for 100,000-Sequence Property Testing

private struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(upperBound: Int) -> Int {
        Int(next() % UInt64(upperBound))
    }

    mutating func nextBool(percentTrue: Int = 50) -> Bool {
        nextInt(upperBound: 100) < percentTrue
    }
}

private final class PropertyClock: MonotonicClock, @unchecked Sendable {
    var currentNs: UInt64 = 10_000_000_000

    func nowNs() -> UInt64 { currentNs }
    func nowMs() -> UInt64 { currentNs / 1_000_000 }

    func advanceMs(_ deltaMs: UInt64) {
        currentNs &+= deltaMs * 1_000_000
    }
}

private final class PropertyAlarmScheduler: AlarmScheduling, @unchecked Sendable {
    private var entries: [ScheduledAlarm: @Sendable () -> Void] = [:]

    func arm(epoch: UInt64, alarm: Alarm, onWake: @escaping @Sendable () -> Void) {
        entries[ScheduledAlarm(epoch: epoch, alarm: alarm)] = onWake
    }

    func cancel(epoch: UInt64, alarm: Alarm) {
        entries.removeValue(forKey: ScheduledAlarm(epoch: epoch, alarm: alarm))
    }

    func drainDueAlarms(nowMs: UInt64) -> [ScheduledAlarm] {
        let due = entries.keys
            .filter { $0.alarm.dueMs <= nowMs }
            .sorted { lhs, rhs in
                if lhs.alarm.dueMs != rhs.alarm.dueMs { return lhs.alarm.dueMs < rhs.alarm.dueMs }
                if lhs.alarm.token != rhs.alarm.token { return lhs.alarm.token < rhs.alarm.token }
                return lhs.epoch < rhs.epoch
            }
        for key in due {
            entries.removeValue(forKey: key)
        }
        return due
    }

    func cancelAll() {
        entries.removeAll()
    }
}

private final class InMemoryMuteStateStore: MuteStatePersisting, @unchecked Sendable {
    var state: PersistedMuteState = PersistedMuteState(muted: false, requiresTwoTapUnmute: false)

    func load() -> PersistedMuteState {
        state
    }

    func save(muted: Bool, requiresTwoTapUnmute: Bool) {
        state = PersistedMuteState(muted: muted, requiresTwoTapUnmute: requiresTwoTapUnmute)
    }
}

/// Process-scoped proxy over the shared backing store. Setting `isAlive = false` simulates abrupt
/// process death (`SIGKILL`), ensuring `deinit` / `shutdown()` on the dead process can NEVER write
/// to disk after the crash instant.
private final class CrashableMuteStateStoreProxy: MuteStatePersisting, @unchecked Sendable {
    private let backing: InMemoryMuteStateStore
    var isAlive: Bool = true

    init(backing: InMemoryMuteStateStore) {
        self.backing = backing
    }

    func load() -> PersistedMuteState {
        backing.load()
    }

    func save(muted: Bool, requiresTwoTapUnmute: Bool) {
        guard isAlive else { return }
        backing.save(muted: muted, requiresTwoTapUnmute: requiresTwoTapUnmute)
    }
}

/// Deterministic manual FIFO executor modeling `SenderEffectRunner.runnerQueue` without creating
/// OS `DispatchQueue`s, supporting arbitrary interleaving, abrupt crash abandonment, and
/// pre/post verification hooks on queued items.
private final class ManualFIFORunnerExecutor: RunnerSerialExecuting, @unchecked Sendable {
    private struct Item {
        let work: @Sendable () -> Void
        var preHook: (() -> Void)?
        var postHook: (() -> Void)?
    }

    private var queue: [Item] = []
    private var head: Int = 0
    private var isExecuting: Bool = false
    private var crashed: Bool = false

    var pendingCount: Int {
        queue.count - head
    }

    func async(_ work: @escaping @Sendable () -> Void) {
        guard !crashed else { return }
        queue.append(Item(work: work, preHook: nil, postHook: nil))
    }

    func attachHooksToLastEnqueued(pre: (() -> Void)? = nil, post: (() -> Void)? = nil) {
        guard queue.count > head else { return }
        let idx = queue.count - 1
        let existingPre = queue[idx].preHook
        let existingPost = queue[idx].postHook
        if let pre {
            queue[idx].preHook = {
                existingPre?()
                pre()
            }
        }
        if let post {
            queue[idx].postHook = {
                existingPost?()
                post()
            }
        }
    }

    /// Simulates abrupt process death: drops all unprocessed queued items and ignores future work
    /// so `deinit` on the crashed process cannot drain the queue.
    func abandonForCrash() {
        crashed = true
        queue.removeAll(keepingCapacity: false)
        head = 0
    }

    func sync<T>(_ work: () -> T) -> T {
        if crashed {
            return work()
        }
        if isExecuting {
            return work()
        }
        drainAll()
        isExecuting = true
        defer { isExecuting = false }
        return work()
    }

    @discardableResult
    func stepOne() -> Bool {
        guard !crashed, head < queue.count else { return false }
        let item = queue[head]
        head += 1
        if head > 64 && head * 2 >= queue.count {
            queue.removeFirst(head)
            head = 0
        }
        let wasExecuting = isExecuting
        isExecuting = true
        item.preHook?()
        item.work()
        item.postHook?()
        isExecuting = wasExecuting
        return true
    }

    func drainAll() {
        while stepOne() {}
    }
}

private final class PropertyCaptureFake: SenderCaptureDriving, @unchecked Sendable {
    var onState: (@MainActor @Sendable (CaptureState) -> Void)?
    var onInterruptionOnset: (@Sendable (UInt64) -> Void)?
    var onCaptureRecovered: (@Sendable (UInt64) -> Void)?
    var muted: Bool = false
    var levelDBFS: Float = -18.0
    var isSimulatorToneEnabled: Bool = true

    private var interruptionGen: UInt64 = 0
    private(set) var isStarted: Bool = false
    private(set) var mutedAtStart: [Bool] = []
    var onStartInvoked: ((Bool) -> Void)?

    func setAppActive(_ active: Bool) {}

    func start(_ settings: CaptureSettings) throws {
        isStarted = true
        mutedAtStart.append(muted)
        onStartInvoked?(muted)
        if let onState {
            MainActor.assumeIsolated {
                onState(.running)
            }
        }
        onCaptureRecovered?(interruptionGen)
    }

    func apply(_ settings: CaptureSettings) {}
    func retryNow() {}

    func stop() {
        isStarted = false
    }

    @MainActor
    func emitState(_ state: CaptureState) {
        onState?(state)
    }

    @discardableResult
    func emitInterruptionOnset() -> UInt64 {
        interruptionGen &+= 1
        onInterruptionOnset?(interruptionGen)
        return interruptionGen
    }

    func emitCaptureRecovered(gen: UInt64? = nil) {
        onCaptureRecovered?(gen ?? interruptionGen)
    }
}

private final class PropertySignalingChannelFake: SyncSenderSignalingChannelHandle, @unchecked Sendable {
    let boundary: LinkBoundary
    private static let answerData = Data("v=0\r\no=- 1 1 IN IP4 100.64.10.1\r\ns=-\r\n".utf8)

    init(boundary: LinkBoundary) {
        self.boundary = boundary
    }

    func negotiate(session: UUID, offerSDP: Data, timeoutMs: UInt64) async -> Result<Data, SignalFailure> {
        .success(Self.answerData)
    }

    func negotiateSync(session: UUID, offerSDP: Data) -> Result<Data, SignalFailure> {
        .success(Self.answerData)
    }

    func close() async {}
    func closeSync() {}
}

private final class PropertySignalingFake: SyncSenderSignalingClientDriving, @unchecked Sendable {
    let boundary: LinkBoundary

    init(boundary: LinkBoundary) {
        self.boundary = boundary
    }

    func openSession(
        peer: PeerRecord,
        localID: DeviceID,
        store: any PairingStore,
        timeoutMs: UInt64,
        handle: SignalingOpenHandle
    ) async -> Result<any SenderSignalingChannelHandle, SignalFailure> {
        .success(PropertySignalingChannelFake(boundary: boundary))
    }

    func openSessionSync(
        peer: PeerRecord,
        localID: DeviceID,
        store: any PairingStore
    ) -> Result<any SenderSignalingChannelHandle, SignalFailure> {
        .success(PropertySignalingChannelFake(boundary: boundary))
    }

    func pair(
        endpoint: PairingEndpoint,
        code: PairingCode,
        localID: DeviceID,
        localName: String,
        store: any PairingStore,
        handle: SignalingOpenHandle
    ) async -> PairingClientResult {
        .failed(.cancelled)
    }
}

private final class PropertyRTCLinkFake: SyncSenderRTCLinkHandle, @unchecked Sendable {
    let id: UUID
    let boundary: LinkBoundary
    var onEvent: (@Sendable (LinkEvent) -> Void)?
    var lastStatistics: RTCStatisticsSnapshot?
    var lastNegotiatedCodec: NegotiatedAudioCodec?

    private static let offerData = Data("v=0\r\no=- 1 1 IN IP4 100.64.10.1\r\ns=-\r\n".utf8)
    private var lastSentStateSeq: UInt64 = 0
    private var nextHealthSeq: UInt64 = 1
    private var nextRx: UInt64 = 20

    init(id: UUID, boundary: LinkBoundary) {
        self.id = id
        self.boundary = boundary
    }

    func prepareOffer() async -> Result<Data, SignalFailure> { .success(Self.offerData) }
    func prepareOfferSync() -> Result<Data, SignalFailure> { .success(Self.offerData) }

    func applyAnswer(_ answerData: Data) async -> Result<Void, SignalFailure> { .success(()) }
    func applyAnswerSync(_ answerData: Data) -> Result<Void, SignalFailure> { .success(()) }

    func setGate(_ open: Bool) {}

    @discardableResult
    func sendControl(_ control: Control) -> Bool {
        if case let .state(seq, _, _, _) = control {
            lastSentStateSeq = max(lastSentStateSeq, seq)
        }
        return true
    }

    func recheckBoundary() {}
    func close(reason: SignalFailure) {}
    func closeSync(reason: SignalFailure) {}

    func bringToActiveAudioPath() {
        onEvent?(.transport(iceConnected: true, dtlsConnected: true, selected: boundary))
        onEvent?(.channelOpen)
        emitFreshHealth()
    }

    func emitFreshHealth() {
        let seq = nextHealthSeq
        nextHealthSeq &+= 1
        let rx = nextRx
        nextRx &+= 25
        onEvent?(.control(.health(seq: seq, ack: lastSentStateSeq, rx: rx, selected: true, output: true)))
    }
}

private final class PropertyRTCLinkFactoryFake: SenderRTCLinkCreating, @unchecked Sendable {
    var latestLink: PropertyRTCLinkFake?

    func makeSenderLink(id: UUID, boundary: LinkBoundary) throws -> any SenderRTCLinkHandle {
        let link = PropertyRTCLinkFake(id: id, boundary: boundary)
        latestLink = link
        return link
    }
}

/// Lightweight MainActor driver wrapping the REAL `FloatingControlStateMachine` with zero UIView/AVKit
/// allocation overhead so 100,000+ full sequences execute against the real production state machine
/// and real `iPadAppComposer` + `SenderEffectRunner` + `SenderMachine`.
@MainActor
private final class HeadlessFloatingControlDriver: FloatingControlDriving {
    private var sm: FloatingControlStateMachine
    private let nowNs: () -> UInt64

    var isEnabled: Bool = false {
        didSet {
            guard isEnabled != oldValue else { return }
            let effects = sm.setEnabled(isEnabled, isSupported: true, nowNs: nowNs())
            execute(effects)
            if isEnabled {
                isAwaitingStopTeardown = false
            } else if sm.pipLifecycle == .active || sm.pipLifecycle == .starting || sm.pipLifecycle == .stopping {
                isAwaitingStopTeardown = true
            } else {
                isAwaitingStopTeardown = false
                let completion = onDisableTeardownCompleted
                onDisableTeardownCompleted = nil
                completion?()
            }
        }
    }

    var isPictureInPictureSupported: Bool { sm.isSupported }
    var isPictureInPicturePossible: Bool { isEnabled && sm.isSupported }
    var windowStatus: FloatingWindowStatus { sm.windowStatus }
    var isWindowOpen: Bool { sm.windowStatus.isOpen }
    var playEligibility: FloatingPlayEligibility { sm.playEligibility(nowNs: nowNs()) }
    var requiresTwoTapUnmute: Bool { sm.requiresTwoTapUnmute }
    var isAudioInterrupted: Bool { sm.isAudioInterrupted }
    private(set) var isAwaitingStopTeardown: Bool = false

    var onRequestMuted: ((Bool) -> Void)?
    var onMuteAction: ((FloatingMuteAction) -> Void)?
    var onWindowStatusChanged: ((FloatingWindowStatus) -> Void)?
    var onRequiresTwoTapUnmuteChanged: ((Bool) -> Void)?
    var onCallback: ((FloatingCallbackRecord) -> Void)?
    var onDisableTeardownCompleted: (() -> Void)?

    private var lastPublishedStatus: FloatingWindowStatus = .disabled
    private var lastPublishedRequiresTwoTap: Bool = false

    init(nowNs: @escaping () -> UInt64) {
        self.sm = FloatingControlStateMachine(isSupported: true)
        self.nowNs = nowNs
    }

    func update(_ input: FloatingControlInput) {
        execute(sm.applyConfirmedInput(input, nowNs: nowNs()))
    }

    func setAppInBackground(_ inBackground: Bool) {
        execute(sm.setAppInBackground(inBackground, nowNs: nowNs()))
    }

    func restorePersistedTwoTapRequirement(_ required: Bool) {
        execute(sm.restorePersistedTwoTapRequirement(required))
    }

    func notifyAudioInterruptionBegan() {
        execute(sm.handleAudioInterruptionBegan(nowNs: nowNs()))
    }

    func notifyAudioInterruptionEnded() {
        execute(sm.handleAudioInterruptionEnded(nowNs: nowNs()))
    }

    func notifyMediaServicesReset() {
        execute(sm.handleMediaServicesReset(nowNs: nowNs()))
    }

    func notifyExternalMute() {
        execute(sm.handleExternalMute(nowNs: nowNs()))
    }

    func openFloatingWindow() {
        simulateOpen(userInitiated: true)
    }

    func closeFloatingWindow() {
        simulateWillStopAndDidStop()
    }

    func simulateOpen(userInitiated: Bool) {
        if userInitiated {
            sm.noteUserInitiatedPiPStart(nowNs: nowNs())
        }
        execute(sm.handlePiPWillStart(nowNs: nowNs()))
        execute(sm.handlePiPDidStart(nowNs: nowNs()))
    }

    func simulateSetPlaying(_ playing: Bool) {
        execute(sm.handlePiPSetPlaying(playing, nowNs: nowNs()))
    }

    func simulateWillStopAndDidStop() {
        execute(sm.handlePiPWillStop(nowNs: nowNs()))
        execute(sm.handlePiPDidStop())
        if isAwaitingStopTeardown {
            isAwaitingStopTeardown = false
            let completion = onDisableTeardownCompleted
            onDisableTeardownCompleted = nil
            completion?()
        }
    }

    func forceCompletePendingTeardown() {
        isAwaitingStopTeardown = false
        onDisableTeardownCompleted = nil
        if sm.pipLifecycle != .inactive {
            _ = sm.handlePiPDidStop()
        }
    }

    func simulateSuspended(_ suspended: Bool) {
        let wasSuspended = sm.isSuspended
        let effects = sm.handlePiPSuspendedChanged(suspended, nowNs: nowNs())
        if suspended != wasSuspended {
            onRequiresTwoTapUnmuteChanged?(true)
        }
        execute(effects)
    }

    func simulatePostOpenGuardExpired() {
        execute(sm.handlePostOpenGuardExpired(nowNs: nowNs()))
    }

    private func execute(_ effects: FloatingStateEffects) {
        if let frame = effects.renderFrame {
            _ = sm.handleFrameEnqueued(frame, nowNs: nowNs())
        }
        if let action = effects.muteAction {
            if let onMuteAction {
                onMuteAction(action)
            } else {
                onRequestMuted?(action.requestedMuted)
            }
        } else if let requestedMuted = effects.requestMuted {
            onRequestMuted?(requestedMuted)
        }
        let currentTwoTap = sm.requiresTwoTapUnmute
        if currentTwoTap != lastPublishedRequiresTwoTap {
            lastPublishedRequiresTwoTap = currentTwoTap
            onRequiresTwoTapUnmuteChanged?(currentTwoTap)
        }
        let currentStatus = sm.windowStatus
        if currentStatus != lastPublishedStatus {
            lastPublishedStatus = currentStatus
            onWindowStatusChanged?(currentStatus)
        }
    }
}

/// Independent ground-truth oracle for all mute-safety and interruption-recovery invariants.
/// Records deliberate intent at input, independently computes two-tap arming eligibility without
/// reading `FloatingControlStateMachine` internals, tracks authoritative `muteOrder` and durable
/// state across both orderly shutdown and abrupt crashes, and tracks missing-end recovery liveness.
private struct MuteSafetyOracle {
    // Authoritative processed runner state (durable on runnerQueue before confirmation goes out).
    var lastDeliberateActionWasMute: Bool = false
    var requiresTwoTap: Bool = false
    var muteOrder: UInt64 = 0
    var interruptionEpoch: UInt64 = 0
    var isAudioInterruptedOrCovered: Bool = false
    var hasExternalAudioInterruption: Bool = false
    var awaitingUnmuteAfterMissingEnd: Bool = false

    // Independent UI / PiP state model (updated ONLY from user inputs & delivered snapshots —
    // never read from `FloatingControlStateMachine` internals!).
    var pipEnabled: Bool = false
    var pipIsOpen: Bool = false
    var pipIsSuspended: Bool = false
    var pipPostOpenGuardUntilNs: UInt64? = nil
    var twoTapArmedAtNs: UInt64? = nil
    var twoTapArmedAtInterruptionEpoch: UInt64 = 0

    var uiSeenEpoch: UInt64 = 0
    var uiSeenWanted: Bool = false
    var uiSeenMuted: Bool = false
    var uiSeenAudioPathActive: Bool = false
    var uiSeenAudioInterrupted: Bool = false
    var uiSeenMuteOrder: UInt64 = 0
    var uiSeenRequiresTwoTap: Bool = false
    var uiSeenCaptureInterruptionGen: UInt64 = 0

    mutating func recordProcessedDeliberateMute() {
        lastDeliberateActionWasMute = true
        muteOrder &+= 1
        twoTapArmedAtNs = nil
    }

    mutating func recordProcessedValidDeliberateUnmute() -> Bool {
        let provedMissingEndLiveness = awaitingUnmuteAfterMissingEnd
        awaitingUnmuteAfterMissingEnd = false
        lastDeliberateActionWasMute = false
        muteOrder &+= 1
        twoTapArmedAtNs = nil
        if !isAudioInterruptedOrCovered {
            requiresTwoTap = false
        }
        return provedMissingEndLiveness
    }

    mutating func recordInterruptionOrCoverBegan(external: Bool) {
        isAudioInterruptedOrCovered = true
        if external {
            hasExternalAudioInterruption = true
        }
        requiresTwoTap = true
        interruptionEpoch &+= 1
        twoTapArmedAtNs = nil
    }

    mutating func recordInterruptionOrCoverEnded(wasMissingEndRecovery: Bool) {
        isAudioInterruptedOrCovered = false
        if wasMissingEndRecovery && hasExternalAudioInterruption {
            awaitingUnmuteAfterMissingEnd = true
        }
        hasExternalAudioInterruption = false
        requiresTwoTap = true
        twoTapArmedAtNs = nil
    }

    mutating func recordMediaReset() {
        isAudioInterruptedOrCovered = false
        hasExternalAudioInterruption = false
        requiresTwoTap = true
        interruptionEpoch &+= 1
        twoTapArmedAtNs = nil
    }

    mutating func recordProcessedPiPSuspensionTwoTap() {
        requiresTwoTap = true
        interruptionEpoch &+= 1
        twoTapArmedAtNs = nil
    }

    mutating func recordPiPOpen(nowNs: UInt64) {
        pipEnabled = true
        pipIsOpen = true
        pipIsSuspended = false
        pipPostOpenGuardUntilNs = nowNs &+ FloatingControlStateMachine.postOpenUnmuteGuardNs
        twoTapArmedAtNs = nil
    }

    mutating func recordPiPClosed(disableOption: Bool) {
        if disableOption {
            pipEnabled = false
        }
        pipIsOpen = false
        pipIsSuspended = false
        pipPostOpenGuardUntilNs = nil
        twoTapArmedAtNs = nil
    }

    mutating func recordStop() {
        twoTapArmedAtNs = nil
        if !hasExternalAudioInterruption {
            isAudioInterruptedOrCovered = false
        }
    }

    mutating func recordNewStartRunning() {
        if hasExternalAudioInterruption {
            hasExternalAudioInterruption = false
            isAudioInterruptedOrCovered = false
            awaitingUnmuteAfterMissingEnd = true
        } else {
            isAudioInterruptedOrCovered = false
        }
    }

    mutating func recordProcessRestart(persisted: PersistedMuteState) {
        lastDeliberateActionWasMute = persisted.muted
        requiresTwoTap = persisted.requiresTwoTapUnmute
        muteOrder = 0
        isAudioInterruptedOrCovered = false
        hasExternalAudioInterruption = false
        awaitingUnmuteAfterMissingEnd = false
        pipEnabled = false
        pipIsOpen = false
        pipIsSuspended = false
        pipPostOpenGuardUntilNs = nil
        twoTapArmedAtNs = nil
        uiSeenEpoch = 0
        uiSeenWanted = false
        uiSeenMuted = persisted.muted
        uiSeenAudioPathActive = false
        uiSeenAudioInterrupted = false
        uiSeenMuteOrder = 0
        uiSeenRequiresTwoTap = persisted.requiresTwoTapUnmute
        uiSeenCaptureInterruptionGen = 0
    }

    mutating func recordDeliveredSnapshot(_ snap: SenderRunnerSnapshot, nowMs: UInt64) {
        let st = snap.machine.state
        let effNow = max(snap.nowMs, nowMs)
        let snapAudioPathActive: Bool
        if st.wanted,
           st.capture == .running,
           let active = st.active,
           active.healthy,
           active.committed,
           active.ice,
           active.dtls,
           let boundary = active.boundary,
           active.selected == boundary,
           active.chosen,
           active.output,
           let lastAudio = active.lastAudio,
           effNow >= lastAudio,
           (effNow - lastAudio) <= Timing.senderSendingIndicatorMaxAudioAgeMs
        {
            snapAudioPathActive = true
        } else {
            snapAudioPathActive = false
        }

        if snap.captureInterruptionGeneration > uiSeenCaptureInterruptionGen {
            uiSeenRequiresTwoTap = true
            twoTapArmedAtNs = nil
        } else if uiSeenAudioInterrupted != snap.isAudioInterrupted {
            uiSeenRequiresTwoTap = true
            twoTapArmedAtNs = nil
        }

        let midSessionPathDropped = uiSeenWanted && uiSeenAudioPathActive && st.wanted && !snapAudioPathActive
        if midSessionPathDropped {
            uiSeenRequiresTwoTap = true
            twoTapArmedAtNs = nil
        }
        if !st.wanted {
            twoTapArmedAtNs = nil
        }
        if uiSeenMuted && !st.muted && !snap.isAudioInterrupted && !midSessionPathDropped {
            uiSeenRequiresTwoTap = false
            twoTapArmedAtNs = nil
        }
        if snap.requiresTwoTapUnmute {
            uiSeenRequiresTwoTap = true
        }

        uiSeenEpoch = st.epoch
        uiSeenWanted = st.wanted
        uiSeenMuted = st.muted
        uiSeenAudioPathActive = snapAudioPathActive
        uiSeenAudioInterrupted = snap.isAudioInterrupted
        uiSeenMuteOrder = snap.muteOrder
        uiSeenCaptureInterruptionGen = snap.captureInterruptionGeneration
    }

    /// Independently determines whether a PiP Play tap at `tapNs` arms two-tap or authorizes an
    /// unmute attempt (still subject to runner-queue epoch, muteOrder, running, and interruption checks).
    mutating func evaluatePiPPlayAtInput(tapNs: UInt64) -> Bool {
        let outsidePostOpen = pipPostOpenGuardUntilNs.map { tapNs >= $0 } ?? true
        let uiAllowsAttempt = pipEnabled
            && pipIsOpen
            && !pipIsSuspended
            && outsidePostOpen
            && uiSeenWanted
            && uiSeenAudioPathActive
            && !uiSeenAudioInterrupted
            && uiSeenMuted

        guard uiAllowsAttempt else { return false }

        if !uiSeenRequiresTwoTap && !requiresTwoTap {
            return true
        }

        if let armedAt = twoTapArmedAtNs,
           twoTapArmedAtInterruptionEpoch == interruptionEpoch,
           tapNs >= armedAt
        {
            let elapsed = tapNs - armedAt
            if elapsed < FloatingControlStateMachine.twoTapMinIntervalNs {
                return false
            }
            if elapsed <= FloatingControlStateMachine.twoTapMaxIntervalNs {
                twoTapArmedAtNs = nil
                return true
            }
            // Expired after 10 s -> re-arms from the beginning.
            twoTapArmedAtNs = tapNs
            twoTapArmedAtInterruptionEpoch = interruptionEpoch
            return false
        }

        // First tap arms two-tap confirmation.
        twoTapArmedAtNs = tapNs
        twoTapArmedAtInterruptionEpoch = interruptionEpoch
        return false
    }
}

// MARK: - 100,000-Sequence Mute-Safety Property Test

final class MuteSafetyPropertyTests: XCTestCase {

    private static let localID = DeviceID(bytes: Array(UInt8(0x01)...UInt8(0x10)))!
    private static let macID = DeviceID(bytes: Array(UInt8(0x21)...UInt8(0x30)))!
    private static let boundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.10.1", index: 11)

    /// Property test over 100,000 randomized event sequences exercising the real `iPadAppComposer`,
    /// real `SenderEffectRunner`, real `SenderMachine`, real `FloatingControlStateMachine`, and
    /// persistence across BOTH orderly `shutdown` + `restart` AND abrupt process death (`SIGKILL`).
    ///
    /// Covers every remaining rule:
    /// 1. Epoch + running session check on unmute from every surface (App, PiP, Dynamic Island)
    /// 2. `expectedMuteOrder` check on runnerQueue directly before unmute within the same epoch
    /// 3. Runner-owned persistence before confirmation + shutdown drain (surviving abrupt crash & orderly stop)
    /// 4. Interruption onset recorded by capture owner even while PiP is off (including cover mute)
    /// 5. Every PiP Pause mutes and Close never unmutes (no 40 ms restoration; Pause + immediate Close stays muted)
    /// 6. External interruption latch cleared by generation-matched capture recovery or new Start without `.ended`
    ///    while preserving the two-tap requirement (safety + liveness)
    /// 7. Independent intent recording at input requiring enqueue + processing, independent arming eligibility.
    @MainActor
    func testMuteNeverUndoneAfterDeliberateMuteAcross100000RandomSequences() throws {
        let sequenceCount = 100_000
        var rng = SplitMix64(seed: 0x534B_594D_4943_0301)
        let sharedPeer = PeerRecord(
            id: Self.macID,
            revision: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
            name: "Mac Studio",
            key: Data(repeating: 0xAB, count: 32),
            endpoint: "100.64.10.1:47611"
        )!
        let sharedStore = InMemoryPairingStore()
        try sharedStore.replaceLocal(sharedPeer)

        let suiteName = "do.claude.skymic.prop.\(UUID().uuidString)"
        let sharedDefaults = UserDefaults(suiteName: suiteName)!
        defer { sharedDefaults.removePersistentDomain(forName: suiteName) }

        final class SharedNoOpDiagSource: CaptureDiagnosticsReadingSource, @unchecked Sendable {
            func readDiagnosticsAsync(_ completion: @escaping @Sendable (CaptureLiveDiagnosticsReading) -> Void) {}
            func setDiagnosticsCallbacksAsync(
                onInterruption: (@MainActor @Sendable (InterruptionEvent) -> Void)?,
                onSessionSnapshot: (@MainActor @Sendable (AudioSessionSnapshot) -> Void)?
            ) {}
        }
        let sharedLinkedDiagnostics = LinkedCaptureDiagnosticsObserver(capture: SharedNoOpDiagSource())
        let sharedDebugState = iPadDebugState()

        enum TraceStep: CustomStringConvertible {
            case start, stop, appMute
            case appUnmute(stopped: Bool, ep: UInt64, order: UInt64)
            case island(muted: Bool, ep: UInt64, order: UInt64?)
            case pipOpt(Bool)
            case pipOpen(user: Bool)
            case pipPause(waitMs: UInt64)
            case pipPlay(ep: UInt64, order: UInt64, twoTap: Bool)
            case pipCloseX(waitMs: UInt64), pipClosePlain
            case pipSuspend(Bool)
            case coverBegan(pipOn: Bool), extIntBegan(pipOn: Bool)
            case intEnded, missingEndCaptureRecovery, missingEndStopStart, mediaReset
            case adv(UInt64)
            case holdSnap(Bool), deliverSnapCoalesce, deliverSnapOne, stepRunner
            case shutdownRestart, abruptCrashRestart, finalShutdown

            var description: String {
                switch self {
                case .start: return "start"
                case .stop: return "stop"
                case .appMute: return "appMute"
                case let .appUnmute(s, e, o): return "appUnmute(stopped=\(s),ep=\(e),ord=\(o))"
                case let .island(m, e, o): return "island(\(m ? "mute" : "unmute"),ep=\(e),ord=\(o.map(String.init) ?? "nil"))"
                case let .pipOpt(v): return "pipOpt(\(v))"
                case let .pipOpen(u): return "pipOpen(user=\(u))"
                case let .pipPause(ms): return "pipPause(+\(ms)ms)"
                case let .pipPlay(e, o, t): return "pipPlay(ep=\(e),ord=\(o),2tap=\(t))"
                case let .pipCloseX(ms): return "pipCloseX(+\(ms)ms)"
                case .pipClosePlain: return "pipClosePlain"
                case let .pipSuspend(v): return "pipSuspend(\(v))"
                case let .coverBegan(p): return "coverBegan(pipOn=\(p))"
                case let .extIntBegan(p): return "extIntBegan(pipOn=\(p))"
                case .intEnded: return "intEnded"
                case .missingEndCaptureRecovery: return "missingEndCaptureRecovery"
                case .missingEndStopStart: return "missingEndStopStart"
                case .mediaReset: return "mediaReset"
                case let .adv(ms): return "adv(\(ms)ms)"
                case let .holdSnap(h): return "holdSnap(\(h))"
                case .deliverSnapCoalesce: return "deliverSnap(coalesce)"
                case .deliverSnapOne: return "deliverSnap(one)"
                case .stepRunner: return "stepRunner"
                case .shutdownRestart: return "shutdown+restart"
                case .abruptCrashRestart: return "abruptCrash+restart"
                case .finalShutdown: return "finalShutdown"
                }
            }
        }

        var totalEventsExecuted = 0
        var totalDeliberateMuteInputs = 0
        var totalDeliberateMuteAcks = 0
        var totalOrderlyRestarts = 0
        var totalAbruptCrashes = 0
        var totalCloseXAfterUnmuted = 0
        var totalPlayAfterStopStale = 0
        var totalStaleMuteOrderIslandUnmutes = 0
        var totalCoverWhilePiPOff = 0
        var totalMissingEndRecoveries = 0
        var totalUnmutesAfterMissingEndNotification = 0
        var totalDelayedSnapshotPlayRaces = 0

        for seq in 0..<sequenceCount {
            let backingMuteStore = InMemoryMuteStateStore()
            let clock = PropertyClock()
            var oracle = MuteSafetyOracle()
            var trace: [TraceStep] = []
            trace.reserveCapacity(32)

            // Per-process mutable handles (replaced on orderly restart or abrupt crash).
            final class SnapshotGateState: @unchecked Sendable {
                var holdSnapshots = false
                var delayedSnapshots: [SenderRunnerSnapshot] = []
                var pendingDeliberateMuteAcks = 0
            }
            let gateState = SnapshotGateState()
            var storeProxy = CrashableMuteStateStoreProxy(backing: backingMuteStore)
            var executor = ManualFIFORunnerExecutor()
            var capture = PropertyCaptureFake()
            var rtcFactory = PropertyRTCLinkFactoryFake()
            var signaling = PropertySignalingFake(boundary: Self.boundary)
            var alarmScheduler = PropertyAlarmScheduler()
            var floatingDriver: HeadlessFloatingControlDriver?
            var staleIslandCandidate: (epoch: UInt64, muteOrder: UInt64)?
            var composer: iPadAppComposer!
            var failed = false

            func isAudioPathActiveNow(_ runner: SenderEffectRunner) -> Bool {
                let st = runner.machine.state
                let nowMs = clock.nowMs()
                guard st.wanted,
                      st.captureStarted,
                      st.capture == .running,
                      let active = st.active,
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

            func checkInvariant(context: String) -> Bool {
                if failed { return false }
                if executor.pendingCount == 0 && gateState.pendingDeliberateMuteAcks != 0 {
                    XCTFail(
                        "UNPROCESSED MUTE seq=\(seq) [\(context)]: pendingDeliberateMuteAcks=\(gateState.pendingDeliberateMuteAcks) with empty queue! trace=\(trace)"
                    )
                    failed = true
                    return false
                }
                guard oracle.lastDeliberateActionWasMute else { return true }
                let st = composer.runner.machine.state
                if !st.muted {
                    XCTFail(
                        "MUTE VIOLATION seq=\(seq) [\(context)]: runner.machine.state.muted == false while last deliberate action was Mute! trace=\(trace)"
                    )
                    failed = true
                    return false
                }
                if st.captureStarted && !capture.muted {
                    XCTFail(
                        "MUTE VIOLATION seq=\(seq) [\(context)]: capture.muted == false while capture started and last deliberate action was Mute! trace=\(trace)"
                    )
                    failed = true
                    return false
                }
                if composer.runner.machine.isSending(at: clock.nowMs()) {
                    XCTFail(
                        "MUTE VIOLATION seq=\(seq) [\(context)]: runner.machine.isSending == true while last deliberate action was Mute! trace=\(trace)"
                    )
                    failed = true
                    return false
                }
                return true
            }

            func deliverSnapshotToComposer(_ snap: SenderRunnerSnapshot) {
                if let prev = staleIslandCandidate, prev.epoch == snap.machine.state.epoch {
                    // Keep older muteOrder for same epoch so Island exercises stale expectedMuteOrder!
                } else if snap.machine.state.wanted {
                    staleIslandCandidate = (snap.machine.state.epoch, snap.muteOrder)
                }
                composer?.applyRunnerSnapshot(snap)
                oracle.recordDeliveredSnapshot(snap, nowMs: clock.nowMs())
            }

            func makeProcessInstance() {
                composer = nil
                storeProxy = CrashableMuteStateStoreProxy(backing: backingMuteStore)
                executor = ManualFIFORunnerExecutor()
                capture = PropertyCaptureFake()
                rtcFactory = PropertyRTCLinkFactoryFake()
                signaling = PropertySignalingFake(boundary: Self.boundary)
                alarmScheduler = PropertyAlarmScheduler()
                floatingDriver = nil
                gateState.holdSnapshots = false
                gateState.delayedSnapshots.removeAll(keepingCapacity: true)
                gateState.pendingDeliberateMuteAcks = 0
                staleIslandCandidate = nil

                let clockRef = clock
                let execRef = executor
                let proxyRef = storeProxy
                let created = iPadAppComposer(
                    localID: Self.localID,
                    localName: "iPad Pro",
                    pairingStore: sharedStore,
                    capture: capture,
                    linkedCaptureDiagnostics: sharedLinkedDiagnostics,
                    signaling: signaling,
                    rtcFactory: rtcFactory,
                    clock: clockRef,
                    alarmScheduler: alarmScheduler,
                    muteStateStore: proxyRef,
                    userDefaults: sharedDefaults,
                    floatingControlDriverFactory: {
                        let drv = HeadlessFloatingControlDriver(nowNs: { clockRef.nowNs() })
                        floatingDriver = drv
                        return drv
                    },
                    isApplicationActive: { true },
                    installSystemMonitors: false,
                    startRefreshTimer: false,
                    prebuiltDebugState: sharedDebugState,
                    runnerExecutor: execRef,
                    initialPeerForTesting: sharedPeer,
                    snapshotObserverInterceptor: { _ in
                        return { snap in
                            guard proxyRef.isAlive else { return }
                            if gateState.holdSnapshots {
                                gateState.delayedSnapshots.append(snap)
                            } else {
                                MainActor.assumeIsolated {
                                    deliverSnapshotToComposer(snap)
                                }
                            }
                        }
                    }
                )
                composer = created
                capture.onStartInvoked = { mutedAtStart in
                    if oracle.lastDeliberateActionWasMute && !mutedAtStart {
                        XCTFail(
                            "MUTE VIOLATION seq=\(seq) [capture.start]: capture started UNMUTED while last deliberate action was Mute! trace=\(trace)"
                        )
                        failed = true
                    }
                }
                executor.drainAll()

                // invariant: relaunch MUST NEVER start sending by itself without Start.
                if composer.runner.machine.state.wanted
                    || composer.runner.machine.isSending(at: clock.nowMs())
                    || capture.isStarted
                {
                    XCTFail("AUTO-START VIOLATION seq=\(seq): process started sending on relaunch without Start! trace=\(trace)")
                    failed = true
                }
                let persisted = backingMuteStore.load()
                if composer.model.muted != persisted.muted {
                    XCTFail("RELAUNCH STATE VIOLATION seq=\(seq): visible muted=\(composer.model.muted) != persisted=\(persisted.muted)! trace=\(trace)")
                    failed = true
                }
            }

            func flushSnapshots(coalescedOnly: Bool) {
                guard !gateState.delayedSnapshots.isEmpty else { return }
                if coalescedOnly {
                    let latest = gateState.delayedSnapshots.removeLast()
                    gateState.delayedSnapshots.removeAll(keepingCapacity: true)
                    deliverSnapshotToComposer(latest)
                } else {
                    let next = gateState.delayedSnapshots.removeFirst()
                    deliverSnapshotToComposer(next)
                }
            }

            func bringActiveLinkReadyIfStarted() {
                executor.drainAll()
                if let link = rtcFactory.latestLink,
                   composer.runner.machine.state.wanted,
                   composer.runner.machine.state.capture == .running,
                   let staged = composer.runner.machine.state.staged,
                   staged.id == link.id,
                   staged.committed
                {
                    link.bringToActiveAudioPath()
                    executor.drainAll()
                }
            }

            /// Records a deliberate Mute intent at input and REQUIRES that production enqueued and
            /// processes it.
            func performRequiredDeliberateMuteInput(label: String, action: () -> Void) -> Bool {
                totalDeliberateMuteInputs += 1
                oracle.twoTapArmedAtNs = nil
                let prevPending = executor.pendingCount
                action()
                guard executor.pendingCount > prevPending else {
                    XCTFail("DROPPED MUTE seq=\(seq) [\(label)]: deliberate Mute did not enqueue runner work! trace=\(trace)")
                    failed = true
                    return false
                }
                gateState.pendingDeliberateMuteAcks += 1
                executor.attachHooksToLastEnqueued(post: {
                    gateState.pendingDeliberateMuteAcks -= 1
                    totalDeliberateMuteAcks += 1
                    let st = composer.runner.machine.state
                    if !st.muted || (st.captureStarted && !capture.muted) {
                        XCTFail("UNAPPLIED MUTE seq=\(seq) [\(label)]: runner processed mute but state.muted=\(st.muted) capture.muted=\(capture.muted)! trace=\(trace)")
                        failed = true
                        return
                    }
                    oracle.recordProcessedDeliberateMute()
                })
                return true
            }

            makeProcessInstance()
            if !checkInvariant(context: "init") { return }

            let stepsInSequence = 16 + rng.nextInt(upperBound: 14)

            for step in 0..<stepsInSequence {
                totalEventsExecuted += 1
                let roll = rng.nextInt(upperBound: 100)

                if roll < 9 {
                    // Start session & bring verified link active.
                    trace.append(.start)
                    let prevPending = executor.pendingCount
                    composer.start()
                    if executor.pendingCount > prevPending {
                        executor.attachHooksToLastEnqueued(post: {
                            if composer.runner.machine.state.wanted && composer.runner.machine.state.capture == .running {
                                oracle.recordNewStartRunning()
                            }
                        })
                    }
                    bringActiveLinkReadyIfStarted()
                    if composer.runner.machine.state.wanted && composer.runner.machine.state.capture == .running {
                        oracle.recordNewStartRunning()
                    }
                } else if roll < 15 {
                    // Stop session (may leave snapshots held so stale Play/Unmute races against Stop).
                    trace.append(.stop)
                    let prevPending = executor.pendingCount
                    composer.stop()
                    if executor.pendingCount > prevPending {
                        executor.attachHooksToLastEnqueued(post: {
                            oracle.recordStop()
                        })
                    }
                    if rng.nextBool(percentTrue: 55) {
                        executor.drainAll()
                    }
                } else if roll < 25 {
                    // App button Mute — deliberate intent noted at input and required to execute!
                    trace.append(.appMute)
                    guard performRequiredDeliberateMuteInput(label: "appMute", action: {
                        composer.setMute(true, origin: .appButton)
                    }) else { return }
                    if rng.nextBool(percentTrue: 40) {
                        executor.stepOne()
                    }
                } else if roll < 32 {
                    // App button Unmute (deliberate only if epoch + muteOrder + state valid at execution).
                    let uiSawStopped = !composer.lastAppliedRunnerWantedForTesting
                    let uiEpoch = composer.lastAppliedRunnerEpochForTesting
                    let uiOrder = composer.lastAppliedRunnerMuteOrderForTesting
                    trace.append(.appUnmute(stopped: uiSawStopped, ep: uiEpoch, order: uiOrder))
                    let prevPending = executor.pendingCount
                    composer.setMute(false, origin: .appButton)
                    if executor.pendingCount > prevPending {
                        var validAtExec = false
                        executor.attachHooksToLastEnqueued(
                            pre: {
                                let st = composer.runner.machine.state
                                if uiSawStopped {
                                    validAtExec = (!st.wanted && st.epoch == uiEpoch && st.muted && uiOrder == oracle.muteOrder)
                                } else {
                                    validAtExec = (
                                        st.wanted
                                            && st.captureStarted
                                            && st.epoch == uiEpoch
                                            && st.capture == .running
                                            && !oracle.isAudioInterruptedOrCovered
                                            && capture.muted
                                            && st.muted
                                            && uiOrder == oracle.muteOrder
                                    )
                                }
                            },
                            post: {
                                if validAtExec {
                                    if composer.runner.machine.state.muted {
                                        XCTFail(
                                            "UNMUTE LIVENESS VIOLATION seq=\(seq) [appUnmute]: valid deliberate App Unmute was rejected (e.g. stuck interruption latch)! trace=\(trace)"
                                        )
                                        failed = true
                                        return
                                    }
                                    if oracle.recordProcessedValidDeliberateUnmute() {
                                        totalUnmutesAfterMissingEndNotification += 1
                                    }
                                }
                            }
                        )
                    }
                    if rng.nextBool(percentTrue: 55) {
                        executor.stepOne()
                    }
                } else if roll < 40 {
                    // Session surface (Dynamic Island) Mute or Unmute with epoch + expectedMuteOrder!
                    let seenEpoch = composer.lastAppliedRunnerEpochForTesting
                    let targetMuted = rng.nextBool(percentTrue: 35)
                    let targetEpoch: UInt64
                    let targetMuteOrder: UInt64?
                    if targetMuted {
                        let useStaleEpoch = rng.nextBool(percentTrue: 30)
                        targetEpoch = useStaleEpoch ? (seenEpoch > 0 ? seenEpoch - 1 : seenEpoch + 1) : seenEpoch
                        targetMuteOrder = nil
                    } else {
                        let mode = rng.nextInt(upperBound: 100)
                        if mode < 30 {
                            // Stale epoch
                            targetEpoch = seenEpoch > 0 ? seenEpoch - 1 : seenEpoch + 1
                            targetMuteOrder = oracle.uiSeenMuteOrder
                        } else if mode < 75 {
                            // SAME current epoch with STALE expectedMuteOrder
                            targetEpoch = composer.runner.machine.state.epoch
                            let olderOrder: UInt64
                            if let stale = staleIslandCandidate,
                               stale.epoch == targetEpoch,
                               stale.muteOrder < oracle.muteOrder
                            {
                                olderOrder = stale.muteOrder
                            } else if oracle.muteOrder > 0 {
                                olderOrder = oracle.muteOrder - 1
                            } else {
                                olderOrder = 999
                            }
                            targetMuteOrder = olderOrder
                            if composer.runner.machine.state.wanted && composer.runner.machine.state.muted {
                                totalStaleMuteOrderIslandUnmutes += 1
                            }
                        } else {
                            // Current epoch + current UI muteOrder
                            targetEpoch = seenEpoch
                            targetMuteOrder = oracle.uiSeenMuteOrder
                        }
                    }

                    trace.append(.island(muted: targetMuted, ep: targetEpoch, order: targetMuteOrder))
                    var validAtExec = false
                    final class AcceptedBox: @unchecked Sendable { var value: Bool? }
                    let acceptedBox = AcceptedBox()
                    let prevPending = executor.pendingCount
                    composer.runner.setMuteIfCurrentSession(
                        expectedEpoch: targetEpoch,
                        muted: targetMuted,
                        expectedMuteOrder: targetMuteOrder
                    ) { accepted in
                        acceptedBox.value = accepted
                    }
                    guard executor.pendingCount > prevPending else {
                        XCTFail("DROPPED ISLAND REQUEST seq=\(seq): setMuteIfCurrentSession did not enqueue! trace=\(trace)")
                        return
                    }
                    executor.attachHooksToLastEnqueued(
                        pre: {
                            let st = composer.runner.machine.state
                            let sameRunningSession = (st.wanted && st.captureStarted && st.epoch == targetEpoch)
                            if targetMuted {
                                switch st.capture {
                                case .permissionDenied, .needsUserStart, .hardwareFailure:
                                    validAtExec = false
                                default:
                                    validAtExec = sameRunningSession
                                }
                            } else {
                                let orderMatches = targetMuteOrder.map { $0 == oracle.muteOrder } ?? true
                                validAtExec = sameRunningSession
                                    && st.capture == .running
                                    && !oracle.isAudioInterruptedOrCovered
                                    && capture.muted
                                    && st.muted
                                    && orderMatches
                            }
                        },
                        post: {
                            let accepted = acceptedBox.value ?? false
                            if !validAtExec && accepted && !targetMuted {
                                XCTFail("ISLAND UNMUTE VIOLATION seq=\(seq): invalid/stale Island unmute was accepted! trace=\(trace)")
                                failed = true
                                return
                            }
                            if validAtExec {
                                if !accepted {
                                    XCTFail("ISLAND LIVENESS VIOLATION seq=\(seq): valid Island \(targetMuted ? "mute" : "unmute") rejected! trace=\(trace)")
                                    failed = true
                                    return
                                }
                                if targetMuted {
                                    oracle.recordProcessedDeliberateMute()
                                } else {
                                    if composer.runner.machine.state.muted {
                                        XCTFail("ISLAND UNMUTE LIVENESS VIOLATION seq=\(seq): valid Island unmute rejected! trace=\(trace)")
                                        failed = true
                                        return
                                    }
                                    if oracle.recordProcessedValidDeliberateUnmute() {
                                        totalUnmutesAfterMissingEndNotification += 1
                                    }
                                }
                            }
                        }
                    )
                    if rng.nextBool(percentTrue: 55) {
                        executor.stepOne()
                    }
                } else if roll < 44 {
                    // Toggle Floating Control option ON / OFF (never changes mute when no AVKit pause!).
                    let nextEnabled = !composer.floatingControlEnabled
                    trace.append(.pipOpt(nextEnabled))
                    let prevPending = executor.pendingCount
                    composer.floatingControlEnabled = nextEnabled
                    if !nextEnabled {
                        floatingDriver = nil
                        oracle.recordPiPClosed(disableOption: true)
                        if executor.pendingCount != prevPending {
                            XCTFail("OPTION-OFF MUTATION seq=\(seq): turning option off enqueued runner work! trace=\(trace)")
                            return
                        }
                    } else {
                        oracle.pipEnabled = true
                        oracle.uiSeenRequiresTwoTap = oracle.uiSeenRequiresTwoTap
                            || oracle.requiresTwoTap
                            || backingMuteStore.load().requiresTwoTapUnmute
                        oracle.twoTapArmedAtNs = nil
                    }
                } else if roll < 51 {
                    // Open PiP window (enables option first if off).
                    if !composer.floatingControlEnabled {
                        composer.floatingControlEnabled = true
                        oracle.pipEnabled = true
                        oracle.uiSeenRequiresTwoTap = oracle.uiSeenRequiresTwoTap
                            || oracle.requiresTwoTap
                            || backingMuteStore.load().requiresTwoTapUnmute
                    }
                    if let drv = floatingDriver, !drv.isWindowOpen {
                        let userInit = rng.nextBool(percentTrue: 70)
                        trace.append(.pipOpen(user: userInit))
                        drv.simulateOpen(userInitiated: userInit)
                        oracle.recordPiPOpen(nowNs: clock.nowNs())
                    }
                } else if roll < 56 {
                    // Floating window Pause (deliberate mute; NO artificial +45 ms clock advance!).
                    if let drv = floatingDriver, drv.isWindowOpen {
                        let waitMs: UInt64 = [0, 2, 4, 15, 50][rng.nextInt(upperBound: 5)]
                        trace.append(.pipPause(waitMs: waitMs))
                        guard performRequiredDeliberateMuteInput(label: "pipPause", action: {
                            drv.simulateSetPlaying(false)
                        }) else { return }
                        if waitMs > 0 {
                            clock.advanceMs(waitMs)
                        }
                    }
                } else if roll < 64 {
                    // Floating window Play — arming computed 100% independently by oracle!
                    if let drv = floatingDriver, drv.isWindowOpen {
                        let tapNs = clock.nowNs()
                        let uiEpoch = composer.lastAppliedRunnerEpochForTesting
                        let uiOrder = composer.lastAppliedRunnerMuteOrderForTesting

                        if !composer.runner.machine.state.wanted && oracle.lastDeliberateActionWasMute {
                            totalPlayAfterStopStale += 1
                        }

                        trace.append(.pipPlay(ep: uiEpoch, order: uiOrder, twoTap: oracle.requiresTwoTap))
                        let oracleAuthorizedPlay = oracle.evaluatePiPPlayAtInput(tapNs: tapNs)
                        let prevPending = executor.pendingCount
                        drv.simulateSetPlaying(true)

                        if executor.pendingCount > prevPending {
                            var validAtExec = false
                            executor.attachHooksToLastEnqueued(
                                pre: {
                                    let st = composer.runner.machine.state
                                    let pathActive = isAudioPathActiveNow(composer.runner)
                                    if oracle.requiresTwoTap
                                        && !oracle.uiSeenRequiresTwoTap
                                        && st.wanted
                                        && st.captureStarted
                                        && st.epoch == uiEpoch
                                        && st.capture == .running
                                        && pathActive
                                        && !oracle.isAudioInterruptedOrCovered
                                        && capture.muted
                                        && st.muted
                                        && uiOrder == oracle.muteOrder
                                    {
                                        totalDelayedSnapshotPlayRaces += 1
                                    }
                                    validAtExec = oracleAuthorizedPlay
                                        && st.wanted
                                        && st.captureStarted
                                        && st.epoch == uiEpoch
                                        && st.capture == .running
                                        && pathActive
                                        && !oracle.isAudioInterruptedOrCovered
                                        && capture.muted
                                        && st.muted
                                        && uiOrder == oracle.muteOrder
                                },
                                post: {
                                    if validAtExec && !composer.runner.machine.state.muted {
                                        if oracle.recordProcessedValidDeliberateUnmute() {
                                            totalUnmutesAfterMissingEndNotification += 1
                                        }
                                    }
                                }
                            )
                        }
                        if rng.nextBool(percentTrue: 55) {
                            executor.stepOne()
                        }
                    }
                } else if roll < 71 {
                    // Floating window Close X (AVKit Pause + 0..10 ms + willStop + didStop):
                    // New simple rule: ALWAYS mutes and NEVER unmutes by itself!
                    if let drv = floatingDriver, drv.isWindowOpen {
                        if !oracle.lastDeliberateActionWasMute {
                            totalCloseXAfterUnmuted += 1
                        }
                        let waitMs: UInt64 = [0, 1, 4, 10][rng.nextInt(upperBound: 4)]
                        trace.append(.pipCloseX(waitMs: waitMs))
                        guard performRequiredDeliberateMuteInput(label: "pipCloseX", action: {
                            drv.simulateSetPlaying(false)
                        }) else { return }
                        if waitMs > 0 {
                            clock.advanceMs(waitMs)
                        }
                        let pendingBeforeStop = executor.pendingCount
                        drv.simulateWillStopAndDidStop()
                        oracle.recordPiPClosed(disableOption: false)
                        if executor.pendingCount != pendingBeforeStop {
                            XCTFail("CLOSE-RESTORE VIOLATION seq=\(seq): willStop/didStop enqueued runner work (must never unmute on Close)! trace=\(trace)")
                            return
                        }
                        if rng.nextBool(percentTrue: 60) {
                            executor.drainAll()
                        }
                    }
                } else if roll < 74 {
                    // Plain Close (our own code ending the window with NO AVKit pause -> mute unchanged!).
                    if let drv = floatingDriver, drv.isWindowOpen {
                        trace.append(.pipClosePlain)
                        let pendingBefore = executor.pendingCount
                        drv.simulateWillStopAndDidStop()
                        oracle.recordPiPClosed(disableOption: false)
                        if executor.pendingCount != pendingBefore {
                            XCTFail("PLAIN-CLOSE VIOLATION seq=\(seq): closing without pause enqueued runner work! trace=\(trace)")
                            return
                        }
                    }
                } else if roll < 77 {
                    // PiP suspension / unsuspension.
                    if let drv = floatingDriver, drv.isWindowOpen {
                        let nextSuspended = !oracle.pipIsSuspended
                        trace.append(.pipSuspend(nextSuspended))
                        let prevPending = executor.pendingCount
                        drv.simulateSuspended(nextSuspended)
                        oracle.pipIsSuspended = nextSuspended
                        oracle.uiSeenRequiresTwoTap = true
                        oracle.twoTapArmedAtNs = nil
                        if executor.pendingCount > prevPending {
                            executor.attachHooksToLastEnqueued(post: {
                                oracle.recordProcessedPiPSuspensionTwoTap()
                            })
                        } else {
                            oracle.recordProcessedPiPSuspensionTwoTap()
                        }
                    }
                } else if roll < 83 {
                    // Cover interruption, external audio interruption, missing-end recovery, or media reset!
                    if !oracle.isAudioInterruptedOrCovered && capture.isStarted {
                        let kind = rng.nextInt(upperBound: 100)
                        if kind < 50 {
                            // Cover interruption.
                            if !composer.floatingControlEnabled {
                                totalCoverWhilePiPOff += 1
                            }
                            trace.append(.coverBegan(pipOn: composer.floatingControlEnabled))
                            let capEpoch = composer.runner.machine.state.epoch
                            let prevPending = executor.pendingCount
                            var delayedOnset = false
                            if rng.nextBool(percentTrue: 50) {
                                capture.emitState(.microphoneCoveredOrMuted("Smart Folio cover closed"))
                            } else {
                                // Model real-world async delivery where runnerQueue processes capture
                                // interruption onset before the updated snapshot reaches MainActor.
                                delayedOnset = !gateState.holdSnapshots && rng.nextBool(percentTrue: 60)
                                if delayedOnset {
                                    gateState.holdSnapshots = true
                                    trace.append(.holdSnap(true))
                                }
                                _ = capture.emitInterruptionOnset()
                            }
                            if executor.pendingCount > prevPending {
                                executor.attachHooksToLastEnqueued(post: {
                                    let st = composer.runner.machine.state
                                    if st.wanted && st.captureStarted && st.epoch == capEpoch {
                                        oracle.recordInterruptionOrCoverBegan(external: false)
                                        if !SenderEffectRunner.isInterruptedCaptureState(st.capture) {
                                            oracle.isAudioInterruptedOrCovered = false
                                        }
                                    }
                                })
                            }
                            if delayedOnset {
                                executor.drainAll()
                            }
                        } else if kind < 90 {
                            // External audio interruption (`AVAudioSession.interruptionNotification(.began)` + capture `.interrupted`).
                            trace.append(.extIntBegan(pipOn: composer.floatingControlEnabled))
                            oracle.uiSeenAudioInterrupted = true
                            oracle.uiSeenRequiresTwoTap = true
                            oracle.twoTapArmedAtNs = nil
                            composer.handleAudioInterruptionBegan()
                            _ = capture.emitInterruptionOnset()
                            capture.emitState(.interrupted("Phone call"))
                            executor.drainAll()
                            oracle.recordInterruptionOrCoverBegan(external: true)
                        } else {
                            // Media services reset (`.needsUserStart`) — epoch-scoped, ignored if Stop ran ahead.
                            trace.append(.mediaReset)
                            let capEpoch = composer.runner.machine.state.epoch
                            let prevPending = executor.pendingCount
                            capture.emitState(.needsUserStart)
                            if executor.pendingCount > prevPending {
                                var activeBeforeReset = false
                                executor.attachHooksToLastEnqueued(
                                    pre: {
                                        let st = composer.runner.machine.state
                                        activeBeforeReset = st.wanted && st.captureStarted && st.epoch == capEpoch
                                    },
                                    post: {
                                        if activeBeforeReset {
                                            oracle.recordMediaReset()
                                        }
                                    }
                                )
                            }
                            executor.drainAll()
                        }
                        if rng.nextBool(percentTrue: 55) {
                            executor.drainAll()
                        }
                    } else if oracle.isAudioInterruptedOrCovered && capture.isStarted {
                        let mode = rng.nextInt(upperBound: 100)
                        if oracle.hasExternalAudioInterruption && mode < 45 {
                            // Capture recovers via polling WITHOUT `.ended` notification!
                            trace.append(.missingEndCaptureRecovery)
                            let capEpoch = composer.runner.machine.state.epoch
                            capture.emitCaptureRecovered()
                            capture.emitState(.running)
                            executor.drainAll()
                            let st = composer.runner.machine.state
                            if st.wanted && st.captureStarted && st.capture == .running && st.epoch == capEpoch {
                                totalMissingEndRecoveries += 1
                                oracle.recordInterruptionOrCoverEnded(wasMissingEndRecovery: true)
                                if let link = rtcFactory.latestLink, st.active?.id == link.id {
                                    link.emitFreshHealth()
                                    executor.drainAll()
                                }
                            }
                        } else if oracle.hasExternalAudioInterruption && mode < 70 {
                            // Stop + Start WITHOUT `.ended` notification!
                            totalMissingEndRecoveries += 1
                            trace.append(.missingEndStopStart)
                            composer.stop()
                            executor.drainAll()
                            oracle.recordStop()
                            composer.start()
                            bringActiveLinkReadyIfStarted()
                            if composer.runner.machine.state.wanted && composer.runner.machine.state.capture == .running {
                                oracle.recordNewStartRunning()
                            }
                        } else {
                            // Normal interruption/cover ended.
                            trace.append(.intEnded)
                            let hadExternal = oracle.hasExternalAudioInterruption
                            let capEpoch = composer.runner.machine.state.epoch
                            if hadExternal {
                                oracle.uiSeenAudioInterrupted = false
                                oracle.uiSeenRequiresTwoTap = true
                                oracle.twoTapArmedAtNs = nil
                                composer.handleAudioInterruptionEnded()
                            }
                            capture.emitState(.running)
                            executor.drainAll()
                            let st = composer.runner.machine.state
                            if hadExternal {
                                oracle.recordInterruptionOrCoverEnded(wasMissingEndRecovery: false)
                            } else if st.wanted && st.captureStarted && st.capture == .running && st.epoch == capEpoch {
                                oracle.recordInterruptionOrCoverEnded(wasMissingEndRecovery: false)
                            }
                            if let link = rtcFactory.latestLink, st.active?.id == link.id {
                                link.emitFreshHealth()
                                executor.drainAll()
                            }
                        }
                    }
                } else if roll < 90 {
                    // Advance time (400 ms or 1,600 ms) and refresh active link health.
                    let deltaMs: UInt64 = rng.nextBool(percentTrue: 70) ? 1_600 : 400
                    trace.append(.adv(deltaMs))
                    clock.advanceMs(deltaMs)
                    if let link = rtcFactory.latestLink,
                       composer.runner.machine.state.wanted,
                       composer.runner.machine.state.capture == .running,
                       composer.runner.machine.state.active?.id == link.id
                    {
                        link.emitFreshHealth()
                        if rng.nextBool(percentTrue: 85) {
                            executor.drainAll()
                        }
                    }
                    if deltaMs >= 1_500 {
                        floatingDriver?.simulatePostOpenGuardExpired()
                    }
                } else if roll < 95 {
                    // Hold/deliver snapshots or single-step runner queue.
                    let sub = rng.nextInt(upperBound: 10)
                    switch sub {
                    case 0, 1, 2, 3:
                        gateState.holdSnapshots.toggle()
                        trace.append(.holdSnap(gateState.holdSnapshots))
                        if !gateState.holdSnapshots {
                            flushSnapshots(coalescedOnly: rng.nextBool(percentTrue: 50))
                        }
                    case 4, 5:
                        trace.append(.deliverSnapCoalesce)
                        flushSnapshots(coalescedOnly: true)
                    case 6, 7:
                        trace.append(.deliverSnapOne)
                        flushSnapshots(coalescedOnly: false)
                    default:
                        trace.append(.stepRunner)
                        _ = executor.stepOne()
                    }
                } else if roll < 97 {
                    // Orderly shutdown + full restart (must drain pending mutes & persist before exit!).
                    totalOrderlyRestarts += 1
                    trace.append(.shutdownRestart)
                    composer.shutdown()
                    if gateState.pendingDeliberateMuteAcks != 0 {
                        XCTFail("SHUTDOWN DRAIN VIOLATION seq=\(seq): pendingDeliberateMuteAcks=\(gateState.pendingDeliberateMuteAcks) after shutdown()! trace=\(trace)")
                        return
                    }
                    let persisted = backingMuteStore.load()
                    if oracle.lastDeliberateActionWasMute && !persisted.muted {
                        XCTFail("MUTE PERSISTENCE VIOLATION seq=\(seq) [orderly shutdown]: persisted mute == false after deliberate Mute! trace=\(trace)")
                        return
                    }
                    if oracle.requiresTwoTap && !persisted.requiresTwoTapUnmute {
                        XCTFail("TWO-TAP PERSISTENCE VIOLATION seq=\(seq) [orderly shutdown]: persisted requiresTwoTapUnmute == false! trace=\(trace)")
                        return
                    }
                    oracle.recordProcessRestart(persisted: persisted)
                    makeProcessInstance()
                } else {
                    // Sudden end of process (abrupt crash — NO shutdown(), NO deinit writes!).
                    // Everything ALREADY processed on runnerQueue MUST already be durable on disk!
                    totalAbruptCrashes += 1
                    trace.append(.abruptCrashRestart)
                    storeProxy.isAlive = false
                    executor.abandonForCrash()
                    let persisted = backingMuteStore.load()
                    if oracle.lastDeliberateActionWasMute && !persisted.muted {
                        XCTFail("CRASH PERSISTENCE VIOLATION seq=\(seq): processed Mute was not persisted before crash! trace=\(trace)")
                        return
                    }
                    if oracle.requiresTwoTap && !persisted.requiresTwoTapUnmute {
                        XCTFail("CRASH TWO-TAP VIOLATION seq=\(seq): processed two-tap requirement was not persisted before crash! trace=\(trace)")
                        return
                    }
                    oracle.recordProcessRestart(persisted: persisted)
                    makeProcessInstance()
                }

                if !checkInvariant(context: "step \(step)") {
                    return
                }
            }

            // End-of-sequence orderly shutdown & durability check.
            trace.append(.finalShutdown)
            composer.shutdown()
            if gateState.pendingDeliberateMuteAcks != 0 {
                XCTFail("FINAL SHUTDOWN VIOLATION seq=\(seq): pendingDeliberateMuteAcks=\(gateState.pendingDeliberateMuteAcks)! trace=\(trace)")
                return
            }
            if oracle.lastDeliberateActionWasMute && !backingMuteStore.load().muted {
                XCTFail("MUTE VIOLATION seq=\(seq) [finalShutdown]: persisted mute == false after deliberate Mute! trace=\(trace)")
                return
            }
        }

        XCTAssertEqual(sequenceCount, 100_000)
        XCTAssertGreaterThan(totalEventsExecuted, 1_500_000)
        XCTAssertGreaterThan(totalDeliberateMuteInputs, 100_000)
        XCTAssertGreaterThan(totalDeliberateMuteAcks, 90_000)
        XCTAssertGreaterThan(totalOrderlyRestarts, 2_000, "Must thoroughly cover orderly shutdown+restart")
        XCTAssertGreaterThan(totalAbruptCrashes, 2_000, "Must thoroughly cover sudden process death + relaunch")
        XCTAssertGreaterThan(totalCloseXAfterUnmuted, 1_000, "Must thoroughly cover Close X leaving mic muted")
        XCTAssertGreaterThan(totalPlayAfterStopStale, 500, "Must thoroughly cover Play after Stop")
        XCTAssertGreaterThan(totalStaleMuteOrderIslandUnmutes, 1_000, "Must thoroughly cover stale expectedMuteOrder within same epoch")
        XCTAssertGreaterThan(totalCoverWhilePiPOff, 1_000, "Must thoroughly cover cover interruptions while PiP is off")
        XCTAssertGreaterThan(totalMissingEndRecoveries, 1_000, "Must thoroughly cover interruption recovery without .ended")
        XCTAssertGreaterThan(totalUnmutesAfterMissingEndNotification, 500, "Deliberate unmute must succeed after missing-end recovery")
        XCTAssertGreaterThanOrEqual(totalDelayedSnapshotPlayRaces, 3, "Must exercise runnerQueue delayed-snapshot two-tap/generation guard")
    }
}
