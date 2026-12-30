// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os

/// MainActor-owned, bounded, exactly-once termination coordinator for the Mac app.
///
/// Guarantees:
/// - `beginShutdown` returns `false` (`.terminateLater`) immediately on the MainActor without
///   synchronously waiting on `runner.shutdown()`, output teardown, listener stop, or executor stop.
/// - A separately scheduled MainActor deadline timer covers the ENTIRE teardown (default 1.5 s,
///   ensuring termination completes within 2 s even if any cleanup stage blocks permanently).
/// - The deadline claims the exactly-once completion immediately without joining or awaiting
///   blocked cleanup threads or tasks.
/// - Referenced resources remain retained until cleanup finishes or the process exits.
/// Authoritative shutdown tokens captured from `ReceiverEffectRunner.shutdown()`.
public struct ReceiverShutdownTokens: Equatable, Sendable {
    public let listenerToken: UInt64
    public let outputStopToken: UInt64

    public init(listenerToken: UInt64, outputStopToken: UInt64) {
        self.listenerToken = listenerToken
        self.outputStopToken = outputStopToken
    }
}

@MainActor
public final class MacTerminationCoordinator {
    public struct CleanupHooks: Sendable {
        public let shutdownRunner: @Sendable () -> ReceiverShutdownTokens?
        public let stopOutput: @Sendable (UInt64?) -> Void
        public let detachOutputPull: @Sendable () -> Void
        public let stopListener: @Sendable (UInt64?) async -> Void
        public let stopExecutor: @Sendable () async -> Void

        public init(
            shutdownRunner: @escaping @Sendable () -> ReceiverShutdownTokens?,
            stopOutput: @escaping @Sendable (UInt64?) -> Void,
            detachOutputPull: @escaping @Sendable () -> Void,
            stopListener: @escaping @Sendable (UInt64?) async -> Void,
            stopExecutor: @escaping @Sendable () async -> Void
        ) {
            self.shutdownRunner = shutdownRunner
            self.stopOutput = stopOutput
            self.detachOutputPull = detachOutputPull
            self.stopListener = stopListener
            self.stopExecutor = stopExecutor
        }
    }

    public static let defaultDeadlineMs: UInt64 = 1_400

    public private(set) var didBegin: Bool = false
    public private(set) var didFinish: Bool = false
    public private(set) var didTimeOut: Bool = false

    private final class RetainedResourcesBox: @unchecked Sendable {
        let items: [AnyObject]
        init(_ items: [AnyObject]) { self.items = items }
    }

    private let deadlineMs: UInt64
    private let hooks: CleanupHooks
    private let retainedResources: RetainedResourcesBox
    private let finishedFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
    private var completionHandlers: [@MainActor () -> Void] = []
    private var deadlineTimer: Timer?
    private var asyncCleanupTask: Task<Void, Never>?

    public init(
        deadlineMs: UInt64 = MacTerminationCoordinator.defaultDeadlineMs,
        retainedResources: [AnyObject] = [],
        hooks: CleanupHooks
    ) {
        self.deadlineMs = max(10, deadlineMs)
        self.retainedResources = RetainedResourcesBox(retainedResources)
        self.hooks = hooks
    }

    /// Starts idempotent bounded shutdown.
    /// Returns `true` only if shutdown has ALREADY completed (caller may return `.terminateNow`),
    /// otherwise returns `false` promptly (caller returns `.terminateLater` and replies when `onFinished` fires).
    public func beginShutdown(
        onMainBeforeBackground: () -> Void,
        onFinished: @escaping @MainActor () -> Void
    ) -> Bool {
        if didFinish {
            return true
        }
        completionHandlers.append(onFinished)
        guard !didBegin else {
            return false
        }
        didBegin = true

        // Quick, strictly non-blocking MainActor cleanup only.
        onMainBeforeBackground()

        // Schedule an independent RunLoop.main (.common) deadline covering the ENTIRE teardown (never joins cleanup).
        let timer = Timer(timeInterval: Double(deadlineMs) / 1_000.0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.completeOnce(timedOut: true)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        deadlineTimer = timer

        // Run potentially blocking synchronous teardown on a dedicated OS thread completely isolated
        // from MainActor, GCD global pools, and the Swift cooperative pool.
        let hooks = self.hooks
        let retained = self.retainedResources
        let finishedFlag = self.finishedFlag
        Self.detachCleanupThread { [weak self] in
            _ = retained // Keep resources alive until cleanup finishes or process exits.
            let tokens = hooks.shutdownRunner()
            guard !finishedFlag.withLock({ $0 }) else { return }
            hooks.stopOutput(tokens?.outputStopToken)
            guard !finishedFlag.withLock({ $0 }) else { return }
            hooks.detachOutputPull()
            guard !finishedFlag.withLock({ $0 }) else { return }

            let asyncTask = Task.detached(priority: .userInitiated) { [weak self] in
                _ = retained
                await hooks.stopListener(tokens?.listenerToken)
                guard !finishedFlag.withLock({ $0 }) else { return }
                await hooks.stopExecutor()
                guard !finishedFlag.withLock({ $0 }) else { return }
                await MainActor.run { [weak self] in
                    self?.completeOnce(timedOut: false)
                }
            }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else {
                        asyncTask.cancel()
                        return
                    }
                    if self.didFinish {
                        asyncTask.cancel()
                    } else {
                        self.asyncCleanupTask = asyncTask
                    }
                }
            }
        }

        return false
    }

    private nonisolated static func detachCleanupThread(_ body: @escaping @Sendable () -> Void) {
        let thread = Thread {
            body()
        }
        thread.name = "do.claude.skymic.mac.termination.cleanup"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private func completeOnce(timedOut: Bool) {
        guard !didFinish else { return }
        didFinish = true
        finishedFlag.withLock { $0 = true }
        didTimeOut = timedOut
        deadlineTimer?.invalidate()
        deadlineTimer = nil
        if timedOut {
            // Request cooperative cancellation without joining or awaiting the blocked cleanup task.
            asyncCleanupTask?.cancel()
        }
        asyncCleanupTask = nil
        let handlers = completionHandlers
        completionHandlers.removeAll()
        for handler in handlers {
            handler()
        }
    }
}
