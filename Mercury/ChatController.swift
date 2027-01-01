import ChatCore
import Foundation
import MercuryKit
import Observation
import os

/// Legacy attachments are consumed by the next submit on the runtime,
/// including sends from another window or Voice. The authority uses explicit paths.
@MainActor
enum RuntimeSubmissionQueue {
    private struct Runtime: Hashable {
        let connection: ObjectIdentifier
        let id: String
    }
    private static var waiters: [Runtime: [CheckedContinuation<Void, Never>]] = [:]

    static func perform<T: Sendable>(
        on connection: HermesConnection, runtimeID: String,
        _ operation: @MainActor () async throws -> T
    ) async rethrows -> T {
        if await connection.isSessionAuthority { return try await operation() }
        let key = Runtime(connection: ObjectIdentifier(connection), id: runtimeID)
        if waiters[key] == nil {
            waiters[key] = []
        } else {
            await withCheckedContinuation { waiters[key]?.append($0) }
        }
        defer {
            if waiters[key]?.isEmpty == true {
                waiters[key] = nil
            } else {
                waiters[key]?.removeFirst().resume()
            }
        }
        return try await operation()
    }
}

/// Owns one open session on the shared connection: create/resume, transcript
/// hydration, live event routing into the `TranscriptStore`, prompt
/// submission, and blocking-prompt responses.
@MainActor
@Observable
final class ChatController: Identifiable {
    enum Mode {
        case create(cwd: String?, title: String?)
        case resume(SessionSummary)
        /// A bot's canonical Bot Chat, resolved AT OPEN TIME by the exact-title
        /// registry lookup — never from a cached roster row, which can be
        /// stale (created moments ago on this device inside the roster
        /// throttle, or created by another client since the listing).
        /// `expectCanonical` carries the roster's last positive confirmation:
        /// when it saw a canonical chat but the lookup comes back empty, the
        /// open fails closed instead of minting a duplicate forever-chat.
        case bot(profile: String, expectCanonical: Bool)
    }

    let id = UUID()
    let store = TranscriptStore()
    let status: SessionStatusStore
    @ObservationIgnored private let processMonitor: BackgroundProcessMonitor

    /// What the composer holds. Leaving the chat keeps it as a `Draft`.
    var composerText = ""
    private(set) var attachments = ComposerAttachments()
    /// Replaced under test.
    @ObservationIgnored var voiceMessage = VoiceMessageRecorder()

    /// Runtime id — what RPCs take; recycled on backend restart.
    private(set) var runtimeID: String?
    /// Durable id — what resume/hydration take; re-anchored on every resume.
    private(set) var storedID: String?
    /// The stored session a resume was asked for — set before the RPC goes
    /// out, so a chat still opening a session already claims it (#112).
    private var requestedStoredID: String?
    /// The bot whose Bot Chat this is: known before the registry lookup, and
    /// the same when compaction gives the chat a new stored id.
    private var botProfile: String?
    /// The folder a new chat was started in; nil for an existing one.
    private var newChat: NewChat?

    /// What identifies the server session this chat holds or is opening.
    /// Two windows on one stored session share one runtime: the backend's
    /// live fast path answers the second `session.resume` with the first
    /// one's runtime id. A stored id covers a resume still in flight.
    enum SessionClaim: Hashable {
        case runtime(String)
        case stored(String)
    }

    var sessionClaims: Set<SessionClaim> {
        var claims: Set<SessionClaim> = []
        if let runtimeID { claims.insert(.runtime(runtimeID)) }
        if let storedID { claims.insert(.stored(storedID)) }
        if let requestedStoredID { claims.insert(.stored(requestedStoredID)) }
        return claims
    }

    /// Set by AppModel (#112): whether another open chat holds or is opening
    /// any of these claims. `session.close` has no viewer check server-side,
    /// so closing a shared runtime would kill another window's live session.
    @ObservationIgnored var isHeldElsewhere: ((Set<SessionClaim>) -> Bool)?
    /// Set by AppModel: takes what an earlier chat on this session failed to
    /// send before it closed.
    @ObservationIgnored var claimUnsent: ((ChatController) -> [UnsentWork])?
    /// Set by AppModel (#112): this chat settled server request `requestID`
    /// on runtime `runtimeID`. The backend emits nothing when a request is
    /// answered (only `request.cancel` on timeout/cancel), so the other
    /// chats on that runtime are told here.
    @ObservationIgnored var serverRequestSettled: ((_ requestID: String, _ runtimeID: String) -> Void)?
    /// Set by AppModel: this device created the session or sent a message in it, reported with
    /// its stored id and profile once the stored id is known (Mercury Push session claims).
    @ObservationIgnored var onSessionActivity: ((_ storedID: String, _ profile: String?) -> Void)?
    @ObservationIgnored private var activity = SessionActivityTracker()
    private(set) var handle: SessionHandle?
    /// Prompts sent from this chat that Hermes accepted, once their turn can
    /// be the running one (Live Activities).
    private(set) var acceptedSends = 0
    /// Accepted, but waiting behind a turn that may be another device's.
    @ObservationIgnored private var queuedSends: Set<String> = []
    private(set) var isLoading = false
    /// Keep progress visible after ChatView installs its controller: resume
    /// can finish well before REST hydration and the snapshot/event barrier.
    /// Paging and history retries share `isLoading`, but must not insert an
    /// extra row above the transcript and shift the reader's viewport.
    var loadingMessage: String? {
        guard isLoading, openingGeneration == beginGeneration else { return nil }
        return runtimeID == nil ? "Opening session…" : "Loading history…"
    }
    private var openingGeneration: Int?
    /// Sends parked while the session opens: resumed when a runtime is
    /// adopted, when the open ends either way, or when the chat is discarded.
    private var openWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var canLoadOlder = false {
        didSet { store.setHasOlderHistory(canLoadOlder) }
    }
    private(set) var errorMessage: String? {
        didSet { errorEndsWithReconnect = false }
    }
    /// The error is only that the connection was lost, or that the session didn't open over it.
    private var errorEndsWithReconnect = false
    /// Transcript history couldn't be fetched (initial hydration or an
    /// older page). Tracked separately from `errorMessage` so the retry
    /// affordance survives unrelated errors and vice versa.
    private(set) var historyError: String?

    private let connection: HermesConnection
    private let profile: String?

    /// This chat is a bot's canonical Bot Chat — a forever-chat that must
    /// never fork. The composer path reroutes `/new` and `/reset` to
    /// `/compact` (BotChatPolicy); regular sessions keep full `/new` freedom.
    var isCanonicalBotChat = false
    /// Work-log folds the reader opened or closed in this chat view.
    var workLogs = WorkLogExpansion()
    /// `/new` or `/reset` in a regular chat: the view opens a new session
    /// (the server's slash worker can't fork this socket's session).
    var onNewChatRequested: (() -> Void)?
    /// The connection's session-tool gating (AppModel hands every chat the
    /// same instance; a chat made elsewhere keeps its own, never available).
    @ObservationIgnored var sessionTools = SessionToolSupport()
    /// The id a branch of this chat names: the canonical runtime id is the
    /// stored id.
    var branchSessionID: String? { runtimeID ?? storedID }
    var branchProfile: String? { effectiveProfile ?? profile }
    /// This chat's fork point from the session lists (AppModel).
    @ObservationIgnored var forkPointLookup: ((String) -> ForkPoint?)?

    /// Look the fork point up again. A session's fork point never changes,
    /// so a list that no longer holds the row leaves the marker alone.
    func refreshForkPoint() {
        guard let storedID, let point = forkPointLookup?(storedID) else { return }
        store.setForkPoint(point)
    }
    /// Bare `/model` or `/reasoning`: the view presents the session settings.
    var settingsRequested = false
    /// The message the composer is replying to. The next prompt takes it.
    var replyTarget: ReplyTarget?
    /// The prompt to (re)send for an echo whose bubble shows something else:
    /// a skill command's bubble shows `/work …` while the prompt is the
    /// expanded skill body.
    private var promptTextForEcho: [String: String] = [:]
    /// The admission key each echo was first sent with. A retry of the same
    /// echo reuses it, so a session authority admits it once even when the
    /// first reply was lost.
    private var submissionIDs: [String: String] = [:]
    /// The socket speaks the session authority's wire (a v0.23 gateway
    /// listener such as the Webapp): the chat has a shared, editable queue.
    private(set) var hasSharedQueue = false
    private static let logger = Logger(subsystem: "Mercury", category: "ChatController")
    /// Older-history paging state (order=latest offsets count back from the
    /// newest row).
    private var loadedOffset = 0
    /// Opaque cursor for the next older page (v1 gateway, latest-order pages);
    /// nil from older servers, which keeps the offset path.
    private var olderCursor: String?
    /// Bumped when the server rewrites this session's history (a rewind
    /// reload): a page fetched before then is stale and must not land.
    private var historyGeneration = 0
    /// Shown once the newest reload lands (`reloadHistory`).
    private var noticesAfterReload: [String] = []
    /// Notices holding the only copy of a message `/undo` removed: shown again
    /// after every reload.
    private var removedMessageNotices: [String] = []
    /// From the moment `/retry` takes a message back until it's sent again.
    private var isRetrying = false
    /// The commands this chat refuses (`refusedSlashCommands`); nil until known.
    private var refusedCommands: Set<String>?
    private static let pageSize = 100

    /// Profile the current session was actually resumed under
    /// (`session.profile` wins over the controller default) — retry and
    /// older-page fetches must hit the same profile store as hydration.
    private var effectiveProfile: String?

    /// Monotonic guard for resume/create flows: `begin` suspends across the
    /// resume RPC and hydration, and a reconnect starts another `begin`
    /// mid-flight — only the newest generation may publish handle, ids,
    /// transcript pages, or inflight state (mirrors AppModel.connectGeneration).
    private var beginGeneration = 0

    // MARK: Event-replay bookkeeping (v0.20.5+ reconnect contract)

    /// Highest `seq` applied to the store. Session events are stamped with a
    /// per-session monotonic seq; the server buffers the last 512 (even
    /// while our socket is down) and replays the gap via
    /// `session.events.since`. nil = backend doesn't stamp (pre-0.20.5) or
    /// the epoch changed — full resume+rehydrate is the only path then.
    private var lastSeenSeq: Int?
    /// Process identity of the seq numbering, learned from `gateway.ready`.
    /// A different epoch on reconnect = gateway restart = watermark void.
    private var replayEpoch: String?
    /// The session's own replay epoch on a canonical session authority
    /// (resume result and frames' `replay_epoch`). When held it, not the
    /// process epoch, is the numbering `lastSeenSeq` counts in; a change
    /// voids the watermark. nil on a legacy backend.
    private var sessionReplayEpoch: String?
    /// While a replay is being fetched, live events park here so the gap
    /// events apply first (seq dedupe drops any overlap on drain).
    private var replayBuffer: [GatewayEvent] = []
    /// The begin generation of the replay that owns `replayBuffer`, while
    /// its fetch is in flight. Ownership, not a flag (#91): a newer `begin`
    /// supersedes the replay without the replay's cleanup running, and a
    /// bare Bool left buffering on forever with nothing left to drain it.
    private var replayGeneration: Int?
    /// The resume snapshot/event barrier (#109). A resume adopts its runtime
    /// as soon as `session.resume` answers, but its snapshot (`running`,
    /// `inflight`, `queued`, `open_requests`) is applied only after the REST
    /// history page — so live events arriving in between are NEWER than the
    /// snapshot and park here, then drain after it. The resume result has no
    /// seq to split on; arrival after adoption is the ordering. Owned by one
    /// begin generation: once superseded it stops buffering, and the newer
    /// resume's own snapshot covers whatever was parked.
    private var resumeBarrierGeneration: Int?
    /// Prompts raised or settled while `session.resume` is out. The server
    /// may send them before the reply, whose snapshot can predate them.
    private var promptsDuringResume: [GatewayEvent]?
    private static let promptEvents: Set<String> = [
        GatewayEvent.Kind.approvalRequest, GatewayEvent.Kind.approvalSettled,
        GatewayEvent.Kind.clarifyRequest, GatewayEvent.Kind.clarifySettled,
    ]
    private var resumeBarrierBuffer: [GatewayEvent] = []

    /// The last resume found a turn running but sent no `inflight` snapshot
    /// of it (a session authority never does). What streamed before the
    /// resume, or while the socket was down, is missing or out of place on
    /// screen and no later event carries it, so the saved transcript is
    /// refetched once that turn ends.
    private var refetchWhenTurnEnds = false

    /// Attachments for echoes still in flight or failed, keyed by echo id, so
    /// a retry re-uploads the same bytes. The failure path always detaches
    /// staged images server-side, so re-attaching on retry never doubles up.
    private var pendingUploads: [String: [PendingAttachment]] = [:]

    /// Serializes sends. `dispatch` suspends across attach RPCs, and the
    /// server drains ALL staged images into whichever prompt.submit lands
    /// first — an interleaved second send (even text-only) would steal the
    /// first send's attachments. Each dispatch awaits the previous one.
    private var sendQueue: Task<Void, Never>?

    init(connection: HermesConnection, profile: String?) {
        self.connection = connection
        self.profile = profile
        let status = SessionStatusStore()
        self.status = status
        self.processMonitor = BackgroundProcessMonitor(store: status)
    }

    // MARK: Lifecycle

    /// Set when AppModel discards this controller (disconnect, closeChat).
    /// The sole begin() caller is a `.task` body that runs on a later
    /// MainActor hop, so the discard can land first (#48's surviving race) —
    /// a begin() after that must not dial RPCs on a stopped (or stopping)
    /// connection: it would surface a spurious error at best, and at worst
    /// win the race against the async `connection.stop()` and open a
    /// server-side runtime session nothing ever tears down.
    private(set) var isInvalidated = false

    /// One-way: the controller never comes back — ChatView builds a fresh
    /// one per session. Bumping the generation also bars a begin() already
    /// suspended mid-RPC from publishing its results.
    func invalidate() {
        isInvalidated = true
        voiceMessage.chatClosed()
        beginGeneration += 1
        processMonitor.detach()
        releaseOpenWaiters()
    }

    // MARK: Draft

