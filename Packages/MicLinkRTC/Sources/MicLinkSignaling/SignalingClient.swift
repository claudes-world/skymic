// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore
import os

/// Factory creating outbound Tailscale TCP connections (backed by `IP_BOUND_IF` BSD sockets in production, mockable in unit tests).
public protocol SignalingTransportClientFactory: Sendable {
    func makeConnection(
        localAddress: String,
        interfaceName: String,
        interfaceIndex: UInt32,
        remoteAddress: String,
        port: UInt16
    ) throws -> any SignalingConnection
}

/// Production BSD TCP client factory bound strictly to a local Tailscale IPv4
/// and exact `utun*` interface index via `IP_BOUND_IF`.
public struct BSDTransportClientFactory: SignalingTransportClientFactory {
    public init() {}

    public func makeConnection(
        localAddress: String,
        interfaceName: String,
        interfaceIndex: UInt32,
        remoteAddress: String,
        port: UInt16
    ) throws -> any SignalingConnection {
        guard TailscaleAddress.isTailscaleIPv4(localAddress),
              TailscaleAddress.isTailscaleIPv4(remoteAddress),
              TailscaleAddress.isTailscaleInterfaceName(interfaceName),
              interfaceIndex != 0,
              port >= Timing.minPort
        else {
            throw SignalFailure.boundaryViolation
        }

        return BSDFramedConnection(
            outboundLocalAddress: localAddress,
            expectedInterfaceName: interfaceName,
            expectedInterfaceIndex: interfaceIndex,
            remoteAddress: remoteAddress,
            remotePort: port
        )
    }
}

/// Configuration for `SignalingClient`.
public struct SignalingClientConfiguration: Sendable {
    public var frameWaitTimeoutMs: UInt64
    public var openTimeoutMs: UInt64
    public var negotiationTimeoutMs: UInt64
    public var connectStaggerMs: UInt64
    public var maxParallelConnects: Int

    public init(
        frameWaitTimeoutMs: UInt64 = Timing.frameWaitTimeoutMs,
        openTimeoutMs: UInt64 = Timing.senderOpenTimeoutMs,
        negotiationTimeoutMs: UInt64 = Timing.senderNegotiationTimeoutMs,
        connectStaggerMs: UInt64 = Timing.senderConnectStaggerMs,
        maxParallelConnects: Int = Timing.senderMaxParallelConnects
    ) {
        self.frameWaitTimeoutMs = max(50, frameWaitTimeoutMs)
        self.openTimeoutMs = max(50, openTimeoutMs)
        self.negotiationTimeoutMs = max(50, negotiationTimeoutMs)
        self.connectStaggerMs = max(1, connectStaggerMs)
        self.maxParallelConnects = max(1, maxParallelConnects)
    }
}

/// Synchronous close handle for an in-flight `SignalingClient.openSession` or `SignalingClient.pair` step.
/// Calling `close()` immediately terminates all pending parallel TCP connect attempts and any active
/// socket in the open/pairing step, and guarantees any late-connecting socket is closed on arrival.
public final class SignalingOpenHandle: Sendable {
    private struct State {
        var closed = false
        var attempts: [UUID: OpenAttemptController] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    /// Snapshot indicating whether `close()` has been called on this handle.
    public var isClosed: Bool {
        state.withLock { $0.closed }
    }

    /// Synchronously closes every active open/pair operation bound to this handle and rejects future ones.
    public func close() {
        let toClose: [OpenAttemptController] = state.withLock { s in
            s.closed = true
            let list = Array(s.attempts.values)
            s.attempts.removeAll()
            return list
        }
        for attempt in toClose {
            attempt.close()
        }
    }

    fileprivate func register(_ attempt: OpenAttemptController) -> Bool {
        state.withLock { s in
            guard !s.closed else { return false }
            s.attempts[attempt.id] = attempt
            return true
        }
    }

    fileprivate func unregister(_ attemptID: UUID) {
        state.withLock { s in
            _ = s.attempts.removeValue(forKey: attemptID)
        }
    }
}

private typealias ConnectedEndpoint = (connection: any SignalingConnection, boundary: LinkBoundary)

#if DEBUG
internal enum DebugVirtualClockTaskLocal {
    @TaskLocal static var isTrackedByCaller = false
}

internal protocol DebugActivityTrackingClock: SignalingClock {
    func debugBeginWork()
    func debugEndWork()
    func debugSleepReacquiringWork(untilMs deadlineMs: UInt64) async throws
}

internal protocol DebugActivityTrackingConnection: SignalingConnection {
    func debugConnectAndResolveReacquiringWork(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) async -> SignalingConnectResult
    func debugCloseAndWaitReacquiringWork() async
    func debugWriteFrameReacquiringWork(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64) async -> Result<Void, SignalFailure>
    func debugReadFrameReacquiringWork(timeoutMs: UInt64) async -> Result<WireFrame, SignalFailure>
}
#endif

/// Coordinates one staggered parallel TCP open step:
/// - Starts a new connect every `connectStaggerMs` (400 ms) while none has connected, with no new connect
///   in the last `connectStaggerMs` (400 ms) of the `openTimeoutMs` (3000 ms) open step.
/// - Keeps at most `maxParallelConnects` (3) unfinished connects open at a time, closing the oldest
///   unfinished one BEFORE starting the next.
/// - Ignores and closes late completions from evicted or losing sockets.
/// - Reports refusal ONLY when at least three connects were started and every started connect was
///   refused (with no connect still open); any still-open connect is waited for until the deadline.
/// - Supports synchronous `close()` at any stage.
private final class OpenAttemptController: Sendable {
    let id = UUID()

    private struct State {
        var isClosed = false
        var isConnectResolved = false
        var startedIndices: Set<Int> = []
        var refusedIndices: Set<Int> = []
        var evictedPendingOutcome: Set<Int> = []
        var activeConnections: [Int: any SignalingConnection] = [:]
        var winningConnection: (any SignalingConnection)?
        var attemptTasks: [Int: Task<Void, Never>] = [:]
        var staggerTask: Task<Void, Never>?
        var deadlineTask: Task<Void, Never>?
        var connectContinuation: CheckedContinuation<Result<ConnectedEndpoint, SignalFailure>, Never>?
        #if DEBUG
        var debugTracker: (any DebugActivityTrackingClock)?
        #endif
    }

    private enum ResolutionAction {
        case none
        case closeOne(any SignalingConnection)
        case resolve(
            result: Result<ConnectedEndpoint, SignalFailure>,
            continuation: CheckedContinuation<Result<ConnectedEndpoint, SignalFailure>, Never>?,
            connectionsToClose: [any SignalingConnection],
            tasksToCancel: [Task<Void, Never>]
        )
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var isClosed: Bool {
        state.withLock { $0.isClosed }
    }

    var isConnectResolvedOrClosed: Bool {
        state.withLock { $0.isClosed || $0.isConnectResolved }
    }

