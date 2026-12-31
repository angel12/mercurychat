import Foundation
import MercuryKit
import Observation

/// Reduces one session's gateway event stream (plus REST hydration) into an
/// ordered list of renderable transcript items.
///
/// Feed events **in arrival order** (the server's batch coalescing makes
/// arrival order trustworthy; a non-streaming frame always flushes ahead of
/// the batch). `@MainActor` serializes application with UI reads.
///
/// Merge rule: hydrate first, then apply live events. Hydrated rows carry
/// durable row ids; live items don't until re-hydration, so `hydrate`
/// replaces the hydrated prefix while live items appended after the last
/// hydration are preserved.
@MainActor
@Observable
public final class TranscriptStore {
    // MARK: Rendered state

    public private(set) var items: [TranscriptItem] = []

    /// True while a turn is streaming. Set by `message.start` — the backend
    /// marks a turn running without a `session.info` saying so; the one
    /// turn-bound `session.info` is the settle at the end — and cleared by
    /// `session.info.running == false`, the REAL end-of-turn signal
    /// (`message.complete` can be followed by chained turns).
    public private(set) var running = false

    /// How a turn ended.
    public enum TurnOutcome: Sendable, Equatable { case finished, failed, stopped }
    /// How the latest turn's last reply ended. Nil from the start of a turn
    /// until then, and when the end was missed (a dropped connection).
    public private(set) var lastTurnOutcome: TurnOutcome?

    /// `tool.generating {name}` — transient "preparing…" hint. No tool row
    /// exists yet (that happens at `tool.start`).
    public private(set) var generatingToolName: String?

    /// Blocking prompts. The agent thread is frozen until these are
    /// answered — surface immediately. Contract ≥ 7 server requests
    /// (`GatewayEvent.Kind.serverRequest`), withdrawn by `request.cancel`.
    public private(set) var pendingApproval: ApprovalRequest?
    public private(set) var pendingClarify: ClarifyRequest?
    public private(set) var pendingSudo: SudoRequest?
    public private(set) var pendingSecret: SecretRequest?
    /// A connection operation's consent card (`connection.request`), open
    /// until a `connection.update` reports the operation settled.
    public private(set) var pendingConnection: ConnectionRequest?

    /// Session metadata from `session.info` / `session.title`.
    public private(set) var title: String?
    public private(set) var model: String?
    /// The live session's provider, reasoning effort, YOLO switch and the
    /// profile's approval mode (`session.info`). Nil until the agent reports
    /// them: a lazy session carries none.
    public private(set) var provider: String?
    public private(set) var reasoningEffort: String?
    public private(set) var yolo: Bool?
    public private(set) var approvalMode: String?
    public private(set) var profileName: String?

    /// Session authority (hermes v0.23 gateway listener): the chat's shared
    /// queue from `session.info.pending`, oldest first. It is the chat's, not
    /// this device's: prompts other apps queued are listed too. Always empty
    /// on the legacy wire, which has no visible queue.
    public private(set) var queue: [QueuedPrompt] = []
    /// The queue's rows without the hidden ones (background work the chat
    /// doesn't show as the user's prompts).
    public var visibleQueue: [QueuedPrompt] { queue.filter { !$0.isHidden } }
    /// The owner is holding the queue (`queue_held`): rows wait until it is
    /// released. Unchanged by a payload without the key.
    public private(set) var queueHeld = false
    /// This device's echoes and the admission each became (authority only).
    private var echoAdmissions: [String: String] = [:]
    /// The bubble each known submission id is drawn as: this device's sends,
    /// and prompts other devices sent that were drawn at their turn's start.
    private var promptSubmissions: [String: String] = [:]
    /// Submission ids of the user rows on the hydrated page.
    private var storedSubmissions: Set<String> = []
    /// This device's prompts whose turn hasn't been seen starting, in send
    /// order. The legacy wire names no submission, so a start there is matched
    /// against these.
    private var unstartedEchoes: [String] = []
    /// Steers and redirects: they join the running turn, or when they come too
    /// late for it, run as the next one. Unstarted until that next start.
    private var joinedEchoes: Set<String> = []
    /// `restoreInflight` already drew the running turn's prompt: a start for
    /// that turn that lands afterwards adds nothing.
    private var inflightPromptShown = false
    /// The bubbles drawn for other devices' prompts, and the submission each
    /// was drawn from: this device's own when a batch starts with its send.
    private var peerPrompts: [String: String?] = [:]
    /// The bubble whose start left something out that it doesn't show (a
    /// reply's quote, say), until its stored row is known.
    private var incompletePrompt: String?
    /// Bubbles whose prompts ran as one turn, and the text they ran as: the
    /// server stores one user row for all of them.
    private var joinedPrompts: [(echoes: [String], text: String)] = []
    /// Admissions seen waiting (`queued`) and not yet seen starting. A
    /// `message.complete` that cancels one of these only retires a queue row;
    /// it isn't the running turn's end. (A `steered` settle never is.) Kept across snapshots: the owner may
    /// drop the row from `pending` before it reports the cancellation.
    private var waitingAdmissions: Set<String> = []
    private struct PendingEdit {
        var requests = 0
        var cancelled = false
    }
    private var pendingEdits: [String: PendingEdit] = [:]
    /// Durable id observed in `session.info.stored_session_id` (re-anchor).
    public private(set) var storedSessionID: String?

    /// This branch's fork point and where its divider draws (ForkMarker).
    /// Derived, not an item: it never joins the work log or `items`.
    public private(set) var forkPoint: ForkPoint?
    public private(set) var forkMarkerPlacement: ForkMarkerPlacement?
    private var hasOlderHistory = false

    public func setForkPoint(_ point: ForkPoint?) {
        guard point != forkPoint else { return }
        forkPoint = point
        recomputeForkMarker()
    }

    /// Older transcript pages remain (`ChatController.canLoadOlder`).
    public func setHasOlderHistory(_ value: Bool) {
        guard value != hasOlderHistory else { return }
        hasOlderHistory = value
        recomputeForkMarker()
    }

    /// Held while a turn runs: the transcript is a UICollectionView-backed
    /// List, and inserting, moving or removing a row mid-list while it pins
    /// to the bottom trips its scroll-target assertion. The last applied
    /// placement stays; `setRunning(false)` applies the current one once.
    private func recomputeForkMarker() {
        guard !running else { return }
        let placement = forkPoint.flatMap {
            ForkMarker.placement(in: items, boundary: $0.afterRowID, hasOlderHistory: hasOlderHistory)
        }
        if placement != forkMarkerPlacement { forkMarkerPlacement = placement }
    }

    /// Latest usage snapshot. The server's counters (on `message.complete`
    /// AND the mid-turn `session.usage` ticks) are session-cumulative, so
    /// each snapshot REPLACES the last — summing them double-counts.
    public private(set) var sessionUsage: TurnUsage?

    /// The agent's todo list (todo tool results and `todo.updated`); only a
    /// newer revision replaces it. Nil until one arrives. An empty list at
    /// revision 1 or higher is a real clear: the panel hides, the state stays.
    public private(set) var todos: TodoState?

    /// Until when the session's prompt cache stays warm, kept apart from
    /// `sessionUsage` because cold frames carry nothing else. The epoch
    /// (`0.0` on the wire) means cold; nil means unknown.
    public private(set) var cacheWarmUntil: Date?

    /// Settled turns' folded work, by fold id, and the fold each folded item
    /// belongs to. Recomputed when a turn starts or settles and after a
    /// hydrate or prepend, never per delta.
    public private(set) var workFolds: [String: WorkFold] = [:]
    public private(set) var workFoldByItem: [String: String] = [:]
    /// Bumped whenever the folds change; the view re-pins its scroll on it.
    public private(set) var workFoldRevision = 0
    /// Measured turn starts (`turn_started_at`) and live ends, by turn key.
    private var turnStarts: [String: Date] = [:]
    private var turnEnds: [String: Date] = [:]
    /// Prompts sent mid-turn and where their turns really began.
    private var turnBoundaries = TurnBoundaries()
    /// The last applied `message.start`'s `turn_id`: a replayed start (same
    /// turn, re-stamped seq) adds no second header and no second anchor.
    private var lastStartTurnID: String?
    /// The clock live turn ends are read from. Tests pin it.
    @ObservationIgnored var clock: () -> Date = { Date() }

    /// Bumped on every usage write (`applyUsageTick`). A caller that asks
    /// for usage out of band (`session.stats`) captures it before the
    /// request and drops the reply if a live frame landed meanwhile: frames
    /// and replies can arrive out of order, and the frame is newer.
    public private(set) var usageRevision = 0

    /// The likely next message Hermes offers after a turn (hermes v1.1
    /// `prompt.suggestion`), for an empty composer. Never sent by itself.
    public private(set) var suggestion: String?

    /// The turn a suggestion may still arrive for.
    private var suggestionTurnID: String?

    /// Drops the suggestion, and any still on its way: what it followed is no
    /// longer the chat's end.
    public func clearSuggestion() {
        suggestion = nil
        suggestionTurnID = nil
    }

    /// Latest turn error (`message.complete` with `status: "error"`).
    public private(set) var lastError: String?

    // MARK: Internal reducer state

    /// Index into `items` of the currently-open (streaming) assistant
    /// bubble, when one exists.
    private var openBubbleIndex: Int?
    /// tool_id → index into `items` for running tool rows.
    private var toolRowIndex: [String: Int] = [:]
    // Stable row IDs survive prepends. Only the most recent turn may receive late results.
    private var sealedToolRows: [String: String] = [:]
    /// subagent_id → index into `items` for flattened subagent rows.
    private var subagentRowIndex: [String: Int] = [:]
    /// Monotonic source for live item ids.
    private var liveCounter = 0
    /// Count of items that came from hydration (prefix of `items`).
    private var hydratedCount = 0
    /// Durable row ids currently present (hydration dedupe).
    private var knownRowIDs: Set<Int> = []
    /// Whether any of the current turn's assistant text reached the
    /// transcript (a `message.delta`, an interim replacement, or a
    /// `restoreInflight` snapshot). Reset at `message.start` and at turn end.
    /// An error completion's `partial: true` only says the BACKEND streamed
    /// the text; this says whether we actually rendered it (#110).
    private var turnTextRendered = false

    public init() {}

    private func nextLiveID(_ kind: String) -> String {
        liveCounter += 1
        return "live-\(kind)-\(liveCounter)"
    }

    // MARK: Hydration

