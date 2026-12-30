// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// About window displaying open, generous credits for the open-source projects behind SkyMic,
/// including Existential Audio's BlackHole (repo + donation page), Sill, Remote Microphone,
/// and WebRTC.
public struct AboutSkyMicView: View {
    public static let blackHoleCreditSentence =
        "The SkyMic audio driver is built from BlackHole by Existential Audio."
    public static let deviceRenameSentence =
        "Only the virtual audio device itself has its own name, because BlackHole's license asks custom builds not to use the BlackHole name or branding."
    public static let upstreamPatchesSentence =
        "Any fixes we make to BlackHole's code are kept as separate patches that can be offered upstream."

    public static let blackHoleURL = URL(string: "https://github.com/ExistentialAudio/BlackHole")!
    public static let existentialAudioDonateURL = URL(string: "https://github.com/sponsors/ExistentialAudio")!
    public static let sillURL = URL(string: "https://github.com/Saffsanity/sill")!
    public static let remoteMicrophoneURL = URL(string: "https://github.com/wherexml/remote-microphone")!
    public static let webRTCURL = URL(string: "https://webrtc.org/")!
    public static let liveKitWebRTCURL = URL(string: "https://github.com/livekit/webrtc-xcframework")!

    public let appVersion: String
    public let buildNumber: String?
    public let onClose: (() -> Void)?

    public init(
        appVersion: String? = nil,
        buildNumber: String? = nil,
        onClose: (() -> Void)? = nil
    ) {
        let info = Bundle.main.infoDictionary
        self.appVersion = appVersion
            ?? (info?["CFBundleShortVersionString"] as? String)
            ?? "0.4.0"
        self.buildNumber = buildNumber
            ?? (info?["CFBundleVersion"] as? String)
        self.onClose = onClose
    }

    private var versionLabel: String {
        if let buildNumber, !buildNumber.isEmpty {
            return "Version \(appVersion) (\(buildNumber))"
        }
        return "Version \(appVersion)"
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerSection
            blackHoleCreditCard
            thanksCard
            footerSection
        }
        .padding(18)
        .frame(width: 448)
        .background(.windowBackground)
    }

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.accentColor.opacity(0.14))
                    .frame(width: 44, height: 44)
                Image(systemName: "mic.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("SkyMic")
                    .font(.system(size: 16, weight: .semibold))
                Text("\(versionLabel) · GNU General Public License v3.0 (GPL-3.0-only)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var blackHoleCreditCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(Self.blackHoleCreditSentence)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            Text(Self.deviceRenameSentence)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text(Self.upstreamPatchesSentence)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 14) {
                Link("BlackHole on GitHub", destination: Self.blackHoleURL)
                    .font(.system(size: 11.5, weight: .medium))
                Link("Donate to Existential Audio", destination: Self.existentialAudioDonateURL)
                    .font(.system(size: 11.5, weight: .medium))
            }
            .padding(.top, 2)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .quaternarySystemFill))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(.separator, lineWidth: 0.75)
        )
    }

    private var thanksCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("With Thanks To")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.secondary)

            creditRow(
                name: "Sill",
                url: Self.sillURL,
                detail: "iPad microphone capture and restart recovery (Apache-2.0)"
            )
            creditRow(
                name: "Remote Microphone",
                url: Self.remoteMicrophoneURL,
                detail: "Background audio session and loopback approach (MIT)"
            )
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Link("WebRTC", destination: Self.webRTCURL)
                    .font(.system(size: 12, weight: .medium))
                Text("via")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Link("LiveKit WebRTC", destination: Self.liveKitWebRTCURL)
                    .font(.system(size: 12, weight: .medium))
                Text("— encrypted Opus transport (BSD-3-Clause)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .quaternarySystemFill))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(.separator, lineWidth: 0.75)
        )
    }

    private func creditRow(name: String, url: URL, detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Link(name, destination: url)
                .font(.system(size: 12, weight: .medium))
            Text("— \(detail)")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var footerSection: some View {
        HStack {
            Text("Copyright © 2026 Claude's World")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
            if let onClose {
                Button("Close") {
                    onClose()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }
}
