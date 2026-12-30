// SPDX-License-Identifier: MIT

import Darwin
import Foundation
import MicLinkCore
import os

/// Startup error reported when binding the underlying TCP listener socket.
public enum SignalingBindError: Error, Equatable, Sendable {
    case portInUse(UInt16)
    case invalidAddress
    case failed(String)
}

/// Low-level TCP listener handle (backed by interface-bound BSD sockets in production, mockable for unit tests).
public protocol SignalingTransportListener: AnyObject, Sendable {
    func start(
        onNewConnection: @escaping @Sendable (any SignalingConnection) -> Void,
        onRuntimeFailure: @escaping @Sendable (String) -> Void
    ) async -> Result<Void, SignalingBindError>

    func stop() async
}

/// Factory creating bound TCP listeners (defaults to BSD sockets bound to Tailscale IPv4 + `IP_BOUND_IF`).
public protocol SignalingTransportListenerFactory: Sendable {
    func makeListener(
        localAddress: String,
        interfaceName: String,
        interfaceIndex: UInt32,
        port: UInt16
    ) throws -> any SignalingTransportListener
}

/// Production BSD TCP listener bound strictly to the Mac's Tailscale Self IPv4
/// and exact `utun*` interface index via `IP_BOUND_IF`.
public struct BSDTransportListenerFactory: SignalingTransportListenerFactory {
    public init() {}

    public func makeListener(
        localAddress: String,
        interfaceName: String,
        interfaceIndex: UInt32,
        port: UInt16
    ) throws -> any SignalingTransportListener {
        guard TailscaleAddress.isTailscaleIPv4(localAddress),
              TailscaleAddress.isTailscaleInterfaceName(interfaceName),
              interfaceIndex != 0,
              port >= Timing.minPort
        else {
            throw SignalingBindError.invalidAddress
        }

        return BSDTransportListener(
            localAddress: localAddress,
            interfaceName: interfaceName,
            interfaceIndex: interfaceIndex,
            port: port
        )
    }
}

internal final class BSDTransportListener: SignalingTransportListener, @unchecked Sendable {
    typealias AcceptSyscall = @Sendable (Int32, UnsafeMutablePointer<sockaddr>?, UnsafeMutablePointer<socklen_t>?) -> Int32

    private final class ListenerCore: @unchecked Sendable {
        let localAddress: String
        let interfaceName: String
        let interfaceIndex: UInt32
        let port: UInt16
        let maxAcceptBatch: Int
        let exhaustionRetryDelayMs: UInt64
        let maxConsecutiveExhaustions: Int
        let acceptFn: AcceptSyscall
        let queue = DispatchQueue(label: "MicLinkSignaling.BSDListener")

        // State below accessed exclusively on `queue`.
        var ownedListenFD: OwnedSocketFD?
        var listenFD: Int32 { ownedListenFD?.fd ?? -1 }
        var acceptSource: DispatchSourceRead?
        var acceptSourceSuspended = false
        var exhaustionRetryTimer: DispatchSourceTimer?
        var consecutiveExhaustions = 0
        var stopContinuations: [CheckedContinuation<Void, Never>] = []
        var didStart = false
        var isStopped = false
        var onNewConnection: (@Sendable (any SignalingConnection) -> Void)?
        var onRuntimeFailure: (@Sendable (String) -> Void)?

        init(
            localAddress: String,
            interfaceName: String,
            interfaceIndex: UInt32,
            port: UInt16,
            maxAcceptBatch: Int,
            exhaustionRetryDelayMs: UInt64,
            maxConsecutiveExhaustions: Int,
            acceptFn: @escaping AcceptSyscall
        ) {
            self.localAddress = localAddress
            self.interfaceName = interfaceName
            self.interfaceIndex = interfaceIndex
            self.port = port
            self.maxAcceptBatch = max(1, maxAcceptBatch)
            self.exhaustionRetryDelayMs = max(1, exhaustionRetryDelayMs)
            self.maxConsecutiveExhaustions = max(1, maxConsecutiveExhaustions)
            self.acceptFn = acceptFn
        }

        func startOnQueue(
            onNewConnection: @escaping @Sendable (any SignalingConnection) -> Void,
            onRuntimeFailure: @escaping @Sendable (String) -> Void,
            continuation: CheckedContinuation<Result<Void, SignalingBindError>, Never>
        ) {
            guard !didStart, !isStopped else {
                continuation.resume(returning: .failure(.failed("Listener already used")))
                return
            }
            didStart = true

            guard var bindSin = BSDSocketHelpers.makeSockAddrIn(address: localAddress, port: port) else {
                continuation.resume(returning: .failure(.invalidAddress))
                return
            }

            let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else {
                continuation.resume(returning: .failure(.failed("socket() failed errno=\(errno)")))
                return
            }

            guard BSDSocketHelpers.configureSocketOptions(fd, reuseAddress: true) else {
                let err = errno
                Darwin.close(fd)
                continuation.resume(returning: .failure(.failed("socket options failed errno=\(err)")))
                return
            }

            if let boundErr = BSDSocketHelpers.bindSocketToInterface(
                fd,
                interfaceIndex: interfaceIndex,
                expectedInterfaceName: interfaceName
            ) {
                Darwin.close(fd)
                continuation.resume(
                    returning: .failure(.failed("IP_BOUND_IF failed for \(interfaceName)(\(interfaceIndex)) errno=\(boundErr)"))
                )
                return
            }

            let bindRC = withUnsafePointer(to: &bindSin) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bindRC != 0 {
                let err = errno
                Darwin.close(fd)
                if err == EADDRINUSE {
                    continuation.resume(returning: .failure(.portInUse(port)))
                } else {
                    continuation.resume(returning: .failure(.failed("bind() failed errno=\(err)")))
                }
                return
            }

            guard let actualLocal = BSDSocketHelpers.localEndpoint(fd),
                  actualLocal.address == localAddress,
                  actualLocal.port == port
            else {
                Darwin.close(fd)
                continuation.resume(returning: .failure(.failed("Bound socket address mismatch")))
                return
            }

            if Darwin.listen(fd, 16) != 0 {
                let err = errno
                Darwin.close(fd)
                if err == EADDRINUSE {
                    continuation.resume(returning: .failure(.portInUse(port)))
                } else {
                    continuation.resume(returning: .failure(.failed("listen() failed errno=\(err)")))
                }
                return
            }

            let box = OwnedSocketFD(fd)
            box.activeSources = 1
            ownedListenFD = box
            self.onNewConnection = onNewConnection
            self.onRuntimeFailure = onRuntimeFailure

            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in
                self?.drainAcceptOnQueue()
            }
            source.setCancelHandler { [weak self] in
                box.requestClose()
                box.sourceDidCancel()
                guard let self else { return }
                self.ownedListenFD = nil
                self.acceptSource = nil
                self.acceptSourceSuspended = false
                let pendingStops = self.stopContinuations
                self.stopContinuations.removeAll()
                for stopCont in pendingStops {
                    stopCont.resume()
                }
            }
            acceptSource = source
            acceptSourceSuspended = false
            source.resume()

            continuation.resume(returning: .success(()))
        }

        func stopOnQueue(continuation: CheckedContinuation<Void, Never>?) {
            if isStopped {
                if acceptSource != nil, let continuation {
                    stopContinuations.append(continuation)
                } else {
                    continuation?.resume()
                }
                return
            }
            isStopped = true
            onNewConnection = nil
            onRuntimeFailure = nil
            exhaustionRetryTimer?.cancel()
            exhaustionRetryTimer = nil

            if let source = acceptSource {
                if let continuation {
                    stopContinuations.append(continuation)
                }
                ownedListenFD?.requestClose()
                source.cancel()
                if acceptSourceSuspended {
                    acceptSourceSuspended = false
                    source.resume()
                }
            } else {
                ownedListenFD?.requestClose()
                ownedListenFD = nil
                continuation?.resume()
            }
        }

        private func drainAcceptOnQueue() {
            guard !isStopped, !acceptSourceSuspended, listenFD >= 0 else { return }

            var processed = 0
            while !isStopped && listenFD >= 0 && processed < maxAcceptBatch {
                var peerStorage = sockaddr_storage()
                var peerLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
                let clientFD = withUnsafeMutablePointer(to: &peerStorage) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        acceptFn(listenFD, sa, &peerLen)
                    }
                }

                if clientFD >= 0 {
                    consecutiveExhaustions = 0
                    processed += 1
                    handleAcceptedFDOnQueue(clientFD)
                    continue
                }

                let err = errno
                if err == EINTR {
                    continue
                }
                if err == EAGAIN || err == EWOULDBLOCK {
                    consecutiveExhaustions = 0
                    return
                }
                if err == ECONNABORTED || err == EPROTO {
                    processed += 1
                    continue
                }
                if err == EMFILE || err == ENFILE {
                    handleDescriptorExhaustionOnQueue(errnoValue: err)
                    return
                }

