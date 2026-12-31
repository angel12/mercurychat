import Foundation
import MercuryKit
import UserNotifications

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

    init(_ preview: PushPreview, kind: PushPayload.Kind) {
        switch preview {
        case .approval(let approval):
            title = approval.sessionTitle ?? "Hermes"
            let whole = [approval.command, approval.detail].filter { !$0.isEmpty }.joined(separator: "\n\n")
            body = Self.cut(whole)
            // The command must show whole. Hermes' explanation of it may be shortened, not left out.
            let fits = body == whole || approval.command.utf16.count + Self.minExplanation <= Self.maxBody
            let readable = approval.canApprove && fits && Self.isEasyToRead(approval.command)
            subtitle = readable || !approval.canDeny
                ? "Needs your approval" : "Needs your approval. Open Mercury to read all of it."
            if approval.canDeny { category = readable ? .approval : .approvalDenyOnly }
        case .message(let message):
            title = message.sessionTitle ?? "Hermes"
            body = Self.cut(message.text)
            if kind == .responseReady, message.sessionID != nil { category = .reply }
        }
    }

    /// What the user had in front of them. The relay writes the whole alert and can keep the
    /// extension from running, so an answer counts only when this equals the decrypted preview's.
    init(shownIn content: UNNotificationContent) {
        title = content.title
        subtitle = content.subtitle.isEmpty ? nil : content.subtitle
        body = content.body
        category = PushNotificationCategory(rawValue: content.categoryIdentifier)
    }

    /// iOS 27 shows and hands back only this much of a notification's text (UTF-16), and doesn't say
    /// that it cut the rest. Anything longer would also never equal what was `shownIn` it.
    private static let maxBody = 256
    /// The least of a shortened explanation worth showing, with the blank line before it.
    private static let minExplanation = 24

    private static func cut(_ text: String) -> String {
        guard text.utf16.count > maxBody else { return text }
        var end = text.startIndex, length = 1  // the ellipsis
        while end < text.endIndex {
            length += text[end].utf16.count
            guard length <= maxBody else { break }
            end = text.index(after: end)
        }
        return text[..<end] + "…"
    }

    /// False for a command iOS might not show whole or as it is: many lines, text pushed out of view
    /// by a run of spaces, characters that draw nothing or reorder others, or a percent sign, which
    /// iOS may drop from a notification's text.
    static func isEasyToRead(_ command: String) -> Bool {
        command.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count <= 12
            // NSString: String skips a match inside a combined character.
            && (command as NSString).range(
                of: #"%|\s{24,}|\t{4,}|\p{Cf}|[\u2800\u3164\u115F\u1160\uFFA0]"#, options: .regularExpression
            ).location == NSNotFound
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
