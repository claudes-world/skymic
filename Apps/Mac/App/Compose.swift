// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import AVFoundation
import Darwin
import Foundation
import MicLinkCore
import MicLinkRTC
import MicLinkSignaling
import MicOutput
import Observation
import ServiceManagement

// MARK: - Mac App Composition Root (Construction & Wiring Only)

@MainActor
@Observable
final class MacAppComposer {
    private static let deviceIDDefaultsKey = "do.claude.skymic.mac.deviceID"

    var model: MacReceiverModel
    var pairingSheet: PairingSheetModel = PairingSheetModel(status: .unavailable("Checking Tailscale…"))
    var pairingWindowDismissToken: UInt64 = 0
    var diagnosticsText: String = ""

    @ObservationIgnored private var openPairingWindowHandler: (@MainActor () -> Void)?
    @ObservationIgnored private var dismissPairingWindowHandler: (@MainActor () -> Void)?
    @ObservationIgnored private weak var observedPairingWindow: NSWindow?

    @ObservationIgnored let clock = ContinuousMonotonicClock()
    @ObservationIgnored let pairingStore: KeychainPairingStore
    @ObservationIgnored let executor: CoreCredentialExecutor
    @ObservationIgnored let listener: SignalingListener
    @ObservationIgnored let blackHoleOutput: BlackHoleOutput
    @ObservationIgnored let sampleAnalyzer: OutputSampleAnalyzer
    @ObservationIgnored let runner: ReceiverEffectRunner
    @ObservationIgnored var pairingCoordinator: MacPairingCoordinator!
    @ObservationIgnored private var snapshotCoalescer: LatestSnapshotCoalescer<ReceiverRunnerSnapshot>!
    @ObservationIgnored let analyzedOutput: AnalyzedLoopbackOutput
    @ObservationIgnored let playoutRouter: PlayoutRouter
    @ObservationIgnored private let idleBlackHoleWatcher = IdleBlackHolePresenceWatcher()
    @ObservationIgnored private let pathMonitor = DeduplicatingPathMonitor(label: "do.claude.skymic.mac.pathmonitor")
    @ObservationIgnored private nonisolated(unsafe) var workspaceObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var uiRefreshTimer: DispatchSourceTimer?
    @ObservationIgnored private nonisolated(unsafe) var realtimeActivity: NSObjectProtocol?

    @ObservationIgnored var lastRunnerSnapshot: ReceiverRunnerSnapshot
    @ObservationIgnored private var lastAppliedSnapshotGeneration: UInt64 = 0
    @ObservationIgnored var pairedDeviceSummary: PairedDeviceSummary?
    @ObservationIgnored private var credentialErrorMessage: String?
    @ObservationIgnored private var lastAppliedCredentialSequence: UInt64 = 0
    @ObservationIgnored private var summaryRetryTask: Task<Void, Never>?
    @ObservationIgnored private var launchAtLoginEnabled: Bool = false
    @ObservationIgnored private let listenPort: UInt16
    @ObservationIgnored private var terminationCoordinator: MacTerminationCoordinator?

    #if DEBUG
    @ObservationIgnored let debugState = MacDebugState()
    #endif

