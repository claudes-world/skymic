// SPDX-License-Identifier: MIT

import Darwin
import Foundation
import MicLinkCore
import os

// MARK: - Strict One-Way Queue & Lock Order (R3 — Playout & Capture)
//
// Every synchronous call across `PlayoutRouter`, `PlayoutDeviceAdapter`, `CaptureFanOut`,
// `CaptureDeviceAdapter`, and `CaptureAudioGate` MUST follow this strict partial order
// (lower numbers may synchronously call higher numbers; NEVER the reverse):
//
// Playout side:
//   1. External callers (`route`, `register`, `unregister`, `setOutput`, `routedAdapter`,
//      `isOutputRunning`, `RTCLink.close`) and `LoopbackOutput.onStreamEvent` (`handleOutputStreamEvent`)
//        -> `PlayoutRouter.controlQueue.sync` (state-only: mutates wish/state, posts async;
//           NEVER waits for callbacks, drain threads, ADM `dispatchSync`, or `output.replacePull`).
//   2. `PlayoutRouter.transitionQueue` (serial; sole owner of `output.replacePull` and active ADM
//      `dispatchSync` transitions)
//        -> `PlayoutRouter.controlQueue.sync` (brief state snapshot / commit only)
//        -> `LoopbackOutput.replacePull(...)` (called ONLY while holding NO lock and NO `controlQueue`)
//        -> WebRTC ADM thread `delegate.dispatchSync` (called ONLY while holding NO lock and NO `controlQueue`)
//   3. `PlayoutRouter.reclaimQueue` (ONE serial background reclaimer per router, R2)
//        -> holds NO lock and NO other queue while polling pending retired adapters without a deadline
//           until drain thread and pull lease reach 0, then clears pointers and marks `.reclaimed`.
//   4. `PlayoutDeviceAdapter.stateLock` (leaf `OSAllocatedUnfairLock`; NEVER calls out).
//   5. `PlayoutPullCore.configLock` (leaf `OSAllocatedUnfairLock`; non-RT control/reclaim only, NEVER calls out).
//   6. `PlayoutDrainRunner.lock` (leaf `OSAllocatedUnfairLock`; NEVER calls out).
//   7. `PlayoutResourceAccounting.lock` (leaf `OSAllocatedUnfairLock`; NEVER calls out).
//
// Capture side:
//   1. External callers (`makeAdapter`, `detach`, `reconcileSinkSynchronously`, `RTCLink.close`)
//      and `AudioCaptureStream.onStreamEvent` (`handleStreamEvent`)
//        -> `CaptureFanOut.sinkControlQueue.sync` (`reconcileSinkSynchronously` ONLY, never from ADM)
//        -> `AudioCaptureStream.replaceSink(...)` (ONLY on `sinkControlQueue`, holding NO locks)
//        -> WebRTC ADM thread `delegate.dispatchSync` (ONLY during `.willStart` / `startRecording`,
//           holding NO locks and NO fan-out queues)
//   2. `CaptureFanOut.reclaimQueue` (ONE serial background reclaimer per fan-out, R2)
//        -> holds NO lock and NO other queue while polling pending retired slots without a deadline
//           until `slot.lease.inFlightCount == 0`, then clears pointers and frees the slot.
//   3. `CaptureFanOut.stateLock` (short lock; calls ONLY leaf `CaptureFanOutSlot.ownershipLock`).
//   4. `CaptureAudioGate.stateLock` (short lock; calls ONLY leaf `CaptureFanOutSlot.ownershipLock`;
//      NEVER waits, NEVER enters any queue, NEVER calls `CaptureFanOut` or ADM `dispatchSync`).
//   5. `CaptureFanOutSlot.ownershipLock` (leaf `OSAllocatedUnfairLock`; NEVER waits, NEVER calls out).
//   (Sole R2 bounded wait: `CaptureAudioGate.setExternalGate(false)` / `LinkAudioAuthorization`
//    revocation waits <= 100 ms OUTSIDE all locks and queues for admitted capture deliveries to end.)
//
// Async-only callers (NEVER enter router or fan-out queues synchronously):
//   - Audio IO threads (capture & playout): 100% lock-free, wait-free, allocation-free (atomics only).
//   - Drain thread (`PlayoutDrainRunner`): lock-free pull; on exit posts `PlayoutRouter.controlQueue.async`.
//   - WebRTC ADM thread (`initialize`, `startPlayout`/`stopPlayout`, `startRecording`/`stopRecording`,
//     `terminateDevice`): touches only leaf locks + atomic `retireAtomically()`/`retireSynchronously()`,
//     posts async to router/fan-out queues (`controlQueue.async`, `sinkControlQueue.async`, `reclaimQueue.async`).

