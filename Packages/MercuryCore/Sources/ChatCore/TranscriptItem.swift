import Foundation
import MercuryKit

/// One renderable row of a session transcript, reduced from the gateway
/// event stream and/or REST hydration.
public enum TranscriptItem: Sendable, Equatable, Identifiable {
    case user(UserMessage)
    case assistant(AssistantMessage)
    case tool(ToolActivity)
    case notice(SystemNotice)

    public var id: String {
        switch self {
        case .user(let m): return m.id
        case .assistant(let m): return m.id
        case .tool(let t): return t.id
        case .notice(let n): return n.id
        }
    }

    /// What a reply to this message quotes. Nil when it can't be replied to:
    /// a reply still being written, a message that didn't go out, a tool row.
    public var replyTarget: ReplyTarget? {
        switch self {
        case .user(let m):
            guard m.sendState == .sent || m.sendState == .queued else { return nil }
            let text = m.text.isEmpty ? m.attachments.map(\.filename).joined(separator: ", ") : m.text
            return ReplyTarget(author: .user, text: text, messageID: m.id, rowID: m.rowID)
        case .assistant(let m):
            guard !m.isStreaming else { return nil }
            return ReplyTarget(author: .assistant, text: m.text, messageID: m.id, rowID: m.rowID)
        case .tool, .notice:
            return nil
        }
    }
}

public struct UserMessage: Sendable, Equatable, Identifiable {
    /// Delivery state of an optimistically-echoed message. Hydrated rows are
    /// always `.sent` — persistence implies delivery.
    public enum SendState: Sendable, Equatable {
        /// The submit RPC is still in flight.
        case sending
        /// The server accepted the prompt (or the row was hydrated).
        case sent
        /// Accepted, but held behind the running turn — runs next.
        case queued
        /// The submit RPC failed; the message never reached the server.
        case failed
        /// The gateway that owns this chat didn't confirm the prompt in time
        /// (`SESSION_OWNER_UNCONFIRMED`). It may already be queued there, so
        /// it offers no retry: a second copy would run.
        case unconfirmed
    }

    public var id: String
    public var text: String
    /// Files sent with this message. Hydrated rows carry byte-less chips
    /// recovered from the persisted `@image:` refs — the backend doesn't
    /// round-trip attachment bytes.
    public var attachments: [MessageAttachment]
    public var sendState: SendState
    /// Durable backend `messages.id` once persisted (hydration dedupe key).
    public var rowID: Int?
    public var timestamp: Date?
    /// A safety-refused turn the backend kept for display (`content_refused`):
    /// the message is shown greyed with this notice under it.
    public var refusalNotice: String?
    /// The earlier message this one replies to.
    public var replyTo: ReplyTarget?

    public init(
        id: String, text: String, attachments: [MessageAttachment] = [],
        sendState: SendState = .sent,
        rowID: Int? = nil, timestamp: Date? = nil, refusalNotice: String? = nil,
        replyTo: ReplyTarget? = nil
    ) {
        self.id = id
        self.text = text
        self.attachments = attachments
        self.sendState = sendState
        self.rowID = rowID
        self.timestamp = timestamp
        self.refusalNotice = refusalNotice
        self.replyTo = replyTo
    }
}

public struct AssistantMessage: Sendable, Equatable, Identifiable {
    public var id: String
    public var text: String
    /// Collapsible "thinking" text fed by reasoning.delta / thinking.delta.
    public var reasoning: String
    /// Still receiving deltas (spinner/caret state).
    public var isStreaming: Bool
    /// Sealed mid-turn commentary (`message.interim`) — more bubbles may
    /// follow in the same turn.
    public var isInterim: Bool
    /// Error text from `message.complete {status:"error"}`. When the turn
    /// was partial the streamed `text` above is kept and this is shown
    /// alongside it.
    public var error: String?
    public var rowID: Int?
    public var timestamp: Date?

    public init(
        id: String,
        text: String = "",
        reasoning: String = "",
        isStreaming: Bool = false,
        isInterim: Bool = false,
        error: String? = nil,
        rowID: Int? = nil,
        timestamp: Date? = nil
    ) {
        self.id = id
        self.text = text
        self.reasoning = reasoning
        self.isStreaming = isStreaming
        self.isInterim = isInterim
        self.error = error
        self.rowID = rowID
        self.timestamp = timestamp
    }
}

public struct ToolActivity: Sendable, Equatable, Identifiable {
    public var id: String
    /// Gateway `tool_id`; nil for rows rebuilt from hydration.
    public var toolID: String?
    public var name: String
    /// 80-char display preview of the call (`context`).
    public var context: String?
    /// Full argument text for the expanded row.
    public var argsText: String?
    public var summary: String?
    public var resultText: String?
    public var inlineDiff: String?
    public var durationSeconds: Double?
    public var isRunning: Bool
    /// Label of the owning subagent when this activity arrived as
    /// `subagent.*` (v1 flattens nested activity to labeled rows).
    public var subagentLabel: String?
    /// Gateway `subagent_id` — the reducer identity progress/completion
    /// events are keyed by. The label above is presentation only and NOT
    /// unique ("Subagent 1/2" collides across turns).
    public var subagentID: String?
    public var rowID: Int?
    public var timestamp: Date?

    public init(
        id: String,
        toolID: String? = nil,
        name: String,
        context: String? = nil,
        argsText: String? = nil,
        summary: String? = nil,
        resultText: String? = nil,
        inlineDiff: String? = nil,
        durationSeconds: Double? = nil,
        isRunning: Bool = false,
        subagentLabel: String? = nil,
        subagentID: String? = nil,
        rowID: Int? = nil,
        timestamp: Date? = nil
    ) {
        self.id = id
        self.toolID = toolID
        self.name = name
        self.context = context
        self.argsText = argsText
        self.summary = summary
        self.resultText = resultText
        self.inlineDiff = inlineDiff
        self.durationSeconds = durationSeconds
        self.isRunning = isRunning
        self.subagentLabel = subagentLabel
        self.subagentID = subagentID
        self.rowID = rowID
        self.timestamp = timestamp
    }
}

public struct SystemNotice: Sendable, Equatable, Identifiable {
    public enum Level: Sendable, Equatable {
        case info
        case error
        /// A slash command's output: terminal-formatted, shown monospaced.
        case output
        /// A self-improvement review summary (`review.summary`).
        case review
    }

    public var id: String
    public var text: String
    public var level: Level
    /// `PluginCard.key` for a plugin card, so the live notice and its
    /// persisted row are one card.
    public var pluginCardKey: String?
    /// The header of a turn the backend started on its own (a finished
    /// background process or subagent, an auto-continue): a turn boundary.
    public var opensTurn: Bool

    public init(
        id: String, text: String, level: Level = .info, pluginCardKey: String? = nil,
        opensTurn: Bool = false
    ) {
        self.id = id
        self.text = text
        self.level = level
        self.pluginCardKey = pluginCardKey
        self.opensTurn = opensTurn
    }
}

extension TranscriptItem {
    /// The durable row id: hydrated rows carry it; live items get one when
    /// `persisted_turn` stamps them. Notices have none.
    public var rowID: Int? {
        switch self {
        case .user(let message): message.rowID
        case .assistant(let message): message.rowID
        case .tool(let tool): tool.rowID
        case .notice: nil
        }
    }
}