    /// Replace the hydrated prefix with `messages` (oldest-first), keeping
    /// any live items that streamed in after the last hydration. Call with
    /// the REST transcript page(s) for this session's **stored** id.
    ///
    /// `replacingLive` is for a page fetched after the server rewrote the
    /// history (a checkpoint restore that removed turns): live rows go too,
    /// since the page is the whole truth and a live row of a removed turn
    /// would otherwise survive. Only prompts not yet accepted (sending,
    /// queued, failed, unconfirmed echoes) stay: they aren't history yet,
    /// so no rewind removed them, and dropping one would lose its text or
    /// its retry control. Call it with no turn running.
    public func hydrate(_ messages: [TranscriptMessage], replacingLive: Bool = false) {
        let liveSuffix = Array(items.dropFirst(hydratedCount))
        var hydrated: [TranscriptItem] = []
        // Rows already on screen before this page (#89): a live echo was
        // sent after them, so none of them can be what it became.
        let previouslyKnownRowIDs = knownRowIDs
        knownRowIDs.removeAll(keepingCapacity: true)
        storedSubmissions.removeAll(keepingCapacity: true)

        // The hydrated user row each submission id was stored as.
        var hydratedIDBySubmission: [String: String] = [:]
        var arguments: [String: String] = [:]
        for message in messages {
            guard let item = Self.historyItem(message, arguments: &arguments) else { continue }
            if let rowID = message.rowID { knownRowIDs.insert(rowID) }
            hydrated.append(item)
            if case .user = item {
                for submission in Self.submissionIDs(of: message) {
                    storedSubmissions.insert(submission)
                    hydratedIDBySubmission[submission] = item.id
                }
            }
        }

        // Each newly hydrated user row can consume at most one live echo.
        // Stamped row IDs and submission IDs take precedence, then text and
        // attachment count.
        // Known rows predate the live suffix. Rows without IDs count as new.
        // PDF page counts vary, so match them after the other attachments.
        // Sealed assistant bubbles match by text.
        var hydratedUserKeys: [String: Int] = [:]
        // Every hydrated user row's (text, count-key, attachment count) in
        // order — the PDF fallback pass below finds a row by TEXT, prefers one
        // whose count is not 1, and checks its count-key is still unclaimed.
        var hydratedUserRows: [(text: String, key: String, count: Int)] = []
        var hydratedUserKeyByID: [String: String] = [:]
        let hydratedTexts = Set(hydrated.compactMap { item -> String? in
            switch item {
            case .user(let m):
                if let rowID = m.rowID, previouslyKnownRowIDs.contains(rowID) { return nil }
                let key = "u:" + m.text + "#\(m.attachments.count)"
                hydratedUserKeys[key, default: 0] += 1
                hydratedUserRows.append((m.text, key, m.attachments.count))
                hydratedUserKeyByID[m.id] = key
                return nil
            case .assistant(let m): return "a:" + m.text
            default: return nil
            }
        })
        // A turn that completed while the socket was down is persisted by
        // the time this page arrives: the newest hydrated reply extending a
        // live streaming bubble supersedes it. (A still-live turn isn't
        // persisted yet, so its bubble survives — or, if dropped because the
        // previous reply happens to extend it, `restoreInflight` rebuilds it
        // from the resume snapshot right after.)
        let latestHydratedReply = hydrated.reversed()
            .compactMap { item -> String? in
                if case .assistant(let m) = item { return m.text }
                return nil
            }
            .first
        // Tool identity for reconciliation: a live running row whose call is
        // now persisted (typically completed while the socket was down) is
        // superseded by the hydrated row — keeping both leaves a duplicate
        // that spins forever.
        let hydratedToolIDs = Set(
            hydrated.compactMap { item -> String? in
                if case .tool(let t) = item { return t.toolID }
                return nil
            })
        // A plugin card that arrived live gives way to its persisted row.
        let hydratedCardKeys = Set(
            hydrated.compactMap { item -> String? in
                if case .notice(let notice) = item { return notice.pluginCardKey }
                return nil
            })
        // Prefer settled sends, then in-flight ones, then failures. Otherwise
        // a failed echo can lose its retry control to an identical resend.
        // Within a rank the oldest matching echo wins.
        func hydrationClaimRank(_ state: UserMessage.SendState) -> Int {
            switch state {
            // Settled: a persisted row is what these BECAME.
            case .sent, .queued: return 0
            // In flight: the server may already have persisted it. So may
            // an unconfirmed forward, which the owner may have queued.
            case .sending, .unconfirmed: return 1
            // Never reached the server, so it claims a row only if nothing
            // else can — and keeps its retry affordance when it doesn't.
            case .failed: return 2
            }
        }
        var droppedUserIndices: Set<Int> = []
        // An echo stamped from `persisted_turn`, or whose submission the row
        // names, IS that row: it claims the row's key first, so the key can't
        // be spent on a different same-text echo (#89). Several queued sends
        // that ran as one turn share one row, so its key is spent only once.
        let hydratedIDByRowID = Dictionary(
            hydrated.compactMap { item in item.rowID.map { ($0, item.id) } },
            uniquingKeysWith: { first, _ in first })
        let submissionsByEcho = Dictionary(grouping: promptSubmissions.keys) { promptSubmissions[$0] ?? "" }
        // Only the bubble that leads a joined turn gets the row's id, and none
        // does when the turn's end was missed: then the joined text names it.
        var joinedRows: [String: String] = [:]
        for joined in joinedPrompts {
            let rowIDs = liveSuffix.compactMap { joined.echoes.contains($0.id) ? $0.rowID : nil }
            let row =
                rowIDs.isEmpty
                ? hydrated.first { item in
                    guard case .user(let m) = item, hydratedUserKeyByID[m.id] != nil else { return false }
                    return m.text.trimmingCharacters(in: .whitespacesAndNewlines) == joined.text
                        && !joinedRows.values.contains(m.id)
                }?.id
                : rowIDs.lazy.compactMap { hydratedIDByRowID[$0] }.first
            for echo in joined.echoes { joinedRows[echo] = row }
        }
        for (index, item) in liveSuffix.enumerated() {
            guard case .user(let m) = item else { continue }
            let stamped = m.rowID.flatMap { hydratedIDByRowID[$0] }
            let submissions = (submissionsByEcho[m.id] ?? []) + [peerPrompts[m.id] ?? nil].compactMap { $0 }
            let named = submissions.lazy.compactMap { hydratedIDBySubmission[$0] }.first
            guard let row = stamped ?? named ?? joinedRows[m.id] else { continue }
            droppedUserIndices.insert(index)
            if let key = hydratedUserKeyByID.removeValue(forKey: row), let remaining = hydratedUserKeys[key],
                remaining > 0
            {
                hydratedUserKeys[key] = remaining - 1
            }
        }
        // Within one rank, consumption stays oldest-first. `.pdf`-carrying
        // echoes sit these passes out — their count key is meaningless and
        // matching on it only ever robs a sibling (see above).
        for rank in 0...2 {
            for (index, item) in liveSuffix.enumerated() {
                guard !droppedUserIndices.contains(index),
                    case .user(let m) = item, waitingRow(forEcho: m.id) == nil,
                    hydrationClaimRank(m.sendState) == rank,
                    !m.attachments.contains(where: { $0.kind == .pdf })
                else { continue }
                let key = "u:" + m.text + "#\(m.attachments.count)"
                guard let remaining = hydratedUserKeys[key], remaining > 0 else { continue }
                hydratedUserKeys[key] = remaining - 1
                droppedUserIndices.insert(index)
            }
        }
        // A PDF becomes one chip per rendered page. Match its caption against
        // unclaimed rows, preferring counts other than one to spare single
        // images. A one-page PDF or a file fallback can be indistinguishable
        // from another single attachment with the same caption.
        for rank in 0...2 {
            for (index, item) in liveSuffix.enumerated() {
                guard !droppedUserIndices.contains(index),
                    case .user(let m) = item, waitingRow(forEcho: m.id) == nil,
                    hydrationClaimRank(m.sendState) == rank,
                    m.attachments.contains(where: { $0.kind == .pdf })
                else { continue }
                let unclaimed = { (row: (text: String, key: String, count: Int)) in
                    row.text == m.text && (hydratedUserKeys[row.key] ?? 0) > 0
                }
                guard
                    let claim = hydratedUserRows.first(where: { unclaimed($0) && $0.count != 1 })
                        ?? hydratedUserRows.first(where: unclaimed)
                else { continue }
                hydratedUserKeys[claim.key, default: 0] -= 1
                droppedUserIndices.insert(index)
            }
        }

        let hydratedTurnHeaders = Set(
            hydrated.compactMap { item -> String? in
                if case .notice(let notice) = item, notice.opensTurn { return notice.text }
                return nil
            })
        let survivors = liveSuffix.enumerated().filter { index, item in
            // A stamped live item whose row is on this page is that row.
            if let rowID = item.rowID, knownRowIDs.contains(rowID) { return false }
            switch item {
            case .user:
                return !droppedUserIndices.contains(index)
            case .assistant(let m) where m.isStreaming:
                if let final = latestHydratedReply, final.hasPrefix(m.text) {
                    return false
                }
                // A mid-turn redirect/interim commit can persist the partial
                // as its own row: the live bubble then equals a persisted
                // SEGMENT rather than a prefix of the latest reply, and
                // surviving would duplicate it under the final response.
                if hydratedTexts.contains("a:" + m.text) {
                    return false
                }
                return true
            case .assistant(let m):
                return m.error != nil || !hydratedTexts.contains("a:" + m.text)
            case .tool(let t):
                if let toolID = t.toolID, hydratedToolIDs.contains(toolID) {
                    return false  // Persisted (completed) row wins.
                }
                return t.isRunning
            case .notice(let notice):
                // A backend turn's live header is persisted as its own row.
                if notice.opensTurn { return !hydratedTurnHeaders.contains(notice.text) }
                // Live-only notices (review summaries, /btw answers, errors)
                // are never persisted: they must outlive every re-hydrate.
                return notice.pluginCardKey.map { !hydratedCardKeys.contains($0) } ?? true
            }
        }.map(\.element)
        .filter { item in
            guard replacingLive else { return true }
            if case .user(let m) = item { return m.sendState != .sent }
            return false
        }

        items = hydrated + survivors
        hydratedCount = hydrated.count
        let shown = Set(survivors.map(\.id))
        promptSubmissions = promptSubmissions.filter { shown.contains($0.value) }
        unstartedEchoes.removeAll { !shown.contains($0) }
        peerPrompts = peerPrompts.filter { shown.contains($0.key) }
        joinedPrompts.removeAll { !$0.echoes.contains(where: shown.contains) }
        reindexAfterMutation()
        recomputeWorkFolds()
        recomputeForkMarker()
    }

    /// The client submissions a stored user row holds: one, or several when
    /// queued sends ran as one turn.
    private static func submissionIDs(of message: TranscriptMessage) -> [String] {
        let metadata = message.displayMetadata
        let listed = metadata?["submission_ids"]?.arrayValue?.compactMap(\.stringValue) ?? []
        return listed.isEmpty ? [metadata?["submission_id"]?.stringValue].compactMap { $0 } : listed
    }