    #if DEBUG
    func setDebugTracker(_ tracker: (any DebugActivityTrackingClock)?) {
        state.withLock { $0.debugTracker = tracker }
    }
    #endif

    func installConnectContinuation(
        _ continuation: CheckedContinuation<Result<ConnectedEndpoint, SignalFailure>, Never>
    ) -> Bool {
        #if DEBUG
        // Read before the continuation is installed: it can be resumed as soon as the lock is released.
        let tracker = state.withLock { $0.debugTracker }
        #endif
        let alreadyClosed = state.withLock { s -> Bool in
            if s.isClosed {
                s.isConnectResolved = true
                return true
            }
            s.connectContinuation = continuation
            return false
        }
        if alreadyClosed {
            continuation.resume(returning: .failure(.cancelled))
            return false
        }
        #if DEBUG
        tracker?.debugEndWork()
        #endif
        return true
    }

    func setStaggerTask(_ task: Task<Void, Never>) {
        let shouldCancel = state.withLock { s -> Bool in
            if s.isClosed || s.isConnectResolved {
                return true
            }
            s.staggerTask = task
            return false
        }
        if shouldCancel {
            task.cancel()
        }
    }

    func setDeadlineTask(_ task: Task<Void, Never>) {
        let shouldCancel = state.withLock { s -> Bool in
            if s.isClosed || s.isConnectResolved {
                return true
            }
            s.deadlineTask = task
            return false
        }
        if shouldCancel {
            task.cancel()
        }
    }

    /// Removes the oldest unfinished connect socket(s) whenever `activeConnections.count >= maxParallel`
    /// so the caller can cancel their task(s) and AWAIT confirmation that their descriptors are closed
    /// BEFORE launching the replacement connect.
    func takeEvictionsIfFull(
        maxParallel: Int
    ) -> (proceed: Bool, evicted: [(index: Int, connection: any SignalingConnection, task: Task<Void, Never>?)]) {
        state.withLock { s in
            guard !s.isClosed, !s.isConnectResolved else {
                return (false, [])
            }
            var toEvict: [(Int, any SignalingConnection, Task<Void, Never>?)] = []
            while s.activeConnections.count >= maxParallel, let oldestIndex = s.activeConnections.keys.min() {
                if let conn = s.activeConnections.removeValue(forKey: oldestIndex) {
                    s.evictedPendingOutcome.insert(oldestIndex)
                    let task = s.attemptTasks.removeValue(forKey: oldestIndex)
                    toEvict.append((oldestIndex, conn, task))
                }
            }
            return (true, toEvict)
        }
    }

    func registerActiveConnection(index: Int, connection: any SignalingConnection) -> Bool {
        let registered = state.withLock { s -> Bool in
            guard !s.isClosed, !s.isConnectResolved else { return false }
            s.activeConnections[index] = connection
            return true
        }
        if !registered {
            connection.close()
        }
        return registered
    }

    func setAttemptTask(index: Int, task: Task<Void, Never>) {
        let shouldCancel = state.withLock { s -> Bool in
            if s.isClosed || s.isConnectResolved {
                return true
            }
            guard s.activeConnections[index] != nil else {
                return false
            }
            s.attemptTasks[index] = task
            return false
        }
        if shouldCancel {
            task.cancel()
        }
    }

    func handleFactoryFailure(
        _ failure: SignalFailure,
        connectDeadlineMs: UInt64,
        clock: any SignalingClock
    ) {
        let action: ResolutionAction = state.withLock { s in
            guard !s.isClosed, !s.isConnectResolved else { return .none }
            if failure == .boundaryViolation {
                return Self.makeTerminalFailureLocked(&s, failure: .boundaryViolation, extraConnection: nil)
            }
            // Socket creation / factory failure did NOT start a TCP connect and is transient:
            // never increments started or refused counts; stagger schedule continues until deadline.
            if clock.nowMs() >= connectDeadlineMs {
                return Self.makeTerminalFailureLocked(&s, failure: .timeout, extraConnection: nil)
            }
            return .none
        }
        perform(action)
    }

    func handleAttemptOutcome(
        index: Int,
        connection: any SignalingConnection,
        outcome: SignalingConnectResult,
        refusalThreshold: Int,
        connectDeadlineMs: UInt64,
        clock: any SignalingClock
    ) {
        let action: ResolutionAction = state.withLock { s in
            _ = s.attemptTasks.removeValue(forKey: index)
            let wasEvicted = s.evictedPendingOutcome.remove(index) != nil

            // Record that an actual TCP connect was started, even for an evicted socket, so an
            // evicted connect is accurately counted as started and never falsely counted as refused.
            if !s.isClosed && !s.isConnectResolved && outcome.didStartConnect {
                s.startedIndices.insert(index)
            }

            // If this attempt was already evicted as the oldest unfinished socket (or if the open step
            // is closed or already resolved), close it immediately and ensure it cannot win.
            guard s.activeConnections.removeValue(forKey: index) != nil,
                  !s.isClosed,
                  !s.isConnectResolved
            else {
                if wasEvicted && !s.isClosed && !s.isConnectResolved {
                    if Self.shouldReportAllRefusedLocked(s, refusalThreshold: refusalThreshold) {
                        return Self.makeTerminalFailureLocked(&s, failure: .unavailable, extraConnection: connection)
                    }
                    if clock.nowMs() >= connectDeadlineMs {
                        return Self.makeTerminalFailureLocked(&s, failure: .timeout, extraConnection: connection)
                    }
                }
                return .closeOne(connection)
            }

            switch outcome {
            case .connected(let boundary):
                if clock.nowMs() >= connectDeadlineMs {
                    return Self.makeTerminalFailureLocked(&s, failure: .timeout, extraConnection: connection)
                }
                s.isConnectResolved = true
                s.winningConnection = connection
                let losers = Array(s.activeConnections.values)
                s.activeConnections.removeAll()
                let tasks = Self.drainTasksLocked(&s)
                let cont = s.connectContinuation
                s.connectContinuation = nil
                return .resolve(
                    result: .success((connection: connection, boundary: boundary)),
                    continuation: cont,
                    connectionsToClose: losers,
                    tasksToCancel: tasks
                )

            case .boundaryViolation:
                return Self.makeTerminalFailureLocked(&s, failure: .boundaryViolation, extraConnection: connection)

            case .refused:
                s.startedIndices.insert(index)
                s.refusedIndices.insert(index)

                if Self.shouldReportAllRefusedLocked(s, refusalThreshold: refusalThreshold) {
                    return Self.makeTerminalFailureLocked(&s, failure: .unavailable, extraConnection: connection)
                }
                if clock.nowMs() >= connectDeadlineMs {
                    return Self.makeTerminalFailureLocked(&s, failure: .timeout, extraConnection: connection)
                }
                return .closeOne(connection)

            case .transient, .cancelled:
                // Transient error (no route, interface down, address unavailable, timeout, socket creation failure)
                // or local cancellation is NEVER a TCP refusal; continue staggering until the deadline.
                if Self.shouldReportAllRefusedLocked(s, refusalThreshold: refusalThreshold) {
                    return Self.makeTerminalFailureLocked(&s, failure: .unavailable, extraConnection: connection)
                }
                if clock.nowMs() >= connectDeadlineMs {
                    return Self.makeTerminalFailureLocked(&s, failure: .timeout, extraConnection: connection)
                }
                return .closeOne(connection)
            }
        }
        perform(action)
    }

