// SPDX-License-Identifier: MIT
import AVKit
import Foundation
import MicLinkCore
import MicLinkRTC
import MicLinkSignaling
import os
import UIKit
import XCTest
@testable import MicLink

// MARK: - Deterministic Fakes

private struct FakeActivityRequestError: Error, Equatable {}

/// Deterministic ActivityKit fake that models BOTH requested updates AND actually displayed state:
/// - Tracks `displayedStateByID` separately from what was requested.
/// - When `throttleAfterUpdatesPerActivity` is reached on an activity, really suspends delivery
///   inside `updateActivity(...)` until the virtual clock advances by `throttleClampSeconds`
///   (`deliverHeldUpdates(upTo:)`), exercising `LiveActivityManager`'s pending-update coalescing
///   and letting tests assert what is DISPLAYED rather than what was requested.
/// - Tracks concurrent in-flight `updateActivity` calls per activity ID so tests can
///   prove serialization is never broken across activity replacements.
@MainActor
private final class FakeLiveActivityDriver: LiveActivityDriving {
    struct RecordedUpdate: Equatable {
        let id: String
        let state: MicLinkActivityAttributes.ContentState
        let staleDate: Date?
        let requestedAt: Date
        let deliveredAt: Date
        let wasThrottled: Bool
    }

    struct RecordedEnd: Equatable {
        let id: String
        let finalState: MicLinkActivityAttributes.ContentState?
        let dismissalPolicy: LiveActivityDismissalPolicy
    }

    private struct HeldUpdate {
        let id: String
        let releaseAt: Date
        let continuation: CheckedContinuation<Bool, Never>
    }

    var areActivitiesEnabled: Bool = true
    var activeHandles: [LiveActivityHandle] = []
    var maxObservedConcurrentActive: Int = 0
    var requestHistory: [(id: String, attributes: MicLinkActivityAttributes, state: MicLinkActivityAttributes.ContentState, staleDate: Date?)] = []
    var updateHistory: [RecordedUpdate] = []
    var endHistory: [RecordedEnd] = []
    var stateObservers: [String: @MainActor (LiveActivitySystemState) -> Void] = [:]

    /// Currently DISPLAYED content state per activity ID (updated ONLY when delivery completes).
    private(set) var displayedStateByID: [String: MicLinkActivityAttributes.ContentState] = [:]
    private(set) var displayedStaleDateByID: [String: Date?] = [:]
    /// Per-activity concurrency monitor (must never exceed 1 for serialized updates).
    private(set) var inFlightUpdatesByID: [String: Int] = [:]
    private(set) var maxConcurrentUpdatesByID: [String: Int] = [:]

    var nowDate: () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
    var failNextRequestCount: Int = 0

    /// Per-activity threshold mirroring `liveactivitiesd`'s measured 240-update chatty throttle.
    /// Once exceeded (`count > threshold`, or `count >= threshold` when `throttleAtExactThreshold` is true),
    /// delivery is REALLY held back until the virtual clock advances by `throttleClampSeconds`.
    var throttleAfterUpdatesPerActivity: Int? = nil
    var throttleClampSeconds: TimeInterval = 15.0
    private(set) var perActivityUpdateCounts: [String: Int] = [:]
    private(set) var throttledUpdateCount: Int = 0
    private var heldUpdates: [HeldUpdate] = []

    /// Optional suspension hooks for deterministic interleaving tests.
    var onUpdateActivitySuspend: (@MainActor (_ id: String, _ state: MicLinkActivityAttributes.ContentState) async -> Void)?
    var onEndActivitySuspend: (@MainActor (_ id: String) async -> Void)?

    private var nextIDNumber: Int = 1

    var heldUpdateCount: Int {
        heldUpdates.count
    }

    func displayedState(for id: String) -> MicLinkActivityAttributes.ContentState? {
        displayedStateByID[id]
    }

    func displayedStaleDate(for id: String) -> Date? {
        displayedStaleDateByID[id] ?? nil
    }

    func seedLeftoverActivity(id: String, sessionID: UUID = UUID(), state: LiveActivitySystemState = .active) {
        activeHandles.append(LiveActivityHandle(id: id, sessionID: sessionID, systemState: state))
        maxObservedConcurrentActive = max(maxObservedConcurrentActive, activeHandles.count)
    }

    func existingActivities() -> [LiveActivityHandle] {
        activeHandles
    }

    func requestActivity(
        attributes: MicLinkActivityAttributes,
        state: MicLinkActivityAttributes.ContentState,
        staleDate: Date?
    ) throws -> LiveActivityHandle {
        if failNextRequestCount > 0 {
            failNextRequestCount -= 1
            throw FakeActivityRequestError()
        }
        let id = "act-\(nextIDNumber)"
        nextIDNumber += 1
        let handle = LiveActivityHandle(id: id, sessionID: attributes.sessionID, systemState: .active)
        activeHandles.append(handle)
        maxObservedConcurrentActive = max(maxObservedConcurrentActive, activeHandles.count)
        displayedStateByID[id] = state
        displayedStaleDateByID[id] = staleDate
        requestHistory.append((id: id, attributes: attributes, state: state, staleDate: staleDate))
        return handle
    }

    func updateActivity(
        id: String,
        state: MicLinkActivityAttributes.ContentState,
        staleDate: Date?
    ) async {
        let count = (perActivityUpdateCounts[id] ?? 0) + 1
        perActivityUpdateCounts[id] = count
        let requestedAt = nowDate()

        let currentInFlight = (inFlightUpdatesByID[id] ?? 0) + 1
        inFlightUpdatesByID[id] = currentInFlight
        maxConcurrentUpdatesByID[id] = max(maxConcurrentUpdatesByID[id] ?? 0, currentInFlight)
        defer {
            inFlightUpdatesByID[id] = max(0, (inFlightUpdatesByID[id] ?? 1) - 1)
        }

        if let hook = onUpdateActivitySuspend {
            await hook(id, state)
        }

        var wasThrottled = false
        var shouldCommitDisplay = true
        if let threshold = throttleAfterUpdatesPerActivity, count >= threshold {
            wasThrottled = true
            throttledUpdateCount += 1
            let releaseAt = requestedAt.addingTimeInterval(throttleClampSeconds)
            shouldCommitDisplay = await withCheckedContinuation { cont in
                heldUpdates.append(HeldUpdate(id: id, releaseAt: releaseAt, continuation: cont))
            }
        }

        let deliveredAt = nowDate()
        if shouldCommitDisplay && activeHandles.contains(where: { $0.id == id }) {
            displayedStateByID[id] = state
            displayedStaleDateByID[id] = staleDate
        }
        updateHistory.append(RecordedUpdate(
            id: id,
            state: state,
            staleDate: staleDate,
            requestedAt: requestedAt,
            deliveredAt: deliveredAt,
            wasThrottled: wasThrottled
        ))
    }

    /// Releases all held-back throttled updates whose `releaseAt <= currentNow`.
    func deliverHeldUpdates(upTo currentNow: Date) {
        var remaining: [HeldUpdate] = []
        var toResume: [CheckedContinuation<Bool, Never>] = []
        for entry in heldUpdates {
            if entry.releaseAt <= currentNow {
                toResume.append(entry.continuation)
            } else {
                remaining.append(entry)
            }
        }
        heldUpdates = remaining
        for cont in toResume {
            cont.resume(returning: true)
        }
    }

    func endActivity(
        id: String,
        finalState: MicLinkActivityAttributes.ContentState?,
        dismissalPolicy: LiveActivityDismissalPolicy
    ) async {
        if let hook = onEndActivitySuspend {
            await hook(id)
        }
        activeHandles.removeAll { $0.id == id }
        stateObservers.removeValue(forKey: id)
        if let finalState {
            displayedStateByID[id] = finalState
        }
        displayedStaleDateByID[id] = nil

        // Release any throttled in-flight updates for the ended activity without committing stale state.
        var remaining: [HeldUpdate] = []
        var cancelled: [CheckedContinuation<Bool, Never>] = []
        for entry in heldUpdates {
            if entry.id == id {
                cancelled.append(entry.continuation)
            } else {
                remaining.append(entry)
            }
        }
        heldUpdates = remaining
        for cont in cancelled {
            cont.resume(returning: false)
        }

        endHistory.append(RecordedEnd(id: id, finalState: finalState, dismissalPolicy: dismissalPolicy))
    }

    func observeActivityState(
        id: String,
        onStateChange: @escaping @MainActor (LiveActivitySystemState) -> Void
    ) -> (@MainActor () -> Void)? {
        stateObservers[id] = onStateChange
        return { [weak self] in
            self?.stateObservers.removeValue(forKey: id)
        }
    }

    func simulateSystemState(id: String, state: LiveActivitySystemState) {
        if state == .ended || state == .dismissed {
            activeHandles.removeAll { $0.id == id }
        }
        stateObservers[id]?(state)
    }
}

private final class FakeBackgroundExecutionAsserter: BackgroundExecutionAsserting, @unchecked Sendable {
    private struct State {
        var nextID: Int = 1
        var activeIDs: Set<Int> = []
        var expirationHandlers: [Int: @Sendable () -> Void] = [:]
        var beginCount: Int = 0
        var endCount: Int = 0
        var taskNames: [String] = []
        var eventLog: [String] = []
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    var activeCount: Int { lock.withLock { $0.activeIDs.count } }
    var beginCount: Int { lock.withLock { $0.beginCount } }
    var endCount: Int { lock.withLock { $0.endCount } }
    var taskNames: [String] { lock.withLock { $0.taskNames } }
    var eventLog: [String] { lock.withLock { $0.eventLog } }

    func recordExternalEvent(_ event: String) {
        lock.withLock { $0.eventLog.append(event) }
    }

    func beginTask(
        named name: String,
        onExpiration: @escaping @Sendable () -> Void
    ) -> (@Sendable () -> Void) {
        let id = lock.withLock { state -> Int in
            let assigned = state.nextID
            state.nextID += 1
            state.beginCount += 1
            state.taskNames.append(name)
            state.activeIDs.insert(assigned)
            state.eventLog.append("beginTask")
            state.expirationHandlers[assigned] = onExpiration
            return assigned
        }
        return { [weak self] in
            self?.endTask(id: id)
        }
    }

    private func endTask(id: Int) {
        lock.withLock { state in
            guard state.activeIDs.remove(id) != nil else { return }
            state.expirationHandlers.removeValue(forKey: id)
            state.endCount += 1
            state.eventLog.append("endTask")
        }
    }

    func expireAll() {
        let handlers = lock.withLock { state -> [(Int, @Sendable () -> Void)] in
            let pairs = Array(state.expirationHandlers)
            state.expirationHandlers.removeAll()
            return pairs
        }
        for (id, handler) in handlers {
            handler()
            endTask(id: id)
        }
    }
}

/// Low-level fake over `UIApplication.beginBackgroundTask` / `endBackgroundTask` to test
/// `UIKitBackgroundExecutionAsserter`'s explicit `.starting -> .active -> .finished` state machine
/// including synchronous expiration during startup.
private final class FakeSystemBackgroundTaskAPI: SystemBackgroundTaskAPI, @unchecked Sendable {
    private struct State {
        var nextRawID: Int = 100
        var returnInvalidNext: Bool = false
        var expireSynchronouslyDuringBegin: Bool = false
        var endedIDs: [UIBackgroundTaskIdentifier] = []
        var savedHandlers: [UIBackgroundTaskIdentifier: @Sendable () -> Void] = [:]
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    var returnInvalidNext: Bool {
        get { lock.withLock { $0.returnInvalidNext } }
        set { lock.withLock { $0.returnInvalidNext = newValue } }
    }

    var expireSynchronouslyDuringBegin: Bool {
        get { lock.withLock { $0.expireSynchronouslyDuringBegin } }
        set { lock.withLock { $0.expireSynchronouslyDuringBegin = newValue } }
    }

    var endedIDs: [UIBackgroundTaskIdentifier] {
        lock.withLock { $0.endedIDs }
    }

    func beginBackgroundTask(
        withName taskName: String?,
        expirationHandler handler: (@Sendable () -> Void)?
    ) -> UIBackgroundTaskIdentifier {
        let (assignedID, shouldExpireSync): (UIBackgroundTaskIdentifier, Bool) = lock.withLock { state in
            let syncExpire = state.expireSynchronouslyDuringBegin
            if state.returnInvalidNext {
                state.returnInvalidNext = false
                return (.invalid, syncExpire)
            }
            let raw = state.nextRawID
            state.nextRawID += 1
            let id = UIBackgroundTaskIdentifier(rawValue: raw)
            if let handler, !syncExpire {
                state.savedHandlers[id] = handler
            }
            return (id, syncExpire)
        }
        if shouldExpireSync {
            // Invoke expiration handler SYNCHRONOUSLY BEFORE returning `assignedID`!
            handler?()
        }
        return assignedID
    }

    func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {
        lock.withLock { state in
            state.endedIDs.append(identifier)
            state.savedHandlers.removeValue(forKey: identifier)
        }
    }

    func triggerAsyncExpiration(for identifier: UIBackgroundTaskIdentifier) {
        let handler = lock.withLock { $0.savedHandlers.removeValue(forKey: identifier) }
        handler?()
    }
}

@MainActor
private final class FakeFloatingWindowController: FloatingWindowControlling {
    var isFloatingWindowSupported: Bool = true
    var isFloatingWindowOpen: Bool = false
    var nextRequestSucceeds: Bool = true
    private(set) var requestOpenCallCount: Int = 0

    func requestOpenFloatingWindow() -> Bool {
        requestOpenCallCount += 1
        if nextRequestSucceeds {
            isFloatingWindowOpen = true
            return true
        }
        return false
    }
}

// MARK: - LiveActivityManager Unit Tests

@MainActor
final class LiveActivityManagerTests: XCTestCase {

    // MARK: - Core Lifecycle & Bounded Freshness

