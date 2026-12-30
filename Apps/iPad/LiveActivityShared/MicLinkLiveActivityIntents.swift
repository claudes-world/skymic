// SPDX-License-Identifier: MIT
import AppIntents
import Foundation
import os

/// Process-local bridge connecting `LiveActivityIntent` executions (which iOS runs inside the
/// main app's process) to `LiveActivityManager` / `iPadAppComposer`.
///
/// In the widget extension process, handlers stay `nil`; in the app process, `iPadAppComposer`
/// installs handlers at startup. Intents for an old capture epoch or when nothing runs are
/// rejected by the registered handler and do nothing.
public final class LiveActivityIntentBridge: @unchecked Sendable {
    public static let shared = LiveActivityIntentBridge()

    private struct Handlers {
        var onSetMuted: (@Sendable (_ sessionID: UUID, _ desiredMuted: Bool, _ expectedMuteOrder: UInt64?) async -> Void)?
        var onOpenFloatingWindow: (@Sendable (_ sessionID: UUID) async -> Void)?
        #if DEBUG
        var onDebugBackgroundPiPTrial: (@Sendable () async -> Void)?
        #endif
    }

    private let lock = OSAllocatedUnfairLock<Handlers>(initialState: Handlers())

    private init() {}

    public func register(
        onSetMuted: (@Sendable (_ sessionID: UUID, _ desiredMuted: Bool, _ expectedMuteOrder: UInt64?) async -> Void)?,
        onOpenFloatingWindow: (@Sendable (_ sessionID: UUID) async -> Void)?
    ) {
        lock.withLock { h in
            h.onSetMuted = onSetMuted
            h.onOpenFloatingWindow = onOpenFloatingWindow
        }
    }

    public func clear() {
        lock.withLock { h in
            h.onSetMuted = nil
            h.onOpenFloatingWindow = nil
            #if DEBUG
            h.onDebugBackgroundPiPTrial = nil
            #endif
        }
    }

    #if DEBUG
    public func registerDebugBackgroundPiPTrial(_ handler: (@Sendable () async -> Void)?) {
        lock.withLock { $0.onDebugBackgroundPiPTrial = handler }
    }

    func performDebugBackgroundPiPTrial() async {
        let handler = lock.withLock { $0.onDebugBackgroundPiPTrial }
        await handler?()
    }
    #endif

    public func performSetMuted(
        sessionID: UUID,
        desiredMuted: Bool,
        expectedMuteOrder: UInt64? = nil
    ) async {
        let handler = lock.withLock { $0.onSetMuted }
        await handler?(sessionID, desiredMuted, expectedMuteOrder)
    }

    public func performOpenFloatingWindow(sessionID: UUID) async {
        let handler = lock.withLock { $0.onOpenFloatingWindow }
        await handler?(sessionID)
    }
}

/// Interactive mute/unmute button intent invoked from Dynamic Island and Lock Screen Live Activities.
///
/// Runs inside the main app process (`LiveActivityIntent`) without bringing the app to foreground.
/// - Carries the capture epoch's `sessionID` (stays stable across activity replacements within the
///   same capture epoch, invalidated on stop / epoch change).
/// - Carries explicit `desiredMuted` so a stale "Mute" tap can never unmute.
/// - For Unmute (`desiredMuted == false`), carries `expectedMuteOrder` from the state the button
///   was drawn from so `SenderEffectRunner` verifies on its queue directly before unmuting that no
///   newer mute occurred.
/// - A Mute (`desiredMuted == true`) never needs a mute order number.
public struct SetMuteLiveActivityIntent: LiveActivityIntent {
    public static var title: LocalizedStringResource = "Set Microphone Mute"
    public static var description = IntentDescription("Mutes or unmutes the active SkyMic capture session.")
    public static var isDiscoverable: Bool = false
    public static var openAppWhenRun: Bool = false

    @Parameter(title: "Session Identifier", default: "")
    public var sessionID: String

    @Parameter(title: "Muted", default: true)
    public var desiredMuted: Bool

    @Parameter(title: "Mute Order", default: "")
    public var expectedMuteOrder: String

    public init() {
        self.sessionID = ""
        self.desiredMuted = true
        self.expectedMuteOrder = ""
    }

    public init(sessionID: UUID, desiredMuted: Bool, expectedMuteOrder: UInt64? = nil) {
        self.sessionID = sessionID.uuidString
        self.desiredMuted = desiredMuted
        self.expectedMuteOrder = desiredMuted ? "" : (expectedMuteOrder.map(String.init) ?? "")
    }

    public func perform() async throws -> some IntentResult {
        guard let uuid = UUID(uuidString: sessionID) else {
            return .result()
        }
        let parsedOrder: UInt64?
        if desiredMuted {
            // A mute never needs a number.
            parsedOrder = nil
        } else {
            // An unmute must carry the mute order number of the state it was drawn from.
            guard let order = UInt64(expectedMuteOrder) else {
                return .result()
            }
            parsedOrder = order
        }
        await LiveActivityIntentBridge.shared.performSetMuted(
            sessionID: uuid,
            desiredMuted: desiredMuted,
            expectedMuteOrder: parsedOrder
        )
        return .result()
    }
}

/// Interactive "Floating window" button intent invoked from the expanded Dynamic Island and Lock Screen.
///
/// Opens SkyMic so the Picture-in-Picture floating window can start immediately in the foreground
/// (`AVPictureInPictureController.startPictureInPicture()` requires the app to be active in foreground).
public struct OpenFloatingWindowLiveActivityIntent: LiveActivityIntent {
    public static var title: LocalizedStringResource = "Open Floating Window"
    public static var description = IntentDescription("Opens the SkyMic floating Picture-in-Picture control window.")
    public static var isDiscoverable: Bool = false
    public static var openAppWhenRun: Bool = true

    @Parameter(title: "Session Identifier", default: "")
    public var sessionID: String

    public init() {
        self.sessionID = ""
    }

    public init(sessionID: UUID) {
        self.sessionID = sessionID.uuidString
    }

    public func perform() async throws -> some IntentResult {
        guard let uuid = UUID(uuidString: sessionID) else {
            return .result()
        }
        await LiveActivityIntentBridge.shared.performOpenFloatingWindow(sessionID: uuid)
        return .result()
    }
}

#if DEBUG
/// Debug-only LiveActivityIntent with `openAppWhenRun = false` used solely to empirically test
/// whether `AVPictureInPictureController.startPictureInPicture()` can succeed from a background
/// Live Activity intent on simulator. Excluded from Release builds.
public struct DebugBackgroundPiPTrialIntent: LiveActivityIntent {
    public static var title: LocalizedStringResource = "PiP Background Trial"
    public static var isDiscoverable: Bool = false
    public static var openAppWhenRun: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        await LiveActivityIntentBridge.shared.performDebugBackgroundPiPTrial()
        return .result()
    }
}
#endif