    /// What a closed chat's composer held, for the next chat on its session.
    struct Draft: Identifiable {
        var id = UUID()
        var key: UnsentKey
        var text: String
        /// The tray itself, so a file still being prepared lands in it.
        var attachments: ComposerAttachments
        var replyTo: ReplyTarget?

        /// Its file may have failed to prepare after the chat closed.
        @MainActor var isEmpty: Bool { Self.isEmpty(text, attachments) }

        @MainActor static func isEmpty(_ text: String, _ attachments: ComposerAttachments) -> Bool {
            text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && attachments.items.isEmpty && !attachments.isBusyPreparing
        }
    }

    /// Set by AppModel: takes the draft an earlier chat on this session left.
    @ObservationIgnored var claimDraft: ((ChatController) -> Draft?)?

    /// The composer's draft keeps one id, so saving it again replaces it.
    private(set) var draftID = UUID()

    /// The composer's unsent text and files; nil when it has neither.
    var draft: Draft? {
        let text = composerText == textJustSent ? "" : composerText
        // Checked before the key, which reads the transcript.
        guard !Draft.isEmpty(text, attachments) else { return nil }
        return Draft(id: draftID, key: unsentKey, text: text, attachments: attachments, replyTo: replyTarget)
    }

    /// What was sent, until the composer is known to be rid of it.
    private var textJustSent: String?

    /// Send what the composer holds.
    func sendComposer() {
        let message = composerText
        let outgoing = attachments.items
        composerText = ""
        attachments.clear()
        textJustSent = message
        startSubmission { [self] in
            // The keyboard can commit pending marked/autocorrect text OVER a
            // synchronous clear, resurrecting the sent message in the field
            // (#4). Re-clear once that commit has settled — but only when
            // the field still holds exactly what was sent, so a fast next
            // message is never wiped.
            await Task.yield()
            if composerText == message { composerText = "" }
            if textJustSent == message { textJustSent = nil }
            await submit(message, attachments: outgoing)
        }
    }

    func recordVoiceMessage() async {
        await voiceMessage.start(
            for: .init(
                attachments: attachments,
                transcribe: { [connection, profile = branchProfile] audio in
                    try await connection.rest.transcribe(
                        audio: audio, mimeType: VoiceMessageRecorder.mimeType, profile: profile
                    ).transcript
                },
                addText: { [weak self] words in
                    guard let self else { return }
                    let typed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
                    composerText = typed.isEmpty ? words : "\(typed)\n\(words)"
                }))
    }

