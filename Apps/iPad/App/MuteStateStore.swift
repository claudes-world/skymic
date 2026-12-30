// SPDX-License-Identifier: MIT
import Foundation

/// Persisted mute preference and any outstanding two-tap unmute requirement saved together
/// across Stop and app restart.
/// Arming state (`TAP AGAIN TO UNMUTE`) is never persisted.
public struct PersistedMuteState: Equatable, Sendable {
    public let muted: Bool
    public let requiresTwoTapUnmute: Bool

    public init(muted: Bool, requiresTwoTapUnmute: Bool) {
        self.muted = muted
        self.requiresTwoTapUnmute = requiresTwoTapUnmute
    }
}

/// Persistence contract for `muted` and `requiresTwoTapUnmute` saved together by the
/// serialized capture/runner owner (never on the real-time audio thread).
public protocol MuteStatePersisting: AnyObject, Sendable {
    func load() -> PersistedMuteState
    func save(muted: Bool, requiresTwoTapUnmute: Bool)
}

/// Persists `muted` and `requiresTwoTapUnmute` together in `UserDefaults` so both survive
/// Stop and app restart. Stores only two booleans; never logs or writes audio or secrets.
public final class MuteStateStore: MuteStatePersisting, @unchecked Sendable {
    private let userDefaults: UserDefaults
    private let muteStateKey = "do.claude.skymic.muteState"
    private let mutedPreferenceKey = "do.claude.skymic.muted"

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    public func load() -> PersistedMuteState {
        if let dict = userDefaults.dictionary(forKey: muteStateKey),
           let muted = dict["muted"] as? Bool,
           let requiresTwoTapUnmute = dict["requiresTwoTapUnmute"] as? Bool
        {
            return PersistedMuteState(
                muted: muted,
                requiresTwoTapUnmute: requiresTwoTapUnmute
            )
        }
        return PersistedMuteState(
            muted: userDefaults.bool(forKey: mutedPreferenceKey),
            requiresTwoTapUnmute: false
        )
    }

    public func save(muted: Bool, requiresTwoTapUnmute: Bool) {
        let payload: [String: Bool] = [
            "muted": muted,
            "requiresTwoTapUnmute": requiresTwoTapUnmute,
        ]
        userDefaults.set(payload, forKey: muteStateKey)
        userDefaults.set(muted, forKey: mutedPreferenceKey)
    }
}