    private static func shouldReportAllRefusedLocked(_ s: State, refusalThreshold: Int) -> Bool {
        s.startedIndices.count >= refusalThreshold
            && s.refusedIndices.count == s.startedIndices.count
            && s.activeConnections.isEmpty
            && s.evictedPendingOutcome.isEmpty
    }

    func handleDeadlineExpired() {
        let action: ResolutionAction = state.withLock { s in
            guard !s.isClosed, !s.isConnectResolved else { return .none }
            return Self.makeTerminalFailureLocked(&s, failure: .timeout, extraConnection: nil)
        }
        perform(action)
    }

    func clearWinningConnection() {
        let winner = state.withLock { s -> (any SignalingConnection)? in
            let w = s.winningConnection
            s.winningConnection = nil
            return w
        }
        winner?.close()
    }

    /// Atomically transfers ownership of the winning connection to `SignalingSessionChannel`
    /// unless `close()` has already been called.
    func takeWinningConnectionForChannel() -> (any SignalingConnection)? {
        state.withLock { s in
            guard !s.isClosed else { return nil }
            let conn = s.winningConnection
            s.winningConnection = nil
            return conn
        }
    }

    func close() {
        let action: ResolutionAction = state.withLock { s in
            let wasClosed = s.isClosed
            s.isClosed = true

            var connections = Array(s.activeConnections.values)
            s.activeConnections.removeAll()
            if let winner = s.winningConnection {
                s.winningConnection = nil
                connections.append(winner)
            }
            let tasks = Self.drainTasksLocked(&s)

            if !s.isConnectResolved {
                s.isConnectResolved = true
                let cont = s.connectContinuation
                s.connectContinuation = nil
                return .resolve(
                    result: .failure(.cancelled),
                    continuation: cont,
                    connectionsToClose: connections,
                    tasksToCancel: tasks
                )
            }

            if wasClosed && connections.isEmpty && tasks.isEmpty {
                return .none
            }
            return .resolve(
                result: .failure(.cancelled),
                continuation: nil,
                connectionsToClose: connections,
                tasksToCancel: tasks
            )
        }
        perform(action)
    }

    private static func drainTasksLocked(_ s: inout State) -> [Task<Void, Never>] {
        var tasks = Array(s.attemptTasks.values)
        s.attemptTasks.removeAll()
        if let stagger = s.staggerTask {
            s.staggerTask = nil
            tasks.append(stagger)
        }
        if let dl = s.deadlineTask {
            s.deadlineTask = nil
            tasks.append(dl)
        }
        return tasks
    }

    private static func makeTerminalFailureLocked(
        _ s: inout State,
        failure: SignalFailure,
        extraConnection: (any SignalingConnection)?
    ) -> ResolutionAction {
        s.isConnectResolved = true
        var connections = Array(s.activeConnections.values)
        s.activeConnections.removeAll()
        if let extraConnection {
            connections.append(extraConnection)
        }
        let tasks = drainTasksLocked(&s)
        let cont = s.connectContinuation
        s.connectContinuation = nil
        return .resolve(
            result: .failure(failure),
            continuation: cont,
            connectionsToClose: connections,
            tasksToCancel: tasks
        )
    }

    private func perform(_ action: ResolutionAction) {
        switch action {
        case .none:
            return
        case .closeOne(let connection):
            connection.close()
        case .resolve(let result, let continuation, let connectionsToClose, let tasksToCancel):
            for task in tasksToCancel {
                task.cancel()
            }
            for conn in connectionsToClose {
                conn.close()
            }
            if let continuation {
                #if DEBUG
                state.withLock { $0.debugTracker }?.debugBeginWork()
                #endif
                continuation.resume(returning: result)
            }
        }
    }
}

/// Three outcomes of a client-side wire-protocol pairing exchange.
public enum PairingClientResult: Equatable, Sendable {
    /// Local credential committed at `revision` and `PairDone` was transmitted cleanly.
    case completed(revision: UUID, boundary: LinkBoundary)
    /// Local credential committed at `revision`, but delivery of `PairDone` could not be confirmed
    /// (write failure or deadline expired). The next authenticated `Offer` under `revision` promotes the Mac's pending record.
    case completedUnconfirmedPairDone(revision: UUID, boundary: LinkBoundary, deliveryFailure: SignalFailure)
    /// Pairing failed before local credential commit.
    case failed(PairingClientFailure)
}

/// Shared absolute monotonic deadline helper driven by `SignalingClock`.
/// Ensures earlier machine deadlines win over Core `FrameWait` deadlines and that a late write
/// never extends an existing deadline.
private struct MonotonicDeadline: Sendable {
    let clock: any SignalingClock
    let overallDeadlineMs: UInt64?

    init(clock: any SignalingClock, startMs: UInt64? = nil, overallTimeoutMs: UInt64?) {
        self.clock = clock
        if let overallTimeoutMs {
            self.overallDeadlineMs = (startMs ?? clock.nowMs()) &+ overallTimeoutMs
        } else {
            self.overallDeadlineMs = nil
        }
    }

    var isExpired: Bool {
        guard let overallDeadlineMs else { return false }
        return clock.nowMs() >= overallDeadlineMs
    }

    /// Computes a single absolute deadline for a send+receive step capped by BOTH `overallDeadlineMs`,
    /// Core's `wait.deadlineMs`, and `frameWaitTimeoutMs`.
    func effectiveStepDeadlineMs(wait: FrameWait, frameWaitTimeoutMs: UInt64) -> UInt64 {
        let configDeadline = clock.nowMs() &+ frameWaitTimeoutMs
        var target = min(wait.deadlineMs, configDeadline)
        if let overallDeadlineMs {
            target = min(target, overallDeadlineMs)
        }
        return target
    }

    /// Returns the remaining milliseconds until `deadlineMs`, or `nil` if already expired.
    func remainingMs(until deadlineMs: UInt64) -> UInt64? {
        clock.remainingMs(until: deadlineMs)
    }

