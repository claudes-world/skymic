// SPDX-License-Identifier: MIT

import Foundation
import UserNotifications

protocol NotificationDelivering: AnyObject {
    func requestAuthorizationIfNeeded()
    func notifyNeedsForeground(completion: (@Sendable () -> Void)?)
    func notifyNeedsUserStart(completion: (@Sendable () -> Void)?)
    func clearNeedsForegroundNotification()
}

/// Delivers local notifications when the microphone cannot resume in the background.
final class NotificationNotifier: NotificationDelivering {
    static let needsForegroundIdentifier = "do.claude.skymic.needsForeground"
    static let needsUserStartIdentifier = "do.claude.skymic.needsUserStart"

    private let center: UNUserNotificationCenter

    init(center: UNUserNotificationCenter = .current()) {
        self.center = center
    }

    func requestAuthorizationIfNeeded() {
        center.getNotificationSettings { [weak self] settings in
            guard let self, settings.authorizationStatus == .notDetermined else { return }
            self.center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    func notifyNeedsForeground(completion: (@Sendable () -> Void)? = nil) {
        let content = UNMutableNotificationContent()
        content.title = "SkyMic"
        content.body = "Microphone paused. Open the app to resume."
        content.sound = .default
        content.interruptionLevel = .active

        let request = UNNotificationRequest(
            identifier: Self.needsForegroundIdentifier,
            content: content,
            trigger: nil
        )
        center.add(request) { _ in
            completion?()
        }
    }

    func notifyNeedsUserStart(completion: (@Sendable () -> Void)? = nil) {
        let content = UNMutableNotificationContent()
        content.title = "SkyMic"
        content.body = "Audio service restarted. Open SkyMic and tap Start to resume."
        content.sound = .default
        content.interruptionLevel = .active

        let request = UNNotificationRequest(
            identifier: Self.needsUserStartIdentifier,
            content: content,
            trigger: nil
        )
        center.add(request) { _ in
            completion?()
        }
    }

    func clearNeedsForegroundNotification() {
        let identifiers = [Self.needsForegroundIdentifier, Self.needsUserStartIdentifier]
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }
}
