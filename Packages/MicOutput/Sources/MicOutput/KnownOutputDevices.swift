// SPDX-License-Identifier: MIT
import Foundation

/// Known virtual loopback audio output device supported by the Mac receiver.
public struct KnownOutputDevice: Equatable, Sendable {
    public let uid: String
    public let displayName: String

    public init(uid: String, displayName: String) {
        self.uid = uid
        self.displayName = displayName
    }
}

/// Ordered list of known loopback output device UIDs.
/// SkyMic's bundled driver is always preferred; upstream BlackHole 2ch is the fallback.
public enum KnownOutputDevices {
    public static let skyMic = KnownOutputDevice(
        uid: "do.claude.skymic_UID",
        displayName: "SkyMic"
    )
    public static let blackHole2ch = KnownOutputDevice(
        uid: "BlackHole2ch_UID",
        displayName: "BlackHole 2ch"
    )

    public static let ordered: [KnownOutputDevice] = [skyMic, blackHole2ch]
    public static let orderedUIDs: [String] = ordered.map(\.uid)
    public static let defaultDisplayName: String = skyMic.displayName

    public static func device(forUID uid: String?) -> KnownOutputDevice? {
        guard let uid else { return nil }
        return ordered.first { $0.uid == uid }
    }

    public static func displayName(forUID uid: String?) -> String? {
        device(forUID: uid)?.displayName
    }

    /// Single capability-aware predicate shared by `BlackHoleOutput`, `CoreAudioOutputBackend`,
    /// and the Mac app's idle output-device presence watcher.
    internal static func isUsable(_ descriptor: AudioDeviceDescriptor) -> Bool {
        descriptor.isAlive
            && descriptor.outputChannels >= 2
            && descriptor.sampleRate > 0
            && descriptor.streamFormatValid
    }

    /// Returns the highest-priority usable output device from `descriptors` matching `orderedUIDs`,
    /// or `nil` when no matching descriptor currently satisfies capability requirements.
    internal static func selectPreferredUsable(
        from descriptors: [AudioDeviceDescriptor],
        orderedUIDs: [String]
    ) -> AudioDeviceDescriptor? {
        for uid in orderedUIDs {
            guard let match = descriptors.first(where: { $0.uid == uid }) else {
                continue
            }
            if isUsable(match) {
                return match
            }
        }
        return nil
    }

    /// Selects the highest-priority alive, valid output device from `descriptors` matching `orderedUIDs`.
    /// Falls back to the first matching present descriptor (even if dead/invalid) ONLY when no
    /// matching descriptor is usable, so `BlackHoleOutput` can still distinguish an unhealthy device
    /// from complete absence.
    internal static func selectPreferred(
        from descriptors: [AudioDeviceDescriptor],
        orderedUIDs: [String]
    ) -> AudioDeviceDescriptor? {
        if let usable = selectPreferredUsable(from: descriptors, orderedUIDs: orderedUIDs) {
            return usable
        }
        for uid in orderedUIDs {
            if let match = descriptors.first(where: { $0.uid == uid }) {
                return match
            }
        }
        return nil
    }

    /// Strictly read-only Core Audio query sharing the exact capability-aware selector used by
    /// `BlackHoleOutput` (`isAlive`, `>= 2` output channels, `sampleRate > 0`, valid stream format).
    /// Never reads or writes default audio devices, never opens an audio unit, and never requests permissions.
    public static func preferredUsableDevice(
        orderedUIDs: [String] = orderedUIDs
    ) -> KnownOutputDevice? {
        let descriptors = CoreAudioOutputBackend.queryDescriptors(orderedUIDs: orderedUIDs)
        guard let chosen = selectPreferredUsable(from: descriptors, orderedUIDs: orderedUIDs) else {
            return nil
        }
        return device(forUID: chosen.uid)
    }
}