    /// Returns remaining milliseconds for a standalone step (e.g., TCP connect or final PairDone send).
    func stepTimeoutMs(frameWaitTimeoutMs: UInt64) -> UInt64? {
        guard let overallDeadlineMs else { return frameWaitTimeoutMs }
        guard let rem = clock.remainingMs(until: overallDeadlineMs) else { return nil }
        return min(frameWaitTimeoutMs, rem)
    }
}

/// Open Phase-1 session channel (TCP connected over Tailscale + `Hello`/`Challenge` verified).
/// Used by the Sender machine between `open` and `negotiate`.
public actor SignalingSessionChannel {
    private enum ChannelState {
        case idle
        case negotiating
        case closed
    }

    /// Verified Tailscale TCP addresses and local `utun` interface index recorded on connect.
    public nonisolated let boundary: LinkBoundary

    private let connection: any SignalingConnection
    private let codec: any SignalingClientSessionCodec
    private let clock: any SignalingClock
    private let frameWaitTimeoutMs: UInt64
    private let defaultNegotiationTimeoutMs: UInt64
    private var state: ChannelState = .idle

    init(
        boundary: LinkBoundary,
        connection: any SignalingConnection,
        codec: any SignalingClientSessionCodec,
        clock: any SignalingClock,
        frameWaitTimeoutMs: UInt64,
        defaultNegotiationTimeoutMs: UInt64
    ) {
        self.boundary = boundary
        self.connection = connection
        self.codec = codec
        self.clock = clock
        self.frameWaitTimeoutMs = frameWaitTimeoutMs
        self.defaultNegotiationTimeoutMs = defaultNegotiationTimeoutMs
    }

    deinit {
        connection.close()
    }

    /// Sends the authenticated `Offer` (`0x12`), receives and verifies `Answer`/`Reject`/`RejectPlain`,
    /// and closes the TCP stream before returning.
    public func negotiate(
        session: UUID,
        offerSDP: Data,
        timeoutMs: UInt64? = nil
    ) async -> Result<Data, SignalFailure> {
        guard state == .idle else { return .failure(.cancelled) }
        if Task.isCancelled {
            state = .closed
            connection.close()
            return .failure(.cancelled)
        }
        state = .negotiating
        defer {
            state = .closed
            connection.close()
        }

        let deadline = MonotonicDeadline(clock: clock, overallTimeoutMs: timeoutMs ?? defaultNegotiationTimeoutMs)

        let outbound: ClientOutboundFrame
        switch await codec.encodeOffer(session: session, sdp: offerSDP) {
        case .success(let value):
            guard state == .negotiating, !Task.isCancelled else { return .failure(.cancelled) }
            guard !deadline.isExpired else { return .failure(.timeout) }
            guard value.frame.rawType == FrameType.offer.rawValue else {
                return .failure(.malformed)
            }
            outbound = value
        case .failure(let err):
            guard state == .negotiating, !Task.isCancelled else { return .failure(.cancelled) }
            guard !deadline.isExpired else { return .failure(.timeout) }
            return .failure(err)
        }

        // Single absolute deadline covering BOTH writing Offer AND reading the reply:
        // a late write never extends the reply deadline.
        let stepDeadlineMs = deadline.effectiveStepDeadlineMs(
            wait: outbound.wait,
            frameWaitTimeoutMs: frameWaitTimeoutMs
        )
        guard let sendTimeout = deadline.remainingMs(until: stepDeadlineMs) else {
            await codec.handleWaitTimeout(waitToken: outbound.wait.token, deadlineMs: outbound.wait.deadlineMs)
            return .failure(.timeout)
        }
        let conn = connection
        let sendResult = await withTaskCancellationHandler {
            await conn.writeFrame(outbound.frame, isFinal: false, timeoutMs: sendTimeout)
        } onCancel: {
            conn.close()
        }
        guard state == .negotiating, !Task.isCancelled else { return .failure(.cancelled) }
        if case .failure(let err) = sendResult {
            if err == .timeout {
                await codec.handleWaitTimeout(waitToken: outbound.wait.token, deadlineMs: outbound.wait.deadlineMs)
            }
            return .failure(err)
        }

        guard let readTimeout = deadline.remainingMs(until: stepDeadlineMs) else {
            await codec.handleWaitTimeout(waitToken: outbound.wait.token, deadlineMs: outbound.wait.deadlineMs)
            return .failure(.timeout)
        }
        let replyFrame: WireFrame
        let readResult = await withTaskCancellationHandler {
            await conn.readFrame(timeoutMs: readTimeout)
        } onCancel: {
            conn.close()
        }
        switch readResult {
        case .success(let frame):
            guard state == .negotiating, !Task.isCancelled else { return .failure(.cancelled) }
            guard clock.nowMs() < stepDeadlineMs else {
                await codec.handleWaitTimeout(waitToken: outbound.wait.token, deadlineMs: outbound.wait.deadlineMs)
                return .failure(.timeout)
            }
            replyFrame = frame
        case .failure(let err):
            guard state == .negotiating, !Task.isCancelled else { return .failure(.cancelled) }
            if err == .timeout {
                await codec.handleWaitTimeout(waitToken: outbound.wait.token, deadlineMs: outbound.wait.deadlineMs)
            }
            return .failure(err)
        }

        guard replyFrame.rawType == FrameType.answer.rawValue
            || replyFrame.rawType == FrameType.reject.rawValue
            || replyFrame.rawType == FrameType.rejectPlain.rawValue
        else {
            return .failure(.malformed)
        }

        let verified = await codec.verifyOfferReply(replyFrame, waitToken: outbound.wait.token)
        guard state == .negotiating, !Task.isCancelled else { return .failure(.cancelled) }
        guard !deadline.isExpired, clock.nowMs() < stepDeadlineMs else { return .failure(.timeout) }

        // Reject frames must never succeed with SDP even if a faulty codec returns .success.
        if replyFrame.rawType != FrameType.answer.rawValue, case .success = verified {
            return .failure(.malformed)
        }
        return verified
    }

    /// Closes the channel immediately (including cancelling any in-flight `negotiate()`).
    public func close() {
        guard state != .closed else { return }
        state = .closed
        connection.close()
    }
}

/// Sender TCP signalling client
/// Requires a confirmed canonical Tailscale IPv4 destination and a local `100.64.0.0/10` address on `utun`.
public struct SignalingClient: Sendable {
    private let configuration: SignalingClientConfiguration
    private let interfaceProvider: any LocalInterfaceProvider
    private let connectionFactory: any SignalingTransportClientFactory
    private let clock: any SignalingClock
    private let lifecycle = SignalingOpenHandle()

    public init(
        configuration: SignalingClientConfiguration = SignalingClientConfiguration(),
        interfaceProvider: any LocalInterfaceProvider = SystemLocalInterfaceProvider(),
        connectionFactory: any SignalingTransportClientFactory = BSDTransportClientFactory(),
        clock: any SignalingClock = ContinuousSignalingClock()
    ) {
        self.configuration = configuration
        self.interfaceProvider = interfaceProvider
        self.connectionFactory = connectionFactory
        self.clock = clock
    }

    /// Synchronously ends all in-flight open/pair steps (including every pending parallel connect
    /// socket and any socket currently exchanging `Hello`/`Challenge` or pairing frames) and rejects
    /// subsequent open/pair calls on this client instance.
    public func close() {
        lifecycle.close()
    }