/// Serializes playout routing from isolated `PlayoutDeviceAdapter` instances into one `LoopbackOutput`
/// using R1 (retire, never reuse), R2 (one serial background reclaimer), R3 (one-way queue order),
/// and R4 (wish vs reality single idempotent reconcile).
public final class PlayoutRouter: @unchecked Sendable {
    #if DEBUG
    /// DEBUG-only observer invoked on `transitionQueue` (off all locks/controlQueue) right when a
    /// device pull is installed (or detached when `adapter == nil`), providing the exact
    /// host-monotonic installation timestamp.
    public var debugOnPullInstalled: (@Sendable (_ adapter: PlayoutDeviceAdapter?, _ installedHostNs: UInt64) -> Void)? {
        get { debugOnPullInstalledLock.withLock { debugOnPullInstalledStorage } }
        set { debugOnPullInstalledLock.withLock { debugOnPullInstalledStorage = newValue } }
    }
    private let debugOnPullInstalledLock = NSLock()
    private var debugOnPullInstalledStorage: (@Sendable (PlayoutDeviceAdapter?, UInt64) -> Void)?
    #endif

    private let controlQueue = DispatchQueue(label: "MicLinkRTC.PlayoutRouter.control")
    private let controlQueueKey = DispatchSpecificKey<UInt8>()
    private let transitionQueue = DispatchQueue(label: "MicLinkRTC.PlayoutRouter.transition", qos: .userInitiated)
    private let reclaimQueue = DispatchQueue(label: "MicLinkRTC.PlayoutRouter.reclaim", qos: .utility)

    // All mutable state below is accessed strictly on `controlQueue` (state-only; never blocks).
    private var output: (any LoopbackOutput)?
    private var outputRunning: Bool = false
    private var outputTiming: StreamTiming = PlayoutDeviceAdapter.defaultTimerTiming
    private var outputEpoch: UInt64 = 1

    private var adapters: [ObjectIdentifier: PlayoutDeviceAdapter] = [:]
    private var wantedRouteID: ObjectIdentifier?

    private var installedAdapter: PlayoutDeviceAdapter?
    private var installedOutput: (any LoopbackOutput)?
    private var installedOutputEpoch: UInt64 = 0
    private var pendingRetiredRetentions: [ObjectIdentifier: AnyObject] = [:]

    private var reconciling: Bool = false
    private var reconcilePending: Bool = false

