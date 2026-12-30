// SPDX-License-Identifier: MIT

import Darwin
import Foundation
import MicLinkCore
import os

/// Serializes playout routing from up to two isolated `PlayoutDeviceAdapter` instances
/// (incumbent A and staged B) into a single `LoopbackOutput`.
///
/// Guarantees:
/// - Never mixes pulls: at most one adapter is ever installed on `LoopbackOutput`.
/// - Unrouted or output-stopped playing adapters advance via their own 10 ms drain timer.
/// - Every route switch or timer/device handoff quiesces the old source and completes
///   `notifyAudioOutputInterrupted` then `notifyAudioOutputParametersChange` on WebRTC's ADM
///   thread before enabling callbacks on the new source.
/// - When switching A -> B while `LoopbackOutput` runs, B is prepared and swapped in via a
///   single `output.replacePull(pullB)` call so B replaces A before the very next IO pull.
/// - Strictly deadlock-free: never acquires locks held by WebRTC's ADM thread across `dispatchSync`.
public final class PlayoutRouter: @unchecked Sendable {
    #if DEBUG
    /// DEBUG-only observer invoked on `controlQueue` right when a device pull is actually installed
    /// (or detached when `adapter == nil`), providing the exact host-monotonic installation timestamp.
    public var debugOnPullInstalled: (@Sendable (_ adapter: PlayoutDeviceAdapter?, _ installedHostNs: UInt64) -> Void)? {
        get { debugOnPullInstalledLock.withLock { debugOnPullInstalledStorage } }
        set { debugOnPullInstalledLock.withLock { debugOnPullInstalledStorage = newValue } }
    }
    private let debugOnPullInstalledLock = NSLock()
    private var debugOnPullInstalledStorage: (@Sendable (PlayoutDeviceAdapter?, UInt64) -> Void)?
    #endif

    private let controlQueue = DispatchQueue(label: "MicLinkRTC.PlayoutRouter.control")
    private let controlQueueKey = DispatchSpecificKey<UInt8>()
    private let controlQueueOwnerLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    @inline(__always)
    private static func currentMachThreadID() -> UInt64 {
        UInt64(pthread_mach_thread_np(pthread_self()))
    }

    private func syncControlQueue<T>(_ body: () -> T) -> T {
        let tid = Self.currentMachThreadID()
        let alreadyOwned = (DispatchQueue.getSpecific(key: controlQueueKey) != nil)
            || controlQueueOwnerLock.withLock { $0 != 0 && $0 == tid }
        if alreadyOwned {
            return body()
        }
        return controlQueue.sync {
            let prev = controlQueueOwnerLock.withLock { owner -> UInt64 in
                let old = owner
                owner = tid
                return old
            }
            defer { controlQueueOwnerLock.withLock { $0 = prev } }
            return body()
        }
    }

