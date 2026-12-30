// SPDX-License-Identifier: MIT
import ActivityKit
import Foundation

/// Normalized lifecycle state of a system Live Activity.
public enum LiveActivitySystemState: Equatable, Sendable {
    case active
    case stale
    case ended
    case dismissed
    case pending
}

/// Dismissal policy when ending a Live Activity.
public enum LiveActivityDismissalPolicy: Equatable, Sendable {
    case immediate
    case systemDefault

    var activityKitPolicy: ActivityUIDismissalPolicy {
        switch self {
        case .immediate:
            return .immediate
        case .systemDefault:
            return .default
        }
    }
}

/// Lightweight handle describing one ActivityKit activity instance.
public struct LiveActivityHandle: Equatable, Sendable {
    public let id: String
    public let sessionID: UUID
    public let systemState: LiveActivitySystemState

    public init(id: String, sessionID: UUID, systemState: LiveActivitySystemState) {
        self.id = id
        self.sessionID = sessionID
        self.systemState = systemState
    }
}

/// Injectable ActivityKit transport allowing deterministic unit testing of `LiveActivityManager`
/// (start, stop, foreground renewal, leftover activity cleanup on restart, and intent races).
@MainActor
public protocol LiveActivityDriving: AnyObject {
    var areActivitiesEnabled: Bool { get }
    func existingActivities() -> [LiveActivityHandle]
    func requestActivity(
        attributes: MicLinkActivityAttributes,
        state: MicLinkActivityAttributes.ContentState,
        staleDate: Date?
    ) throws -> LiveActivityHandle
    func updateActivity(
        id: String,
        state: MicLinkActivityAttributes.ContentState,
        staleDate: Date?
    ) async
    func endActivity(
        id: String,
        finalState: MicLinkActivityAttributes.ContentState?,
        dismissalPolicy: LiveActivityDismissalPolicy
    ) async
    /// Starts observing ActivityKit state transitions (`.active`, `.stale`, `.ended`, `.dismissed`)
    /// for `id`, returning a cancellation closure.
    func observeActivityState(
        id: String,
        onStateChange: @escaping @MainActor (LiveActivitySystemState) -> Void
    ) -> (@MainActor () -> Void)?
}

/// Production `LiveActivityDriving` backed directly by `ActivityKit.Activity<MicLinkActivityAttributes>`.
@MainActor
public final class ProductionLiveActivityDriver: LiveActivityDriving {
    public init() {}

    public var areActivitiesEnabled: Bool {
        ActivityAuthorizationInfo().areActivitiesEnabled
    }

    public func existingActivities() -> [LiveActivityHandle] {
        Activity<MicLinkActivityAttributes>.activities.map { activity in
            LiveActivityHandle(
                id: activity.id,
                sessionID: activity.attributes.sessionID,
                systemState: Self.mapState(activity.activityState)
            )
        }
    }

    public func requestActivity(
        attributes: MicLinkActivityAttributes,
        state: MicLinkActivityAttributes.ContentState,
        staleDate: Date?
    ) throws -> LiveActivityHandle {
        let content = ActivityContent(state: state, staleDate: staleDate)
        let activity = try Activity<MicLinkActivityAttributes>.request(
            attributes: attributes,
            content: content,
            pushType: nil
        )
        return LiveActivityHandle(
            id: activity.id,
            sessionID: activity.attributes.sessionID,
            systemState: Self.mapState(activity.activityState)
        )
    }

    public func updateActivity(
        id: String,
        state: MicLinkActivityAttributes.ContentState,
        staleDate: Date?
    ) async {
        guard let activity = Activity<MicLinkActivityAttributes>.activities.first(where: { $0.id == id }) else {
            return
        }
        let content = ActivityContent(state: state, staleDate: staleDate)
        await activity.update(content)
    }

    public func endActivity(
        id: String,
        finalState: MicLinkActivityAttributes.ContentState?,
        dismissalPolicy: LiveActivityDismissalPolicy
    ) async {
        guard let activity = Activity<MicLinkActivityAttributes>.activities.first(where: { $0.id == id }) else {
            return
        }
        let content = finalState.map { ActivityContent(state: $0, staleDate: nil) }
        await activity.end(content, dismissalPolicy: dismissalPolicy.activityKitPolicy)
    }

    public func observeActivityState(
        id: String,
        onStateChange: @escaping @MainActor (LiveActivitySystemState) -> Void
    ) -> (@MainActor () -> Void)? {
        guard let activity = Activity<MicLinkActivityAttributes>.activities.first(where: { $0.id == id }) else {
            return nil
        }
        let task = Task { @MainActor in
            for await nextState in activity.activityStateUpdates {
                if Task.isCancelled { break }
                onStateChange(Self.mapState(nextState))
            }
        }
        return {
            task.cancel()
        }
    }

    private static func mapState(_ state: ActivityState) -> LiveActivitySystemState {
        switch state {
        case .active:
            return .active
        case .stale:
            return .stale
        case .ended:
            return .ended
        case .dismissed:
            return .dismissed
        case .pending:
            return .pending
        @unknown default:
            return .active
        }
    }
}
