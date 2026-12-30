// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore

/// Persists numeric capture diagnostics and user settings so results survive backgrounding
/// and unexpected app termination. Stores only counts, timestamps, route metadata, and states — never audio samples.
final class DiagnosticsStore {
    private let fileURL: URL
    private let userDefaults: UserDefaults
    private let voiceProcessingKey = "do.claude.skymic.voiceProcessing"

    private(set) var lastPersistenceError: String?

    init(fileURL: URL? = nil, userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let directory = appSupport.appendingPathComponent("MicLink", isDirectory: true)
            self.fileURL = directory.appendingPathComponent("capture-results.json")
        }
    }

    @discardableResult
    func saveSnapshot(_ snapshot: CaptureDiagnosticsSnapshot) -> Error? {
        do {
            let directory = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(snapshot)
            try data.write(to: fileURL, options: [.atomic])
            lastPersistenceError = nil
            return nil
        } catch {
            lastPersistenceError = error.localizedDescription
            return error
        }
    }

    func loadSnapshot() -> CaptureDiagnosticsSnapshot? {
        guard let data = try? Data(contentsOf: fileURL) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(CaptureDiagnosticsSnapshot.self, from: data)
    }

    /// Loads the previously persisted snapshot on app launch.
    /// If the previous session ended unexpectedly while capture was active, preserves every recorded
    /// metric through the last checkpoint and marks `endedBySystem = true` so the user can inspect and copy results.
    func loadRestoredSnapshot() -> CaptureDiagnosticsSnapshot? {
        guard var snapshot = loadSnapshot() else {
            return nil
        }
        if snapshot.wasActiveOnSave {
            snapshot.wasActiveOnSave = false
            snapshot.endedBySystem = true
            snapshot.captureState = .off
            if snapshot.muted {
                snapshot.wasMutedDuringSession = true
            }
            snapshot.muted = false
            snapshot.otherAudioPlayingNow = false
            _ = saveSnapshot(snapshot)
        }
        return snapshot
    }

    func loadVoiceProcessing() -> VoiceProcessing {
        guard let raw = userDefaults.string(forKey: voiceProcessingKey),
              let value = VoiceProcessing(rawValue: raw) else {
            return .off
        }
        return value
    }

    func saveVoiceProcessing(_ value: VoiceProcessing) {
        userDefaults.set(value.rawValue, forKey: voiceProcessingKey)
    }
}
