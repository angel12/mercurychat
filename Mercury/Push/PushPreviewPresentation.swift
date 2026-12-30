import Foundation
import MercuryKit

/// The notification categories and actions of Mercury Push. Only the notification service extension
/// picks one, after it decrypts the preview, so a generic notification never has buttons.
enum PushNotificationCategory: String, CaseIterable {
    /// Approve once and Deny.
    case approval = "push-approval"
    /// Deny only: the command isn't all on screen.
    case approvalDenyOnly = "push-approval-deny"
    case reply = "push-reply"

    static let approveActionID = "push-approve-once"
    static let denyActionID = "push-deny"
    static let replyActionID = "push-reply-text"
}

/// How a decrypted preview reads as a notification. Shared by the app and its extension.
struct PushPreviewPresentation: Equatable {
    var title: String
    var subtitle: String?
    var body: String
    var category: PushNotificationCategory?

    /// `showsPreviews` false: the user hides notification content, so nothing may be approved from it.
    init(_ preview: PushPreview, kind: PushPayload.Kind, showsPreviews: Bool) {
        switch preview {
        case .approval(let approval):
            title = approval.sessionTitle ?? "Hermes"
            body = [approval.command, approval.detail].filter { !$0.isEmpty }.joined(separator: "\n\n")
            let readable = approval.canApprove && Self.isEasyToRead(approval.command)
            subtitle = readable || !approval.canDeny
                ? "Needs your approval" : "Needs your approval. Open Mercury to read all of it."
            if showsPreviews, approval.canDeny { category = readable ? .approval : .approvalDenyOnly }
        case .message(let message):
            title = message.sessionTitle ?? "Hermes"
            body = message.text
            if kind == .responseReady, message.sessionID != nil { category = .reply }
        }
    }

    /// False for a command laid out so that part of it is easy to miss: many lines, or text pushed
    /// out of view by a run of spaces.
    static func isEasyToRead(_ command: String) -> Bool {
        command.split(separator: "\n", omittingEmptySubsequences: false).count <= 12
            && !command.contains(String(repeating: " ", count: 24)) && !command.contains("\t\t\t\t")
    }
}

/// The preview keys shared with the notification service extension.
enum PushPreviewKeys {
    /// Both targets' Info.plist name the keychain group with the team prefix Xcode fills in.
    static func store(bundle: Bundle = .main) -> PushPreviewKeyStore? {
        guard let group = bundle.object(forInfoDictionaryKey: "MercuryPushKeychainGroup") as? String,
            !group.isEmpty
        else { return nil }
        return PushPreviewKeyStore(service: "com.mercury.push.previews", accessGroup: group)
    }
}
