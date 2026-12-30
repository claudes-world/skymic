// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

/// AppKit termination delegate ensuring one definitive shutdown completes output/listener cleanup
/// before replying to macOS application termination.
@MainActor
final class MicLinkMacAppDelegate: NSObject, NSApplicationDelegate {
    static weak var activeComposer: MacAppComposer?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let composer = Self.activeComposer else {
            return .terminateNow
        }
        let finishedNow = composer.beginDefinitiveShutdown {
            sender.reply(toApplicationShouldTerminate: true)
        }
        return finishedNow ? .terminateNow : .terminateLater
    }
}

@main
struct MicLinkMacApp: App {
    @NSApplicationDelegateAdaptor(MicLinkMacAppDelegate.self) private var appDelegate
    @State private var composer: MacAppComposer
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    private static let pairingWindowID = "pairing"
    private static let permissionWindowID = "microphone-permission"
    private static let diagnosticsWindowID = "diagnostics"
    private static let aboutWindowID = "about"

    init() {
        let comp = MacAppComposer()
        _composer = State(initialValue: comp)
        MicLinkMacAppDelegate.activeComposer = comp
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopoverView(
                model: composer.model,
                actions: composer.popoverActions(
                    openPairingWindow: { openWindow(id: Self.pairingWindowID) },
                    openPermissionWindow: { openWindow(id: Self.permissionWindowID) },
                    openDiagnosticsWindow: { openWindow(id: Self.diagnosticsWindowID) },
                    openAboutWindow: { openWindow(id: Self.aboutWindowID) }
                )
            )
            .onAppear {
                composer.setSystemMenuBarPopoverVisible(true)
            }
            .onDisappear {
                composer.setSystemMenuBarPopoverVisible(false)
            }
        } label: {
            MenuBarIconView(
                state: composer.model.iconState,
                accessibilityLabelOverride: composer.model.menuBarAccessibilityLabel
            )
            .onAppear {
                composer.registerWindowHandlers(
                    openPairingWindow: { openWindow(id: Self.pairingWindowID) },
                    dismissPairingWindow: { dismissWindow(id: Self.pairingWindowID) },
                    openPermissionWindow: { openWindow(id: Self.permissionWindowID) },
                    openDiagnosticsWindow: { openWindow(id: Self.diagnosticsWindowID) },
                    openAboutWindow: { openWindow(id: Self.aboutWindowID) }
                )
            }
        }
        .menuBarExtraStyle(.window)

        Window("Pair iPad or iPhone", id: Self.pairingWindowID) {
            PairingSheetView(
                model: composer.pairingSheet,
                outputDeviceName: composer.model.outputDeviceName,
                actions: composer.pairingSheetActions(
                    closeWindow: { dismissWindow(id: Self.pairingWindowID) }
                )
            )
            .background(
                PairingWindowCloseObserver(
                    onWindowAttach: { window in
                        composer.attachPairingWindow(window)
                    },
                    onWindowClose: {
                        composer.closePairing()
                    }
                )
            )
            .onChange(of: composer.pairingWindowDismissToken) { _, _ in
                guard composer.shouldDismissPairingWindowOnTokenChange else { return }
                dismissWindow(id: Self.pairingWindowID)
            }
            .onDisappear {
                composer.closePairing()
            }
        }
        .windowResizability(.contentSize)

        Window("Microphone Access", id: Self.permissionWindowID) {
            MicrophonePermissionView(
                outputDeviceName: composer.model.outputDeviceName,
                actions: composer.permissionSheetActions(
                    closeWindow: { dismissWindow(id: Self.permissionWindowID) }
                )
            )
        }
        .windowResizability(.contentSize)

        Window("SkyMic Diagnostics", id: Self.diagnosticsWindowID) {
            ReceiverDiagnosticsView(
                text: composer.diagnosticsText,
                onRefresh: { composer.refreshDiagnosticsText() },
                onClose: { dismissWindow(id: Self.diagnosticsWindowID) }
            )
        }

        Window("About SkyMic", id: Self.aboutWindowID) {
            AboutSkyMicView(
                onClose: { dismissWindow(id: Self.aboutWindowID) }
            )
        }
        .windowResizability(.contentSize)
    }
}

/// Observes `NSWindow.willCloseNotification` for the hosting SwiftUI Window so closing via the
/// title-bar button or Cmd+W routes through the exact same idempotent pairing cancellation path.
private struct PairingWindowCloseObserver: NSViewRepresentable {
    let onWindowAttach: @MainActor (NSWindow?) -> Void
    let onWindowClose: @MainActor () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onWindowAttach: onWindowAttach, onWindowClose: onWindowClose)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view, weak coord = context.coordinator] in
            coord?.attach(to: view?.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onWindowAttach = onWindowAttach
        context.coordinator.onWindowClose = onWindowClose
        DispatchQueue.main.async { [weak nsView, weak coord = context.coordinator] in
            coord?.attach(to: nsView?.window)
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var onWindowAttach: @MainActor (NSWindow?) -> Void
        var onWindowClose: @MainActor () -> Void
        private weak var observedWindow: NSWindow?
        private nonisolated(unsafe) var observer: NSObjectProtocol?

        init(
            onWindowAttach: @escaping @MainActor (NSWindow?) -> Void,
            onWindowClose: @escaping @MainActor () -> Void
        ) {
            self.onWindowAttach = onWindowAttach
            self.onWindowClose = onWindowClose
        }

        deinit {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        func attach(to window: NSWindow?) {
            guard window !== observedWindow else { return }
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
            observedWindow = window
            if let window {
                window.identifier = NSUserInterfaceItemIdentifier(MacAppComposer.pairingWindowIdentifier)
            }
            onWindowAttach(window)
            guard let window else { return }
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self, let window, window === self.observedWindow else { return }
                    self.onWindowClose()
                }
            }
        }
    }
}