    /// Phase 1 of a session exchange: connects over Tailscale (staggered parallel TCP connects),
    /// verifies local `100.64.0.0/10` on `utun` and target IPv4, exchanges `Hello` (`0x10`) ->
    /// `Challenge` (`0x11`), and returns the open channel. One absolute deadline (default 3000 ms)
    /// covers connecting and Challenge.
    public func openSession(
        host: String,
        port: UInt16,
        codec: any SignalingClientSessionCodec,
        timeoutMs: UInt64? = nil,
        handle: SignalingOpenHandle? = nil
    ) async -> Result<SignalingSessionChannel, SignalFailure> {
        let attempt = OpenAttemptController()
        guard lifecycle.register(attempt) else {
            attempt.close()
            return .failure(.cancelled)
        }
        defer { lifecycle.unregister(attempt.id) }

        if let handle {
            guard handle.register(attempt) else {
                attempt.close()
                return .failure(.cancelled)
            }
        }
        defer { handle?.unregister(attempt.id) }

        return await withTaskCancellationHandler {
            await runOpenSession(
                host: host,
                port: port,
                codec: codec,
                timeoutMs: timeoutMs,
                attempt: attempt
            )
        } onCancel: {
            attempt.close()
        }
    }

    private func writeFrameTracked(
        _ connection: any SignalingConnection,
        _ frame: WireFrame,
        isFinal: Bool,
        timeoutMs: UInt64
    ) async -> Result<Void, SignalFailure> {
        #if DEBUG
        if clock is any DebugActivityTrackingClock,
           let tracked = connection as? any DebugActivityTrackingConnection
        {
            return await tracked.debugWriteFrameReacquiringWork(frame, isFinal: isFinal, timeoutMs: timeoutMs)
        }
        #endif
        return await connection.writeFrame(frame, isFinal: isFinal, timeoutMs: timeoutMs)
    }

    private func readFrameTracked(
        _ connection: any SignalingConnection,
        timeoutMs: UInt64
    ) async -> Result<WireFrame, SignalFailure> {
        #if DEBUG
        if clock is any DebugActivityTrackingClock,
           let tracked = connection as? any DebugActivityTrackingConnection
        {
            return await tracked.debugReadFrameReacquiringWork(timeoutMs: timeoutMs)
        }
        #endif
        return await connection.readFrame(timeoutMs: timeoutMs)
    }

    private func runOpenSession(
        host: String,
        port: UInt16,
        codec: any SignalingClientSessionCodec,
        timeoutMs: UInt64?,
        attempt: OpenAttemptController
    ) async -> Result<SignalingSessionChannel, SignalFailure> {
        #if DEBUG
        let debugTracker = clock as? any DebugActivityTrackingClock
        let ownsWorkToken: Bool
        if let debugTracker, !DebugVirtualClockTaskLocal.isTrackedByCaller {
            debugTracker.debugBeginWork()
            ownsWorkToken = true
        } else {
            ownsWorkToken = false
        }
        defer {
            if ownsWorkToken { debugTracker?.debugEndWork() }
        }
        #endif

        guard !attempt.isClosed, !Task.isCancelled else {
            attempt.close()
            return .failure(.cancelled)
        }

        let openTimeoutMs = timeoutMs ?? configuration.openTimeoutMs
        let deadline = MonotonicDeadline(clock: clock, overallTimeoutMs: openTimeoutMs)
        let connectDeadlineMs = deadline.overallDeadlineMs ?? (clock.nowMs() &+ openTimeoutMs)

        let connection: any SignalingConnection
        let boundary: LinkBoundary
        switch await connectVerified(
            host: host,
            port: port,
            connectDeadlineMs: connectDeadlineMs,
            attempt: attempt
        ) {
        case .success(let connected):
            connection = connected.connection
            boundary = connected.boundary
        case .failure(let failure):
            return .failure(failure)
        }

        var handedOffToChannel = false
        defer {
            if !handedOffToChannel {
                attempt.clearWinningConnection()
                connection.close()
            }
        }

        guard !attempt.isClosed, !Task.isCancelled else {
            attempt.close()
            return .failure(.cancelled)
        }

        // Send Hello (0x10).
        let outbound: ClientOutboundFrame
        switch await codec.encodeHello() {
        case .success(let value):
            guard !attempt.isClosed, !Task.isCancelled else {
                attempt.close()
                return .failure(.cancelled)
            }
            guard !deadline.isExpired else {
                connection.close()
                return .failure(.timeout)
            }
            guard value.frame.rawType == FrameType.hello.rawValue else {
                connection.close()
                return .failure(.malformed)
            }
            outbound = value
        case .failure(let failure):
            connection.close()
            if attempt.isClosed || Task.isCancelled { return .failure(.cancelled) }
            if deadline.isExpired { return .failure(.timeout) }
            return .failure(failure)
        }

        // Single absolute deadline covering BOTH writing Hello AND reading Challenge,
        // bounded by the same overall open deadline started before TCP connect.
        let stepDeadlineMs = deadline.effectiveStepDeadlineMs(
            wait: outbound.wait,
            frameWaitTimeoutMs: configuration.frameWaitTimeoutMs
        )
        guard let sendTimeout = deadline.remainingMs(until: stepDeadlineMs) else {
            await codec.handleWaitTimeout(waitToken: outbound.wait.token, deadlineMs: outbound.wait.deadlineMs)
            connection.close()
            return .failure(.timeout)
        }
        if case .failure(let err) = await writeFrameTracked(connection, outbound.frame, isFinal: false, timeoutMs: sendTimeout) {
            if err == .timeout {
                await codec.handleWaitTimeout(waitToken: outbound.wait.token, deadlineMs: outbound.wait.deadlineMs)
            }
            connection.close()
            if attempt.isClosed || Task.isCancelled { return .failure(.cancelled) }
            return .failure(err)
        }
        guard !attempt.isClosed, !Task.isCancelled else {
            attempt.close()
            return .failure(.cancelled)
        }

        // Receive Challenge (0x11) or RejectPlain (0x1F) under the SAME deadline.
        guard let readTimeout = deadline.remainingMs(until: stepDeadlineMs) else {
            await codec.handleWaitTimeout(waitToken: outbound.wait.token, deadlineMs: outbound.wait.deadlineMs)
            connection.close()
            return .failure(.timeout)
        }
        let challengeFrame: WireFrame
        switch await readFrameTracked(connection, timeoutMs: readTimeout) {
        case .success(let frame):
            guard !attempt.isClosed, !Task.isCancelled else {
                attempt.close()
                return .failure(.cancelled)
            }
            guard clock.nowMs() < stepDeadlineMs else {
                await codec.handleWaitTimeout(waitToken: outbound.wait.token, deadlineMs: outbound.wait.deadlineMs)
                connection.close()
                return .failure(.timeout)
            }
            challengeFrame = frame
        case .failure(let err):
            if err == .timeout {
                await codec.handleWaitTimeout(waitToken: outbound.wait.token, deadlineMs: outbound.wait.deadlineMs)
            }
            connection.close()
            if attempt.isClosed || Task.isCancelled { return .failure(.cancelled) }
            return .failure(err)
        }

        guard challengeFrame.rawType == FrameType.challenge.rawValue
            || challengeFrame.rawType == FrameType.rejectPlain.rawValue
        else {
            connection.close()
            return .failure(.malformed)
        }

        switch await codec.verifyChallenge(challengeFrame, waitToken: outbound.wait.token) {
        case .success:
            guard !attempt.isClosed, !Task.isCancelled else {
                attempt.close()
                return .failure(.cancelled)
            }
            guard !deadline.isExpired, clock.nowMs() < stepDeadlineMs else {
                connection.close()
                return .failure(.timeout)
            }
            guard challengeFrame.rawType == FrameType.challenge.rawValue else {
                connection.close()
                return .failure(.malformed)
            }
            guard let handedOffConnection = attempt.takeWinningConnectionForChannel() else {
                connection.close()
                return .failure(.cancelled)
            }
            handedOffToChannel = true
            let channel = SignalingSessionChannel(
                boundary: boundary,
                connection: handedOffConnection,
                codec: codec,
                clock: clock,
                frameWaitTimeoutMs: configuration.frameWaitTimeoutMs,
                defaultNegotiationTimeoutMs: configuration.negotiationTimeoutMs
            )
            return .success(channel)

        case .failure(let failure):
            connection.close()
            if attempt.isClosed || Task.isCancelled { return .failure(.cancelled) }
            if deadline.isExpired { return .failure(.timeout) }
            return .failure(failure)
        }
    }

