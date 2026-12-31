// SPDX-License-Identifier: MIT
import AVFoundation
import Darwin
import Foundation
import MicCapture
import MicLinkCore
import MicLinkRTC
import MicLinkSignaling
import Observation
import SwiftUI
import UIKit

enum LocalMuteOrigin: Equatable, Sendable {
    case appButton
    case floatingWindow
}

#if DEBUG
/// Narrow MainActor interface over `FloatingControlController` enabling zero-UIView headless
/// `FloatingControlStateMachine` injection for 100,000-sequence property tests.
/// Release builds use `FloatingControlController` directly with zero protocol indirection.
@MainActor
protocol FloatingControlDriving: AnyObject {
    var isEnabled: Bool { get set }
    var isPictureInPictureSupported: Bool { get }
    var isPictureInPicturePossible: Bool { get }
    var windowStatus: FloatingWindowStatus { get }
    var isWindowOpen: Bool { get }
    var playEligibility: FloatingPlayEligibility { get }
    var requiresTwoTapUnmute: Bool { get }
    var isAudioInterrupted: Bool { get }
    var onRequestMuted: ((Bool) -> Void)? { get set }
    var onMuteAction: ((FloatingMuteAction) -> Void)? { get set }
    var onWindowStatusChanged: ((FloatingWindowStatus) -> Void)? { get set }
    var onRequiresTwoTapUnmuteChanged: ((Bool) -> Void)? { get set }
    var onCallback: ((FloatingCallbackRecord) -> Void)? { get set }
    var onDisableTeardownCompleted: (() -> Void)? { get set }
    var isAwaitingStopTeardown: Bool { get }
    func update(_ input: FloatingControlInput)
    func setAppInBackground(_ inBackground: Bool)
    func restorePersistedTwoTapRequirement(_ required: Bool)
    func notifyAudioInterruptionBegan()
    func notifyAudioInterruptionEnded()
    func notifyMediaServicesReset()
    func notifyExternalMute()
    func openFloatingWindow()
    func closeFloatingWindow()
    func forceCompletePendingTeardown()
}

extension FloatingControlController: FloatingControlDriving {}
typealias FloatingControlHandle = any FloatingControlDriving
#else
typealias FloatingControlHandle = FloatingControlController
#endif

/// Adapter connecting `LiveActivityManager` / `FloatingWindowOpenCoordinator`'s
/// `FloatingWindowControlling` seam to `FloatingControlHandle` (real `FloatingControlController`
/// in Release, `FloatingControlDriving` in DEBUG).
/// The "Floating window" button is shown ONLY when the option is enabled AND the device supports PiP.
@MainActor
final class FloatingControlWindowAdapter: FloatingWindowControlling {
    private weak var driver: FloatingControlHandle?

    init(driver: FloatingControlHandle) {
        self.driver = driver
    }

    var isFloatingWindowSupported: Bool {
        guard let driver else { return false }
        return driver.isEnabled && driver.isPictureInPictureSupported
    }

    var isFloatingWindowOpen: Bool {
        driver?.isWindowOpen ?? false
    }

    @discardableResult
    func requestOpenFloatingWindow() -> Bool {
        guard let driver, driver.isEnabled, driver.isPictureInPictureSupported else {
            return false
        }
        if driver.isWindowOpen {
            return true
        }
        driver.openFloatingWindow()
        return driver.isWindowOpen || driver.windowStatus == .starting || driver.isPictureInPicturePossible
    }
}

/// Callback indirection box so `LiveActivityManager` can be initialized before `self` is complete
/// in both Debug and Release `iPadAppComposer` initializers without duplicating setup.
@MainActor
private final class LiveActivityCallbackBox {
    var onSetMuted: ((_ expectedEpoch: UInt64, _ desiredMuted: Bool, _ expectedMuteOrder: UInt64?) -> Void)?
    var onOpenFloating: ((_ expectedEpoch: UInt64) -> Void)?
    var levelDBFSProvider: (() -> Float?)?
}

#if DEBUG
/// Lightweight disabled Live Activity driver used as the default in headless unit/property tests
/// so `iPadAppComposer` never touches system ActivityKit or spawns background Tasks during
/// synchronous 100,000-sequence runs while still exercising `LiveActivityManager` intent handling.
@MainActor
private final class HeadlessDisabledLiveActivityDriver: LiveActivityDriving {
    var areActivitiesEnabled: Bool { false }
    func existingActivities() -> [LiveActivityHandle] { [] }
    func requestActivity(
        attributes: MicLinkActivityAttributes,
        state: MicLinkActivityAttributes.ContentState,
        staleDate: Date?
    ) throws -> LiveActivityHandle {
        LiveActivityHandle(id: "headless-noop", sessionID: attributes.sessionID, systemState: .ended)
    }
    func updateActivity(id: String, state: MicLinkActivityAttributes.ContentState, staleDate: Date?) async {}
    func endActivity(id: String, finalState: MicLinkActivityAttributes.ContentState?, dismissalPolicy: LiveActivityDismissalPolicy) async {}
    func observeActivityState(id: String, onStateChange: @escaping @MainActor (LiveActivitySystemState) -> Void) -> (@MainActor () -> Void)? { nil }
}

private final class NoOpCaptureDiagnosticsSource: CaptureDiagnosticsReadingSource, @unchecked Sendable {
    func readDiagnosticsAsync(_ completion: @escaping @Sendable (CaptureLiveDiagnosticsReading) -> Void) {}
    func setDiagnosticsCallbacksAsync(
        onInterruption: (@MainActor @Sendable (InterruptionEvent) -> Void)?,
        onSessionSnapshot: (@MainActor @Sendable (AudioSessionSnapshot) -> Void)?
    ) {}
}
#endif

// MARK: - iPad App Composition Root (Construction & Wiring Only)

@MainActor
@Observable
final class iPadAppComposer {
    private static let deviceIDDefaultsKey = "do.claude.skymic.deviceID"
    private static let voiceProcessingDefaultsKey = "do.claude.skymic.voiceProcessing"
    private static let bluetoothMicDefaultsKey = "do.claude.skymic.bluetoothMic"
    private static let maxFloatingCallbackLogEntries = 80

    var model: iPadSenderModel
    var isPairingPresented: Bool = false
    var isDiagnosticsPresented: Bool = false
    var isCaptureDiagnosticsPresented: Bool = false
    var pairingModel: PairingFlowModel = PairingFlowModel(step: .entry(addressText: "", codeText: ""))
    var diagnosticsText: String = ""

    /// Optional floating Picture-in-Picture control toggle; off by default.
    /// When `false`, `floatingControl` is `nil` and no `AVPictureInPictureController` exists.
    var floatingControlEnabled: Bool = false {
        didSet {
            guard floatingControlEnabled != oldValue else { return }
            applyFloatingControlEnabledChange()
        }
    }

    /// Lazily constructed ONLY while `floatingControlEnabled == true`, and torn down to `nil`
    /// when disabled so zero PiP objects exist while the option is off.
    #if DEBUG
    private(set) var floatingControlDriver: (any FloatingControlDriving)?
    var floatingControl: FloatingControlController? {
        floatingControlDriver as? FloatingControlController
    }
    var lastAppliedRunnerEpochForTesting: UInt64 {
        lastRunnerSnapshot.machine.state.epoch
    }
    var lastAppliedRunnerWantedForTesting: Bool {
        lastRunnerSnapshot.machine.state.wanted
    }
    var lastAppliedRunnerMuteOrderForTesting: UInt64 {
        lastRunnerSnapshot.muteOrder
    }
    #else
    private(set) var floatingControlDriver: FloatingControlController?
    var floatingControl: FloatingControlController? { floatingControlDriver }
    #endif

    /// Bounded in-memory log of floating-window callbacks (no audio, no secrets, never written to disk).
    private(set) var floatingCallbackLog: [FloatingCallbackRecord] = []

    let linkedCaptureDiagnostics: LinkedCaptureDiagnosticsObserver