    func testStartStopAndNeverMoreThanOneActivityWithBoundedFreshnessDeadline() async throws {
        let driver = FakeLiveActivityDriver()
        var currentNow = Date(timeIntervalSince1970: 1_700_000_000)
        driver.nowDate = { currentNow }
        var muteRequests: [(UInt64, Bool, UInt64?)] = []
        var floatingRequests: [UInt64] = []

        let manager = LiveActivityManager(
            driver: driver,
            nowDate: { currentNow },
            onRequestSetMuted: { muteRequests.append(($0, $1, $2)) },
            onRequestOpenFloatingWindow: { floatingRequests.append($0) }
        )
        manager.handleForegroundChanged(true)

        // Waiting for permission (captureStarted == false) must NOT start an activity.
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: false,
            model: SenderStateCatalog.waitingForPermission,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()
        XCTAssertNil(manager.currentActivityID)
        XCTAssertEqual(driver.requestHistory.count, 0)

        // Capture starts -> exactly one Live Activity starts with bounded 15-min freshness deadline.
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()
        let actID = try XCTUnwrap(manager.currentActivityID)
        XCTAssertEqual(driver.requestHistory.count, 1)
        XCTAssertEqual(driver.activeHandles.count, 1)
        XCTAssertEqual(driver.maxObservedConcurrentActive, 1)
        XCTAssertNotNil(manager.currentSessionID)
        XCTAssertEqual(driver.displayedState(for: actID)?.micState, .live)
        XCTAssertEqual(
            driver.displayedStaleDate(for: actID),
            currentNow.addingTimeInterval(LiveActivityManager.defaultFreshnessLeaseSeconds),
            "Active content must carry a bounded 15-min freshness deadline"
        )

        // Repeated identical snapshots never start a second activity and skip redundant updates.
        let updatesBefore = driver.updateHistory.count
        for _ in 0..<5 {
            manager.applyConfirmedSnapshot(
                epoch: 1,
                captureStarted: true,
                model: SenderStateCatalog.connectedSending,
                confirmedCaptureMuted: false
            )
        }
        await manager.flushPendingOperations()
        XCTAssertEqual(driver.requestHistory.count, 1)
        XCTAssertEqual(driver.updateHistory.count, updatesBefore)
        XCTAssertGreaterThanOrEqual(manager.metrics.updateSkippedUnchangedCount, 5)

        // Capture stops -> ends immediately with neutral unavailable final content.
        currentNow = currentNow.addingTimeInterval(60)
        manager.applyConfirmedSnapshot(
            epoch: 2,
            captureStarted: false,
            model: SenderStateCatalog.stoppedReady,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()
        XCTAssertNil(manager.currentActivityID)
        XCTAssertNil(manager.currentSessionID)
        XCTAssertTrue(driver.activeHandles.isEmpty)
        XCTAssertEqual(driver.displayedState(for: actID)?.micState, .unavailable)
        XCTAssertEqual(driver.endHistory.last?.dismissalPolicy, .immediate)
        XCTAssertEqual(driver.endHistory.last?.finalState?.micState, .unavailable)
        XCTAssertEqual(driver.endHistory.last?.finalState?.isMuted, false)
        XCTAssertTrue(muteRequests.isEmpty)
        XCTAssertTrue(floatingRequests.isEmpty)
    }

    // MARK: - Rare Replacement, Epoch-Owned SessionID, Delayed Intents

    func testRareReplacementOnlyAfterRealBackgroundReturnAndThresholdAndPreservesSessionID() async throws {
        let driver = FakeLiveActivityDriver()
        var currentNow = Date(timeIntervalSince1970: 1_700_000_000)
        driver.nowDate = { currentNow }
        let manager = LiveActivityManager(
            driver: driver,
            nowDate: { currentNow },
            replacementAgeThresholdSeconds: 4 * 3600,
            replacementUpdateCountThreshold: 100,
            onRequestSetMuted: { _, _, _ in },
            onRequestOpenFloatingWindow: { _ in }
        )

        manager.handleForegroundChanged(true)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()

        let firstID = try XCTUnwrap(manager.currentActivityID)
        let epochSessionID = try XCTUnwrap(manager.currentSessionID)
        let originalSessionStartedAt = try XCTUnwrap(manager.sessionStartedAt)

        // 1. Temporary inactivity (willResignActive -> didBecomeActive, NO didEnterBackground)
        //    must NEVER replace even after 5 hours!
        currentNow = currentNow.addingTimeInterval(5 * 3600)
        manager.handleForegroundChanged(false)
        manager.handleForegroundChanged(true)
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.currentActivityID, firstID, "Temporary inactivity must never replace activity")
        XCTAssertEqual(driver.requestHistory.count, 1)

        // 2. Continuous foreground snapshots past 4 hours without real background exit must NOT replace.
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.currentActivityID, firstID, "Only real return from background replaces")
        XCTAssertEqual(driver.requestHistory.count, 1)

        // 3. Real return from background when age > 4 hours -> REPLACES, keeping SAME epoch sessionID!
        manager.handleDidEnterBackground()
        manager.handleForegroundChanged(true)
        await manager.flushPendingOperations()

        let secondID = try XCTUnwrap(manager.currentActivityID)
        XCTAssertNotEqual(secondID, firstID)
        XCTAssertEqual(manager.currentSessionID, epochSessionID, "Button sessionID belongs to epoch and stays identical across replacement")
        XCTAssertEqual(driver.requestHistory.last?.attributes.sessionID, epochSessionID)
        XCTAssertEqual(driver.maxObservedConcurrentActive, 1)
        XCTAssertEqual(manager.metrics.renewCount, 1)
        XCTAssertEqual(manager.sessionStartedAt, originalSessionStartedAt)

        // 4a. Real return from background with age == 4h (NOT > 4h) and 0 updates -> NO replacement!
        currentNow = manager.currentActivityStartedAt!.addingTimeInterval(4 * 3600) // exactly 4h, not older
        manager.handleDidEnterBackground()
        manager.handleForegroundChanged(true)
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.currentActivityID, secondID, "Exactly 4h must not replace")
        XCTAssertEqual(driver.requestHistory.count, 2)
        // Freshness renewal fired once on return because 4h elapsed since start -> activityUpdateCount == 1.
        XCTAssertEqual(manager.activityUpdateCount, 1)

        // 4b. Drive to exactly 100 updates (NOT > 100) within 10 min of last update -> NO replacement!
        for i in 0..<99 {
            let lvl: Float = (i % 2 == 0) ? -14.0 : -32.0
            currentNow = currentNow.addingTimeInterval(1)
            manager.sampleWaveformLevel(lvl)
            await manager.flushPendingOperations()
        }
        XCTAssertEqual(manager.activityUpdateCount, 100)
        // Keep age <= 4h and elapsed since last update < 12 min so only the update-count boundary is tested.
        currentNow = manager.currentActivityStartedAt!.addingTimeInterval(600)
        manager.handleDidEnterBackground()
        manager.handleForegroundChanged(true)
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.currentActivityID, secondID, "Exactly 100 updates must not replace")
        XCTAssertEqual(driver.requestHistory.count, 2)