                // Fatal listener socket error (e.g. ENETDOWN, EBADF, EINVAL): report runtime failure once.
                failListenerOnQueue(reason: "accept() failed errno=\(err)")
                return
            }
        }

        private func handleDescriptorExhaustionOnQueue(errnoValue: Int32) {
            consecutiveExhaustions += 1
            if consecutiveExhaustions >= maxConsecutiveExhaustions {
                failListenerOnQueue(reason: "accept() descriptor exhaustion persisted errno=\(errnoValue)")
                return
            }
            suspendAcceptSourceOnQueue()
            exhaustionRetryTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(Int(clamping: exhaustionRetryDelayMs)))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.exhaustionRetryTimer?.cancel()
                self.exhaustionRetryTimer = nil
                guard !self.isStopped, self.listenFD >= 0 else { return }
                self.resumeAcceptSourceOnQueue()
            }
            exhaustionRetryTimer = timer
            timer.resume()
        }

        private func failListenerOnQueue(reason: String) {
            let failureHandler = onRuntimeFailure
            onRuntimeFailure = nil
            onNewConnection = nil
            exhaustionRetryTimer?.cancel()
            exhaustionRetryTimer = nil
            if let source = acceptSource {
                ownedListenFD?.requestClose()
                source.cancel()
                if acceptSourceSuspended {
                    acceptSourceSuspended = false
                    source.resume()
                }
            }
            failureHandler?(reason)
        }

        private func suspendAcceptSourceOnQueue() {
            guard let source = acceptSource, !acceptSourceSuspended else { return }
            acceptSourceSuspended = true
            source.suspend()
        }

        private func resumeAcceptSourceOnQueue() {
            guard let source = acceptSource, acceptSourceSuspended else { return }
            acceptSourceSuspended = false
            source.resume()
        }

        private func handleAcceptedFDOnQueue(_ clientFD: Int32) {
            guard !isStopped,
                  BSDSocketHelpers.configureSocketOptions(clientFD),
                  let local = BSDSocketHelpers.localEndpoint(clientFD),
                  let peer = BSDSocketHelpers.peerEndpoint(clientFD),
                  local.address == localAddress,
                  TailscaleAddress.isTailscaleIPv4(local.address),
                  TailscaleAddress.isTailscaleIPv4(peer.address),
                  let boundIndex = BSDSocketHelpers.getBoundInterfaceIndex(clientFD),
                  boundIndex != 0,
                  boundIndex == interfaceIndex,
                  let kernelIfName = BSDSocketHelpers.interfaceName(forIndex: boundIndex),
                  kernelIfName == interfaceName
            else {
                Darwin.close(clientFD)
                return
            }

            let conn = BSDFramedConnection(
                acceptedFD: clientFD,
                expectedLocalAddress: localAddress,
                expectedInterfaceName: interfaceName,
                expectedInterfaceIndex: interfaceIndex,
                remoteIPv4Hint: peer.address
            )
            onNewConnection?(conn)
        }
    }

    private let core: ListenerCore

    init(
        localAddress: String,
        interfaceName: String,
        interfaceIndex: UInt32,
        port: UInt16,
        maxAcceptBatch: Int = 16,
        exhaustionRetryDelayMs: UInt64 = 50,
        maxConsecutiveExhaustions: Int = 10,
        acceptFn: @escaping AcceptSyscall = { fd, sa, len in Darwin.accept(fd, sa, len) }
    ) {
        self.core = ListenerCore(
            localAddress: localAddress,
            interfaceName: interfaceName,
            interfaceIndex: interfaceIndex,
            port: port,
            maxAcceptBatch: maxAcceptBatch,
            exhaustionRetryDelayMs: exhaustionRetryDelayMs,
            maxConsecutiveExhaustions: maxConsecutiveExhaustions,
            acceptFn: acceptFn
        )
    }

    deinit {
        let core = self.core
        core.queue.async {
            core.stopOnQueue(continuation: nil)
        }
    }

    func start(
        onNewConnection: @escaping @Sendable (any SignalingConnection) -> Void,
        onRuntimeFailure: @escaping @Sendable (String) -> Void
    ) async -> Result<Void, SignalingBindError> {
        await withCheckedContinuation { continuation in
            core.queue.async {
                self.core.startOnQueue(
                    onNewConnection: onNewConnection,
                    onRuntimeFailure: onRuntimeFailure,
                    continuation: continuation
                )
            }
        }
    }

    func stop() async {
        await withCheckedContinuation { continuation in
            core.queue.async {
                self.core.stopOnQueue(continuation: continuation)
            }
        }
    }
}

/// Configuration for `SignalingListener`.
public struct SignalingListenerConfiguration: Sendable {
    public var maxPendingConnections: Int
    public var maxPendingConnectionsPerSource: Int
    public var frameWaitTimeoutMs: UInt64
    public var listenerStartupTimeoutMs: UInt64

    public init(
        maxPendingConnections: Int = Timing.maxPendingConnections,
        maxPendingConnectionsPerSource: Int = Timing.maxPendingConnectionsPerSource,
        frameWaitTimeoutMs: UInt64 = Timing.frameWaitTimeoutMs,
        listenerStartupTimeoutMs: UInt64 = Timing.frameWaitTimeoutMs
    ) {
        let clampedTotal = min(Timing.maxPendingConnections, max(1, maxPendingConnections))
        let clampedPerSource = min(
            clampedTotal,
            min(Timing.maxPendingConnectionsPerSource, max(1, maxPendingConnectionsPerSource))
        )
        self.maxPendingConnections = clampedTotal
        self.maxPendingConnectionsPerSource = clampedPerSource
        self.frameWaitTimeoutMs = max(50, frameWaitTimeoutMs)
        self.listenerStartupTimeoutMs = max(50, listenerStartupTimeoutMs)
    }
}

/// Callbacks bridging `SignalingListener` to the Mac Receiver machine.
public struct SignalingListenerCallbacks: Sendable {
    public var onStateChange: (@Sendable (_ token: UInt64, _ state: ListenerState, _ invalidLinks: Set<UUID>) -> Void)?
    public var onListenerFailed: (@Sendable (_ token: UInt64) -> Void)?
    /// Called when a live peer-miss refresh detects removed peers (non-empty set) or total identity loss (`nil`).
    /// When `nil`, `onListenerFailed` is invoked so the Receiver reconciles and revalidates active links.
    public var onBoundaryInvalidated: (@Sendable (_ token: UInt64, _ removedPeers: Set<String>?) -> Void)?
    public var onOffer: (@Sendable (
        _ id: UUID,
        _ ticket: UUID,
        _ peer: DeviceID,
        _ revision: UUID,
        _ session: UUID,
        _ boundary: LinkBoundary,
        _ sdp: Data
    ) -> Void)?
    public var onTicketCancelled: (@Sendable (_ id: UUID, _ ticket: UUID) -> Void)?
    public var onReplied: (@Sendable (_ id: UUID, _ ticket: UUID, _ result: Result<Void, SignalFailure>) -> Void)?

    public init(
        onStateChange: (@Sendable (UInt64, ListenerState, Set<UUID>) -> Void)? = nil,
        onListenerFailed: (@Sendable (UInt64) -> Void)? = nil,
        onBoundaryInvalidated: (@Sendable (UInt64, Set<String>?) -> Void)? = nil,
        onOffer: (@Sendable (UUID, UUID, DeviceID, UUID, UUID, LinkBoundary, Data) -> Void)? = nil,
        onTicketCancelled: (@Sendable (UUID, UUID) -> Void)? = nil,
        onReplied: (@Sendable (UUID, UUID, Result<Void, SignalFailure>) -> Void)? = nil
    ) {
        self.onStateChange = onStateChange
        self.onListenerFailed = onListenerFailed
        self.onBoundaryInvalidated = onBoundaryInvalidated
        self.onOffer = onOffer
        self.onTicketCancelled = onTicketCancelled
        self.onReplied = onReplied
    }
}