    /// Drives a complete wire-protocol pairing exchange over one Tailscale TCP stream using the same
    /// staggered parallel connect step:
    /// `01 PairInit -> 02 PairResp -> 03 PairConfirmI -> 04 PairConfirmR -> 05 PairDone`.
    public func pair(
        host: String,
        port: UInt16,
        codec: any SignalingClientPairingCodec,
        timeoutMs: UInt64? = nil,
        handle: SignalingOpenHandle? = nil
    ) async -> PairingClientResult {
        let attempt = OpenAttemptController()
        guard lifecycle.register(attempt) else {
            attempt.close()
            return .failed(.cancelled)
        }
        defer { lifecycle.unregister(attempt.id) }

        if let handle {
            guard handle.register(attempt) else {
                attempt.close()
                return .failed(.cancelled)
            }
        }
        defer { handle?.unregister(attempt.id) }

        return await withTaskCancellationHandler {
            await runPair(
                host: host,
                port: port,
                codec: codec,
                timeoutMs: timeoutMs,
                attempt: attempt
            )
        } onCancel: {
            attempt.close()
        }
    }

    private func runPair(
        host: String,
        port: UInt16,
        codec: any SignalingClientPairingCodec,
        timeoutMs: UInt64?,
        attempt: OpenAttemptController
    ) async -> PairingClientResult {
        #if DEBUG
        let debugTracker = clock as? any DebugActivityTrackingClock
        let ownsWorkToken: Bool
        if let debugTracker, !DebugVirtualClockTaskLocal.isTrackedByCaller {
            debugTracker.debugBeginWork()
            ownsWorkToken = true
        } else {
            ownsWorkToken = false
        }
        defer {
            if ownsWorkToken { debugTracker?.debugEndWork() }
        }
        #endif

        guard !attempt.isClosed, !Task.isCancelled else {
            attempt.close()
            return .failed(.cancelled)
        }

        let startMs = clock.nowMs()
        let deadline = MonotonicDeadline(clock: clock, startMs: startMs, overallTimeoutMs: timeoutMs)
        let defaultConnectDeadlineMs = startMs &+ configuration.openTimeoutMs
        let connectDeadlineMs: UInt64
        if let overall = deadline.overallDeadlineMs {
            connectDeadlineMs = min(overall, defaultConnectDeadlineMs)
        } else {
            connectDeadlineMs = defaultConnectDeadlineMs
        }

        let connection: any SignalingConnection
        let boundary: LinkBoundary
        switch await connectVerified(
            host: host,
            port: port,
            connectDeadlineMs: connectDeadlineMs,
            attempt: attempt
        ) {
        case .success(let connected):
            connection = connected.connection
            boundary = connected.boundary
        case .failure(let failure):
            return .failed(CoreAdapterHelpers.mapSignalFailureToPairingClientFailure(failure))
        }
        defer {
            attempt.clearWinningConnection()
            connection.close()
        }

        guard !attempt.isClosed, !Task.isCancelled else {
            attempt.close()
            return .failed(.cancelled)
        }

        // Step 1: Send PairInit (0x01) and receive PairResp (0x02) or PairReject (0x0F) under one FrameWait deadline.
        let initOutbound: ClientOutboundFrame
        switch await codec.encodePairInit() {
        case .success(let value):
            guard !attempt.isClosed, !Task.isCancelled else { return .failed(.cancelled) }
            guard !deadline.isExpired else { return .failed(.timeout) }
            guard value.frame.rawType == FrameType.pairInit.rawValue else {
                return .failed(.malformed)
            }
            initOutbound = value
        case .failure(let failure):
            if attempt.isClosed || Task.isCancelled { return .failed(.cancelled) }
            return .failed(CoreAdapterHelpers.mapSignalFailureToPairingClientFailure(failure))
        }

        let respStepDeadlineMs = deadline.effectiveStepDeadlineMs(
            wait: initOutbound.wait,
            frameWaitTimeoutMs: configuration.frameWaitTimeoutMs
        )
        guard let t1 = deadline.remainingMs(until: respStepDeadlineMs) else {
            await codec.handleWaitTimeout(waitToken: initOutbound.wait.token, deadlineMs: initOutbound.wait.deadlineMs)
            return .failed(.timeout)
        }
        if case .failure(let err) = await writeFrameTracked(connection, initOutbound.frame, isFinal: false, timeoutMs: t1) {
            if err == .timeout {
                await codec.handleWaitTimeout(waitToken: initOutbound.wait.token, deadlineMs: initOutbound.wait.deadlineMs)
            }
            if attempt.isClosed || Task.isCancelled { return .failed(.cancelled) }
            return .failed(CoreAdapterHelpers.mapSignalFailureToPairingClientFailure(err))
        }

        guard let t2 = deadline.remainingMs(until: respStepDeadlineMs) else {
            await codec.handleWaitTimeout(waitToken: initOutbound.wait.token, deadlineMs: initOutbound.wait.deadlineMs)
            return .failed(.timeout)
        }
        let respFrame: WireFrame
        switch await readFrameTracked(connection, timeoutMs: t2) {
        case .success(let frame):
            guard !attempt.isClosed, !Task.isCancelled else { return .failed(.cancelled) }
            guard clock.nowMs() < respStepDeadlineMs else {
                await codec.handleWaitTimeout(waitToken: initOutbound.wait.token, deadlineMs: initOutbound.wait.deadlineMs)
                return .failed(.timeout)
            }
            respFrame = frame
        case .failure(let err):
            if err == .timeout {
                await codec.handleWaitTimeout(waitToken: initOutbound.wait.token, deadlineMs: initOutbound.wait.deadlineMs)
            }
            if attempt.isClosed || Task.isCancelled { return .failed(.cancelled) }
            return .failed(CoreAdapterHelpers.mapSignalFailureToPairingClientFailure(err))
        }

        guard respFrame.rawType == FrameType.pairResp.rawValue
            || respFrame.rawType == FrameType.pairReject.rawValue
        else {
            return .failed(.malformed)
        }

        let confirmIFrame: WireFrame
        let confirmRWait: FrameWait
        switch await codec.handleServerFrame(respFrame, waitToken: initOutbound.wait.token) {
        case .sendAndContinue(let frame, let wait):
            guard !attempt.isClosed, !Task.isCancelled else { return .failed(.cancelled) }
            guard !deadline.isExpired else { return .failed(.timeout) }
            guard respFrame.rawType == FrameType.pairResp.rawValue,
                  frame.rawType == FrameType.pairConfirmI.rawValue
            else {
                return .failed(.malformed)
            }
            confirmIFrame = frame
            confirmRWait = wait
        case .failed(let err):
            return .failed(err)
        case .commitAndSendPairDone:
            return .failed(.malformed)
        }

        // Step 3 & 4: Send PairConfirmI (0x03) and receive PairConfirmR (0x04) / PairReject (0x0F) under one FrameWait deadline.
        let confirmRStepDeadlineMs = deadline.effectiveStepDeadlineMs(
            wait: confirmRWait,
            frameWaitTimeoutMs: configuration.frameWaitTimeoutMs
        )
        guard let t3 = deadline.remainingMs(until: confirmRStepDeadlineMs) else {
            await codec.handleWaitTimeout(waitToken: confirmRWait.token, deadlineMs: confirmRWait.deadlineMs)
            return .failed(.timeout)
        }
        if case .failure(let err) = await writeFrameTracked(connection, confirmIFrame, isFinal: false, timeoutMs: t3) {
            if err == .timeout {
                await codec.handleWaitTimeout(waitToken: confirmRWait.token, deadlineMs: confirmRWait.deadlineMs)
            }
            if attempt.isClosed || Task.isCancelled { return .failed(.cancelled) }
            return .failed(CoreAdapterHelpers.mapSignalFailureToPairingClientFailure(err))
        }

        guard let t4 = deadline.remainingMs(until: confirmRStepDeadlineMs) else {
            await codec.handleWaitTimeout(waitToken: confirmRWait.token, deadlineMs: confirmRWait.deadlineMs)
            return .failed(.timeout)
        }
        let confirmRFrame: WireFrame
        switch await readFrameTracked(connection, timeoutMs: t4) {
        case .success(let frame):
            guard !attempt.isClosed, !Task.isCancelled else { return .failed(.cancelled) }
            guard clock.nowMs() < confirmRStepDeadlineMs else {
                await codec.handleWaitTimeout(waitToken: confirmRWait.token, deadlineMs: confirmRWait.deadlineMs)
                return .failed(.timeout)
            }
            confirmRFrame = frame
        case .failure(let err):
            if err == .timeout {
                await codec.handleWaitTimeout(waitToken: confirmRWait.token, deadlineMs: confirmRWait.deadlineMs)
            }
            if attempt.isClosed || Task.isCancelled { return .failed(.cancelled) }
            return .failed(CoreAdapterHelpers.mapSignalFailureToPairingClientFailure(err))
        }

        guard confirmRFrame.rawType == FrameType.pairConfirmR.rawValue
            || confirmRFrame.rawType == FrameType.pairReject.rawValue
        else {
            return .failed(.malformed)
        }

        let committedRevision: UUID
        let doneFrame: WireFrame
        switch await codec.handleServerFrame(confirmRFrame, waitToken: confirmRWait.token) {
        case .commitAndSendPairDone(let revision, let frame):
            guard confirmRFrame.rawType == FrameType.pairConfirmR.rawValue,
                  frame.rawType == FrameType.pairDone.rawValue
            else {
                return .completedUnconfirmedPairDone(
                    revision: revision,
                    boundary: boundary,
                    deliveryFailure: .malformed
                )
            }
            committedRevision = revision
            doneFrame = frame
        case .failed(let err):
            return .failed(err)
        case .sendAndContinue:
            return .failed(.malformed)
        }

        // Step 5: Local credential is ALREADY committed at `committedRevision`!
        // Attempt to deliver terminal PairDone (0x05). If cancelled, expired, or write fails,
        // preserve `committedRevision` via `.completedUnconfirmedPairDone` so the next Offer promotes it.
        guard !attempt.isClosed, !Task.isCancelled else {
            return .completedUnconfirmedPairDone(
                revision: committedRevision,
                boundary: boundary,
                deliveryFailure: .cancelled
            )
        }
        guard let t5 = deadline.stepTimeoutMs(frameWaitTimeoutMs: configuration.frameWaitTimeoutMs) else {
            return .completedUnconfirmedPairDone(
                revision: committedRevision,
                boundary: boundary,
                deliveryFailure: .timeout
            )
        }
        if case .failure(let err) = await writeFrameTracked(connection, doneFrame, isFinal: true, timeoutMs: t5) {
            return .completedUnconfirmedPairDone(
                revision: committedRevision,
                boundary: boundary,
                deliveryFailure: err
            )
        }

        return .completed(revision: committedRevision, boundary: boundary)
    }