    // Stored arguments live on the preceding assistant call, sometimes on
    // the other side of a page boundary. Providers can reuse IDs across turns.
    private static func historyItem(
        _ message: TranscriptMessage, arguments: inout [String: String]
    ) -> TranscriptItem? {
        if message.role == "user" { arguments.removeAll() }
        for call in message.toolCalls { arguments[call.id] = call.arguments.isEmpty ? nil : call.arguments }
        guard let item = item(from: message) else { return nil }
        if case .tool(var row) = item, let id = row.toolID {
            row.argsText = row.argsText ?? arguments.removeValue(forKey: id)
            return .tool(row)
        }
        return item
    }

    /// Prepend an older transcript page (scrollback paging).
    public func prependOlder(_ messages: [TranscriptMessage]) {
        var older: [TranscriptItem] = []
        var arguments: [String: String] = [:]
        for message in messages {
            if let rowID = message.rowID {
                guard !knownRowIDs.contains(rowID) else { continue }
                knownRowIDs.insert(rowID)
            }
            if let item = Self.historyItem(message, arguments: &arguments) { older.append(item) }
        }
        for index in 0..<hydratedCount {
            guard !arguments.isEmpty, case .tool(var row) = items[index] else { break }
            if let id = row.toolID, let text = arguments.removeValue(forKey: id), row.argsText == nil {
                row.argsText = text
                items[index] = .tool(row)
            }
        }
        items.insert(contentsOf: older, at: 0)
        hydratedCount += older.count
        reindexAfterMutation()
        recomputeWorkFolds()
        recomputeForkMarker()
    }

    /// Backend-authored notices (Desktop `hydration.ts` NOTICE_DISPLAY_KINDS):
    /// the gateway wrote these rows and nobody typed them, so they render as
    /// notices, never as bubbles. `content_refused` is handled with the user
    /// rows: it is the user's own message, greyed.
    static let noticeDisplayKinds: Set<String> = [
        "model_switch", "async_delegation_complete", "process_complete", "auto_continue",
        "personality_switch", "failed_turn", "plugin_card",
    ]

    /// The notices that head a turn the backend ran on its own: each is the
    /// persisted input of that turn (a role-user row), so it is a turn
    /// boundary. A model or personality switch, a failed turn and a plugin
    /// card are notes inside or between turns.
    static let turnOpeningDisplayKinds: Set<String> = [
        "process_complete", "async_delegation_complete", "auto_continue",
    ]

    /// Desktop's copy for a refused turn whose row carries no notice.
    static let contentRefusedFallback =
        "This message was refused by the model's safety filter. Try a different query."

    private static func item(from message: TranscriptMessage) -> TranscriptItem? {
        if message.displayKind == "hidden" { return nil }
        if let kind = message.displayKind, noticeDisplayKinds.contains(kind) {
            return noticeItem(from: message, kind: kind)
        }
        switch message.role {
        case "user":
            let parsed = AttachmentMarkers.parse(
                text: message.text, rawContent: message.raw["content"])
            let refusal = message.displayKind == "content_refused" ? refusalNotice(of: message) : nil
            guard !parsed.text.isEmpty || !parsed.attachments.isEmpty else {
                // A refused turn with nothing left to grey: the notice alone.
                return refusal.map { .notice(SystemNotice(id: message.id, text: $0)) }
            }
            return .user(
                UserMessage(
                    id: message.id, text: parsed.text, attachments: parsed.attachments,
                    rowID: message.rowID, timestamp: message.timestamp, refusalNotice: refusal,
                    replyTo: message.replyTo))
        case "assistant":
            guard !message.text.isEmpty || !(message.reasoning ?? "").isEmpty else {
                return nil
            }
            return .assistant(
                AssistantMessage(
                    id: message.id,
                    text: message.text,
                    reasoning: message.reasoning ?? "",
                    rowID: message.rowID,
                    timestamp: message.timestamp))
        case "tool":
            if TodoState.isTodoTool(message.toolName) { return nil }
            return .tool(
                ToolActivity(
                    id: message.id,
                    toolID: message.toolCallID,
                    name: message.toolName ?? "tool",
                    context: message.context,
                    resultText: message.text.isEmpty ? nil : message.text,
                    rowID: message.rowID,
                    timestamp: message.timestamp))
        default:
            return nil  // system rows aren't rendered
        }
    }