    private func asyncControlQueue(_ body: @escaping @Sendable () -> Void) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            let tid = Self.currentMachThreadID()
            let prev = self.controlQueueOwnerLock.withLock { owner -> UInt64 in
                let old = owner
                owner = tid
                return old
            }
            defer { self.controlQueueOwnerLock.withLock { $0 = prev } }
            body()
        }
    }

    // All mutable state below is accessed strictly on `controlQueue`.
    private var output: (any LoopbackOutput)?
    private var outputRunning: Bool = false
    private var outputTiming: StreamTiming = PlayoutDeviceAdapter.defaultTimerTiming
    private var adapters: [ObjectIdentifier: PlayoutDeviceAdapter] = [:]
    private var routedAdapterID: ObjectIdentifier?
    private var deviceInstalledAdapterID: ObjectIdentifier?

    private func setDeviceInstalledAdapterID(_ newID: ObjectIdentifier?) {
        let prevID = deviceInstalledAdapterID
        deviceInstalledAdapterID = newID
        #if DEBUG
        let wasInstalled = (prevID != nil)
        let nowInstalled = (newID != nil)
        if !wasInstalled && nowInstalled {
            PlayoutResourceAccounting.shared.routerPullInstalled()
        } else if wasInstalled && !nowInstalled {
            PlayoutResourceAccounting.shared.routerPullUninstalled()
        }
        if prevID != newID {
            let installedAdapter = newID.flatMap { adapters[$0] }
            let nowHostNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            debugOnPullInstalled?(installedAdapter, nowHostNs)
        }
        #else
        _ = prevID
        #endif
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
        if deviceInstalledAdapterID != nil {
            #if DEBUG
            PlayoutResourceAccounting.shared.routerPullUninstalled()
            #endif
            deviceInstalledAdapterID = nil
        }
        if let output {
            output.onStreamEvent = nil
            output.replacePull(nil)
        }
    }

    /// Creates and registers a new isolated `PlayoutDeviceAdapter`.
    public func makeAdapter() -> PlayoutDeviceAdapter {
        let adapter = PlayoutDeviceAdapter(router: self)
        register(adapter)
        return adapter
    }

    /// Registers an adapter with this router.
    public func register(_ adapter: PlayoutDeviceAdapter) {
        adapter.bindRouter(self)
        syncControlQueue {
            adapters[ObjectIdentifier(adapter)] = adapter
        }
    }

    /// Unregisters an adapter, detaching it from `LoopbackOutput` if routed and quiescing all callbacks.
    public func unregister(_ adapter: PlayoutDeviceAdapter) {
        let id = ObjectIdentifier(adapter)
        syncControlQueue {
            adapters.removeValue(forKey: id)
            if deviceInstalledAdapterID == id {
                output?.replacePull(nil)
                setDeviceInstalledAdapterID(nil)
            }
            if routedAdapterID == id {
                routedAdapterID = nil
            }
            adapter.stopAndQuiesceCallbacks()
        }
    }

    /// Attaches or replaces the `LoopbackOutput` target.
    public func setOutput(_ newOutput: (any LoopbackOutput)?) {
        syncControlQueue {
            if let old = output {
                old.onStreamEvent = nil
                old.replacePull(nil)
            }
            setDeviceInstalledAdapterID(nil)
            outputRunning = false
            output = newOutput
            if let newOutput {
                newOutput.onStreamEvent = { [weak self] event in
                    self?.handleOutputStreamEvent(event)
                }
            }
            // Move any currently routed playing adapter back to drain timer until newOutput sends `.willStart`.
            if let routedID = routedAdapterID, let routed = adapters[routedID] {
                routed.transitionToDrainTimerIfPlaying()
            }
        }
    }

    /// Routes `adapter` (or `nil` to silence output) into `LoopbackOutput`.
    /// Synchronous logical change: returns only after the old source is quiesced and the new route is active.
    public func route(to adapter: PlayoutDeviceAdapter?) {
        syncControlQueue {
            if let adapter {
                let id = ObjectIdentifier(adapter)
                if adapters[id] == nil {
                    adapter.bindRouter(self)
                    adapters[id] = adapter
                }
                routeOnControlQueue(toID: id)
            } else {
                routeOnControlQueue(toID: nil)
            }
        }
    }

    /// Current routed adapter (nil when silenced).
    public var routedAdapter: PlayoutDeviceAdapter? {
        syncControlQueue {
            guard let id = routedAdapterID else { return nil }
            return adapters[id]
        }
    }

    public var isOutputRunning: Bool {
        syncControlQueue { outputRunning }
    }

    /// Handles `LoopbackOutput.onStreamEvent` synchronously so notifications complete
    /// before the output unit or timer starts invoking `PlayoutPull`.
    public func handleOutputStreamEvent(_ event: StreamEvent) {
        syncControlQueue {
            switch event {
            case .willStop:
                outputRunning = false
                if let installedID = deviceInstalledAdapterID {
                    output?.replacePull(nil)
                    setDeviceInstalledAdapterID(nil)
                    if let installed = adapters[installedID] {
                        installed.transitionToDrainTimerIfPlaying()
                    }
                }

            case .willStart(let timing, onDevice: _):
                // Quiesce any prior output pull before transitioning threads/formats.
                if let oldID = deviceInstalledAdapterID {
                    output?.replacePull(nil)
                    if let old = adapters[oldID] {
                        old.stopAndQuiesceCallbacks()
                    }
                    setDeviceInstalledAdapterID(nil)
                }
                outputRunning = true
                outputTiming = timing

                if let routedID = routedAdapterID, let routed = adapters[routedID] {
                    if routed.prepareForDeviceCallbacks(timing: timing) {
                        output?.replacePull(routed.playoutPull)
                        setDeviceInstalledAdapterID(routedID)
                    } else if deviceInstalledAdapterID != nil {
                        output?.replacePull(nil)
                        setDeviceInstalledAdapterID(nil)
                    }
                }
            }
        }
    }

    // MARK: - Async adapter lifecycle hooks (called from WebRTC ADM thread)

    internal func adapterDidStartPlayoutAsync(_ adapter: PlayoutDeviceAdapter) {
        let id = ObjectIdentifier(adapter)
        asyncControlQueue { [weak self] in
            guard let self else { return }
            guard self.adapters[id] != nil else { return }
            if self.routedAdapterID == id && self.outputRunning && self.deviceInstalledAdapterID != id {
                if adapter.prepareForDeviceCallbacks(timing: self.outputTiming) {
                    self.output?.replacePull(adapter.playoutPull)
                    self.setDeviceInstalledAdapterID(id)
                }
            }
        }
    }

    internal func adapterDidStopPlayoutAsync(_ adapter: PlayoutDeviceAdapter) {
        let id = ObjectIdentifier(adapter)
        asyncControlQueue { [weak self] in
            guard let self else { return }
            if self.deviceInstalledAdapterID == id {
                self.output?.replacePull(nil)
                self.setDeviceInstalledAdapterID(nil)
            }
        }
    }

    // MARK: - Core route switch logic (controlQueue only)

    private func routeOnControlQueue(toID newID: ObjectIdentifier?) {
        let previousInstalledID = deviceInstalledAdapterID
        routedAdapterID = newID

        guard outputRunning, let output else {
            // Output not running: ensure no pull is installed and every playing adapter drains on its timer.
            if deviceInstalledAdapterID != nil {
                self.output?.replacePull(nil)
                setDeviceInstalledAdapterID(nil)
            }
            if let prevID = previousInstalledID, let prev = adapters[prevID] {
                prev.transitionToDrainTimerIfPlaying()
            }
            return
        }

        // Case 1: Silencing route (`route(to: nil)`).
        guard let targetID = newID, let target = adapters[targetID] else {
            if let prevID = previousInstalledID {
                output.replacePull(nil)
                setDeviceInstalledAdapterID(nil)
                if let prev = adapters[prevID] {
                    prev.transitionToDrainTimerIfPlaying()
                }
            }
            return
        }

        // Case 2: Already routed and installed on device.
        if previousInstalledID == targetID {
            return
        }

        // Case 3: Switching `nil` or `oldAdapter` -> `target` while device is running.
        // Prepare `target` first (stops target's drain thread, notifies ADM thread, activates lease)
        // while `oldAdapter` (if any) is still feeding the output, then atomically swap via one
        // `output.replacePull(target.playoutPull)` so target replaces old before the very next IO pull!
        if target.prepareForDeviceCallbacks(timing: outputTiming) {
            output.replacePull(target.playoutPull)
            setDeviceInstalledAdapterID(targetID)
            // `output.replacePull` has quiesced `prev`; move `prev` to drain timer if still playing.
            if let prevID = previousInstalledID, prevID != targetID, let prev = adapters[prevID] {
                prev.transitionToDrainTimerIfPlaying()
            }
        } else {
            // Target isn't playing yet: detach any previous adapter so silence plays until target starts.
            if let prevID = previousInstalledID {
                output.replacePull(nil)
                setDeviceInstalledAdapterID(nil)
                if let prev = adapters[prevID] {
                    prev.transitionToDrainTimerIfPlaying()
                }
            }
        }
    }
}