    // MARK: - Staggered parallel boundary-verified TCP connect

    private static func isValidClientBoundary(
        _ boundary: LinkBoundary,
        expectedHost: String,
        interfaceProvider: any LocalInterfaceProvider
    ) -> Bool {
        guard TailscaleAddress.isTailscaleIPv4(boundary.localAddress),
              boundary.remoteAddress == expectedHost,
              boundary.localInterfaceIndex != 0,
              let verifiedLocal = interfaceProvider.tailscaleInterface(forIPv4: boundary.localAddress),
              verifiedLocal.index == boundary.localInterfaceIndex
        else {
            return false
        }
        return true
    }

    private func connectVerified(
        host: String,
        port: UInt16,
        connectDeadlineMs: UInt64,
        attempt: OpenAttemptController
    ) async -> Result<ConnectedEndpoint, SignalFailure> {
        guard !attempt.isClosed, !Task.isCancelled else {
            return .failure(.cancelled)
        }

        // Require canonical Tailscale IPv4 destination and valid port 1...65535.
        guard TailscaleAddress.isTailscaleIPv4(host), port >= Timing.minPort else {
            return .failure(.boundaryViolation)
        }

        let clk = clock
        guard clk.remainingMs(until: connectDeadlineMs) != nil else {
            return .failure(.timeout)
        }

        let staggerMs = configuration.connectStaggerMs
        let noConnectTailMs = configuration.connectStaggerMs
        let maxParallel = configuration.maxParallelConnects
        let refusalThreshold = 3

        let factory = connectionFactory
        let ifaceProvider = interfaceProvider
        #if DEBUG
        let debugTracker = clk as? any DebugActivityTrackingClock
        attempt.setDebugTracker(debugTracker)
        #endif

        let launchAttempt: @Sendable (Int) async -> Void = { index in
            guard !Task.isCancelled, !attempt.isConnectResolvedOrClosed else { return }
            guard let remMs = clk.remainingMs(until: connectDeadlineMs) else {
                attempt.handleDeadlineExpired()
                return
            }
            if index > 0 && remMs <= noConnectTailMs {
                return
            }

            // Look up the local Tailscale `utun` address fresh before EACH connect because the
            // tunnel can return (or move to a fresh IP/interface) during the open attempt.
            // A missing Tailscale address is transient: do not start a connect, do not count it as
            // started or refused, and continue the 400 ms schedule until the deadline.
            guard ifaceProvider.tailscaleIPv4Interfaces().first != nil else {
                return
            }

            // At most `maxParallel` (3) sockets may be open at a time.
            // When the next connect would exceed the cap, evict the oldest unfinished one and AWAIT
            // confirmation that its connect has terminated and its descriptor is closed BEFORE
            // creating the replacement socket.
            let (proceed, evicted) = attempt.takeEvictionsIfFull(maxParallel: maxParallel)
            guard proceed else { return }
            for item in evicted {
                item.task?.cancel()
                #if DEBUG
                if debugTracker != nil, let tracked = item.connection as? any DebugActivityTrackingConnection {
                    await tracked.debugCloseAndWaitReacquiringWork()
                } else {
                    await item.connection.closeAndWaitForDescriptorClosed()
                }
                #else
                await item.connection.closeAndWaitForDescriptorClosed()
                #endif
            }

            // Recheck cancellation, resolution, remaining deadline/tail window, and local Tailscale
            // address AFTER awaiting descriptor closure.
            guard !Task.isCancelled, !attempt.isConnectResolvedOrClosed else { return }
            guard let remAfterEvict = clk.remainingMs(until: connectDeadlineMs) else {
                attempt.handleDeadlineExpired()
                return
            }
            if index > 0 && remAfterEvict <= noConnectTailMs {
                return
            }
            guard let localTailscale = ifaceProvider.tailscaleIPv4Interfaces().first else {
                return
            }

            let connection: any SignalingConnection
            do {
                connection = try factory.makeConnection(
                    localAddress: localTailscale.address,
                    interfaceName: localTailscale.name,
                    interfaceIndex: localTailscale.index,
                    remoteAddress: host,
                    port: port
                )
            } catch let failure as SignalFailure {
                attempt.handleFactoryFailure(
                    failure,
                    connectDeadlineMs: connectDeadlineMs,
                    clock: clk
                )
                return
            } catch {
                attempt.handleFactoryFailure(
                    .unavailable,
                    connectDeadlineMs: connectDeadlineMs,
                    clock: clk
                )
                return
            }

            guard attempt.registerActiveConnection(index: index, connection: connection) else {
                return
            }

            #if DEBUG
            debugTracker?.debugBeginWork()
            #endif
            let task = Task<Void, Never> {
                #if DEBUG
                defer { debugTracker?.debugEndWork() }
                let rawResult: SignalingConnectResult
                if debugTracker != nil, let tracked = connection as? any DebugActivityTrackingConnection {
                    rawResult = await tracked.debugConnectAndResolveReacquiringWork(
                        timeoutMs: remAfterEvict,
                        interfaceProvider: ifaceProvider
                    )
                } else {
                    rawResult = await connection.connectAndResolveBoundary(
                        timeoutMs: remAfterEvict,
                        interfaceProvider: ifaceProvider
                    )
                }
                #else
                let rawResult = await connection.connectAndResolveBoundary(
                    timeoutMs: remAfterEvict,
                    interfaceProvider: ifaceProvider
                )
                #endif
                let verifiedResult: SignalingConnectResult
                switch rawResult {
                case .connected(let boundary):
                    if Self.isValidClientBoundary(boundary, expectedHost: host, interfaceProvider: ifaceProvider) {
                        verifiedResult = .connected(boundary)
                    } else {
                        verifiedResult = .boundaryViolation
                    }
                case .refused, .transient, .boundaryViolation, .cancelled:
                    verifiedResult = rawResult
                }

                attempt.handleAttemptOutcome(
                    index: index,
                    connection: connection,
                    outcome: verifiedResult,
                    refusalThreshold: refusalThreshold,
                    connectDeadlineMs: connectDeadlineMs,
                    clock: clk
                )
            }
            attempt.setAttemptTask(index: index, task: task)
        }

        return await withCheckedContinuation { continuation in
            guard attempt.installConnectContinuation(continuation) else {
                return
            }

            #if DEBUG
            debugTracker?.debugBeginWork()
            #endif
            let deadlineTask = Task<Void, Never> {
                #if DEBUG
                defer { debugTracker?.debugEndWork() }
                #endif
                do {
                    #if DEBUG
                    if let debugTracker {
                        try await debugTracker.debugSleepReacquiringWork(untilMs: connectDeadlineMs)
                    } else {
                        try await clk.sleep(untilMs: connectDeadlineMs)
                    }
                    #else
                    try await clk.sleep(untilMs: connectDeadlineMs)
                    #endif
                } catch {
                    if Task.isCancelled {
                        return
                    }
                }
                guard !Task.isCancelled else { return }
                attempt.handleDeadlineExpired()
            }
            attempt.setDeadlineTask(deadlineTask)

            // Run attempt 0 immediately and stagger subsequent attempts inside one sequential task
            // so eviction-and-launch pairs can never overlap or exceed 3 sockets, rearming from
            // each launch without catch-up so consecutive spacing stays >= staggerMs.
            #if DEBUG
            debugTracker?.debugBeginWork()
            #endif
            let staggerTask = Task<Void, Never> {
                #if DEBUG
                defer { debugTracker?.debugEndWork() }
                #endif
                await launchAttempt(0)
                var lastLaunchMs = clk.nowMs()
                var nextIndex = 1
                while !Task.isCancelled && !attempt.isConnectResolvedOrClosed {
                    let targetStartMs = lastLaunchMs &+ staggerMs
                    guard targetStartMs < connectDeadlineMs,
                          (connectDeadlineMs - targetStartMs) > noConnectTailMs
                    else {
                        return
                    }
                    do {
                        #if DEBUG
                        if let debugTracker {
                            try await debugTracker.debugSleepReacquiringWork(untilMs: targetStartMs)
                        } else {
                            try await clk.sleep(untilMs: targetStartMs)
                        }
                        #else
                        try await clk.sleep(untilMs: targetStartMs)
                        #endif
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, !attempt.isConnectResolvedOrClosed else { return }
                    guard let remNow = clk.remainingMs(until: connectDeadlineMs),
                          remNow > noConnectTailMs
                    else {
                        return
                    }
                    await launchAttempt(nextIndex)
                    lastLaunchMs = clk.nowMs()
                    nextIndex += 1
                }
            }
            attempt.setStaggerTask(staggerTask)
        }
    }
}