    /// A notice row: a plugin card reads "<plugin>: <text>" (the same line its
    /// live event shows); other kinds show `display_text`, else the row text.
    private static func noticeItem(from message: TranscriptMessage, kind: String) -> TranscriptItem? {
        if kind == "plugin_card", let card = PluginCard(message: message) {
            return .notice(SystemNotice(id: message.id, text: card.noticeLine, pluginCardKey: card.key))
        }
        let text = (message.noticeText ?? message.text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return .notice(
            SystemNotice(
                id: message.id, text: text, level: kind == "failed_turn" ? .error : .info,
                opensTurn: turnOpeningDisplayKinds.contains(kind)))
    }

    /// `display_metadata.content_refused.notice`, else Desktop's fallback copy.
    private static func refusalNotice(of message: TranscriptMessage) -> String {
        let notice = message.displayMetadata?["content_refused"]?["notice"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return notice.flatMap { $0.isEmpty ? nil : $0 } ?? contentRefusedFallback
    }

    /// Rebuild open-bubble / tool-row indices after items were reordered.
    private func reindexAfterMutation() {
        openBubbleIndex = nil
        toolRowIndex.removeAll(keepingCapacity: true)
        subagentRowIndex.removeAll(keepingCapacity: true)
        for (index, item) in items.enumerated() {
            switch item {
            case .assistant(let m) where m.isStreaming:
                openBubbleIndex = index
            case .tool(let t):
                if let toolID = t.toolID, t.isRunning { toolRowIndex[toolID] = index }
                // Reducer identity, NOT the display label: labels like
                // "Subagent 1/2" collide across turns, and a completion for
                // `sa1` looked up by label would miss its row after a
                // hydration/prepend reindex.
                if let subagentID = t.subagentID, t.isRunning {
                    subagentRowIndex[subagentID] = index
                }
            default:
                break
            }
        }
    }

    // MARK: Resume restoration

    // A repeated prompt in history is not evidence that this turn was persisted.
    // A redirected turn may include corrections and a prefix of the current answer.
    private func matchesInflight(from index: Int, corrections: [String], assistant: String) -> Bool {
        var rendered = ""
        for item in items[(index + 1)...] {
            switch item {
            case .user(let message) where message.sendState == .sent:
                if !corrections.contains(message.text) { return false }
            case .assistant(let bubble): rendered += bubble.text
            case .notice(let notice) where notice.opensTurn: return false
            default: break
            }
        }
        // A live, interrupted stream can have missing middle deltas. A server
        // reporting "running" alone says nothing about an older persisted row.
        return (running && (index >= hydratedCount || openBubbleIndex != nil))
            || rendered.isEmpty || assistant.hasPrefix(rendered)
    }

    /// Rebuild the turn that was streaming when the socket dropped, from
    /// `session.resume`'s `inflight` payload. Call after hydration: the
    /// inflight turn is exactly the part not yet persisted.
    ///
    /// A reconnect re-runs resume while the interrupted turn may still be on
    /// screen (the local echo and streaming bubble survive `hydrate`), so
    /// this reconciles against what's already rendered instead of appending
    /// a second copy of the turn.
    public func restoreInflight(
        user: String, replyTo: ReplyTarget? = nil, corrections: [String] = [], assistant: String,
        streaming: Bool, error: String? = nil
    ) {
        var turnStart = items.count
        if !user.isEmpty {
            inflightPromptShown = true
            // The snapshot has the text as sent, refs included; bubbles show
            // the refs as chips.
            let sent = AttachmentMarkers.parse(text: user, rawContent: nil)
            let sentText = sent.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let existing = items.lastIndex(where: { item in
                guard case .user(let m) = item, m.sendState == .sent,
                    waitingRow(forEcho: m.id) == nil,
                    // A stored row has its own quote: without this one, it is
                    // an earlier message with the same text.
                    replyTo == nil || m.rowID == nil || m.replyTo == replyTo
                else { return false }
                return m.text == user
                    || m.text == sent.text
                        // A staged image is on the bubble but not in the text.
                        && (!sent.text.isEmpty || m.attachments.count == sent.attachments.count)
                    // The last of several bubbles that ran as this prompt.
                    || joinedPrompts.contains { $0.text == sentText && $0.echoes.contains(m.id) }
            }), matchesInflight(from: existing, corrections: corrections, assistant: assistant) {
                turnStart = existing
                markPromptStarted(items[existing].id)
            } else {
                markPromptStarted(appendUserMessage(sent.text, attachments: sent.attachments))
                turnStart = items.count - 1
            }
            if let replyTo { setReply(of: items[turnStart].id, to: replyTo) }
        }
        var seenUserTexts = Set(
            items[turnStart...].compactMap { item -> String? in
                if case .user(let m) = item { return m.text }
                return nil
            })
        for correction in corrections where !correction.isEmpty {
            if seenUserTexts.insert(correction).inserted {
                markPromptStarted(appendUserMessage(correction))
            }
        }

        guard !assistant.isEmpty || streaming || error != nil else { return }
        if let error { lastError = error }
        // Every branch below leaves a non-empty snapshot rendered (appended,
        // reconciled, or already on screen), so a later partial error
        // completion must not copy the turn's text again (#110).
        if !assistant.isEmpty { turnTextRendered = true }

        if let index = openBubbleIndex, case .assistant(var bubble) = items[index] {
            // The streaming bubble survived hydration — this is the same
            // turn. The snapshot is the whole turn's text and is the ONLY
            // carrier of anything emitted while the socket was down (missed
            // deltas are never replayed): when it extends what's already
            // rendered across this turn's bubbles, append the missing
            // suffix. When it can't be lined up with the streamed segments
            // (mid-turn deltas were lost too), keep the streamed text rather
            // than duplicate bubbles sealed at tool boundaries.
            if !assistant.isEmpty {
                let renderedStart = min(turnStart, index)
                let rendered = items[renderedStart...]
                    .compactMap { item -> String? in
                        if case .assistant(let m) = item { return m.text }
                        return nil
                    }
                    .joined()
                if assistant.hasPrefix(rendered) {
                    bubble.text += assistant.dropFirst(rendered.count)
                } else if bubble.text.isEmpty {
                    bubble.text = assistant
                }
            }
            bubble.isStreaming = streaming && error == nil
            bubble.error = error
            items[index] = .assistant(bubble)
            openBubbleIndex = bubble.isStreaming ? index : nil
            return
        }
        if !assistant.isEmpty, case .assistant(var last) = items.last,
            last.text == assistant
        {
            // A sealed copy of this reply is already the last item — realign
            // its state with the snapshot instead of appending a twin: a
            // still-streaming snapshot reopens it so later deltas land here,
            // and an error attaches to it.
            last.isStreaming = streaming && error == nil
            last.error = error ?? last.error
            items[items.count - 1] = .assistant(last)
            openBubbleIndex = last.isStreaming ? items.count - 1 : nil
            return
        }

        // No open bubble and the last item isn't the reply (a tool row or a
        // correction echo is last, or hydration replaced the live bubble with
        // persisted mid-turn rows). The snapshot is still the WHOLE turn's
        // text: reconcile it against everything rendered in this turn before
        // appending, or the already-shown prefix duplicates below the tool
        // row / correction (#9, #5).
        let scanStart: Int
        if !user.isEmpty {
            scanStart = turnStart
        } else if let lastUser = items.lastIndex(where: { item in
            if case .user = item { return true }
            return false
        }) {
            scanStart = lastUser + 1
        } else {
            scanStart = 0
        }
        let rendered = items[min(scanStart, items.count)...]
            .compactMap { item -> String? in
                if case .assistant(let m) = item { return m.text }
                return nil
            }
            .joined()
        // Append only the missing tail after a sealed segment. When the
        // snapshot cannot be aligned, keep the segments already on screen.
        // An empty snapshot can still carry streaming or error state.
        let tail: String
        if !assistant.isEmpty, !rendered.isEmpty {
            guard assistant != rendered, assistant.hasPrefix(rendered) else { return }
            tail = String(assistant.dropFirst(rendered.count))
        } else {
            tail = assistant
        }
        var bubble = AssistantMessage(id: nextLiveID("assistant"), text: tail, timestamp: Date())
        bubble.isStreaming = streaming && error == nil
        bubble.error = error
        items.append(.assistant(bubble))
        openBubbleIndex = bubble.isStreaming ? items.count - 1 : nil
    }

    /// Seed the busy flag from a resume result (`running`), ahead of any
    /// `session.info` event. `false` performs the same end-of-turn cleanup
    /// as `session.info` — a turn that completed while the socket was down
    /// arrives with no inflight payload, and any surviving live bubble would
    /// otherwise stay marked as streaming forever.
    public func setRunning(_ flag: Bool) {
        let wasRunning = running
        running = flag
        if !flag {
            finishTurn(endedLive: wasRunning)
            recomputeForkMarker()
        } else if !wasRunning {
            lastTurnOutcome = nil
            sealedToolRows.removeAll()
            recomputeWorkFolds()
        }
    }

    /// End-of-turn cleanup shared by `session.info {running: false}` and a
    /// resume result reporting the session idle. `endedLive`: a turn was
    /// running here and just settled; an idle resume ends nothing, so it
    /// measures nothing.
    private func finishTurn(endedLive: Bool) {
        // The next turn's text hasn't rendered yet — covers a next turn
        // whose `message.start` is lost along with its deltas (#110).
        turnTextRendered = false
        inflightPromptShown = false
        if let index = openBubbleIndex, case .assistant(var bubble) = items[index] {
            bubble.isStreaming = false
            items[index] = .assistant(bubble)
            openBubbleIndex = nil
        }
        // No tool or subagent outlives its turn: a row whose completion
        // event was lost (dropped socket, hydration replacing its twin)
        // must not spin forever once the session reports idle.
        for (index, item) in items.enumerated() {
            if case .tool(var row) = item, row.isRunning {
                if let toolID = row.toolID { sealedToolRows[toolID] = row.id }
                row.isRunning = false
                items[index] = .tool(row)
            }
        }
        toolRowIndex.removeAll(keepingCapacity: true)
        subagentRowIndex.removeAll(keepingCapacity: true)
        generatingToolName = nil
        // Blocking prompts can't outlive the turn.
        pendingApproval = nil
        pendingClarify = nil
        pendingSudo = nil
        pendingSecret = nil
        pendingConnection = nil
        // Only the turn that just ran, and only once: a settle with no new
        // boundary (a hidden backend turn, a run that produced nothing) must
        // not stretch an earlier turn's measured end over the idle gap.
        if endedLive,
            let key = WorkLog.turnKey(in: items, boundaries: currentBoundaries(), withActivity: true),
            turnEnds[key] == nil
        {
            turnEnds[key] = clock()
        }
        recomputeWorkFolds()
    }

    // MARK: Local echo

    /// Append the user's message optimistically at submit time. Returns the
    /// echo's stable live id so the submit flow can mark the EXACT message
    /// delivered/queued/failed once the RPC settles.
    /// Bumped on every live user echo (send, queued-prompt restore, inflight
    /// rebuild) — never by hydration. The transcript view observes this to
    /// snap to the bottom on the user's own message: watching `items.count`
    /// and checking `items.last` misses the echo whenever the reply's first
    /// event lands in the same SwiftUI update cycle (onChange coalesces both
    /// appends into one fire whose `last` is already the assistant bubble).
    public private(set) var userEchoCounter = 0

    @discardableResult
    public func appendUserMessage(
        _ text: String, attachments: [MessageAttachment] = [],
        state: UserMessage.SendState = .sent, replyTo: ReplyTarget? = nil
    ) -> String {
        let id = nextLiveID("user")
        items.append(
            .user(
                UserMessage(
                    id: id, text: text, attachments: attachments, sendState: state,
                    timestamp: Date(), replyTo: replyTo)))
        // Sent while a turn runs: drawn here, but its own turn starts later.
        if running || state == .queued { turnBoundaries.deferred.insert(id) }
        unstartedEchoes.append(id)
        lastError = nil
        clearSuggestion()
        // Scrolls to it: not for one an earlier chat failed to send.
        if state != .failed { userEchoCounter += 1 }
        return id
    }

    /// Remove a prompt that failed to send, at the user's request.
    public func discardFailedMessage(id: String) {
        guard case .user(let message)? = items.first(where: { $0.id == id }), message.sendState == .failed
        else { return }
        removeEcho(id)
    }

    /// Remove an echo and what binds it, so its prompt is drawn anew if the
    /// server runs it after all.
    private func removeEcho(_ echoID: String) {
        echoAdmissions[echoID] = nil
        promptSubmissions = promptSubmissions.filter { $0.value != echoID }
        markPromptStarted(echoID)
        turnBoundaries.deferred.remove(echoID)
        items.removeAll { $0.id == echoID }
        reindexAfterMutation()
        recomputeWorkFolds()
        // The marker may have been anchored after this echo.
        recomputeForkMarker()
    }

    /// Whether the loaded history holds the prompt sent under `submissionID`.
    public func hasStored(submissionID: String) -> Bool { storedSubmissions.contains(submissionID) }

    /// Update one echo's delivery state (identity-keyed: a retry mid-flight
    /// must not repaint a different message with the same text).
    public func setUserMessageState(id: String, _ state: UserMessage.SendState) {
        guard let index = items.firstIndex(where: { $0.id == id }),
            case .user(var message) = items[index]
        else { return }
        message.sendState = state
        items[index] = .user(message)
        // Queued at any point: its turn starts later, wherever it runs. Kept
        // for good, so it never becomes a boundary at its send position.
        if state == .queued { turnBoundaries.deferred.insert(id) }
    }

    /// The message this one replies to; nil takes the quote off.
    public func setReply(of id: String, to target: ReplyTarget?) {
        guard let index = items.firstIndex(where: { $0.id == id }), case .user(var message) = items[index]
        else { return }
        message.replyTo = target
        items[index] = .user(message)
    }

    /// The stored row of a prompt that was drawn without all of it, once its
    /// turn has ended. Reported once.
    public func takeIncompletePromptRow() -> Int? {
        guard !running, let id = incompletePrompt, let rowID = items.first(where: { $0.id == id })?.rowID
        else { return nil }
        incompletePrompt = nil
        return rowID
    }

    /// Give a prompt drawn at its start the quote its stored row has.
    public func adoptReply(from rows: [TranscriptMessage], rowID: Int) {
        guard let target = rows.first(where: { $0.rowID == rowID })?.replyTo,
            let item = items.first(where: { $0.rowID == rowID && $0.replyTarget?.author == .user })
        else { return }
        setReply(of: item.id, to: target)
    }

    /// Surface the accepted next-turn prompt from a resume payload
    /// (`queued: {user}`): after an app relaunch there is no local echo and
    /// the message would be invisible until its turn finally starts. Deduped
    /// only against a surviving queued echo, never completed history.
    public func restoreQueuedPrompt(_ text: String) {
        guard !text.isEmpty else { return }
        let alreadyShown = items.contains { item in
            if case .user(let m) = item { return m.sendState == .queued && m.text == text }
            return false
        }
        guard !alreadyShown else { return }
        appendUserMessage(text, state: .queued)
    }

    /// A new turn starting means the queued prompt drained into it. Echoes
    /// tied to an authority admission follow the queue instead
    /// (`syncEchoesWithQueue`): there the second of two queued prompts is
    /// still waiting when the first one starts.
    private func markQueuedPromptsStarted() {
        for (index, item) in items.enumerated() {
            if case .user(var message) = item, message.sendState == .queued, echoAdmissions[message.id] == nil {
                message.sendState = .sent
                items[index] = .user(message)
            }
        }
    }

    // MARK: Prompts from other devices

    /// Tie an echo to the id it is submitted under, before the submit goes
    /// out: its turn can start before the receipt lands.
    public func bindEcho(_ echoID: String, submissionID: String) {
        promptSubmissions[submissionID] = echoID
    }

    /// This echo's prompt was steered into the running turn.
    public func noteJoinedTurn(_ echoID: String) {
        if unstartedEchoes.contains(echoID) { joinedEchoes.insert(echoID) }
    }

    /// Whether this echo's turn was seen starting.
    public func hasStarted(_ echoID: String) -> Bool { !unstartedEchoes.contains(echoID) }

    private func markPromptStarted(_ echoID: String) {
        unstartedEchoes.removeAll { $0 == echoID }
    }

    /// A turn's human prompt as `message.start` carries it (hermes v1.1.1).
    /// Nil from an older server, and for hidden and backend-started turns.
    private struct StartedPrompt {
        /// `user_text` split at its blank lines, any refs still in it.
        var paragraphs: [String]
        /// `user_attachment_refs`: the staged uploads.
        var refs: [String]
        var text = ""
        var attachments: [MessageAttachment] = []
        var submissionID: String?
        /// Several queued sends, joined by blank lines.
        var isBatch: Bool
        /// The stored row has more than this frame does.
        var isDeferred: Bool

        init?(_ payload: JSONValue) {
            guard payload["display_kind"]?.stringValue == nil else { return nil }
            paragraphs = (payload["user_text"]?.stringValue ?? "").components(separatedBy: "\n\n")
            refs = payload["user_attachment_refs"]?.arrayValue?.compactMap(\.stringValue) ?? []
            submissionID = payload["user_submission_id"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            isBatch = payload["user_prompt_batch"]?.truthy == true
            isDeferred = payload["user_prompt_deferred"]?.truthy == true
            parse()
            // A deferred prompt can come without its text (too long, a voice
            // note): it shows once history is read, but the turn is its own.
            guard isDeferred || !text.isEmpty || !attachments.isEmpty
            else { return nil }
        }

        var raw: String { paragraphs.joined(separator: "\n\n") }

        /// Text and chips the way a stored row reads, so the bubble matches it.
        mutating func parse() {
            let parsed = AttachmentMarkers.parse(
                text: ([raw] + refs).joined(separator: "\n"), rawContent: nil)
            text = parsed.text.trimmingCharacters(in: .whitespacesAndNewlines)
            attachments = parsed.attachments
        }

        /// Takes out one of the sends this prompt joins, with the refs under
        /// its caption. False when it isn't one of them. A send with only
        /// attachments is an empty paragraph, or one of nothing but refs.
        mutating func remove(_ caption: String) -> Bool {
            // A message that ends in a line break leaves it on the next one.
            func trimmed(_ parts: [String]) -> [String] { parts.map { String($0.drop { $0 == "\n" }) } }
            let sent = trimmed(caption.components(separatedBy: "\n\n"))
            let paragraphs = trimmed(self.paragraphs)
            guard paragraphs.count >= sent.count else { return false }
            for start in 0...(paragraphs.count - sent.count) {
                let last = start + sent.count - 1
                guard Array(paragraphs[start..<last]) == Array(sent.dropLast()),
                    paragraphs[last].hasPrefix(sent[sent.count - 1])
                else { continue }
                let below = paragraphs[last].dropFirst(sent[sent.count - 1].count)
                guard below.isEmpty || below.hasPrefix("\n") || caption.isEmpty,
                    AttachmentMarkers.parse(text: "x\n" + below, rawContent: nil).text
                        .trimmingCharacters(in: .whitespacesAndNewlines) == "x"
                else { continue }
                self.paragraphs.removeSubrange(start...last)
                return true
            }
            return false
        }
    }

    /// Whose prompt a `message.start` runs.
    private enum StartedBy {
        /// The frame carries no prompt.
        case unknown
        /// These echoes of this device, in send order. `alone`: nothing else
        /// was drawn for the turn. `moved`: they were moved to where it runs.
        case own([String], alone: Bool, moved: Bool)
        case elsewhere
    }

    /// `message.start`: find this device's echoes of the prompt that starts,
    /// and draw what isn't on screen yet.
    private func showStartedPrompt(_ event: GatewayEvent) -> StartedBy {
        guard let prompt = StartedPrompt(event.payload) else { return .unknown }
        let echoes = unstartedEchoes.compactMap { id -> UserMessage? in
            guard case .user(let message)? = items.first(where: { $0.id == id }) else { return nil }
            return message
        }
        func own(_ ids: [String], with rest: StartedPrompt? = nil) -> StartedBy {
            for id in ids {
                markPromptStarted(id)
                setUserMessageState(id: id, .sent)
            }
            // A queued reply restored after a relaunch has no quote yet.
            if prompt.isDeferred, !prompt.isBatch, let id = ids.first,
                echoes.contains(where: { $0.id == id && $0.replyTo == nil })
            {
                incompletePrompt = id
            }
            let moved = moveBelowPeerPrompts(ids)
            let bubbles = ids + (rest.map { [drawPeerPrompt($0)] } ?? [])
            if bubbles.count > 1 { joinedPrompts.append((bubbles, prompt.text)) }
            return .own(ids, alone: rest == nil, moved: moved)
        }
        let named =
            prompt.submissionID.flatMap { promptSubmissions[$0] }
            ?? event.admissionID.flatMap { echoID(forAdmission: $0) }
        if let named, !prompt.isBatch { return own([named]) }

        // A start that names its submission isn't an echo sent under another
        // one; only a queued prompt restored after a relaunch has none.
        let bound = Set(promptSubmissions.values)
        let candidates = prompt.submissionID == nil ? echoes : echoes.filter { !bound.contains($0.id) }
        func caption(_ echo: UserMessage) -> String {
            echo.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let exact = candidates.filter { caption($0) == prompt.text || caption($0) == prompt.raw }
        // A failed send may have reached the server before the socket dropped.
        if named == nil, let match = exact.first(where: { $0.sendState != .failed }) ?? exact.first {
            return own([match.id])
        }

        // Queued sends that run as one turn are joined by blank lines. The
        // legacy wire joins them too, without saying so.
        if prompt.isBatch || prompt.submissionID == nil {
            var rest = prompt
            let joined = echoes.filter { echo in
                // The authority joins only what it admitted.
                // Replies always run alone.
                guard echo.sendState != .failed, echo.replyTo == nil,
                    prompt.submissionID == nil || echoAdmissions[echo.id] != nil || !bound.contains(echo.id)
                else { return false }
                return (!echo.text.isEmpty || !echo.attachments.isEmpty) && rest.remove(caption(echo))
            }
            let ids = joined.map(\.id)
            // Reworded: what the others sent can't be told apart.
            if let named, !ids.contains(named) { return own([named] + ids) }
            if !ids.isEmpty {
                // The frame doesn't say whose the staged uploads are. They are
                // the others' when none of ours has any.
                if !joined.allSatisfy(\.attachments.isEmpty) { rest.refs = [] }
                rest.parse()
                return own(ids, with: rest.text.isEmpty && rest.attachments.isEmpty ? nil : rest)
            }
        }

        if prompt.submissionID == nil,
            case .user(let last)? = items.last(where: { item in
                if case .notice = item { return false }
                return true
            })
        {
            // Nothing names the sender. The newest prompt, accepted and still
            // unanswered, is this turn's: sent here (the server may have
            // reworded it), or on a history page read after the turn began.
            if last.sendState == .sent, !joinedEchoes.contains(last.id), echoes.contains(where: { $0.id == last.id }) {
                return own([last.id])
            }
            if last.rowID != nil, last.text == prompt.text { return .elsewhere }
        }
        if inflightPromptShown || prompt.submissionID.map(storedSubmissions.contains) == true { return .elsewhere }
        if !prompt.text.isEmpty || !prompt.attachments.isEmpty { drawPeerPrompt(prompt) }
        return .elsewhere
    }

    @discardableResult
    private func drawPeerPrompt(_ prompt: StartedPrompt) -> String {
        sealOpenBubble()
        let id = nextLiveID("user")
        items.append(.user(UserMessage(id: id, text: prompt.text, attachments: prompt.attachments, timestamp: clock())))
        peerPrompts[id] = prompt.submissionID
        // Joined sends are never replies.
        incompletePrompt = prompt.isDeferred && !prompt.isBatch ? id : nil
        if let submissionID = prompt.submissionID, promptSubmissions[submissionID] == nil { promptSubmissions[submissionID] = id }
        lastError = nil
        return id
    }

    /// Echoes are drawn where they were sent. When another device's prompt ran
    /// in between, that puts them above it: move them to where they run.
    private func moveBelowPeerPrompts(_ echoIDs: [String]) -> Bool {
        guard let first = items.firstIndex(where: { echoIDs.contains($0.id) }), first >= hydratedCount,
            let peer = items.lastIndex(where: { peerPrompts.keys.contains($0.id) }), peer > first
        else { return false }
        sealOpenBubble()
        let moved = items.filter { echoIDs.contains($0.id) }
        items.removeAll { echoIDs.contains($0.id) }
        items.append(contentsOf: moved)
        for id in echoIDs.dropFirst() { turnBoundaries.deferred.insert(id) }
        if let lead = moved.first?.id {
            turnBoundaries.deferred.remove(lead)
            turnStarts[lead] = clock()
        }
        reindexAfterMutation()
        return true
    }

    // MARK: Shared queue (session authority)

    /// Tie a sent echo to the admission the owner gave it, so the queue can
    /// show it while it waits and its bubble appears once it runs.
    public func bindEcho(_ echoID: String, admissionID: String) {
        echoAdmissions[echoID] = admissionID
        syncEchoesWithQueue()
    }

    public func admissionID(forEcho echoID: String) -> String? {
        echoAdmissions[echoID]
    }

    /// The queue row this echo is waiting as, or nil once it runs (or when it
    /// isn't an authority admission). A waiting echo is shown in the queue,
    /// not the transcript.
    public func waitingRow(forEcho echoID: String) -> QueuedPrompt? {
        guard let admission = echoAdmissions[echoID] else { return nil }
        return queue.first { $0.admissionID == admission && $0.status == .queued }
    }

    /// The echo bound to an admission, if this device sent it.
    public func echoID(forAdmission admissionID: String) -> String? {
        echoAdmissions.first { $0.value == admissionID }?.key
    }

    /// The old admission can be cancelled before the owner replies. Keep
    /// its echo in place until a replacement wins or every edit fails.
    public func editQueuedEcho(
        admissionID: String, text: String, submit: @MainActor () async throws -> String
    ) async rethrows {
        pendingEdits[admissionID, default: PendingEdit()].requests += 1
        defer {
            pendingEdits[admissionID]?.requests -= 1
            if pendingEdits[admissionID]?.requests == 0,
                pendingEdits.removeValue(forKey: admissionID)?.cancelled == true
            {
                retireCancelledAdmission(admissionID)
            }
        }
        let replacement = try await submit()
        if let echoID = echoID(forAdmission: admissionID) {
            replaceEcho(echoID, text: text, admissionID: replacement)
        }
    }

    /// After `prompt.replace_queued`: the echo now stands for the new
    /// admission and its edited text.
    public func replaceEcho(_ echoID: String, text: String, admissionID: String) {
        echoAdmissions[echoID] = admissionID
        if let index = items.firstIndex(where: { $0.id == echoID }), case .user(var message) = items[index] {
            message.text = text
            items[index] = .user(message)
        }
        syncEchoesWithQueue()
    }

    private func syncEchoesWithQueue() {
        for (echoID, admission) in echoAdmissions {
            guard let row = queue.first(where: { $0.admissionID == admission }) else { continue }
            setUserMessageState(id: echoID, row.status == .queued ? .queued : .sent)
        }
    }

    /// A queued admission left the queue without running (removed or
    /// replaced): drop this device's echo of it, unless a replace already
    /// moved the echo to the new admission.
    private func retireCancelledAdmission(_ admission: String) {
        waitingAdmissions.remove(admission)
        guard let echoID = echoID(forAdmission: admission) else { return }
        if pendingEdits[admission] != nil {
            pendingEdits[admission]?.cancelled = true
            return
        }
        removeEcho(echoID)
    }

    /// Visible one-liner in the transcript (blocking-prompt expiry and other
    /// client-side conditions the user must not miss).
    public func appendNotice(_ text: String, level: SystemNotice.Level = .info) {
        items.append(.notice(SystemNotice(id: nextLiveID("notice"), text: text, level: level)))
    }

    /// The resume's `todo_state`: a list, or nil for `null` (no list).
    public func seedTodos(_ state: TodoState?) {
        guard let state else {
            todos = nil
            return
        }
        applyTodos(state)
    }

    /// One usage frame: a nested usage view replaces `sessionUsage` (the
    /// counters are session-cumulative); the deadline follows
    /// `UsageTick.merged(into:)`. Also the entry point for the resume's
    /// `info.usage` and for `session.stats`.
    public func applyUsageTick(_ tick: UsageTick) {
        if let usage = tick.usage { sessionUsage = usage }
        cacheWarmUntil = tick.merged(into: cacheWarmUntil)
        usageRevision += 1
    }

    /// `turn_started_at` from a mid-turn resume: the running turn started
    /// then, not at its first row on screen.
    public func seedTurnStart(_ date: Date) {
        guard let key = WorkLog.turnKey(in: items, boundaries: currentBoundaries()) else { return }
        turnStarts[key] = date
    }

    /// The store's boundaries plus every echo still waiting in the shared
    /// queue (the view draws those at zero height: `waitingRow(forEcho:)`).
    private func currentBoundaries() -> TurnBoundaries {
        var boundaries = turnBoundaries
        for echoID in echoAdmissions.keys where waitingRow(forEcho: echoID) != nil {
            boundaries.deferred.insert(echoID)
        }
        return boundaries
    }

    /// `message.start`: the deferred prompt this turn runs, if any. Exact on
    /// the session authority (the frame's admission); on the legacy wire the
    /// oldest prompt still marked queued (they drain in order).
    private func deferredEcho(startedBy event: GatewayEvent) -> String? {
        let boundaries = currentBoundaries()
        let anchored = Set(boundaries.anchors.values)
        if let admission = event.admissionID {
            guard let echoID = echoID(forAdmission: admission),
                boundaries.deferred.contains(echoID), !anchored.contains(echoID)
            else { return nil }
            return echoID
        }
        for item in items {
            if case .user(let message) = item, message.sendState == .queued,
                echoAdmissions[message.id] == nil, boundaries.deferred.contains(message.id),
                !anchored.contains(message.id)
            {
                return message.id
            }
        }
        return nil
    }

    /// A backend-started turn's header (`message.start` with a turn-opening
    /// `display_kind`), drawn as its persisted row will be.
    private func appendTurnHeader(_ payload: JSONValue) {
        guard let kind = payload["display_kind"]?.stringValue,
            Self.turnOpeningDisplayKinds.contains(kind),
            let text = payload["display_text"]?.stringValue?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            !text.isEmpty
        else { return }
        sealOpenBubble()
        items.append(.notice(SystemNotice(id: nextLiveID("notice"), text: text, opensTurn: true)))
    }

    private func recomputeWorkFolds() {
        let computed = WorkLog.folds(
            in: items, running: running, starts: turnStarts, ends: turnEnds,
            boundaries: currentBoundaries())
        // One boundary per echo makes keys unique. Should two folds ever
        // share a key, the later one is dropped (its work stays visible)
        // rather than mapped onto the earlier fold's id, where it would draw
        // at zero height and open only with the other turn's fold.
        var seen = Set<String>()
        let folds = computed.filter { seen.insert($0.id).inserted }
        assert(folds.count == computed.count, "duplicate work-fold keys")
        let byID = Dictionary(folds.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard byID != workFolds else { return }
        workFolds = byID
        var byItem: [String: String] = [:]
        for fold in folds {
            for itemID in fold.itemIDs { byItem[itemID] = fold.id }
        }
        workFoldByItem = byItem
        workFoldRevision += 1
    }

    private func applyTodos(_ state: TodoState) {
        todos = todos.map { $0.applying(state) } ?? state
    }

    /// A live plugin card, once: a card already on screen (live or hydrated)
    /// with the same plugin and card id is the same card.
    private func appendPluginCard(_ card: PluginCard) {
        let shown = items.contains { item in
            if case .notice(let notice) = item { return notice.pluginCardKey == card.key }
            return false
        }
        guard !shown else { return }
        items.append(
            .notice(SystemNotice(id: nextLiveID("card"), text: card.noticeLine, pluginCardKey: card.key)))
    }

    /// `review.summary`: the server's localized line with its leading emoji
    /// stripped (Desktop `status.ts:250-288`). Not persisted, so a reopened
    /// chat drops it, as Desktop does after a reload.
    private func appendReviewSummary(_ text: String) {
        let line = Self.strippingLeadingEmoji(text)
        guard !line.isEmpty else { return }
        items.append(.notice(SystemNotice(id: nextLiveID("review"), text: line, level: .review)))
    }

    /// `text` without its leading emoji and the whitespace around them.
    /// Digits, `#`, `*` and quotes stay: they are emoji only as keycap
    /// sequences (`3️⃣`), which go.
    static func strippingLeadingEmoji(_ text: String) -> String {
        let rest = text.drop { $0.isWhitespace || isEmoji($0) }
        return String(rest).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isEmoji(_ character: Character) -> Bool {
        let scalars = character.unicodeScalars
        guard let first = scalars.first, first.properties.isEmoji else { return false }
        // A bare ASCII digit, `#` or `*` is emoji-capable but is text; with a
        // variation selector or keycap mark it is an emoji sequence.
        return scalars.count > 1 || first.properties.isEmojiPresentation || !first.isASCII
    }

    // MARK: Event reduction

    public func apply(_ event: GatewayEvent) {
        switch event.type {
        case GatewayEvent.Kind.promptSuggestion:
            // A replayed or late one names an older turn.
            guard let text = event.payload["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                !text.isEmpty, let turnID = event.payload["turn_id"]?.stringValue, turnID == suggestionTurnID
            else { return }
            suggestion = text

        case GatewayEvent.Kind.messageStart:
            let starting = !running
            let turnID = event.payload["turn_id"]?.stringValue
            let replayed = turnID != nil && turnID == lastStartTurnID
            if !replayed { sealedToolRows.removeAll() }
            if let turnID { lastStartTurnID = turnID }
            if !replayed {
                suggestion = nil
                suggestionTurnID = turnID
            }
            // Read before the prompt's echo stops being marked queued.
            var deferredEcho = replayed ? nil : deferredEcho(startedBy: event)
            var fromElsewhere = false
            var redrawn = false
            switch replayed ? .unknown : showStartedPrompt(event) {
            case .unknown: break
            case .own(let ids, let alone, let didMove):
                redrawn = didMove || !alone
                let boundaries = currentBoundaries()
                deferredEcho = ids.first {
                    !redrawn && boundaries.deferred.contains($0)
                        && !boundaries.anchors.values.contains($0)
                }
            case .elsewhere:
                fromElsewhere = true
                deferredEcho = nil
            }
            running = true
            turnTextRendered = false
            if starting || !replayed { lastTurnOutcome = nil }
            if !replayed {
                inflightPromptShown = false
                unstartedEchoes.removeAll { joinedEchoes.contains($0) }
                joinedEchoes.removeAll()
            }
            // Another device's prompt running says nothing about ours.
            if !fromElsewhere { markQueuedPromptsStarted() }
            if !replayed { appendTurnHeader(event.payload) }
            let hadOpenBubble = openBubbleIndex != nil
            let bubbleIndex = openBubble()
            // A prompt sent mid-turn runs now: its turn begins here, not
            // where its echo was drawn.
            if let deferredEcho, !hadOpenBubble {
                turnBoundaries.anchors[items[bubbleIndex].id] = deferredEcho
                turnBoundaries.deferred.insert(deferredEcho)
                turnStarts[deferredEcho] = clock()
            }
            // A turn is live again: whatever it continues unfolds while it
            // runs. A new boundary closes the turn before it.
            if starting || deferredEcho != nil || fromElsewhere || redrawn { recomputeWorkFolds() }

        case GatewayEvent.Kind.messageDelta:
            appendToBubble(text: event.payload["text"]?.stringValue ?? "")

        case GatewayEvent.Kind.reasoningDelta, GatewayEvent.Kind.thinkingDelta:
            appendToBubble(reasoning: event.payload["text"]?.stringValue ?? "")

        case GatewayEvent.Kind.messageInterim:
            sealInterim(event.payload)

        case GatewayEvent.Kind.messageComplete:
            // A queued admission that was cancelled or replaced never ran: its
            // completion only retires the row. Treating it as the turn's end
            // would seal the bubble of whatever turn is running. A `steered`
            // settle is always a row retirement: the steer's text joined a
            // running turn, and the settle trails that turn's own complete
            // (often after the next turn has started). Only a cancel can be a
            // turn's end too — an interrupt of the running turn — so it ends
            // nothing only when its row was still waiting.
            let admission = event.payload["admission_id"]?.stringValue
            let outcome = event.payload["outcome"]?.stringValue
            if event.isPausedCompletion {
                // An interrupted turn its interrupter will continue: seal the
                // bubble but leave `running` to the continuing turn.
                sealOpenBubble()
                inflightPromptShown = false
                stampPersistedTurn(event.persistedTurn)
            } else if let admission, outcome == "steered" {
                waitingAdmissions.remove(admission)
                if let echoID = echoID(forAdmission: admission) { markPromptStarted(echoID) }
            } else if let admission, outcome == "cancelled",
                waitingAdmissions.contains(admission)
            {
                retireCancelledAdmission(admission)
            } else {
                completeTurnMessage(event.payload)
                inflightPromptShown = false
                stampPersistedTurn(event.persistedTurn)
                // The store didn't take the reply (a full disk, say): it is
                // on screen now but gone after a reload, so say so.
                if event.unsavedCause != nil {
                    appendNotice(event.completionWarning ?? Self.unsavedReplyNotice, level: .error)
                }
            }

        case GatewayEvent.Kind.toolGenerating:
            let name = event.payload["name"]?.stringValue
            generatingToolName = TodoState.isTodoTool(name) ? nil : (name ?? "tool")

        case GatewayEvent.Kind.toolStart:
            generatingToolName = nil
            // The todo tool draws no row (Desktop: a silent tool); its list
            // shows above the composer, and it doesn't split the bubble.
            guard !TodoState.isTodoTool(event.payload["name"]?.stringValue) else { break }
            // Tool rows are their own transcript items: seal any open bubble
            // so text streamed after the tool opens a NEW bubble below the
            // row — matching desktop's interleaved ordering. (Empty sealed
            // bubbles simply render as nothing.)
            sealOpenBubble()
            startTool(event.payload)

        case GatewayEvent.Kind.toolProgress:
            progressTool(event.payload)

        case GatewayEvent.Kind.toolComplete:
            generatingToolName = nil
            if TodoState.isTodoTool(event.payload["name"]?.stringValue) {
                if let state = TodoState(json: event.payload) { applyTodos(state) }
                break
            }
            completeTool(event.payload)

        case GatewayEvent.Kind.todoUpdated:
            if let state = TodoState(json: event.payload) { applyTodos(state) }

        case GatewayEvent.Kind.sessionInfo:
            applySessionInfo(event.payload)

        // A session authority raises approval and single clarify prompts as
        // events carrying `prompt_id` (answered by approval/clarify.respond),
        // not as server requests; `*.settled` closes them for every viewer.
        // The contract-6 events of the same names (`request_id`, no
        // `prompt_id`) come from a backend below Chat's minimum and stay
        // ignored.
        case GatewayEvent.Kind.approvalRequest where event.payload["prompt_id"] != nil:
            if let prompt = ApprovalRequest(event: event) { pendingApproval = prompt }

        case GatewayEvent.Kind.clarifyRequest where event.payload["prompt_id"] != nil:
            if let prompt = ClarifyRequest(event: event) { pendingClarify = prompt }

        case GatewayEvent.Kind.approvalSettled:
            let id = event.payload["prompt_id"]?.stringValue ?? event.payload["request_id"]?.stringValue
            if let id, pendingApproval?.serverRequestID == nil, pendingApproval?.requestID == id {
                pendingApproval = nil
            }

        case GatewayEvent.Kind.clarifySettled:
            let id = event.payload["prompt_id"]?.stringValue ?? event.payload["request_id"]?.stringValue
            if let id, pendingClarify?.serverRequestID == nil, pendingClarify?.requestID == id {
                pendingClarify = nil
            }

        case GatewayEvent.Kind.btwComplete:
            // A /btw answer: the running turn keeps going, so it lands as a
            // note rather than an assistant bubble.
            let answer = event.payload["text"]?.stringValue ?? ""
            if let question = event.payload["question"]?.stringValue, !question.isEmpty {
                // The question as sent: its files are ref lines after the text.
                let asked = AttachmentMarkers.parse(text: question, rawContent: nil)
                let files = asked.attachments.map(\.filename).joined(separator: ", ")
                appendNotice("/btw \(asked.text)" + (files.isEmpty ? "" : " (\(files))") + "\n\n\(answer)")
            } else {
                appendNotice("/btw\n\n\(answer)")
            }

        case GatewayEvent.Kind.sessionTitle:
            if let newTitle = event.payload["title"]?.stringValue, !newTitle.isEmpty {
                title = newTitle
            }

        case GatewayEvent.Kind.serverRequest:
            applyServerRequest(event)

        case GatewayEvent.Kind.requestCancel:
            if let cancel = ServerRequestCancel(event: event) {
                withdrawServerRequest(id: cancel.id)
            }

        case GatewayEvent.Kind.connectionRequest:
            if let request = ConnectionRequest(event: event) {
                pendingConnection = request
            }

        case GatewayEvent.Kind.connectionUpdate:
            // Every frame carries the full snapshot; the card only needs to
            // know when its operation is over.
            if let pending = pendingConnection,
                event.payload["op_id"]?.stringValue == pending.opID,
                event.payload["settled"]?.boolValue == true
            {
                pendingConnection = nil
            }

        case GatewayEvent.Kind.sessionUsage:
            if let tick = UsageTick(payload: event.payload) { applyUsageTick(tick) }

        case GatewayEvent.Kind.error:
            let text = event.payload["message"]?.stringValue
                ?? event.payload["error"]?.stringValue
                ?? "Unknown server error"
            items.append(.notice(SystemNotice(id: nextLiveID("error"), text: text, level: .error)))

        case GatewayEvent.Kind.notificationShow:
            if let text = event.payload["message"]?.stringValue
                ?? event.payload["text"]?.stringValue
            {
                items.append(.notice(SystemNotice(id: nextLiveID("notice"), text: text)))
            }

        case GatewayEvent.Kind.pluginCard:
            if let card = PluginCard(payload: event.payload) { appendPluginCard(card) }

        case GatewayEvent.Kind.reviewSummary:
            if let text = event.payload["text"]?.stringValue { appendReviewSummary(text) }

        default:
            if event.type.hasPrefix(GatewayEvent.Kind.subagentPrefix) {
                applySubagent(event)
            }
            // Unknown event types are silently tolerated (open set).
        }
    }

    // MARK: Prompt clearing (call after a response is confirmed delivered)

    // Identity-guarded: while a response RPC is suspended, a NEWER request
    // can replace the pending one (actor reentrancy) — the old response must
    // not clear a prompt it didn't answer. Approval has no request_id (at
    // most one in flight per session), so it matches by value.

    public func clearApproval(matching request: ApprovalRequest) {
        if pendingApproval == request { pendingApproval = nil }
    }

    public func clearClarify(requestID: String) {
        if pendingClarify?.requestID == requestID { pendingClarify = nil }
    }

    public func clearSudo(requestID: String) {
        if pendingSudo?.requestID == requestID { pendingSudo = nil }
    }

    public func clearSecret(requestID: String) {
        if pendingSecret?.requestID == requestID { pendingSecret = nil }
    }

    public func clearConnection(opID: String) {
        if pendingConnection?.opID == opID { pendingConnection = nil }
    }

    // MARK: Server requests

    /// Put a routed server request on its card. MercuryKit only routes the
    /// methods Chat answers, and only displayable ones; anything else that
    /// reaches here is ignored rather than guessed at.
    private func applyServerRequest(_ event: GatewayEvent) {
        guard let request = ServerRequest(event: event) else { return }
        switch request.method {
        case ServerRequest.Method.approval:
            if let prompt = ApprovalRequest(serverRequest: request) { pendingApproval = prompt }
        case ServerRequest.Method.clarify:
            if let prompt = ClarifyRequest(serverRequest: request) { pendingClarify = prompt }
        case ServerRequest.Method.sudo:
            if let prompt = SudoRequest(serverRequest: request) { pendingSudo = prompt }
        case ServerRequest.Method.secret:
            if let prompt = SecretRequest(serverRequest: request) { pendingSecret = prompt }
        default:
            break
        }
    }

    /// `request.cancel`: the backend withdrew one request (timeout, answered
    /// elsewhere, interrupted, …). Clear only the card it names.
    private func withdrawServerRequest(id: String) {
        if pendingApproval?.serverRequestID == id { pendingApproval = nil }
        if pendingClarify?.serverRequestID == id { pendingClarify = nil }
        if pendingSudo?.serverRequestID == id { pendingSudo = nil }
        if pendingSecret?.serverRequestID == id { pendingSecret = nil }
    }

    /// An authoritative `open_requests` snapshot (#94): every card whose
    /// request the backend no longer lists was resolved while we weren't
    /// listening — its `request.cancel` is never re-sent — so clear it.
    /// The connection card is `pending_connection`'s, not this list's.
    public func reconcileServerRequests(keeping openIDs: Set<String>) {
        func stale(_ id: String?) -> Bool { id.map { !openIDs.contains($0) } ?? false }
        if stale(pendingApproval?.serverRequestID) { pendingApproval = nil }
        if stale(pendingClarify?.serverRequestID) { pendingClarify = nil }
        if stale(pendingSudo?.serverRequestID) { pendingSudo = nil }
        if stale(pendingSecret?.serverRequestID) { pendingSecret = nil }
    }

    /// The same for a session authority's prompts, which aren't requests.
    public func reconcileAuthorityPrompts(keeping promptIDs: Set<String>) {
        if let shown = pendingApproval, shown.serverRequestID == nil, !promptIDs.contains(shown.requestID ?? "") {
            pendingApproval = nil
        }
        if let shown = pendingClarify, shown.serverRequestID == nil, !promptIDs.contains(shown.requestID) {
            pendingClarify = nil
        }
    }

    // MARK: Assistant bubbles

    @discardableResult
    private func openBubble() -> Int {
        if let index = openBubbleIndex { return index }
        items.append(
            .assistant(
                AssistantMessage(
                    id: nextLiveID("assistant"), isStreaming: true, timestamp: Date())))
        openBubbleIndex = items.count - 1
        return items.count - 1
    }

    private func sealOpenBubble() {
        guard let index = openBubbleIndex, case .assistant(var bubble) = items[index] else {
            openBubbleIndex = nil
            return
        }
        bubble.isStreaming = false
        items[index] = .assistant(bubble)
        openBubbleIndex = nil
    }

    private func appendToBubble(text: String = "", reasoning: String = "") {
        guard !text.isEmpty || !reasoning.isEmpty else { return }
        let index = openBubbleIndex ?? openBubble()
        guard case .assistant(var bubble) = items[index] else { return }
        bubble.text += text
        bubble.reasoning += reasoning
        items[index] = .assistant(bubble)
        if !text.isEmpty { turnTextRendered = true }
    }

    /// `message.interim {text, already_streamed}` seals the current bubble;
    /// more bubbles may follow within the same turn.
    private func sealInterim(_ payload: JSONValue) {
        let index = openBubbleIndex ?? openBubble()
        guard case .assistant(var bubble) = items[index] else { return }
        if payload["already_streamed"]?.truthy != true,
            let text = payload["text"]?.stringValue, !text.isEmpty
        {
            bubble.text = text
            turnTextRendered = true
        }
        bubble.isStreaming = false
        bubble.isInterim = true
        items[index] = .assistant(bubble)
        openBubbleIndex = nil
    }

    /// `message.complete` — terminal for this message (the turn may chain;
    /// `session.info.running == false` is the true end-of-turn).
    /// Shown when an unsaved `message.complete` carries no `warning` of its own.
    static let unsavedReplyNotice =
        "This reply wasn't saved, so it won't be here after a reload. Check the server's free disk space."

    private func completeTurnMessage(_ payload: JSONValue) {
        let status = payload["status"]?.stringValue
        let finalText = payload["text"]?.stringValue ?? ""
        lastTurnOutcome =
            if status == "error" {
                .failed
            } else if status == "interrupted" || payload["outcome"]?.stringValue == "cancelled" {
                .stopped
            } else {
                .finished
            }

        var index = openBubbleIndex
        if index == nil, !finalText.isEmpty {
            index = openBubble()
        }

        if let index, case .assistant(var bubble) = items[index] {
            if status == "error" {
                // Keep partial streamed text; surface the error alongside.
                // `partial: true` means the backend streamed `text` as
                // deltas — it's the whole turn's text, so when those deltas
                // landed here it is already on screen, possibly split across
                // bubbles sealed at tool boundaries, and copying it into this
                // (often fresh, empty) bubble would duplicate it. But when
                // none of this turn's text reached the transcript (the deltas
                // were lost in an unreplayed reconnect gap), `text` is the
                // only copy of the answer: keep it (#110).
                let errorText = payload["error"]?.stringValue ?? "The turn failed."
                let alreadyRendered = payload["partial"]?.truthy == true && turnTextRendered
                if !alreadyRendered, bubble.text.isEmpty, !finalText.isEmpty {
                    bubble.text = finalText
                }
                bubble.error = errorText
                lastError = errorText
            } else if bubble.text.isEmpty, !finalText.isEmpty {
                // Nothing streamed into this bubble (non-streaming provider,
                // or a reconnect ate the deltas): use the final text. When
                // text DID stream, keep it — `text` here is the whole turn's
                // reply, and earlier bubbles sealed at tool boundaries
                // already hold their parts of it.
                bubble.text = finalText
            }
            bubble.isStreaming = false
            items[index] = .assistant(bubble)
        } else if status == "error" {
            let errorText = payload["error"]?.stringValue ?? "The turn failed."
            lastError = errorText
            items.append(
                .notice(SystemNotice(id: nextLiveID("error"), text: errorText, level: .error)))
        }
        openBubbleIndex = nil

        if let tick = UsageTick(usage: payload["usage"]) { applyUsageTick(tick) }
    }

    /// `persisted_turn` on `message.complete`: stamp the newest turn's echo
    /// (`user_row_id`) and final reply (`final_assistant_row_id`, its newest
    /// assistant item with content), so a reply that just finished can be
    /// branched from before any re-hydrate. An item that already has a row
    /// id keeps it. Stamped ids are NOT marked known: the hydrated row must
    /// still count as new (#89), and the stamped echo claims it by id in
    /// `hydrate`.
    ///
    /// The echo is found by turn identity, not position: a turn a queued
    /// prompt started is keyed by that prompt (whose echo sits in the
    /// previous segment), and any other turn's echo is its segment's lead.
    /// A prompt queued during the turn is the segment's first user item but
    /// NOT its echo: stamping it dropped the still-waiting prompt on
    /// re-hydrate. No qualifying echo (a backend-started turn) → no stamp.
    private func stampPersistedTurn(_ turn: PersistedTurn?) {
        let boundaries = currentBoundaries()
        guard let turn, turn.userRowID != nil || turn.finalAssistantRowID != nil,
            let segment = WorkLog.segments(of: items, boundaries).last
        else { return }
        if let userRowID = turn.userRowID,
            let index = turnEchoIndex(segment, boundaries),
            case .user(var echo) = items[index], echo.rowID == nil
        {
            echo.rowID = userRowID
            items[index] = .user(echo)
        }
        if let replyRowID = turn.finalAssistantRowID,
            let index = segment.range.last(where: { index in
                if case .assistant(let reply) = items[index] {
                    return !reply.text.isEmpty || !reply.reasoning.isEmpty
                }
                return false
            }),
            case .assistant(var reply) = items[index], reply.rowID == nil
        {
            reply.rowID = replyRowID
            items[index] = .assistant(reply)
        }
        recomputeForkMarker()
    }

    /// The user item that started `segment`'s turn, if it has one that can
    /// be stamped: never a queued or failed echo, and a deferred echo only
    /// as the queued prompt that started this very turn.
    private func turnEchoIndex(_ segment: WorkLog.Segment, _ boundaries: TurnBoundaries) -> Int? {
        let stampable = { (message: UserMessage) in
            message.sendState != .queued && message.sendState != .failed
        }
        if Set(boundaries.anchors.values).contains(segment.key) {
            guard let index = items.firstIndex(where: { $0.id == segment.key }),
                case .user(let echo) = items[index], stampable(echo)
            else { return nil }
            return index
        }
        let lead = segment.range.lowerBound
        guard case .user(let echo) = items[lead], stampable(echo),
            !boundaries.deferred.contains(echo.id)
        else { return nil }
        return lead
    }

    // MARK: Tool rows

    /// Human-readable text for a tool `args` / `result` field. Non-verbose
    /// gateway sessions (Mercury never enables verbose, so there is no
    /// `args_text` / `result_text`) send args as a JSON object and the
    /// result as whatever `json.loads` produced — a string when the tool
    /// returned plain text, otherwise an object/array. Strings pass through;
    /// structured values are pretty-printed; null and `{}` render as nothing.
    static func displayText(_ value: JSONValue?) -> String? {
        guard let value else { return nil }
        switch value {
        case .null:
            return nil
        case .string(let text):
            return text.isEmpty ? nil : text
        case .object(let dict) where dict.isEmpty:
            return nil
        case .array(let items) where items.isEmpty:
            return nil
        default:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            guard let data = try? encoder.encode(value) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
    }

    private func startTool(_ payload: JSONValue) {
        let toolID = payload["tool_id"]?.stringValue ?? nextLiveID("toolid")
        let row = ToolActivity(
            id: nextLiveID("tool"),
            toolID: toolID,
            name: payload["name"]?.stringValue ?? "tool",
            context: payload["context"]?.stringValue ?? payload["preview"]?.stringValue,
            argsText: payload["args_text"]?.stringValue ?? Self.displayText(payload["args"]),
            isRunning: true,
            timestamp: Date())
        items.append(.tool(row))
        toolRowIndex[toolID] = items.count - 1
    }

    private func progressTool(_ payload: JSONValue) {
        guard let toolID = payload["tool_id"]?.stringValue,
            let index = toolRowIndex[toolID],
            case .tool(var row) = items[index]
        else { return }
        if let context = payload["message"]?.stringValue
            ?? payload["context"]?.stringValue ?? payload["text"]?.stringValue
        {
            row.context = context
        }
        items[index] = .tool(row)
    }

    private func completeTool(_ payload: JSONValue) {
        guard let toolID = payload["tool_id"]?.stringValue else { return }
        // A tool.complete for a row we never saw start (reconnect mid-turn)
        // creates the row collapsed.
        let index: Int
        if let existing = toolRowIndex[toolID] {
            index = existing
        } else if let id = sealedToolRows[toolID], let sealed = items.lastIndex(where: { $0.id == id }) {
            index = sealed
        } else {
            startTool(payload)
            index = items.count - 1
        }
        guard case .tool(var row) = items[index] else { return }
        if let name = payload["name"]?.stringValue { row.name = name }
        row.summary = payload["summary"]?.stringValue ?? row.summary
        row.resultText = payload["result_text"]?.stringValue
            ?? Self.displayText(payload["result"])
            ?? row.resultText
        row.inlineDiff = payload["inline_diff"]?.stringValue ?? row.inlineDiff
        row.durationSeconds = payload["duration_s"]?.doubleValue ?? row.durationSeconds
        if row.argsText == nil {
            row.argsText = payload["args_text"]?.stringValue ?? Self.displayText(payload["args"])
        }
        row.isRunning = false
        items[index] = .tool(row)
        sealedToolRows[toolID] = row.id
        toolRowIndex.removeValue(forKey: toolID)
    }

    // MARK: Subagents (v1: flattened, labeled rows)

    private func applySubagent(_ event: GatewayEvent) {
        let payload = event.payload
        let key = payload["subagent_id"]?.stringValue
            ?? "task-\(payload["task_index"]?.intValue ?? 0)"
        let label = subagentLabel(payload)

        switch event.type {
        case "subagent.start":
            let row = ToolActivity(
                id: nextLiveID("subagent"),
                name: "subagent",
                context: payload["goal"]?.stringValue ?? payload["text"]?.stringValue,
                isRunning: true,
                subagentLabel: label,
                subagentID: key,
                timestamp: Date())
            items.append(.tool(row))
            subagentRowIndex[key] = items.count - 1

        case "subagent.tool":
            guard let index = subagentRowIndex[key], case .tool(var row) = items[index]
            else { return }
            let toolName = payload["tool_name"]?.stringValue ?? "tool"
            let preview = payload["tool_preview"]?.stringValue
                ?? payload["text"]?.stringValue ?? ""
            row.context = preview.isEmpty ? toolName : "\(toolName): \(preview)"
            items[index] = .tool(row)

        case "subagent.complete":
            guard let index = subagentRowIndex.removeValue(forKey: key),
                case .tool(var row) = items[index]
            else { return }
            row.summary = payload["summary"]?.stringValue
                ?? payload["text"]?.stringValue ?? row.context
            row.durationSeconds = payload["duration_seconds"]?.doubleValue
            row.isRunning = false
            items[index] = .tool(row)

        default:
            break  // subagent.thinking and friends: no v1 rendering
        }
    }

    private func subagentLabel(_ payload: JSONValue) -> String {
        let index = payload["task_index"]?.intValue ?? 0
        let count = payload["task_count"]?.intValue ?? 1
        return count > 1 ? "Subagent \(index + 1)/\(count)" : "Subagent"
    }

    // MARK: session.info

    /// A fallback title for a chat whose resume carried none (a fresh
    /// branch's info is lazy): the resume handle's or the listed row's.
    /// Never replaces a title already set; a later `session.info` or
    /// `session.title` still wins.
    public func seedTitle(_ candidate: String?) {
        guard title == nil, let candidate, !candidate.isEmpty else { return }
        title = candidate
    }

    private func applySessionInfo(_ payload: JSONValue) {
        // Ignore lazy placeholders (no real state yet).
        if payload["lazy"]?.truthy == true { return }

        if let newTitle = payload["title"]?.stringValue, !newTitle.isEmpty { title = newTitle }
        if let newModel = payload["model"]?.stringValue, !newModel.isEmpty { model = newModel }
        if let value = payload["provider"]?.stringValue, !value.isEmpty { provider = value }
        if let value = payload["reasoning_effort"]?.stringValue, !value.isEmpty {
            reasoningEffort = value
        }
        if let value = payload["yolo"]?.boolValue { yolo = value }
        if let value = payload["approval_mode"]?.stringValue, !value.isEmpty { approvalMode = value }
        if let held = QueuedPrompt.queueHeld(from: payload) { queueHeld = held }
        if let rows = QueuedPrompt.list(from: payload) {
            queue = rows
            for row in rows {
                if row.status == .queued {
                    waitingAdmissions.insert(row.admissionID)
                } else {
                    waitingAdmissions.remove(row.admissionID)
                }
            }
            syncEchoesWithQueue()
        }
        if let profile = payload["profile_name"]?.stringValue, !profile.isEmpty {
            profileName = profile
        }
        if let stored = payload["stored_session_id"]?.stringValue, !stored.isEmpty {
            storedSessionID = stored
        }

        guard let runningFlag = payload["running"] else { return }
        // True end-of-turn: seal any open bubble, clear transient state.
        setRunning(runningFlag.truthy)
    }
}

extension PluginCard {
    /// How a card reads in the transcript. Mercury can't run the desktop
    /// plugin that draws its body, so it shows the text fallback, named by
    /// its plugin.
    var noticeLine: String { "\(pluginID): \(text)" }
}

extension GatewayEvent.Kind {
    /// `{text, turn_id}`: the likely next message after the turn `turn_id`.
    public static let promptSuggestion = "prompt.suggestion"
}
