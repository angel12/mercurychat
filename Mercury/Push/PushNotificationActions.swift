#if os(iOS) || os(visionOS)
    import Foundation
    import UserNotifications

    /// The buttons and text field on Mercury Push notifications. Each needs the device unlocked, and
    /// none brings the app forward.
    enum PushNotificationActions {
        static let failurePrefix = "push-answer."

        static var categories: Set<UNNotificationCategory> {
            let approve = UNNotificationAction(
                identifier: PushNotificationCategory.approveActionID, title: "Approve once",
                options: [.authenticationRequired])
            let deny = UNNotificationAction(
                identifier: PushNotificationCategory.denyActionID, title: "Deny",
                options: [.authenticationRequired, .destructive])
            let reply = UNTextInputNotificationAction(
                identifier: PushNotificationCategory.replyActionID, title: "Reply",
                options: [.authenticationRequired], textInputButtonTitle: "Send",
                textInputPlaceholder: "Message Hermes")
            return Set(PushNotificationCategory.allCases.map { category in
                let (actions, hidden): ([UNNotificationAction], String) = switch category {
                case .approval: ([approve, deny], "Needs your approval")
                case .approvalDenyOnly: ([deny], "Needs your approval")
                case .reply: ([reply], "Response ready")
                }
                return UNNotificationCategory(
                    identifier: category.rawValue, actions: actions, intentIdentifiers: [],
                    hiddenPreviewsBodyPlaceholder: hidden, options: [])
            })
        }

        /// Nil for a tap on the notification itself, or a dismissal.
        nonisolated static func answer(to response: UNNotificationResponse) -> PushAnswer? {
            switch response.actionIdentifier {
            case PushNotificationCategory.approveActionID: .approve
            case PushNotificationCategory.denyActionID: .deny
            case PushNotificationCategory.replyActionID:
                (response as? UNTextInputNotificationResponse).map { .reply($0.userText) }
            default: nil
            }
        }

        /// The user has moved on by the time an answer fails, so a notification says so. Tapping it
        /// opens the session, like the one it follows.
        static func post(_ failure: PushAnswerFailure, userInfo: [AnyHashable: Any]) async {
            let content = UNMutableNotificationContent()
            content.title = failure.title
            content.body = failure.message
            content.sound = .default
            content.interruptionLevel = .timeSensitive
            content.userInfo = userInfo
            try? await UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: "\(failurePrefix)\(UUID().uuidString)", content: content, trigger: nil))
        }
    }
#endif
