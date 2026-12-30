import Foundation
import MercuryKit

/// Slash commands on a session authority. It refuses the ones that act on the
/// client or on the chat's history (`/undo`, `/stop`, …) and expects each app
/// to run them itself, so the composer runs the useful ones and offers no
/// other refused command.
public enum AuthorityCommands {
    /// Refused commands Chat runs itself, aliases included.
    public static let handled: Set<String> = [
        "new", "reset", "model", "btw", "undo", "retry", "stop", "steer", "s", "queue", "q", "compress",
        "compact",
    ]

    /// `completions` for `typed`, without the commands in `refused` that Chat
    /// doesn't run. Arguments of a refused command go too, as Hermes suggests
    /// its own (`/queue rm`), except those of `/compress`, which are passed on.
    public static func offered(
        _ completions: SlashCompletions, typed: String, refused: Set<String>
    ) -> SlashCompletions {
        var completions = completions
        if typed.contains(where: \.isWhitespace) {
            if let name = SlashCommand(typed)?.name, refused.contains(name), !["compress", "compact"].contains(name) {
                completions.items = []
            }
            return completions
        }
        completions.items.removeAll { item in
            let name = item.text.trimmingCharacters(in: .whitespaces).drop { $0 == "/" }.lowercased()
            return refused.contains(name) && !handled.contains(name)
        }
        return completions
    }

    /// `/undo`'s argument: how many messages. Nil when it isn't a count.
    public static func undoCount(_ arg: String) -> Int? {
        if arg.isEmpty { return 1 }
        guard arg.wholeMatch(of: /[1-9][0-9]*/) != nil else { return nil }
        return Int(arg)
    }

    /// The prompt a command (a skill, `/plan`, `/learn`, `/init`,
    /// `/blueprint`) became, for a stored message that shows the command
    /// instead. Nil for any other, whose stored text may hold a compression
    /// summary or a placeholder (`describe_skill_invocation`).
    public static func expandedPrompt(of message: TranscriptMessage) -> String? {
        guard message.raw["display_content"] != nil, let prompt = message.raw["content"]?.stringValue,
            ["[IMPORTANT: The ", "[/plan ", "[/learn] ", "[/init] ", "Set up the '"].contains(where: prompt.hasPrefix)
        else { return nil }
        return prompt
    }

    /// True for Hermes's `/queue` subcommands (and a bare `/queue`), which
    /// manage the queue. Chat shows it above the composer, and must not send
    /// "clear" as a message.
    public static func managesQueue(_ arg: String) -> Bool {
        arg.wholeMatch(of: /(list|clear|rm\s+\d+|move\s+\d+\s+\d+|edit\s+\d+(\s.*)?)?/.ignoresCase().dotMatchesNewlines())
            != nil
    }
}