/// Mac Tailscale TCP signalling listener
public actor SignalingListener {
    private typealias BoundTarget = SignalingBoundTarget

    /// Reconcile generation token allocated synchronously BEFORE the first `await` of `reconcile`.
    /// Every post-await check, teardown initiation, and state report in `reconcile` requires this token.
    private struct ReconcileGeneration: Equatable, Sendable {
        let id: UInt64
    }

    /// Generation-owned transport, pending connection quota, and slot manager.
    /// Every listener startup creates its OWN `ListenerGeneration` instance owning its `transport`.
    /// An older teardown, failed startup, or callback holds ONLY its own `ListenerGeneration` and
    /// structurally CANNOT read, modify, drain, stop, or disable a newer generation.
    private final class ListenerGeneration: Sendable {
        struct Slot {
            let connection: any SignalingConnection
            let remoteAddress: String
            var hasStartedExchange: Bool = false
            var task: Task<Void, Never>?
        }

        private struct State {
            var isActive: Bool = true
            var slots: [UUID: Slot] = [:]
            var bySource: [String: Set<UUID>] = [:]
        }

        let id: UInt64
        let target: BoundTarget
        let transport: any SignalingTransportListener
        let maxTotal: Int
        let maxPerSource: Int
        private let state = OSAllocatedUnfairLock(initialState: State())
        private let createdTaskCounter: OSAllocatedUnfairLock<Int>

        init(
            id: UInt64,
            target: BoundTarget,
            transport: any SignalingTransportListener,
            maxTotal: Int,
            maxPerSource: Int,
            createdTaskCounter: OSAllocatedUnfairLock<Int>
        ) {
            self.id = id
            self.target = target
            self.transport = transport
            self.maxTotal = maxTotal
            self.maxPerSource = maxPerSource
            self.createdTaskCounter = createdTaskCounter
        }

        var count: Int {
            state.withLock { $0.slots.count }
        }

        var isActive: Bool {
            state.withLock { $0.isActive }
        }

        func tryReserve(connection: any SignalingConnection) -> (reserved: Bool, remoteIP: String?) {
            guard let remoteIP = connection.remoteIPv4Hint,
                  TailscaleAddress.isTailscaleIPv4(remoteIP),
                  !connection.isClosedSnapshot
            else {
                return (false, nil)
            }

            let connID = connection.connectionID
            let (reserved, reaped): (Bool, [Slot]) = state.withLock { s in
                guard s.isActive else {
                    return (false, [])
                }

                var reapedSlots: [Slot] = []
                // Reap any already-closed pre-exchange sockets before rejecting on quota so
                // closed losing parallel-connect sockets never push out a live winning connection.
                if s.slots.count >= maxTotal || (s.bySource[remoteIP]?.count ?? 0) >= maxPerSource {
                    let deadIDs = s.slots.compactMap { id, slot -> UUID? in
                        guard !slot.hasStartedExchange, slot.connection.isClosedSnapshot else { return nil }
                        return id
                    }
                    for deadID in deadIDs {
                        if let removed = Self.removeLocked(deadID, from: &s) {
                            reapedSlots.append(removed)
                        }
                    }
                }

                guard s.slots.count < maxTotal else {
                    return (false, reapedSlots)
                }
                let perSourceCount = s.bySource[remoteIP]?.count ?? 0
                guard perSourceCount < maxPerSource else {
                    return (false, reapedSlots)
                }

                s.slots[connID] = Slot(connection: connection, remoteAddress: remoteIP)
                s.bySource[remoteIP, default: []].insert(connID)
                return (true, reapedSlots)
            }

            if reserved {
                createdTaskCounter.withLock { $0 += 1 }
            }
            for dead in reaped {
                dead.task?.cancel()
                dead.connection.close()
            }

            return (reserved, reserved ? remoteIP : nil)
        }

        func attachTask(connID: UUID, task: Task<Void, Never>) -> Bool {
            state.withLock { s in
                guard s.isActive, var slot = s.slots[connID] else { return false }
                slot.task = task
                s.slots[connID] = slot
                return true
            }
        }

        func markExchangeStarted(connID: UUID) {
            state.withLock { s in
                guard var slot = s.slots[connID] else { return }
                slot.hasStartedExchange = true
                s.slots[connID] = slot
            }
        }

        func contains(connID: UUID) -> Bool {
            state.withLock { $0.isActive && $0.slots[connID] != nil }
        }

        @discardableResult
        func remove(connID: UUID) -> Slot? {
            state.withLock { s in
                Self.removeLocked(connID, from: &s)
            }
        }

        func release(connID: UUID) {
            _ = remove(connID: connID)
        }

        /// Permanently deactivates THIS generation only and drains ONLY its own slots.
        /// Structurally incapable of touching any newer `ListenerGeneration`.
        func deactivateAndDrain() -> [Slot] {
            state.withLock { s in
                s.isActive = false
                let drained = Array(s.slots.values)
                s.slots.removeAll()
                s.bySource.removeAll()
                return drained
            }
        }

        func evictPeers(validPeers: Set<String>) -> [Slot] {
            state.withLock { s in
                let doomedIDs = s.slots.compactMap { id, slot -> UUID? in
                    validPeers.contains(slot.remoteAddress) ? nil : id
                }
                var evicted: [Slot] = []
                evicted.reserveCapacity(doomedIDs.count)
                for id in doomedIDs {
                    if let removed = Self.removeLocked(id, from: &s) {
                        evicted.append(removed)
                    }
                }
                return evicted
            }
        }

        private static func removeLocked(_ connID: UUID, from s: inout State) -> Slot? {
            guard let slot = s.slots.removeValue(forKey: connID) else { return nil }
            if var set = s.bySource[slot.remoteAddress] {
                set.remove(connID)
                if set.isEmpty {
                    s.bySource.removeValue(forKey: slot.remoteAddress)
                } else {
                    s.bySource[slot.remoteAddress] = set
                }
            }
            return slot
        }
    }

    /// Narrow lock-guarded index mapping live generation IDs to their `ListenerGeneration` solely for
    /// single-connection slot release/eviction and diagnostic pending counts (exposes no cross-generation drain).
    private final class LiveGenerationIndex: Sendable {
        private let generations = OSAllocatedUnfairLock(initialState: [UInt64: ListenerGeneration]())

        var totalPendingCount: Int {
            generations.withLock { dict in
                dict.values.reduce(0) { $0 + $1.count }
            }
        }

        func register(_ generation: ListenerGeneration) {
            generations.withLock { $0[generation.id] = generation }
        }

        func unregister(_ generation: ListenerGeneration) {
            generations.withLock { dict in
                if dict[generation.id] === generation {
                    dict.removeValue(forKey: generation.id)
                }
            }
        }

        func release(connID: UUID) {
            let current = generations.withLock { Array($0.values) }
            for gen in current {
                gen.release(connID: connID)
            }
        }

        func remove(connID: UUID) -> ListenerGeneration.Slot? {
            let current = generations.withLock { Array($0.values) }
            for gen in current {
                if let removed = gen.remove(connID: connID) {
                    return removed
                }
            }
            return nil
        }

        /// Synchronously deactivates and drains ONLY the exact `generationID` (never any newer generation).
        func deactivateAndDrain(generationID: UInt64) -> [ListenerGeneration.Slot] {
            let target = generations.withLock { $0.removeValue(forKey: generationID) }
            return target?.deactivateAndDrain() ?? []
        }
    }

    private let configuration: SignalingListenerConfiguration
    private let codec: any SignalingServerCodec
    private let authority: any SignalingAdmissionAuthority
    private let identityProvider: any TailscaleIdentityProvider
    private let interfaceProvider: any LocalInterfaceProvider
    private let listenerFactory: any SignalingTransportListenerFactory
    private let clock: any SignalingClock
    private let callbacks: SignalingListenerCallbacks
    private let newID: @Sendable () -> UUID
    private let createdTaskCounter = OSAllocatedUnfairLock(initialState: 0)
    private let generationIndex = LiveGenerationIndex()

    private var state: ListenerState = .stopped
    private var currentToken: UInt64 = 0
    private var hasAcceptedToken: Bool = false
    private var reconcileGeneration: UInt64 = 0
    private var activeListenerGeneration: UInt64 = 0
    private var startingGeneration: ListenerGeneration?
    private var startingListenerTimedOut: Bool = false
    private var activeGeneration: ListenerGeneration?
    private var activeReconcileIdentityRequest: BoundedIdentityRequest?
    private var hooksAttachTask: Task<Void, Never>?

    /// Production initializer: constructs `SignalingListener` strictly backed by `CoreCredentialExecutor`
    /// as the serialized admission authority.
    public init(
        configuration: SignalingListenerConfiguration = SignalingListenerConfiguration(),
        executor: CoreCredentialExecutor,
        identityProvider: any TailscaleIdentityProvider,
        interfaceProvider: any LocalInterfaceProvider = SystemLocalInterfaceProvider(),
        listenerFactory: any SignalingTransportListenerFactory = BSDTransportListenerFactory(),
        clock: any SignalingClock = ContinuousSignalingClock(),
        callbacks: SignalingListenerCallbacks = SignalingListenerCallbacks(),
        newID: @escaping @Sendable () -> UUID = { UUID() }
    ) {
        self.configuration = configuration
        self.codec = CoreServerSignalingCodec(executor: executor)
        self.authority = executor
        self.identityProvider = identityProvider
        self.interfaceProvider = interfaceProvider
        self.listenerFactory = listenerFactory
        self.clock = clock
        self.callbacks = callbacks
        self.newID = newID
    }

    /// Production initializer accepting the concrete authority-backed `CoreServerSignalingCodec`.
    public init(
        configuration: SignalingListenerConfiguration = SignalingListenerConfiguration(),
        codec: CoreServerSignalingCodec,
        identityProvider: any TailscaleIdentityProvider,
        interfaceProvider: any LocalInterfaceProvider = SystemLocalInterfaceProvider(),
        listenerFactory: any SignalingTransportListenerFactory = BSDTransportListenerFactory(),
        clock: any SignalingClock = ContinuousSignalingClock(),
        callbacks: SignalingListenerCallbacks = SignalingListenerCallbacks(),
        newID: @escaping @Sendable () -> UUID = { UUID() }
    ) {
        self.configuration = configuration
        self.codec = codec
        self.authority = codec.executor
        self.identityProvider = identityProvider
        self.interfaceProvider = interfaceProvider
        self.listenerFactory = listenerFactory
        self.clock = clock
        self.callbacks = callbacks
        self.newID = newID
    }

    /// Internal test-only initializer supporting mock/fault-injecting `SignalingServerCodec` implementations.
    internal init(
        configuration: SignalingListenerConfiguration = SignalingListenerConfiguration(),
        codec: any SignalingServerCodec,
        identityProvider: any TailscaleIdentityProvider,
        interfaceProvider: any LocalInterfaceProvider = SystemLocalInterfaceProvider(),
        listenerFactory: any SignalingTransportListenerFactory = BSDTransportListenerFactory(),
        clock: any SignalingClock = ContinuousSignalingClock(),
        callbacks: SignalingListenerCallbacks = SignalingListenerCallbacks(),
        newID: @escaping @Sendable () -> UUID = { UUID() }
    ) {
        self.configuration = configuration
        self.codec = codec
        if let backed = codec as? (any AdmissionAuthorityBackedCodec) {
            self.authority = backed.admissionAuthority
        } else {
            self.authority = FallbackAdmissionAuthority()
        }
        self.identityProvider = identityProvider
        self.interfaceProvider = interfaceProvider
        self.listenerFactory = listenerFactory
        self.clock = clock
        self.callbacks = callbacks
        self.newID = newID
    }

    private func ensureAuthorityHooksAttached() async {
        if let existing = hooksAttachTask {
            await existing.value
            return
        }
        let callbacks = self.callbacks
        let generationIndex = self.generationIndex
        let authority = self.authority
        let attachTask = Task { [weak self] in
            await authority.attachListenerHooks(
                AdmissionAuthorityListenerHooks(
                    onOffer: callbacks.onOffer,
                    onTicketCancelled: callbacks.onTicketCancelled,
                    onReplied: callbacks.onReplied,
                    onConnectionReleased: { connID in
                        generationIndex.release(connID: connID)
                    },
                    onEvictConnection: { connID in
                        if let slot = generationIndex.remove(connID: connID) {
                            slot.task?.cancel()
                            slot.connection.stopDisconnectWatch()
                            slot.connection.close()
                        }
                    },
                    onAuthorityStopped: { [weak self] stoppedGen in
                        for slot in generationIndex.deactivateAndDrain(generationID: stoppedGen) {
                            slot.task?.cancel()
                            slot.connection.stopDisconnectWatch()
                            slot.connection.close()
                        }
                        guard let self else { return }
                        Task {
                            await self.handleAuthorityStopped(stoppedGeneration: stoppedGen)
                        }
                    }
                )
            )
        }
        hooksAttachTask = attachTask
        await attachTask.value
    }

    private func beginReconcile(token: UInt64, invalidateListenerGeneration: Bool = false) -> ReconcileGeneration? {
        if hasAcceptedToken && token <= currentToken {
            return nil
        }
        hasAcceptedToken = true
        reconcileGeneration &+= 1
        currentToken = token
        if invalidateListenerGeneration {
            activeListenerGeneration &+= 1
        }
        activeReconcileIdentityRequest?.cancel()
        activeReconcileIdentityRequest = nil
        return ReconcileGeneration(id: reconcileGeneration)
    }

    private func isCurrent(_ reconcileGen: ReconcileGeneration) -> Bool {
        reconcileGeneration == reconcileGen.id
    }

    private func commitAndReport(
        _ nextState: ListenerState,
        invalidLinks: Set<UUID>,
        token: UInt64,
        for reconcileGen: ReconcileGeneration
    ) -> (state: ListenerState, invalidLinks: Set<UUID>) {
        guard isCurrent(reconcileGen) else {
            return (state, [])
        }
        state = nextState
        callbacks.onStateChange?(token, nextState, invalidLinks)
        return (nextState, invalidLinks)
    }

    /// Current listener state snapshot. Never reports `.listening` unless the active generation is live.
    public var currentState: ListenerState {
        if case .listening = state {
            guard let gen = activeGeneration, gen.isActive else {
                return .stopped
            }
        }
        return state
    }

    /// Count of currently open pending TCP connections (for diagnostics and testing).
    public var pendingConnectionCount: Int { generationIndex.totalPendingCount }

    /// Total number of per-connection tasks created after synchronous quota reservation (internal for testing).
    internal nonisolated var createdConnectionTaskCount: Int {
        createdTaskCounter.withLock { $0 }
    }

    /// Count of currently held authenticated Offer tickets (for diagnostics and testing).
    public var pendingTicketCount: Int {
        get async { await authority.pendingTicketCount }
    }

    /// Count of active subscribers awaiting an in-flight peer-miss identity refresh (internal for testing).
    internal var inFlightPeerRefreshSubscriberCount: Int {
        get async { await authority.inFlightPeerRefreshSubscriberCount }
    }

    /// Current monotonic reconcile generation (internal for deterministic supersession tests).
    internal var currentReconcileGeneration: UInt64 {
        reconcileGeneration
    }

    /// Reconciles the listener against the current Tailscale identity, local `utun` interface,
    /// and requested `port` (`nil` stops the listener). Supersedes any older in-flight reconcile.
    @discardableResult
    public func reconcile(
        token: UInt64,
        port: UInt16?,
        activeLinkBoundaries: [UUID: LinkBoundary] = [:]
    ) async -> (state: ListenerState, invalidLinks: Set<UUID>) {
        // Reject superseded or duplicate machine tokens before changing generation or tearing down.
        guard let reconcileGen = beginReconcile(token: token, invalidateListenerGeneration: port == nil) else {
            return (state, [])
        }

        await ensureAuthorityHooksAttached()
        guard isCurrent(reconcileGen) else {
            return (state, [])
        }

        // Explicit stop request (e.g., sleep / quit).
        guard let port else {
            await teardownCurrentGenerations(
                for: reconcileGen,
                notifyTicketCancellation: false,
                invalidateIdentity: true
            )
            return commitAndReport(.stopped, invalidLinks: [], token: token, for: reconcileGen)
        }

        guard port >= Timing.minPort else {
            await teardownCurrentGenerations(
                for: reconcileGen,
                notifyTicketCancellation: true,
                invalidateIdentity: true
            )
            let invalid = Set(activeLinkBoundaries.keys)
            return commitAndReport(
                .unavailable("Invalid signalling port \(port)"),
                invalidLinks: invalid,
                token: token,
                for: reconcileGen
            )
        }

        // 1. Allocate a shared identity query generation from the admission authority before querying Tailscale.
        let queryGen = await authority.beginIdentityQuery(reconcileGeneration: reconcileGen.id)
        guard isCurrent(reconcileGen), !Task.isCancelled else {
            return (state, [])
        }

        let (identityRequest, subscriberID) = BoundedIdentityRequest.start(
            generation: queryGen,
            timeoutMs: configuration.listenerStartupTimeoutMs,
            provider: identityProvider
        )
        activeReconcileIdentityRequest = identityRequest
        let identityOutcome = await identityRequest.awaitResult(subscriberID: subscriberID)
        if activeReconcileIdentityRequest === identityRequest {
            activeReconcileIdentityRequest = nil
        }
        guard isCurrent(reconcileGen), !Task.isCancelled else {
            identityRequest.cancel()
            return (state, [])
        }

        let queriedIdentity: Result<TailscaleIdentity, Error>
        switch identityOutcome {
        case .completed(let result):
            queriedIdentity = result
        case .timedOut:
            queriedIdentity = .failure(TailscaleIdentityError.timedOut)
        case .cancelled:
            identityRequest.cancel()
            return (state, [])
        }

        // Install result under the shared request generation; compare reconcile generation IMMEDIATELY
        // after each await before branching or initiating any teardown!
        let identity: TailscaleIdentity
        switch queriedIdentity {
        case .success(let fetched):
            let installOutcome = await authority.installReconcileIdentity(generation: queryGen, identity: fetched)
            guard isCurrent(reconcileGen) else {
                return (state, [])
            }
            switch installOutcome {
            case .installed(let installed, _):
                identity = installed
            case .superseded(let currentInstalled):
                guard let currentInstalled else {
                    await teardownCurrentGenerations(
                        for: reconcileGen,
                        notifyTicketCancellation: true,
                        invalidateIdentity: false
                    )
                    let invalid = Set(activeLinkBoundaries.keys)
                    return commitAndReport(
                        .unavailable("Tailscale identity unavailable"),
                        invalidLinks: invalid,
                        token: token,
                        for: reconcileGen
                    )
                }
                identity = currentInstalled
            }

        case .failure(let error):
            if error is CancellationError || Task.isCancelled {
                return (state, [])
            }
            let failureOutcome = await authority.installIdentityFailure(generation: queryGen)
            guard isCurrent(reconcileGen) else {
                return (state, [])
            }
            switch failureOutcome {
            case .invalidated:
                await teardownCurrentGenerations(
                    for: reconcileGen,
                    notifyTicketCancellation: true,
                    invalidateIdentity: false
                )
                let invalid = Set(activeLinkBoundaries.keys)
                return commitAndReport(
                    .unavailable("Tailscale identity unavailable: \(error)"),
                    invalidLinks: invalid,
                    token: token,
                    for: reconcileGen
                )
            case .superseded(let currentInstalled):
                guard let currentInstalled else {
                    await teardownCurrentGenerations(
                        for: reconcileGen,
                        notifyTicketCancellation: true,
                        invalidateIdentity: false
                    )
                    let invalid = Set(activeLinkBoundaries.keys)
                    return commitAndReport(
                        .unavailable("Tailscale identity unavailable: \(error)"),
                        invalidLinks: invalid,
                        token: token,
                        for: reconcileGen
                    )
                }
                identity = currentInstalled
            }
        }

        // 2. Match Self IPv4 to its actual active local `utun*` interface index.
        guard let localIface = interfaceProvider.tailscaleInterface(forIPv4: identity.selfAddress) else {
            await teardownCurrentGenerations(
                for: reconcileGen,
                notifyTicketCancellation: true,
                invalidateIdentity: true
            )
            let invalid = Set(activeLinkBoundaries.keys)
            return commitAndReport(
                .unavailable("Tailscale interface not found for \(identity.selfAddress)"),
                invalidLinks: invalid,
                token: token,
                for: reconcileGen
            )
        }

        let desiredTarget = BoundTarget(
            address: identity.selfAddress,
            interfaceName: localIface.name,
            interfaceIndex: localIface.index,
            port: port
        )

        let invalidLinks = computeInvalidLinks(
            activeLinkBoundaries,
            validLocalAddress: desiredTarget.address,
            validLocalIndex: desiredTarget.interfaceIndex,
            validPeers: identity.peerAddresses
        )

        // 3. If already listening on the exact same (address, interfaceIndex, port) and the admission
        //    authority is still active on this generation, keep the socket running undisturbed while
        //    immediately evicting connections and cancelling tickets for removed peers.
        if let currentGen = activeGeneration, currentGen.target == desiredTarget {
            let stillActive = await authority.isListenerActive(generation: currentGen.id, target: desiredTarget)
            guard isCurrent(reconcileGen) else {
                return (state, [])
            }
            if stillActive, activeGeneration === currentGen {
                evictRemovedPeers(validPeers: identity.peerAddresses, from: currentGen)
                let listening = ListenerState.listening(
                    address: desiredTarget.address,
                    index: desiredTarget.interfaceIndex,
                    port: desiredTarget.port
                )
                return commitAndReport(listening, invalidLinks: invalidLinks, token: token, for: reconcileGen)
            }
        }

        // 4. Address, interface index, or port changed (or starting fresh / authority stopped):
        //    tear down old generation(s) first.
        await teardownCurrentGenerations(
            for: reconcileGen,
            notifyTicketCancellation: true,
            invalidateIdentity: false
        )
        guard isCurrent(reconcileGen) else {
            return (state, [])
        }

        // 5. Create and bind new listener strictly to (selfAddress, interfaceIndex, port).
        let newListener: any SignalingTransportListener
        do {
            newListener = try listenerFactory.makeListener(
                localAddress: desiredTarget.address,
                interfaceName: desiredTarget.interfaceName,
                interfaceIndex: desiredTarget.interfaceIndex,
                port: desiredTarget.port
            )
        } catch let bindErr as SignalingBindError {
            return commitAndReport(Self.mapBindError(bindErr), invalidLinks: invalidLinks, token: token, for: reconcileGen)
        } catch {
            return commitAndReport(
                .unavailable("Listener creation failed: \(error)"),
                invalidLinks: invalidLinks,
                token: token,
                for: reconcileGen
            )
        }

        activeListenerGeneration &+= 1
        let myListenerGen = activeListenerGeneration
        let generation = ListenerGeneration(
            id: myListenerGen,
            target: desiredTarget,
            transport: newListener,
            maxTotal: configuration.maxPendingConnections,
            maxPerSource: configuration.maxPendingConnectionsPerSource,
            createdTaskCounter: createdTaskCounter
        )
        startingGeneration = generation
        startingListenerTimedOut = false
        generationIndex.register(generation)

        let activated = await authority.activateListener(
            generation: myListenerGen,
            reconcileGeneration: reconcileGen.id,
            target: desiredTarget
        )

        // Compare reconcile, listener, and starting generation identity & liveness after activation.
        guard isCurrent(reconcileGen),
              activeListenerGeneration == myListenerGen,
              startingGeneration === generation,
              generation.isActive
        else {
            await cleanupSupersededGeneration(generation)
            return (state, [])
        }

        guard activated else {
            await teardown(
                generation,
                reconcileGeneration: reconcileGen,
                notifyTicketCancellation: true,
                invalidateIdentity: false
            )
            return commitAndReport(
                .unavailable("Listener activation rejected"),
                invalidLinks: invalidLinks,
                token: token,
                for: reconcileGen
            )
        }

        let startupTimeoutMs = configuration.listenerStartupTimeoutMs
        let startupWatchdog = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int64(clamping: startupTimeoutMs)))
            guard !Task.isCancelled, let self else { return }
            await self.abortStalledStartup(
                reconcileGen: reconcileGen,
                generation: generation
            )
        }
        defer { startupWatchdog.cancel() }

        let startResult = await generation.transport.start(
            onNewConnection: { [weak self] connection in
                guard let self else {
                    connection.close()
                    return
                }
                let reservation = generation.tryReserve(connection: connection)
                guard reservation.reserved,
                      let remoteIP = reservation.remoteIP
                else {
                    connection.close()
                    return
                }
                let connID = connection.connectionID
                let task = Task<Void, Never> { [weak self] in
                    guard let self else {
                        connection.close()
                        generation.release(connID: connID)
                        return
                    }
                    await self.driveConnection(
                        connID: connID,
                        connection: connection,
                        expectedRemoteIP: remoteIP,
                        generation: generation
                    )
                }
                if !generation.attachTask(connID: connID, task: task) {
                    task.cancel()
                    connection.close()
                }
            },
            onRuntimeFailure: { [weak self] reason in
                guard let self else { return }
                Task {
                    await self.handleLiveListenerFailure(generation: generation, reason: reason)
                }
            }
        )

        let didTimeOut = startingListenerTimedOut && (startingGeneration === generation)

        // Compare reconcile, listener, and starting generation identity & liveness BEFORE clearing
        // `startingGeneration`: if `executor.stop()`, a runtime failure, or a superseding reconcile
        // deactivated or detached this generation while `transport.start()` was suspended, discard
        // the result silently without publishing `.listening` and close its socket.
        guard isCurrent(reconcileGen),
              activeListenerGeneration == myListenerGen,
              startingGeneration === generation,
              generation.isActive
        else {
            await cleanupSupersededGeneration(generation)
            return (state, [])
        }

        startingGeneration = nil
        startingListenerTimedOut = false

        if didTimeOut {
            await teardown(
                generation,
                reconcileGeneration: reconcileGen,
                notifyTicketCancellation: true,
                invalidateIdentity: false
            )
            guard isCurrent(reconcileGen), activeListenerGeneration == myListenerGen else {
                return (state, [])
            }
            return commitAndReport(
                .unavailable("Listener startup timed out"),
                invalidLinks: invalidLinks,
                token: token,
                for: reconcileGen
            )
        }

        switch startResult {
        case .success:
            activeGeneration = generation
            let listening = ListenerState.listening(
                address: desiredTarget.address,
                index: desiredTarget.interfaceIndex,
                port: desiredTarget.port
            )
            return commitAndReport(listening, invalidLinks: invalidLinks, token: token, for: reconcileGen)

        case .failure(let bindError):
            await teardown(
                generation,
                reconcileGeneration: reconcileGen,
                notifyTicketCancellation: true,
                invalidateIdentity: false
            )
            guard isCurrent(reconcileGen), activeListenerGeneration == myListenerGen else {
                return (state, [])
            }
            return commitAndReport(
                Self.mapBindError(bindError),
                invalidLinks: invalidLinks,
                token: token,
                for: reconcileGen
            )
        }
    }

    /// Stops the listener cleanly (convenience wrapper for `reconcile(token:, port: nil)`).
    public func stop(token: UInt64? = nil) async {
        let stopToken: UInt64
        if let token {
            stopToken = token
        } else {
            stopToken = hasAcceptedToken ? (currentToken &+ 1) : 1
        }
        _ = await reconcile(token: stopToken, port: nil)
    }

    /// Atomically validates ticket, link, session, tailnet membership, boundary, and active
    /// `PairingStore` revision on the serialized credential executor, invokes the Receiver's
    /// mandatory synchronous `commit` closure inside that exact same serialized step, and synchronously
    /// enqueues the signed `Answer` (or refusal) frame before releasing the executor.
    @discardableResult
    public func commitAnswer(
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        sdp: Data,
        commit: @escaping @Sendable (AnswerCommitContext) -> AnswerCommitDecision
    ) async -> Result<Void, SignalFailure> {
        let outcome = await authority.commitAnswer(
            linkID: linkID,
            ticket: ticket,
            session: session,
            sdp: sdp,
            frameWaitTimeoutMs: configuration.frameWaitTimeoutMs,
            commit: commit
        )
        return await finishReplyCommitOutcome(outcome, ticket: ticket)
    }

    /// Sends a strictly non-Answer Receiver reply (`.busy`, `.noCandidate`, `.internalError`,
    /// `.notRecognised`, `.close`) for a held Offer ticket serialized on the admission authority.
    /// Every Answer MUST go through `commitAnswer(linkID:ticket:session:sdp:commit:)` with an
    /// explicit Receiver commit closure.
    @discardableResult
    public func reject(
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        reply: NonAnswerReply
    ) async -> Result<Void, SignalFailure> {
        let outcome = await authority.reject(
            linkID: linkID,
            ticket: ticket,
            session: session,
            reply: reply,
            frameWaitTimeoutMs: configuration.frameWaitTimeoutMs
        )
        return await finishReplyCommitOutcome(outcome, ticket: ticket)
    }

    /// Convenience alias for `reject(linkID:ticket:session:reply:)` restricted at compile time
    /// to `NonAnswerReply` values only.
    @discardableResult
    public func reply(
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        reply: NonAnswerReply
    ) async -> Result<Void, SignalFailure> {
        await reject(linkID: linkID, ticket: ticket, session: session, reply: reply)
    }

    private func finishReplyCommitOutcome(
        _ outcome: AuthorityReplyCommitOutcome,
        ticket: UUID
    ) async -> Result<Void, SignalFailure> {

        switch outcome {
        case .rejectedWithoutWrite(let resolvedLinkID, let connID, let conn, let failure, let notifyReplied):
            conn?.close()
            if let connID {
                releaseConnection(connID)
            }
            if notifyReplied, let resolvedLinkID {
                callbacks.onReplied?(resolvedLinkID, ticket, .failure(failure))
            }
            return .failure(failure)

        case .enqueued(_, _, _, let writeWaiter, let commitFailure):
            guard let writeWaiter else {
                return commitFailure.map { .failure($0) } ?? .success(())
            }
            // Authority owns the enqueued final write (its transport lifecycle, write deadline,
            // boundary/credential invalidation, in-flight write cleanup, slot release, and
            // exactly-once `onReplied` callback). Cancelling the caller's task cancels only the
            // caller's wait here and never aborts or closes the already-committed transport write.
            return await writeWaiter.wait()
        }
    }

    /// Cancels a held Offer ticket initiated by the Receiver (e.g., credential revocation, sleep, answer timeout).
    /// Closes the TCP connection immediately without firing `onTicketCancelled` or `onReplied`.
    /// Returns `true` iff the ticket was live and cancelled by this call.
    @discardableResult
    public func cancelTicket(_ ticket: UUID) async -> Bool {
        guard let cancelled = await authority.cancelTicket(ticket) else {
            return false
        }
        cancelled.connection.close()
        releaseConnection(cancelled.connectionID)
        return true
    }

    /// Immediately closes a live connection by UUID (used when Core emits a scoped exchange close action,
    /// e.g. pairing code cancellation, regeneration, expiry, or credential forget).
    public func closeConnection(_ connectionID: UUID) async {
        if let slot = generationIndex.remove(connID: connectionID) {
            slot.task?.cancel()
            slot.connection.stopDisconnectWatch()
            slot.connection.close()
        }
        await authority.closeConnection(connectionID)
    }

    /// Validates whether a recorded `LinkBoundary` is still permitted under the current Tailscale identity and interface.
    public func isBoundaryValid(_ boundary: LinkBoundary) async -> Bool {
        await authority.isBoundaryValid(boundary)
    }

    // MARK: - Internal lifecycle & incoming connection handling

    private func computeInvalidLinks(
        _ boundaries: [UUID: LinkBoundary],
        validLocalAddress: String,
        validLocalIndex: UInt32,
        validPeers: Set<String>
    ) -> Set<UUID> {
        var invalid = Set<UUID>()
        for (linkID, boundary) in boundaries {
            let valid = boundary.localAddress == validLocalAddress
                && boundary.localInterfaceIndex == validLocalIndex
                && validPeers.contains(boundary.remoteAddress)
            if !valid {
                invalid.insert(linkID)
            }
        }
        return invalid
    }

    private static func mapBindError(_ error: SignalingBindError) -> ListenerState {
        switch error {
        case .portInUse(let port):
            return .portInUse(port)
        case .invalidAddress:
            return .unavailable("Invalid Tailscale listen address")
        case .failed(let message):
            return .unavailable("Listener bind failed: \(message)")
        }
    }

    private func abortStalledStartup(
        reconcileGen: ReconcileGeneration,
        generation: ListenerGeneration
    ) async {
        guard isCurrent(reconcileGen),
              activeListenerGeneration == generation.id,
              startingGeneration === generation,
              generation.isActive
        else {
            return
        }
        startingListenerTimedOut = true
        await generation.transport.stop()
    }

    private func deactivateAndDrain(_ generation: ListenerGeneration) {
        generationIndex.unregister(generation)
        let drainedSlots = generation.deactivateAndDrain()
        for slot in drainedSlots {
            slot.task?.cancel()
            slot.connection.stopDisconnectWatch()
            slot.connection.close()
        }
    }

    /// Cleans up a generation belonging to a superseded reconcile without touching authority state
    /// or any newer generation.
    private func cleanupSupersededGeneration(_ generation: ListenerGeneration) async {
        if startingGeneration === generation {
            startingGeneration = nil
            startingListenerTimedOut = false
        }
        if activeGeneration === generation {
            activeGeneration = nil
        }
        deactivateAndDrain(generation)
        await generation.transport.stop()
    }

    /// Tears down ONLY the specific `ListenerGeneration` object it belongs to.
    /// Structurally incapable of tearing down, stopping, or disabling any newer generation.
    private func teardown(
        _ generation: ListenerGeneration,
        reconcileGeneration: ReconcileGeneration?,
        notifyTicketCancellation: Bool,
        invalidateIdentity: Bool
    ) async {
        if startingGeneration === generation {
            startingGeneration = nil
            startingListenerTimedOut = false
        }
        if activeGeneration === generation {
            activeGeneration = nil
            if case .listening = state {
                state = .stopped
            }
        }

        // Synchronously deactivate and drain ONLY `generation` BEFORE any suspension.
        deactivateAndDrain(generation)

        await authority.markListenerStopped(
            newListenerGeneration: generation.id,
            reconcileGeneration: reconcileGeneration?.id,
            invalidateIdentity: invalidateIdentity,
            notifyTicketCancellation: notifyTicketCancellation
        )
        await generation.transport.stop()
    }

    /// Tears down any currently attached generation(s) strictly on behalf of `reconcileGen`.
    /// Immediately no-ops if `reconcileGen` has already been superseded.
    private func teardownCurrentGenerations(
        for reconcileGen: ReconcileGeneration,
        notifyTicketCancellation: Bool,
        invalidateIdentity: Bool
    ) async {
        guard isCurrent(reconcileGen) else { return }

        var targets: [ListenerGeneration] = []
        if let oldStarting = startingGeneration {
            startingGeneration = nil
            startingListenerTimedOut = false
            targets.append(oldStarting)
        }
        if let oldActive = activeGeneration {
            activeGeneration = nil
            if !targets.contains(where: { $0 === oldActive }) {
                targets.append(oldActive)
            }
        }
        if case .listening = state {
            state = .stopped
        }

        // Deactivate and drain all detached generations synchronously before suspending.
        for gen in targets {
            deactivateAndDrain(gen)
        }

        if targets.isEmpty && !invalidateIdentity {
            return
        }

        activeListenerGeneration &+= 1
        let stoppedGen = activeListenerGeneration
        await authority.markListenerStopped(
            newListenerGeneration: stoppedGen,
            reconcileGeneration: reconcileGen.id,
            invalidateIdentity: invalidateIdentity,
            notifyTicketCancellation: notifyTicketCancellation
        )
        for gen in targets {
            await gen.transport.stop()
        }
    }

    private func handleAuthorityStopped(stoppedGeneration: UInt64) async {
        let matching: ListenerGeneration?
        if let active = activeGeneration, active.id == stoppedGeneration {
            matching = active
        } else if let starting = startingGeneration, starting.id == stoppedGeneration {
            matching = starting
        } else {
            matching = nil
        }
        guard let generation = matching else { return }
        let myReconcileGen = ReconcileGeneration(id: reconcileGeneration)
        await teardown(
            generation,
            reconcileGeneration: nil,
            notifyTicketCancellation: false,
            invalidateIdentity: false
        )
        guard isCurrent(myReconcileGen) else { return }
        state = .stopped
    }

    private func handleLiveListenerFailure(generation: ListenerGeneration, reason: String) async {
        guard activeGeneration === generation || startingGeneration === generation else { return }
        let failedToken = currentToken
        let myReconcileGen = ReconcileGeneration(id: reconcileGeneration)
        await teardown(
            generation,
            reconcileGeneration: nil,
            notifyTicketCancellation: true,
            invalidateIdentity: false
        )
        guard isCurrent(myReconcileGen) else { return }
        state = .unavailable("Listener failed: \(reason)")
        callbacks.onListenerFailed?(failedToken)
    }

    private func releaseConnection(_ connID: UUID) {
        generationIndex.release(connID: connID)
    }

    private func evictRemovedPeers(validPeers: Set<String>, from generation: ListenerGeneration) {
        // Authority already evicted open exchanges, held tickets, and in-flight writes inside
        // installReconcileIdentity / completePeerRefresh; also cancel/close any pre-exchange slots
        // on `generation`.
        let evictedSlots = generation.evictPeers(validPeers: validPeers)
        for slot in evictedSlots {
            slot.task?.cancel()
            slot.connection.stopDisconnectWatch()
            slot.connection.close()
        }
    }

    private func isConnectionStillLive(
        _ connID: UUID,
        remoteIP: String,
        generation: ListenerGeneration
    ) async -> Bool {
        guard activeListenerGeneration == generation.id,
              generation.contains(connID: connID)
        else {
            return false
        }
        return await authority.isPeerCurrentlyAllowed(
            remoteIP: remoteIP,
            expectedTarget: generation.target,
            listenerGeneration: generation.id
        )
    }

    private func checkPeerAllowed(
        remoteIP: String,
        generation: ListenerGeneration
    ) async -> Bool {
        let expectedSelfAddress = generation.target.address
        let listenerGeneration = generation.id
        let begin = await authority.beginOrJoinPeerRefresh(
            remoteIP: remoteIP,
            expectedSelfAddress: expectedSelfAddress,
            listenerGeneration: listenerGeneration,
            timeoutMs: configuration.frameWaitTimeoutMs,
            provider: identityProvider
        )
        switch begin {
        case .alreadyAllowed:
            return true
        case .denied:
            return false
        case .awaitRefresh(let refreshGen, let request, let subscriberID):
            let result: Result<TailscaleIdentity, Error>
            switch await request.awaitResult(subscriberID: subscriberID) {
            case .completed(let refreshResult):
                result = refreshResult
            case .timedOut:
                result = .failure(TailscaleIdentityError.timedOut)
            case .cancelled:
                return false
            }
            let outcome = await authority.completePeerRefresh(
                generation: refreshGen,
                result: result,
                remoteIP: remoteIP,
                expectedSelfAddress: expectedSelfAddress,
                listenerGeneration: listenerGeneration
            )
            switch outcome {
            case .allowed(let removedPeers):
                if !removedPeers.isEmpty, let installed = await authority.currentInstalledIdentity() {
                    let notifyToken = currentToken
                    if activeGeneration === generation {
                        evictRemovedPeers(validPeers: installed.peerAddresses, from: generation)
                    }
                    if let onBoundaryInvalidated = callbacks.onBoundaryInvalidated {
                        onBoundaryInvalidated(notifyToken, removedPeers)
                    } else {
                        callbacks.onListenerFailed?(notifyToken)
                    }
                }
                return activeListenerGeneration == listenerGeneration

            case .denied(let removedPeers):
                if !removedPeers.isEmpty, let installed = await authority.currentInstalledIdentity() {
                    let notifyToken = currentToken
                    if activeGeneration === generation {
                        evictRemovedPeers(validPeers: installed.peerAddresses, from: generation)
                    }
                    if let onBoundaryInvalidated = callbacks.onBoundaryInvalidated {
                        onBoundaryInvalidated(notifyToken, removedPeers)
                    } else {
                        callbacks.onListenerFailed?(notifyToken)
                    }
                }
                return false

            case .selfAddressChanged(let oldAddr, let newAddr):
                guard activeGeneration === generation || startingGeneration === generation else {
                    return false
                }
                let failedToken = currentToken
                let myReconcileGen = ReconcileGeneration(id: reconcileGeneration)
                await teardown(
                    generation,
                    reconcileGeneration: nil,
                    notifyTicketCancellation: true,
                    invalidateIdentity: false
                )
                if isCurrent(myReconcileGen) {
                    state = .unavailable("Tailscale address changed from \(oldAddr) to \(newAddr)")
                    callbacks.onBoundaryInvalidated?(failedToken, nil)
                    callbacks.onListenerFailed?(failedToken)
                }
                return false

            case .identityFailed(let errorDesc):
                guard activeGeneration === generation || startingGeneration === generation else {
                    return false
                }
                let failedToken = currentToken
                let myReconcileGen = ReconcileGeneration(id: reconcileGeneration)
                await teardown(
                    generation,
                    reconcileGeneration: nil,
                    notifyTicketCancellation: true,
                    invalidateIdentity: false
                )
                if isCurrent(myReconcileGen) {
                    state = .unavailable("Tailscale identity unavailable: \(errorDesc)")
                    callbacks.onBoundaryInvalidated?(failedToken, nil)
                    callbacks.onListenerFailed?(failedToken)
                }
                return false
            }
        }
    }

    private func driveConnection(
        connID: UUID,
        connection: any SignalingConnection,
        expectedRemoteIP: String,
        generation: ListenerGeneration
    ) async {
        let expectedTarget = generation.target
        var transferredToTicket = false
        defer {
            if !transferredToTicket {
                connection.close()
                generation.release(connID: connID)
            }
        }

        guard generation.contains(connID: connID) else {
            return
        }

        // 1. Verify peer membership in Tailscale peers (with 1x refresh on miss).
        let allowed = await checkPeerAllowed(
            remoteIP: expectedRemoteIP,
            generation: generation
        )
        guard allowed,
              await isConnectionStillLive(connID, remoteIP: expectedRemoteIP, generation: generation)
        else {
            return
        }

        // 2. Start TCP connection and verify actual bound local IP, remote IP, and local interface index.
        let boundaryResult = await connection.startAndResolveBoundary(
            timeoutMs: configuration.frameWaitTimeoutMs,
            interfaceProvider: interfaceProvider
        )
        guard case .success(let boundary) = boundaryResult,
              await isConnectionStillLive(connID, remoteIP: expectedRemoteIP, generation: generation),
              boundary.localAddress == expectedTarget.address,
              boundary.localInterfaceIndex == expectedTarget.interfaceIndex,
              boundary.remoteAddress == expectedRemoteIP
        else {
            return
        }

        // 3. Read frame 1 (5 s wait deadline; closes on expiry even after partial reads).
        let firstFrameResult = await connection.readFrame(timeoutMs: configuration.frameWaitTimeoutMs)
        guard case .success(let firstFrame) = firstFrameResult,
              await isConnectionStillLive(connID, remoteIP: expectedRemoteIP, generation: generation)
        else {
            return
        }

        // Only Hello (0x10) or PairInit (0x01) may open a stream (wire-protocol exact order and direction).
        guard firstFrame.rawType == FrameType.hello.rawValue
            || firstFrame.rawType == FrameType.pairInit.rawValue
        else {
            return
        }

        generation.markExchangeStarted(connID: connID)

        let closeHandle: @Sendable () -> Void = { [weak self] in
            connection.close()
            guard let self else { return }
            Task {
                await self.closeConnection(connID)
            }
        }

        guard let exchange = await codec.makeExchange(
            connectionID: connID,
            boundary: boundary,
            firstFrameType: firstFrame.rawType,
            closeConnection: closeHandle
        ) else {
            return
        }

        guard !Task.isCancelled,
              await isConnectionStillLive(connID, remoteIP: expectedRemoteIP, generation: generation)
        else {
            await exchange.abort(waitToken: nil, reason: .cancelled)
            return
        }

        if firstFrame.rawType == FrameType.hello.rawValue {
            transferredToTicket = await driveSessionExchange(
                connID: connID,
                connection: connection,
                boundary: boundary,
                helloFrame: firstFrame,
                exchange: exchange,
                generation: generation
            )
        } else {
            await drivePairingExchange(
                connID: connID,
                connection: connection,
                remoteIP: expectedRemoteIP,
                pairInitFrame: firstFrame,
                exchange: exchange,
                generation: generation
            )
        }
    }

    /// Writes `outboundFrame` and reads the next incoming frame under a SINGLE absolute deadline
    /// derived from Core's `FrameWait` (`min(wait.deadlineMs, now + frameWaitTimeoutMs)` computed once
    /// BEFORE writing), so a late write never extends the read deadline.
    private func writeAndAwaitNextFrame(
        outboundFrame: WireFrame,
        wait: FrameWait,
        connID: UUID,
        connection: any SignalingConnection,
        remoteIP: String,
        exchange: any ServerSignalingExchange,
        generation: ListenerGeneration
    ) async -> WireFrame? {
        let nowBeforeWrite = clock.nowMs()
        let effectiveDeadlineMs = min(wait.deadlineMs, nowBeforeWrite &+ configuration.frameWaitTimeoutMs)

        guard effectiveDeadlineMs > nowBeforeWrite else {
            await notifyServerWaitExpired(exchange: exchange, wait: wait)
            return nil
        }
        let writeTimeoutMs = effectiveDeadlineMs - nowBeforeWrite
        let writeRes = await connection.writeFrame(
            outboundFrame,
            isFinal: false,
            timeoutMs: writeTimeoutMs
        )
        guard await isConnectionStillLive(connID, remoteIP: remoteIP, generation: generation) else {
            await exchange.abort(waitToken: wait.token, reason: .cancelled)
            return nil
        }
        switch writeRes {
        case .success:
            break
        case .failure(.timeout):
            await notifyServerWaitExpired(exchange: exchange, wait: wait)
            return nil
        case .failure(let err):
            await exchange.abort(waitToken: wait.token, reason: err)
            return nil
        }

        // Recompute remaining time against the SAME absolute deadline — a late write never extends it!
        guard let readTimeoutMs = clock.remainingMs(until: effectiveDeadlineMs) else {
            await notifyServerWaitExpired(exchange: exchange, wait: wait)
            return nil
        }
        let readResult = await connection.readFrame(timeoutMs: readTimeoutMs)
        guard await isConnectionStillLive(connID, remoteIP: remoteIP, generation: generation) else {
            await exchange.abort(waitToken: wait.token, reason: .cancelled)
            return nil
        }
        switch readResult {
        case .success(let frame):
            guard clock.nowMs() < effectiveDeadlineMs else {
                await notifyServerWaitExpired(exchange: exchange, wait: wait)
                return nil
            }
            return frame
        case .failure(.timeout):
            await notifyServerWaitExpired(exchange: exchange, wait: wait)
            return nil
        case .failure(let failure):
            await exchange.abort(waitToken: wait.token, reason: failure)
            return nil
        }
    }

    private func notifyServerWaitExpired(
        exchange: any ServerSignalingExchange,
        wait: FrameWait
    ) async {
        if clock.nowMs() >= wait.deadlineMs {
            await exchange.handleWaitTimeout(waitToken: wait.token, deadlineMs: wait.deadlineMs)
        } else {
            await exchange.abort(waitToken: wait.token, reason: .timeout)
        }
    }

    /// Drives `Hello (0x10) -> Challenge (0x11) -> Offer (0x12) -> holdOffer`.
    /// Returns `true` iff connection ownership transferred to a pending Offer ticket.
    private func driveSessionExchange(
        connID: UUID,
        connection: any SignalingConnection,
        boundary: LinkBoundary,
        helloFrame: WireFrame,
        exchange: any ServerSignalingExchange,
        generation: ListenerGeneration
    ) async -> Bool {
        let remoteIP = boundary.remoteAddress
        let expectedTarget = generation.target
        let listenerGeneration = generation.id
        guard await isConnectionStillLive(connID, remoteIP: remoteIP, generation: generation) else {
            await exchange.abort(waitToken: nil, reason: .boundaryViolation)
            return false
        }

        let helloAction = await exchange.handleFrame(helloFrame, waitToken: nil)
        guard await isConnectionStillLive(connID, remoteIP: remoteIP, generation: generation) else {
            await exchange.abort(waitToken: nil, reason: .cancelled)
            return false
        }

        let offerWait: FrameWait
        let challengeFrame: WireFrame
        switch helloAction {
        case .sendAndContinue(let frame, let wait):
            guard frame.rawType == FrameType.challenge.rawValue else {
                await exchange.abort(waitToken: wait.token, reason: .malformed)
                return false
            }
            challengeFrame = frame
            offerWait = wait

        case .sendAndClose(let rejectFrame):
            guard rejectFrame.rawType == FrameType.rejectPlain.rawValue else {
                await exchange.abort(waitToken: nil, reason: .malformed)
                return false
            }
            _ = await connection.writeFrame(
                rejectFrame,
                isFinal: true,
                timeoutMs: configuration.frameWaitTimeoutMs
            )
            return false

        case .close, .holdOffer:
            return false
        }

        // Write Challenge and read Offer (0x12) under the SAME Core FrameWait deadline.
        guard let offerFrame = await writeAndAwaitNextFrame(
            outboundFrame: challengeFrame,
            wait: offerWait,
            connID: connID,
            connection: connection,
            remoteIP: remoteIP,
            exchange: exchange,
            generation: generation
        ) else {
            return false
        }

        guard offerFrame.rawType == FrameType.offer.rawValue else {
            await exchange.abort(waitToken: offerWait.token, reason: .malformed)
            return false
        }

        // Install the receive-based disconnect/unsolicited-byte watch and AWAIT its initial
        // MSG_PEEK probe BEFORE starting authentication so an already-pending FIN or trailing
        // byte cannot race past authentication and dispatch onOffer.
        let watchState = OfferWatchStateBox()
        let authorityRef = self.authority
        if let immediateWatchFailure = await connection.startDisconnectWatch(onEvent: { reason in
            let ticketToCancel = watchState.recordDisconnect(reason)
            if let ticketToCancel {
                Task {
                    await authorityRef.handleTicketDisconnect(ticket: ticketToCancel, reason: reason)
                }
            }
        }) {
            connection.stopDisconnectWatch()
            await exchange.abort(waitToken: offerWait.token, reason: immediateWatchFailure)
            return false
        }

        // Production authority-backed path: check membership, authenticate Offer, promote pending
        // (invalidating prior-revision tickets immediately), bind watch, register the held Offer ticket,
        // and synchronously deliver `onOffer` in ONE serialized step on the credential executor!
        // Authority-backed codecs NEVER fall through to the test-only fallback `handleFrame` path.
        if codec is (any AdmissionAuthorityBackedCodec) {
            guard let authorityExchange = exchange as? (any AuthorityOfferAcceptingExchange) else {
                connection.stopDisconnectWatch()
                await exchange.abort(waitToken: offerWait.token, reason: .internalError)
                return false
            }
            let authorityAction = await authorityExchange.acceptOfferOnAuthority(
                frame: offerFrame,
                waitToken: offerWait.token,
                connection: connection,
                boundary: boundary,
                expectedTarget: expectedTarget,
                listenerGeneration: listenerGeneration,
                watchState: watchState,
                newID: newID
            )
            switch authorityAction {
            case .offerDispatched:
                return true

            case .sendAndClose(let replyFrame):
                connection.stopDisconnectWatch()
                guard replyFrame.rawType == FrameType.rejectPlain.rawValue
                    || replyFrame.rawType == FrameType.reject.rawValue
                else {
                    return false
                }
                _ = await connection.writeFrame(
                    replyFrame,
                    isFinal: true,
                    timeoutMs: configuration.frameWaitTimeoutMs
                )
                return false

            case .close:
                connection.stopDisconnectWatch()
                return false
            }
        }

        // Fallback path for non-Core test codecs (e.g. FakeServerCodec):
        let offerAction = await exchange.handleFrame(offerFrame, waitToken: offerWait.token)

        // Reject cancelled connections, removed peers, or superseded listener callbacks before offer dispatch.
        guard await isConnectionStillLive(connID, remoteIP: remoteIP, generation: generation),
              !connection.isClosedSnapshot
        else {
            connection.stopDisconnectWatch()
            let reason = watchState.disconnectReason ?? .cancelled
            await exchange.abort(waitToken: nil, reason: reason)
            return false
        }

        switch offerAction {
        case .holdOffer(let verifiedOffer):
            let linkID = newID()
            let ticket = newID()
            let registered = await authority.registerFallbackOfferTicket(
                linkID: linkID,
                ticket: ticket,
                offer: verifiedOffer,
                exchangeID: connID,
                boundary: boundary,
                expectedTarget: expectedTarget,
                listenerGeneration: listenerGeneration,
                connection: connection,
                watchState: watchState,
                exchange: exchange
            )
            guard registered else {
                return false
            }
            return true

        case .sendAndClose(let replyFrame):
            connection.stopDisconnectWatch()
            guard replyFrame.rawType == FrameType.rejectPlain.rawValue
                || replyFrame.rawType == FrameType.reject.rawValue
            else {
                await exchange.abort(waitToken: nil, reason: .malformed)
                return false
            }
            _ = await connection.writeFrame(
                replyFrame,
                isFinal: true,
                timeoutMs: configuration.frameWaitTimeoutMs
            )
            return false

        case .close, .sendAndContinue:
            connection.stopDisconnectWatch()
            return false
        }
    }

    /// Drives strict wire-protocol pairing sequence:
    /// `01 PairInit -> 02 PairResp -> 03 PairConfirmI -> 04 PairConfirmR -> 05 PairDone`.
    private func drivePairingExchange(
        connID: UUID,
        connection: any SignalingConnection,
        remoteIP: String,
        pairInitFrame: WireFrame,
        exchange: any ServerSignalingExchange,
        generation: ListenerGeneration
    ) async {
        // Step 1: PairInit (0x01) -> PairResp (0x02) or PairReject (0x0F).
        guard await isConnectionStillLive(connID, remoteIP: remoteIP, generation: generation) else {
            await exchange.abort(waitToken: nil, reason: .boundaryViolation)
            return
        }
        let initAction = await exchange.handleFrame(pairInitFrame, waitToken: nil)
        guard await isConnectionStillLive(connID, remoteIP: remoteIP, generation: generation) else {
            let nextWaitToken: UInt64?
            if case .sendAndContinue(_, let wait) = initAction {
                nextWaitToken = wait.token
            } else {
                nextWaitToken = nil
            }
            await exchange.abort(waitToken: nextWaitToken, reason: .cancelled)
            return
        }

        let respFrame: WireFrame
        let confirmIWait: FrameWait
        switch initAction {
        case .sendAndContinue(let frame, let wait):
            guard frame.rawType == FrameType.pairResp.rawValue else {
                await exchange.abort(waitToken: wait.token, reason: .malformed)
                return
            }
            respFrame = frame
            confirmIWait = wait
        case .sendAndClose(let rejectFrame):
            guard rejectFrame.rawType == FrameType.pairReject.rawValue else {
                await exchange.abort(waitToken: nil, reason: .malformed)
                return
            }
            _ = await connection.writeFrame(
                rejectFrame,
                isFinal: true,
                timeoutMs: configuration.frameWaitTimeoutMs
            )
            return
        case .close, .holdOffer:
            return
        }

        // Step 2: Write PairResp and read PairConfirmI (0x03) under the SAME Core FrameWait deadline.
        guard let confirmIFrame = await writeAndAwaitNextFrame(
            outboundFrame: respFrame,
            wait: confirmIWait,
            connID: connID,
            connection: connection,
            remoteIP: remoteIP,
            exchange: exchange,
            generation: generation
        ) else {
            return
        }

        let confirmAction = await exchange.handleFrame(confirmIFrame, waitToken: confirmIWait.token)
        guard await isConnectionStillLive(connID, remoteIP: remoteIP, generation: generation) else {
            let nextWaitToken: UInt64?
            if case .sendAndContinue(_, let wait) = confirmAction {
                nextWaitToken = wait.token
            } else {
                nextWaitToken = nil
            }
            await exchange.abort(waitToken: nextWaitToken, reason: .cancelled)
            return
        }

        let confirmRFrame: WireFrame
        let doneWait: FrameWait
        switch confirmAction {
        case .sendAndContinue(let frame, let wait):
            guard frame.rawType == FrameType.pairConfirmR.rawValue else {
                await exchange.abort(waitToken: wait.token, reason: .malformed)
                return
            }
            confirmRFrame = frame
            doneWait = wait
        case .sendAndClose(let rejectFrame):
            guard rejectFrame.rawType == FrameType.pairReject.rawValue else {
                await exchange.abort(waitToken: nil, reason: .malformed)
                return
            }
            _ = await connection.writeFrame(
                rejectFrame,
                isFinal: true,
                timeoutMs: configuration.frameWaitTimeoutMs
            )
            return
        case .close, .holdOffer:
            return
        }

        // Step 3: Write PairConfirmR and read PairDone (0x05) under the SAME Core FrameWait deadline.
        guard let doneFrame = await writeAndAwaitNextFrame(
            outboundFrame: confirmRFrame,
            wait: doneWait,
            connID: connID,
            connection: connection,
            remoteIP: remoteIP,
            exchange: exchange,
            generation: generation
        ) else {
            return
        }

        // Pairing defines only two responder reply positions (after PairInit and after PairConfirmI).
        // Process PairDone and close without transmitting any PairReject.
        _ = await exchange.handleFrame(doneFrame, waitToken: doneWait.token)
    }
}
