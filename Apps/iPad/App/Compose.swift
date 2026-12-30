// SPDX-License-Identifier: MIT

import Darwin
import Foundation
import MicCapture
import MicLinkCore
import MicLinkRTC
import MicLinkSignaling
import Observation
import UIKit

// MARK: - iPad App Composition Root (Construction & Wiring Only)

@MainActor
@Observable
final class iPadAppComposer {
    private static let deviceIDDefaultsKey = "do.claude.skymic.deviceID"
    private static let voiceProcessingDefaultsKey = "do.claude.skymic.voiceProcessing"
    private static let bluetoothMicDefaultsKey = "do.claude.skymic.bluetoothMic"

    var model: iPadSenderModel
    var isPairingPresented: Bool = false
    var isDiagnosticsPresented: Bool = false
    var isCaptureDiagnosticsPresented: Bool = false
    var pairingModel: PairingFlowModel = PairingFlowModel(step: .entry(addressText: "", codeText: ""))
    var diagnosticsText: String = ""

    let linkedCaptureDiagnostics: LinkedCaptureDiagnosticsObserver

    @ObservationIgnored let capture: MicrophoneCapture
    @ObservationIgnored let runner: SenderEffectRunner
    @ObservationIgnored let pairingStore: KeychainPairingStore
    @ObservationIgnored private let fanOut: CaptureFanOut
    @ObservationIgnored private let clock = ContinuousMonotonicClock()
    @ObservationIgnored private let pathMonitor = DeduplicatingPathMonitor(label: "do.claude.skymic.pathmonitor")
    @ObservationIgnored private let lifecycleMonitor = SenderLifecycleMonitor()
    @ObservationIgnored var pairingController: iPadPairingController!
    @ObservationIgnored private var snapshotCoalescer: LatestSnapshotCoalescer<SenderRunnerSnapshot>!
    @ObservationIgnored private var uiRefreshTimer: DispatchSourceTimer?
    @ObservationIgnored private var didShutDown: Bool = false
    @ObservationIgnored private nonisolated(unsafe) var terminateObserver: NSObjectProtocol?

    @ObservationIgnored var currentPeer: PeerRecord?
    @ObservationIgnored private var pendingMacConfirmation: Bool = false
    @ObservationIgnored var settings: CaptureSettings
    @ObservationIgnored private var lastRunnerSnapshot: SenderRunnerSnapshot
    @ObservationIgnored private var lastAppliedSnapshotGeneration: UInt64 = 0

    #if DEBUG
    @ObservationIgnored let debugState = iPadDebugState()
    #endif

    init() {
        _ = Darwin.signal(SIGPIPE, SIG_IGN)
        #if targetEnvironment(simulator)
        precondition(
            MicrophoneCapture.isSimulatorToneEnabled,
            "iPad Simulator builds must enable -DMICLINK_SIMULATOR_TONE so a real microphone is never opened."
        )
        #endif

        let localID = Self.loadOrCreateDeviceID()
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
        self.pairingStore = pairingStore

        let savedVP = Self.loadVoiceProcessing()
        let savedBT = UserDefaults.standard.bool(forKey: Self.bluetoothMicDefaultsKey)
        let initialSettings = CaptureSettings(voiceProcessing: savedVP, bluetoothMic: savedBT)
        self.settings = initialSettings

        let capture = MicrophoneCapture()
        self.capture = capture
        self.fanOut = CaptureFanOut(stream: capture)
        // Single linked MicrophoneCapture owner and read-only in-memory diagnostics.
        self.linkedCaptureDiagnostics = LinkedCaptureDiagnosticsObserver(capture: capture)

        let signalingClock = ContinuousSignalingClock()
        #if DEBUG
        let connectionFactory = Self.makeDebugConnectionFactory(debugState: self.debugState)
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

        let diagnostics = SenderDiagnosticsLog()
        let rtcFactory = ProductionSenderRTCLinkFactory(
            fanOut: self.fanOut,
            onCodecLogged: { [clock = self.clock] codec in
                diagnostics.recordCodec(codec, monotonicMs: clock.nowMs())
            }
        )
        let captureDriver = ProductionSenderCaptureDriver(capture: capture)

        let runner = SenderEffectRunner(
            localID: localID,
            store: pairingStore,
            capture: captureDriver,
            signaling: signalingDriver,
            rtcFactory: rtcFactory,
            clock: self.clock,
            diagnostics: diagnostics
        )
        self.runner = runner

        self.lastRunnerSnapshot = SenderRunnerSnapshot.initial(nowMs: self.clock.nowMs())
        self.model = iPadSenderModel(settings: initialSettings)

        self.snapshotCoalescer = LatestSnapshotCoalescer<SenderRunnerSnapshot> { [weak self] snapshot in
            self?.applyRunnerSnapshot(snapshot)
        }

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
            signalingDriver: signalingDriver,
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

        let coalescer = self.snapshotCoalescer!
        #if DEBUG
        let debugStateRef = self.debugState
        runner.setObserver { snapshot in
            let delayMs = debugStateRef.snapshotDeliveryDelayMs.withLock { $0 }
            if delayMs > 0 {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(Int(clamping: delayMs))) {
                    coalescer.publish(generation: snapshot.generation, snapshot: snapshot)
                }
            } else {
                coalescer.publish(generation: snapshot.generation, snapshot: snapshot)
            }
        }
        #else
        runner.setObserver { snapshot in
            coalescer.publish(generation: snapshot.generation, snapshot: snapshot)
        }
        #endif

