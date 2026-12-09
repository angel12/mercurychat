import MercuryKit

/// A committed change to a session's history that every viewer must catch
/// up on. The session authority announces each one to all viewers as
/// `session.updated`, named by `operation`: a `rewind` (a checkpoint
/// restore's chat rewind, or `/undo`), a `reset`, or a `compress`. A viewer
/// that didn't make the change refetches its transcript, or it keeps
/// showing rows that are gone. The session id stays the same through all
/// three, and its transcript page follows the new conversation after a reset.
public enum SessionHistoryChange: Equatable, Sendable {
    case rewound(rows: Int)
    case reset
    case compressed

    public static let eventType = "session.updated"

    /// Nil when `event` isn't one of these, or changed nothing.
    public init?(event: GatewayEvent) {
        guard event.type == Self.eventType else { return nil }
        switch event.payload["operation"]?.stringValue {
        case "rewind":
            // A rewind receipt without a count still removed a turn.
            let count = event.payload["rewound_count"]?.intValue ?? 1
            guard count > 0 else { return nil }
            self = .rewound(rows: count)
        case "reset":
            self = .reset
        case "compress":
            guard event.payload["status"]?.stringValue != "noop" else { return nil }
            self = .compressed
        default:
            return nil
        }
    }

    /// A line to show once the transcript is refetched: a reset empties the
    /// chat, which would otherwise look like lost messages.
    public var notice: String? {
        self == .reset
            ? "This chat was reset in another window or app. Earlier messages are no longer shown." : nil
    }
}
