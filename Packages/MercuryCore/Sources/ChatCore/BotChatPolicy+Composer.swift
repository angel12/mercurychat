import Foundation
import MercuryKit

/// The canonical Bot Chat is a forever-chat: `/new` (or `/reset`) would fork
/// the relationship into a scratch session — the one thing Bot Mode promises
/// never happens. Those commands (and an explicit `/compact`) run REAL
/// compression via the `session.compress` RPC instead — `prompt.submit`
/// treats slash text as an ordinary message, so rewriting the string alone
/// would only send "/compact" to the model.
extension BotChatPolicy {
    /// True when `text` must run compression instead of being submitted as a
    /// prompt inside a canonical Bot Chat. Only the leading command token
    /// matters — arguments (e.g. `/new some title`) don't rescue a fork.
    public static func isCompactCommand(_ text: String) -> Bool {
        guard let command = SlashCommand(text) else { return false }
        return isCompactCommand(command)
    }

    public static func isCompactCommand(_ command: SlashCommand) -> Bool {
        switch command.name {
        case "new", "reset", "compact":
            return true
        default:
            return false
        }
    }
}