    /// Text a command hands back to the composer.
    private func prefillComposer(_ text: String) {
        // Typed while the command ran: keep it, and show the other text.
        if composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            composerText = text
        } else {
            store.appendNotice("Kept your new draft. The earlier text was:\n\(text)")
        }
    }

    /// Only as the chat first opens: a reconnect doesn't bring in a draft
    /// another window left since.
    private func restoreDraft() {
        guard runtimeID == nil, draft == nil, textJustSent == nil, let draft = claimDraft?(self) else { return }
        draftID = draft.id
        composerText = draft.text
        attachments = draft.attachments
        attachments.makeClipsPlayable()
        replyTarget = draft.replyTo
    }

    // MARK: Unsent work

    struct NewChat: Codable, Equatable { var cwd: String? }

    /// Which chats may take a closed chat's unsent work.
    struct UnsentKey: Codable, Equatable {
        var profile: String?
        var storedIDs: Set<String> = []
        var bot: String?
        /// Set until a message goes through. `hermes serve` lists a chat only
        /// from its first prompt, so the next new chat there takes over.
        var newChat: NewChat?

        func matches(_ other: UnsentKey) -> Bool {
            !storedIDs.isDisjoint(with: other.storedIDs)
                || (bot != nil && bot == other.bot) || (newChat != nil && newChat == other.newChat)
        }
    }

    /// What a closed chat failed to send, kept for the next chat on its
    /// session.
    struct UnsentWork {
        struct Message {
            var text: String
            var attachments: [PendingAttachment]
            var replyTo: ReplyTarget?
            /// The expanded prompt a command's bubble stands for.
            var prompt: String?
            var submissionID: String?
            /// The text is a slash command that wasn't run.
            var isCommand = false
        }
        var key: UnsentKey
        var messages: [Message]
        /// Files a command ran without.
        var unusedFiles: [PendingAttachment]
    }

    /// Sends, retries and commands that haven't finished.
    private(set) var submissionsInFlight = 0
    private var submissionWaiters: [CheckedContinuation<Void, Never>] = []
    /// Commands that failed once the chat was closed, and text one handed
    /// back, with no composer to go to; and files others left unused.
    private var unsentCommands: [UnsentWork.Message] = []
    private var unusedFiles: [PendingAttachment] = []
    /// Failed bubbles that stand for a command an earlier chat didn't run.
    private var failedCommands: Set<String> = []

    /// Run a send the user just asked for. It counts at once, not when the
    /// task gets its turn, so a chat closed in between still waits for it.
    func startSubmission(_ work: @escaping @MainActor () async -> Void) {
        submissionsInFlight += 1
        Task {
            await work()
            submissionEnded()
        }
    }

    private func trackingSubmission(_ work: () async -> Void) async {
        submissionsInFlight += 1
        await work()
        submissionEnded()
    }

    private func submissionEnded() {
        submissionsInFlight -= 1
        guard submissionsInFlight == 0 else { return }
        let waiters = submissionWaiters
        submissionWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Returns once nothing the user sent is still going out. A chat closed
    /// earlier would fail its own uploads.
    func submissionsSettled() async {
        guard submissionsInFlight > 0 else { return }
        await withCheckedContinuation { submissionWaiters.append($0) }
    }

    var unsentKey: UnsentKey {
        let wentThrough = store.items.contains {
            if case .user(let message) = $0 { message.sendState != .failed } else { false }
        }
        return UnsentKey(
            profile: branchProfile, storedIDs: Set([storedID, requestedStoredID].compactMap { $0 }),
            bot: botProfile, newChat: wentThrough ? nil : newChat)
    }

    /// The key if the app stopped now: a first message still going out may
    /// never arrive, and then no list shows the chat.
    var unsentKeyIfStopped: UnsentKey {
        var key = unsentKey
        let arrived = store.items.contains {
            if case .user(let message) = $0 { ![.failed, .sending].contains(message.sendState) } else { false }
        }
        if !arrived { key.newChat = newChat }
        return key
    }

    /// What this chat failed to send. Nil when everything went out.
    func unsentWork() -> UnsentWork? {
        let failed = store.items.compactMap { item -> UnsentWork.Message? in
            guard case .user(let echo) = item, echo.sendState == .failed else { return nil }
            return UnsentWork.Message(
                text: echo.text, attachments: pendingUploads[echo.id] ?? [], replyTo: echo.replyTo,
                prompt: promptTextForEcho[echo.id], submissionID: submissionIDs[echo.id],
                isCommand: failedCommands.contains(echo.id))
        }
        let messages = failed + unsentCommands
        guard !messages.isEmpty || !unusedFiles.isEmpty else { return nil }
        return UnsentWork(key: unsentKey, messages: messages, unusedFiles: unusedFiles)
    }

    /// Open, with its first history page loaded: ready to show unsent work.
    var canRestoreUnsent: Bool { runtimeID != nil && openingGeneration == nil && !isInvalidated }

    /// Show what an earlier chat on this session failed to send, as failed
    /// messages to retry or delete.
    func restore(_ unsent: UnsentWork) {
        for message in unsent.messages {
            // Only its reply was lost.
            if let id = message.submissionID, store.hasStored(submissionID: id) { continue }
            showFailed(message)
        }
        if !unsent.unusedFiles.isEmpty {
            attachments.putBack(unsent.unusedFiles)
            store.appendNotice("A command didn't use your attachments. They're back in the composer.")
        }
    }

    private func showFailed(_ message: UnsentWork.Message) {
        let echoID = store.appendUserMessage(
            message.text, attachments: message.attachments.map(Self.echoAttachment(for:)), state: .failed,
            replyTo: message.replyTo)
        if !message.attachments.isEmpty { pendingUploads[echoID] = message.attachments }
        if message.isCommand { failedCommands.insert(echoID) }
        if let prompt = message.prompt { promptTextForEcho[echoID] = prompt }
        if let id = message.submissionID {
            submissionIDs[echoID] = id
            store.bindEcho(echoID, submissionID: id)
        }
    }

    /// The command running is a failed bubble's retry.
    @TaskLocal private static var isCommandRetry = false

    /// A command that wasn't run: its text goes back to the composer. One
    /// being retried is a failed bubble again, and one whose chat is closed is
    /// kept for the next. True when its files still have to go back.
    private func commandFailed(
        _ command: SlashCommand, attachments: [PendingAttachment], replyTo: ReplyTarget?
    ) -> Bool {
        let message = UnsentWork.Message(
            text: "/\(command.commandText)", attachments: attachments, replyTo: replyTo, isCommand: true)
        if isInvalidated {
            unsentCommands.append(message)
            return false
        }
        if Self.isCommandRetry {
            showFailed(message)
            return false
        }
        if !attachments.isEmpty { prefillComposer("/\(command.commandText)") }
        return true
    }

    /// Delete a message that failed to send.
    func discardFailed(messageID: String) {
        store.discardFailedMessage(id: messageID)
        pendingUploads[messageID] = nil
        promptTextForEcho[messageID] = nil
        submissionIDs[messageID] = nil
        failedCommands.remove(messageID)
    }

    /// Wake every send parked behind the open; each re-checks `runtimeID`.
    private func releaseOpenWaiters() {
        let waiters = openWaiters
        openWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Parks the caller until the open in flight adopts a runtime or ends.
    /// Returns at once when no open is running.
    private func waitForOpen() async {
        guard runtimeID == nil, openingGeneration != nil, !isInvalidated else { return }
        await withCheckedContinuation { openWaiters.append($0) }
    }

    func begin(_ mode: Mode) async {
        guard !isInvalidated else { return }
        beginGeneration += 1
        let generation = beginGeneration
        // Claim the session synchronously, before the first suspension: the
        // `.task` that opened this chat reaches here in the same hop, so a
        // window closing the same session meanwhile sees it opening (#112).
        switch mode {
        case .resume(let session): requestedStoredID = session.storedID
        case .bot(let profile, _): botProfile = profile
        case .create(let cwd, _): newChat = NewChat(cwd: cwd)
        }
        restoreDraft()
        // A resume supersedes any text buffered or held from the previous
        // socket — the resume payload's inflight snapshot carries the whole
        // turn, so replaying stale events after it would duplicate content.
        pendingMessageText = ""
        pendingReasoningText = ""
        heldEvents = []
        transcriptHoldActive = false
        // Turns run while the socket was down aren't replayed to clear it.
        store.clearSuggestion()
        // A reconnect may land on another version of Hermes.
        refusedCommands = nil
        // Events a superseded replay parked are covered by this resume's
        // snapshot, like the held events above.
        replayGeneration = nil
        replayBuffer = []
        refetchWhenTurnEnds = false
        isLoading = true
        openingGeneration = generation
        defer {
            if generation == beginGeneration {
                isLoading = false
                openingGeneration = nil
                releaseOpenWaiters()
                if canRestoreUnsent { claimUnsent?(self).forEach(restore) }
            }
        }
        // Learn the epoch this session's seqs are stamped under (#93). The
        // socket's gateway.ready landed before this chat existed (AppModel
        // forwards events only to chats already open), so without this a chat
        // opened after connect never knows its watermark's numbering — and
        // a reconnect could neither replay nor spot a gateway restart.
        if replayEpoch == nil {
            let epoch = await connection.replayEpoch
            // Invalidated or superseded while the read was out: no RPCs.
            guard generation == beginGeneration else { return }
            if replayEpoch == nil { replayEpoch = epoch }
        }
        do {
            switch mode {
            case .create(let cwd, let title):
                let handle = try await connection.createSession(
                    cwd: cwd, profile: profile, title: title)
                guard generation == beginGeneration else {
                    await relinquishAbandoned(handle)
                    return
                }
                adopt(handle)
                noteSessionActivity()

            case .bot(let profile, let expectCanonical):
                // FAIL CLOSED on lookup failure: a failed registry check must
                // never read as "no Bot Chat exists" — creating on that
                // misreading is exactly how a forever-chat forks. The error
                // surfaces with the standard retry affordance.
                guard let existing = try await resolveCanonicalChat(
                    profile: profile, expectCanonical: expectCanonical)
                else {
                    guard generation == beginGeneration else { return }
                    // Confirmed absence: this bot never had a Bot Chat. Mint
                    // it — titled exactly "Bot Chat", the name that makes it
                    // canonical in the gateway's registry.
                    let handle = try await connection.createSession(
                        cwd: nil, profile: profile, title: BotChatPolicy.canonicalTitle)
                    guard generation == beginGeneration else {
                        await relinquishAbandoned(handle)
                        return
                    }
                    effectiveProfile = profile
                    adopt(handle)
                    noteSessionActivity()
                    return
                }
                guard generation == beginGeneration else { return }
                requestedStoredID = existing.resolvedID ?? existing.storedID
                // One left when it was opened from the sessions list, which
                // doesn't name the bot.
                restoreDraft()
                try await performResume(
                    SessionSummary(
                        json: .object([
                            "session_id": .string(existing.resolvedID ?? existing.storedID),
                            "profile": .string(profile),
                        ]))!,
                    generation: generation)

            case .resume(let session):
                try await performResume(session, generation: generation)
            }
        } catch {
            guard generation == beginGeneration else { return }
            report(error)
            errorEndsWithReconnect = true
        }
    }

    /// A create superseded mid-flight (closeChat, or a newer begin) minted a
    /// runtime nobody will adopt — closeChat's teardown ran while it was in
    /// flight and found no runtime to close — so close it here rather than
    /// leak it until the socket drops (#111).
    /// Safe only for creates: a fresh session has no other owner. A stale
    /// RESUME handle must never come here — it can alias a runtime a
    /// successor also holds (#60). Even a create's runtime is left alone if
    /// another open chat has already picked it up (#112): once the session
    /// shows in the sidebar, another window can resume it onto this runtime.
    private func relinquishAbandoned(_ handle: SessionHandle) async {
        var claims: Set<SessionClaim> = [.runtime(handle.runtimeID)]
        if let stored = handle.storedID { claims.insert(.stored(stored)) }
        guard isHeldElsewhere?(claims) != true else { return }
        await connection.closeSession(sessionID: handle.runtimeID)
    }

    /// The open-time canonical registry lookup (`session.list` exact-title
    /// fast path). nil = confirmed absence; throws = unconfirmed (transport
    /// failure, or an empty answer contradicting the roster's last positive
    /// sighting — a profile backend mid-restart can answer an empty list).
    private func resolveCanonicalChat(
        profile: String, expectCanonical: Bool
    ) async throws -> BotSessionStub? {
        if let existing = try await connection.findCanonicalBotChat(profile: profile) {
            return existing
        }
        if expectCanonical {
            throw HermesError.malformedResponse(
                "Couldn't confirm this bot's Bot Chat registry — not starting a new chat. Try again.")
        }
        return nil
    }

    /// The resume body shared by `.resume` and the `.bot` registry path.
    /// Runs under the caller's begin generation.
    private func performResume(_ session: SessionSummary, generation: Int) async throws {
                let profile = session.profile ?? self.profile
                effectiveProfile = profile
                // Canonical-ness is the session's identity, not the route it
                // was opened by (#92): a "Bot Chat" row opened from Sessions
                // has no bot context, yet renaming it still severs the bot's
                // forever-chat and `/compact` still must compress. One-way —
                // the Bots path sets it before begin and nothing clears it.
                if BotChatPolicy.isCanonicalRow(rootTitle: nil, title: session.title) {
                    isCanonicalBotChat = true
                }
                // Resume (omit_messages) and REST hydration run in parallel —
                // that is exactly why omit_messages exists. `order` must be
                // explicit: with a limit but no order the server anchors at
                // the OLDEST rows.
                async let hydration = Self.fetchPage(
                    connection, storedID: session.storedID, offset: 0, profile: profile)
                promptsDuringResume = []
                let handle: SessionHandle
                do {
                    handle = try await resumeWithRetry(storedID: session.storedID, profile: profile)
                } catch {
                    if generation == beginGeneration { promptsDuringResume = nil }
                    throw error
                }
                guard generation == beginGeneration else { return }
                let prompts = promptsDuringResume?.filter { $0.sessionID == handle.runtimeID } ?? []
                promptsDuringResume = nil
                adopt(handle)
                // A fresh branch (or any session whose resume info is lazy
                // or untitled) would otherwise head as "Session".
                store.seedTitle(handle.title)
                store.seedTitle(session.title)
                resumeBarrierGeneration = generation
                resumeBarrierBuffer = []
                var page = await hydration
                guard generation == beginGeneration else { return }
                // Resume can re-anchor to a continuation session's durable
                // id (context-compression chains). A page fetched for the
                // requested id would splice the wrong session's history and
                // leave paging offsets pointing into it — refetch by the id
                // resume actually returned.
                if let reanchored = handle.storedID, reanchored != session.storedID {
                    page = await Self.fetchPage(
                        connection, storedID: reanchored, offset: 0, profile: profile)
                    guard generation == beginGeneration else { return }
                }
                applyFirstPage(page, replacingLive: false)
                if case .success = page { historyError = nil }
                applyResumeExtras(handle)
                for event in prompts { store.apply(event) }
                refetchWhenTurnEnds = store.running && handle.raw["inflight"]?.objectValue == nil
                refreshForkPoint()
                releaseResumeBarrier()
    }

    /// Apply the events that arrived after the resume snapshot, in arrival
    /// order, now that the snapshot has landed.
    private func releaseResumeBarrier() {
        resumeBarrierGeneration = nil
        let buffered = resumeBarrierBuffer
        resumeBarrierBuffer = []
        for event in buffered { applyDeduped(event) }
    }

    /// `session.resume` with a bounded retry on the two transient refusals
    /// v0.20.5 introduced around its orphan-reap: 4009 "disconnect interrupt
    /// settling" (the server is still winding down the turn our dropped
    /// socket triggered) and 4007 "session no longer live; retry resume".
    /// Both self-heal within a second or two. A genuinely missing session
    /// also 4007s — the retries cost ~3.6s there, then the error surfaces.
    private func resumeWithRetry(
        storedID: String, profile: String?
    ) async throws -> SessionHandle {
        var attempt = 0
        while true {
            do {
                return try await connection.resumeSession(
                    storedID: storedID, profile: profile)
            } catch let error as HermesError {
                guard case .rpcError(let code, _, _) = error,
                    code == HermesError.RPCCode.sessionBusy
                        || code == HermesError.RPCCode.sessionNotFound,
                    attempt < 3
                else { throw error }
                attempt += 1
                Self.logger.info(
                    "resume refused with \(code) — retry \(attempt)/3 after backoff")
                try? await Task.sleep(for: .milliseconds(600 * attempt))
            }
        }
    }

    /// One transcript page as a Result, so callers can surface the failure
    /// instead of `try?`-swallowing it (#16).
    private static func fetchPage(
        _ connection: HermesConnection, storedID: String, offset: Int, beforeCursor: String? = nil,
        limit: Int = pageSize, profile: String?
    ) async -> Result<TranscriptPage, Error> {
        do {
            return .success(
                try await connection.rest.sessionMessages(
                    storedID: storedID, limit: limit, offset: offset,
                    order: "latest", beforeCursor: beforeCursor, profile: profile))
        } catch {
            return .failure(error)
        }
    }

    /// Retry the failed history fetch: first page when hydration never
    /// succeeded, else the next older page.
    func retryHistory() async {
        historyError = nil
        if loadedOffset == 0 {
            await loadFirstPage()
        } else {
            await loadOlderMessages()
        }
    }

    /// Refetch the newest page after the server rewound this session's
    /// history (checkpoint restore), replacing the transcript: hydrated
    /// rows, older pages already scrolled in, and live rows alike. Runs even
    /// while an older-page fetch is in flight; bumping `historyGeneration`
    /// discards that page when it lands.
    ///
    /// The reload drops live notices, so `notice` is shown after it; when a
    /// newer reload takes over, after that one.
    private func reloadHistory(notice: String? = nil) async {
        if let notice { noticesAfterReload.append(notice) }
        historyError = nil
        historyGeneration += 1
        let history = historyGeneration
        await loadFirstPage(replacingLive: true)
        guard history == historyGeneration else { return }
        let notices = noticesAfterReload
        noticesAfterReload = []
        // They survive a reload that failed, or that kept a running turn.
        let shown = store.items.compactMap { item in
            if case .notice(let notice) = item { return notice.text }
            return nil
        }
        for notice in removedMessageNotices.filter({ !shown.contains($0) }) + notices { store.appendNotice(notice) }
    }

    /// Another device's reply starts without its quote: read it from the
    /// stored row, which a long turn's tool rows can push far back (500 is the
    /// server's largest page). Nothing else on the page is used, so a turn that has
    /// started since is left alone.
    private func loadReply(rowID: Int) async {
        guard let storedID,
            case .success(let page) = await Self.fetchPage(
                connection, storedID: storedID, offset: 0, limit: 500,
                profile: effectiveProfile ?? profile)
        else { return }
        store.adoptReply(from: page.messages, rowID: rowID)
    }

    /// Fetch the newest transcript page and hydrate the store from it.
    /// `hydrate` replaces the whole hydrated prefix, so older pages already
    /// prepended go too; paging restarts from this page. A failure resets
    /// paging so a retry hydrates from the top. `replacingLive` is the
    /// rewind reload: it also drops live rows and doesn't wait its turn
    /// behind `isLoading`.
    private func loadFirstPage(replacingLive: Bool = false) async {
        guard let storedID, replacingLive || !isLoading else { return }
        let generation = beginGeneration
        let history = historyGeneration
        // An open in flight owns `isLoading` (and its progress row).
        let ownsLoading = openingGeneration != beginGeneration
        isLoading = true
        defer {
            if ownsLoading, generation == beginGeneration, history == historyGeneration {
                isLoading = false
            }
        }
        let page = await Self.fetchPage(
            connection, storedID: storedID, offset: 0,
            profile: effectiveProfile ?? profile)
        guard generation == beginGeneration, history == historyGeneration else { return }
        // Preserve live rows if a turn started during the rewind or fetch.
        applyFirstPage(page, replacingLive: replacingLive && !store.running)
    }

    private func applyFirstPage(_ page: Result<TranscriptPage, Error>, replacingLive: Bool) {
        switch page {
        case .success(let page):
            store.hydrate(page.messages, replacingLive: replacingLive)
            loadedOffset = page.messages.count
            olderCursor = page.nextCursor
            canLoadOlder = page.hasMore ?? (page.returned == (page.limit ?? Self.pageSize))
        case .failure(let error):
            loadedOffset = 0
            olderCursor = nil
            canLoadOlder = false
            historyError =
                "Couldn't load this session's history: \(Self.describe(error))"
        }
    }

    private func adopt(_ handle: SessionHandle) {
        // The seq watermark is scoped to one runtime session: a new runtime
        // (create, or resume after a backend restart) numbers from 1 again,
        // and a kept high watermark would drop every event it emits.
        let previousRuntimeID = runtimeID
        if handle.runtimeID != previousRuntimeID {
            lastSeenSeq = nil
            sessionReplayEpoch = nil
        }
        if let epoch = handle.replayEpoch { adoptSessionReplayEpoch(epoch) }
        self.handle = handle
        runtimeID = handle.runtimeID
        storedID = handle.storedID ?? storedID
        if errorEndsWithReconnect { errorMessage = nil }
        releaseOpenWaiters()
        if handle.desktopContract != nil {
            // session.info payloads flow through the store; seed the header
            // chips from the handle for the first paint.
            store.apply(
                GatewayEvent(
                    type: GatewayEvent.Kind.sessionInfo,
                    sessionID: handle.runtimeID,
                    payload: handle.raw["info"] ?? .null))
        }
        // A reconnect re-adopts the same runtime: just refresh. A new
        // runtime starts a fresh list.
        if previousRuntimeID != handle.runtimeID {
            let runtime = handle.runtimeID
            processMonitor.attach { [connection] in
                try await connection.listProcesses(sessionID: runtime)
            }
        } else {
            processMonitor.refresh()
        }
        refreshGoal(runtimeID: handle.runtimeID)
    }

    /// Read the session's goal. Updates after this arrive as
    /// `session.control.update`; a reconnect reads again for what it missed.
    /// A backend without the method just shows no goal.
    private func refreshGoal(runtimeID runtime: String) {
        Task { [connection, status] in
            guard let state = try? await connection.sessionControl(sessionID: runtime),
                runtime == self.runtimeID
            else { return }
            status.apply(control: state)
        }
    }

    /// Pause, resume, continue (a resume of an out-of-turns goal) or clear
    /// the session's goal. The reply's state repaints the row; its line
    /// lands in the transcript as a note.
    func performGoalAction(_ action: GoalAction) async {
        guard let runtimeID else { return }
        do {
            let outcome = try await connection.performGoalAction(action, sessionID: runtimeID)
            guard runtimeID == self.runtimeID else { return }
            status.apply(control: outcome.state)
            if let message = outcome.message { store.appendNotice(message) }
        } catch {
            report(error)
        }
    }

    /// `running`, `inflight`, and `auto_continue` from the resume result.
    /// Inflight restoration must run BEFORE the running flag: `setRunning(
    /// false)` seals any surviving live bubble, and sealing first would rob
    /// `restoreInflight` of the open bubble it reconciles against.
    private func applyResumeExtras(_ handle: SessionHandle) {
        let result = handle.raw
        if let inflight = result["inflight"], inflight.objectValue != nil {
            store.restoreInflight(
                user: inflight["user"]?.stringValue ?? "",
                replyTo: ReplyTarget(json: inflight["display_metadata"]?["reply_to"]),
                corrections: inflight["corrections"]?.arrayValue?
                    .compactMap(\.stringValue) ?? [],
                assistant: inflight["assistant"]?.stringValue ?? "",
                streaming: inflight["streaming"]?.truthy ?? false,
                error: inflight["error"]?.stringValue)
        }
        // An accepted next-turn prompt waiting behind the running turn:
        // without this it is invisible after an app relaunch until it
        // finally drains.
        if let queued = result["queued"]?["user"]?.stringValue {
            store.restoreQueuedPrompt(queued)
        }
        // The todo plan as of the snapshot. `null` means none; a resume that
        // leaves the key out says nothing.
        if handle.reportsTodoState { store.seedTodos(handle.todoState) }
        // The snapshot's usage (`info.usage`): a reopened chat shows its
        // cache state before anything is sent.
        if let usage = handle.snapshotUsage { store.applyUsageTick(usage) }
        store.setRunning(result["running"]?.truthy ?? false)
        // A mid-turn resume: the running turn's real start (sent by the
        // tui_gateway sidecar; the canonical authority omits it).
        if result["running"]?.truthy == true, let started = result["turn_started_at"]?.doubleValue {
            store.seedTurnStart(Date(timeIntervalSince1970: started))
        }
        // Blocking prompts raised while the socket was down are never
        // re-sent as request frames: `open_requests` is their only carrier
        // (contract ≥ 7; it takes priority over the old `pending_*`
        // snapshots). Apply them after setRunning, since an idle resume
        // clears pendings. A malformed list is unknown, so nothing is shown
        // rather than a partial set.
        let openRequests = ServerRequest.openRequests(in: result)
        // A readable list is the whole open set: withdraw cards it no longer
        // names (#94) — their `request.cancel` went out while we weren't
        // listening. MercuryKit reads an ABSENT field as `[]` too; that is
        // "nothing open" only from a contract ≥ 7 gateway, whose resume
        // drops the key when empty. Older or unreported: absence says
        // nothing. Live events after this snapshot are still parked (#109),
        // so a request opened since can't be withdrawn here.
        if let openRequests,
            result["open_requests"] != nil || Self.replaysOpenRequests(handle)
        {
            reconcileOpenRequests(openRequests)
        }
        restoreOpenRequests(openRequests ?? [])
        // A session authority lists waiting approvals and questions in
        // `prompts` instead, the first of each also as `pending_*`. A card it
        // no longer names was answered elsewhere; one it does stays up.
        if let prompts = result["prompts"]?.arrayValue {
            store.reconcileAuthorityPrompts(keeping: Set(prompts.compactMap { $0["prompt_id"]?.stringValue }))
            if store.pendingApproval == nil, let payload = result["pending_approval"] {
                store.apply(
                    GatewayEvent(type: GatewayEvent.Kind.approvalRequest, sessionID: runtimeID, payload: payload))
            }
            if store.pendingClarify == nil, let payload = result["pending_clarify"] {
                store.apply(
                    GatewayEvent(type: GatewayEvent.Kind.clarifyRequest, sessionID: runtimeID, payload: payload))
            }
        }
        if let snapshot = result["pending_connection"], snapshot.objectValue != nil {
            store.apply(
                GatewayEvent(
                    type: GatewayEvent.Kind.connectionRequest, sessionID: runtimeID,
                    payload: snapshot))
        }
    }

    /// Whether the backend replays open server requests (#94): from contract
    /// 7 a resume omits `open_requests` only when none is open, and
    /// `session.events.since` always sends it.
    private static func replaysOpenRequests(_ handle: SessionHandle) -> Bool {
        if case .satisfied = DesktopContractRequirement.serverRequests.assess(handle.desktopContract) {
            return true
        }
        return false
    }

    /// Clear every card whose request an authoritative snapshot omits.
    private func reconcileOpenRequests(_ requests: [ServerRequest]) {
        store.reconcileServerRequests(keeping: Set(requests.map(\.id)))
    }

    /// Put restored requests on their cards through the normal event path.
    /// Only the methods Chat answers, and only displayable ones: the rest
    /// stay open for another client, exactly as live frames are handled.
    private func restoreOpenRequests(_ requests: [ServerRequest]) {
        let answerable = ServerRequestPolicy.chat.answerableMethods
        for request in requests
        where answerable.contains(request.method) && request.isDisplayable
            && (request.sessionID == nil || request.sessionID == runtimeID)
        {
            store.apply(GatewayEvent(serverRequest: request))
        }
    }

    /// The socket came back after a drop. Preferred path (v0.20.5+): re-bind
    /// via resume, then replay the exact missed events from the server's
    /// per-session ring (`session.events.since`) — the store continues from
    /// its pre-drop state with no re-hydration and no inflight-snapshot
    /// reconciliation. Fallback (older backend, gateway restart, ring
    /// overflow, recycled runtime id): the full resume + REST re-hydrate.
    func connectionBecameReady(isReconnect: Bool) async {
        guard isReconnect, let storedID else { return }
        if await replayAfterReconnect(storedID: storedID) {
            await refreshCacheDeadline()
            return
        }
        // The full resume re-anchors on its own snapshot, so the pre-drop
        // watermark is void (#93). `adopt` only clears it for a NEW runtime,
        // but an evicted ring comes back under the SAME runtime id numbering
        // from 1 again — a kept watermark would silently drop those events.
        lastSeenSeq = nil
        Self.logger.info("re-resuming \(storedID, privacy: .public) after reconnect")
        await begin(.resume(sessionSummaryForResume(storedID: storedID)))
        await refreshCacheDeadline()
    }

    /// Re-read the prompt-cache deadline (`session.stats`). Keep-alive
    /// `session.usage` frames sent while the socket was down or the app was
    /// suspended were never seen, so the held deadline can be stale. A live
    /// usage frame applied while the request is in flight is newer than the
    /// reply (frames and results can arrive out of order), so the reply is
    /// dropped then.
    func refreshCacheDeadline() async {
        guard let runtimeID, !isInvalidated else { return }
        let generation = beginGeneration
        let usageRevision = store.usageRevision
        guard let tick = try? await connection.sessionStats(sessionID: runtimeID),
            generation == beginGeneration, runtimeID == self.runtimeID,
            usageRevision == store.usageRevision
        else { return }
        store.applyUsageTick(tick)
    }

    /// Try the replay reconnect. Returns true when the store was brought
    /// current; false = caller must run the full resume path. Live events
    /// arriving during the RPCs are buffered and drained after the gap
    /// events, with seq dedupe collapsing any overlap.
    private func replayAfterReconnect(storedID: String) async -> Bool {
        // No watermark = backend never stamped seq, or the epoch changed
        // under us (gateway restart voids the ring's numbering).
        guard let watermark = lastSeenSeq, let previousRuntimeID = runtimeID else {
            return false
        }
        // The numbering the watermark was taken under: the session's own
        // epoch on a canonical authority, else the process epoch from
        // gateway.ready. Neither = nothing proves the ring still numbers the
        // way it did when the watermark was taken (#93): unsafe, not a pass.
        let heldSessionEpoch = sessionReplayEpoch
        guard let knownEpoch = heldSessionEpoch ?? replayEpoch else { return false }
        beginGeneration += 1
        let generation = beginGeneration
        // The earlier generation no longer owns paging or its loading flag.
        isLoading = false
        replayGeneration = generation
        defer {
            if replayGeneration == generation {
                replayGeneration = nil
                replayBuffer.removeAll()
            }
        }
        do {
            let handle = try await resumeWithRetry(
                storedID: storedID, profile: effectiveProfile ?? profile)
            guard generation == beginGeneration else { return true }
            // A different runtime id means the old session runtime is gone
            // (backend restart / reclaim) — the replay ring with our seqs
            // died with it.
            guard handle.runtimeID == previousRuntimeID else { return false }
            adopt(handle)
            // The session's numbering restarted under a new epoch: the
            // watermark counts in one that no longer exists.
            if let held = heldSessionEpoch, let current = handle.replayEpoch, current != held {
                return false
            }

            var page = try await connection.sessionEventsSince(
                sessionID: previousRuntimeID, lastSeen: watermark, replayEpoch: heldSessionEpoch)
            guard generation == beginGeneration else { return true }
            // The one-shot client.hello cache can predate resume. On disagreement
            // ask again after consuming it, so the final snapshot is a fresh RPC.
            if Self.replaysOpenRequests(handle), !page.malformed, !page.truncated,
                ServerRequest.openRequests(in: handle.raw) != page.openRequests
            {
                page = try await connection.sessionEventsSince(
                    sessionID: previousRuntimeID, lastSeen: watermark, replayEpoch: heldSessionEpoch)
                guard generation == beginGeneration else { return true }
            }
            // The batch is applied INSTEAD of a re-hydrate, so it must be
            // provably every event after the watermark (#93): not truncated
            // or malformed, same epoch, contiguous seqs for this session only,
            // and `latest_seq` not below the watermark — an evicted ring
            // answers empty and untruncated with `latest_seq` 0.
            guard
                page.isLossless(
                    under: knownEpoch, forSession: previousRuntimeID, after: watermark)
            else {
                Self.logger.info("replay past seq \(watermark) not provably lossless — full resume")
                return false
            }
            for event in page.events { applyDeduped(event) }
            // An empty replay can't carry the running transition; take the
            // resume result's word for it then — BEFORE draining live events
            // that arrived during the fetch, which postdate the resume
            // snapshot. (A non-empty replay carries its own session.info
            // frames — the resume flag predates them, so it is skipped.)
            if page.events.isEmpty {
                applyResumeExtras(handle)
            }
            // Requests opened while the socket was down aren't in the ring.
            // A lossless page's list is readable, but the typed batch reads
            // an absent field as `[]` (#94): it is the whole open set only
            // from a contract ≥ 7 gateway, which always sends it. Live
            // frames since are parked in the replay buffer.
            if Self.replaysOpenRequests(handle) {
                reconcileOpenRequests(page.openRequests)
            }
            restoreOpenRequests(page.openRequests)
            drainReplayBuffer()
            Self.logger.info(
                "replayed \(page.events.count) events after reconnect (seq \(watermark) → \(self.lastSeenSeq ?? watermark))"
            )
            return true
        } catch {
            guard generation == beginGeneration else { return true }
            // -32601 (pre-0.20.5), transport errors, resume failures: the
            // full path retries resume itself and surfaces real errors.
            Self.logger.info(
                "replay reconnect unavailable (\(Self.describe(error), privacy: .public)) — full resume"
            )
            return false
        }
    }

    /// Hold `epoch` as the session's replay numbering; a different one than
    /// held voids the watermark (the next frame restarts it).
    private func adoptSessionReplayEpoch(_ epoch: String) {
        if let held = sessionReplayEpoch, held != epoch { lastSeenSeq = nil }
        sessionReplayEpoch = epoch
    }

    /// Apply one event with seq dedupe: a frame at or below the watermark
    /// was already applied (live before the drop, or via an earlier replay).
    /// Everything that passes flows through the normal hold/batching
    /// pipeline — replayed events are ordinary events that arrived late.
    private func applyDeduped(_ event: GatewayEvent) {
        if let epoch = event.replayEpoch, event.sessionID == runtimeID {
            adoptSessionReplayEpoch(epoch)
        }
        if let seq = event.seq {
            guard seq > (lastSeenSeq ?? 0) else { return }
            lastSeenSeq = seq
        }
        if transcriptHoldActive {
            if event.type == GatewayEvent.Kind.sessionInfo {
                // The turn-end carrier (`running: false` seals the open
                // bubble): everything buffered must land BEFORE the seal or
                // drained text would open a stray bubble below it.
                drainHeldEvents()
            } else if !Self.holdExemptTypes.contains(event.type) {
                heldEvents.append(event)
                return
            }
        }
        applyLive(event)
    }

    private func drainReplayBuffer() {
        let buffered = replayBuffer
        replayBuffer.removeAll()
        for event in buffered { applyDeduped(event) }
    }

    private func sessionSummaryForResume(storedID: String) -> SessionSummary {
        SessionSummary(
            json: .object([
                "session_id": .string(storedID),
                "profile": profile.map { .string($0) } ?? .null,
            ]))!
    }

    /// Leaving a canonical Bot Chat is navigation, not session termination:
    /// `session.close` removes its live runtime (and can interrupt its turn).
    /// Keep it on the shared connection for the next resume; disconnect and
    /// the backend's normal session lifecycle still release it. Ordinary
    /// sessions close when their last viewer leaves (#112).
    func teardown() async {
        guard !isCanonicalBotChat else { return }
        guard let runtimeID else { return }
        guard isHeldElsewhere?(sessionClaims) != true else { return }
        await connection.closeSession(sessionID: runtimeID)
    }

    /// Another chat on this runtime answered request `requestID` (#112):
    /// drop its card here too, through the normal event path so a pending
    /// resume snapshot can't resurrect it afterwards.
    func withdrawSettledRequest(_ requestID: String) {
        handle(
            event: GatewayEvent(
                type: GatewayEvent.Kind.requestCancel, sessionID: runtimeID,
                payload: ["id": .string(requestID), "reason": "answered"]))
    }

    // MARK: Events

    /// Route one gateway event; events for other sessions are ignored.
    ///
    /// Batch streaming text at roughly 12 Hz to limit SwiftUI updates.
    /// Structural events flush buffered text first so prompts appear
    /// immediately and events stay in order.
    func handle(event: GatewayEvent) {
        // Replay-epoch bookkeeping rides on gateway.ready: a changed epoch
        // means the gateway restarted — its seq counters reset to 1, so a
        // kept watermark would silently drop every future event.
        if event.type == GatewayEvent.Kind.gatewayReady {
            // A session numbered by its own epoch keeps its watermark.
            let epoch = event.payload["replay_epoch"]?.stringValue
            if replayEpoch != nil, epoch != replayEpoch, sessionReplayEpoch == nil { lastSeenSeq = nil }
            replayEpoch = epoch
        }
        if Self.promptEvents.contains(event.type) { promptsDuringResume?.append(event) }
        guard let runtimeID else { return }
        guard event.sessionID == nil || event.sessionID == runtimeID else { return }
        noteStatusTrigger(event)
        if resumeBarrierGeneration == beginGeneration {
            // A resume snapshot is still to be applied, and this event
            // postdates it: it drains right after the snapshot (#109).
            resumeBarrierBuffer.append(event)
            return
        }
        if replayGeneration == beginGeneration,
            event.seq != nil || event.type == GatewayEvent.Kind.serverRequest || event.type == GatewayEvent.Kind.requestCancel
        {
            // A replay fetch is in flight: gap events must land first. This
            // live frame drains right after them (seq dedupe drops it if the
            // replay page already carried it).
            replayBuffer.append(event)
            return
        }
        applyDeduped(event)
    }

    /// While the reader is scrolled up, hold offscreen transcript changes
    /// to avoid relayout during scrolling. Replay them in order on return
    /// to the bottom or at turn end. Blocking prompts, usage and titles
    /// stay live because they render outside the transcript.
    func setTranscriptHold(_ hold: Bool) {
        guard hold != transcriptHoldActive else { return }
        transcriptHoldActive = hold
        if !hold { drainHeldEvents() }
    }

    private(set) var transcriptHoldActive = false
    private var heldEvents: [GatewayEvent] = []

    /// Events that never touch transcript items (pending-prompt fields and
    /// header chrome only) — safe and necessary to apply while holding.
    private static let holdExemptTypes: Set<String> = [
        GatewayEvent.Kind.sessionUsage,
        GatewayEvent.Kind.sessionTitle,
        GatewayEvent.Kind.sessionsChanged,
        GatewayEvent.Kind.statusUpdate,
        GatewayEvent.Kind.notificationClear,
        GatewayEvent.Kind.approvalRequest,
        GatewayEvent.Kind.approvalSettled,
        GatewayEvent.Kind.clarifyRequest,
        GatewayEvent.Kind.clarifySettled,
        GatewayEvent.Kind.serverRequest,
        GatewayEvent.Kind.requestCancel,
        GatewayEvent.Kind.connectionRequest,
        GatewayEvent.Kind.connectionUpdate,
        GatewayEvent.Kind.todoUpdated,
        GatewayEvent.Kind.promptSuggestion,
    ]

    private func drainHeldEvents() {
        if !heldEvents.isEmpty {
            let events = heldEvents
            heldEvents = []
            for event in events { applyLive(event) }
        }
        flushPendingDeltas()
    }

    private func applyLive(_ event: GatewayEvent) {
        switch event.type {
        case GatewayEvent.Kind.messageDelta:
            pendingMessageText += event.payload["text"]?.stringValue ?? ""
            scheduleDeltaFlush()
            return
        case GatewayEvent.Kind.reasoningDelta, GatewayEvent.Kind.thinkingDelta:
            pendingReasoningText += event.payload["text"]?.stringValue ?? ""
            scheduleDeltaFlush()
            return
        default:
            flushPendingDeltas()
            store.apply(event)
            // Before v1.1.1 only the queue in `session.info` says whose turn started.
            if [GatewayEvent.Kind.messageStart, GatewayEvent.Kind.sessionInfo].contains(event.type) {
                countStartedSends()
            }
        }
        if refetchWhenTurnEnds, !store.running {
            refetchWhenTurnEnds = false
            Task { await reloadHistory() }
        }
        if let rowID = store.takeIncompletePromptRow() { Task { await loadReply(rowID: rowID) } }
        if let change = SessionHistoryChange(event: event) {
            // Another viewer rewound (checkpoint restore, /undo), reset or
            // compacted this chat. A restore or compaction made here
            // refetches too; the newer reload wins.
            store.clearSuggestion()
            Task {
                await reloadHistory(notice: change.notice)
            }
        }
        // A session.title event may also rename; keep the stored id fresh
        // if the server re-anchors it.
        if event.type == GatewayEvent.Kind.sessionInfo,
            let stored = event.payload["stored_session_id"]?.stringValue, !stored.isEmpty
        {
            storedID = stored
            if let reported = activity.storedIDChanged(stored) {
                onSessionActivity?(reported, effectiveProfile ?? profile)
            }
        }
    }

    private func noteSessionActivity() {
        if let reported = activity.activity(storedID: storedID) {
            onSessionActivity?(reported, effectiveProfile ?? profile)
        }
    }

    private var pendingMessageText = ""
    private var pendingReasoningText = ""
    private var deltaFlushScheduled = false

    private func scheduleDeltaFlush() {
        guard !deltaFlushScheduled else { return }
        deltaFlushScheduled = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(80))
            deltaFlushScheduled = false
            flushPendingDeltas()
        }
    }

    private func flushPendingDeltas() {
        if !pendingReasoningText.isEmpty {
            store.apply(
                GatewayEvent(
                    type: GatewayEvent.Kind.reasoningDelta, sessionID: runtimeID,
                    payload: .object(["text": .string(pendingReasoningText)])))
            pendingReasoningText = ""
        }
        if !pendingMessageText.isEmpty {
            store.apply(
                GatewayEvent(
                    type: GatewayEvent.Kind.messageDelta, sessionID: runtimeID,
                    payload: .object(["text": .string(pendingMessageText)])))
            pendingMessageText = ""
        }
    }

    // MARK: Actions

    /// A newly created bot's first turn: it introduces itself, as on the
    /// desktop. Only into a live, empty chat, so reopening the chat, or one
    /// with a transcript, never sends it again.
    func sendKickoffIfFresh() async {
        guard runtimeID != nil, store.items.isEmpty, !store.running else { return }
        await submit(BotCreation.kickoff)
    }

    func submit(_ text: String, attachments: [PendingAttachment] = []) async {
        await trackingSubmission { await performSubmit(text, attachments: attachments) }
    }

    private func performSubmit(_ text: String, attachments: [PendingAttachment]) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return }
        if let command = SlashCommand(trimmed) {
            // A gateway refuses /queue as a command, but queues any prompt
            // behind the running turn: send the text as it is.
            if ["queue", "q"].contains(command.name), !attachments.isEmpty || sessionTools.isAuthority {
                if sessionTools.isAuthority, AuthorityCommands.managesQueue(command.arg),
                    attachments.isEmpty || !command.arg.isEmpty
                {
                    if isInvalidated { unusedFiles += attachments } else { self.attachments.putBack(attachments) }
                    store.appendNotice(
                        "Queued messages show above the composer, where you can edit, remove or send them. To add one: /queue <message>")
                } else {
                    await submitPrompt(command.arg, attachments: attachments)
                }
                return
            }
            await runSlash(command, attachments: attachments, replyTo: replyTarget)
            return
        }
        await submitPrompt(trimmed, attachments: attachments)
    }

    private func submitPrompt(_ text: String, attachments: [PendingAttachment]) async {
        let echoed = attachments.map(Self.echoAttachment(for:))
        let echoID = store.appendUserMessage(
            text, attachments: echoed, state: .sending, replyTo: replyTarget)
        replyTarget = nil
        if !attachments.isEmpty { pendingUploads[echoID] = attachments }
        await dispatch(text: text, echoID: echoID)
    }

    /// Reply to a message: the composer quotes it until the next prompt or
    /// until the quote is dismissed.
    func reply(to messageID: String) {
        guard let target = store.items.first(where: { $0.id == messageID })?.replyTarget else { return }
        replyTarget = target
    }

    /// The transcript row a composed attachment echoes as. Only images carry
    /// preview bytes: `previewData != nil` is what routes a row down the
    /// thumbnail branch, so a PDF's or file's raw bytes there would draw a
    /// broken image instead of the filename chip. Non-images render as chips
    /// on the live path, matching hydrated rows — which never carry
    /// attachment bytes at all, because the backend doesn't round-trip them.
    nonisolated static func echoAttachment(for attachment: PendingAttachment)
        -> MessageAttachment
    {
        MessageAttachment(
            id: attachment.id, kind: attachment.kind, filename: attachment.filename,
            previewData: attachment.kind == .image
                ? (attachment.thumbnail ?? attachment.data) : nil,
            localURL: attachment.kind.isClip ? attachment.localURL : nil)
    }

    /// A file the clip player can open for `attachment`: the copy written
    /// when it was attached, else a cached download of the server's copy
    /// (fetched now when missing). Throws when there is neither, or the
    /// server no longer has the clip (`HermesError.httpError` 404).
    func playableClipURL(for attachment: MessageAttachment) async throws -> URL {
        if let local = attachment.localURL, FileManager.default.fileExists(atPath: local.path) {
            return local
        }
        guard let serverPath = attachment.serverPath else {
            throw ClipPlaybackError.unavailable
        }
        let cached = MediaClipCache.downloadURL(
            forServerPath: serverPath, server: connection.endpoint.key)
        if FileManager.default.fileExists(atPath: cached.path) { return cached }
        try await connection.rest.downloadMediaFile(
            path: serverPath, profile: branchProfile, to: cached)
        return cached
    }

    /// Re-send a failed echo, keeping its identity (the retry updates the
    /// same bubble rather than appending a twin). Its attachments stay in
    /// `pendingUploads` until a send succeeds, so the retry re-stages them.
    func retrySend(messageID: String) async {
        guard case .user(let message)? = store.items.first(where: { $0.id == messageID }),
            message.sendState == .failed
        else { return }
        if failedCommands.contains(messageID), let command = SlashCommand(message.text) {
            let files = pendingUploads[messageID] ?? []
            discardFailed(messageID: messageID)
            await trackingSubmission {
                await Self.$isCommandRetry.withValue(true) {
                    await runSlash(command, attachments: files, replyTo: message.replyTo)
                }
            }
            return
        }
        store.setUserMessageState(id: messageID, .sending)
        store.clearSuggestion()
        await trackingSubmission {
            await dispatch(text: promptTextForEcho[messageID] ?? message.text, echoID: messageID)
        }
    }

    /// One id per user send, kept across its retries.
    private func submissionID(forEcho echoID: String) -> String {
        if let held = submissionIDs[echoID] { return held }
        let minted = UUID().uuidString.lowercased()
        submissionIDs[echoID] = minted
        store.bindEcho(echoID, submissionID: minted)
        return minted
    }

    private func dispatch(text: String, echoID: String) async {
        // Named before it waits its turn to go out: a prompt another device
        // starts meanwhile can read the same.
        _ = submissionID(forEcho: echoID)
        let previous = sendQueue
        let task = Task { [previous] in
            await previous?.value
            await self.performDispatch(text: text, echoID: echoID)
        }
        sendQueue = task
        await task.value
    }

    private func performDispatch(text: String, echoID: String) async {
        // Sent while the chat is still opening (Send only checks for text):
        // hold the echo at "sending" until the open settles, rather than
        // failing it with nothing sent.
        if runtimeID == nil { await waitForOpen() }
        guard let runtimeID else {
            store.setUserMessageState(id: echoID, .failed)
            return
        }
        await RuntimeSubmissionQueue.perform(on: connection, runtimeID: runtimeID) {
            await self.send(text: text, echoID: echoID, runtimeID: runtimeID)
        }
    }

    private func send(text: String, echoID: String, runtimeID: String) async {
        // A closed chat still sends: its session stays open until this ends.
        guard self.runtimeID == runtimeID else {
            store.setUserMessageState(id: echoID, .failed)
            return
        }
        let attachments = pendingUploads[echoID] ?? []
        let submissionID = submissionID(forEcho: echoID)
        var replyTo: ReplyTarget?
        if case .user(let echo)? = store.items.first(where: { $0.id == echoID }) { replyTo = echo.replyTo }
        do {
            // Submitting while busy doesn't error: the server queues,
            // redirects, or steers per its busy-input policy and says which
            // in the result — surface that, or "/steer worked but nothing
            // acknowledged it" (#6). Attachments are staged first and consumed
            // by the submit, with two cleanup modes: images, clips and PDF
            // pages are detached on failure (on the legacy wire an orphaned
            // staged image is silently swallowed by the NEXT prompt; on a
            // session authority the submit names its uploads, so an orphan is
            // inert there even though the detach can't reach it), while
            // staged files are inert —
            // nothing reads them until a prompt names them, so a failed send
            // simply leaves them unreferenced. Retrying a file send re-stages
            // it and the earlier orphan stays on the gateway disk as
            // `name-2.ext`; that residual is accepted.
            let receipt = try await withStaged(attachments, text: text, runtimeID: runtimeID) {
                // On a session authority the submit names its uploads
                // (`attachments`): that is all it attaches, so an upload a
                // failed send staged can't ride on the next prompt there,
                // where `image.detach` doesn't reach it.
                @Sendable [connection, submissionID, replyTo] text, uploads in
                try await connection.submit(
                    sessionID: runtimeID, text: text, submissionID: submissionID,
                    attachments: uploads, replyTo: replyTo)
            }
            let status = receipt.status
            hasSharedQueue = await connection.isSessionAuthority
            if hasSharedQueue, let admission = receipt.admissionID {
                store.bindEcho(echoID, admissionID: admission)
            }
            submissionIDs[echoID] = nil
            pendingUploads.removeValue(forKey: echoID)
            promptTextForEcho.removeValue(forKey: echoID)
            // The DB row exists after the first prompt; a created session
            // learns its stored id via session.info events.
            store.setUserMessageState(id: echoID, status == "queued" ? .queued : .sent)
            let isRunning = store.queue.contains { $0.admissionID == receipt.admissionID && $0.status == .started }
            if status == "queued", !store.hasStarted(echoID), !isRunning {
                queuedSends.insert(echoID)
            } else {
                acceptedSends += 1
            }
            noteSessionActivity()
            if receipt.droppedReply {
                store.setReply(of: echoID, to: nil)
                store.appendNotice(
                    "This Hermes version doesn't support replies, so your message was sent without the quote.")
            }
            if receipt.forwarded {
                // One gateway owns each chat (hermes v0.22+). It is running a
                // turn here for another app, a bot or cron, so the prompt
                // joined that owner's queue instead of running now.
                store.appendNotice(
                    "Another app or bot is running a turn in this chat. Your message is queued behind it and runs once that turn ends."
                )
                // Hermes hands over only the text.
                if replyTo != nil, !receipt.droppedReply {
                    store.setReply(of: echoID, to: nil)
                    store.appendNotice("The quote couldn't be queued with it, so your message goes without it.")
                }
            }
            if status == "redirected" || status == "steered" { store.noteJoinedTurn(echoID) }
            switch status {
            case "redirected":
                store.appendNotice("Redirecting the current turn to your message…")
            case "steered":
                store.appendNotice(
                    "Steering — the agent will see your message after its current action.")
            default:
                break  // streaming/queued are visible on the bubble itself.
            }
        } catch let error as HermesError
            where error.rpcReason == HermesError.RefusalReason.sessionOwnerUnconfirmed
        {
            // The owning gateway may have queued it already: no retry, or a
            // second copy would run. The server's message says to check.
            store.setUserMessageState(id: echoID, .unconfirmed)
            submissionIDs[echoID] = nil
            pendingUploads.removeValue(forKey: echoID)
            promptTextForEcho.removeValue(forKey: echoID)
            report(error)
        } catch {
            // The exact echo is marked, not removed: the user's text is
            // preserved for a one-tap retry (#17).
            // Unless its turn was seen starting: only the reply was lost, and
            // a retry would run the prompt again.
            if !store.hasStarted(echoID) { store.setUserMessageState(id: echoID, .failed) }
            report(error)
        }
    }

    /// The turn that started may be a queued prompt's. One that is gone
    /// from the chat was cancelled, or ran unseen: neither is this turn.
    private func countStartedSends() {
        guard !queuedSends.isEmpty else { return }
        var waiting: Set<String> = []
        for case .user(let message) in store.items where queuedSends.contains(message.id) {
            if message.sendState == .queued { waiting.insert(message.id) } else { acceptedSends += 1 }
        }
        queuedSends = waiting
    }

    /// Stage `attachments`, then run `submit` with the text naming the files
    /// and the uploads to list. A failure unstages them and rethrows.
    private func withStaged<Receipt: Sendable>(
        _ attachments: [PendingAttachment], text: String, runtimeID: String,
        submit: @escaping @Sendable (String, [StagedUpload]) async throws -> Receipt
    ) async throws -> Receipt {
        try await AttachmentUpload.dispatch(
            text: text,
            attachments: attachments,
            // @Sendable: the sequencer is nonisolated, so these closures
            // leave the MainActor — they touch nothing but the connection
            // actor and the values captured here.
            attach: { @Sendable [connection] attachment in
                func uploadFile() async throws -> StagedAttachment {
                    let result = try await connection.attachFile(
                        sessionID: runtimeID,
                        dataURL: FileAttachmentWire.dataURL(
                            attachment.data, filename: attachment.filename),
                        name: attachment.filename)
                    return StagedAttachment(detachPaths: [], refText: result.refText)
                }

                switch attachment.kind {
                case .image:
                    let result = try await connection.attachImageBytes(
                        sessionID: runtimeID,
                        base64: attachment.data.base64EncodedString(),
                        filename: attachment.filename)
                    return StagedAttachment(
                        detachPaths: [result.path], refText: nil,
                        uploads: result.stagedUpload.map { [$0] } ?? [])
                case .pdf:
                    do {
                        let result = try await connection.attachPDF(
                            sessionID: runtimeID,
                            base64: attachment.data.base64EncodedString(),
                            filename: attachment.filename)
                        // Pages render to PNGs in the image staging folder.
                        return StagedAttachment(
                            detachPaths: result.pagePaths, refText: nil,
                            uploads: result.pagePaths.map {
                                StagedUpload(path: $0, mime: "image/png")
                            })
                    } catch let HermesError.rpcError(code, _, _)
                        where code == 5028 || code == -32601
                    {
                        // No poppler on the gateway (or a pre-pdf.attach backend):
                        // degrade to a workspace file the agent reads with its tools.
                        return try await uploadFile()
                    }
                case .file:
                    return try await uploadFile()
                case .audio, .video:
                    do {
                        // Staged like an image: the next submit takes it,
                        // and a failed send detaches it.
                        let result = try await connection.attachMediaBytes(
                            sessionID: runtimeID,
                            base64: attachment.data.base64EncodedString(),
                            filename: attachment.filename)
                        return StagedAttachment(
                            detachPaths: [result.path], refText: nil,
                            uploads: [result.stagedUpload])
                    } catch let error as HermesError where error.isMethodNotFound {
                        // A backend before v1.0.4: send the clip as a
                        // workspace file the agent opens with its tools.
                        return try await uploadFile()
                    }
                }
            },
            // Cleanup must outlive cancellation: a cancelled send still
            // has to unstage what it staged, and an inherited-cancellation
            // detach would no-op and leak the image into the next prompt.
            // The shield is an unstructured `Task` (NOT detached): it
            // doesn't inherit the caller's cancellation, so a cancelled
            // send still completes the detach. Detached isn't needed for
            // that and would only leave the actor context. Awaiting its
            // value keeps the sequencer's ordering.
            detach: { @Sendable [connection] path in
                await Task {
                    try? await connection.detachImage(sessionID: runtimeID, path: path)
                }.value
            },
            submit: submit)
    }

    // MARK: Slash commands

    /// Run a composer slash command the way Desktop does (hermes v0.23):
    /// `slash.exec`, falling back to `command.dispatch`, and act on the
    /// directive it returns. A few commands are the client's job.
    /// `attachments` go with the command when it takes files, `replyTo` and
    /// they with the prompt it sends; any other leaves them in the composer.
    private func runSlash(
        _ command: SlashCommand, attachments: [PendingAttachment], replyTo: ReplyTarget?, aliasDepth: Int = 0
    ) async {
        do {
            if !attachments.isEmpty, try await refusesFiles(command) {
                giveBack(command, attachments: attachments, replyTo: replyTo)
                return
            }
        } catch {
            // Not known to take them, so not run: it might drop them.
            if commandFailed(command, attachments: attachments, replyTo: replyTo) {
                self.attachments.putBack(attachments)
            }
            store.appendNotice("/\(command.name) failed: \(Self.describe(error))", level: .error)
            return
        }
        guard await runSlashCommand(command, attachments: attachments, replyTo: replyTo, aliasDepth: aliasDepth),
            !attachments.isEmpty
        else { return }
        guard !isInvalidated else {
            unusedFiles += attachments
            return
        }
        self.attachments.putBack(attachments)
        store.appendNotice("/\(command.name) didn't use your attachments. They're still in the composer.")
    }

    /// Commands that act on their text at once, without a prompt the files
    /// could go with, or that leave this chat and its composer.
    private static let commandsRunWithoutFiles: Set<String> = [
        "bg", "background", "steer", "s", "loop", "proactive", "new", "reset",
    ]
    /// Commands a session authority gives files to (hermes v1.0.7). Others
    /// can't: their /review takes none, and their /btw can't read them.
    private static let commandsRunWithFiles: Set<String> = ["btw", "review", "refine"]

    /// The command wasn't run: its text and files go back to the composer.
    private func giveBack(_ command: SlashCommand, attachments: [PendingAttachment], replyTo: ReplyTarget?) {
        if commandFailed(command, attachments: attachments, replyTo: replyTo) {
            self.attachments.putBack(attachments)
        }
        store.appendNotice("/\(command.name) can't take attachments here, so it wasn't run.")
    }

    private func refusesFiles(_ command: SlashCommand) async throws -> Bool {
        if Self.commandsRunWithoutFiles.contains(command.name) { return true }
        guard Self.commandsRunWithFiles.contains(command.name) else { return false }
        return try await !connection.commandsTakeFiles()
    }

    /// Run a command that takes files itself. False when its files still have
    /// to go back; nil when it takes none and hasn't run yet.
    private func runWithFiles(
        _ command: SlashCommand, attachments: [PendingAttachment], replyTo: ReplyTarget?, runtimeID: String
    ) async throws -> Bool? {
        if !Self.commandsRunWithFiles.contains(command.name) {
            // A command the user defined may be another name for one of them.
            // Only the server knows, and it refuses the files if not. It
            // reads `-` and `_` alike.
            func spelled(_ name: String) -> String { name.replacingOccurrences(of: "_", with: "-") }
            guard await connection.isSessionAuthority,
                try await connection.userSlashCommands(sessionID: runtimeID)
                    .contains(where: { spelled($0) == spelled(command.name) })
            else { return nil }
        }
        do {
            let result = try await withStaged(attachments, text: command.arg, runtimeID: runtimeID) {
                @Sendable [connection] text, uploads in
                var command = command
                command.arg = text
                return try await connection.runSlash(sessionID: runtimeID, command: command, attachments: uploads)
            }
            appendOutput(result.output, of: command)
            return result.usedAttachments
        } catch let error as HermesError where error.commandRefusingAttachments != nil {
            // Nothing ran, and the server names what the command stands for.
            guard let resolved = error.commandRefusingAttachments,
                Self.commandsRunWithFiles.contains(resolved) || Self.commandsRunWithoutFiles.contains(resolved)
            else { return nil }
            giveBack(command, attachments: attachments, replyTo: replyTo)
            return true
        }
    }

    private func appendOutput(_ text: String, of command: SlashCommand) {
        let body = text.trimmingCharacters(in: .newlines)
        store.appendNotice("/\(command.commandText)\n\(body.isEmpty ? "(no output)" : body)", level: .output)
    }

    /// True when the command sent nothing its attachments could go with.
    private func runSlashCommand(
        _ command: SlashCommand, attachments: [PendingAttachment], replyTo: ReplyTarget?, aliasDepth: Int
    ) async -> Bool {
        // Apply the same policy to typed commands and expanded aliases.
        // `/compact <argument>` compresses in place too, below: it can't fork.
        if isCanonicalBotChat, BotChatPolicy.isCompactCommand(command),
            !(command.name == "compact" && !command.arg.isEmpty && sessionTools.isAuthority)
        {
            await runCanonicalCompact()
            return true
        }
        switch command.name {
        case "new", "reset":
            // Over this socket the slash worker can't start a session (it
            // times out with 5030); Desktop opens a new chat itself too.
            onNewChatRequested?()
            return true
        // A session authority runs only `/model --runtime`.
        case "model" where command.arg.isEmpty || (sessionTools.isAuthority
            && command.arg.prefix { !$0.isWhitespace }.lowercased() != "--runtime"),
            "reasoning" where command.arg.isEmpty:
            settingsRequested = true
            return true
        case "btw":
            return await askSideQuestion(command, attachments: attachments, replyTo: replyTo)
        default:
            break
        }
        guard let runtimeID else {
            errorMessage = "The session isn't open yet — try again in a moment."
            return commandFailed(command, attachments: attachments, replyTo: replyTo)
        }
        do {
            // The server runs its own command, not a user's of the same name.
            if !attachments.isEmpty, !AuthorityCommands.handled.contains(command.name),
                let settled = try await runWithFiles(
                    command, attachments: attachments, replyTo: replyTo, runtimeID: runtimeID)
            {
                return !settled
            }
            if sessionTools.isAuthority, try await runRefusedCommand(command, runtimeID: runtimeID) {
                return true
            }
            let outcome = try await connection.runSlash(sessionID: runtimeID, command: command)
            return await apply(
                outcome, of: command, attachments: attachments, replyTo: replyTo, aliasDepth: aliasDepth)
        } catch {
            store.appendNotice("/\(command.name) failed: \(Self.describe(error))", level: .error)
            return commandFailed(command, attachments: attachments, replyTo: replyTo)
        }
    }

    /// Run a command a session authority refuses and leaves to the client.
    /// False for any other.
    private func runRefusedCommand(_ command: SlashCommand, runtimeID: String) async throws -> Bool {
        switch command.name {
        case "undo", "retry":
            // Until a retried message is back, the newest one is an older one.
            guard !isRetrying else {
                store.appendNotice("Still sending your last message again. Run /\(command.name) after that.")
                break
            }
            if command.name == "undo" {
                try await undo(command, runtimeID: runtimeID)
            } else {
                isRetrying = true
                defer { isRetrying = false }
                try await retryLast(command, runtimeID: runtimeID)
            }
        case "stop":
            let wasRunning = store.running
            var failure: Error?
            var turnStopped = wasRunning
            do { try await sendInterrupt(runtimeID) } catch {
                turnStopped = false
                if wasRunning { failure = error }
            }
            var stopped = StoppedBackgroundWork(processes: 0, subagents: 0)
            do { stopped = try await connection.stopBackgroundWork(sessionID: runtimeID) } catch { failure = failure ?? error }
            var ended: [String] = []
            if stopped.processes > 0 { ended.append("\(stopped.processes) background process\(stopped.processes == 1 ? "" : "es")") }
            if stopped.subagents > 0 { ended.append("\(stopped.subagents) background subagent\(stopped.subagents == 1 ? "" : "s")") }
            if turnStopped { ended.insert("the current turn", at: 0) }
            if !ended.isEmpty { store.appendNotice("Stopped \(ended.joined(separator: ", ")).") }
            if let failure { throw failure }
            if ended.isEmpty { store.appendNotice("Nothing was running.") }
        case "steer", "s":
            guard !command.arg.isEmpty else {
                store.appendNotice("Usage: /steer <message> — adds it to the running turn without stopping it.")
                break
            }
            do {
                if try await connection.steerSession(sessionID: runtimeID, text: command.arg) {
                    store.appendNotice("Added to the running turn: \(command.arg)")
                } else {
                    // No turn took it: it's the next message.
                    await submitPrompt(command.arg, attachments: [])
                }
            } catch {
                if !isInvalidated, !Self.isCommandRetry { prefillComposer("/\(command.commandText)") }
                throw error
            }
        case "compress", "compact":
            store.appendNotice("Compressing the chat…")
            let report = try await connection.compress(sessionID: runtimeID, arg: command.arg)
            let text = report.lines.isEmpty ? "Compression: \(report.status)" : report.lines.joined(separator: "\n")
            if report.status == "compressed" {
                await reloadHistory(notice: text)
            } else {
                store.appendNotice(text)
            }
        default:
            return false
        }
        return true
    }

    /// `/undo [N]`: take back the newest N messages and what followed them,
    /// and put the oldest of them in the composer.
    private func undo(_ command: SlashCommand, runtimeID: String) async throws {
        guard let turns = AuthorityCommands.undoCount(command.arg) else {
            store.appendNotice("Usage: /undo [number of messages]")
            return
        }
        guard let undone = try await rewind(turns, for: command, runtimeID: runtimeID) else {
            store.appendNotice(turns == 1 ? "Nothing to undo." : "This chat has fewer than \(turns) messages to undo.")
            return
        }
        await handBack(undone)
    }

    /// `/retry`: take back the newest message and what followed it, and send
    /// it again. One that never went through is just sent.
    private func retryLast(_ command: SlashCommand, runtimeID: String) async throws {
        guard command.arg.isEmpty else {
            store.appendNotice("Usage: /retry (sends your last message again)")
            return
        }
        // Refused here, before anything is removed.
        let last = store.items.reversed().lazy.compactMap { item -> UserMessage? in
            if case .user(let message) = item { return message }
            return nil
        }.first
        if let last {
            if failedCommands.contains(last.id) {
                store.appendNotice("Your last command didn't run. Use Retry on it to run it.")
                return
            }
            if last.sendState == .failed {
                await retrySend(messageID: last.id)
                return
            }
            if last.sendState == .unconfirmed {
                store.appendNotice("Your last message may still be on its way, so it wasn't sent again.")
                return
            }
            if last.sendState == .sending || store.waitingRow(forEcho: last.id) != nil {
                store.appendNotice("Your last message hasn't run yet, so there's nothing to retry.")
                return
            }
            if !last.attachments.isEmpty {
                store.appendNotice(
                    "/retry can't send files again. To resend this message, run /undo and attach them again.")
                return
            }
        }
        guard let undone = try await rewind(1, for: command, runtimeID: runtimeID) else {
            store.appendNotice("Nothing to retry.")
            return
        }
        var message = AttachmentMarkers.parse(text: undone.message.text, rawContent: undone.message.raw["content"])
        // A skill's row holds the prompt the command became, and shows the
        // command with its line breaks gone: send the prompt.
        let prompt = AuthorityCommands.expandedPrompt(of: undone.message)
        // Not the message shown last: another device's, or what an unanswered
        // /undo removed (`rewindTurns`), which isn't wanted back.
        func words(_ text: String) -> [Substring] { text.split(whereSeparator: \.isWhitespace) }
        let isShown =
            last.map { $0.rowID == undone.message.rowID || ($0.rowID == nil && words($0.text) == words(message.text)) }
            ?? false
        // Its bubble still has the text as it was sent.
        if AttachmentMarkers.hasExpansion(message.text), let last, message.text.hasPrefix(last.text) {
            message.text = last.text
        }
        guard isShown, undone.turns == 1, !AttachmentMarkers.hasExpansion(prompt ?? message.text), storedAttachments(of: undone.message).isEmpty, !message.text.isEmpty,
            // The server would run it. Steering text can read like this too.
            prompt != nil || SlashCommand(message.text) == nil
        else {
            await handBack(undone)
            return
        }
        await reloadHistory(notice: "Sending your last message again. Files the agent changed stay as they are.")
        let echoID = store.appendUserMessage(message.text, state: .sending, replyTo: undone.message.replyTo)
        if let prompt { promptTextForEcho[echoID] = prompt }
        await dispatch(text: prompt ?? message.text, echoID: echoID)
    }

    /// The files a stored message went with. A skill's row shows none, but its
    /// prompt names them.
    private func storedAttachments(of message: TranscriptMessage) -> [MessageAttachment] {
        let shown = AttachmentMarkers.parse(text: message.text, rawContent: message.raw["content"]).attachments
        guard shown.isEmpty, let prompt = AuthorityCommands.expandedPrompt(of: message) else { return shown }
        return AttachmentMarkers.parse(text: prompt, rawContent: nil).attachments
    }

    private func rewind(_ turns: Int, for command: SlashCommand, runtimeID: String) async throws -> RewoundTurns? {
        guard let storedID else { throw HermesError.notConnected }
        do {
            return try await connection.rewindTurns(
                sessionID: runtimeID, storedID: storedID, turns: turns, profile: effectiveProfile ?? profile)
        } catch let error as HermesError {
            switch error {
            case .timeout, .connectionClosed:
                // The next /undo asks after this one first (`rewindTurns`).
                store.appendNotice(
                    "The connection dropped during /\(command.name), so it may have gone through. If the message is gone, run /undo \(command.name == "undo" ? "again " : "")before sending anything to get its text back.")
            default: break
            }
            throw error
        }
    }

    /// Reload without the messages a rewind removed, and put the oldest of
    /// them in the composer.
    private func handBack(_ undone: RewoundTurns) async {
        // Another client may have sent its text in parts, which no chat here
        // shows.
        let parts = undone.message.raw["content"]?.arrayValue?.compactMap { $0.stringValue ?? $0["text"]?.stringValue }
        let text = undone.message.text.isEmpty ? parts?.joined() ?? "" : undone.message.text
        let message = AttachmentMarkers.parse(text: text, rawContent: undone.message.raw["content"])
        var notice =
            undone.turns == 1
            ? "Took back your last message and what followed it."
            : "Took back your last \(undone.turns) messages and what followed them."
        notice += " Files the agent changed stay as they are."
        if !storedAttachments(of: undone.message).isEmpty { notice += " Attach the message's files again to resend them." }
        if isInvalidated || composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if !message.text.isEmpty { returnToComposer(message.text) }
        } else {
            // Typed meanwhile: keep it.
            if !message.text.isEmpty {
                removedMessageNotices.append(notice + " Its text was:\n\(message.text)")
                await reloadHistory()
                // Closed before it could be read.
                if isInvalidated { returnToComposer(message.text) }
                return
            }
        }
        await reloadHistory(notice: notice)
    }

    /// Text a command took out of the chat.
    private func returnToComposer(_ text: String) {
        if isInvalidated {
            // No composer is left to edit it in.
            unsentCommands.append(UnsentWork.Message(text: text, attachments: []))
        } else {
            prefillComposer(text)
        }
    }

    private func apply(
        _ outcome: SlashOutcome, of command: SlashCommand, attachments: [PendingAttachment],
        replyTo: ReplyTarget?, aliasDepth: Int
    ) async -> Bool {
        switch outcome {
        case .output(let text):
            appendOutput(text, of: command)
            return true
        case .alias(let target):
            // An alias chain that loops back on itself would never end.
            guard aliasDepth < 3,
                let next = SlashCommand("/\(target)" + (command.arg.isEmpty ? "" : " \(command.arg)"))
            else {
                store.appendNotice("/\(command.name): alias loop", level: .error)
                return true
            }
            // It puts back what it doesn't send itself.
            await runSlash(next, attachments: attachments, replyTo: replyTo, aliasDepth: aliasDepth + 1)
            return false
        case .prefill(let message, let notice):
            if let notice, !notice.isEmpty { store.appendNotice(notice) }
            returnToComposer(message)
            return true
        case .send(let message, let display, let notice):
            if let notice, !notice.isEmpty { store.appendNotice(notice) }
            guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                store.appendNotice("/\(command.name): nothing to send", level: .error)
                return true
            }
            // A skill's message is the expanded skill body, written for the
            // model: the bubble shows the invocation instead.
            let shown = display ?? message
            let echoID = store.appendUserMessage(
                shown, attachments: attachments.map(Self.echoAttachment(for:)), state: .sending, replyTo: replyTo)
            if !attachments.isEmpty { pendingUploads[echoID] = attachments }
            if replyTarget == replyTo { replyTarget = nil }
            if shown != message { promptTextForEcho[echoID] = message }
            await dispatch(text: message, echoID: echoID)
            return false
        }
    }

    /// `/btw` — answered on the side from a snapshot of the conversation;
    /// the running turn keeps going. The answer lands as a note. True when it
    /// wasn't asked, so its attachments go back.
    private func askSideQuestion(
        _ command: SlashCommand, attachments: [PendingAttachment], replyTo: ReplyTarget?
    ) async -> Bool {
        let question = command.arg
        guard !question.isEmpty else {
            store.appendNotice("Usage: /btw <question> — asks on the side without stopping the agent.")
            return true
        }
        guard let runtimeID else {
            errorMessage = "The session isn't open yet — try again in a moment."
            return commandFailed(command, attachments: attachments, replyTo: replyTo)
        }
        do {
            _ = try await withStaged(attachments, text: question, runtimeID: runtimeID) {
                @Sendable [connection] text, uploads in
                try await connection.askSideQuestion(sessionID: runtimeID, text: text, attachments: uploads)
            }
            let names = attachments.map(\.filename).joined(separator: ", ")
            store.appendNotice("Asking on the side: \(question)" + (names.isEmpty ? "" : " (\(names))"))
            return false
        } catch {
            store.appendNotice("/btw failed: \(Self.describe(error))", level: .error)
            return commandFailed(command, attachments: attachments, replyTo: replyTo)
        }
    }

    // MARK: Session settings

    enum ModelSwitchOutcome: Equatable {
        case switched(warning: String?)
        /// An expensive model: nothing changed until the user confirms.
        case needsConfirmation(String)
        case failed(String)
    }

    func loadModelOptions() async throws -> ModelOptions {
        try await connection.loadModelOptions(sessionID: runtimeID)
    }

    /// `session.account_usage` for this chat. A -32601 hides the row.
    func loadAccountUsage() async throws -> AccountUsage {
        guard let runtimeID else { throw HermesError.notConnected }
        do {
            return try await connection.accountUsage(sessionID: runtimeID)
        } catch let error as HermesError where error.isMethodNotFound {
            sessionTools.noteMissing(.accountUsage)
            throw error
        }
    }

    /// `session.worktrees` for this chat; empty when unavailable or on any
    /// error (a secondary surface: logged, never shown). A -32601 hides it.
    func loadWorktrees() async -> [SessionWorktree] {
        guard let runtimeID, sessionTools.isAvailable(.worktrees) else { return [] }
        do {
            return try await connection.sessionWorktrees(sessionID: runtimeID)
        } catch is CancellationError {
            return []  // the sheet's task was cancelled (push/pop); not a failure
        } catch {
            if (error as? HermesError)?.isMethodNotFound == true { sessionTools.noteMissing(.worktrees) }
            Self.logger.error("session.worktrees failed: \(Self.describe(error))")
            return []
        }
    }

    /// Runs a canonical session-tool call for this chat: notes -32601 as
    /// missing (hiding the surface) and rethrows everything.
    private func sessionToolCall<T>(
        _ tool: SessionTool, _ body: (String) async throws -> T
    ) async throws -> T {
        guard let runtimeID else { throw HermesError.notConnected }
        guard sessionTools.isAvailable(tool) else { throw SessionToolUnavailable() }
        do {
            return try await body(runtimeID)
        } catch let error as HermesError where error.isMethodNotFound {
            sessionTools.noteMissing(tool)
            throw error
        }
    }

    func loadSubagents() async throws -> SubagentRoster {
        try await sessionToolCall(.subagents) { try await connection.listSubagents(sessionID: $0) }
    }

    func loadSubagentTail(_ subagentID: String) async throws -> SubagentTail {
        try await sessionToolCall(.subagents) {
            try await connection.subagentTail(sessionID: $0, subagentID: subagentID)
        }
    }

    func steerSubagent(_ subagentID: String, text: String) async throws -> SteerOutcome {
        try await sessionToolCall(.subagents) {
            try await connection.steerSubagent(sessionID: $0, subagentID: subagentID, text: text)
        }
    }

    /// Hard-interrupts one child. False when it had already finished.
    func stopSubagent(_ subagentID: String) async throws -> Bool {
        try await sessionToolCall(.subagents) {
            try await connection.interruptSubagent(sessionID: $0, subagentID: subagentID)
        }
    }

    func loadCheckpoints() async throws -> CheckpointList {
        try await sessionToolCall(.checkpoints) { try await connection.listCheckpoints(sessionID: $0) }
    }

    func loadCheckpointDiff(_ hash: String) async throws -> CheckpointDiff {
        try await sessionToolCall(.checkpoints) { try await connection.checkpointDiff(sessionID: $0, hash: hash) }
    }

    /// True while a restore (its RPC and any transcript refetch) runs.
    private(set) var restoreInFlight = false

    /// Whole-tree safe restore. The server may remove the newest turn; when
    /// it does, the transcript is refetched so the removed rows go away.
    /// One at a time: each server restore rewinds a turn, so a second one
    /// overlapping the first would drop a turn the user never chose.
    func restoreCheckpoint(_ hash: String) async throws -> CheckpointRestore {
        guard !store.running, !restoreInFlight else { throw HermesError.sessionBusy(message: nil) }
        restoreInFlight = true
        defer { restoreInFlight = false }
        let result = try await sessionToolCall(.checkpoints) {
            try await connection.restoreCheckpoint(sessionID: $0, hash: hash)
        }
        if result.historyRemoved > 0 { await reloadHistory() }
        return result
    }

    /// Switch this chat's model only; the profile default stays. The new
    /// model shows once the server's `session.info` reports it.
    func switchModel(_ model: String, provider: String, confirmed: Bool = false) async
        -> ModelSwitchOutcome
    {
        guard let runtimeID else { return .failed("The session isn't open yet.") }
        do {
            let result = try await connection.setSessionModel(
                sessionID: runtimeID, model: model, provider: provider,
                confirmExpensiveModel: confirmed)
            if result.confirmRequired {
                return .needsConfirmation(
                    result.confirmMessage ?? "\(model) costs more than your current model.")
            }
            if let warning = result.warning, !warning.isEmpty { store.appendNotice(warning) }
            return .switched(warning: result.warning)
        } catch {
            return .failed(Self.describe(error))
        }
    }

    /// Nil on success, else the error to show.
    func setReasoning(_ level: String) async -> String? {
        guard let runtimeID else { return "The session isn't open yet." }
        do {
            _ = try await connection.setSessionReasoning(sessionID: runtimeID, level: level)
            return nil
        } catch {
            return Self.describe(error)
        }
    }

    func setYolo(_ enabled: Bool) async -> String? {
        guard let runtimeID else { return "The session isn't open yet." }
        do {
            _ = try await connection.setSessionYolo(sessionID: runtimeID, enabled: enabled)
            return nil
        } catch {
            return Self.describe(error)
        }
    }

    /// The approval mode of the profile this chat runs in.
    func loadApprovalMode() async -> ApprovalMode? {
        try? await connection.approvalMode(profile: effectiveProfile ?? profile)
    }

    func setApprovalMode(_ mode: ApprovalMode) async -> String? {
        do {
            _ = try await connection.setApprovalMode(mode, profile: effectiveProfile ?? profile)
            return nil
        } catch {
            return Self.describe(error)
        }
    }

    /// Ranked completions for the composer's `/` token; empty on any error,
    /// so a slow or old backend just shows no list. Commands this chat would
    /// refuse are left out.
    func slashCompletions(for text: String) async -> SlashCompletions? {
        guard let found = try? await connection.slashCompletions(text: text, sessionID: runtimeID) else { return nil }
        if refusedCommands == nil, let runtimeID {
            let generation = beginGeneration
            let refused = try? await connection.refusedSlashCommands(sessionID: runtimeID)
            // A failure hides nothing until the chat reopens: asking again on
            // every keystroke would hold up the list. A lookup superseded by
            // the next keystroke says nothing.
            if generation == beginGeneration, !Task.isCancelled { refusedCommands = refused ?? [] }
        }
        return AuthorityCommands.offered(found, typed: text, refused: refusedCommands ?? [])
    }

    /// A Bot Chat never forks: compress the working context in place and
    /// re-resume, so the same conversation continues with fresh headroom.
    /// Compression can rotate the lineage tip — the re-resume's re-anchor
    /// logic follows it.
    private func runCanonicalCompact() async {
        guard let runtimeID, let storedID else {
            errorMessage = "The session isn't open yet — try again in a moment."
            return
        }
        store.appendNotice(
            "A Bot Chat never forks — compressing the working context in place…")
        do {
            let status = try await connection.compressSession(sessionID: runtimeID)
            switch status {
            case "compressed":
                await begin(.resume(sessionSummaryForResume(storedID: storedID)))
            case "pending":
                store.appendNotice(
                    "Compression is still running server-side — the transcript refreshes when it lands."
                )
            default:
                store.appendNotice("Compression ended early (\(status)).", level: .error)
            }
        } catch {
            report(error)
        }
    }

    func interrupt() async {
        guard let runtimeID else { return }
        try? await sendInterrupt(runtimeID)
    }

    private func sendInterrupt(_ runtimeID: String) async throws {
        // Sent either way: it marks the interrupt as a person's Stop, which
        // also pauses the chat's running goal.
        let hold = !store.visibleQueue.filter { $0.status == .queued }.isEmpty
        try await connection.interruptSession(sessionID: runtimeID, holdQueue: hold)
    }

    func resumeQueue() async {
        guard let runtimeID else { return }
        do { try await connection.resumeQueue(sessionID: runtimeID) } catch {
            report(error)
        }
    }

    func loadOlderMessages() async {
        guard canLoadOlder || historyError != nil, let storedID, !isLoading else { return }
        // Same discipline as first-page hydration and retryHistory (#96): a
        // resume can supersede this fetch — and re-anchor to a continuation
        // session — while it is in flight, and the late page belongs to the
        // session it was fetched for, not to the one now on screen.
        let generation = beginGeneration
        let history = historyGeneration
        isLoading = true
        defer { if generation == beginGeneration, history == historyGeneration { isLoading = false } }
        let result = await Self.fetchPage(
            connection, storedID: storedID, offset: olderCursor == nil ? loadedOffset : 0,
            beforeCursor: olderCursor, profile: effectiveProfile ?? profile)
        guard generation == beginGeneration, history == historyGeneration, storedID == self.storedID
        else { return }
        switch result {
        case .success(let page):
            store.prependOlder(page.messages)
            loadedOffset += page.messages.count
            olderCursor = page.nextCursor
            canLoadOlder =
                !page.messages.isEmpty
                && (page.hasMore ?? (page.returned == (page.limit ?? Self.pageSize)))
            historyError = nil
        case .failure(let error):
            // Keep the retry path visible even though canLoadOlder stays
            // true — a silent failure here permanently hid older history.
            historyError = "Couldn't load earlier messages: \(Self.describe(error))"
        }
    }

    func rename(_ title: String) async {
        // The canonical title IS the bot relationship: the gateway's registry
        // resolves by the exact name "Bot Chat", so renaming it severs the
        // forever-chat and the next open would mint a replacement. The UI
        // hides Rename for canonical chats; this guard covers every other
        // path to the title write.
        guard !isCanonicalBotChat else {
            store.appendNotice(
                "This is the bot's canonical Bot Chat — its title is its identity and can't change.",
                level: .error)
            return
        }
        guard let runtimeID else { return }
        _ = try? await connection.setSessionTitle(sessionID: runtimeID, title: title)
    }

    // MARK: Blocking-prompt responses

    // The agent thread stays frozen until an answer actually reaches the
    // server, so the pending prompt is cleared only after the RPC succeeds —
    // on failure it stays up for a retry and the error is surfaced. Clearing
    // is identity-guarded: the RPC suspends this actor, and a NEWER request
    // arriving mid-flight must not be wiped by the older response.
    //
    // Transport success is NOT delivery: a late answer resolves with
    // `status: "expired"` and the agent never sees it. The stale card is
    // closed either way, but an expired answer surfaces a transcript notice
    // instead of silently pretending the password/credential landed.

    /// What actually happened to an answered blocking prompt.
    enum PromptDeliveryOutcome {
        /// The agent received the answer.
        case delivered
        /// The request expired server-side first — the answer was discarded.
        case expired
        /// The RPC failed; the prompt stays up for a retry.
        case failed
    }

    /// `include`: the jobs an allow keeps, for a card that lists `jobs`.
    @discardableResult
    func respondApproval(
        _ request: ApprovalRequest, choice: String, include: [Int]? = nil
    ) async -> Bool {
        guard let id = request.serverRequestID else {
            return await respondAuthorityApproval(request, choice: choice, include: include)
        }
        // Expired choices also close the card.
        let outcome = await deliver(
            id, ServerRequestResult.approval(choice: choice, include: include), what: "choice",
            clear: { self.store.clearApproval(matching: request) })
        return outcome != .failed
    }

    /// Skip a connection card. Chat has no in-app MCP install, connector
    /// sign-in or catalog flow yet, so skipping every target and continuing
    /// is the only actionable answer. It unblocks the agent at once instead
    /// of leaving it to wait out the operation's deadline.
    func skipConnection(_ request: ConnectionRequest) async -> PromptDeliveryOutcome {
        guard let runtimeID else { return .failed }
        let answer = ConnectionAnswer(
            targets: request.targets.map { .init(name: $0.name, status: .skipped) },
            continueOperation: true)
        do {
            try await connection.respondConnection(
                sessionID: runtimeID, opID: request.opID, answer: answer,
                desktopContract: handle?.desktopContract)
            store.clearConnection(opID: request.opID)
            return .delivered
        } catch {
            report(error)
            return .failed
        }
    }

    func respondClarify(requestID: String, answer: String) async -> PromptDeliveryOutcome {
        if let prompt = store.pendingClarify, prompt.requestID == requestID, prompt.serverRequestID == nil {
            return await respondAuthorityClarify(prompt, answer: answer)
        }
        return await deliver(
            requestID, ServerRequestResult.clarify(answer: answer), what: "answer",
            clear: { self.store.clearClarify(requestID: requestID) })
    }

    /// Skip a whole BATCH clarify. Upstream's contract cancels a batch with
    /// a result carrying neither `answer` nor `answers`; answers already
    /// locked with `clarify.lock` are dropped with it.
    func skipBatchClarify(requestID: String) async -> PromptDeliveryOutcome {
        await deliver(
            requestID, ServerRequestResult.clarifyCancelAll, what: "answer",
            clear: { self.store.clearClarify(requestID: requestID) })
    }

    /// One answered question of a BATCH clarify. The batch resolves when the
    /// last question locks; until then answers stay editable server-side.
    enum BatchClarifyOutcome {
        /// Locked; these qids are still waiting.
        case progress(remaining: [String])
        /// That was the last one — the batch resolved and the card cleared.
        case completed
        case expired
        case failed
    }

    func respondClarifyQuestion(
        requestID: String, questionID: String, answer: String
    ) async -> BatchClarifyOutcome {
        do {
            guard
                let remaining = try await connection.lockClarifyAnswer(
                    requestID: requestID, questionID: questionID, answer: answer,
                    sessionID: runtimeID)
            else {
                _ = settlePrompt(
                    .expired, requestID: requestID, what: "answer",
                    clear: { self.store.clearClarify(requestID: requestID) })
                return .expired
            }
            if remaining.isEmpty {
                store.clearClarify(requestID: requestID)
                announceSettled(requestID)
                return .completed
            }
            return .progress(remaining: remaining)
        } catch {
            report(error)
            return .failed
        }
    }

    func respondSudo(requestID: String, password: String) async -> PromptDeliveryOutcome {
        await deliver(
            requestID, ServerRequestResult.value(password), what: "password",
            clear: { self.store.clearSudo(requestID: requestID) })
    }

    func respondSecret(requestID: String, value: String) async -> PromptDeliveryOutcome {
        await deliver(
            requestID, ServerRequestResult.value(value), what: "credential",
            clear: { self.store.clearSecret(requestID: requestID) })
    }

    /// A session authority raised this approval as an event: answer it by
    /// `prompt_id` and the generation it was raised in.
    private func respondAuthorityApproval(
        _ request: ApprovalRequest, choice: String, include: [Int]?
    ) async -> Bool {
        guard let promptID = request.requestID else { return false }
        do {
            try await connection.respondApproval(
                sessionID: request.sessionID, choice: choice, requestID: promptID,
                executionGeneration: request.executionGeneration, include: include)
            store.clearApproval(matching: request)
            return true
        } catch {
            report(error)
            return false
        }
    }

    /// A session authority raised this clarify as an event: answer it by
    /// `prompt_id` and the generation it was raised in.
    private func respondAuthorityClarify(_ prompt: ClarifyRequest, answer: String) async
        -> PromptDeliveryOutcome
    {
        guard let sessionID = prompt.sessionID ?? runtimeID else { return .failed }
        do {
            let status = try await connection.respondClarifyPrompt(
                sessionID: sessionID, promptID: prompt.requestID, answer: answer,
                executionGeneration: prompt.executionGeneration)
            return settlePrompt(
                status, requestID: prompt.requestID, what: "answer",
                clear: { self.store.clearClarify(requestID: prompt.requestID) })
        } catch {
            report(error)
            return .failed
        }
    }

    // MARK: Shared queue (session authority)

    /// Run a queued prompt now, as a steer into the running turn.
    func steerQueued(_ row: QueuedPrompt) async {
        guard let runtimeID else { return }
        do {
            try await connection.steerQueued(sessionID: runtimeID, admissionID: row.admissionID)
        } catch {
            report(error)
        }
    }

    /// Events after which the session's process list may have changed.
    private func noteStatusTrigger(_ event: GatewayEvent) {
        if let control = SessionControlState(event: event) {
            status.apply(control: control)
            return
        }
        switch event.type {
        case GatewayEvent.Kind.messageComplete:
            processMonitor.refresh()
        case GatewayEvent.Kind.toolComplete:
            let name = event.payload["name"]?.stringValue
            if name == "terminal" || name == "process_manage" { processMonitor.refresh() }
        default:
            break
        }
    }

    /// The chat is on screen and the app is in the foreground: the status
    /// poll may run.
    func setStatusActive(_ active: Bool) {
        processMonitor.setActive(active)
    }

    /// Stop one background process, then refresh. A process that is
    /// already gone is not an error.
    func stopProcess(_ process: BackgroundProcessEntry) async {
        guard let runtimeID else { return }
        do {
            _ = try await connection.killProcess(sessionID: runtimeID, processID: process.id)
        } catch {
            report(error)
        }
        processMonitor.refresh()
    }

    /// Take a prompt out of the queue. Its echo, when this device sent it,
    /// goes when the owner confirms (`message.complete` outcome cancelled).
    func removeQueued(_ row: QueuedPrompt) async {
        guard let runtimeID else { return }
        do {
            try await connection.cancelQueued(sessionID: runtimeID, admissionID: row.admissionID)
        } catch {
            report(error)
        }
    }

    /// Replace a queued prompt's text. Nil on success, else why it wasn't
    /// replaced (the turn already took it, say), so the editor keeps the text.
    func editQueued(_ row: QueuedPrompt, text: String) async -> String? {
        guard let runtimeID else { return "The session isn't open yet." }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "A queued prompt can't be empty." }
        let submissionID = UUID().uuidString.lowercased()
        if let echoID = store.echoID(forAdmission: row.admissionID) {
            store.bindEcho(echoID, submissionID: submissionID)
        }
        do {
            try await store.editQueuedEcho(admissionID: row.admissionID, text: trimmed) {
                let receipt = try await connection.replaceQueued(
                    sessionID: runtimeID, admissionID: row.admissionID, text: trimmed,
                    submissionID: submissionID)
                return receipt.admissionID
            }
            return nil
        } catch {
            return Self.describe(error)
        }
    }

    private func deliver(
        _ id: String, _ result: JSONValue, what: String, clear: () -> Void
    ) async -> PromptDeliveryOutcome {
        do {
            let status = try await connection.answerServerRequest(id: id, result: result)
            return settlePrompt(status, requestID: id, what: what, clear: clear)
        } catch {
            report(error)
            return .failed
        }
    }

    private func settlePrompt(
        _ status: PromptResponseStatus, requestID: String, what: String, clear: () -> Void
    ) -> PromptDeliveryOutcome {
        clear()
        announceSettled(requestID)
        switch status {
        case .accepted:
            return .delivered
        case .expired:
            store.appendNotice(
                "The request expired before your \(what) was delivered — the agent never received it.",
                level: .error)
            return .expired
        }
    }

    /// Delivered or expired, the request is over for every window (#112).
    private func announceSettled(_ requestID: String) {
        guard let runtimeID else { return }
        serverRequestSettled?(requestID, runtimeID)
    }

    private func report(_ error: Error) {
        errorMessage = Self.describe(error)
        if case HermesError.connectionClosed = error { errorEndsWithReconnect = true }
    }

    private static func describe(_ error: Error) -> String {
        (error as? HermesError)?.errorDescription ?? error.localizedDescription
    }
}

