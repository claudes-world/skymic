// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

/// Short explanation shown before macOS prompts for microphone access.
/// BlackHole 2ch exposes both output and input streams, so macOS checks microphone permission
/// when opening the device even though SkyMic only plays audio into it.
public struct MicrophonePermissionView: View {
    public let outputDeviceName: String
    public let actions: MacReceiverActions

    public init(outputDeviceName: String = "SkyMic", actions: MacReceiverActions = .noop) {
        self.outputDeviceName = outputDeviceName
        self.actions = actions
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.accentColor.opacity(0.14))
                        .frame(width: 40, height: 40)
                    Image(systemName: "mic.circle.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Microphone Access for \(outputDeviceName)")
                        .font(.system(size: 15, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text("macOS will ask for microphone access next.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 9) {
                Text("SkyMic only plays your iPhone or iPad's audio into \(outputDeviceName) and never listens to or records your Mac's microphone.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                Text("Because \(outputDeviceName) also includes a virtual input, macOS checks microphone permission before SkyMic can open the device.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.green)
                    .padding(.top, 1)
                Text("Your Mac's default input and output audio devices are never changed.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(nsColor: .quaternarySystemFill))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(.separator, lineWidth: 0.75)
            )

            HStack {
                Button("Not Now") {
                    actions.onDismissPermissionPrompt()
                }
                .buttonStyle(.bordered)

                Spacer()

                Button("Continue") {
                    actions.onRequestMicrophoneAccess()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.top, 2)
        }
        .padding(18)
        .frame(width: 376)
        .background(.windowBackground)
    }
}