        runner.send(.settings(initialSettings))
        pairingController.loadInitialCredential()

        let isActive = UIApplication.shared.applicationState == .active
        capture.setAppActive(isActive)
        runner.send(.foreground(isActive))

        lifecycleMonitor.start { [weak self] active in
            guard let self else { return }
            self.capture.setAppActive(active)
            self.runner.send(.foreground(active))
            if active {
                self.pairingController.retryMetadataRefreshIfNeeded()
            }
        }
        pathMonitor.start { [weak runner] in
            runner?.send(.pathChanged)
        }
        startUIRefreshTimer()

        terminateObserver = NotificationCenter.default.addObserver(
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

    deinit {
        if let terminateObserver {
            NotificationCenter.default.removeObserver(terminateObserver)
        }
        uiRefreshTimer?.cancel()
        snapshotCoalescer?.stop()
        pathMonitor.stop()
        lifecycleMonitor.stop()
        #if DEBUG
        debugState.stop()
        #endif
        runner.shutdown()
    }

    /// One definitive, idempotent shutdown path for the iPad composer.
    func shutdown() {
        guard !didShutDown else { return }
        didShutDown = true
        if let terminateObserver {
            NotificationCenter.default.removeObserver(terminateObserver)
            self.terminateObserver = nil
        }
        uiRefreshTimer?.cancel()
        uiRefreshTimer = nil
        snapshotCoalescer?.stop()
        pathMonitor.stop()
        lifecycleMonitor.stop()
        linkedCaptureDiagnostics.detach()
        pairingController?.shutdown()
        #if DEBUG
        debugState.stop()
        #endif
        runner.shutdown()
    }

    // MARK: - Actions for Views

    var senderActions: LinkedSenderActions {
        LinkedSenderActions(
            onStart: { [weak self] in self?.start() },
            onStop: { [weak self] in self?.stop() },
            onToggleMute: { [weak self] in self?.toggleMute() },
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
        let isActive = UIApplication.shared.applicationState == .active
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

    func toggleMute() {
        // Compute inverse on the serialized runner queue from authoritative machine state.
        runner.toggleMute()
    }

    func changeVoiceProcessing(_ value: VoiceProcessing) {
        guard settings.voiceProcessing != value else { return }
        settings.voiceProcessing = value
        UserDefaults.standard.set(value.rawValue, forKey: Self.voiceProcessingDefaultsKey)
        runner.send(.settings(settings))
        rebuildModel()
    }

    func toggleBluetoothMic(_ enabled: Bool) {
        guard settings.bluetoothMic != enabled else { return }
        settings.bluetoothMic = enabled
        UserDefaults.standard.set(enabled, forKey: Self.bluetoothMicDefaultsKey)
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

    // MARK: - State Projection

    func applyRunnerSnapshot(_ snapshot: SenderRunnerSnapshot) {
        guard snapshot.generation >= lastAppliedSnapshotGeneration else { return }
        lastAppliedSnapshotGeneration = snapshot.generation
        lastRunnerSnapshot = snapshot
        if snapshot.machine.isConnected {
            pairingController.clearPendingMacConfirmationIfConnected(revision: snapshot.machine.state.revision)
        }
        rebuildModel()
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

    private func rebuildModel() {
        let snap = lastRunnerSnapshot
        let summary: PairedMacSummary? = currentPeer.map { peer in
            PairedMacSummary(
                revision: peer.revision,
                name: peer.name,
                endpoint: peer.endpoint ?? "",
                pendingMacConfirmation: pendingMacConfirmation
            )
        }
        model = iPadSenderModel.from(
            machineState: snap.machine.state,
            pairedMac: summary,
            inputLevelDBFS: Double(snap.inputLevelDBFS),
            networkQuality: snap.networkQuality,
            settings: settings,
            nowMs: clock.nowMs(),
            recoveryReason: snap.recoveryReason,
            haltReason: snap.haltReason,
            storeErrorMessage: snap.storeErrorMessage,
            credentialMetadataUnavailable: pairingController.needsMetadataRecovery
        )
        if isDiagnosticsPresented {
            refreshDiagnosticsText()
        }
        if isCaptureDiagnosticsPresented {
            refreshCaptureDiagnostics()
        }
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

    private static func loadVoiceProcessing() -> VoiceProcessing {
        guard let raw = UserDefaults.standard.string(forKey: voiceProcessingDefaultsKey),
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