        // 5. One more update -> 101 updates (> 100). Real return from background -> REPLACES with SAME sessionID!
        currentNow = currentNow.addingTimeInterval(1)
        manager.sampleWaveformLevel(-12.0)
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.activityUpdateCount, 101)

        manager.handleDidEnterBackground()
        manager.handleForegroundChanged(true)
        await manager.flushPendingOperations()

        let thirdID = try XCTUnwrap(manager.currentActivityID)
        XCTAssertNotEqual(thirdID, secondID, "Real background return with > 100 updates must replace")
        XCTAssertEqual(manager.currentSessionID, epochSessionID)
        XCTAssertEqual(driver.requestHistory.last?.attributes.sessionID, epochSessionID)
        XCTAssertEqual(manager.activityUpdateCount, 0)
        XCTAssertEqual(manager.activityWaveformUpdateCount, 0)
        XCTAssertEqual(manager.metrics.renewCount, 2)
    }

    func testDelayedMuteAndFloatingWindowIntentsSucceedDuringAndAfterActivityReplacement() async throws {
        let driver = FakeLiveActivityDriver()
        var currentNow = Date(timeIntervalSince1970: 1_700_000_000)
        driver.nowDate = { currentNow }
        var muteRequests: [(UInt64, Bool, UInt64?)] = []
        var floatingRequests: [UInt64] = []

        let manager = LiveActivityManager(
            driver: driver,
            nowDate: { currentNow },
            replacementAgeThresholdSeconds: 4 * 3600,
            onRequestSetMuted: { muteRequests.append(($0, $1, $2)) },
            onRequestOpenFloatingWindow: { floatingRequests.append($0) }
        )

        manager.handleForegroundChanged(true)
        manager.applyConfirmedSnapshot(
            epoch: 9,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()
        let originalActivityID = try XCTUnwrap(manager.currentActivityID)
        let originalButtonSessionID = try XCTUnwrap(manager.currentSessionID)

        // Suspend replacement teardown inside `endActivity` so we can deliver delayed intents MID-replacement!
        var resumeEnd: CheckedContinuation<Void, Never>?
        driver.onEndActivitySuspend = { _ in
            await withCheckedContinuation { cont in
                resumeEnd = cont
            }
        }

        currentNow = currentNow.addingTimeInterval(4 * 3600 + 5)
        manager.handleDidEnterBackground()
        manager.handleForegroundChanged(true)

        for _ in 0..<20 where resumeEnd == nil {
            await Task.yield()
        }
        XCTAssertNotNil(resumeEnd)
        XCTAssertNil(manager.currentActivityID, "Replacement is mid-teardown")

        // Delayed Mute AND Floating Window intents arriving MID-replacement MUST act!
        XCTAssertTrue(
            manager.handleSetMutedIntent(sessionID: originalButtonSessionID, desiredMuted: true),
            "Mute of current epoch must act during replacement teardown"
        )
        XCTAssertTrue(
            manager.handleOpenFloatingWindowIntent(sessionID: originalButtonSessionID),
            "Floating Window intent of current epoch must act during replacement teardown"
        )
        XCTAssertEqual(muteRequests.count, 1)
        XCTAssertEqual(muteRequests[0].0, 9)
        XCTAssertEqual(muteRequests[0].1, true)
        XCTAssertNil(muteRequests[0].2)
        XCTAssertEqual(floatingRequests, [9])

        // Finish replacement -> new activity created with DIFFERENT activityID, SAME sessionID.
        driver.onEndActivitySuspend = nil
        resumeEnd?.resume()
        resumeEnd = nil
        await manager.flushPendingOperations()

        let replacementActivityID = try XCTUnwrap(manager.currentActivityID)
        XCTAssertNotEqual(replacementActivityID, originalActivityID)
        XCTAssertEqual(manager.currentSessionID, originalButtonSessionID)

        // Delayed Mute AND Floating Window intents from the OLD activity button STILL act AFTER replacement!
        XCTAssertTrue(manager.handleSetMutedIntent(sessionID: originalButtonSessionID, desiredMuted: true))
        XCTAssertTrue(manager.handleOpenFloatingWindowIntent(sessionID: originalButtonSessionID))
        XCTAssertEqual(muteRequests.count, 2)
        XCTAssertEqual(floatingRequests, [9, 9])

        // Stop -> epoch sessionID is IMMEDIATELY invalidated.
        manager.applyConfirmedSnapshot(
            epoch: 10,
            captureStarted: false,
            model: SenderStateCatalog.stoppedReady,
            confirmedCaptureMuted: true
        )
        await manager.flushPendingOperations()
        XCTAssertFalse(manager.handleSetMutedIntent(sessionID: originalButtonSessionID, desiredMuted: true))
        XCTAssertFalse(manager.handleOpenFloatingWindowIntent(sessionID: originalButtonSessionID))

        // New capture epoch (epoch 11) gets a brand-new sessionID; old epoch 9 sessionID stays rejected!
        manager.applyConfirmedSnapshot(
            epoch: 11,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()
        XCTAssertNotEqual(manager.currentSessionID, originalButtonSessionID)
        XCTAssertFalse(manager.handleSetMutedIntent(sessionID: originalButtonSessionID, desiredMuted: true))
        XCTAssertFalse(manager.handleOpenFloatingWindowIntent(sessionID: originalButtonSessionID))
    }

    func testEightHourSystemExpirationInBackgroundStillAllowsCurrentEpochMuteAndRecoversOnReturn() async throws {
        let driver = FakeLiveActivityDriver()
        var currentNow = Date(timeIntervalSince1970: 1_700_000_000)
        driver.nowDate = { currentNow }
        var muteRequests: [(UInt64, Bool, UInt64?)] = []
        let manager = LiveActivityManager(
            driver: driver,
            nowDate: { currentNow },
            onRequestSetMuted: { muteRequests.append(($0, $1, $2)) },
            onRequestOpenFloatingWindow: { _ in }
        )

        manager.handleForegroundChanged(true)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()
        let originalID = try XCTUnwrap(manager.currentActivityID)
        let epochSession = try XCTUnwrap(manager.currentSessionID)

        // Go to background and simulate ActivityKit ending the activity after 8 hours.
        manager.handleDidEnterBackground()
        currentNow = currentNow.addingTimeInterval(8 * 3600 + 1)
        driver.simulateSystemState(id: originalID, state: .ended)
        await manager.flushPendingOperations()

        // While still in background, no invalid requestActivity is attempted,
        // AND a Mute of the still-running current epoch still acts!
        XCTAssertNil(manager.currentActivityID)
        XCTAssertEqual(driver.requestHistory.count, 1)
        XCTAssertTrue(
            manager.handleSetMutedIntent(sessionID: epochSession, desiredMuted: true),
            "A mute of the current epoch must always act"
        )
        XCTAssertEqual(muteRequests.count, 1)

        // When user genuinely returns from background, a fresh Live Activity starts with the SAME sessionID.
        manager.handleForegroundChanged(true)
        await manager.flushPendingOperations()
        XCTAssertNotNil(manager.currentActivityID)
        XCTAssertNotEqual(manager.currentActivityID, originalID)
        XCTAssertEqual(manager.currentSessionID, epochSession)
        XCTAssertEqual(driver.requestHistory.count, 2)
        XCTAssertEqual(driver.activeHandles.count, 1)
    }

    // MARK: - System-Ended Activities Only Recreated After Real Background Return or New Epoch

    func testSystemEndedActivitySuppressesSameEpochRecreationUntilRealBackgroundReturnOrNewEpoch() async throws {
        let driver = FakeLiveActivityDriver()
        var currentNow = Date(timeIntervalSince1970: 1_700_000_000)
        driver.nowDate = { currentNow }
        var muteRequests: [(UInt64, Bool, UInt64?)] = []
        let manager = LiveActivityManager(
            driver: driver,
            nowDate: { currentNow },
            onRequestSetMuted: { muteRequests.append(($0, $1, $2)) },
            onRequestOpenFloatingWindow: { _ in }
        )

        manager.handleForegroundChanged(true)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()
        let id1 = try XCTUnwrap(manager.currentActivityID)
        let session1 = try XCTUnwrap(manager.currentSessionID)
        XCTAssertEqual(driver.requestHistory.count, 1)

        // 1. System `.ended` while FOREGROUNDED (e.g. 8-hour ceiling) must NOT immediately recreate!
        currentNow = currentNow.addingTimeInterval(8 * 3600 + 1)
        driver.simulateSystemState(id: id1, state: .ended)
        await manager.flushPendingOperations()
        XCTAssertNil(manager.currentActivityID, "Foreground system .ended must not recreate immediately")
        XCTAssertEqual(manager.systemEndedEpoch, 1)
        XCTAssertEqual(driver.requestHistory.count, 1)

        // Current-epoch Mute must STILL act while system-ended!
        XCTAssertTrue(manager.handleSetMutedIntent(sessionID: session1, desiredMuted: true))
        XCTAssertEqual(muteRequests.count, 1)

        // 2. Subsequent same-epoch telemetry snapshots while foregrounded must NOT recreate it!
        for _ in 0..<5 {
            currentNow = currentNow.addingTimeInterval(1)
            manager.applyConfirmedSnapshot(
                epoch: 1,
                captureStarted: true,
                model: SenderStateCatalog.connectedSending,
                confirmedCaptureMuted: false
            )
        }
        await manager.flushPendingOperations()
        XCTAssertNil(manager.currentActivityID, "Telemetry snapshots must not recreate system-ended activity")
        XCTAssertEqual(manager.systemEndedEpoch, 1)
        XCTAssertEqual(driver.requestHistory.count, 1)

        // 3. Temporary inactivity (`willResignActive` -> `didBecomeActive`, NO `didEnterBackground`)
        //    must NOT clear suppression or recreate the activity!
        for _ in 0..<3 {
            manager.handleForegroundChanged(false)
            manager.handleForegroundChanged(true)
            await manager.flushPendingOperations()
            XCTAssertNil(manager.currentActivityID, "Temporary inactivity must not recreate system-ended activity")
            XCTAssertEqual(manager.systemEndedEpoch, 1)
            XCTAssertEqual(driver.requestHistory.count, 1)
        }

        // 4. Genuine return from background (`didEnterBackground` -> `didBecomeActive`) clears
        //    suppression and recreates the activity while preserving the epoch sessionID!
        manager.handleDidEnterBackground()
        manager.handleForegroundChanged(true)
        await manager.flushPendingOperations()
        let id2 = try XCTUnwrap(manager.currentActivityID)
        XCTAssertNotEqual(id2, id1)
        XCTAssertNil(manager.systemEndedEpoch)
        XCTAssertEqual(manager.currentSessionID, session1)
        XCTAssertEqual(driver.requestHistory.count, 2)
        XCTAssertEqual(manager.metrics.renewCount, 1)

        // 5. System `.ended` while foregrounded again -> Stop + Start (new capture epoch) clears
        //    suppression and creates a new activity with a new sessionID without needing background!
        driver.simulateSystemState(id: id2, state: .ended)
        await manager.flushPendingOperations()
        XCTAssertNil(manager.currentActivityID)
        XCTAssertEqual(manager.systemEndedEpoch, 1)

        manager.applyConfirmedSnapshot(
            epoch: 2,
            captureStarted: false,
            model: SenderStateCatalog.stoppedReady,
            confirmedCaptureMuted: false
        )
        manager.applyConfirmedSnapshot(
            epoch: 3,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()
        let id3 = try XCTUnwrap(manager.currentActivityID)
        let session3 = try XCTUnwrap(manager.currentSessionID)
        XCTAssertNotEqual(id3, id2)
        XCTAssertNotEqual(session3, session1)
        XCTAssertNil(manager.systemEndedEpoch)
        XCTAssertEqual(driver.requestHistory.count, 3)

        // 6. System `.ended` on epoch 3 followed by coalesced direct jump to epoch 5 (no Stop snapshot)
        //    also clears suppression for the new capture epoch and starts a fresh activity!
        driver.simulateSystemState(id: id3, state: .ended)
        await manager.flushPendingOperations()
        XCTAssertNil(manager.currentActivityID)
        XCTAssertEqual(manager.systemEndedEpoch, 3)

        manager.applyConfirmedSnapshot(
            epoch: 5,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()
        let id4 = try XCTUnwrap(manager.currentActivityID)
        XCTAssertNotEqual(id4, id3)
        XCTAssertNotEqual(manager.currentSessionID, session3)
        XCTAssertNil(manager.systemEndedEpoch)
        XCTAssertEqual(driver.requestHistory.count, 4)
    }

    // MARK: - Neutral Final Content on Every Deliberate End

    func testEveryDeliberateEndSuppliesNeutralUnavailableFinalContent() async throws {
        let driver = FakeLiveActivityDriver()
        var currentNow = Date(timeIntervalSince1970: 1_700_000_000)
        driver.nowDate = { currentNow }
        driver.seedLeftoverActivity(id: "stale-1")
        driver.seedLeftoverActivity(id: "stale-2")

        let manager = LiveActivityManager(
            driver: driver,
            nowDate: { currentNow },
            onRequestSetMuted: { _, _, _ in },
            onRequestOpenFloatingWindow: { _ in }
        )
        // 1. Launch reconciliation ends leftovers with neutral final content.
        manager.reconcileOnLaunch()
        await manager.flushPendingOperations()
        XCTAssertEqual(driver.endHistory.count, 2)

        // 2. Start activity, then seed a stray and trigger stray cleanup.
        manager.handleForegroundChanged(true)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()
        driver.seedLeftoverActivity(id: "stray-3")
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()

        // 3. Real background return past 4h replaces previous activity with neutral final content.
        currentNow = currentNow.addingTimeInterval(4 * 3600 + 10)
        manager.handleDidEnterBackground()
        manager.handleForegroundChanged(true)
        await manager.flushPendingOperations()

        // 4. Stop ends current activity with neutral final content.
        manager.applyConfirmedSnapshot(
            epoch: 2,
            captureStarted: false,
            model: SenderStateCatalog.stoppedReady,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()

        // 5. Start again and shutdown ends with neutral final content.
        manager.applyConfirmedSnapshot(
            epoch: 3,
            captureStarted: true,
            model: SenderStateCatalog.connectedMuted,
            confirmedCaptureMuted: true,
            muteOrder: 1
        )
        await manager.flushPendingOperations()
        manager.shutdown()
        await manager.flushPendingOperations()

        XCTAssertGreaterThanOrEqual(driver.endHistory.count, 6)
        for ended in driver.endHistory {
            let finalState = try XCTUnwrap(ended.finalState, "Every deliberate endActivity must supply neutral final content")
            XCTAssertEqual(finalState.micState, .unavailable)
            XCTAssertFalse(finalState.isMuted)
            XCTAssertFalse(finalState.isCapturePaused)
            XCTAssertFalse(finalState.showFloatingWindowButton)
            XCTAssertTrue(finalState.isWaveformFlat)
            XCTAssertFalse(finalState.useElapsedTimer)
            XCTAssertEqual(ended.dismissalPolicy, .immediate)
        }
    }

    // MARK: - Queued Starts & Renewals Invalidated on Stop / Disappearance / Background

    func testStartFollowedImmediatelyByStopWithoutYieldingCreatesNoActivity() async {
        let driver = FakeLiveActivityDriver()
        let manager = LiveActivityManager(
            driver: driver,
            onRequestSetMuted: { _, _, _ in },
            onRequestOpenFloatingWindow: { _ in }
        )

        manager.handleForegroundChanged(true)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        XCTAssertNil(manager.currentActivityID)
        XCTAssertTrue(driver.existingActivities().isEmpty)

        // Stop arrives immediately WITHOUT yielding.
        manager.applyConfirmedSnapshot(
            epoch: 2,
            captureStarted: false,
            model: SenderStateCatalog.stoppedReady,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()

        XCTAssertEqual(driver.requestHistory.count, 0)
        XCTAssertNil(manager.currentActivityID)
        XCTAssertTrue(driver.activeHandles.isEmpty)
    }

    func testRenewalWhereOldActivityDisappearsBeforeEndReturnsAbortsOnStop() async {
        let driver = FakeLiveActivityDriver()
        var currentNow = Date(timeIntervalSince1970: 1_700_000_000)
        driver.nowDate = { currentNow }
        let manager = LiveActivityManager(
            driver: driver,
            nowDate: { currentNow },
            onRequestSetMuted: { _, _, _ in },
            onRequestOpenFloatingWindow: { _ in }
        )

        manager.handleForegroundChanged(true)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()
        XCTAssertEqual(driver.requestHistory.count, 1)

        var resumeEnd: CheckedContinuation<Void, Never>?
        var didSuspend = false
        driver.onEndActivitySuspend = { id in
            if !didSuspend {
                didSuspend = true
                driver.activeHandles.removeAll { $0.id == id }
                await withCheckedContinuation { cont in
                    resumeEnd = cont
                }
            }
        }

        currentNow = currentNow.addingTimeInterval(4 * 3600 + 10)
        manager.handleDidEnterBackground()
        manager.handleForegroundChanged(true)

        for _ in 0..<20 where resumeEnd == nil {
            await Task.yield()
        }
        XCTAssertNotNil(resumeEnd)
        XCTAssertTrue(driver.existingActivities().isEmpty)

        manager.applyConfirmedSnapshot(
            epoch: 2,
            captureStarted: false,
            model: SenderStateCatalog.stoppedReady,
            confirmedCaptureMuted: false
        )
        resumeEnd?.resume()
        resumeEnd = nil
        await manager.flushPendingOperations()

        XCTAssertEqual(driver.requestHistory.count, 1)
        XCTAssertNil(manager.currentActivityID)
        XCTAssertTrue(driver.activeHandles.isEmpty)
    }

    func testQueuedStartAbortsIfBackgroundedBeforeRequestExecutes() async {
        let driver = FakeLiveActivityDriver()
        let manager = LiveActivityManager(
            driver: driver,
            onRequestSetMuted: { _, _, _ in },
            onRequestOpenFloatingWindow: { _ in }
        )

        manager.handleForegroundChanged(true)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        manager.handleDidEnterBackground()
        await manager.flushPendingOperations()

        XCTAssertEqual(driver.requestHistory.count, 0)
        XCTAssertNil(manager.currentActivityID)
    }

    // MARK: - Live Activity rule: 120 Wave Cap, <= 160 Waves+Renewals, >= 200 Reserve Mode, Real Throttling Holdback

    func testWaveformHardCap120CountsEveryWaveFlatteningAndTimerSwitch() async throws {
        XCTAssertEqual(LiveActivityManager.defaultMaxWaveformUpdatesPerActivity, 120)
        XCTAssertEqual(LiveActivityManager.defaultReserveOnlyUpdateThreshold, 200)

        let driver = FakeLiveActivityDriver()
        var currentNow = Date(timeIntervalSince1970: 1_700_000_000)
        driver.nowDate = { currentNow }
        let manager = LiveActivityManager(
            driver: driver,
            nowDate: { currentNow },
            maxWaveformUpdatesPerActivity: 6,
            onRequestSetMuted: { _, _, _ in },
            onRequestOpenFloatingWindow: { _ in }
        )

        manager.handleForegroundChanged(true)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()
        let actID = try XCTUnwrap(manager.currentActivityID)
        let sessionStart = manager.sessionStartedAt

        // Update 1: speaking
        currentNow = currentNow.addingTimeInterval(1)
        manager.sampleWaveformLevel(-20.0)
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.activityWaveformUpdateCount, 1)
        XCTAssertEqual(manager.activityUpdateCount, 1)
        XCTAssertEqual(driver.displayedState(for: actID)?.useElapsedTimer, false)
        XCTAssertEqual(driver.displayedState(for: actID)?.isWaveformFlat, false)

        // Update 2: silence flattening counts toward the cap.
        currentNow = currentNow.addingTimeInterval(1)
        manager.sampleWaveformLevel(-120.0)
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.activityWaveformUpdateCount, 2)
        XCTAssertEqual(manager.activityUpdateCount, 2)
        XCTAssertEqual(driver.displayedState(for: actID)?.isWaveformFlat, true)

        // Already flat silence -> 0 updates.
        currentNow = currentNow.addingTimeInterval(1)
        manager.sampleWaveformLevel(-120.0)
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.activityWaveformUpdateCount, 2)
        XCTAssertEqual(manager.activityUpdateCount, 2)

        // Updates 3, 4, 5: active waves
        for lvl: Float in [-28.0, -14.0, -24.0] {
            currentNow = currentNow.addingTimeInterval(1)
            manager.sampleWaveformLevel(lvl)
            await manager.flushPendingOperations()
        }
        XCTAssertEqual(manager.activityWaveformUpdateCount, 5)
        XCTAssertFalse(manager.waveformBudgetExhausted)
        XCTAssertEqual(driver.displayedState(for: actID)?.useElapsedTimer, false)

        // Update 6 (final allowed update): replaces waves with session running-time timer.
        currentNow = currentNow.addingTimeInterval(1)
        manager.sampleWaveformLevel(-10.0)
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.activityWaveformUpdateCount, 6)
        XCTAssertEqual(manager.activityUpdateCount, 6)
        XCTAssertTrue(manager.waveformBudgetExhausted)
        XCTAssertEqual(driver.displayedState(for: actID)?.useElapsedTimer, true)
        XCTAssertEqual(driver.displayedState(for: actID)?.sessionStartedAt, sessionStart)
        XCTAssertEqual(driver.displayedState(for: actID)?.isWaveformFlat, true)

        // Advancing time never refills waveform budget.
        currentNow = currentNow.addingTimeInterval(3_600)
        for lvl: Float in [-12.0, -26.0, -120.0, -10.0] {
            currentNow = currentNow.addingTimeInterval(1)
            manager.sampleWaveformLevel(lvl)
            await manager.flushPendingOperations()
        }
        XCTAssertEqual(manager.activityWaveformUpdateCount, 6)
        XCTAssertEqual(manager.activityUpdateCount, 6)
    }

    func testWaveformAndUpdateCountsResetOnlyOnSuccessfulReplacementNotFailureOrStateChanges() async {
        let driver = FakeLiveActivityDriver()
        var currentNow = Date(timeIntervalSince1970: 1_700_000_000)
        driver.nowDate = { currentNow }
        let manager = LiveActivityManager(
            driver: driver,
            nowDate: { currentNow },
            replacementUpdateCountThreshold: 2,
            maxWaveformUpdatesPerActivity: 3,
            onRequestSetMuted: { _, _, _ in },
            onRequestOpenFloatingWindow: { _ in }
        )

        manager.handleForegroundChanged(true)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()

        for lvl: Float in [-22.0, -12.0, -26.0] {
            currentNow = currentNow.addingTimeInterval(1)
            manager.sampleWaveformLevel(lvl)
            await manager.flushPendingOperations()
        }
        XCTAssertTrue(manager.waveformBudgetExhausted)
        XCTAssertEqual(manager.activityWaveformUpdateCount, 3)
        XCTAssertEqual(manager.activityUpdateCount, 3)

        // Mute -> Unmute must NOT reset waveform cap or total update count.
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedMuted,
            confirmedCaptureMuted: true,
            muteOrder: 1
        )
        await manager.flushPendingOperations()
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false,
            muteOrder: 2
        )
        await manager.flushPendingOperations()
        XCTAssertTrue(manager.waveformBudgetExhausted)
        XCTAssertEqual(manager.activityWaveformUpdateCount, 3)
        XCTAssertEqual(manager.activityUpdateCount, 5)

        // Failed replacement must NOT reset counts.
        driver.failNextRequestCount = 1
        manager.handleDidEnterBackground()
        manager.handleForegroundChanged(true)
        await manager.flushPendingOperations()
        XCTAssertNil(manager.currentActivityID)
        XCTAssertTrue(manager.waveformBudgetExhausted)
        XCTAssertEqual(manager.activityWaveformUpdateCount, 3)
        XCTAssertEqual(manager.activityUpdateCount, 5)

        // Successful replacement resets both counts to 0.
        manager.handleDidEnterBackground()
        manager.handleForegroundChanged(true)
        await manager.flushPendingOperations()
        XCTAssertNotNil(manager.currentActivityID)
        XCTAssertFalse(manager.waveformBudgetExhausted)
        XCTAssertEqual(manager.activityWaveformUpdateCount, 0)
        XCTAssertEqual(manager.activityUpdateCount, 0)
    }

    /// / Verifies `waves + renewals <= 160` over 8 hours across silence,
    /// sustained speech, early concentrated mute burst (26 pairs), distributed mute bursts, and
    /// reconnects — checking displayed state on every transition with the 240-update throttling fake.
    func testEightHourBudgetScenariosStayAtMost160WavesPlusRenewalsAndDisplayMuteInstantly() async throws {
        enum Scenario: String, CaseIterable {
            case silenceOnly
            case sustainedSpeech
            case speechPlus26EarlyMutePairs
            case distributedMutesAndReconnects
        }

        let sampleLevels: [Float] = [-28, -16, -10, -34, -18, -120, -22, -14]

        for scenario in Scenario.allCases {
            let driver = FakeLiveActivityDriver()
            driver.throttleAfterUpdatesPerActivity = 240
            driver.throttleClampSeconds = 15.0

            let startDate = Date(timeIntervalSince1970: 1_700_000_000)
            var currentNow = startDate
            driver.nowDate = { currentNow }

            let manager = LiveActivityManager(
                driver: driver,
                nowDate: { currentNow },
                onRequestSetMuted: { _, _, _ in },
                onRequestOpenFloatingWindow: { _ in }
            )

            manager.handleForegroundChanged(true)
            manager.applyConfirmedSnapshot(
                epoch: 1,
                captureStarted: true,
                model: SenderStateCatalog.connectedSending,
                confirmedCaptureMuted: false
            )
            await manager.flushPendingOperations()
            let actID = try XCTUnwrap(manager.currentActivityID)
            manager.handleDidEnterBackground()

            var muteOrder: UInt64 = 0
            let totalSeconds = 8 * 3600

            if scenario == .speechPlus26EarlyMutePairs {
                // Exhaust all 120 waves in the first 2 minutes, then run 26 mute/unmute pairs (52 updates)
                // all within the first 12 minutes so renewals still fire for the rest of the 8 hours!
                for s in 1...130 {
                    currentNow = startDate.addingTimeInterval(TimeInterval(s))
                    manager.sampleWaveformLevel(sampleLevels[s % sampleLevels.count])
                    await manager.flushPendingOperations()
                }
                for pair in 0..<26 {
                    currentNow = startDate.addingTimeInterval(TimeInterval(135 + pair * 4))
                    muteOrder += 1
                    manager.applyConfirmedSnapshot(
                        epoch: 1,
                        captureStarted: true,
                        model: SenderStateCatalog.connectedMuted,
                        confirmedCaptureMuted: true,
                        muteOrder: muteOrder
                    )
                    await manager.flushPendingOperations()
                    XCTAssertEqual(driver.displayedState(for: actID)?.micState, .muted, "\(scenario): early mute #\(pair)")

                    currentNow = startDate.addingTimeInterval(TimeInterval(137 + pair * 4))
                    muteOrder += 1
                    manager.applyConfirmedSnapshot(
                        epoch: 1,
                        captureStarted: true,
                        model: SenderStateCatalog.connectedSending,
                        confirmedCaptureMuted: false,
                        muteOrder: muteOrder
                    )
                    await manager.flushPendingOperations()
                    XCTAssertEqual(driver.displayedState(for: actID)?.micState, .live, "\(scenario): early unmute #\(pair)")
                }
            }

            var elapsed = (scenario == .speechPlus26EarlyMutePairs) ? 300 : 0
            var nextHourlyEventAt = 1800
            while elapsed < totalSeconds - 60 {
                let step = (elapsed < 300) ? 1 : 60
                elapsed += step
                currentNow = startDate.addingTimeInterval(TimeInterval(elapsed))

                // Freshness deadline must NEVER expire while alive.
                let displayedStale = try XCTUnwrap(driver.displayedStaleDate(for: actID))
                XCTAssertGreaterThan(displayedStale, currentNow, "\(scenario): went stale at t=\(elapsed)s")
                XCTAssertLessThanOrEqual(
                    displayedStale.timeIntervalSince(currentNow),
                    LiveActivityManager.defaultFreshnessLeaseSeconds + 0.001
                )

                if scenario != .silenceOnly {
                    manager.sampleWaveformLevel(sampleLevels[(elapsed / step) % sampleLevels.count])
                }

                if scenario == .distributedMutesAndReconnects && elapsed >= nextHourlyEventAt {
                    nextHourlyEventAt += 3600
                    // Reconnect cycle: live -> recovering -> waiting -> live, then mute -> unmute
                    manager.applyConfirmedSnapshot(
                        epoch: 1,
                        captureStarted: true,
                        model: SenderStateCatalog.recoveryConnectionDropped,
                        confirmedCaptureMuted: false,
                        muteOrder: muteOrder
                    )
                    await manager.flushPendingOperations()
                    XCTAssertEqual(driver.displayedState(for: actID)?.micState, .waiting)

                    currentNow = currentNow.addingTimeInterval(5)
                    elapsed += 5
                    manager.applyConfirmedSnapshot(
                        epoch: 1,
                        captureStarted: true,
                        model: SenderStateCatalog.connectedSending,
                        confirmedCaptureMuted: false,
                        muteOrder: muteOrder
                    )
                    await manager.flushPendingOperations()
                    XCTAssertEqual(driver.displayedState(for: actID)?.micState, .live)

                    currentNow = currentNow.addingTimeInterval(5)
                    elapsed += 5
                    muteOrder += 1
                    manager.applyConfirmedSnapshot(
                        epoch: 1,
                        captureStarted: true,
                        model: SenderStateCatalog.connectedMuted,
                        confirmedCaptureMuted: true,
                        muteOrder: muteOrder
                    )
                    await manager.flushPendingOperations()
                    XCTAssertEqual(driver.displayedState(for: actID)?.micState, .muted)

                    currentNow = currentNow.addingTimeInterval(5)
                    elapsed += 5
                    muteOrder += 1
                    manager.applyConfirmedSnapshot(
                        epoch: 1,
                        captureStarted: true,
                        model: SenderStateCatalog.connectedSending,
                        confirmedCaptureMuted: false,
                        muteOrder: muteOrder
                    )
                    await manager.flushPendingOperations()
                    XCTAssertEqual(driver.displayedState(for: actID)?.micState, .live)
                }

                manager.tickFreshnessRenewalIfDue()
                await manager.flushPendingOperations()
            }

            // assertion: waves + renewals MUST stay <= 160 in 8 hours!
            let wavesPlusRenewals = manager.activityWaveformUpdateCount + manager.metrics.freshnessRenewalCount
            XCTAssertLessThanOrEqual(
                manager.activityWaveformUpdateCount,
                120,
                "\(scenario): waves must be <= 120"
            )
            XCTAssertLessThanOrEqual(
                wavesPlusRenewals,
                160,
                "\(scenario): waves (\(manager.activityWaveformUpdateCount)) + renewals (\(manager.metrics.freshnessRenewalCount)) = \(wavesPlusRenewals) must be <= 160"
            )

            // Final Mute at 7h 59m 30s must be DISPLAYED immediately with 0 throttled updates!
            currentNow = startDate.addingTimeInterval(TimeInterval(totalSeconds - 30))
            muteOrder += 1
            manager.applyConfirmedSnapshot(
                epoch: 1,
                captureStarted: true,
                model: SenderStateCatalog.connectedMuted,
                confirmedCaptureMuted: true,
                muteOrder: muteOrder
            )
            await manager.flushPendingOperations()

            XCTAssertEqual(driver.displayedState(for: actID)?.micState, .muted, "\(scenario): final Mute must be displayed immediately")
            XCTAssertEqual(driver.throttledUpdateCount, 0, "\(scenario): zero throttled updates across 8 hours")
            XCTAssertEqual(driver.heldUpdateCount, 0)
            XCTAssertLessThan(manager.activityUpdateCount, 240)
        }
    }

    func testFrom200UsedUpdatesOnlyMutedLiveStoppedAndRenewalsAreSentAndOtherTextWaits() async throws {
        let driver = FakeLiveActivityDriver()
        let startDate = Date(timeIntervalSince1970: 1_700_000_000)
        var currentNow = startDate
        driver.nowDate = { currentNow }
        var muteRequests: [(UInt64, Bool, UInt64?)] = []

        let manager = LiveActivityManager(
            driver: driver,
            nowDate: { currentNow },
            onRequestSetMuted: { muteRequests.append(($0, $1, $2)) },
            onRequestOpenFloatingWindow: { _ in }
        )

        manager.handleForegroundChanged(true)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()
        let actID = try XCTUnwrap(manager.currentActivityID)
        let epochSession = try XCTUnwrap(manager.currentSessionID)
        manager.handleDidEnterBackground()

        // Reach exactly 200 used updates (120 waves + 80 alternating live/connecting state updates).
        for i in 1...125 {
            currentNow = currentNow.addingTimeInterval(1)
            manager.sampleWaveformLevel(i % 2 == 0 ? -12.0 : -28.0)
            await manager.flushPendingOperations()
        }
        XCTAssertEqual(manager.activityWaveformUpdateCount, 120)
        XCTAssertEqual(manager.activityUpdateCount, 120)

        for i in 0..<80 {
            currentNow = currentNow.addingTimeInterval(1)
            let m = (i % 2 == 0) ? SenderStateCatalog.connecting : SenderStateCatalog.connectedSending
            manager.applyConfirmedSnapshot(epoch: 1, captureStarted: true, model: m, confirmedCaptureMuted: false)
            await manager.flushPendingOperations()
        }
        XCTAssertEqual(manager.activityUpdateCount, 200, "Must count every update accurately to 200")
        XCTAssertEqual(driver.displayedState(for: actID)?.micState, .live)

        // Move from .live -> .waiting ("Connecting"): live changed (true -> false) -> MUST BE SENT! (#201)
        currentNow = currentNow.addingTimeInterval(1)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connecting,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.activityUpdateCount, 201)
        XCTAssertEqual(driver.displayedState(for: actID)?.statusTitle, "Connecting")

        // Text-only changes while NOT muted and NOT live (Connecting -> Verifying -> Recovering -> Waiting):
        // MUST NOT BE SENT; displayed state stays "Connecting"!
        for model in [
            SenderStateCatalog.verifying,
            SenderStateCatalog.recoveryConnectionDropped,
            SenderStateCatalog.connectedAwaitingAudioReport,
        ] {
            currentNow = currentNow.addingTimeInterval(2)
            manager.applyConfirmedSnapshot(
                epoch: 1,
                captureStarted: true,
                model: model,
                confirmedCaptureMuted: false
            )
            await manager.flushPendingOperations()
        }
        XCTAssertEqual(manager.activityUpdateCount, 201, "Text-only changes past 200 must wait")
        XCTAssertEqual(manager.metrics.updateDeferredByReserveCount, 3)
        XCTAssertEqual(driver.displayedState(for: actID)?.statusTitle, "Connecting", "Displayed state must not have changed")

        // 12-minute freshness renewal fires -> carries the waiting text ("Waiting for Your Mac")! (#202)
        currentNow = currentNow.addingTimeInterval(LiveActivityManager.defaultFreshnessRenewalIntervalSeconds)
        manager.tickFreshnessRenewalIfDue()
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.activityUpdateCount, 202)
        XCTAssertEqual(driver.displayedState(for: actID)?.statusTitle, "Waiting for Your Mac")
        XCTAssertEqual(driver.displayedState(for: actID)?.connectionStatus, "No confirmation from the Mac yet")

        // Another text change (Waiting -> Recovering) waits, then Mute arrives -> Mute sends IMMEDIATELY
        // with the latest text! (#203)
        currentNow = currentNow.addingTimeInterval(5)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.recoveryConnectionDropped,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.activityUpdateCount, 202)
        XCTAssertEqual(driver.displayedState(for: actID)?.statusTitle, "Waiting for Your Mac")

        currentNow = currentNow.addingTimeInterval(1)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.recoveryConnectionDropped,
            confirmedCaptureMuted: true,
            muteOrder: 1
        )
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.activityUpdateCount, 203)
        XCTAssertEqual(driver.displayedState(for: actID)?.micState, .muted)
        XCTAssertEqual(driver.displayedState(for: actID)?.muteOrder, 1)
        XCTAssertEqual(driver.displayedState(for: actID)?.connectionStatus, "Recovering connection")

        // While muted past 200 with SAME muteOrder and SAME Unmute eligibility, cosmetic subtitle change waits!
        currentNow = currentNow.addingTimeInterval(2)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedMuted,
            confirmedCaptureMuted: true,
            muteOrder: 1
        )
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.activityUpdateCount, 203)
        XCTAssertEqual(driver.displayedState(for: actID)?.connectionStatus, "Recovering connection")

        // (case 1): Repeated explicit Mute advances muteOrder (1 -> 2) without changing
        // isMuted or Live status -> MUST send immediately above 200 so the displayed Unmute button
        // carries the fresh order and remains usable! (#204)
        currentNow = currentNow.addingTimeInterval(2)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedMuted,
            confirmedCaptureMuted: true,
            muteOrder: 2
        )
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.activityUpdateCount, 204, "Changed muteOrder must send immediately above 200 updates")
        let displayedAfterRepeatedMute = try XCTUnwrap(driver.displayedState(for: actID))
        XCTAssertEqual(displayedAfterRepeatedMute.muteOrder, 2)
        XCTAssertFalse(displayedAfterRepeatedMute.isUnmuteDisabled)
        // Displayed button order (2) succeeds; old order (1) is rejected.
        XCTAssertFalse(manager.handleSetMutedIntent(sessionID: epochSession, desiredMuted: false, expectedMuteOrder: 1))
        XCTAssertTrue(manager.handleSetMutedIntent(sessionID: epochSession, desiredMuted: false, expectedMuteOrder: displayedAfterRepeatedMute.muteOrder))
        XCTAssertEqual(muteRequests.last?.2, 2)

        // (case 2): Capture interruption while muted disables Unmute eligibility
        // (isUnmuteDisabled: false -> true) -> MUST send immediately above 200! (#205)
        currentNow = currentNow.addingTimeInterval(2)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.captureInterrupted,
            confirmedCaptureMuted: true,
            muteOrder: 2
        )
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.activityUpdateCount, 205, "Disabling Unmute eligibility must send immediately above 200 updates")
        XCTAssertEqual(driver.displayedState(for: actID)?.isUnmuteDisabled, true)

        // Cosmetic change between two paused states while still muted & paused (same muteOrder,
        // isUnmuteDisabled stays true) -> MUST remain deferred above 200!
        let deferredBeforePausedCosmetic = manager.metrics.updateDeferredByReserveCount
        let recoveringPausedModel = iPadSenderModel(
            pairedMac: SenderStateCatalog.pairedMac,
            wanted: true,
            everConnected: true,
            capture: .recovering,
            connectionPhase: .connected,
            activeLink: SenderStateCatalog.healthyLink
        )
        currentNow = currentNow.addingTimeInterval(2)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: recoveringPausedModel,
            confirmedCaptureMuted: true,
            muteOrder: 2
        )
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.activityUpdateCount, 205, "Cosmetic text change while Unmute remains disabled must still defer")
        XCTAssertEqual(manager.metrics.updateDeferredByReserveCount, deferredBeforePausedCosmetic + 1)

        // (case 2 continued): Capture recovers to .running while still muted
        // (isUnmuteDisabled: true -> false) -> MUST send immediately above 200 so Unmute becomes
        // usable again without waiting for 12-min renewal! (#206)
        currentNow = currentNow.addingTimeInterval(2)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedMuted,
            confirmedCaptureMuted: true,
            muteOrder: 2
        )
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.activityUpdateCount, 206, "Restoring Unmute eligibility must send immediately above 200 updates")
        let displayedAfterRecovery = try XCTUnwrap(driver.displayedState(for: actID))
        XCTAssertEqual(displayedAfterRecovery.isUnmuteDisabled, false)
        XCTAssertEqual(displayedAfterRecovery.muteOrder, 2)
        XCTAssertTrue(manager.handleSetMutedIntent(sessionID: epochSession, desiredMuted: false, expectedMuteOrder: displayedAfterRecovery.muteOrder))

        // Stopped ALWAYS ends immediately!
        currentNow = currentNow.addingTimeInterval(2)
        manager.applyConfirmedSnapshot(
            epoch: 2,
            captureStarted: false,
            model: SenderStateCatalog.stoppedReady,
            confirmedCaptureMuted: true,
            muteOrder: 2
        )
        await manager.flushPendingOperations()
        XCTAssertNil(manager.currentActivityID)
        XCTAssertEqual(driver.displayedState(for: actID)?.micState, .unavailable)
    }

    func testShowFloatingWindowButtonBothDirectionsBypassReserveAbove200Updates() async throws {
        let driver = FakeLiveActivityDriver()
        let startDate = Date(timeIntervalSince1970: 1_700_000_000)
        var currentNow = startDate
        driver.nowDate = { currentNow }

        let manager = LiveActivityManager(
            driver: driver,
            nowDate: { currentNow },
            onRequestSetMuted: { _, _, _ in },
            onRequestOpenFloatingWindow: { _ in }
        )

        manager.handleForegroundChanged(true)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false,
            showFloatingWindowButton: false
        )
        await manager.flushPendingOperations()
        let actID = try XCTUnwrap(manager.currentActivityID)
        manager.handleDidEnterBackground()

        // Drive cleanly to 201 used updates in `.waiting` (above the 200-update reserve threshold).
        for i in 1...120 {
            currentNow = currentNow.addingTimeInterval(1)
            manager.sampleWaveformLevel(i % 2 == 0 ? -12.0 : -28.0)
            await manager.flushPendingOperations()
        }
        for i in 0..<81 {
            currentNow = currentNow.addingTimeInterval(1)
            let m = (i % 2 == 0) ? SenderStateCatalog.connecting : SenderStateCatalog.connectedSending
            manager.applyConfirmedSnapshot(
                epoch: 1,
                captureStarted: true,
                model: m,
                confirmedCaptureMuted: false,
                showFloatingWindowButton: false
            )
            await manager.flushPendingOperations()
        }
        XCTAssertEqual(manager.activityUpdateCount, 201)
        XCTAssertEqual(driver.displayedState(for: actID)?.micState, .waiting)
        XCTAssertEqual(driver.displayedState(for: actID)?.showFloatingWindowButton, false)

        // Control check: cosmetic text change without showFloatingWindowButton change stays deferred.
        let deferredBefore = manager.metrics.updateDeferredByReserveCount
        currentNow = currentNow.addingTimeInterval(2)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.verifying,
            confirmedCaptureMuted: false,
            showFloatingWindowButton: false
        )
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.activityUpdateCount, 201)
        XCTAssertEqual(manager.metrics.updateDeferredByReserveCount, deferredBefore + 1)

        // Direction 1 above 200 updates: showFloatingWindowButton false -> true MUST send at once!
        currentNow = currentNow.addingTimeInterval(2)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.verifying,
            confirmedCaptureMuted: false,
            showFloatingWindowButton: true
        )
        await manager.flushPendingOperations()
        XCTAssertEqual(
            manager.activityUpdateCount,
            202,
            "Changed showFloatingWindowButton (false -> true) must send at once above 200 updates"
        )
        XCTAssertEqual(driver.displayedState(for: actID)?.showFloatingWindowButton, true)

        // Another cosmetic text change while button remains true stays deferred.
        currentNow = currentNow.addingTimeInterval(2)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.recoveryConnectionDropped,
            confirmedCaptureMuted: false,
            showFloatingWindowButton: true
        )
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.activityUpdateCount, 202)
        XCTAssertEqual(manager.metrics.updateDeferredByReserveCount, deferredBefore + 2)

        // Direction 2 above 200 updates: showFloatingWindowButton true -> false MUST send at once!
        currentNow = currentNow.addingTimeInterval(2)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.recoveryConnectionDropped,
            confirmedCaptureMuted: false,
            showFloatingWindowButton: false
        )
        await manager.flushPendingOperations()
        XCTAssertEqual(
            manager.activityUpdateCount,
            203,
            "Changed showFloatingWindowButton (true -> false) must send at once above 200 updates"
        )
        XCTAssertEqual(driver.displayedState(for: actID)?.showFloatingWindowButton, false)

        // Verify both directions while `.live` above 200 updates as well.
        currentNow = currentNow.addingTimeInterval(2)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false,
            showFloatingWindowButton: false
        )
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.activityUpdateCount, 204)
        XCTAssertEqual(driver.displayedState(for: actID)?.micState, .live)
        XCTAssertEqual(driver.displayedState(for: actID)?.showFloatingWindowButton, false)

        currentNow = currentNow.addingTimeInterval(2)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false,
            showFloatingWindowButton: true
        )
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.activityUpdateCount, 205)
        XCTAssertEqual(driver.displayedState(for: actID)?.showFloatingWindowButton, true)

        currentNow = currentNow.addingTimeInterval(2)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false,
            showFloatingWindowButton: false
        )
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.activityUpdateCount, 206)
        XCTAssertEqual(driver.displayedState(for: actID)?.showFloatingWindowButton, false)
    }

    func testTotalBudgetReachedBefore120WavesSwitchesToElapsedTimerWithinBudget() async throws {
        let driver = FakeLiveActivityDriver()
        let startDate = Date(timeIntervalSince1970: 1_700_000_000)
        var currentNow = startDate
        driver.nowDate = { currentNow }

        let manager = LiveActivityManager(
            driver: driver,
            nowDate: { currentNow },
            onRequestSetMuted: { _, _, _ in },
            onRequestOpenFloatingWindow: { _ in }
        )

        manager.handleForegroundChanged(true)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()
        let actID1 = try XCTUnwrap(manager.currentActivityID)
        let sessionStart = try XCTUnwrap(manager.sessionStartedAt)
        manager.handleDidEnterBackground()

        // 1. Reach 190 non-waveform updates, then 9 waveform updates (199 total, 9 < 120 waves).
        for i in 0..<190 {
            currentNow = currentNow.addingTimeInterval(1)
            let m = (i % 2 == 0) ? SenderStateCatalog.connecting : SenderStateCatalog.connectedSending
            manager.applyConfirmedSnapshot(epoch: 1, captureStarted: true, model: m, confirmedCaptureMuted: false)
            await manager.flushPendingOperations()
        }
        XCTAssertEqual(manager.activityUpdateCount, 190)
        XCTAssertEqual(manager.activityWaveformUpdateCount, 0)

        for i in 0..<9 {
            currentNow = currentNow.addingTimeInterval(1)
            manager.sampleWaveformLevel(i % 2 == 0 ? -14.0 : -28.0)
            await manager.flushPendingOperations()
        }
        XCTAssertEqual(manager.activityUpdateCount, 199)
        XCTAssertEqual(manager.activityWaveformUpdateCount, 9)
        XCTAssertFalse(manager.waveformBudgetExhausted)
        XCTAssertEqual(driver.displayedState(for: actID1)?.micState, .live)
        XCTAssertEqual(driver.displayedState(for: actID1)?.useElapsedTimer, false)
        XCTAssertEqual(driver.displayedState(for: actID1)?.isWaveformFlat, false)

        // Update #200 hits the 200-update total budget BEFORE the 120-wave cap: the switch itself
        // MUST be update #200 (fitting in the budget) and replace bars with the elapsed timer!
        currentNow = currentNow.addingTimeInterval(1)
        manager.sampleWaveformLevel(-12.0)
        await manager.flushPendingOperations()
        XCTAssertEqual(
            manager.activityUpdateCount,
            LiveActivityManager.defaultReserveOnlyUpdateThreshold,
            "Switch to elapsed timer must be update #200 and fit inside the 200-update budget"
        )
        XCTAssertEqual(manager.activityWaveformUpdateCount, 10)
        XCTAssertLessThan(manager.activityWaveformUpdateCount, LiveActivityManager.defaultMaxWaveformUpdatesPerActivity)
        XCTAssertTrue(manager.waveformBudgetExhausted)
        XCTAssertEqual(driver.displayedState(for: actID1)?.micState, .live)
        XCTAssertEqual(driver.displayedState(for: actID1)?.useElapsedTimer, true)
        XCTAssertEqual(driver.displayedState(for: actID1)?.isWaveformFlat, true)
        XCTAssertEqual(driver.displayedState(for: actID1)?.sessionStartedAt, sessionStart)

        // Further waveform samples send 0 updates.
        for lvl: Float in [-10.0, -30.0, -120.0, -16.0] {
            currentNow = currentNow.addingTimeInterval(1)
            manager.sampleWaveformLevel(lvl)
            await manager.flushPendingOperations()
        }
        XCTAssertEqual(manager.activityUpdateCount, 200)
        XCTAssertEqual(manager.activityWaveformUpdateCount, 10)

        // Returning to `.live` after `.muted` above 200 updates with < 120 waves must stay on elapsed timer!
        currentNow = currentNow.addingTimeInterval(1)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedMuted,
            confirmedCaptureMuted: true,
            muteOrder: 1
        )
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.activityUpdateCount, 201)

        currentNow = currentNow.addingTimeInterval(1)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false,
            muteOrder: 2
        )
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.activityUpdateCount, 202)
        XCTAssertEqual(driver.displayedState(for: actID1)?.micState, .live)
        XCTAssertEqual(driver.displayedState(for: actID1)?.useElapsedTimer, true)
        XCTAssertEqual(driver.displayedState(for: actID1)?.isWaveformFlat, true)

        // 2. Also verify when a non-waveform snapshot update itself consumes update #200 while
        //    live with active bars (< 120 waves): it switches to elapsed timer inside update #200!
        manager.handleForegroundChanged(true)
        await manager.flushPendingOperations()
        let actID2 = try XCTUnwrap(manager.currentActivityID)
        XCTAssertNotEqual(actID2, actID1)
        XCTAssertEqual(manager.activityUpdateCount, 0)
        XCTAssertEqual(manager.activityWaveformUpdateCount, 0)
        manager.handleDidEnterBackground()

        for i in 0..<194 {
            currentNow = currentNow.addingTimeInterval(1)
            let m = (i % 2 == 0) ? SenderStateCatalog.connecting : SenderStateCatalog.connectedSending
            manager.applyConfirmedSnapshot(
                epoch: 1,
                captureStarted: true,
                model: m,
                confirmedCaptureMuted: false,
                showFloatingWindowButton: false
            )
            await manager.flushPendingOperations()
        }
        for i in 0..<5 {
            currentNow = currentNow.addingTimeInterval(1)
            manager.sampleWaveformLevel(i % 2 == 0 ? -14.0 : -26.0)
            await manager.flushPendingOperations()
        }
        XCTAssertEqual(manager.activityUpdateCount, 199)
        XCTAssertEqual(manager.activityWaveformUpdateCount, 5)
        XCTAssertEqual(driver.displayedState(for: actID2)?.useElapsedTimer, false)
        XCTAssertEqual(driver.displayedState(for: actID2)?.isWaveformFlat, false)

        // Update #200 is a snapshot toggling showFloatingWindowButton while live -> switches to
        // elapsed timer AND updates button inside update #200 so bars never freeze!
        currentNow = currentNow.addingTimeInterval(1)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false,
            showFloatingWindowButton: true
        )
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.activityUpdateCount, 200)
        XCTAssertTrue(manager.waveformBudgetExhausted)
        XCTAssertEqual(driver.displayedState(for: actID2)?.showFloatingWindowButton, true)
        XCTAssertEqual(driver.displayedState(for: actID2)?.useElapsedTimer, true)
        XCTAssertEqual(driver.displayedState(for: actID2)?.isWaveformFlat, true)

        // Further waveform samples send 0 updates.
        currentNow = currentNow.addingTimeInterval(1)
        manager.sampleWaveformLevel(-12.0)
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.activityUpdateCount, 200)
    }

    func testThrottlingFakeReallyHoldsBackDeliveryAndCoalescesPendingUpdatesUntilRelease() async throws {
        let driver = FakeLiveActivityDriver()
        driver.throttleAfterUpdatesPerActivity = 2 // 2nd update onward is really held back for 15 s!
        driver.throttleClampSeconds = 15.0

        let startDate = Date(timeIntervalSince1970: 1_700_000_000)
        var currentNow = startDate
        driver.nowDate = { currentNow }

        let manager = LiveActivityManager(
            driver: driver,
            nowDate: { currentNow },
            onRequestSetMuted: { _, _, _ in },
            onRequestOpenFloatingWindow: { _ in }
        )

        manager.handleForegroundChanged(true)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()
        let actID = try XCTUnwrap(manager.currentActivityID)

        // Update #1: immediate (not throttled yet).
        currentNow = currentNow.addingTimeInterval(1)
        manager.sampleWaveformLevel(-14.0)
        await manager.flushPendingOperations()
        XCTAssertEqual(driver.throttledUpdateCount, 0)
        XCTAssertEqual(driver.displayedState(for: actID)?.micState, .live)

        // Update #2 (Mute): hits throttle -> REALLY HELD BACK for 15 s!
        currentNow = currentNow.addingTimeInterval(1)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedMuted,
            confirmedCaptureMuted: true,
            muteOrder: 1
        )
        for _ in 0..<20 where driver.heldUpdateCount == 0 {
            await Task.yield()
        }
        XCTAssertEqual(driver.heldUpdateCount, 1)
        XCTAssertEqual(manager.lastPushedState?.micState, .muted, "Requested state is muted")
        XCTAssertEqual(
            driver.displayedState(for: actID)?.micState,
            .live,
            "While throttled, DISPLAYED state is still .live even though .muted was requested"
        )

        // At +14 s: STILL held back! While suspended, rapid unmute -> connecting -> mute coalesce in pendingUpdate!
        currentNow = currentNow.addingTimeInterval(14)
        driver.deliverHeldUpdates(upTo: currentNow)
        await Task.yield()
        XCTAssertEqual(driver.displayedState(for: actID)?.micState, .live, "Still held back at 14 s")

        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false,
            muteOrder: 2
        )
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connecting,
            confirmedCaptureMuted: false,
            muteOrder: 2
        )
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedMuted,
            confirmedCaptureMuted: true,
            muteOrder: 3
        )

        // Advance to +15 s -> update #2 delivers, then worker submits ONLY the single coalesced final update (#3)!
        currentNow = currentNow.addingTimeInterval(1)
        driver.deliverHeldUpdates(upTo: currentNow)
        for _ in 0..<20 where driver.heldUpdateCount == 0 {
            await Task.yield()
        }
        // Release update #3 at +30 s.
        currentNow = currentNow.addingTimeInterval(15)
        driver.deliverHeldUpdates(upTo: currentNow)
        await manager.flushPendingOperations()

        XCTAssertEqual(driver.perActivityUpdateCounts[actID], 3, "Three rapid transitions while suspended must coalesce into 1 submission")
        XCTAssertEqual(driver.displayedState(for: actID)?.micState, .muted)
        XCTAssertEqual(driver.displayedState(for: actID)?.muteOrder, 3)
    }

    // MARK: - Cancelled Update Worker Isolated From Replacement Activity

    func testCancelledUpdateWorkerCannotConsumeReplacementPendingUpdateOrClearReplacementWorker() async throws {
        let driver = FakeLiveActivityDriver()
        var currentNow = Date(timeIntervalSince1970: 1_700_000_000)
        driver.nowDate = { currentNow }

        let manager = LiveActivityManager(
            driver: driver,
            nowDate: { currentNow },
            onRequestSetMuted: { _, _, _ in },
            onRequestOpenFloatingWindow: { _ in }
        )

        manager.handleForegroundChanged(true)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()
        let actA = try XCTUnwrap(manager.currentActivityID)

        // Suspend worker W1 inside `driver.updateActivity(id: actA, ...)`.
        var resumeW1: CheckedContinuation<Void, Never>?
        var resumeW2: CheckedContinuation<Void, Never>?
        driver.onUpdateActivitySuspend = { id, _ in
            if id == actA && resumeW1 == nil {
                await withCheckedContinuation { cont in
                    resumeW1 = cont
                }
            } else if id != actA && resumeW2 == nil {
                await withCheckedContinuation { cont in
                    resumeW2 = cont
                }
            }
        }

        // Start W1 on actA.
        currentNow = currentNow.addingTimeInterval(1)
        manager.sampleWaveformLevel(-12.0)
        for _ in 0..<20 where resumeW1 == nil {
            await Task.yield()
        }
        XCTAssertNotNil(resumeW1, "W1 must be suspended inside updateActivity on actA")

        // Replace actA -> actB while W1 is still suspended!
        currentNow = currentNow.addingTimeInterval(4 * 3600 + 10)
        manager.handleDidEnterBackground()
        manager.handleForegroundChanged(true)
        // Wait only for replacement creation (lifecycleChain), NOT W1 (which is still suspended!).
        for _ in 0..<40 where manager.currentActivityID == nil {
            await Task.yield()
        }
        let actB = try XCTUnwrap(manager.currentActivityID)
        XCTAssertNotEqual(actB, actA)

        // Submit Mute on actB -> starts worker W2 on actB and suspends W2 inside updateActivity(actB).
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedMuted,
            confirmedCaptureMuted: true,
            muteOrder: 1
        )
        for _ in 0..<40 where resumeW2 == nil {
            await Task.yield()
        }
        XCTAssertNotNil(resumeW2, "W2 must be suspended inside updateActivity on actB")

        // Queue another state change (Unmute -> live) on actB as pendingUpdate while W2 is suspended!
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false,
            muteOrder: 2
        )

        // NOW release old worker W1!
        // Buggy code without worker identity + generation would let W1 consume actB's pendingUpdate
        // concurrently with W2 and/or nil out `updateTask`!
        resumeW1?.resume()
        resumeW1 = nil
        for _ in 0..<20 {
            await Task.yield()
        }

        // Verify W1 did NOT touch actB or run concurrently with W2!
        XCTAssertEqual(driver.inFlightUpdatesByID[actB], 1, "Old worker W1 must NOT run concurrently on actB")
        XCTAssertEqual(driver.maxConcurrentUpdatesByID[actB], 1, "Updates on actB must stay strictly serialized")
        XCTAssertEqual(driver.displayedState(for: actB)?.micState, .live, "W2 has not returned yet")

        // Now release W2 -> W2 commits Mute then picks up the queued Unmute strictly in order!
        driver.onUpdateActivitySuspend = nil
        resumeW2?.resume()
        resumeW2 = nil
        await manager.flushPendingOperations()

        XCTAssertEqual(driver.maxConcurrentUpdatesByID[actB], 1, "Never more than 1 concurrent update on actB")
        XCTAssertEqual(driver.displayedState(for: actB)?.micState, .live)
        XCTAssertEqual(driver.perActivityUpdateCounts[actB], 2, "W2 delivered Mute then Unmute in order")
    }

    // MARK: - Exact Texts, Secondary Color, Priority Order, No Separators, No Mac Name, Floating Button

    func testTextsAndColorsForWaitingInterruptedAndMutedConnected() {
        // 1. Waiting for Your Mac: MUST NOT say "Connected to your Mac" in yellow.
        let waiting = LiveActivityManager.makeContentState(
            from: SenderStateCatalog.connectedAwaitingAudioReport,
            confirmedCaptureMuted: false,
            levelBars: [4, 6, 8, 6, 4, 2]
        )
        XCTAssertEqual(waiting.micState, .waiting)
        XCTAssertEqual(waiting.statusTitle, "Waiting for Your Mac")
        XCTAssertEqual(waiting.connectionStatus, "No confirmation from the Mac yet")
        XCTAssertNotEqual(waiting.connectionStatus, "Connected to your Mac")
        XCTAssertTrue(waiting.isWaveformFlat)

        // 2. Interrupted WITH known reason: title "Microphone Interrupted", second line "Another app is using it".
        let interruptedKnown = LiveActivityManager.makeContentState(
            from: SenderStateCatalog.captureInterrupted, // .interrupted("a phone call")
            confirmedCaptureMuted: false,
            levelBars: [5, 5, 5, 5, 5, 5]
        )
        XCTAssertEqual(interruptedKnown.micState, .paused)
        XCTAssertEqual(interruptedKnown.statusTitle, "Microphone Interrupted")
        XCTAssertEqual(interruptedKnown.connectionStatus, "Another app is using it")
        XCTAssertNotEqual(interruptedKnown.connectionStatus, "Connected to your Mac")

        // 3. Interrupted WITHOUT known reason (empty string from SenderMachine OR generic "System interruption"):
        //    title "Microphone Interrupted", second line "Open SkyMic to resume".
        for unknownReason in ["", "   ", "System interruption", "interrupted", "Audio route disconnected"] {
            let model = iPadSenderModel(
                pairedMac: SenderStateCatalog.pairedMac,
                wanted: true,
                everConnected: true,
                capture: .interrupted(unknownReason),
                connectionPhase: .connected,
                activeLink: SenderStateCatalog.healthyLink
            )
            let state = LiveActivityManager.makeContentState(from: model, confirmedCaptureMuted: false, levelBars: [])
            XCTAssertEqual(state.micState, .paused)
            XCTAssertEqual(state.statusTitle, "Microphone Interrupted")
            XCTAssertEqual(
                state.connectionStatus,
                "Open SkyMic to resume",
                "Unknown reason '\(unknownReason)' must say 'Open SkyMic to resume'"
            )
        }

        // 4. Muted and connected: "Connected to your Mac" in normal secondary color (.neutral), NOT yellow!
        let mutedConnected = LiveActivityManager.makeContentState(
            from: SenderStateCatalog.connectedMuted,
            confirmedCaptureMuted: true,
            muteOrder: 7,
            levelBars: [9, 9, 9, 9, 9, 9]
        )
        XCTAssertEqual(mutedConnected.micState, .muted)
        XCTAssertEqual(mutedConnected.statusTitle, "Muted")
        XCTAssertEqual(mutedConnected.connectionStatus, "Connected to your Mac")
        XCTAssertEqual(
            mutedConnected.statusTone,
            .neutral,
            "Muted and connected must use normal secondary color (.neutral), never yellow"
        )
        XCTAssertEqual(mutedConnected.muteOrder, 7)

        // 5. Unmuted ContentState always zeroes muteOrder ("A mute never needs a number").
        let live = LiveActivityManager.makeContentState(
            from: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false,
            muteOrder: 42,
            showFloatingWindowButton: true,
            levelBars: [2, 5, 8, 6, 4, 7]
        )
        XCTAssertEqual(live.micState, .live)
        XCTAssertEqual(live.muteOrder, 0, "Unmuted state carries muteOrder 0 (a mute never needs a number)")
        XCTAssertTrue(live.showFloatingWindowButton)

        // 6. Floating window button hidden by default and on unavailable state.
        let liveDefault = LiveActivityManager.makeContentState(
            from: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false,
            levelBars: []
        )
        XCTAssertFalse(liveDefault.showFloatingWindowButton)
        XCTAssertFalse(MicLinkActivityAttributes.ContentState.unavailableFinal().showFloatingWindowButton)
    }

    func testNoYellowConnectedToYourMacNoMiddleDotNoSeparatorsAndNoMacNameInAnyState() throws {
        let secretMacName = "Private Studio Mac"
        let secretMac = PairedMacSummary(
            revision: SenderStateCatalog.pairedMacRevision,
            name: secretMacName,
            endpoint: "100.100.42.8:47611"
        )
        let forbiddenSeparators = ["·", "•", "|", "—", " – "]

        for named in SenderStateCatalog.allSenderStates {
            let modelWithSecretMac = iPadSenderModel(
                pairedMac: secretMac,
                wanted: named.model.wanted,
                foreground: named.model.foreground,
                muted: named.model.muted,
                everConnected: named.model.everConnected,
                capture: named.model.capture,
                inputLevelDBFS: named.model.inputLevelDBFS,
                connectionPhase: named.model.connectionPhase,
                activeLink: named.model.activeLink,
                recoveryReason: named.model.recoveryReason,
                haltReason: named.model.haltReason,
                storeErrorMessage: named.model.storeErrorMessage,
                networkQuality: named.model.networkQuality,
                settings: named.model.settings
            )

            for confirmedMuted in [false, true] {
                let state = LiveActivityManager.makeContentState(
                    from: modelWithSecretMac,
                    confirmedCaptureMuted: confirmedMuted,
                    muteOrder: confirmedMuted ? 3 : 0,
                    levelBars: [2, 4, 6, 8, 6, 4]
                )
                if state.connectionStatus == "Connected to your Mac" {
                    XCTAssertNotEqual(
                        state.statusTone,
                        .warning,
                        "'Connected to your Mac' must never appear in yellow (.warning) for \(named.slug) muted=\(confirmedMuted)"
                    )
                    XCTAssertNotEqual(
                        state.statusTone,
                        .caution,
                        "'Connected to your Mac' must never appear in yellow (.caution) for \(named.slug) muted=\(confirmedMuted)"
                    )
                }

                let encoded = try JSONEncoder().encode(state)
                let json = String(decoding: encoded, as: UTF8.self)
                XCTAssertFalse(json.contains(secretMacName))
                XCTAssertFalse(json.contains("Mac Studio"))
                for sep in forbiddenSeparators {
                    XCTAssertFalse(state.statusTitle.contains(sep))
                    XCTAssertFalse(state.connectionStatus.contains(sep))
                    XCTAssertFalse(state.shortBadgeText.contains(sep))
                }
                XCTAssertLessThan(encoded.count, 512)
            }
        }
    }

    // MARK: - Swipe Dismissal Not Undone by Temporary Inactivity

    func testDismissalSurvivesTemporaryInactivityAndClearsOnlyOnRealBackgroundReturnOrNewEpoch() async throws {
        let driver = FakeLiveActivityDriver()
        let manager = LiveActivityManager(
            driver: driver,
            onRequestSetMuted: { _, _, _ in },
            onRequestOpenFloatingWindow: { _ in }
        )

        manager.handleForegroundChanged(true)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()
        let id1 = try XCTUnwrap(manager.currentActivityID)
        let session1 = try XCTUnwrap(manager.currentSessionID)
        XCTAssertEqual(driver.requestHistory.count, 1)

        // User swipes away Live Activity while app is active.
        driver.simulateSystemState(id: id1, state: .dismissed)
        await manager.flushPendingOperations()
        XCTAssertNil(manager.currentActivityID)
        XCTAssertEqual(manager.dismissedEpoch, 1)

        // 1. Subsequent 200 ms telemetry snapshots do NOT recreate it.
        for _ in 0..<5 {
            manager.applyConfirmedSnapshot(
                epoch: 1,
                captureStarted: true,
                model: SenderStateCatalog.connectedSending,
                confirmedCaptureMuted: false
            )
        }
        await manager.flushPendingOperations()
        XCTAssertNil(manager.currentActivityID)
        XCTAssertEqual(driver.requestHistory.count, 1)

        // 2. Temporary inactivity (willResignActive -> didBecomeActive, NO didEnterBackground)
        //    MUST NOT clear dismissal suppression or recreate the activity!
        for _ in 0..<3 {
            manager.handleForegroundChanged(false)
            manager.handleForegroundChanged(true)
            await manager.flushPendingOperations()
            XCTAssertNil(manager.currentActivityID, "Temporary inactivity must NOT undo swipe dismissal")
            XCTAssertEqual(manager.dismissedEpoch, 1)
            XCTAssertEqual(driver.requestHistory.count, 1)
        }

        // 3. Genuine return from background (didEnterBackground -> didBecomeActive) clears dismissal and restores!
        manager.handleDidEnterBackground()
        manager.handleForegroundChanged(true)
        await manager.flushPendingOperations()
        let id2 = try XCTUnwrap(manager.currentActivityID)
        XCTAssertEqual(manager.currentSessionID, session1)
        XCTAssertNil(manager.dismissedEpoch)
        XCTAssertEqual(driver.requestHistory.count, 2)

        // 4. Dismiss again, then Stop + new Start (new capture epoch) restores with a new sessionID!
        driver.simulateSystemState(id: id2, state: .dismissed)
        await manager.flushPendingOperations()
        XCTAssertEqual(manager.dismissedEpoch, 1)

        manager.applyConfirmedSnapshot(
            epoch: 2,
            captureStarted: false,
            model: SenderStateCatalog.stoppedReady,
            confirmedCaptureMuted: false
        )
        manager.applyConfirmedSnapshot(
            epoch: 3,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()
        XCTAssertNotNil(manager.currentActivityID)
        XCTAssertNotEqual(manager.currentSessionID, session1)
        XCTAssertEqual(driver.requestHistory.count, 3)
    }

    // MARK: - Live Activity rule & Intents: MuteOrder on Unmute, Never Required for Mute

    func testUnmuteRequiresMatchingMuteOrderWhileMuteNeverNeedsANumber() async throws {
        let driver = FakeLiveActivityDriver()
        var muteRequests: [(UInt64, Bool, UInt64?)] = []
        var floatingRequests: [UInt64] = []

        let manager = LiveActivityManager(
            driver: driver,
            onRequestSetMuted: { muteRequests.append(($0, $1, $2)) },
            onRequestOpenFloatingWindow: { floatingRequests.append($0) }
        )

        // Start live capture on epoch 7.
        manager.handleForegroundChanged(true)
        manager.applyConfirmedSnapshot(
            epoch: 7,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false,
            muteOrder: 0
        )
        await manager.flushPendingOperations()
        let session = try XCTUnwrap(manager.currentSessionID)

        // Mute acts immediately with nil muteOrder ("A mute never needs a number").
        XCTAssertTrue(manager.handleSetMutedIntent(sessionID: session, desiredMuted: true, expectedMuteOrder: nil))
        XCTAssertEqual(muteRequests.count, 1)
        XCTAssertEqual(muteRequests[0].0, 7)
        XCTAssertEqual(muteRequests[0].1, true)
        XCTAssertNil(muteRequests[0].2)

        // Capture confirms muted with muteOrder == 5.
        manager.applyConfirmedSnapshot(
            epoch: 7,
            captureStarted: true,
            model: SenderStateCatalog.connectedMuted,
            confirmedCaptureMuted: true,
            muteOrder: 5
        )
        await manager.flushPendingOperations()

        // Unmute with nil muteOrder -> rejected!
        XCTAssertFalse(manager.handleSetMutedIntent(sessionID: session, desiredMuted: false, expectedMuteOrder: nil))
        // Unmute with stale muteOrder 4 -> rejected!
        XCTAssertFalse(manager.handleSetMutedIntent(sessionID: session, desiredMuted: false, expectedMuteOrder: 4))
        // Unmute with matching muteOrder 5 -> accepted and forwards exact (7, false, 5)!
        XCTAssertTrue(manager.handleSetMutedIntent(sessionID: session, desiredMuted: false, expectedMuteOrder: 5))
        XCTAssertEqual(muteRequests.count, 2)
        XCTAssertEqual(muteRequests[1].0, 7)
        XCTAssertEqual(muteRequests[1].1, false)
        XCTAssertEqual(muteRequests[1].2, 5)

        // Muted + paused -> Unmute rejected even with matching muteOrder!
        manager.applyConfirmedSnapshot(
            epoch: 7,
            captureStarted: true,
            model: SenderStateCatalog.captureInterrupted,
            confirmedCaptureMuted: true,
            muteOrder: 6
        )
        await manager.flushPendingOperations()
        XCTAssertFalse(manager.handleSetMutedIntent(sessionID: session, desiredMuted: false, expectedMuteOrder: 6))

        // Persisted mute at launch with muteOrder == 0: Unmute carrying 0 is valid!
        manager.applyConfirmedSnapshot(
            epoch: 8,
            captureStarted: true,
            model: SenderStateCatalog.connectedMuted,
            confirmedCaptureMuted: true,
            muteOrder: 0
        )
        await manager.flushPendingOperations()
        let session8 = try XCTUnwrap(manager.currentSessionID)
        XCTAssertTrue(manager.handleSetMutedIntent(sessionID: session8, desiredMuted: false, expectedMuteOrder: 0))
        XCTAssertEqual(muteRequests.last?.0, 8)
        XCTAssertEqual(muteRequests.last?.1, false)
        XCTAssertEqual(muteRequests.last?.2, 0)
    }

    func testIntentBridgeValidatesUUIDAndMuteOrderAndIntentMetadata() async throws {
        var receivedMute: [(UUID, Bool, UInt64?)] = []
        var receivedFloating: [UUID] = []
        let expectedSession = UUID()

        LiveActivityIntentBridge.shared.register(
            onSetMuted: { id, muted, order in
                await MainActor.run { receivedMute.append((id, muted, order)) }
            },
            onOpenFloatingWindow: { id in
                await MainActor.run { receivedFloating.append(id) }
            }
        )
        defer { LiveActivityIntentBridge.shared.clear() }

        XCTAssertFalse(SetMuteLiveActivityIntent.openAppWhenRun)
        XCTAssertTrue(OpenFloatingWindowLiveActivityIntent.openAppWhenRun)

        // Malformed UUID -> does nothing.
        _ = try await SetMuteLiveActivityIntent().perform()
        _ = try await OpenFloatingWindowLiveActivityIntent().perform()
        XCTAssertTrue(receivedMute.isEmpty)
        XCTAssertTrue(receivedFloating.isEmpty)

        // Unmute with missing muteOrder -> rejected inside perform() before hitting bridge!
        _ = try await SetMuteLiveActivityIntent(sessionID: expectedSession, desiredMuted: false, expectedMuteOrder: nil).perform()
        XCTAssertTrue(receivedMute.isEmpty, "Unmute without muteOrder must do nothing")

        // Mute never needs a muteOrder (always forwards nil).
        _ = try await SetMuteLiveActivityIntent(sessionID: expectedSession, desiredMuted: true, expectedMuteOrder: 99).perform()
        XCTAssertEqual(receivedMute.count, 1)
        XCTAssertEqual(receivedMute[0].0, expectedSession)
        XCTAssertEqual(receivedMute[0].1, true)
        XCTAssertNil(receivedMute[0].2)

        // Unmute with muteOrder 0 and 12 forwards exact values.
        _ = try await SetMuteLiveActivityIntent(sessionID: expectedSession, desiredMuted: false, expectedMuteOrder: 0).perform()
        _ = try await SetMuteLiveActivityIntent(sessionID: expectedSession, desiredMuted: false, expectedMuteOrder: 12).perform()
        XCTAssertEqual(receivedMute.count, 3)
        XCTAssertEqual(receivedMute[1].2, 0)
        XCTAssertEqual(receivedMute[2].2, 12)

        _ = try await OpenFloatingWindowLiveActivityIntent(sessionID: expectedSession).perform()
        XCTAssertEqual(receivedFloating, [expectedSession])
    }

    // MARK: - Assertion State Machine (Sync Expiration), Coalesced Restart, Shutdown Order

    func testUIKitBackgroundExecutionAsserterHandlesSynchronousExpirationDuringBeginTask() {
        let api = FakeSystemBackgroundTaskAPI()
        let asserter = UIKitBackgroundExecutionAsserter(api: api)

        // 1. Expiration runs SYNCHRONOUSLY inside `beginBackgroundTask` before returning ID!
        api.expireSynchronouslyDuringBegin = true
        let expirationCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let releaseSync = asserter.beginTask(named: "SyncExpire") {
            expirationCount.withLock { $0 += 1 }
        }
        XCTAssertEqual(expirationCount.withLock { $0 }, 1, "Expiration callback must fire once")
        XCTAssertEqual(
            api.endedIDs,
            [UIBackgroundTaskIdentifier(rawValue: 100)],
            "Task ID returned after synchronous startup expiration must be ended immediately!"
        )
        // Subsequent release must be an idempotent no-op.
        releaseSync()
        XCTAssertEqual(api.endedIDs.count, 1)

        // 2. Normal active -> explicit release -> late expiration is ignored.
        api.expireSynchronouslyDuringBegin = false
        let normalExpireCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let releaseNormal = asserter.beginTask(named: "Normal") {
            normalExpireCount.withLock { $0 += 1 }
        }
        XCTAssertEqual(api.endedIDs.count, 1)
        releaseNormal()
        releaseNormal()
        api.triggerAsyncExpiration(for: UIBackgroundTaskIdentifier(rawValue: 101))
        XCTAssertEqual(normalExpireCount.withLock { $0 }, 0)
        XCTAssertEqual(api.endedIDs, [UIBackgroundTaskIdentifier(rawValue: 100), UIBackgroundTaskIdentifier(rawValue: 101)])

        // 3. Normal active -> async expiration -> release is idempotent no-op.
        let asyncExpireCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let releaseAsync = asserter.beginTask(named: "AsyncExpire") {
            asyncExpireCount.withLock { $0 += 1 }
        }
        api.triggerAsyncExpiration(for: UIBackgroundTaskIdentifier(rawValue: 102))
        releaseAsync()
        XCTAssertEqual(asyncExpireCount.withLock { $0 }, 1)
        XCTAssertEqual(api.endedIDs.last, UIBackgroundTaskIdentifier(rawValue: 102))
        XCTAssertEqual(api.endedIDs.count, 3)

        // 4. `.invalid` returned by OS -> never calls `endBackgroundTask(.invalid)`.
        api.returnInvalidNext = true
        let releaseInvalid = asserter.beginTask(named: "Invalid") {}
        releaseInvalid()
        XCTAssertEqual(api.endedIDs.count, 3)
    }

    func testBackgroundAssertionClaimedAndReleasedAcrossCoalescedStopStartAndShutdown() async {
        let asserter = FakeBackgroundExecutionAsserter()
        let coordinator = BackgroundStopAssertionCoordinator(asserter: asserter)
        let driver = FakeLiveActivityDriver()

        let manager = LiveActivityManager(
            driver: driver,
            backgroundStopCoordinator: coordinator,
            onRequestSetMuted: { _, _, _ in },
            onRequestOpenFloatingWindow: { _ in }
        )

        manager.handleForegroundChanged(true)
        manager.applyConfirmedSnapshot(
            epoch: 1,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()

        // 1. Coalesced Stop(epoch 1) / Start(epoch 3) delivers running epoch 3 directly!
        var resumeEnd: CheckedContinuation<Void, Never>?
        driver.onEndActivitySuspend = { _ in
            asserter.recordExternalEvent("endActivity.begin")
            await withCheckedContinuation { cont in
                resumeEnd = cont
            }
            asserter.recordExternalEvent("endActivity.finish")
        }

        // Runner stopped epoch 1 (acquiring assertion tagged with epoch 1) and restarted epoch 3.
        coordinator.acquireBeforeCaptureStop(epoch: 1)
        asserter.recordExternalEvent("capture.stop.epoch1")
        XCTAssertEqual(asserter.activeCount, 1)
        XCTAssertEqual(coordinator.unclaimedCount, 1)

        // Manager receives running epoch 3 directly (never saw stopped snapshot!).
        manager.applyConfirmedSnapshot(
            epoch: 3,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        for _ in 0..<20 where resumeEnd == nil {
            await Task.yield()
        }
        XCTAssertNotNil(resumeEnd)
        XCTAssertEqual(coordinator.unclaimedCount, 0, "Replacement path must claim epoch 1's assertion")
        XCTAssertEqual(asserter.activeCount, 1, "Epoch 1's assertion must remain held until replacement endActivity finishes")

        driver.onEndActivitySuspend = nil
        resumeEnd?.resume()
        resumeEnd = nil
        await manager.flushPendingOperations()
        XCTAssertEqual(asserter.activeCount, 0, "Epoch 1's assertion must be released after replacement teardown")
        XCTAssertNotNil(manager.currentActivityID)
        XCTAssertEqual(manager.currentEpoch, 3)

        // 2. Coalesced Stop(3)/Start(5) while backgrounded with no active activity still drains epoch 3's assertion!
        manager.handleDidEnterBackground()
        manager.applyConfirmedSnapshot(
            epoch: 4,
            captureStarted: false,
            model: SenderStateCatalog.stoppedReady,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()
        XCTAssertNil(manager.currentActivityID)
        XCTAssertEqual(asserter.activeCount, 0)

        coordinator.acquireBeforeCaptureStop(epoch: 4)
        XCTAssertEqual(asserter.activeCount, 1)
        manager.applyConfirmedSnapshot(
            epoch: 5,
            captureStarted: true,
            model: SenderStateCatalog.connectedSending,
            confirmedCaptureMuted: false
        )
        await manager.flushPendingOperations()
        XCTAssertEqual(asserter.activeCount, 0, "Old-epoch assertion must drain even when backgrounded with no activity")

        // 3. Shutdown order: runner stops capture first (acquiring assertion), then manager shuts down and drains!
        coordinator.acquireBeforeCaptureStop(epoch: 5)
        XCTAssertEqual(asserter.activeCount, 1)
        manager.shutdown()
        await manager.flushPendingOperations()
        XCTAssertEqual(asserter.activeCount, 0, "Final shutdown drain after runner stop must leave 0 active assertions")
    }

    // MARK: - Pending Floating Window Request Scoped to Capture Epoch

    func testPendingFloatingWindowRequestBelongsToEpochAndClearsOnCoalescedStopStart() {
        var nowMs: UInt64 = 10_000
        var isAppActive = false
        let floating = FakeFloatingWindowController()
        let coordinator = FloatingWindowOpenCoordinator(
            nowMs: { nowMs },
            isAppActive: { isAppActive }
        )
        coordinator.controller = floating

        XCTAssertFalse(coordinator.requestOpen(expectedEpoch: 1, currentEpoch: 1, wanted: true))
        XCTAssertEqual(coordinator.pendingRequest?.epoch, 1)
        XCTAssertEqual(floating.requestOpenCallCount, 0)

        coordinator.reconcile(currentEpoch: 3, wanted: true)
        XCTAssertNil(coordinator.pendingRequest)

        isAppActive = true
        XCTAssertFalse(coordinator.drainIfPossible(currentEpoch: 3, wanted: true))
        XCTAssertEqual(floating.requestOpenCallCount, 0)

        XCTAssertFalse(coordinator.requestOpen(expectedEpoch: 1, currentEpoch: 3, wanted: true))
        XCTAssertNil(coordinator.pendingRequest)
        XCTAssertEqual(floating.requestOpenCallCount, 0)

        floating.nextRequestSucceeds = false
        XCTAssertFalse(coordinator.requestOpen(expectedEpoch: 3, currentEpoch: 3, wanted: true))
        XCTAssertEqual(coordinator.pendingRequest?.epoch, 3)
        XCTAssertEqual(floating.requestOpenCallCount, 1)

        floating.nextRequestSucceeds = true
        nowMs += 500
        XCTAssertTrue(coordinator.drainIfPossible(currentEpoch: 3, wanted: true))
        XCTAssertNil(coordinator.pendingRequest)
        XCTAssertEqual(floating.requestOpenCallCount, 2)

        // Pending request expires after 3,000 ms without opening.
        isAppActive = false
        XCTAssertFalse(coordinator.requestOpen(expectedEpoch: 3, currentEpoch: 3, wanted: true))
        XCTAssertNotNil(coordinator.pendingRequest)
        nowMs += 3_001
        isAppActive = true
        XCTAssertFalse(coordinator.drainIfPossible(currentEpoch: 3, wanted: true))
        XCTAssertNil(coordinator.pendingRequest)
        XCTAssertEqual(floating.requestOpenCallCount, 2)
    }

    // MARK: - Real FloatingControlController Wiring & Button Visibility + Composer Shutdown Order

    private final class MinimalComposerCaptureFake: SenderCaptureDriving, @unchecked Sendable {
        var onState: (@MainActor @Sendable (CaptureState) -> Void)?
        var onInterruptionOnset: (@Sendable (UInt64) -> Void)?
        var onCaptureRecovered: (@Sendable (UInt64) -> Void)?
        var muted: Bool = false
        var levelDBFS: Float = -18.0
        var isSimulatorToneEnabled: Bool = true
        func setAppActive(_ active: Bool) {}
        func start(_ settings: CaptureSettings) throws {
            let cb = onState
            Task { @MainActor in cb?(.running) }
        }
        func apply(_ settings: CaptureSettings) {}
        func retryNow() {}
        func stop() {}
    }

    private final class MinimalComposerSignalingFake: SenderSignalingClientDriving, @unchecked Sendable {
        func openSession(
            peer: PeerRecord,
            localID: DeviceID,
            store: any PairingStore,
            timeoutMs: UInt64,
            handle: SignalingOpenHandle
        ) async -> Result<any SenderSignalingChannelHandle, SignalFailure> {
            .failure(.unavailable)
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

    private final class MinimalComposerRTCFactoryFake: SenderRTCLinkCreating, @unchecked Sendable {
        func makeSenderLink(id: UUID, boundary: LinkBoundary) throws -> any SenderRTCLinkHandle {
            throw SignalFailure.unavailable
        }
    }

    private final class InMemoryTestMuteStore: MuteStatePersisting, @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<PersistedMuteState>(
            initialState: PersistedMuteState(muted: false, requiresTwoTapUnmute: false)
        )
        func load() -> PersistedMuteState { lock.withLock { $0 } }
        func save(muted: Bool, requiresTwoTapUnmute: Bool) {
            lock.withLock { $0 = PersistedMuteState(muted: muted, requiresTwoTapUnmute: requiresTwoTapUnmute) }
        }
    }

    private final class ComposerTestClock: MonotonicClock, @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<UInt64>(initialState: 50_000_000_000)
        func nowNs() -> UInt64 { lock.withLock { $0 } }
        func nowMs() -> UInt64 { lock.withLock { $0 / 1_000_000 } }
    }

    private final class ComposerTestAlarmScheduler: AlarmScheduling, @unchecked Sendable {
        func arm(epoch: UInt64, alarm: Alarm, onWake: @escaping @Sendable () -> Void) {}
        func cancel(epoch: UInt64, alarm: Alarm) {}
        func drainDueAlarms(nowMs: UInt64) -> [ScheduledAlarm] { [] }
        func cancelAll() {}
    }

    private func waitUntilMain(
        timeoutSeconds: TimeInterval = 15.0,
        _ predicate: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return predicate()
    }

    func testFloatingWindowButtonShownOnlyWhenOptionOnAndDeviceSupported() async throws {
        let localID = DeviceID(bytes: Array(UInt8(0x01)...UInt8(0x10)))!
        let macID = DeviceID(bytes: Array(UInt8(0x21)...UInt8(0x30)))!
        let peer = PeerRecord(
            id: macID,
            revision: UUID(),
            name: "Mac Studio",
            key: Data(repeating: 0xAA, count: 32),
            endpoint: "100.64.10.1:47611"
        )!
        let store = InMemoryPairingStore()
        try store.replaceLocal(peer)

        let suite = "do.claude.skymic.la-btn.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. Device does NOT support PiP -> button stays hidden even when option is turned ON!
        do {
            let clock = ComposerTestClock()
            let driver = FakeLiveActivityDriver()
            let composer = iPadAppComposer(
                localID: localID,
                localName: "iPhone",
                pairingStore: store,
                capture: MinimalComposerCaptureFake(),
                signaling: MinimalComposerSignalingFake(),
                rtcFactory: MinimalComposerRTCFactoryFake(),
                clock: clock,
                alarmScheduler: ComposerTestAlarmScheduler(),
                muteStateStore: InMemoryTestMuteStore(),
                userDefaults: defaults,
                floatingControlFactory: { FloatingControlController(isSupported: false, nowNs: { clock.nowNs() }) },
                isApplicationActive: { true },
                startRefreshTimer: false,
                liveActivityDriver: driver,
                initialPeerForTesting: peer
            )
            defer { composer.shutdown() }

            composer.start()
            let started = await waitUntilMain { composer.liveActivityManager.currentActivityID != nil }
            XCTAssertTrue(started)
            let actID = try XCTUnwrap(composer.liveActivityManager.currentActivityID)

            // Option OFF -> hidden (Mute takes full width).
            XCTAssertFalse(composer.isFloatingWindowButtonAvailable)
            XCTAssertEqual(driver.displayedState(for: actID)?.showFloatingWindowButton, false)

            // Option ON on unsupported device -> STILL hidden (Mute takes full width) and intent
            // never leaves a stuck pending request.
            composer.floatingControlEnabled = true
            await composer.liveActivityManager.flushPendingOperations()
            XCTAssertFalse(composer.isFloatingWindowButtonAvailable)
            XCTAssertEqual(driver.displayedState(for: actID)?.showFloatingWindowButton, false)
            let unsupportedSession = try XCTUnwrap(composer.liveActivityManager.currentSessionID)
            XCTAssertTrue(composer.liveActivityManager.handleOpenFloatingWindowIntent(sessionID: unsupportedSession))
            XCTAssertFalse(composer.pendingFloatingWindowOpen)
        }

        // 2. Device supports PiP -> hidden while OFF, shown when ON, hidden again when OFF!
        do {
            let clock = ComposerTestClock()
            let driver = FakeLiveActivityDriver()
            let composer = iPadAppComposer(
                localID: localID,
                localName: "iPhone",
                pairingStore: store,
                capture: MinimalComposerCaptureFake(),
                signaling: MinimalComposerSignalingFake(),
                rtcFactory: MinimalComposerRTCFactoryFake(),
                clock: clock,
                alarmScheduler: ComposerTestAlarmScheduler(),
                muteStateStore: InMemoryTestMuteStore(),
                userDefaults: defaults,
                floatingControlFactory: { FloatingControlController(isSupported: true, nowNs: { clock.nowNs() }) },
                isApplicationActive: { true },
                startRefreshTimer: false,
                liveActivityDriver: driver,
                initialPeerForTesting: peer
            )
            defer { composer.shutdown() }

            composer.start()
            let started = await waitUntilMain { composer.liveActivityManager.currentActivityID != nil }
            XCTAssertTrue(started)
            let actID = try XCTUnwrap(composer.liveActivityManager.currentActivityID)

            XCTAssertFalse(composer.isFloatingWindowButtonAvailable)
            XCTAssertEqual(driver.displayedState(for: actID)?.showFloatingWindowButton, false)

            composer.floatingControlEnabled = true
            await composer.liveActivityManager.flushPendingOperations()
            XCTAssertTrue(composer.isFloatingWindowButtonAvailable)
            XCTAssertEqual(driver.displayedState(for: actID)?.showFloatingWindowButton, true)

            composer.floatingControlEnabled = false
            await composer.liveActivityManager.flushPendingOperations()
            XCTAssertFalse(composer.isFloatingWindowButtonAvailable)
            XCTAssertEqual(driver.displayedState(for: actID)?.showFloatingWindowButton, false)
        }
    }

    func testIslandFloatingWindowIntentStartsRealFloatingControlControllerAcrossForegroundReturn() async throws {
        // Never pass silently when Picture-in-Picture is unsupported in the test environment.
        try XCTSkipUnless(
            AVPictureInPictureController.isPictureInPictureSupported(),
            "Real FloatingControlController PiP startup requires Picture-in-Picture support (AVPictureInPictureController.isPictureInPictureSupported() == false)"
        )
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("Real FloatingControlController PiP startup requires an active UIWindowScene in the test host")
        }

        let localID = DeviceID(bytes: Array(UInt8(0x01)...UInt8(0x10)))!
        let macID = DeviceID(bytes: Array(UInt8(0x21)...UInt8(0x30)))!
        let peer = PeerRecord(
            id: macID,
            revision: UUID(),
            name: "Mac Studio",
            key: Data(repeating: 0xBB, count: 32),
            endpoint: "100.64.10.1:47611"
        )!
        let store = InMemoryPairingStore()
        try store.replaceLocal(peer)

        let suite = "do.claude.skymic.la-pip.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        var isAppActive = true
        let clock = ComposerTestClock()
        let driver = FakeLiveActivityDriver()
        let composer = iPadAppComposer(
            localID: localID,
            localName: "iPad",
            pairingStore: store,
            capture: MinimalComposerCaptureFake(),
            signaling: MinimalComposerSignalingFake(),
            rtcFactory: MinimalComposerRTCFactoryFake(),
            clock: clock,
            alarmScheduler: ComposerTestAlarmScheduler(),
            muteStateStore: InMemoryTestMuteStore(),
            userDefaults: defaults,
            floatingControlFactory: {
                FloatingControlController(
                    isSupported: AVPictureInPictureController.isPictureInPictureSupported(),
                    nowNs: { clock.nowNs() }
                )
            },
            isApplicationActive: { isAppActive },
            installSystemMonitors: true,
            startRefreshTimer: false,
            liveActivityDriver: driver,
            initialPeerForTesting: peer
        )
        defer { composer.shutdown() }

        composer.start()
        let started = await waitUntilMain { composer.liveActivityManager.currentActivityID != nil }
        XCTAssertTrue(started)
        let initialActID = try XCTUnwrap(composer.liveActivityManager.currentActivityID)
        let epochSessionID = try XCTUnwrap(composer.liveActivityManager.currentSessionID)

        // Enable Floating Control and attach real hostView to a visible UIWindow with non-zero frame.
        composer.floatingControlEnabled = true
        let realController = try XCTUnwrap(composer.floatingControl)

        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.makeKeyAndVisible()
        let hostView = realController.hostView
        hostView.frame = CGRect(x: 16, y: 120, width: 140, height: 48)
        window.addSubview(hostView)
        hostView.setNeedsLayout()
        hostView.layoutIfNeeded()
        window.layoutIfNeeded()
        defer {
            realController.closeFloatingWindow()
            composer.floatingControlEnabled = false
            hostView.removeFromSuperview()
            window.isHidden = true
        }

        let pipCreated = await waitUntilMain(timeoutSeconds: 15.0) {
            realController.pipControllerForTesting != nil
        }
        XCTAssertTrue(pipCreated, "Real AVPictureInPictureController must be created when hostView is laid out")

        // Require real PiP readiness (`isPictureInPicturePossible == true`), or skip
        // explicitly with a recorded environmental reason — never silently pass unready!
        let becamePossible = await waitUntilMain(timeoutSeconds: 15.0) {
            realController.isPictureInPicturePossible
        }
        guard becamePossible else {
            throw XCTSkip(
                "Real AVPictureInPictureController did not report isPictureInPicturePossible == true within 15 s in this environment (windowStatus=\(realController.windowStatus), callbacks=\(composer.floatingCallbackLog.map(\.kind)))"
            )
        }

        await composer.liveActivityManager.flushPendingOperations()
        XCTAssertEqual(driver.displayedState(for: initialActID)?.showFloatingWindowButton, true)

        // Move to background via production UIApplication notification and force activity
        // replacement on foreground return (system `.ended` while backgrounded).
        isAppActive = false
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        let enteredBackground = await waitUntilMain(timeoutSeconds: 15.0) {
            !composer.liveActivityManager.isAppForeground
        }
        XCTAssertTrue(enteredBackground)

        driver.simulateSystemState(id: initialActID, state: .ended)
        await composer.liveActivityManager.flushPendingOperations()
        XCTAssertNil(composer.liveActivityManager.currentActivityID, "System .ended while backgrounded must wait for genuine foreground return")
        XCTAssertEqual(driver.requestHistory.count, 1)

        // Exercise the REAL AppIntent & LiveActivityIntentBridge while backgrounded with the
        // epoch-scoped sessionID from the ended activity.
        _ = try await OpenFloatingWindowLiveActivityIntent(sessionID: epochSessionID).perform()
        XCTAssertEqual(composer.liveActivityManager.metrics.intentAcceptedCount, 1)
        XCTAssertTrue(composer.pendingFloatingWindowOpen, "While backgrounded, intent must queue pending floating-window open")

        // Return to foreground via production UIApplication notifications so SenderLifecycleMonitor
        // drives BOTH activity replacement AND the production foreground drain automatically.
        isAppActive = true
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)

        // Wait for BOTH activity replacement AND real AVKit startup (`didStart` + `.open` or failure).
        let replaced = await waitUntilMain(timeoutSeconds: 15.0) {
            composer.liveActivityManager.currentActivityID != nil
        }
        XCTAssertTrue(replaced, "Genuine foreground return must recreate the ended Live Activity")
        await composer.liveActivityManager.flushPendingOperations()

        let replacementActID = try XCTUnwrap(composer.liveActivityManager.currentActivityID)
        XCTAssertNotEqual(replacementActID, initialActID, "Activity replacement must produce a new activity ID")
        XCTAssertEqual(composer.liveActivityManager.currentSessionID, epochSessionID, "Capture-epoch sessionID must be preserved across replacement")
        XCTAssertEqual(driver.requestHistory.last?.id, replacementActID)
        XCTAssertEqual(driver.requestHistory.last?.attributes.sessionID, epochSessionID)
        XCTAssertEqual(composer.liveActivityManager.metrics.renewCount, 1)

        let startSettled = await waitUntilMain(timeoutSeconds: 15.0) {
            (realController.windowStatus == .open && composer.floatingCallbackLog.contains(where: { $0.kind.hasPrefix("didStart") }))
                || composer.floatingCallbackLog.contains(where: { $0.kind.hasPrefix("failedToStart") })
        }
        XCTAssertTrue(
            startSettled,
            "Real AVPictureInPictureController must settle to didStart + .open (pending=\(composer.pendingFloatingWindowOpen), windowStatus=\(realController.windowStatus), possible=\(realController.isPictureInPicturePossible), callbacks=\(composer.floatingCallbackLog.map(\.kind)))"
        )
        XCTAssertFalse(
            composer.pendingFloatingWindowOpen,
            "Production didBecomeActive drain must consume pending floating-window request"
        )
        XCTAssertFalse(
            composer.floatingCallbackLog.contains(where: { $0.kind.hasPrefix("failedToStart") }),
            "Real AVPictureInPictureController must not fail to start (callbacks=\(composer.floatingCallbackLog.map(\.kind)))"
        )
        XCTAssertTrue(
            composer.floatingCallbackLog.contains(where: { $0.kind.hasPrefix("didStart") }),
            "Real AVPictureInPictureController must deliver didStart (callbacks=\(composer.floatingCallbackLog.map(\.kind)))"
        )
        XCTAssertEqual(
            realController.windowStatus,
            .open,
            "Real FloatingControlController must reach strictly .open, not .suspended or .starting (got \(realController.windowStatus))"
        )
        XCTAssertTrue(realController.isWindowActivelyVisible)

        // Turning option OFF closes/clears cleanly and hides the island button.
        composer.floatingControlEnabled = false
        await composer.liveActivityManager.flushPendingOperations()
        XCTAssertFalse(composer.pendingFloatingWindowOpen)
        XCTAssertFalse(composer.isFloatingWindowButtonAvailable)
    }

    func testComposerShutdownDrainsRunnerStopAssertionCleanly() async throws {
        let localID = DeviceID(bytes: Array(UInt8(0x01)...UInt8(0x10)))!
        let macID = DeviceID(bytes: Array(UInt8(0x21)...UInt8(0x30)))!
        let peer = PeerRecord(
            id: macID,
            revision: UUID(),
            name: "Mac Studio",
            key: Data(repeating: 0xCC, count: 32),
            endpoint: "100.64.10.1:47611"
        )!
        let store = InMemoryPairingStore()
        try store.replaceLocal(peer)

        let suite = "do.claude.skymic.la-shut.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let clock = ComposerTestClock()
        let asserter = FakeBackgroundExecutionAsserter()
        let driver = FakeLiveActivityDriver()
        let composer = iPadAppComposer(
            localID: localID,
            localName: "iPhone",
            pairingStore: store,
            capture: MinimalComposerCaptureFake(),
            signaling: MinimalComposerSignalingFake(),
            rtcFactory: MinimalComposerRTCFactoryFake(),
            clock: clock,
            alarmScheduler: ComposerTestAlarmScheduler(),
            muteStateStore: InMemoryTestMuteStore(),
            userDefaults: defaults,
            isApplicationActive: { true },
            startRefreshTimer: false,
            backgroundExecutionAsserter: asserter,
            liveActivityDriver: driver,
            initialPeerForTesting: peer
        )

        composer.start()
        let started = await waitUntilMain { composer.liveActivityManager.currentActivityID != nil }
        XCTAssertTrue(started)

        // `composer.shutdown()` must shut down `runner` (acquiring stop assertion before
        // capture.stop()) BEFORE `liveActivityManager.shutdown()` claims & drains all assertions!
        composer.shutdown()
        await composer.liveActivityManager.flushPendingOperations()

        XCTAssertGreaterThanOrEqual(asserter.beginCount, 1, "Runner shutdown must acquire stop assertion before capture.stop()")
        XCTAssertEqual(asserter.activeCount, 0, "Zero background assertions may remain active after composer.shutdown()")
        XCTAssertEqual(asserter.beginCount, asserter.endCount)
    }

    func testMacOutputUnavailableUsesNeutralWordingNeverHardcodingBlackHole() {
        let state = LiveActivityManager.makeContentState(
            from: SenderStateCatalog.connectedMacOutputUnavailable,
            confirmedCaptureMuted: false,
            levelBars: MicLinkActivityAttributes.ContentState.flatBars
        )
        XCTAssertEqual(state.micState, .waiting)
        XCTAssertEqual(state.statusTitle, "Mac Output Unavailable")
        XCTAssertEqual(state.connectionStatus, "Check your Mac's audio device")
        XCTAssertFalse(state.connectionStatus.localizedCaseInsensitiveContains("blackhole"))
        XCTAssertFalse(state.statusTitle.localizedCaseInsensitiveContains("blackhole"))
    }
}