    init() {
        _ = Darwin.signal(SIGPIPE, SIG_IGN)
        let localID = Self.loadOrCreateDeviceID()
        let localName = Self.sanitizedHostName()

        let envPort = ProcessInfo.processInfo.environment["MICLINK_PORT"].flatMap(UInt16.init)
        let candidatePort = envPort ?? Timing.defaultPort
        self.listenPort = candidatePort >= Timing.minPort ? candidatePort : Timing.defaultPort

        #if DEBUG
        let keychainService = Self.debugKeychainServiceOverride() ?? "do.claude.skymic.mac.pairing"
        #else
        let keychainService = "do.claude.skymic.mac.pairing"
        #endif
        let store = KeychainPairingStore(
            service: keychainService,
            account: "credentials-v1"
        )
        self.pairingStore = store

        let signalingClock = ContinuousSignalingClock()
        let diagnostics = ReceiverDiagnosticsLog()
        #if DEBUG
        let analyzer = OutputSampleAnalyzer(clock: self.clock, debugObserver: self.debugState.outputProbe)
        #else
        let analyzer = OutputSampleAnalyzer(clock: self.clock)
        #endif
        self.sampleAnalyzer = analyzer

        let bhOutput = BlackHoleOutput()
        self.blackHoleOutput = bhOutput
        let analyzed = AnalyzedLoopbackOutput(inner: bhOutput, analyzer: analyzer)
        self.analyzedOutput = analyzed
        let playoutRouter = PlayoutRouter(output: analyzed)
        self.playoutRouter = playoutRouter

        final class RunnerBridge: @unchecked Sendable {
            weak var runner: ReceiverEffectRunner?
            weak var composer: MacAppComposer?
        }
        let bridge = RunnerBridge()

        let coreCallbacks = CoreServerCallbacks(
            onCodeExpired: { codeToken in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        bridge.composer?.handlePairingCodeExpired(codeToken: codeToken)
                    }
                }
            },
            onCodeVoided: { codeToken in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        bridge.composer?.handlePairingCodeVoided(codeToken: codeToken)
                    }
                }
            },
            onStagedPending: { codeToken, revision, _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        bridge.composer?.handlePairingStagedPending(codeToken: codeToken, revision: revision)
                    }
                }
            },
            onPendingExpired: { revision in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        bridge.composer?.handlePairingPendingExpired(revision: revision)
                    }
                }
            },
            onPromoted: { revision, _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        bridge.composer?.handlePairingPromoted(revision: revision)
                    }
                }
            },
            onForgot: { revision, cancelledCodeToken, invalidatedRevisions in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        bridge.composer?.handlePairingForgot(
                            revision: revision,
                            cancelledCodeToken: cancelledCodeToken,
                            invalidatedRevisions: invalidatedRevisions
                        )
                    }
                }
            },
            onCredentialChanged: { activeRevision, _ in
                // Deliver credential change synchronously before releasing the transaction.
                bridge.runner?.sendSync(.credential(active: activeRevision))
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        bridge.composer?.handleAuthoritativeCredentialChanged(activeRevision: activeRevision)
                    }
                }
            },
            onStorageFailed: { errorMessage in
                bridge.runner?.send(.storeFailed(errorMessage))
            }
        )

        let executor = CoreCredentialExecutor(
            localID: localID,
            localName: localName,
            store: store,
            clock: signalingClock,
            callbacks: coreCallbacks
        )
        self.executor = executor

        let listenerCallbacks = SignalingListenerCallbacks(
            onStateChange: { token, state, invalidLinks in
                bridge.runner?.send(.listener(token: token, state, invalidLinks: invalidLinks))
            },
            onListenerFailed: { token in
                bridge.runner?.send(.listenerFailed(token))
            },
            onBoundaryInvalidated: nil,
            onOffer: { linkID, ticket, peer, revision, session, boundary, sdp in
                bridge.runner?.send(
                    .offer(
                        id: linkID,
                        ticket: ticket,
                        peer: peer,
                        revision: revision,
                        session: session,
                        boundary: boundary,
                        sdp: sdp
                    )
                )
            },
            onTicketCancelled: { linkID, ticket in
                bridge.runner?.send(.cancelled(id: linkID, ticket: ticket))
            },
            onReplied: { linkID, ticket, result in
                bridge.runner?.send(.replied(id: linkID, ticket: ticket, result))
            }
        )

        let baseIdentityProvider = TailscaleCLIIdentityProvider()
        #if DEBUG
        let identityProvider = Self.makeDebugIdentityProvider(base: baseIdentityProvider)
        #else
        let identityProvider: any TailscaleIdentityProvider = baseIdentityProvider
        #endif

        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(),
            executor: executor,
            identityProvider: identityProvider,
            interfaceProvider: SystemLocalInterfaceProvider(),
            listenerFactory: BSDTransportListenerFactory(),
            clock: signalingClock,
            callbacks: listenerCallbacks
        )
        self.listener = listener

        let signalingDriver = ProductionReceiverSignalingDriver(listener: listener, executor: executor)
        let rtcFactory = ProductionReceiverRTCLinkFactory(
            router: playoutRouter,
            onCodecLogged: { [clock = self.clock] codec in
                diagnostics.recordCodec(codec, monotonicMs: clock.nowMs())
            }
        )
        let routerAdapter = ProductionPlayoutRouterAdapter(router: playoutRouter)
        let outputDriver = ProductionBlackHoleOutputDriver(output: bhOutput)

        let runner = ReceiverEffectRunner(
            signaling: signalingDriver,
            rtcFactory: rtcFactory,
            router: routerAdapter,
            output: outputDriver,
            clock: self.clock,
            analyzer: analyzer,
            diagnostics: diagnostics
        )
        self.runner = runner

        let initialSnap = ReceiverRunnerSnapshot.initial(nowMs: self.clock.nowMs())
        self.lastRunnerSnapshot = initialSnap
        self.launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
        self.model = MacReceiverModel(
            microphonePermission: Self.currentMicrophonePermission(for: initialSnap.machine.state.output),
            launchAtLogin: self.launchAtLoginEnabled
        )

        self.snapshotCoalescer = LatestSnapshotCoalescer<ReceiverRunnerSnapshot> { [weak self] snapshot in
            self?.applyRunnerSnapshot(snapshot)
        }

        self.pairingCoordinator = MacPairingCoordinator(
            codeController: executor,
            clock: self.clock,
            onSheetChanged: { [weak self] next in
                self?.pairingSheet = next
            },
            onPairingActiveChanged: { [weak runner] active in
                runner?.send(.pairing(active))
            },
            onDismissWindowRequested: { [weak self] in
                self?.dismissPairingWindow()
            }
        )

        bridge.runner = runner
        bridge.composer = self

        let coalescer = self.snapshotCoalescer!
        runner.setObserver { snapshot in
            coalescer.publish(generation: snapshot.generation, snapshot: snapshot)
        }

        Task { [weak self] in
            await self?.bootstrapCredentialsAndBoot()
        }

        idleBlackHoleWatcher.start { [weak runner] present in
            runner?.send(.blackHolePresent(present))
        }

        installWorkspaceObservers()
        pathMonitor.start { [weak runner] in
            runner?.send(.pathChanged)
        }
        startUIRefreshTimer()
        beginRealtimeActivityIfNeeded()

        #if DEBUG
        wireDebugPlayoutInstallObserver()
        startDebugControlServerIfConfigured()
        #endif
    }

    deinit {
        uiRefreshTimer?.cancel()
        summaryRetryTask?.cancel()
        snapshotCoalescer?.stop()
        idleBlackHoleWatcher.stop()
        pathMonitor.stop()
        let wsNC = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            wsNC.removeObserver(obs)
            NotificationCenter.default.removeObserver(obs)
        }
        #if DEBUG
        debugState.stop()
        #endif
        if let activity = realtimeActivity {
            ProcessInfo.processInfo.endActivity(activity)
            realtimeActivity = nil
        }
        runner.shutdown()
    }

    // MARK: - Actions for Views

    func popoverActions(
        openPairingWindow: @escaping @MainActor () -> Void,
        openPermissionWindow: @escaping @MainActor () -> Void,
        openDiagnosticsWindow: @escaping @MainActor () -> Void
    ) -> MacReceiverActions {
        MacReceiverActions(
            onOpenPairing: { [weak self] in
                self?.openPairing()
                openPairingWindow()
                NSApplication.shared.activate(ignoringOtherApps: true)
            },
            onRemovePairedDevice: { [weak self] in
                self?.removePairedDevice()
            },
            onRequestMicrophoneAccess: {
                openPermissionWindow()
                NSApplication.shared.activate(ignoringOtherApps: true)
            },
            onOpenMicrophoneSettings: {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                    NSWorkspace.shared.open(url)
                }
            },
            onToggleLaunchAtLogin: { [weak self] enabled in
                self?.setLaunchAtLogin(enabled)
            },
            onRetryCredentialLoad: { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.syncCredentialsFromExecutor()
                }
            },
            onOpenDiagnostics: { [weak self] in
                self?.refreshDiagnosticsText()
                openDiagnosticsWindow()
                NSApplication.shared.activate(ignoringOtherApps: true)
            },
            onQuit: { [weak self] in
                self?.quitCleanly()
            }
        )
    }

    func pairingSheetActions(closeWindow: @escaping @MainActor () -> Void) -> MacReceiverActions {
        MacReceiverActions(
            onCopyPairingText: { [weak self] text in
                self?.pairingCoordinator.copyPairingText(text)
            },
            onRegeneratePairingCode: { [weak self] in
                guard let self else { return }
                self.pairingCoordinator.issueNewCode(
                    endpoint: self.model.listenerEndpointText,
                    replacingDeviceName: self.pairedDeviceSummary?.name
                )
            },
            onClosePairingSheet: { [weak self] in
                self?.closePairing()
                closeWindow()
            }
        )
    }

    func permissionSheetActions(closeWindow: @escaping @MainActor () -> Void) -> MacReceiverActions {
        MacReceiverActions(
            onRequestMicrophoneAccess: { [weak self] in
                closeWindow()
                Task { @MainActor [weak self] in
                    _ = await AVCaptureDevice.requestAccess(for: .audio)
                    self?.rebuildModel()
                }
            },
            onDismissPermissionPrompt: {
                closeWindow()
            }
        )
    }

    // MARK: - User Actions

    func registerPairingWindowHandlers(
        openWindow: @escaping @MainActor () -> Void,
        dismissWindow: @escaping @MainActor () -> Void
    ) {
        self.openPairingWindowHandler = openWindow
        self.dismissPairingWindowHandler = dismissWindow
    }

    func attachPairingWindow(_ window: NSWindow?) {
        self.observedPairingWindow = window
    }

    var isActualPairingWindowVisible: Bool {
        if let observed = observedPairingWindow, observed.isVisible {
            return true
        }
        return NSApplication.shared.windows.contains { win in
            guard win.isVisible else { return false }
            return win.identifier?.rawValue == Self.pairingWindowIdentifier
                || win.title == "Pair iPad or iPhone"
        }
    }

    static let pairingWindowIdentifier = "miclink-pairing-window"

    func openPairingWindowIfRegistered() {
        openPairingWindowHandler?()
    }

    /// True only when the coordinator has already finished/hidden the pairing session, so a
    /// deferred SwiftUI `.onChange(of: pairingWindowDismissToken)` firing upon window reopen
    /// can never dismiss a newly opened pairing window.
    var shouldDismissPairingWindowOnTokenChange: Bool {
        !pairingCoordinator.isSheetVisible
    }

    func dismissPairingWindow() {
        if let dismiss = dismissPairingWindowHandler {
            dismiss()
        } else {
            pairingWindowDismissToken &+= 1
        }
        if let observed = observedPairingWindow, observed.isVisible {
            observed.close()
        }
        for win in NSApplication.shared.windows where win.isVisible {
            if win.identifier?.rawValue == Self.pairingWindowIdentifier || win.title == "Pair iPad or iPhone" {
                win.close()
            }
        }
    }

    func openPairing() {
        pairingCoordinator.openPairing(
            endpoint: model.listenerEndpointText,
            replacingDeviceName: pairedDeviceSummary?.name
        )
    }

    func closePairing() {
        pairingCoordinator.closePairing()
    }

    func removePairedDevice() {
        guard let revision = pairedDeviceSummary?.revision else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.executor.revokeDevice(revision: revision)
                await self.refreshCredentialSummaryAsync()
            } catch {
                self.credentialErrorMessage = "Could not remove paired device from Keychain. Your current pairing was not changed."
                self.runner.send(.storeFailed("Could not remove paired device from Keychain."))
                self.rebuildModel()
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // Reflect actual system status below.
        }
        launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
        rebuildModel()
    }

    func refreshDiagnosticsText() {
        runner.diagnosticsSnapshotAsync { [weak self] diag in
            let text = diag.exportText()
            Task { @MainActor [weak self] in
                self?.diagnosticsText = text
            }
        }
    }

    func quitCleanly() {
        NSApplication.shared.terminate(nil)
    }

    /// One definitive, idempotent shutdown owned by `MacAppComposer` and invoked from
    /// `MicLinkMacAppDelegate.applicationShouldTerminate`.
    /// Returns `true` if shutdown already completed (`.terminateNow`), or `false` immediately
    /// (`.terminateLater`) while bounded off-MainActor cleanup runs under a 1.5 s deadline.
    func beginDefinitiveShutdown(onFinished: @escaping @MainActor () -> Void) -> Bool {
        let coordinator: MacTerminationCoordinator
        if let existing = terminationCoordinator {
            coordinator = existing
        } else {
            let runnerRef = self.runner
            let outputRef = self.blackHoleOutput
            let listenerRef = self.listener
            let executorRef = self.executor
            #if DEBUG
            let debugStateRef = self.debugState
            #endif
            let created = MacTerminationCoordinator(
                deadlineMs: MacTerminationCoordinator.defaultDeadlineMs,
                retainedResources: [runnerRef, outputRef, listenerRef, executorRef, self.playoutRouter, self.analyzedOutput, self.sampleAnalyzer],
                hooks: MacTerminationCoordinator.CleanupHooks(
                    shutdownRunner: {
                        #if DEBUG
                        if debugStateRef.quitBlockTarget.withLock({ $0 }) == "runner" {
                            debugStateRef.recordQuitHookEntered("runner")
                            let sem = DispatchSemaphore(value: 0)
                            sem.wait()
                        }
                        #endif
                        return runnerRef.shutdown()
                    },
                    stopOutput: { token in
                        #if DEBUG
                        if debugStateRef.quitBlockTarget.withLock({ $0 }) == "output" {
                            debugStateRef.recordQuitHookEntered("output")
                            let sem = DispatchSemaphore(value: 0)
                            sem.wait()
                        }
                        #endif
                        if let token {
                            outputRef.stopAndWait(token: token)
                        }
                    },
                    detachOutputPull: {
                        outputRef.detachPullAndWait()
                    },
                    stopListener: { shutdownListenerToken in
                        #if DEBUG
                        if debugStateRef.quitBlockTarget.withLock({ $0 }) == "listener" {
                            debugStateRef.recordQuitHookEntered("listener")
                            await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
                        }
                        #endif
                        await listenerRef.stop(token: shutdownListenerToken)
                    },
                    stopExecutor: {
                        await executorRef.stop()
                    }
                )
            )
            terminationCoordinator = created
            coordinator = created
        }

        return coordinator.beginShutdown(
            onMainBeforeBackground: {
                self.uiRefreshTimer?.cancel()
                self.uiRefreshTimer = nil
                self.summaryRetryTask?.cancel()
                self.summaryRetryTask = nil
                self.snapshotCoalescer?.stop()
                self.idleBlackHoleWatcher.stop()
                self.pathMonitor.stop()
                let wsNC = NSWorkspace.shared.notificationCenter
                for obs in self.workspaceObservers {
                    wsNC.removeObserver(obs)
                    NotificationCenter.default.removeObserver(obs)
                }
                self.workspaceObservers.removeAll()
                self.pairingCoordinator.closePairing()
                self.endRealtimeActivity()
                #if DEBUG
                self.debugState.stop()
                #endif
            },
            onFinished: onFinished
        )
    }

    // MARK: - Private Setup & Projections

    private func bootstrapCredentialsAndBoot() async {
        // Distinguish Keychain bootstrap read failure from an empty store.
        // `syncAuthoritativeCredential()` synchronously publishes `onCredentialChanged` inside the
        // serialized executor when readable; on failure it arms serialized executor retry instead of
        // finalizing `nil` as authoritative.
        await syncCredentialsFromExecutor()
        runner.send(.boot(listenPort))
    }

    private func syncCredentialsFromExecutor() async {
        summaryRetryTask?.cancel()
        summaryRetryTask = nil
        do {
            let (seq, summary) = try await executor.syncAuthoritativeCredential()
            applyCredentialSummary(summary, sequence: seq)
        } catch {
            credentialErrorMessage = "Could not load paired device from Keychain. Retrying automatically."
            rebuildModel()
            scheduleCredentialSummaryRetryIfNeeded()
        }
    }

    private func handleAuthoritativeCredentialChanged(activeRevision: UUID?) {
        // Immediately drop stale/removed UI metadata even if a follow-up summary read fails.
        if activeRevision == nil {
            pairedDeviceSummary = nil
            credentialErrorMessage = nil
            summaryRetryTask?.cancel()
            summaryRetryTask = nil
            rebuildModel()
        } else if pairedDeviceSummary?.revision != activeRevision {
            pairedDeviceSummary = nil
            rebuildModel()
        }
        refreshCredentialSummaryFromExecutor()
    }

    private func refreshCredentialSummaryFromExecutor() {
        Task { [weak self] in
            await self?.refreshCredentialSummaryAsync()
        }
    }

    func refreshCredentialSummaryAsync() async {
        do {
            let (seq, summary) = try await executor.sequencedCredentialSummary()
            applyCredentialSummary(summary, sequence: seq)
        } catch {
            // Storage failure already forwarded through CoreServerCallbacks.onStorageFailed.
            credentialErrorMessage = "Could not reload paired device from Keychain. Retrying automatically."
            rebuildModel()
            scheduleCredentialSummaryRetryIfNeeded()
        }
    }

    private func applyCredentialSummary(_ summary: CredentialSummary, sequence: UInt64) {
        guard sequence >= lastAppliedCredentialSequence else { return }
        lastAppliedCredentialSequence = sequence
        credentialErrorMessage = nil
        summaryRetryTask?.cancel()
        summaryRetryTask = nil
        if let rev = summary.activeRevision {
            pairedDeviceSummary = PairedDeviceSummary(
                revision: rev,
                name: summary.activePeerName ?? "iPad",
                remoteAddress: lastRunnerSnapshot.activeRemoteAddress,
                hasPendingReplacement: summary.pendingRevision != nil
            )
            pairingCoordinator.updateSucceededDeviceName(summary.activePeerName)
        } else {
            pairedDeviceSummary = nil
        }
        rebuildModel()
    }

    private func scheduleCredentialSummaryRetryIfNeeded() {
        guard summaryRetryTask == nil else { return }
        summaryRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1_000))
            guard let self, !Task.isCancelled else { return }
            self.summaryRetryTask = nil
            let needsBootstrap = await self.executor.hasPendingAuthoritativeBootstrapSync
            if needsBootstrap {
                await self.syncCredentialsFromExecutor()
            } else if self.credentialErrorMessage != nil {
                await self.refreshCredentialSummaryAsync()
            }
        }
    }

    private func reconcileCredentialsAfterWake() async {
        await executor.tickPairing()
        let needsBootstrap = await executor.hasPendingAuthoritativeBootstrapSync
        if needsBootstrap || credentialErrorMessage != nil {
            await syncCredentialsFromExecutor()
        } else {
            await refreshCredentialSummaryAsync()
        }
    }

    private func handlePairingCodeExpired(codeToken: UInt64) {
        pairingCoordinator.handleCodeExpired(codeToken: codeToken, replacingDeviceName: pairedDeviceSummary?.name)
    }

    private func handlePairingCodeVoided(codeToken: UInt64) {
        pairingCoordinator.handleCodeVoided(codeToken: codeToken, replacingDeviceName: pairedDeviceSummary?.name)
    }

    private func handlePairingStagedPending(codeToken: UInt64, revision: UUID) {
        pairingCoordinator.handleStagedPending(
            codeToken: codeToken,
            revision: revision,
            replacingDeviceName: pairedDeviceSummary?.name
        )
        refreshCredentialSummaryFromExecutor()
    }

    private func handlePairingPendingExpired(revision: UUID) {
        pairingCoordinator.handlePendingExpired(revision: revision, replacingDeviceName: pairedDeviceSummary?.name)
        refreshCredentialSummaryFromExecutor()
    }

    private func handlePairingPromoted(revision: UUID) {
        pairingCoordinator.handlePromoted(revision: revision)
        refreshCredentialSummaryFromExecutor()
    }

    private func handlePairingForgot(
        revision: UUID,
        cancelledCodeToken: UInt64?,
        invalidatedRevisions: [UUID]
    ) {
        pairingCoordinator.handleForgot(
            revision: revision,
            cancelledCodeToken: cancelledCodeToken,
            invalidatedRevisions: invalidatedRevisions
        )
        refreshCredentialSummaryFromExecutor()
    }

    func applyRunnerSnapshot(_ snapshot: ReceiverRunnerSnapshot) {
        guard snapshot.generation >= lastAppliedSnapshotGeneration else { return }
        lastAppliedSnapshotGeneration = snapshot.generation
        lastRunnerSnapshot = snapshot
        if let existing = pairedDeviceSummary {
            pairedDeviceSummary = PairedDeviceSummary(
                revision: existing.revision,
                name: existing.name,
                remoteAddress: snapshot.activeRemoteAddress,
                hasPendingReplacement: existing.hasPendingReplacement
            )
        }
        rebuildModel()
    }

    private func rebuildModel() {
        let snap = lastRunnerSnapshot
        model = MacReceiverModel.from(
            receiver: snap.machine,
            pairedDevice: pairedDeviceSummary,
            telemetry: snap.telemetry,
            microphonePermission: Self.currentMicrophonePermission(for: snap.machine.state.output),
            launchAtLogin: launchAtLoginEnabled,
            pairingSheet: pairingCoordinator.isSheetVisible ? pairingSheet : nil,
            credentialErrorMessage: credentialErrorMessage,
            nowMs: clock.nowMs()
        )
        if pairingCoordinator.isSheetVisible, let endpoint = model.listenerEndpointText {
            pairingCoordinator.updateCountdown(endpoint: endpoint, replacingDeviceName: pairedDeviceSummary?.name)
        }
    }

    private func installWorkspaceObservers() {
        let wsNC = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            wsNC.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleSystemSleep()
                }
            }
        )
        workspaceObservers.append(
            wsNC.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleSystemWake()
                }
            }
        )
    }

    func handleSystemSleep() {
        pairingCoordinator.handleSleep(replacingDeviceName: pairedDeviceSummary?.name)
        endRealtimeActivity()
        runner.send(.sleep)
    }

    func handleSystemWake() {
        beginRealtimeActivityIfNeeded()
        runner.send(.wake)
        let runnerRef = self.runner
        idleBlackHoleWatcher.sampleNow { present in
            runnerRef.send(.blackHolePresent(present))
        }
        Task { @MainActor [weak self] in
            await self?.reconcileCredentialsAfterWake()
        }
    }

    private func beginRealtimeActivityIfNeeded() {
        guard realtimeActivity == nil else { return }
        realtimeActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "SkyMic real-time audio receiver into BlackHole 2ch"
        )
    }

    private func endRealtimeActivity() {
        if let activity = realtimeActivity {
            ProcessInfo.processInfo.endActivity(activity)
            realtimeActivity = nil
        }
    }

    private func startUIRefreshTimer() {
        // Never synchronously enter `runnerQueue` from the MainActor UI refresh timer.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(200), leeway: .milliseconds(30))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.runner.requestTelemetryRefreshAsync()
        }
        uiRefreshTimer = timer
        timer.resume()
    }

    private static func currentMicrophonePermission(for output: OutputState) -> MicrophonePermissionState {
        if case .failed(let detail) = output {
            let lower = detail.lowercased()
            if lower.contains("permission") || lower.contains("authoriz") || lower.contains("denied") {
                switch AVCaptureDevice.authorizationStatus(for: .audio) {
                case .authorized:
                    return .granted
                case .denied, .restricted:
                    return .denied
                case .notDetermined:
                    return .needsExplanation
                @unknown default:
                    return .needsExplanation
                }
            }
        }
        return .granted
    }

    private static func loadOrCreateDeviceID() -> DeviceID {
        if let data = UserDefaults.standard.data(forKey: deviceIDDefaultsKey),
           let existing = DeviceID(bytes: Array(data))
        {
            return existing
        }
        let randomBytes = (try? SystemRandomSource().bytes(count: Timing.deviceIDBytes))
            ?? Data((0..<Timing.deviceIDBytes).map { _ in UInt8.random(in: 0...255) })
        UserDefaults.standard.set(randomBytes, forKey: deviceIDDefaultsKey)
        return DeviceID(bytes: Array(randomBytes))!
    }

    private static func sanitizedHostName() -> String {
        let raw = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = trimmed.isEmpty ? "Mac" : trimmed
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
        return "Mac"
    }
}
