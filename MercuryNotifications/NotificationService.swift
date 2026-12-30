import MercuryKit
import UserNotifications

/// Replaces a Mercury Push notification's generic text with its preview, which only this device can
/// decrypt. Whatever goes wrong, the generic notification is shown as it arrived, without buttons.
final class NotificationService: UNNotificationServiceExtension {
    private let lock = NSLock()
    private var pending: (() -> Void)?

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        nonisolated(unsafe) let deliver = contentHandler
        nonisolated(unsafe) let original = request.content
        lock.withLock { pending = { deliver(original) } }

        guard let payload = PushPayload(userInfo: original.userInfo), let deviceID = payload.deviceID,
            let key = try? PushPreviewKeys.store()?.key(forDeviceID: deviceID),
            let preview = try? payload.preview(using: key),
            let content = original.mutableCopy() as? UNMutableNotificationContent
        else { return finish() }

        nonisolated(unsafe) let updated = content
        UNUserNotificationCenter.current().getNotificationSettings { [self] settings in
            // The user hides notification content everywhere, so it stays generic and has no buttons.
            guard settings.showPreviewsSetting != .never else { return finish() }
            let shown = PushPreviewPresentation(preview, kind: payload.kind)
            updated.title = shown.title
            if let subtitle = shown.subtitle { updated.subtitle = subtitle }
            updated.body = shown.body
            if let category = shown.category { updated.categoryIdentifier = category.rawValue }
            finish { deliver(updated) }
        }
    }

    override func serviceExtensionTimeWillExpire() { finish() }

    /// Delivers once: `content`, or the notification as it arrived.
    private func finish(_ content: (() -> Void)? = nil) {
        let original = lock.withLock {
            defer { pending = nil }
            return pending
        }
        guard let original else { return }
        (content ?? original)()
    }
}