    @ObservationIgnored let capture: any SenderCaptureDriving
    @ObservationIgnored let runner: SenderEffectRunner
    @ObservationIgnored let pairingStore: any PairingStore
    @ObservationIgnored let backgroundStopCoordinator: BackgroundStopAssertionCoordinator?
    @ObservationIgnored private let liveActivityCallbacks = LiveActivityCallbackBox()
    @ObservationIgnored let liveActivityManager: LiveActivityManager
    @ObservationIgnored let floatingWindowCoordinator: FloatingWindowOpenCoordinator
    @ObservationIgnored private var floatingWindowAdapter: FloatingControlWindowAdapter?
    @ObservationIgnored var floatingWindowController: (any FloatingWindowControlling)? {
        get { floatingWindowCoordinator.controller }
        set {
            floatingWindowCoordinator.controller = newValue
            syncLiveActivityFromCurrentSnapshot()
        }
    }
    var pendingFloatingWindowOpen: Bool {
        floatingWindowCoordinator.hasPendingRequest
    }
    /// True ONLY when the Floating Window option is on AND the device supports Picture-in-Picture
    /// (or an explicit controller override reports supported); otherwise the Mute button takes full width.
    var isFloatingWindowButtonAvailable: Bool {
        if let adapter = floatingWindowAdapter, floatingWindowCoordinator.controller === adapter {
            return floatingControlEnabled && adapter.isFloatingWindowSupported
        }
        return floatingWindowCoordinator.controller?.isFloatingWindowSupported ?? false
    }
    @ObservationIgnored let fanOut: CaptureFanOut?
    @ObservationIgnored private let clock: any MonotonicClock
    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let muteStateStore: any MuteStatePersisting
    #if DEBUG
    @ObservationIgnored private let floatingControlDriverFactory: @MainActor () -> any FloatingControlDriving
    #else
    @ObservationIgnored private let floatingControlDriverFactory: @MainActor () -> FloatingControlController
    #endif
    @ObservationIgnored private let isApplicationActiveProvider: @MainActor () -> Bool
    @ObservationIgnored private let installSystemMonitors: Bool
    @ObservationIgnored private var pathMonitor: DeduplicatingPathMonitor?
    @ObservationIgnored private let lifecycleMonitor = SenderLifecycleMonitor()
    @ObservationIgnored var pairingController: iPadPairingController!
    @ObservationIgnored private var snapshotCoalescer: LatestSnapshotCoalescer<SenderRunnerSnapshot>!
    @ObservationIgnored private var uiRefreshTimer: DispatchSourceTimer?
    @ObservationIgnored private var didShutDown: Bool = false
    @ObservationIgnored private nonisolated(unsafe) var terminateObserver: NSObjectProtocol?
    @ObservationIgnored private nonisolated(unsafe) var backgroundObservers: [NSObjectProtocol] = []
    @ObservationIgnored private nonisolated(unsafe) var audioSessionObservers: [NSObjectProtocol] = []

    @ObservationIgnored var currentPeer: PeerRecord?
    @ObservationIgnored private var pendingMacConfirmation: Bool = false
    @ObservationIgnored var settings: CaptureSettings
    @ObservationIgnored private(set) var lastRunnerSnapshot: SenderRunnerSnapshot
    @ObservationIgnored private var lastAppliedSnapshotGeneration: UInt64 = 0
    @ObservationIgnored private var lastConfirmedMuted: Bool
    @ObservationIgnored private var lastConfirmedCapture: CaptureState = .off
    @ObservationIgnored private var persistedRequiresTwoTapUnmute: Bool
    @ObservationIgnored private var lastSeenCaptureInterruptionGeneration: UInt64 = 0
    @ObservationIgnored private var isAudioInterruptedOffline: Bool = false
    @ObservationIgnored private var isInForeground: Bool
    @ObservationIgnored private var isApplyingRunnerSnapshot: Bool = false
    @ObservationIgnored private var retiringFloatingControlDrivers: [ObjectIdentifier: FloatingControlHandle] = [:]

    #if DEBUG
    @ObservationIgnored let debugState: iPadDebugState
    #endif

    convenience init() {
        _ = Darwin.signal(SIGPIPE, SIG_IGN)
        #if targetEnvironment(simulator)
        precondition(
            MicrophoneCapture.isSimulatorToneEnabled,
            "iPad Simulator builds must enable -DMICLINK_SIMULATOR_TONE so a real microphone is never opened."
        )
        #endif

        let defaults = UserDefaults.standard
        let localID = Self.loadOrCreateDeviceID(userDefaults: defaults)
        let localName = Self.sanitizedDeviceName(UIDevice.current.name)
        #if DEBUG
        let keychainService = Self.debugKeychainServiceOverride() ?? "do.claude.skymic.pairing"
        #else
        let keychainService = "do.claude.skymic.pairing"
        #endif
        let pairingStore = KeychainPairingStore(
            service: keychainService,
            account: "credentials-v1"
        )

        let capture = MicrophoneCapture()
        let fanOut = CaptureFanOut(stream: capture)
        let linkedDiagnostics = LinkedCaptureDiagnosticsObserver(capture: capture)
        let clock = ContinuousMonotonicClock()
        let diagnostics = SenderDiagnosticsLog()

        let signalingClock = ContinuousSignalingClock()
        #if DEBUG
        let debugState = iPadDebugState()
        let connectionFactory = Self.makeDebugConnectionFactory(debugState: debugState)
        #else
        let connectionFactory: any SignalingTransportClientFactory = BSDTransportClientFactory()
        #endif

        let client = SignalingClient(
            configuration: SignalingClientConfiguration(),
            interfaceProvider: SystemLocalInterfaceProvider(),
            connectionFactory: connectionFactory,
            clock: signalingClock
        )
        let signalingDriver = ProductionSenderSignalingDriver(client: client, clock: signalingClock)
        let rtcFactory = ProductionSenderRTCLinkFactory(
            fanOut: fanOut,
            onCodecLogged: { codec in
                diagnostics.recordCodec(codec, monotonicMs: clock.nowMs())
            }
        )
        let captureDriver = ProductionSenderCaptureDriver(capture: capture)

        #if DEBUG
        self.init(
            localID: localID,
            localName: localName,
            pairingStore: pairingStore,
            capture: captureDriver,
            fanOut: fanOut,
            linkedCaptureDiagnostics: linkedDiagnostics,
            signaling: signalingDriver,
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: nil,
            diagnostics: diagnostics,
            muteStateStore: MuteStateStore(userDefaults: defaults),
            userDefaults: defaults,
            floatingControlFactory: {
                FloatingControlController(nowNs: { DispatchTime.now().uptimeNanoseconds })
            },
            isApplicationActive: { UIApplication.shared.applicationState == .active },
            requestRecordPermission: nil,
            checkRecordPermissionStatus: nil,
            installSystemMonitors: true,
            startRefreshTimer: true,
            backgroundExecutionAsserter: UIKitBackgroundExecutionAsserter(),
            liveActivityDriver: ProductionLiveActivityDriver(),
            prebuiltDebugState: debugState
        )
        #else
        self.init(
            localID: localID,
            localName: localName,
            pairingStore: pairingStore,
            capture: captureDriver,
            fanOut: fanOut,
            linkedCaptureDiagnostics: linkedDiagnostics,
            signaling: signalingDriver,
            rtcFactory: rtcFactory,
            clock: clock,
            diagnostics: diagnostics,
            muteStateStore: MuteStateStore(userDefaults: defaults),
            userDefaults: defaults
        )
        #endif
    }

    private static func initialSettingsAndState(
        userDefaults: UserDefaults,
        muteStateStore: any MuteStatePersisting
    ) -> (CaptureSettings, PersistedMuteState, SenderMachine) {
        let initialSettings = CaptureSettings(
            voiceProcessing: loadVoiceProcessing(userDefaults: userDefaults),
            bluetoothMic: userDefaults.bool(forKey: bluetoothMicDefaultsKey)
        )
        let savedMuteState = muteStateStore.load()
        var initialMachineState = MachineState()
        initialMachineState.muted = savedMuteState.muted
        initialMachineState.captureSettings = initialSettings
        return (initialSettings, savedMuteState, SenderMachine(state: initialMachineState))
    }