    private func syncControlQueue<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: controlQueueKey) != nil {
            return body()
        }
        return controlQueue.sync(execute: body)
    }

    public init(output: (any LoopbackOutput)? = nil) {
        self.controlQueue.setSpecific(key: controlQueueKey, value: 1)
        self.output = output
        if let output {
            output.onStreamEvent = { [weak self] event in
                self?.handleOutputStreamEvent(event)
            }
        }
    }

    deinit {
        if let installed = installedAdapter {
            installed.retireAtomically()
            #if DEBUG
            PlayoutResourceAccounting.shared.routerPullUninstalled()
            #endif
            installedAdapter = nil
        }
        if let out = installedOutput {
            out.onStreamEvent = nil
            out.replacePull(nil)
            installedOutput = nil
        }
        if let out = output {
            out.onStreamEvent = nil
            out.replacePull(nil)
            output = nil
        }
    }

    // MARK: - Public API (unchanged)

    public func makeAdapter() -> PlayoutDeviceAdapter {
        let adapter = PlayoutDeviceAdapter(router: self)
        register(adapter)
        return adapter
    }

    public func register(_ adapter: PlayoutDeviceAdapter) {
        adapter.bindRouter(self)
        syncControlQueue {
            guard !adapter.isRetired else { return }
            adapters[ObjectIdentifier(adapter)] = adapter
            scheduleReconcileOnControlQueue()
        }
    }

    public func unregister(_ adapter: PlayoutDeviceAdapter) {
        retireAdapter(adapter, retainUntilReclaimed: nil)
    }

    public func setOutput(_ newOutput: (any LoopbackOutput)?) {
        syncControlQueue {
            if let old = output {
                old.onStreamEvent = nil
            }
            output = newOutput
            outputRunning = false
            outputEpoch &+= 1
            if let newOutput {
                newOutput.onStreamEvent = { [weak self] event in
                    self?.handleOutputStreamEvent(event)
                }
            }
            scheduleReconcileOnControlQueue()
        }
    }

    public func route(to adapter: PlayoutDeviceAdapter?) {
        syncControlQueue {
            if let adapter {
                guard !adapter.isRetired else {
                    wantedRouteID = nil
                    scheduleReconcileOnControlQueue()
                    return
                }
                let id = ObjectIdentifier(adapter)
                if adapters[id] == nil {
                    adapter.bindRouter(self)
                    adapters[id] = adapter
                }
                wantedRouteID = id
                if outputRunning && output != nil && installedAdapter !== adapter {
                    adapter.requestStopDrain()
                }
            } else {
                wantedRouteID = nil
            }
            scheduleReconcileOnControlQueue()
        }
    }

    public var routedAdapter: PlayoutDeviceAdapter? {
        syncControlQueue {
            guard let id = wantedRouteID else { return nil }
            return adapters[id]
        }
    }

    public var isOutputRunning: Bool {
        syncControlQueue { outputRunning }
    }

    public func handleOutputStreamEvent(_ event: StreamEvent) {
        syncControlQueue {
            switch event {
            case .willStop:
                outputRunning = false
                outputEpoch &+= 1
                installedAdapter?.deactivateDeviceMode()
            case .willStart(let timing, onDevice: _):
                outputRunning = true
                outputTiming = timing
                outputEpoch &+= 1
                installedAdapter?.deactivateDeviceMode()
                if let wantedID = wantedRouteID, let wanted = adapters[wantedID] {
                    wanted.requestStopDrain()
                }
            }
            scheduleReconcileOnControlQueue()
        }
    }

    // MARK: - Internal R1/R2/R3/R4 coordination

    internal func retireAdapter(_ adapter: PlayoutDeviceAdapter, retainUntilReclaimed: AnyObject? = nil) {
        adapter.retireAtomically()
        let immediateRelease: [AnyObject]? = syncControlQueue {
            retireAdapterOnControlQueue(adapter, retainUntilReclaimed: retainUntilReclaimed)
        }
        if let immediateRelease {
            withExtendedLifetime(immediateRelease) {}
            withExtendedLifetime(retainUntilReclaimed) {}
        }
    }

    /// Async-only retirement used by WebRTC ADM thread (`terminateDevice()`) to uphold R3.
    internal func retireAdapterAsync(_ adapter: PlayoutDeviceAdapter) {
        adapter.retireAtomically()
        controlQueue.async { [weak self] in
            _ = self?.retireAdapterOnControlQueue(adapter, retainUntilReclaimed: nil)
        }
    }

    internal func scheduleReconcileAsync() {
        controlQueue.async { [weak self] in
            self?.scheduleReconcileOnControlQueue()
        }
    }

    /// Deterministic test helper draining pending state/transition steps (never called in production).
    internal func waitForReconcileForTesting() {
        controlQueue.sync {}
        transitionQueue.sync {}
        controlQueue.sync {}
        transitionQueue.sync {}
    }

    /// Deterministic test helper waiting for all currently queued reclaims to finish.
    internal func waitForReclaimForTesting() {
        waitForReconcileForTesting()
        reclaimQueue.sync {}
    }

    private func retireAdapterOnControlQueue(
        _ adapter: PlayoutDeviceAdapter,
        retainUntilReclaimed: AnyObject?
    ) -> [AnyObject]? {
        let id = ObjectIdentifier(adapter)
        let ownedInRegistry = (adapters[id] === adapter)
        let ownedAsInstalled = (installedAdapter === adapter)
        guard ownedInRegistry || ownedAsInstalled else {
            if adapter.lifecycle != .reclaimed {
                if let released = adapter.tryReclaimIfDrainedReturningReleased() {
                    return released
                }
                enqueueReclaim(adapter: adapter, retainExtra: retainUntilReclaimed)
            }
            return nil
        }

        if ownedInRegistry {
            adapters.removeValue(forKey: id)
        }
        if wantedRouteID == id {
            wantedRouteID = nil
        }

        if ownedAsInstalled {
            if let retainUntilReclaimed {
                pendingRetiredRetentions[id] = retainUntilReclaimed
            }
            // Wait for `transitionQueue` to uninstall from `output` before handing to `reclaimQueue`.
            scheduleReconcileOnControlQueue()
            return nil
        } else {
            scheduleReconcileOnControlQueue()
            // Zero-wait fast path if neither drain thread nor pull callback is active right now.
            if let released = adapter.tryReclaimIfDrainedReturningReleased() {
                return released
            }
            enqueueReclaim(adapter: adapter, retainExtra: retainUntilReclaimed)
            return nil
        }
    }

    private struct PendingReclaim: @unchecked Sendable {
        let adapter: PlayoutDeviceAdapter
        let retainedExtra: AnyObject?
    }

    private let reclaimStateLock = OSAllocatedUnfairLock<(pending: [PendingReclaim], running: Bool)>(
        initialState: (pending: [], running: false)
    )

    private func enqueueReclaim(adapter: PlayoutDeviceAdapter, retainExtra: AnyObject?) {
        let startLoop: Bool = reclaimStateLock.withLockUnchecked { state in
            state.pending.append(PendingReclaim(adapter: adapter, retainedExtra: retainExtra))
            if state.running { return false }
            state.running = true
            return true
        }
        if startLoop {
            reclaimQueue.async { [weak self] in
                self?.runReclaimLoopOnReclaimQueue()
            }
        }
    }

    private func runReclaimLoopOnReclaimQueue() {
        while true {
            let snapshot: [PendingReclaim] = reclaimStateLock.withLockUnchecked { state in
                if state.pending.isEmpty {
                    state.running = false
                    return []
                }
                return state.pending
            }
            if snapshot.isEmpty { return }

            var reclaimedIDs = Set<ObjectIdentifier>()
            for entry in snapshot {
                if entry.adapter.tryReclaimIfDrained(retainUntilReclaimed: entry.retainedExtra) {
                    reclaimedIDs.insert(ObjectIdentifier(entry.adapter))
                }
            }

            if !reclaimedIDs.isEmpty {
                let keepGoing: Bool = reclaimStateLock.withLockUnchecked { state in
                    state.pending.removeAll { reclaimedIDs.contains(ObjectIdentifier($0.adapter)) }
                    if state.pending.isEmpty {
                        state.running = false
                        return false
                    }
                    return true
                }
                scheduleReconcileAsync()
                if !keepGoing { return }
            }

            usleep(500)
        }
    }

    private func scheduleReconcileOnControlQueue() {
        if reconciling {
            reconcilePending = true
            return
        }
        reconciling = true
        reconcilePending = false
        transitionQueue.async { [weak self] in
            self?.runReconcileLoopOnTransitionQueue()
        }
    }

    // MARK: - Single Idempotent Reconcile (R4, runs strictly on `transitionQueue`)

    private struct ReconcileSnapshot {
        let output: (any LoopbackOutput)?
        let outputRunning: Bool
        let outputTiming: StreamTiming
        let outputEpoch: UInt64
        let wanted: PlayoutDeviceAdapter?
        let installed: PlayoutDeviceAdapter?
        let installedOutput: (any LoopbackOutput)?
        let installedOutputEpoch: UInt64
        let activeAdapters: [PlayoutDeviceAdapter]
    }

    private func snapshotOnControlQueue() -> ReconcileSnapshot {
        syncControlQueue {
            ReconcileSnapshot(
                output: output,
                outputRunning: outputRunning,
                outputTiming: outputTiming,
                outputEpoch: outputEpoch,
                wanted: wantedRouteID.flatMap { adapters[$0] },
                installed: installedAdapter,
                installedOutput: installedOutput,
                installedOutputEpoch: installedOutputEpoch,
                activeAdapters: Array(adapters.values)
            )
        }
    }

    private func clearInstalledOnControlQueue(expectedAdapter: PlayoutDeviceAdapter?, expectedOutput: (any LoopbackOutput)?) {
        let didClear: Bool = syncControlQueue {
            guard installedAdapter === expectedAdapter,
                  installedOutput === expectedOutput else { return false }
            let hadInstalled = (installedAdapter != nil)
            if hadInstalled {
                #if DEBUG
                PlayoutResourceAccounting.shared.routerPullUninstalled()
                #endif
            }
            installedAdapter = nil
            installedOutput = nil
            installedOutputEpoch = 0
            if let old = expectedAdapter, old.isRetired {
                let extra = pendingRetiredRetentions.removeValue(forKey: ObjectIdentifier(old))
                enqueueReclaim(adapter: old, retainExtra: extra)
            }
            return hadInstalled
        }
        #if DEBUG
        if didClear {
            let nowHostNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            debugOnPullInstalled?(nil, nowHostNs)
        }
        #else
        _ = didClear
        #endif
    }

    private func runReconcileLoopOnTransitionQueue() {
        while true {
            let madeProgress = reconcileStepOnTransitionQueue()
            if madeProgress {
                continue
            }
            let keepGoing: Bool = syncControlQueue {
                if reconcilePending {
                    reconcilePending = false
                    return true
                }
                reconciling = false
                return false
            }
            if !keepGoing {
                return
            }
        }
    }

    /// Executes at most one state-convergence step bringing reality closer to wish.
    /// Returns `true` if reality changed and another pass should immediately evaluate.
    private func reconcileStepOnTransitionQueue() -> Bool {
        let snap = snapshotOnControlQueue()

        // 0. If `setOutput` replaced an old output that still had a pull installed, detach it first.
        if let oldOut = snap.installedOutput, oldOut !== snap.output {
            snap.installed?.deactivateDeviceMode()
            oldOut.replacePull(nil)
            clearInstalledOnControlQueue(expectedAdapter: snap.installed, expectedOutput: oldOut)
            return true
        }

        // 1. Uninstall currently installed pull if it is retired, stopped playing, output stopped,
        //    output missing, or silence (`wanted == nil`) is requested.
        if let cur = snap.installed {
            let mustUninstall = cur.isRetired
                || !cur.isPlaying
                || !snap.outputRunning
                || snap.output == nil
                || snap.wanted == nil
                || (cur === snap.wanted && snap.installedOutputEpoch != snap.outputEpoch)
            if mustUninstall {
                cur.deactivateDeviceMode()
                snap.installedOutput?.replacePull(nil)
                clearInstalledOnControlQueue(expectedAdapter: cur, expectedOutput: snap.installedOutput)
                return true
            }
        }

        // 2. If output is running and a live playing adapter is wanted on device (either not yet
        //    installed, or replacing incumbent A while A stays active until B is ready per R4):
        if snap.outputRunning,
           let out = snap.output,
           let target = snap.wanted,
           !target.isRetired,
           target.isPlaying,
           (snap.installed !== target || snap.installedOutputEpoch != snap.outputEpoch) {
            // If target's drain thread is still exiting (e.g. 150 ms stall), keep incumbent A active;
            // `onRunExited` will automatically re-trigger `reconcile` when B's drain thread exits!
            if target.isDrainAlive || target.hasInFlightPulls {
                target.requestStopDrain()
            } else if target.configureAndNotifyForDeviceOnTransitionQueue(timing: snap.outputTiming) {
                // Re-verify wish did not change while ADM notification ran.
                let stillMatches: Bool = syncControlQueue {
                    !target.isRetired
                        && target.isPlaying
                        && output === out
                        && outputRunning
                        && outputEpoch == snap.outputEpoch
                        && wantedRouteID == ObjectIdentifier(target)
                        && !target.isDrainAlive
                }
                if stillMatches && target.activateDeviceLeaseOnTransitionQueue() {
                    let prevInstalled = snap.installed
                    // Atomic swap (nil or A -> B) off `controlQueue` and off all locks!
                    out.replacePull(target.playoutPull)
                    #if DEBUG
                    let installedHostNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                    #endif
                    syncControlQueue {
                        if installedAdapter == nil {
                            #if DEBUG
                            PlayoutResourceAccounting.shared.routerPullInstalled()
                            #endif
                        }
                        installedAdapter = target
                        installedOutput = out
                        installedOutputEpoch = snap.outputEpoch
                        if let prev = prevInstalled, prev !== target {
                            prev.deactivateDeviceMode()
                            if prev.isRetired {
                                let extra = pendingRetiredRetentions.removeValue(forKey: ObjectIdentifier(prev))
                                enqueueReclaim(adapter: prev, retainExtra: extra)
                            }
                        }
                    }
                    #if DEBUG
                    debugOnPullInstalled?(target, installedHostNs)
                    #endif
                    return true
                } else {
                    target.deactivateDeviceMode()
                    return true
                }
            }
        }

        // 3. Ensure every unrouted (or output-stopped) live playing adapter drains on its 10 ms timer,
        //    and every non-playing adapter has its drain stopped.
        for adapter in snap.activeAdapters {
            if adapter.isRetired { continue }
            if !adapter.isPlaying {
                if adapter.isDrainAlive {
                    adapter.requestStopDrain()
                }
                continue
            }
            if adapter === snap.installed || adapter.isInManualDeviceModeForTesting {
                continue
            }
            // Do not restart drain timer for the adapter we are actively waiting to promote onto a running output.
            if adapter === snap.wanted && snap.outputRunning && snap.output != nil {
                continue
            }
            if !adapter.isDrainAlive && !adapter.hasInFlightPulls {
                if adapter.startDrainModeOnTransitionQueue() {
                    return true
                }
            }
        }

        return false
    }
}