extension ApprovalRequest {
    /// The command to show, if any: a schedule card's is a synthetic string,
    /// and its description or jobs say what will happen. A file write's is a
    /// shortened copy of the diff on the card.
    var displayedCommand: String? {
        if fileDiff != nil { return nil }
        return switch kind {
        case .schedule, .scheduleEdit: nil
        // Its price and what it buys are the description.
        case .spend: description?.isEmpty == false ? nil : command
        case .command, .access, .network: command
        }
    }

    /// The card has more to read than a command: why Hermes asked, where it
    /// runs and what it can reach, whom it reaches, a file change, or a price.
    var needsRoom: Bool {
        kind == .spend || why != nil || fileDiff != nil || effect != nil || (boundary != nil && runsOn != "local")
    }

    /// The `include` an answer needs: the picked jobs, in card order, or nil
    /// for a card that lists none.
    func include(keeping selected: Set<Int>) -> [Int]? {
        jobs.isEmpty ? nil : jobs.map(\.index).filter(selected.contains)
    }

    /// Allowing nothing isn't an answer Hermes takes; Deny is.
    func canChoose(_ choice: String, keeping selected: Set<Int>) -> Bool {
        choice == "deny" || include(keeping: selected)?.isEmpty != true
    }
}

/// Button copy for approval choices, kind-aware: command cards keep title
/// case; the others use sentence case.
enum ApprovalChoiceCopy {
    static func accessLevel(readWrite: Bool) -> String {
        readWrite ? "Read & write" : "Read only"
    }

    static func label(for choice: String, kind: ApprovalKind) -> String {
        switch choice {
        case "once": return kind == .command ? "Allow Once" : "Allow"
        case "session": return kind == .command ? "Allow This Session" : "Allow for this chat"
        case "always":
            if kind == .schedule { return "Always allow new jobs" }
            return kind == .command ? "Always Allow" : "Always allow"
        case "deny": return "Deny"
        default: return choice.capitalized
        }
    }
}

/// Why a clip can't be played.
enum ClipPlaybackError: LocalizedError, Equatable {
    /// The row has neither a local copy nor a server path.
    case unavailable

    var errorDescription: String? {
        switch self {
        case .unavailable: "This clip isn't available on this device."
        }
    }
}

struct SessionToolUnavailable: LocalizedError, Equatable {
    var errorDescription: String? { "Not available on this server." }
}