    #if DEBUG
    init(
        localID: DeviceID,
        localName: String,
        pairingStore: any PairingStore,
        capture: any SenderCaptureDriving,
        fanOut: CaptureFanOut? = nil,
        linkedCaptureDiagnostics: LinkedCaptureDiagnosticsObserver? = nil,
        signaling: any SenderSignalingClientDriving,
        rtcFactory: any SenderRTCLinkCreating,
        clock: any MonotonicClock = ContinuousMonotonicClock(),
        alarmScheduler: (any AlarmScheduling)? = nil,
        diagnostics: SenderDiagnosticsLog = SenderDiagnosticsLog(),
        muteStateStore: any MuteStatePersisting = MuteStateStore(),
        userDefaults: UserDefaults = .standard,
        floatingControlFactory: (@MainActor () -> FloatingControlController)? = nil,
        floatingControlDriverFactory: (@MainActor () -> any FloatingControlDriving)? = nil,
        isApplicationActive: @escaping @MainActor () -> Bool = { true },
        requestRecordPermission: (@Sendable () async -> Bool)? = nil,
        checkRecordPermissionStatus: (@Sendable () -> CapturePermission)? = nil,
        installSystemMonitors: Bool = false,
        startRefreshTimer: Bool = false,
        backgroundExecutionAsserter: (any BackgroundExecutionAsserting)? = nil,
        liveActivityDriver: (any LiveActivityDriving)? = nil,
        prebuiltDebugState: Any? = nil,
        runnerExecutor: (any RunnerSerialExecuting)? = nil,
        initialPeerForTesting: PeerRecord? = nil,
        snapshotObserverInterceptor: ((@escaping @Sendable (SenderRunnerSnapshot) -> Void) -> @Sendable (SenderRunnerSnapshot) -> Void)? = nil
    ) {
        let (initialSettings, savedMuteState, initialMachine) = Self.initialSettingsAndState(
            userDefaults: userDefaults,
            muteStateStore: muteStateStore
        )
        self.pairingStore = pairingStore
        self.capture = capture
        self.fanOut = fanOut
        self.linkedCaptureDiagnostics = linkedCaptureDiagnostics
            ?? LinkedCaptureDiagnosticsObserver(capture: NoOpCaptureDiagnosticsSource())
        self.clock = clock
        self.muteStateStore = muteStateStore
        self.userDefaults = userDefaults
        self.floatingControlDriverFactory = floatingControlDriverFactory
            ?? floatingControlFactory
            ?? { FloatingControlController(nowNs: { DispatchTime.now().uptimeNanoseconds }) }
        self.isApplicationActiveProvider = isApplicationActive
        self.installSystemMonitors = installSystemMonitors
        self.debugState = (prebuiltDebugState as? iPadDebugState) ?? iPadDebugState()
        self.settings = initialSettings
        self.lastConfirmedMuted = savedMuteState.muted
        self.persistedRequiresTwoTapUnmute = savedMuteState.requiresTwoTapUnmute
        let backgroundStopCoordinator = backgroundExecutionAsserter.map {
            BackgroundStopAssertionCoordinator(asserter: $0)
        }
        self.backgroundStopCoordinator = backgroundStopCoordinator
        self.runner = SenderEffectRunner(
            localID: localID,
            store: pairingStore,
            capture: capture,
            signaling: signaling,
            rtcFactory: rtcFactory,
            clock: clock,
            alarmScheduler: alarmScheduler,
            requestRecordPermission: requestRecordPermission ?? SenderEffectRunner.defaultRequestRecordPermission,
            checkRecordPermissionStatus: checkRecordPermissionStatus ?? SenderEffectRunner.defaultCheckRecordPermissionStatus,
            diagnostics: diagnostics,
            initialMachine: initialMachine,
            muteStateStore: muteStateStore,
            initialRequiresTwoTapUnmute: savedMuteState.requiresTwoTapUnmute,
            backgroundStopCoordinator: backgroundStopCoordinator,
            runnerExecutor: runnerExecutor
        )
        self.lastRunnerSnapshot = SenderRunnerSnapshot(
            generation: 0, machine: initialMachine, nowMs: clock.nowMs(),
            recoveryReason: nil, haltReason: nil, storeErrorMessage: nil,
            networkQuality: .empty, txAudioPackets: 0, inputLevelDBFS: -120.0,
            confirmedCaptureMuted: savedMuteState.muted,
            requiresTwoTapUnmute: savedMuteState.requiresTwoTapUnmute
        )
        self.isInForeground = isApplicationActive()
        self.model = iPadSenderModel(muted: savedMuteState.muted, settings: initialSettings)
        self.floatingWindowCoordinator = FloatingWindowOpenCoordinator(
            nowMs: { clock.nowMs() },
            isAppActive: isApplicationActive
        )
        let callbacks = self.liveActivityCallbacks
        self.liveActivityManager = LiveActivityManager(
            driver: liveActivityDriver ?? HeadlessDisabledLiveActivityDriver(),
            backgroundStopCoordinator: backgroundStopCoordinator,
            levelDBFSProvider: { callbacks.levelDBFSProvider?() },
            onRequestSetMuted: { expectedEpoch, desiredMuted, expectedMuteOrder in
                callbacks.onSetMuted?(expectedEpoch, desiredMuted, expectedMuteOrder)
            },
            onRequestOpenFloatingWindow: { expectedEpoch in
                callbacks.onOpenFloating?(expectedEpoch)
            }
        )
        finishComposerSetup(
            localID: localID, localName: localName, pairingStore: pairingStore,
            signaling: signaling, initialSettings: initialSettings,
            installSystemMonitors: installSystemMonitors, startRefreshTimer: startRefreshTimer,
            initialPeerForTesting: initialPeerForTesting,
            snapshotObserverInterceptor: snapshotObserverInterceptor
        )
    }
    #else
    private init(
        localID: DeviceID,
        localName: String,
        pairingStore: any PairingStore,
        capture: any SenderCaptureDriving,
        fanOut: CaptureFanOut,
        linkedCaptureDiagnostics: LinkedCaptureDiagnosticsObserver,
        signaling: any SenderSignalingClientDriving,
        rtcFactory: any SenderRTCLinkCreating,
        clock: any MonotonicClock,
        diagnostics: SenderDiagnosticsLog,
        muteStateStore: any MuteStatePersisting,
        userDefaults: UserDefaults
    ) {
        let (initialSettings, savedMuteState, initialMachine) = Self.initialSettingsAndState(
            userDefaults: userDefaults,
            muteStateStore: muteStateStore
        )
        self.pairingStore = pairingStore
        self.capture = capture
        self.fanOut = fanOut
        self.linkedCaptureDiagnostics = linkedCaptureDiagnostics
        self.clock = clock
        self.muteStateStore = muteStateStore
        self.userDefaults = userDefaults
        self.floatingControlDriverFactory = {
            FloatingControlController(nowNs: { DispatchTime.now().uptimeNanoseconds })
        }
        self.isApplicationActiveProvider = { UIApplication.shared.applicationState == .active }
        self.installSystemMonitors = true
        self.settings = initialSettings
        self.lastConfirmedMuted = savedMuteState.muted
        self.persistedRequiresTwoTapUnmute = savedMuteState.requiresTwoTapUnmute
        let backgroundStopCoordinator = BackgroundStopAssertionCoordinator(
            asserter: UIKitBackgroundExecutionAsserter()
        )
        self.backgroundStopCoordinator = backgroundStopCoordinator
        self.runner = SenderEffectRunner(
            localID: localID, store: pairingStore, capture: capture, signaling: signaling,
            rtcFactory: rtcFactory, clock: clock, diagnostics: diagnostics,
            initialMachine: initialMachine, muteStateStore: muteStateStore,
            initialRequiresTwoTapUnmute: savedMuteState.requiresTwoTapUnmute,
            backgroundStopCoordinator: backgroundStopCoordinator
        )
        self.lastRunnerSnapshot = SenderRunnerSnapshot(
            generation: 0, machine: initialMachine, nowMs: clock.nowMs(),
            recoveryReason: nil, haltReason: nil, storeErrorMessage: nil,
            networkQuality: .empty, txAudioPackets: 0, inputLevelDBFS: -120.0,
            confirmedCaptureMuted: savedMuteState.muted,
            requiresTwoTapUnmute: savedMuteState.requiresTwoTapUnmute
        )
        self.isInForeground = UIApplication.shared.applicationState == .active
        self.model = iPadSenderModel(muted: savedMuteState.muted, settings: initialSettings)
        self.floatingWindowCoordinator = FloatingWindowOpenCoordinator(
            nowMs: { clock.nowMs() },
            isAppActive: { UIApplication.shared.applicationState == .active }
        )
        let callbacks = self.liveActivityCallbacks
        self.liveActivityManager = LiveActivityManager(
            driver: ProductionLiveActivityDriver(),
            backgroundStopCoordinator: backgroundStopCoordinator,
            levelDBFSProvider: { callbacks.levelDBFSProvider?() },
            onRequestSetMuted: { expectedEpoch, desiredMuted, expectedMuteOrder in
                callbacks.onSetMuted?(expectedEpoch, desiredMuted, expectedMuteOrder)
            },
            onRequestOpenFloatingWindow: { expectedEpoch in
                callbacks.onOpenFloating?(expectedEpoch)
            }
        )
        finishComposerSetup(
            localID: localID, localName: localName, pairingStore: pairingStore,
            signaling: signaling, initialSettings: initialSettings,
            installSystemMonitors: true, startRefreshTimer: true
        )
    }
    #endif

