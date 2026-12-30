// SPDX-License-Identifier: MIT
import Foundation
import UIKit

/// Observes UIKit application foreground/background transitions for the linked iPad sender.
/// Distinguishes real background entry (`didEnterBackgroundNotification`) from temporary
/// inactivity (`willResignActiveNotification`, e.g., Control Center or system alerts) while
/// preserving the lifecycle rule that marks capture/runner inactive on both resign-active and background.
@MainActor
final class SenderLifecycleMonitor {
    private nonisolated(unsafe) var observers: [NSObjectProtocol] = []

    deinit {
        stop()
    }

    func start(
        onForegroundChange: @escaping @MainActor (Bool) -> Void,
        onDidEnterBackground: (@MainActor () -> Void)? = nil
    ) {
        stop()
        let nc = NotificationCenter.default
        observers.append(
            nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in
                    onForegroundChange(true)
                }
            }
        )
        // App lifecycle: only didBecomeActive marks the app active; willResignActive
        // and didEnterBackground mark it inactive so permission grants while inactive never start early.
        observers.append(
            nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in
                    onForegroundChange(false)
                }
            }
        )
        observers.append(
            nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in
                    onForegroundChange(false)
                    onDidEnterBackground?()
                }
            }
        )
    }

    nonisolated func stop() {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
        observers.removeAll()
    }
}
