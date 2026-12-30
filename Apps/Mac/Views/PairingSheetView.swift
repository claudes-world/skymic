// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

/// Pairing sheet showing the 12-symbol pairing code and the `IPv4:port XXXX-XXXX-XXXX`
/// line to paste on iPad or iPhone.
public struct PairingSheetView: View {
    public let model: PairingSheetModel
    public let outputDeviceName: String
    public let actions: MacReceiverActions

    public init(
        model: PairingSheetModel,
        outputDeviceName: String = "SkyMic",
        actions: MacReceiverActions = .noop
    ) {
        self.model = model
        self.outputDeviceName = outputDeviceName
        self.actions = actions
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            if let replacing = model.replacingDeviceName, !replacing.isEmpty {
                replacementNotice(deviceName: replacing)
            }

            contentSection

            footerButtons
        }
        .padding(18)
        .frame(width: 376)
        .background(.windowBackground)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 11) {
            if case .succeeded(let deviceName) = model.status {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(StatusTone.live.badgeBackground)
                        .frame(width: 36, height: 36)
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(StatusTone.live.foregroundColor)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(deviceName.flatMap { $0.isEmpty ? nil : "Paired with \($0)" } ?? "Device Paired")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Your device is paired over Tailscale. This window will close automatically.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color.accentColor.opacity(0.14))
                        .frame(width: 36, height: 36)
                    Image(systemName: "link")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("Pair iPad or iPhone")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Type the code below or paste the full line into SkyMic on your iPhone or iPad over Tailscale.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func replacementNotice(deviceName: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.orange)
                .padding(.top, 1)

            Text("Pairing a new device replaces \(deviceName) once the new device finishes verification.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(StatusTone.caution.bannerBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(.separator, lineWidth: 0.75)
        )
    }

    @ViewBuilder
    private var contentSection: some View {
        switch model.status {
        case .active(_, let code, _):
            VStack(alignment: .leading, spacing: 11) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Pairing Code")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if let remaining = model.formattedRemainingTime {
                            HStack(spacing: 4) {
                                Image(systemName: "clock")
                                    .font(.system(size: 10))
                                Text("Expires in \(remaining)")
                                    .monospacedDigit()
                            }
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        }
                    }

                    Text(code)
                        .font(.system(size: 24, weight: .semibold, design: .monospaced))
                        .tracking(1.6)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 12)
                        .textSelection(.enabled)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color(nsColor: .quaternarySystemFill))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(.separator, lineWidth: 0.75)
                        )
                }

                if let pasteText = model.pasteText {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Text to Paste")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)

                        HStack(spacing: 8) {
                            Text(pasteText)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)

                            Spacer(minLength: 4)

                            Button {
                                actions.onCopyPairingText(pasteText)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: model.copiedToClipboard ? "checkmark" : "doc.on.doc")
                                        .font(.system(size: 11, weight: .medium))
                                    Text(model.copiedToClipboard ? "Copied" : "Copy")
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .tint(model.copiedToClipboard ? .green : nil)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color(nsColor: .quaternarySystemFill))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(.separator, lineWidth: 0.75)
                        )
                    }
                }
            }

        case .pendingConfirmation:
            statusCard(
                icon: "clock.badge.checkmark",
                title: "Waiting for Confirmation",
                message: "The pairing code was used. Waiting for your iPad or iPhone to finish confirming or connect. Generate a new code to start over.",
                tone: .active
            )

        case .succeeded(let deviceName):
            statusCard(
                icon: "checkmark.circle.fill",
                title: "Pairing Complete",
                message: deviceName.flatMap {
                    $0.isEmpty ? nil : "\($0) is ready to send microphone audio into \(outputDeviceName) whenever you tap Start."
                } ?? "Your iPad or iPhone is ready to send microphone audio into \(outputDeviceName) whenever you tap Start.",
                tone: .live
            )

        case .expired:
            statusCard(
                icon: "clock.badge.exclamationmark",
                title: "Pairing Code Expired",
                message: "Codes remain valid for 10 minutes. Generate a new code to pair your iPad or iPhone.",
                tone: .warning
            )

        case .unavailable(let reason):
            statusCard(
                icon: "network.slash",
                title: "Pairing Unavailable",
                message: reason,
                tone: .critical
            )

        case .failed(let reason):
            statusCard(
                icon: "exclamationmark.triangle.fill",
                title: "Pairing Did Not Complete",
                message: reason,
                tone: .critical
            )
        }
    }

    private func statusCard(icon: String, title: String, message: String, tone: StatusTone) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(tone.foregroundColor)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                Text(message)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(tone.bannerBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(.separator, lineWidth: 0.75)
        )
    }

    private var footerButtons: some View {
        HStack {
            switch model.status {
            case .active:
                Button("New Code") {
                    actions.onRegeneratePairingCode()
                }
                .buttonStyle(.bordered)
                Spacer()
                Button("Done") {
                    actions.onClosePairingSheet()
                }
                .buttonStyle(.borderedProminent)
            case .pendingConfirmation, .expired, .failed:
                Button("Close") {
                    actions.onClosePairingSheet()
                }
                .buttonStyle(.bordered)
                Spacer()
                Button("New Code") {
                    actions.onRegeneratePairingCode()
                }
                .buttonStyle(.borderedProminent)
            case .succeeded:
                Spacer()
                Button("Done") {
                    actions.onClosePairingSheet()
                }
                .buttonStyle(.borderedProminent)
            case .unavailable:
                Spacer()
                Button("Close") {
                    actions.onClosePairingSheet()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.top, 2)
    }
}