    #if DEBUG
    private func finishComposerSetup(
        localID: DeviceID,
        localName: String,
        pairingStore: any PairingStore,
        signaling: any SenderSignalingClientDriving,
        initialSettings: CaptureSettings,
        installSystemMonitors: Bool,
        startRefreshTimer: Bool,
        initialPeerForTesting: PeerRecord?,
        snapshotObserverInterceptor: ((@escaping @Sendable (SenderRunnerSnapshot) -> Void) -> @Sendable (SenderRunnerSnapshot) -> Void)?
    ) {
        self.snapshotCoalescer = LatestSnapshotCoalescer<SenderRunnerSnapshot> { [weak self] snapshot in
            self?.applyRunnerSnapshot(snapshot)
        }
        if let initialPeerForTesting {
            self.currentPeer = initialPeerForTesting
            self.pairingController = nil
        } else {
            installPairingController(localID: localID, localName: localName, pairingStore: pairingStore, signaling: signaling)
        }
        let coalescer = self.snapshotCoalescer!
        let debugStateRef = self.debugState
        let baseObserver: @Sendable (SenderRunnerSnapshot) -> Void = { snapshot in
            let delayMs = debugStateRef.snapshotDeliveryDelayMs.withLock { $0 }
            if delayMs > 0 {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(Int(clamping: delayMs))) {
                    coalescer.publish(generation: snapshot.generation, snapshot: snapshot)
                }
            } else {
                coalescer.publish(generation: snapshot.generation, snapshot: snapshot)
            }
        }
        if let snapshotObserverInterceptor {
            runner.setObserver(snapshotObserverInterceptor(baseObserver))
        } else {
            runner.setObserver(baseObserver)
        }
        runner.send(.settings(initialSettings))
        if let initialPeerForTesting {
            runner.send(.credential(active: initialPeerForTesting.revision))
        } else {
            pairingController?.loadInitialCredential()
        }
        finishLifecycleAndMonitors(installSystemMonitors: installSystemMonitors, startRefreshTimer: startRefreshTimer)
    }
    #else
    private func finishComposerSetup(
        localID: DeviceID,
        localName: String,
        pairingStore: any PairingStore,
        signaling: any SenderSignalingClientDriving,
        initialSettings: CaptureSettings,
        installSystemMonitors: Bool,
        startRefreshTimer: Bool
    ) {
        self.snapshotCoalescer = LatestSnapshotCoalescer<SenderRunnerSnapshot> { [weak self] snapshot in
            self?.applyRunnerSnapshot(snapshot)
        }
        installPairingController(localID: localID, localName: localName, pairingStore: pairingStore, signaling: signaling)
        let coalescer = self.snapshotCoalescer!
        runner.setObserver { snapshot in
            coalescer.publish(generation: snapshot.generation, snapshot: snapshot)
        }
        runner.send(.settings(initialSettings))
        pairingController?.loadInitialCredential()
        finishLifecycleAndMonitors(installSystemMonitors: installSystemMonitors, startRefreshTimer: startRefreshTimer)
    }
    #endif

    private func installPairingController(
        localID: DeviceID,
        localName: String,
        pairingStore: any PairingStore,
        signaling: any SenderSignalingClientDriving
    ) {
        let credentialCoordinator = iPadCredentialCoordinator(
            store: pairingStore,
            onCredentialChanged: { [weak runner] activeRev in
                // Deliver synchronously before returning from the store write.
                runner?.sendSync(.credential(active: activeRev))
            },
            onStoreFailed: { [weak runner] msg in
                runner?.send(.storeFailed(msg))
            }
        )
        self.pairingController = iPadPairingController(
            localID: localID,
            localName: localName,
            credentialCoordinator: credentialCoordinator,
            signalingDriver: signaling,
            onPairingModelChanged: { [weak self] next in
                self?.pairingModel = next
            },
            onPeerUpdated: { [weak self] peer, pending in
                self?.currentPeer = peer
                self?.pendingMacConfirmation = pending
                self?.rebuildModel()
            },
            onDismissRequested: { [weak self] in
                self?.isPairingPresented = false
            },
            onMetadataRecoveryChanged: { [weak self] _ in
                self?.rebuildModel()
            },
            onMetadataRecovered: { [weak runner] in
                runner?.dismissStoreError()
            }
        )
    }

    private func finishLifecycleAndMonitors(installSystemMonitors: Bool, startRefreshTimer: Bool) {

        fanOut?.onHealthStateChanged = { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.rebuildModel()
                }
            }
        }

        let isActive = isApplicationActiveProvider()
        capture.setAppActive(isActive)
        runner.send(.foreground(isActive))

        liveActivityCallbacks.onSetMuted = { [weak self] expectedEpoch, desiredMuted, expectedMuteOrder in
            guard let self else { return }
            if desiredMuted {
                self.floatingControlDriver?.notifyExternalMute()
            }
            self.runner.setMuteIfCurrentSession(
                expectedEpoch: expectedEpoch,
                muted: desiredMuted,
                expectedMuteOrder: desiredMuted ? nil : expectedMuteOrder,
                requireActiveAudioPath: false,
                origin: .sessionSurface
            )
        }
        liveActivityCallbacks.onOpenFloating = { [weak self] expectedEpoch in
            self?.requestOpenFloatingWindowFromLiveActivity(expectedEpoch: expectedEpoch)
        }
        liveActivityCallbacks.levelDBFSProvider = { [weak self] in
            guard let self else { return nil }
            #if DEBUG
            if let modulated = self.debugModulatedLevelDBFS(rawLevelDBFS: self.capture.levelDBFS) {
                return modulated
            }
            #endif
            return self.capture.levelDBFS
        }

        liveActivityManager.handleForegroundChanged(isActive)

        if installSystemMonitors {
            LiveActivityIntentBridge.shared.register(
                onSetMuted: { [weak self] sessionID, desiredMuted, expectedMuteOrder in
                    await MainActor.run {
                        _ = self?.liveActivityManager.handleSetMutedIntent(
                            sessionID: sessionID,
                            desiredMuted: desiredMuted,
                            expectedMuteOrder: expectedMuteOrder
                        )
                    }
                },
                onOpenFloatingWindow: { [weak self] sessionID in
                    await MainActor.run {
                        _ = self?.liveActivityManager.handleOpenFloatingWindowIntent(sessionID: sessionID)
                    }
                }
            )
            liveActivityManager.reconcileOnLaunch()

            lifecycleMonitor.start { [weak self] active in
                guard let self else { return }
                self.capture.setAppActive(active)
                self.runner.send(.foreground(active))
                self.liveActivityManager.handleForegroundChanged(active)
                if active {
                    self.pairingController?.retryMetadataRefreshIfNeeded()
                    self.drainPendingFloatingWindowOpenIfPossible()
                }
            }
            let monitor = DeduplicatingPathMonitor(label: "do.claude.skymic.pathmonitor")
            monitor.start { [weak runner] in
                runner?.send(.pathChanged)
            }
            self.pathMonitor = monitor

            // Observe audio interruptions & media services resets unconditionally
            // whether the optional Floating Control is enabled or disabled.
            installAudioSessionObservers()

            let nc = NotificationCenter.default
            backgroundObservers.append(
                nc.addObserver(
                    forName: UIApplication.didEnterBackgroundNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.handleDidEnterBackground()
                    }
                }
            )
            backgroundObservers.append(
                nc.addObserver(
                    forName: UIApplication.willEnterForegroundNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.handleWillEnterForeground()
                    }
                }
            )
            terminateObserver = nc.addObserver(
                forName: UIApplication.willTerminateNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.shutdown()
                }
            }

            #if DEBUG
            let tcpDebugStateRef = self.debugState
            runner.performOnRunnerSync {
                runner.debugLastTCPConnectedHostNsProvider = {
                    tcpDebugStateRef.lastTCPConnectedHostNs.withLock { $0 }
                }
            }
            startDebugControlServerIfConfigured()
            #endif
        }

        if startRefreshTimer {
            startUIRefreshTimer()
        }
    }

    deinit {
        if let terminateObserver {
            NotificationCenter.default.removeObserver(terminateObserver)
        }
        for obs in backgroundObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        for obs in audioSessionObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        uiRefreshTimer?.cancel()
        pathMonitor?.stop()
        lifecycleMonitor.stop()
        #if DEBUG
        debugState.stop()
        #endif
        runner.shutdown()
        snapshotCoalescer?.stop()
    }

    /// One definitive, idempotent shutdown path for the iPad composer.
    /// Drains all pending runner events and persists final authoritative `(muted, requiresTwoTapUnmute)`
    /// directly on `runnerQueue` BEFORE discarding snapshots.
    func shutdown() {
        guard !didShutDown else { return }
        didShutDown = true
        if let terminateObserver {
            NotificationCenter.default.removeObserver(terminateObserver)
            self.terminateObserver = nil
        }
        for obs in backgroundObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        backgroundObservers.removeAll()
        removeAudioSessionObservers()
        teardownFloatingControl(forceImmediate: true)
        for retiring in retiringFloatingControlDrivers.values {
            retiring.forceCompletePendingTeardown()
            detachFloatingControlCallbacks(retiring)
        }
        retiringFloatingControlDrivers.removeAll()
        floatingWindowCoordinator.clear()
        if installSystemMonitors {
            LiveActivityIntentBridge.shared.clear()
        }
        uiRefreshTimer?.cancel()
        uiRefreshTimer = nil
        pathMonitor?.stop()
        lifecycleMonitor.stop()
        linkedCaptureDiagnostics.detach()
        pairingController?.shutdown()
        #if DEBUG
        debugState.stop()
        #endif
        // Drain pending requests on runnerQueue, save final authoritative
        // mute + two-tap requirement, and stop capture BEFORE liveActivityManager's final assertion drain!
        runner.shutdown()
        snapshotCoalescer?.stop()
        liveActivityManager.shutdown()
    }

    // MARK: - Live UI Projection (Model + Optional Floating Control)

    /// Live model combining confirmed runner state with live `@Observable` floating-control state
    /// so `playEligibility` / `windowStatus` / footer changes reflect immediately in SwiftUI.
    var effectiveModel: iPadSenderModel {
        model.withFloatingControl(floatingControlPresentation)
    }

    var floatingHostViewBuilder: (() -> AnyView)? {
        guard floatingControlEnabled, let controller = floatingControl else {
            return nil
        }
        return { AnyView(FloatingControlHostView(controller: controller)) }
    }

    var floatingControlPresentation: FloatingControlSectionModel {
        guard floatingControlEnabled, let controller = floatingControlDriver else {
            return .disabled
        }
        let status = controller.windowStatus
        let statusText: String
        let statusTone: FloatingControlStatusTone
        switch status {
        case .disabled:
            statusText = "Off"
            statusTone = .neutral
        case .unsupported:
            statusText = "Not Supported"
            statusTone = .unavailable
        case .ready:
            statusText = controller.isPictureInPicturePossible ? "Ready" : "Preparing"
            statusTone = .neutral
        case .starting:
            statusText = "Opening"
            statusTone = .neutral
        case .open:
            statusText = "Open"
            statusTone = .open
        case .suspended:
            statusText = "Suspended by Another App"
            statusTone = .suspended
        case .failed(let message):
            statusText = "Unavailable (\(message))"
            statusTone = .unavailable
        }

        return FloatingControlSectionModel(
            isEnabled: true,
            isSupported: controller.isPictureInPictureSupported,
            isPictureInPicturePossible: controller.isPictureInPicturePossible,
            isWindowOpen: controller.isWindowOpen,
            statusText: statusText,
            statusTone: statusTone,
            footerText: floatingControlFooterText
        )
    }

    /// Plain-language floating-window instructions derived strictly from confirmed connected-app
    /// state and current Play eligibility.
    /// When the window is closed (`.ready`), instructs the user to open it first; names Play only
    /// when the window is `.open`. Every sentence has at most 12 words.
    var floatingControlFooterText: String {
        guard floatingControlEnabled, let controller = floatingControlDriver else {
            return "Show a floating window to mute over other apps. Closing the window mutes the microphone."
        }
        return Self.floatingControlFooterText(
            isEnabled: true,
            windowStatus: controller.windowStatus,
            playEligibility: controller.playEligibility,
            requiresTwoTapUnmute: controller.requiresTwoTapUnmute,
            isAudioInterrupted: controller.isAudioInterrupted,
            model: model
        )
    }

    static func floatingControlFooterText(
        isEnabled: Bool,
        windowStatus: FloatingWindowStatus,
        playEligibility: FloatingPlayEligibility,
        requiresTwoTapUnmute: Bool,
        isAudioInterrupted: Bool,
        model: iPadSenderModel
    ) -> String {
        if !isEnabled {
            return "Show a floating window to mute over other apps. Closing the window mutes the microphone."
        }
        switch windowStatus {
        case .disabled:
            return "Show a floating window to mute over other apps. Closing the window mutes the microphone."
        case .unsupported:
            return "This device does not support Picture in Picture."
        case .failed:
            return "Could not open the floating window. Try again."
        case .suspended:
            return "Window is paused by another app. Pause mutes. Unmuting is blocked."
        case .starting:
            return "Opening the floating window. Wait a moment to unmute."
        case .ready:
            if !model.wanted {
                return "Open the window first. Start the mic to control mute. Closing the window mutes the microphone."
            }
            if model.isAudioPathActiveToMac {
                return "Open the window first to control mute. Closing the window mutes the microphone."
            }
            if model.isStartingOrConnectingForFloating {
                return "Mic is starting. Open the window first. Closing the window mutes the microphone."
            }
            return "Mic is paused. Open the window first. Closing the window mutes the microphone."
        case .open:
            break
        }

        if !model.wanted {
            return "Start the mic first. Pause mutes. Play cannot unmute while stopped."
        }
        if isAudioInterrupted || Self.isInterruptedCaptureState(model.capture) {
            return "Mic is paused by an interruption. Pause mutes. Play is blocked."
        }
        if !model.isAudioPathActiveToMac {
            if model.isStartingOrConnectingForFloating {
                return "Mic is starting. Pause mutes now. Play waits until ready."
            }
            return "Mic is paused. Pause mutes now. Play is blocked."
        }

        if playEligibility == .refusedPostOpenGuard {
            return "Pause mutes now. Wait briefly before tapping Play to unmute."
        }
        if playEligibility == .tapAgainToUnmute {
            return "Tap Play again within 10 seconds to unmute. Pause stays muted."
        }
        if playEligibility == .needsTwoTapsToUnmute || (requiresTwoTapUnmute && model.muted) {
            return "Tap Play twice to unmute. Pause mutes at once."
        }
        if model.muted {
            return "Tap Play to unmute. Closing the window mutes the microphone."
        }
        return "Tap Pause to mute. Closing the window mutes the microphone."
    }

    /// Projects confirmed connected-app state into `FloatingControlInput`:
    /// - `MIC ON` only while sound is really being sent to the Mac (`model.isSending == true`).
    /// - Connected & muted (silent packets arriving at Mac): `MUTED` (`.on`, `muted: true`).
    /// - Connecting, lost connection, reconnecting, stale audio, no Mac output, or capture pause: `PAUSED`.
    /// - Stopped / halted / pairing removed or revoked: `OFF`.
    static func makeFloatingControlInput(from model: iPadSenderModel) -> FloatingControlInput {
        let captureState: FloatingCaptureState
        if !model.wanted {
            captureState = .off
        } else if model.isAudioPathActiveToMac {
            captureState = .on
        } else {
            captureState = .paused
        }
        return FloatingControlInput(
            captureState: captureState,
            muted: model.muted,
            inputLevel: model.isSending ? model.normalizedInputLevel : 0.0
        )
    }

    // MARK: - Actions for Views

    var senderActions: LinkedSenderActions {
        LinkedSenderActions(
            onStart: { [weak self] in self?.start() },
            onStop: { [weak self] in self?.stop() },
            onSetMute: { [weak self] request in self?.handleAppMuteButton(request) },
            onSetFloatingControlEnabled: { [weak self] enabled in self?.floatingControlEnabled = enabled },
            onOpenFloatingWindow: { [weak self] in self?.openFloatingWindow() },
            onCloseFloatingWindow: { [weak self] in self?.closeFloatingWindow() },
            onOpenPairing: { [weak self] in self?.openPairing() },
            onRemovePairedMac: { [weak self] in self?.removePairedMac() },
            onOpenSettings: {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            },
            onChangeVoiceProcessing: { [weak self] vp in self?.changeVoiceProcessing(vp) },
            onToggleBluetoothMic: { [weak self] enabled in self?.toggleBluetoothMic(enabled) },
            onDismissNotice: { [weak self] in self?.runner.dismissStoreError() },
            onRetryCredentialLoad: { [weak self] in self?.pairingController.retryMetadataRefresh() },
            onOpenDiagnostics: { [weak self] in self?.openDiagnostics() },
            onOpenCaptureDiagnostics: { [weak self] in
                self?.refreshCaptureDiagnostics()
                self?.isCaptureDiagnosticsPresented = true
            }
        )
    }

    var pairingActions: PairingFlowActions {
        PairingFlowActions(
            onPasteLine: { [weak self] raw in self?.pairingController.pasteWholeLine(raw) },
            onSubmitEntry: { [weak self] address, code in self?.submitEntry(address: address, code: code) },
            onConfirmDestination: { [weak self] endpoint in self?.confirmDestination(endpoint) },
            onEditDestination: { [weak self] in self?.pairingController.editDestination() },
            onCancelPairing: { [weak self] in self?.pairingController.cancelPairing() },
            onRetryPairing: { [weak self] in self?.pairingController.editDestination() },
            onRetryMetadataRefresh: { [weak self] in self?.pairingController.retryMetadataRefresh() },
            onFinishPairing: { [weak self] in self?.closePairing() }
        )
    }

    // MARK: - User Actions

    func start() {
        let isActive = isApplicationActiveProvider()
        capture.setAppActive(isActive)
        runner.send(.foreground(isActive))
        if let peer = currentPeer {
            runner.send(.start(peer.id, revision: peer.revision))
        } else if let sentinelID = DeviceID(bytes: Array(repeating: 0, count: 16)) {
            runner.send(.start(sentinelID, revision: UUID()))
        }
    }

    func stop() {
        runner.send(.stop)
    }

    /// Processes an app Mute/Unmute button request using the exact capture epoch, mute order,
    /// stopped/running state, and target mute value captured when the button was pressed (or
    /// rendered for press-less activation). Mute (`true`) always acts; stale unmutes are refused
    /// by the runner's existing checks.
    func handleAppMuteButton(_ request: MuteButtonRequest) {
        if request.targetMuted {
            floatingControlDriver?.notifyExternalMute()
            runner.setMute(true, origin: .appButton)
        } else if !request.wasRunning {
            // The in-app mute button may unmute while stopped to deliberately set the
            // value for the next Start (still epoch- and order-checked on runnerQueue).
            runner.setUnmuteWhileStopped(
                expectedEpoch: request.captureEpoch,
                expectedMuteOrder: request.muteOrder
            )
        } else {
            runner.setMuteIfCurrentSession(
                expectedEpoch: request.captureEpoch,
                muted: false,
                expectedMuteOrder: request.muteOrder,
                requireActiveAudioPath: false,
                origin: .appButton
            )
        }
    }

    /// Single entry point for local mute/unmute actions (app button, legacy floating callback, debug).
    /// - Mute (`true`) is always accepted unconditionally on `runnerQueue`.
    /// - Every unmute (`false`) carries the originating capture epoch and is checked on `runnerQueue`
    ///   directly before processing. The normal app button may also deliberately unmute while stopped
    ///   when the user sees Stopped state on screen.
    func setMute(_ muted: Bool, origin: LocalMuteOrigin = .appButton) {
        let seenState = lastRunnerSnapshot.machine.state
        let seenMuteOrder = lastRunnerSnapshot.muteOrder
        switch origin {
        case .appButton:
            handleAppMuteButton(
                MuteButtonRequest(
                    targetMuted: muted,
                    captureEpoch: seenState.epoch,
                    muteOrder: seenMuteOrder,
                    wasRunning: seenState.wanted
                )
            )
        case .floatingWindow:
            if muted {
                runner.setMute(true, origin: .floatingWindowPause)
            } else {
                runner.setMuteIfCurrentSession(
                    expectedEpoch: seenState.epoch,
                    muted: false,
                    expectedMuteOrder: seenMuteOrder,
                    requireActiveAudioPath: true,
                    origin: .floatingWindowPlay(
                        twoTapConfirmed: false,
                        knownCaptureInterruptionGeneration: lastRunnerSnapshot.captureInterruptionGeneration
                    )
                )
            }
        }
    }

    /// Structured mute routing for `FloatingControlDriving.onMuteAction` carrying two-tap
    /// confirmation, originating capture epoch, and expected mute order.
    func handleFloatingMuteAction(_ action: FloatingMuteAction) {
        let seenEpoch = lastRunnerSnapshot.machine.state.epoch
        let seenMuteOrder = lastRunnerSnapshot.muteOrder
        let seenCaptureInterruptionGen = lastRunnerSnapshot.captureInterruptionGeneration
        switch action {
        case .pause:
            // Every pause from the floating window mutes unconditionally.
            runner.setMute(true, origin: .floatingWindowPause)
        case let .play(twoTapConfirmed):
            runner.setMuteIfCurrentSession(
                expectedEpoch: seenEpoch,
                muted: false,
                expectedMuteOrder: seenMuteOrder,
                requireActiveAudioPath: true,
                origin: .floatingWindowPlay(
                    twoTapConfirmed: twoTapConfirmed,
                    knownCaptureInterruptionGeneration: seenCaptureInterruptionGen
                )
            )
        }
    }

    func openFloatingWindow() {
        floatingControlDriver?.openFloatingWindow()
    }

    func closeFloatingWindow() {
        floatingControlDriver?.closeFloatingWindow()
    }

    func requestOpenFloatingWindowFromLiveActivity(expectedEpoch: UInt64) {
        let st = lastRunnerSnapshot.machine.state
        _ = floatingWindowCoordinator.requestOpen(
            expectedEpoch: expectedEpoch,
            currentEpoch: st.epoch,
            wanted: st.wanted
        )
    }

    func drainPendingFloatingWindowOpenIfPossible() {
        let st = lastRunnerSnapshot.machine.state
        _ = floatingWindowCoordinator.drainIfPossible(
            currentEpoch: st.epoch,
            wanted: st.wanted
        )
    }

    func changeVoiceProcessing(_ value: VoiceProcessing) {
        guard settings.voiceProcessing != value else { return }
        settings.voiceProcessing = value
        userDefaults.set(value.rawValue, forKey: Self.voiceProcessingDefaultsKey)
        runner.send(.settings(settings))
        rebuildModel()
    }

    func toggleBluetoothMic(_ enabled: Bool) {
        guard settings.bluetoothMic != enabled else { return }
        settings.bluetoothMic = enabled
        userDefaults.set(enabled, forKey: Self.bluetoothMicDefaultsKey)
        runner.send(.settings(settings))
        rebuildModel()
    }

    func removePairedMac() {
        pairingController.removePairedMac()
    }

    func openPairing() {
        pairingController.openPairing()
        isPairingPresented = true
    }

    func submitEntry(address: String, code: String) {
        pairingController.submitEntry(address: address, code: code)
    }

    func confirmDestination(_ endpoint: PairingEndpoint) {
        pairingController.confirmDestination(endpoint)
    }

    func closePairing() {
        pairingController.closePairing()
    }

    func handlePairingSheetDismissed() {
        pairingController.handleSheetDismissed()
    }

    func openDiagnostics() {
        refreshDiagnosticsText()
        isDiagnosticsPresented = true
    }

    func refreshDiagnosticsText() {
        runner.diagnosticsSnapshotAsync { [weak self] diag in
            let text = diag.exportText()
            Task { @MainActor [weak self] in
                self?.diagnosticsText = text
            }
        }
    }

    func refreshCaptureDiagnostics() {
        let st = lastRunnerSnapshot.machine.state
        linkedCaptureDiagnostics.refresh(
            settings: settings,
            machineCaptureState: st.capture,
            muted: st.muted
        )
    }

    // MARK: - Audio System & Visibility Forwarding (internal for deterministic testing)

    func handleAudioInterruptionBegan() {
        isAudioInterruptedOffline = true
        persistedRequiresTwoTapUnmute = true
        floatingControlDriver?.notifyAudioInterruptionBegan()
        runner.recordAudioInterruptionBegan()
    }

    func handleAudioInterruptionEnded() {
        isAudioInterruptedOffline = false
        persistedRequiresTwoTapUnmute = true
        floatingControlDriver?.notifyAudioInterruptionEnded()
        runner.recordAudioInterruptionEnded()
    }

    func handleMediaServicesReset() {
        isAudioInterruptedOffline = false
        persistedRequiresTwoTapUnmute = true
        floatingControlDriver?.notifyMediaServicesReset()
        runner.recordMediaServicesReset()
    }

    func handleDidEnterBackground() {
        isInForeground = false
        floatingControlDriver?.setAppInBackground(true)
        liveActivityManager.handleDidEnterBackground()
    }

    func handleWillEnterForeground() {
        isInForeground = true
        floatingControlDriver?.setAppInBackground(false)
    }

    // MARK: - Optional Floating Control Lifecycle

    private func applyFloatingControlEnabledChange() {
        if floatingControlEnabled {
            let controller = floatingControlDriverFactory()
            // Restore authoritative two-tap requirement even if an interruption or
            // `.microphoneCoveredOrMuted` occurred while the option was off (including if a
            // snapshot is still in flight, since runnerQueue persisted it before confirmation).
            let persistedTwoTap = lastRunnerSnapshot.requiresTwoTapUnmute
                || persistedRequiresTwoTapUnmute
                || muteStateStore.load().requiresTwoTapUnmute
            controller.restorePersistedTwoTapRequirement(persistedTwoTap)
            if isAudioInterruptedOffline || lastRunnerSnapshot.isAudioInterrupted {
                controller.notifyAudioInterruptionBegan()
            }
            controller.setAppInBackground(!isInForeground)
            bindFloatingControlCallbacks(controller)
            controller.update(Self.makeFloatingControlInput(from: model))
            controller.isEnabled = true
            self.floatingControlDriver = controller
            let adapter = FloatingControlWindowAdapter(driver: controller)
            self.floatingWindowAdapter = adapter
            self.floatingWindowCoordinator.controller = adapter
        } else {
            // Keep audio session observers active independently of PiP option.
            teardownFloatingControl()
        }
        syncLiveActivityFromCurrentSnapshot()
        drainPendingFloatingWindowOpenIfPossible()
    }

    private func bindFloatingControlCallbacks(_ controller: FloatingControlHandle) {
        controller.onRequestMuted = { [weak self] requestedMuted in
            self?.setMute(requestedMuted, origin: .floatingWindow)
        }
        controller.onMuteAction = { [weak self] action in
            self?.handleFloatingMuteAction(action)
        }
        controller.onWindowStatusChanged = { [weak self] newStatus in
            guard let self else { return }
            if newStatus == .open && self.lastRunnerSnapshot.machine.state.wanted {
                self.runner.requestTelemetryRefreshAsync()
            }
        }
        controller.onRequiresTwoTapUnmuteChanged = { [weak self] required in
            guard let self else { return }
            if required {
                self.persistedRequiresTwoTapUnmute = true
                if !self.isApplyingRunnerSnapshot || !self.lastRunnerSnapshot.requiresTwoTapUnmute {
                    self.runner.recordRequiresTwoTapUnmute()
                }
            }
        }
        controller.onCallback = { [weak self] record in
            guard let self else { return }
            self.floatingCallbackLog.append(record)
            if self.floatingCallbackLog.count > Self.maxFloatingCallbackLogEntries {
                self.floatingCallbackLog.removeFirst(
                    self.floatingCallbackLog.count - Self.maxFloatingCallbackLogEntries
                )
            }
        }
    }

    private func teardownFloatingControl(forceImmediate: Bool = false) {
        if let adapter = floatingWindowAdapter, floatingWindowCoordinator.controller === adapter {
            floatingWindowCoordinator.controller = nil
        }
        floatingWindowAdapter = nil
        floatingWindowCoordinator.clear()
        guard let controller = floatingControlDriver else { return }
        if controller.requiresTwoTapUnmute {
            persistedRequiresTwoTapUnmute = true
        }
        floatingControlDriver = nil

        // Disconnect non-pause callbacks at once and refuse Play from the start of disabling,
        // while keeping Pause connected until AVKit reports stop (or the controller is gone).
        controller.onWindowStatusChanged = nil
        controller.onRequiresTwoTapUnmuteChanged = nil
        controller.onCallback = nil
        controller.onRequestMuted = { [weak self] requestedMuted in
            guard requestedMuted else { return }
            self?.handleRetiringFloatingPause()
        }
        controller.onMuteAction = { [weak self] action in
            guard case .pause = action else { return }
            self?.handleRetiringFloatingPause()
        }

        if forceImmediate {
            controller.onDisableTeardownCompleted = nil
            controller.isEnabled = false
            controller.forceCompletePendingTeardown()
            detachFloatingControlCallbacks(controller)
            return
        }

        let controllerID = ObjectIdentifier(controller)
        retiringFloatingControlDrivers[controllerID] = controller
        controller.onDisableTeardownCompleted = { [weak self] in
            guard let self else { return }
            if let finished = self.retiringFloatingControlDrivers.removeValue(forKey: controllerID) {
                self.detachFloatingControlCallbacks(finished)
            }
        }

        controller.isEnabled = false
        if !controller.isAwaitingStopTeardown {
            if let finished = retiringFloatingControlDrivers.removeValue(forKey: controllerID) {
                detachFloatingControlCallbacks(finished)
            }
        }
    }

    private func handleRetiringFloatingPause() {
        floatingControlDriver?.notifyExternalMute()
        runner.setMute(true, origin: .floatingWindowPause)
    }

    private func detachFloatingControlCallbacks(_ controller: FloatingControlHandle) {
        controller.onRequestMuted = nil
        controller.onMuteAction = nil
        controller.onWindowStatusChanged = nil
        controller.onRequiresTwoTapUnmuteChanged = nil
        controller.onCallback = nil
        controller.onDisableTeardownCompleted = nil
    }

    private func installAudioSessionObservers() {
        removeAudioSessionObservers()
        let center = NotificationCenter.default
        // Read-only observers: never touch AVAudioSession configuration.
        audioSessionObservers.append(
            center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                MainActor.assumeIsolated {
                    guard let rawType,
                          let type = AVAudioSession.InterruptionType(rawValue: rawType)
                    else { return }
                    switch type {
                    case .began:
                        self?.handleAudioInterruptionBegan()
                    case .ended:
                        self?.handleAudioInterruptionEnded()
                    @unknown default:
                        break
                    }
                }
            }
        )
        audioSessionObservers.append(
            center.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleMediaServicesReset()
                }
            }
        )
    }

    private func removeAudioSessionObservers() {
        for obs in audioSessionObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        audioSessionObservers.removeAll()
    }

    // MARK: - State Projection

    func applyRunnerSnapshot(_ snapshot: SenderRunnerSnapshot) {
        guard snapshot.generation >= lastAppliedSnapshotGeneration else { return }
        isApplyingRunnerSnapshot = true
        defer { isApplyingRunnerSnapshot = false }
        let prevMuteOrder = lastRunnerSnapshot.muteOrder
        lastAppliedSnapshotGeneration = snapshot.generation
        lastRunnerSnapshot = snapshot

        if snapshot.machine.isConnected {
            pairingController?.clearPendingMacConfirmationIfConnected(revision: snapshot.machine.state.revision)
        }

        let prevCapture = lastConfirmedCapture
        let newCapture = snapshot.machine.state.capture
        lastConfirmedCapture = newCapture

        // One-way projection of runner-owned interruption onsets:
        // handles both live `.interrupted` / `.microphoneCoveredOrMuted` / `.needsUserStart`
        // AND coalesced snapshots where an interruption began and ended before UI delivery.
        let sawNewCaptureInterruption = snapshot.captureInterruptionGeneration > lastSeenCaptureInterruptionGeneration
        lastSeenCaptureInterruptionGeneration = snapshot.captureInterruptionGeneration
        let wasAudioInterrupted = isAudioInterruptedOffline
        let isNowAudioInterrupted = snapshot.isAudioInterrupted
        isAudioInterruptedOffline = isNowAudioInterrupted

        if sawNewCaptureInterruption {
            if newCapture == .needsUserStart {
                floatingControlDriver?.notifyMediaServicesReset()
            } else if isNowAudioInterrupted {
                floatingControlDriver?.notifyAudioInterruptionBegan()
            } else {
                // Coalesced onset + recovery between snapshots: disarm and require two taps.
                floatingControlDriver?.notifyAudioInterruptionBegan()
                floatingControlDriver?.notifyAudioInterruptionEnded()
            }
        } else if !wasAudioInterrupted && isNowAudioInterrupted {
            floatingControlDriver?.notifyAudioInterruptionBegan()
        } else if wasAudioInterrupted && !isNowAudioInterrupted {
            floatingControlDriver?.notifyAudioInterruptionEnded()
        } else if newCapture == .needsUserStart && prevCapture != .needsUserStart {
            floatingControlDriver?.notifyMediaServicesReset()
        }

        let newModel = makeBaseModel(from: snapshot)
        let confirmedMuted = snapshot.machine.state.muted

        // Push confirmed state to FloatingControl immediately; runnerQueue already persisted
        // accepted `(muted, requiresTwoTapUnmute)` changes before this snapshot went out.
        if let controller = floatingControlDriver {
            // If a newly accepted mute (e.g. from Mac or app) advanced muteOrder, disarm any
            // active two-tap unmute prompt before syncing confirmed state.
            if confirmedMuted && snapshot.muteOrder > prevMuteOrder {
                controller.notifyExternalMute()
            }
            controller.update(Self.makeFloatingControlInput(from: newModel))
            if snapshot.requiresTwoTapUnmute && !controller.requiresTwoTapUnmute {
                controller.restorePersistedTwoTapRequirement(true)
            }
            persistedRequiresTwoTapUnmute = controller.requiresTwoTapUnmute || snapshot.requiresTwoTapUnmute
        } else {
            let clearedByAcceptedUnmute = lastConfirmedMuted && !confirmedMuted && !snapshot.isAudioInterrupted
            persistedRequiresTwoTapUnmute = snapshot.requiresTwoTapUnmute
                || (persistedRequiresTwoTapUnmute && !clearedByAcceptedUnmute)
        }

        lastConfirmedMuted = confirmedMuted

        model = newModel
        let st = snapshot.machine.state
        floatingWindowCoordinator.reconcile(currentEpoch: st.epoch, wanted: st.wanted)
        syncLiveActivity(snapshot: snapshot, baseModel: newModel)
        drainPendingFloatingWindowOpenIfPossible()
        if isDiagnosticsPresented {
            refreshDiagnosticsText()
        }
        if isCaptureDiagnosticsPresented {
            refreshCaptureDiagnostics()
        }
        #if DEBUG
        if model.isSending {
            runner.markDebugUISendingApplied(
                epoch: snapshot.machine.state.epoch,
                linkID: snapshot.machine.state.active?.id,
                appliedHostNs: DebugHostClock.nowNs()
            )
        }
        #endif
    }

    private func syncLiveActivityFromCurrentSnapshot() {
        syncLiveActivity(snapshot: lastRunnerSnapshot, baseModel: model)
    }

    private func syncLiveActivity(snapshot: SenderRunnerSnapshot, baseModel: iPadSenderModel) {
        let st = snapshot.machine.state
        #if DEBUG
        let activityModel = debugEffectiveLiveActivityModel(baseModel: baseModel, snapshot: snapshot)
        #else
        let activityModel = baseModel
        #endif
        liveActivityManager.applyConfirmedSnapshot(
            epoch: st.epoch,
            captureStarted: st.captureStarted,
            model: activityModel,
            confirmedCaptureMuted: snapshot.confirmedCaptureMuted,
            muteOrder: snapshot.muteOrder,
            showFloatingWindowButton: isFloatingWindowButtonAvailable
        )
    }

    func rebuildModel() {
        let newModel = makeBaseModel(from: lastRunnerSnapshot)
        model = newModel
        if let controller = floatingControlDriver {
            controller.update(Self.makeFloatingControlInput(from: newModel))
        }
        if isDiagnosticsPresented {
            refreshDiagnosticsText()
        }
        if isCaptureDiagnosticsPresented {
            refreshCaptureDiagnostics()
        }
    }

    private func makeBaseModel(from snap: SenderRunnerSnapshot) -> iPadSenderModel {
        let summary: PairedMacSummary? = currentPeer.map { peer in
            PairedMacSummary(
                revision: peer.revision,
                name: peer.name,
                endpoint: peer.endpoint ?? "",
                pendingMacConfirmation: pendingMacConfirmation
            )
        }
        return iPadSenderModel.from(
            machineState: snap.machine.state,
            pairedMac: summary,
            inputLevelDBFS: Double(snap.inputLevelDBFS),
            networkQuality: snap.networkQuality,
            settings: settings,
            nowMs: max(snap.nowMs, clock.nowMs()),
            muteOrder: snap.muteOrder,
            isAudioInterrupted: snap.isAudioInterrupted,
            confirmedCaptureMuted: snap.confirmedCaptureMuted,
            recoveryReason: snap.recoveryReason,
            haltReason: snap.haltReason,
            storeErrorMessage: snap.storeErrorMessage,
            routeRestartNotice: fanOut?.restartNoticeText,
            credentialMetadataUnavailable: pairingController?.needsMetadataRecovery ?? false
        )
    }

    private func startUIRefreshTimer() {
        // Never synchronously enter the runner from the MainActor UI refresh timer.
        // Request an asynchronous telemetry snapshot publish and refresh read-only capture meters directly.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(200), leeway: .milliseconds(30))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if self.lastRunnerSnapshot.machine.state.wanted || self.isDiagnosticsPresented || self.isCaptureDiagnosticsPresented {
                self.runner.requestTelemetryRefreshAsync()
                if self.isCaptureDiagnosticsPresented {
                    self.refreshCaptureDiagnostics()
                }
            }
        }
        uiRefreshTimer = timer
        timer.resume()
    }

    private static func isInterruptedCaptureState(_ state: CaptureState) -> Bool {
        SenderEffectRunner.isInterruptedCaptureState(state)
    }

    private static func loadOrCreateDeviceID(userDefaults: UserDefaults) -> DeviceID {
        if let data = userDefaults.data(forKey: deviceIDDefaultsKey),
           let existing = DeviceID(bytes: Array(data))
        {
            return existing
        }
        let randomBytes = (try? SystemRandomSource().bytes(count: Timing.deviceIDBytes))
            ?? Data((0..<Timing.deviceIDBytes).map { _ in UInt8.random(in: 0...255) })
        userDefaults.set(randomBytes, forKey: deviceIDDefaultsKey)
        return DeviceID(bytes: Array(randomBytes))!
    }

    private static func loadVoiceProcessing(userDefaults: UserDefaults) -> VoiceProcessing {
        guard let raw = userDefaults.string(forKey: voiceProcessingDefaultsKey),
              let vp = VoiceProcessing(rawValue: raw)
        else {
            return .off
        }
        return vp
    }

    private static func sanitizedDeviceName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = trimmed.isEmpty ? "iPad" : trimmed
        var utf8 = Array(candidate.utf8)
        if utf8.count <= Timing.maxNameBytes {
            return candidate
        }
        utf8 = Array(utf8.prefix(Timing.maxNameBytes))
        while !utf8.isEmpty {
            if let s = String(bytes: utf8, encoding: .utf8), !s.isEmpty {
                return s
            }
            utf8.removeLast()
        }
        return "iPad"
    }
}
