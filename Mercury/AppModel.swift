import ChatCore
import Foundation
import MercuryKit
import Network
import Observation
import SwiftUI

struct StoredSessionKey: Hashable {
    let profile: String?
    let storedID: String
}

extension SessionSummary {
    var storedKey: StoredSessionKey { StoredSessionKey(profile: profile, storedID: storedID) }

    func scoped(to fallback: String?) -> Self {
        var copy = self
        copy.profile = profile ?? fallback
        return copy
    }
}

/// Root app state: saved servers, the live connection, and the sidebar's
/// browse data (profiles, projects, recent sessions).
@MainActor
@Observable
final class AppModel {
    // MARK: Connection

    private(set) var connection: HermesConnection?
    /// Which canonical-only session tools this connection offers.
    let sessionTools = SessionToolSupport()
    private(set) var phase: HermesConnection.Phase = .stopped {
        didSet {
            if case .ready = phase {
                releaseReadyWaiters(true)
                onConnectionReady?()
                // Back on a live socket: a later drop is a real one.
                if holdsReconnectBanner { releaseReconnectBanner() }
            }
        }
    }
    /// Set by the Mac app: the connection came up, first time or after a drop.
    @ObservationIgnored var onConnectionReady: (() -> Void)?
    private(set) var serverStatus: ServerStatus?
    private(set) var endpoint: ServerEndpoint?
    var connectError: String?

    /// Contract-version drift notice (non-blocking, shown in settings/banner).
    private(set) var contractNotice: String?
    /// This connection's contract probe has returned: `contractNotice` is
    /// final (set or not) from here on. False while the probe is out, and
    /// after a probe that failed (the next connect re-probes).
    private(set) var contractChecked = false

    /// A keychain credential write failed (locked keychain, auth failure):
    /// the stale item persists and the next launch will present dead
    /// credentials. Non-blocking — the live connection is unaffected.
    private(set) var keychainNotice: String?

    private static let keychainWriteFailureNotice =
        "Couldn't save credentials to the Keychain — you may need to sign in again next launch."

    /// Whether the gateway speaks the `profiles.*` RPC family Bot Mode is
    /// built on. Nil until probed or if the probe failed on transport.
    private(set) var botModeSupported: Bool?

    var isConnected: Bool {
        switch phase {
        case .ready: return true
        // Stay on Browse through reconnects so the banner can offer a retry
        // when unreachable or explain why the gateway refused the connection.
        case .connecting, .disconnected, .unreachable, .refused:
            return connection != nil
        default: return false
        }
    }

    // MARK: Browse data

    private(set) var profiles: [ProfileInfo] = []
    private(set) var profilesLoading = false
    var selectedProfile: String? {
        didSet {
            if oldValue != selectedProfile { resetInbox() }
        }
    }

    /// The picker's label for `name` — its display name when the profile
    /// list has it.
    func profileDisplayName(_ name: String?) -> String? {
        guard let name else { return nil }
        return profiles.first { $0.name == name }?.displayName ?? name
    }

    private(set) var projectTree: ProjectTree?
    private(set) var recentSessions: [SessionSummary] = []
    private(set) var browseLoading = false
    var browseError: String?
    /// Bumped by every `refreshProjects` (and by disconnect): only the
    /// newest refresh may publish its tree/recents or end the spinner (#95).
    private var browseRequest = 0

    // MARK: Bot Mode roster

    /// Which list the sidebar shows. Bots is offered only while
    /// `botModeSupported == true`; Voice is always offered.
    enum SidebarTab: String { case sessions, bots, voice }
    var sidebarTab: SidebarTab = .sessions

    /// The tabs the sidebar's picker offers, in order.
    var availableSidebarTabs: [SidebarTab] {
        botModeSupported == true ? [.sessions, .bots, .voice] : [.sessions, .voice]
    }

    /// `sidebarTab`, or Sessions when that tab is not on offer (Bots after a
    /// disconnect or a server without Bot Mode).
    var resolvedSidebarTab: SidebarTab {
        availableSidebarTabs.contains(sidebarTab) ? sidebarTab : .sessions
    }

    private(set) var bots: [BotSummary] = []
    private(set) var botsLoading = false
    var botsError: String?
    /// Fetched avatar images by profile name. Session-lived: cleared on
    /// disconnect, refetched on demand.
    private(set) var botAvatars: [String: Data] = [:]
    private var botAvatarFetchesInFlight: Set<String> = []
    /// Roster refreshes are throttled: `profiles.list` with sessions walks
    /// every profile's state.db, so sessions.changed bursts (one per turn
    /// end) must not stack listing calls.
    private var lastBotsRefresh: Date?
    private let botsRefreshThrottle: TimeInterval = 5
    /// Roster reads run one at a time on this task; a refresh asked for
    /// while one is in flight sets `botsRefreshPending` and the task runs
    /// exactly one more read instead of the request being dropped (#106).
    private var botsRefreshTask: Task<Void, Never>?
    private var botsRefreshPending = false
    @ObservationIgnored var onBotRefreshQueuedForTesting: (() -> Void)?
    /// At most one trailing read for events that landed inside the throttle
    /// window, so the last one isn't simply lost (#106).
    private var botsTrailingRefresh: Task<Void, Never>?
    /// Bumped on every `cron.changed` gateway event — routine views observe
    /// it and refetch (the event carries no payload).
    private(set) var cronEpoch = 0

    /// The active profile's Inbox of scheduled-job results. nil = unavailable
    /// (legacy socket / not loaded yet), which hides the sidebar row.
    private(set) var inbox: InboxPage?
    /// Captured by rows and requests. Session IDs can repeat across profiles.
    private(set) var inboxGeneration = 0
    var inboxAvailable: Bool { inbox != nil }
    private struct InboxWrite {
        let unread: Bool
        let result: Task<Bool, Never>
    }
    private var inboxWrites: [String: InboxWrite] = [:]
    private var inboxReadSequence = 0
    private var settledDuringRefresh: [String: Bool] = [:]
    private var inboxTrailingRefresh: Task<Void, Never>?
    private var inboxPollTask: Task<Void, Never>?

    /// Set by the first `autoConnectOnLaunch`.
    private var didAutoConnect = false

    /// False until launch has finished connecting (`autoConnectOnLaunch` returned, or
    /// any `connect(endpoint:credentials:)` began): a push tap before then is only
    /// stored, so launch's own connect can't cancel the tap's server switch.
    private var launchSettled = false

    // MARK: Navigation

    /// A bot roster row's click target: the profile plus its server-resolved
    /// canonical Bot Chat (nil stored id = no canonical chat yet — create it).
    struct BotChatTarget: Hashable {
        var profile: String
        var displayTitle: String
        /// The canonical chat's live tip (`resolved_id`), resolved by the
        /// server at listing time.
        var storedID: String?
        /// A bot created moments ago: its Bot Chat opens with the
        /// self-introduction kickoff (`BotCreation.kickoff`).
        var kickoff = false
    }

    /// Sidebar selection → detail. `newSession` opens the new-session flow.
    /// Each request carries its own `request` ID (#97): the route stays
    /// `.newSession` after the view creates the session, so without it a
    /// second New Session for the same cwd would be an equal route — same
    /// view `.id`, same `.task(id:)` — and nothing would open.
    enum Route: Hashable {
        case session(SessionSummary)
        case newSession(cwd: String?, request: UUID)
        case botChat(BotChatTarget)
        /// The app's voice conversation (Voice tab).
        case voice
    }

    /// Every live window's navigation (#112). The route is per window — each
    /// scene owns its `WindowNavigation` — but a few app-wide operations
    /// must reach all of them: a disconnect empties every detail pane, and a
    /// deleted session closes wherever it is shown. Weak: a closed window's
    /// navigation dies with its scene and simply drops out.
    private var windows: [WeakWindowNavigation] = []

    private struct WeakWindowNavigation {
        weak var navigation: WindowNavigation?
    }

    /// Enroll a window's navigation in the app-wide operations above.
    /// Idempotent — the scene root calls it on every appearance.
    func register(_ navigation: WindowNavigation) {
        windows.removeAll { $0.navigation == nil }
        guard !windows.contains(where: { $0.navigation === navigation }) else { return }
        windows.append(WeakWindowNavigation(navigation: navigation))
    }

    var liveWindows: [WindowNavigation] {
        windows.compactMap(\.navigation)
    }

    /// `saveBotProfile`'s outcome. `.failed` keeps the caller's draft (no
    /// reload) — the Advanced screen resends every changed section on retry.
    enum BotProfileSaveResult: Equatable {
        case saved
        case needsModelConfirmation(String)
        case failed(String)
    }

    /// `loadBotProfile`'s failure: a user-facing message, already resolved
    /// from the gateway's `HermesError` (or a transport failure).
    struct BotEditorError: Error, Equatable {
        let message: String
    }

    /// Every chat on screen, in any window, in open order; each receives the
    /// event stream (#112). One slot used to hold "the" chat: a second
    /// window's open silently took the first window's events, and closing
    /// either cleared the slot for both.
    private(set) var openChats: [ChatController] = []
    /// Closed chats still sending. Each holds its session until it's done.
    private var leavingChats: [ChatController] = []
    /// What closed chats failed to send, until their session is opened again.
    private var unsentWork: [ChatController.UnsentWork] = []
    /// Drafts left in closed chats, oldest first, until their session is
    /// opened again. Those saved before the app quit load with the connection.
    private var drafts: [ChatController.Draft] = []
    /// Deleted on this connection: a chat still closing keeps nothing for them.
    private var deletedSessions: [ChatController.UnsentKey] = []

    /// The Voice tab's conversation (spec §1): at most one, app-wide. Every
    /// window binds to it; navigating away doesn't end it.
    private(set) var voiceConversation: VoiceConversationHost? {
        didSet {
            let active = voiceConversation != nil
            if active != (oldValue != nil) { onVoiceActiveChanged?(active) }
        }
    }
    /// Set by the app: a voice conversation started (true) or ended (false).
    /// Arms the macOS mute hotkey.
    @ObservationIgnored var onVoiceActiveChanged: ((Bool) -> Void)?
    /// Bumped by every start, end and disconnect, so a begin still inside
    /// its session open can tell it was superseded (Voice's R25 guard).
    private var voiceGeneration = 0
    /// The latest outgoing voice teardown, kept so tests can join it.
    private(set) var pendingVoiceTeardown: Task<Void, Never>?
    /// The latest `openVoice` launch, kept so it can be joined (by tests,
    /// and by `disconnect`'s teardown chain).
    private(set) var voiceLaunch: Task<Void, Never>?
    /// Builds each voice conversation's controller; a test seam.
    var makeVoiceController: (HermesConnection, String?) -> ConversationController = {
        ConversationController(connection: $0, profile: $1)
    }

    /// Create (and register) the controller for a route. The view owns the
    /// begin() call; registration here is what routes gateway events.
    /// nil when the connection is already gone — the caller is a `.task`
    /// body, which runs on a later MainActor hop (even when already
    /// cancelled), so a disconnect can land first (#48).
    func openChat(profile: String?) -> ChatController? {
        guard let connection else { return nil }
        let owner = profile ?? selectedProfile
        let controller = ChatController(connection: connection, profile: owner)
        // The backend hands a second resume of a live stored session the
        // SAME runtime, and `session.close` kills it with no viewer check —
        // so a chat may only close what no other open chat holds (#112).
        controller.isHeldElsewhere = { [weak self, weak controller] claims in
            guard let self else { return false }
            // The voice conversation counts too: a session may be open as a
            // voice conversation and a text chat at once (spec §2).
            if let voice = self.voiceConversation?.controller,
                !voice.sessionClaims.isDisjoint(with: claims)
            {
                return true
            }
            return (self.openChats + self.leavingChats).contains {
                $0 !== controller && !$0.sessionClaims.isDisjoint(with: claims)
            }
        }
        controller.claimDraft = { [weak self] chat in self?.takeDraft(chat.unsentKey) }
        controller.claimUnsent = { [weak self] chat in
            self?.takeUnsent(chat.unsentKey) ?? []
        }
        // One socket carries each server request once, and answering it
        // emits nothing: tell the other chats on that runtime it's settled.
        controller.serverRequestSettled = { [weak self, weak controller] requestID, runtimeID in
            guard let self else { return }
            for chat in self.openChats where chat !== controller && chat.runtimeID == runtimeID {
                chat.withdrawSettledRequest(requestID)
            }
            if let voice = self.voiceConversation?.controller, voice.runtimeID == runtimeID {
                voice.withdrawSettledRequest(requestID)
            }
        }
        controller.onSessionActivity = { [weak self] storedID, profile in
            self?.claimPushSession(storedID: storedID, profile: profile)
        }
        controller.sessionTools = sessionTools
        controller.forkPointLookup = { [weak self] storedID in self?.forkPoint(for: storedID, profile: owner) }
        openChats.append(controller)
        return controller
    }

    /// A chat on this device created `storedID` or sent a message in it: claim the session so
    /// its notifications come here. A chat without a profile is on the server's default one,
    /// which pairings record by name.
    private func claimPushSession(storedID: String, profile: String?) {
        guard let connection, let name = profile ?? profiles.first(where: \.isDefault)?.name else { return }
        let server = connection.rest
        Task { await push.claim(server: server, profile: name, sessionID: storedID) }
    }

    /// Unregister one chat — never another window's (#112). Its runtime is
    /// closed only if no chat still open holds or is opening the same
    /// session; that check runs inside `teardown`, on a later hop, so a
    /// successor whose `.task` registered in between counts too.
    @discardableResult
    func closeChat(_ controller: ChatController) -> Task<Void, Never>? {
        guard let index = openChats.firstIndex(where: { $0 === controller }) else { return nil }
        openChats.remove(at: index)
        controller.invalidate()
        let draft = controller.draft
        if let draft, !deletedSessions.contains(where: { matches(draft.key, $0) }) {
            drafts.append(draft)
        }
        leavingChats.append(controller)
        let connection = connection
        return Task {
            await controller.submissionsSettled()
            // No suspension from here to teardown's own check, so of two
            // chats leaving one session the last always closes it.
            leavingChats.removeAll { $0 === controller }
            // Whether a new chat's first message went out decides which chat
            // takes the draft.
            if let index = drafts.firstIndex(where: { $0.id == draft?.id }) {
                drafts[index].key = controller.unsentKey
            }
            if let connection, connection === self.connection, let unsent = controller.unsentWork() {
                keepUnsent(unsent)
            }
            await controller.teardown()
            await refreshProjects()
        }
    }

    /// Hand it to a chat already open on the session, else hold it.
    private func keepUnsent(_ unsent: ChatController.UnsentWork) {
        guard !deletedSessions.contains(where: { matches(unsent.key, $0) }) else { return }
        // One chat only: a retry in each of two windows would send it twice.
        // A new chat already open isn't the one it was written in.
        if let chat = openChats.first(where: {
            var key = $0.unsentKey
            key.newChat = nil
            return $0.canRestoreUnsent && matches(unsent.key, key)
        }) {
            chat.restore(unsent)
        } else {
            unsentWork.append(unsent)
        }
    }

    @discardableResult
    private func takeUnsent(_ key: ChatController.UnsentKey) -> [ChatController.UnsentWork] {
        let taken = unsentWork.filter { matches($0.key, key) }
        unsentWork.removeAll { matches($0.key, key) }
        return taken
    }

    /// The latest one: two windows can each leave a draft in one session, and
    /// the other then waits for the next time it's opened.
    private func takeDraft(_ key: ChatController.UnsentKey) -> ChatController.Draft? {
        drafts.removeAll(where: \.isEmpty)
        return drafts.lastIndex { matches($0.key, key) }.map { drafts.remove(at: $0) }
    }

    /// Stored ids aren't unique across profiles: an imported profile keeps
    /// its source's.
    private func matches(_ kept: ChatController.UnsentKey, _ key: ChatController.UnsentKey) -> Bool {
        func named(_ profile: String?) -> String {
            profile ?? profiles.first(where: \.isDefault)?.name ?? "default"
        }
        return named(kept.profile) == named(key.profile) && kept.matches(key)
    }

    // MARK: Saved drafts

    private let draftStore: DraftStore?
    /// The server whose saved drafts `drafts` started from. Nil until they've
    /// loaded, so nothing saves over them before.
    @ObservationIgnored private var draftServer: String?
    /// The last save failed, so a draft may exist only here.
    private var draftSaveFailed = false
    /// How long a draft's changes gather before they're saved.
    @ObservationIgnored var draftSaveDelay: Duration = .milliseconds(500)

    /// False when a newer connect or a disconnect took over meanwhile.
    private func loadDrafts(for endpoint: ServerEndpoint, generation: Int) async -> Bool {
        guard let draftStore else { return true }
        let saved = await draftStore.load(server: endpoint.key)
        guard generation == connectGeneration else { return false }
        drafts = saved.map {
            let attachments = ComposerAttachments()
            attachments.items = $0.files
            return ChatController.Draft(
                id: $0.record.id, key: $0.record.key, text: $0.record.text,
                attachments: attachments, replyTo: $0.record.reply?.target)
        }
        draftServer = endpoint.key
        watchDrafts()
        return true
    }

    /// Every draft, in closed and open chats. A file still being prepared is
    /// saved once it's ready.
    private var draftsToSave: [(record: DraftStore.Record, attachments: [PendingAttachment])] {
        (drafts + openChats.compactMap(\.draft)).enumerated().compactMap { order, draft in
            let items = draft.attachments.items
            guard !items.isEmpty || !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                !deletedSessions.contains(where: { matches(draft.key, $0) })
            else { return nil }
            let chat = (openChats + leavingChats).first { $0.draftID == draft.id }
            return (
                DraftStore.Record(
                    id: draft.id, order: order, key: chat?.unsentKeyIfStopped ?? draft.key, text: draft.text,
                    reply: draft.replyTo.map(DraftStore.Record.Reply.init),
                    files: items.map { .init(id: $0.id, filename: $0.filename, kind: $0.kind) }),
                items
            )
        }
    }

    /// Save after the next change to any draft, and keep watching.
    private func watchDrafts() {
        let generation = connectGeneration
        withObservationTracking {
            _ = draftsToSave
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let delay = self?.draftSaveDelay else { return }
                try? await Task.sleep(for: delay)
                guard let self, generation == self.connectGeneration else { return }
                self.saveDrafts()
                self.watchDrafts()
            }
        }
    }

    func saveDrafts() {
        guard let draftStore, let draftServer else { return }
        let placed = placedShares
        draftStore.save(draftsToSave, server: draftServer) { [shareInbox] onDisk in
            // The inbox has the only other copy of what these drafts got.
            for (share, draft) in placed where onDisk.contains(draft) { shareInbox?.remove(share) }
        } completion: { [weak self] saved in
            guard let self, self.draftServer == draftServer else { return }
            if self.draftSaveFailed == saved { self.draftSaveFailed = !saved }
        }
    }

    /// The app is leaving the screen and may not come back.
    func appLeavingForeground() {
        saveDrafts()
        agentActivities.appLeavingForeground()
    }

    /// The app is quitting: returns once the drafts are on disk.
    func appWillTerminate() {
        saveDrafts()
        draftStore?.waitUntilSaved()
    }

    /// Whether disconnecting would lose a draft, or a file still on its way
    /// into one.
    private func wouldLose(_ draft: ChatController.Draft) -> Bool {
        !draft.isEmpty && (draftStore == nil || draftSaveFailed || draft.attachments.isBusyPreparing)
    }

    // MARK: Shared from other apps (AppModel+Share)

    @ObservationIgnored let shareInbox: ShareInbox?
    /// App Lock; nil never locks. Set once, at launch (`Mercury/Lock`).
    @ObservationIgnored var appLock: AppLock?
    /// Their files are being prepared for a composer.
    @ObservationIgnored var arrivingShares: Set<UUID> = []
    /// Put in a composer on this connection, with the draft that has it.
    @ObservationIgnored var placedShares: [UUID: UUID] = [:]
    /// Goes up when another app shares something while this one runs.
    var shareArrivals = 0
    /// "Not Now", until the app is next opened.
    @ObservationIgnored var sharesDeferred = false

    // MARK: Voice conversation (spec §1)

    /// Start (or show) the app's voice conversation. A conversation already
    /// running for `target` is kept; one for another target is ended first.
    /// Ownership changes hands before the first await — the outgoing
    /// controller is superseded synchronously, so a `begin()` still inside
    /// its session open bails instead of arming the mic — and a begin that
    /// finishes after the generation moved on tears itself down (Voice's
    /// `launchConversation`, R25).
    func startVoice(_ target: VoiceConversationHost.Target) async {
        if let current = voiceConversation, current.shows(target) { return }
        guard let connection else { return }
        endVoice(refresh: false, keepingVoiceRoutes: true)
        let generation = voiceGeneration
        let profile = target.profile ?? selectedProfile
        let controller = makeVoiceController(connection, profile)
        wireVoiceCoordination(controller)
        let host = VoiceConversationHost(target: target, controller: controller, profile: profile)
        voiceConversation = host
        await VoiceMessageRecorder.Turn.shared.end()
        guard generation == voiceGeneration, voiceConversation === host else {
            await controller.teardown()
            return
        }
        voiceCallCenter.startCall(displayName: host.callDisplayName)
        voiceLiveActivity.conversationStarted { [weak host] in host?.activityContent }
        voicePromptNotifier.requestAuthorizationIfNeeded()
        let calls = voiceCallCenter
        controller.audioReady = { [weak controller] in
            switch await calls.waitForAudio() {
            case .timedOut, .failed: controller?.noteCallUnavailable()
            case .activated, .unavailable: break
            }
        }
        await controller.begin(mode: target.mode)
        guard generation == voiceGeneration, voiceConversation === host else {
            // Superseded or ended while the session was opening: whoever took
            // over already released this controller; release it here rather
            // than leave its engine and backend session running. Idempotent.
            await controller.teardown()
            return
        }
    }

    /// Open the voice conversation for `target` in `navigation`'s window. The
    /// route moves first so the screen shows the starting state.
    func openVoice(_ target: VoiceConversationHost.Target, in navigation: WindowNavigation) {
        guard isConnected else { return }
        navigation.route = .voice
        // Not chained behind the previous launch: a newer one supersedes it
        // (startVoice's generation guard), and a wedged open must not hold
        // the next.
        voiceLaunch = Task { await startVoice(target) }
    }

    /// Open the voice conversation from outside any window (Shortcuts,
    /// Siri): the first window shows it; with none open it starts anyway and
    /// the in-conversation bar shows it once a window opens.
    func openVoiceFromSystem(_ target: VoiceConversationHost.Target) {
        guard isConnected else { return }
        liveWindows.first?.route = .voice
        voiceLaunch = Task { await startVoice(target) }
    }

    // MARK: Waiting for the connection (voice intents)

    /// How long a voice intent waits for launch's auto-connect. Settable for tests.
    @ObservationIgnored var voiceIntentConnectTimeout: Duration = .seconds(15)
    @ObservationIgnored private var readyWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    /// True once the connection is ready, false after `timeout`: a Shortcut
    /// can launch the app before auto-connect has finished.
    func waitForConnection(timeout: Duration) async -> Bool {
        if case .ready = phase, connection != nil { return true }
        let id = UUID()
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            self?.readyWaiters.removeValue(forKey: id)?.resume(returning: false)
        }
        defer { timer.cancel() }
        // The timer runs on the main actor too, so it can't fire before the
        // continuation below is stored.
        return await withCheckedContinuation { readyWaiters[id] = $0 }
    }

    private func releaseReadyWaiters(_ value: Bool) {
        let waiters = readyWaiters
        readyWaiters = [:]
        for waiter in waiters.values { waiter.resume(returning: value) }
    }

    /// End the voice conversation (End button, stop word, setup error's
    /// Back) and refresh the sidebar's recents.
    /// Windows showing the conversation fall back to the empty detail; a
    /// switch between targets (`startVoice`) keeps them on `.voice`.
    func endVoice() {
        endVoice(refresh: true, keepingVoiceRoutes: false)
    }

    /// The outgoing teardown runs in its own task: it ends with a
    /// `session.close` RPC, and a wedged gateway must not hold the caller.
    /// Every end path clears `.voice` routes (a window left on the route would
    /// show "No voice conversation"); only `startVoice`'s target switch keeps
    /// them, since the next conversation fills the same screen.
    private func endVoice(refresh: Bool, keepingVoiceRoutes: Bool = false) {
        if !keepingVoiceRoutes {
            for window in liveWindows where window.route == .voice { window.route = nil }
        }
        guard let outgoing = releaseVoice() else { return }
        // Joining this task joins every earlier teardown too, so a
        // disconnect chained after it stops the socket after all of them.
        let prior = pendingVoiceTeardown
        pendingVoiceTeardown = Task {
            await outgoing.teardown()
            await prior?.value
            if refresh { await refreshProjects() }
        }
    }

    /// Unpublish and supersede the voice controller synchronously, bumping
    /// the generation; the caller tears it down.
    private func releaseVoice() -> ConversationController? {
        voiceGeneration += 1
        guard let host = voiceConversation else { return nil }
        voiceConversation = nil
        voiceCallCenter.endCall()
        voiceLiveActivity.conversationEnded()
        voicePromptNotifier.conversationEnded()
        let (audio, released) = AsyncStream<Void>.makeStream()
        host.controller.onAudioReleased = { released.finish() }
        let prior = VoiceMessageRecorder.Turn.shared.release
        VoiceMessageRecorder.Turn.shared.release = Task { [voiceCallCenter] in
            await prior?.value
            for await _ in audio {}
            await voiceCallCenter.audioReleased()
        }
        host.controller.supersede()
        return host.controller
    }

    /// Join Chat's multi-chat coordination (#112). Weak captures only: the
    /// controller is owned through `voiceConversation`.
    private func wireVoiceCoordination(_ controller: ConversationController) {
        controller.isHeldElsewhere = { [weak self, weak controller] claims in
            guard let self else { return false }
            // A successor conversation counts too: switching between two
            // targets on one stored session (a different title, say) hands
            // the successor the same runtime this one would close.
            if let current = self.voiceConversation?.controller, current !== controller,
                !current.sessionClaims.isDisjoint(with: claims)
            {
                return true
            }
            return (self.openChats + self.leavingChats).contains { !$0.sessionClaims.isDisjoint(with: claims) }
        }
        controller.serverRequestSettled = { [weak self] requestID, runtimeID in
            guard let self else { return }
            for chat in self.openChats where chat.runtimeID == runtimeID {
                chat.withdrawSettledRequest(requestID)
            }
        }
        controller.onStopWord = { [weak self, weak controller] in
            guard let self, let controller,
                self.voiceConversation?.controller === controller
            else { return }
            self.endVoice()
        }
        controller.onMuteChanged = { [weak self, weak controller] muted in
            guard let self, let controller, self.voiceConversation?.controller === controller
            else { return }
            self.voiceCallCenter.syncMute(muted)
        }
        controller.onSessionActivity = { [weak self] storedID, profile in
            self?.claimPushSession(storedID: storedID, profile: profile)
        }
        controller.onFrontPromptChanged = { [weak self, weak controller] prompt in
            guard let self, let controller, let host = self.voiceConversation,
                host.controller === controller
            else { return }
            self.voicePromptNotifier.promptChanged(
                prompt, title: host.displayTitle, storedSessionID: controller.storedSessionID)
        }
        controller.onSetupError = { [weak self, weak controller] _ in
            guard let self, let controller, self.voiceConversation?.controller === controller
            else { return }
            self.voiceCallCenter.reportFailed()
        }
    }

    /// Lock-screen notifications for the voice conversation's prompts. Settable for tests.
    @ObservationIgnored
    lazy var voicePromptNotifier = VoicePromptNotifier(
        center: AppModel.makeVoiceNotificationCenter(),
        // Behind the lock the prompt's sheet isn't on screen.
        isAppActive: { [weak self] in AppModel.applicationIsActive && self?.isLocked != true })

    private static func makeVoiceNotificationCenter() -> (any VoiceNotificationCenter)? {
        #if os(iOS) || os(visionOS)
            SystemVoiceNotificationCenter()
        #else
            nil
        #endif
    }

    static var applicationIsActive: Bool {
        #if os(iOS) || os(visionOS)
            UIApplication.shared.applicationState == .active
        #else
            true
        #endif
    }

    /// The voice conversation's system call (sub-project 3). Settable for tests.
    @ObservationIgnored
    var voiceCallCenter = VoiceCallCenter(system: VoiceCallCenter.makeSystem()) {
        didSet { voiceCallCenter.delegate = self }
    }

    /// The voice conversation's Live Activity (sub-project 4). Settable for tests.
    @ObservationIgnored
    var voiceLiveActivity = VoiceLiveActivityCoordinator(
        system: VoiceLiveActivityCoordinator.makeSystem())

    /// Running turns as Live Activities (AppModel+AgentActivity). Settable for tests.
    @ObservationIgnored var agentActivities: AgentLiveActivityCoordinator {
        didSet { followAgentActivities() }
    }

    private let tokenStore: KeychainTokenStore
    /// Mercury Push: pairing, per-server choices, and tap resolution.
    let push: PushCoordinator
    private let defaults: UserDefaults
    // Tests retain these handles across a switch to await the superseded work.
    @ObservationIgnored private(set) var updatePump: Task<Void, Never>?
    @ObservationIgnored private(set) var profileLoad: Task<Void, Never>?

    /// The Keychain service Mercury Chat's saved credentials live under.
    /// Keep this exact string: it predates the app's rename, and a new
    /// value would strand every existing sign-in.
    static let keychainService = "com.mercury.tokens"

    /// Tests inject an isolated keychain service so fixtures never touch
    /// the real `com.mercury.tokens` items, and an isolated push coordinator.
    /// Without a `draftStore`, drafts last until the disconnect.
    init(
        tokenStore: KeychainTokenStore = KeychainTokenStore(service: AppModel.keychainService),
        push: PushCoordinator? = nil,
        defaults: UserDefaults = .standard,
        draftStore: DraftStore? = nil,
        shareInbox: ShareInbox? = nil
    ) {
        self.tokenStore = tokenStore
        self.draftStore = draftStore
        self.shareInbox = shareInbox
        shareInbox?.removeAbandoned()
        self.defaults = defaults
        self.savedServers = (try? JSONDecoder().decode(
            [SavedServer].self, from: defaults.data(forKey: "savedServers") ?? Data())) ?? []
        self.push = push ?? PushCoordinator.live(system: PushSystemFactory.make())
        agentActivities = AgentLiveActivityCoordinator(
            system: AgentLiveActivityCoordinator.makeSystem(), defaults: defaults)
        self.push.onReregistered = { [weak self] in
            Task { await self?.syncPush() }
        }
        voiceCallCenter.delegate = self
        followAgentActivities()
    }

    /// Monotonic guard for the connect flow: `connect()` suspends across the
    /// status/validation probes and the WS dial, so an overlapping connect
    /// (second saved-server tap) or a disconnect can land mid-flight. Only
    /// the newest generation may publish state.
    private var connectGeneration = 0

    // MARK: Saved servers

    struct SavedServer: Codable, Identifiable, Equatable {
        var urlString: String
        /// The user's own name for it; nil shows its address.
        var name: String?
        var id: String { urlString }
    }

    private(set) var savedServers: [SavedServer]

    private func persistServers() {
        if let data = try? JSONEncoder().encode(savedServers) {
            defaults.set(data, forKey: "savedServers")
        }
    }

    /// What the app calls a server: the user's name for it, else its address.
    /// Prompts about signing in or an unencrypted connection show the address.
    func serverName(_ endpoint: ServerEndpoint) -> String {
        savedServer(endpoint.key)?.name ?? endpoint.displayName
    }

    /// An empty name goes back to the address.
    func renameServer(serverKey: String, to name: String) {
        guard let server = savedServer(serverKey),
            let index = savedServers.firstIndex(of: server)
        else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        savedServers[index].name = trimmed.isEmpty ? nil : trimmed
        persistServers()
    }

    func savedCredentials(for endpoint: ServerEndpoint) -> ServerCredentials? {
        tokenStore.credentials(for: endpoint)
    }

    func forgetServer(_ server: SavedServer) {
        savedServers.removeAll { $0.urlString == server.urlString }
        persistServers()
        if let parsed = try? ServerEndpoint.parse(server.urlString) {
            let credentials = savedCredentials(for: parsed.endpoint)
            let mayContact = mayContact(parsed.endpoint)
            // A sign-in still in use may renew its tokens after this.
            signInSaves.removeValue(forKey: parsed.endpoint.key)?.forEach { $0.stop() }
            // Best effort, as before: a failed delete must not block
            // forgetting the server.
            try? tokenStore.deleteToken(for: parsed.endpoint)
            insecureAllowedServers.removeAll { $0 == parsed.endpoint.key }
            lentAuthenticators[parsed.endpoint.key] = nil
            if endpoint?.key == parsed.endpoint.key { disconnect() }
            agentActivities.left(server: parsed.endpoint.key)
            // After disconnect, which saves the open drafts.
            draftStore?.removeAll(server: parsed.endpoint.key)
            // End the sign-in on the server too, so its tokens stop working.
            // Best effort: an unreachable server is still forgotten here.
            if mayContact, case .password(let session)? = credentials {
                Task { try? await HermesAuthenticator.logOut(endpoint: parsed.endpoint, session: session) }
            }
        }
    }

    // MARK: Connect flow

    // MARK: Insecure-transport gate

    /// Set when a connect attempt targeted plaintext HTTP on a non-loopback
    /// host: everything (passwords, tokens, prompts, sudo secrets) would
    /// cross the network unencrypted. The connect screen shows a strong
    /// warning with an explicit "connect anyway" override.
    struct PendingInsecureConnect: Equatable {
        var endpoint: ServerEndpoint
        var credentials: ServerCredentials?
    }
    private(set) var pendingInsecureConnect: PendingInsecureConnect?

    /// Endpoint keys the user has explicitly opted into plaintext HTTP for.
    private var insecureAllowedServers: [String] {
        get { defaults.stringArray(forKey: "insecureAllowedServers") ?? [] }
        set { defaults.set(newValue, forKey: "insecureAllowedServers") }
    }

    /// User accepted the plaintext-HTTP warning: remember the opt-in for
    /// this endpoint (so auto-connect keeps working) and retry the connect.
    func connectInsecureAnyway() async {
        guard let pending = pendingInsecureConnect else { return }
        pendingInsecureConnect = nil
        if !insecureAllowedServers.contains(pending.endpoint.key) {
            insecureAllowedServers.append(pending.endpoint.key)
        }
        await connect(endpoint: pending.endpoint, credentials: pending.credentials)
    }

    func dismissInsecureConnect() {
        pendingInsecureConnect = nil
    }

    /// Set when a gated server advertises a username/password provider and
    /// the user must sign in before the gateway can open.
    struct PendingPasswordLogin: Equatable {
        var endpoint: ServerEndpoint
        var providerName: String
        var providerDisplayName: String
        var prefillUsername: String = ""
    }
    private(set) var pendingPasswordLogin: PendingPasswordLogin?

    func autoConnectOnLaunch() async {
        await autoConnectOnLaunch(lastServer: defaults.string(forKey: "lastServer"))
    }

    func autoConnectOnLaunch(lastServer: String?) async {
        // Once per launch, not per window (#112): every new window's root
        // runs this `.task`, and a second run would re-dial the last server
        // after a deliberate disconnect — or, mid-connect (connection still
        // nil), restart the first window's connect from scratch.
        guard !didAutoConnect else { return }
        didAutoConnect = true
        // No voice conversation survives a relaunch: an earlier process's
        // prompt notifications are stale (spec §2).
        voicePromptNotifier.appLaunched()
        voiceLiveActivity.appLaunched()
        agentActivities.appLaunched(server: lastServer.flatMap { try? ServerEndpoint.parse($0).endpoint.key })
        if connection == nil,
            let last = lastServer,
            let parsed = try? ServerEndpoint.parse(last),
            let credentials = tokenStore.credentials(for: parsed.endpoint)
        {
            await connect(endpoint: parsed.endpoint, credentials: credentials)
        }
        await settleLaunch()
    }

    /// Parse input (URL, host:port, or dashboard URL with `?token=`),
    /// validate, and open the gateway.
    func connect(input: String, token explicitToken: String?) async {
        connectError = nil
        pendingInsecureConnect = nil
        do {
            let parsed = try ServerEndpoint.parse(input)
            let token = explicitToken?.isEmpty == false ? explicitToken : parsed.embeddedToken
            await connect(
                endpoint: parsed.endpoint,
                credentials: token.map { .sessionToken($0) })
        } catch {
            connectError = error.localizedDescription
        }
    }

    /// A connect the user (or launch) asked for. Once launch has settled, it
    /// supersedes any push tap still waiting to open — that tap's server switch
    /// failed or was abandoned, and must not fire on this unrelated connection.
    func connect(endpoint: ServerEndpoint, credentials: ServerCredentials?) async {
        if launchSettled { pendingPushRoute = nil }
        launchSettled = true
        await openConnection(endpoint: endpoint, credentials: credentials)
    }

    /// `saved`: the credentials are the ones just read from the Keychain.
    private func openConnection(
        endpoint: ServerEndpoint, credentials: ServerCredentials?, saved: Bool = false
    ) async {
        // The connect screen can show while an expired sign-in's recording is
        // still on its way into its draft.
        if VoiceMessageRecorder.Turn.shared.isTaken {
            connectGeneration += 1  // the latest connect wins
            let generation = connectGeneration
            await VoiceMessageRecorder.Turn.shared.end()
            guard generation == connectGeneration else { return }
        }
        disconnect()
        let generation = connectGeneration
        connectError = nil
        // A sign-in form belongs to the server that presented it; a connect
        // to any server replaces it (#108). Not in disconnect(): auth expiry
        // presents sign-in first and disconnects after.
        pendingPasswordLogin = nil
        pendingOAuthLogin = nil
        pendingInsecureConnect = nil

        if endpoint.isPlaintextNonLoopback,
            !insecureAllowedServers.contains(endpoint.key)
        {
            pendingInsecureConnect = PendingInsecureConnect(
                endpoint: endpoint, credentials: credentials)
            return
        }
        self.endpoint = endpoint

        // One authenticator shared by the probe and the connection, so a
        // token refresh done during validation carries into the gateway.
        // Rotations land back in the keychain.
        let authenticator: HermesAuthenticator
        // Two of them could each spend the one refresh token. A saved sign-in
        // that differs has just been renewed by the one in use.
        if let lent = lentAuthenticators[endpoint.key]?.authenticator {
            let isSame = await lent.credentials == credentials
            guard generation == connectGeneration else { return }
            authenticator =
                saved || isSame ? lent : makeAuthenticator(endpoint: endpoint, credentials: credentials)
        } else {
            authenticator = makeAuthenticator(endpoint: endpoint, credentials: credentials)
        }
        guard generation == connectGeneration else { return }
        connecting = (endpoint.key, authenticator)
        defer { if connecting?.authenticator === authenticator { connecting = nil } }
        let probe = HermesRESTClient(endpoint: endpoint, authenticator: authenticator)
        do {
            let status = try await probe.status()
            guard generation == connectGeneration else { return }
            serverStatus = status

            var isPasswordMode = false
            if case .password = credentials { isPasswordMode = true }
            if status.authRequired, !isPasswordMode {
                // Gated bind — a loopback session token can't authenticate.
                await presentGatedLogin(endpoint: endpoint, generation: generation)
                return
            }
            try await probe.validateToken()
            guard generation == connectGeneration else { return }
        } catch HermesError.sessionExpired {
            guard generation == connectGeneration else { return }
            await presentGatedLogin(
                endpoint: endpoint,
                note: HermesError.sessionExpired.errorDescription,
                generation: generation)
            return
        } catch let error as HermesError {
            guard generation == connectGeneration else { return }
            connectError = error.errorDescription
            return
        } catch {
            guard generation == connectGeneration else { return }
            connectError = "Could not reach \(serverName(endpoint)): \(error.localizedDescription)"
            return
        }

        guard await loadDrafts(for: endpoint, generation: generation) else { return }

        // The authed HTTP probe passed, but don't persist yet: a server can
        // pass REST and still refuse the socket (Host/Origin guards, ticket
        // rules) — the documented false-positive trap. Dial first; the
        // connection is saved when the gateway reaches ready.
        // Contract ≥ 7: advertise server requests on every socket and answer
        // approval, clarify, sudo and secret. Requests Chat can't answer
        // (vault.*, terminal.read, tour, …) stay open for another client.
        // A v0.23 gateway listener (the Webapp) only speaks the session
        // authority's canonical wire; MercuryKit switches to it per socket
        // when `gateway.ready` says `session_authority: true`.
        let connection = HermesConnection(
            endpoint: endpoint, authenticator: authenticator, serverRequestPolicy: .chat,
            adoptsSessionAuthority: true,
            clientIdentity: Self.clientIdentity)
        self.connection = connection
        startUpdatePump(connection, credentialsToSave: credentials)
        startPathMonitor()
        await connection.start()
    }

    private func makeAuthenticator(
        endpoint: ServerEndpoint, credentials: ServerCredentials?
    ) -> HermesAuthenticator {
        let store = tokenStore
        let saves = SignInSaves()
        let authenticator = HermesAuthenticator(endpoint: endpoint, credentials: credentials) { [weak self] rotated in
            do {
                try saves.run { try store.setCredentials(rotated, for: endpoint) }
            } catch {
                Task { @MainActor [weak self] in
                    self?.keychainNotice = Self.keychainWriteFailureNotice
                }
            }
        }
        saves.authenticator = authenticator
        signInSaves[endpoint.key, default: []].removeAll { $0.authenticator == nil }
        signInSaves[endpoint.key, default: []].append(saves)
        return authenticator
    }

    /// Whether a sign-in may still save renewed tokens: not once its server is
    /// forgotten or the user has replaced it, or it would be back in the
    /// Keychain.
    private final class SignInSaves: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        @MainActor weak var authenticator: HermesAuthenticator?
        /// Returns once a save under way is done.
        func stop() { lock.withLock { stopped = true } }
        func run(_ save: () throws -> Void) rethrows { try lock.withLock { if !stopped { try save() } } }
    }
    /// By `ServerEndpoint.key`.
    @ObservationIgnored private var signInSaves: [String: [SignInSaves]] = [:]

    /// Whether anything may be sent: not over plain HTTP before the user agrees.
    private func mayContact(_ endpoint: ServerEndpoint) -> Bool {
        !endpoint.isPlaintextNonLoopback || insecureAllowedServers.contains(endpoint.key)
    }

    /// Sign-ins in use to answer a notification, by `ServerEndpoint.key`.
    private struct LentAuthenticator {
        let authenticator: HermesAuthenticator
        var borrowers = 1
    }
    @ObservationIgnored private var lentAuthenticators: [String: LentAuthenticator] = [:]
    /// The sign-in of a connect that is still checking the server, before `connection` is set.
    @ObservationIgnored private var connecting: (key: String, authenticator: HermesAuthenticator)?

    /// The sign-in for answering a notification from `endpoint`'s server: the connected one's when it
    /// is that server, so a token refresh is shared. Nil when there is no saved sign-in, or the user
    /// hasn't agreed to use this server without encryption. Pair with `returnAuthenticator(_:for:)`.
    func borrowAuthenticator(for endpoint: ServerEndpoint) -> HermesAuthenticator? {
        guard mayContact(endpoint) else { return nil }
        if let lent = lentAuthenticators[endpoint.key] {
            lentAuthenticators[endpoint.key]?.borrowers += 1
            return lent.authenticator
        }
        let authenticator: HermesAuthenticator
        if let connection, connection.endpoint.key == endpoint.key {
            authenticator = connection.authenticator
        } else if let connecting, connecting.key == endpoint.key {
            authenticator = connecting.authenticator
        } else if let credentials = tokenStore.credentials(for: endpoint) {
            authenticator = makeAuthenticator(endpoint: endpoint, credentials: credentials)
        } else {
            return nil
        }
        lentAuthenticators[endpoint.key] = LentAuthenticator(authenticator: authenticator)
        return authenticator
    }

    func returnAuthenticator(_ authenticator: HermesAuthenticator, for endpoint: ServerEndpoint) {
        guard let lent = lentAuthenticators[endpoint.key], lent.authenticator === authenticator else { return }
        if lent.borrowers == 1 {
            lentAuthenticators[endpoint.key] = nil
        } else {
            lentAuthenticators[endpoint.key]?.borrowers -= 1
        }
    }

    static var clientIdentity: ClientIdentity {
        ClientIdentity(
            name: "mercury-chat",
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            kind: clientKind)
    }

    /// On a Mac, input here counts as being at the computer, which keeps a phone set to notify
    /// "when I'm away" quiet (`MacPresence`).
    #if os(macOS)
        private static let clientKind = "desktop"
    #else
        private static let clientKind = "mobile"
    #endif

    /// Sign in to a gated server with the pending password provider, then
    /// connect with the minted tokens.
    func signIn(username: String, password: String) async {
        guard let pending = pendingPasswordLogin else { return }
        let generation = passwordLoginGeneration
        connectError = nil
        do {
            let session = try await HermesAuthenticator.logIn(
                endpoint: pending.endpoint,
                provider: pending.providerName,
                username: username,
                password: password)
            guard generation == passwordLoginGeneration else { return }
            await connect(endpoint: pending.endpoint, credentials: .password(session))
        } catch {
            guard generation == passwordLoginGeneration else { return }
            connectError = error.localizedDescription
        }
    }

    /// Guard for the password-login POST, which `signIn` awaits before
    /// `connect()` owns anything: Back, or a connect/disconnect (a Recent
    /// servers tap, another sign-in's connect), can land meanwhile, and the
    /// abandoned login's answer — session or error — must not connect, save,
    /// or paint (#99).
    private var passwordLoginGeneration = 0

    func cancelPasswordLogin() {
        passwordLoginGeneration += 1
        pendingPasswordLogin = nil
        pendingOAuthLogin = nil
        cancelOAuthFlow()
        connectError = nil
    }

    /// Tear down the in-flight PKCE flow: cancel the task AND the loopback
    /// listener. The listener otherwise keeps its port open (and accepts a
    /// stale callback) until its independent five-minute timeout — task
    /// cancellation alone doesn't reach the window between `start()` and
    /// `waitForRedirect()`.
    private func cancelOAuthFlow() {
        guard let flow = oauthFlow else { return }
        flow.task.cancel()
        Task { await flow.listener.cancel() }
        oauthFlow = nil
    }

    // MARK: Native PKCE (RFC 8252)

    private var oauthFlow: (listener: LoopbackRedirectListener, task: Task<Void, Never>)?

    /// Install the cancellable flow before yielding to listener startup.
    @discardableResult
    func signInWithBrowser(open: @escaping @MainActor (URL) -> Void) -> Task<Void, Never>? {
        guard let pending = pendingOAuthLogin else { return nil }
        connectError = nil
        cancelOAuthFlow()

        let challenge = PKCEChallenge.generate()
        let listener = LoopbackRedirectListener(expectedState: challenge.state)
        let task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let redirectURI = try await listener.start()
                try Task.checkCancellation()
                open(HermesAuthenticator.nativeAuthorizeURL(
                    endpoint: pending.endpoint,
                    provider: pending.providerName,
                    challenge: challenge,
                    redirectURI: redirectURI))
                let redirect = try await listener.waitForRedirect()
                try Task.checkCancellation()
                guard redirect.state == challenge.state else {
                    throw HermesError.malformedResponse(
                        "sign-in state mismatch — try again")
                }
                let session = try await HermesAuthenticator.exchangeNativeCode(
                    endpoint: pending.endpoint,
                    code: redirect.code,
                    verifier: challenge.verifier)
                guard let self, !Task.isCancelled else { return }
                self.pendingOAuthLogin = nil
                // Release the finished flow before connect(): connect's
                // disconnect() tears down any still-pending flow, and this
                // task must not cancel itself.
                self.oauthFlow = nil
                await self.connect(
                    endpoint: pending.endpoint, credentials: .password(session))
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.oauthFlow = nil
                self.connectError = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
            }
        }
        oauthFlow = (listener, task)
        return task
    }

    /// Set when a gated server is OAuth-only but advertises `native_pkce`:
    /// the connect screen offers a browser sign-in.
    struct PendingOAuthLogin: Equatable {
        var endpoint: ServerEndpoint
        var providerName: String
        var providerDisplayName: String
    }
    private(set) var pendingOAuthLogin: PendingOAuthLogin?

    /// Look up the gated server's sign-in options; surface the password form
    /// when available, else the native-PKCE browser flow.
    private func presentGatedLogin(
        endpoint: ServerEndpoint, note: String? = nil, generation: Int? = nil
    ) async {
        let providers =
            (try? await HermesAuthenticator.authProviders(endpoint: endpoint)) ?? []
        if let generation, generation != connectGeneration { return }
        guard let passwordProvider = providers.first(where: \.supportsPassword) else {
            if serverStatus?.supportsNativePKCE == true, let provider = providers.first {
                pendingOAuthLogin = PendingOAuthLogin(
                    endpoint: endpoint,
                    providerName: provider.name,
                    providerDisplayName: provider.displayName)
                connectError = note
            } else {
                connectError =
                    "This server only offers browser (OAuth) sign-in without the native flow. Configure dashboard.basic_auth on the server for username/password access, or run it on loopback."
            }
            return
        }
        var prefill = ""
        if case .password(let saved)? = tokenStore.credentials(for: endpoint) {
            prefill = saved.username
        }
        pendingPasswordLogin = PendingPasswordLogin(
            endpoint: endpoint,
            providerName: passwordProvider.name,
            providerDisplayName: passwordProvider.displayName,
            prefillUsername: prefill)
        connectError = note
    }

    /// Disconnect at the user's request: a voice message being recorded gets
    /// into its draft first.
    func leaveServer() async {
        let generation = connectGeneration
        await VoiceMessageRecorder.Turn.shared.end()
        guard generation == connectGeneration else { return }
        disconnect()
    }

    func disconnect() {
        saveDrafts()
        // Not for a connect with nothing to leave: at launch, what an earlier
        // process started may still be running.
        if connection != nil, let endpoint { agentActivities.left(server: endpoint.key) }
        placedShares = [:]  // one whose draft couldn't be saved is offered again
        draftServer = nil
        draftSaveFailed = false
        connectGeneration += 1  // invalidate any in-flight connect()
        passwordLoginGeneration += 1  // and any in-flight password login
        cancelOAuthFlow()
        stopPathMonitor()
        updatePump?.cancel()
        updatePump = nil
        profileLoad = nil
        let connection = connection
        let voice = releaseVoice()
        let priorTeardown = pendingVoiceTeardown
        let launch = voiceLaunch
        voiceLaunch = nil
        self.connection = nil
        if voice != nil || priorTeardown != nil || launch != nil {
            // A voice teardown closes its session over the gateway, so every
            // one — this one and any still pending from an end or a switch —
            // must finish before the connection stops (Voice's disconnect).
            // A launch still opening is joined only after the stop: its open
            // may be waiting on this socket, and the stop is what ends it.
            pendingVoiceTeardown = Task {
                await voice?.teardown()
                await priorTeardown?.value
                await connection?.stop()
                await launch?.value
            }
        } else if let connection {
            Task { await connection.stop() }
        }
        pendingPushSwitch = nil
        phase = .stopped
        sessionTools.connectionStopped()
        for window in liveWindows { window.route = nil }
        // Invalidate, don't just drop: ChatView's `.task` may still be on
        // its way to begin(), which must become a no-op rather than dial
        // RPCs against the stopped connection (#48's surviving race). Every
        // window's chat, not just the newest (#112).
        for chat in openChats { chat.invalidate() }
        openChats = []
        leavingChats = []
        unsentWork = []
        drafts = []
        deletedSessions = []
        profiles = []
        profilesLoading = false
        projectTree = nil
        recentSessions = []
        browseRequest += 1  // orphan any in-flight refresh (#95)
        browseLoading = false
        selectedProfile = nil
        stopInboxPolling()
        resetInbox()
        push.resetConnection()
        contractNotice = nil
        contractChecked = false
        keychainNotice = nil
        botModeSupported = nil
        sidebarTab = .sessions
        bots = []
        botsLoading = false
        botsError = nil
        botAvatars = [:]
        botAvatarFetchesInFlight = []
        lastBotsRefresh = nil
        // The generation bump above already stops the old read loop from
        // publishing or clearing state; forget it so the next server starts
        // its own (#106).
        botsRefreshTask = nil
        botsRefreshPending = false
        botsTrailingRefresh?.cancel()
        botsTrailingRefresh = nil
    }

    /// Set while the app is in the background, so the next
    /// activation returns to a live voice conversation.
    @ObservationIgnored private var wasInBackground = false

    /// Run time requested from the OS while backgrounded (nil on macOS).
    /// Tests inject a fake.
    @ObservationIgnored var backgroundTasks: (any BackgroundTaskRunning)? = BackgroundTasks.live()
    @ObservationIgnored private var backgroundTaskToken: Int?

    /// True for a short while after returning from the background: the
    /// redial that follows a reclaimed socket usually finishes in well under
    /// a second and replays what was missed, so flashing "Reconnecting…" for
    /// it is noise. The banner shows only if the redial outlasts the grace.
    private(set) var holdsReconnectBanner = false
    @ObservationIgnored var foregroundBannerGrace: Duration = .seconds(3)
    @ObservationIgnored private var bannerHoldTask: Task<Void, Never>?
    /// How long the return-from-background liveness probe waits before
    /// treating the socket as half-open and redialing.
    @ObservationIgnored var foregroundProbeTimeout: TimeInterval = 3

    /// Immediate re-dial on foreground (backoff skip). Coming back from the
    /// background (another app, the lock screen, the call pill) during a
    /// voice conversation lands on it, as a phone app returns to its call;
    /// iOS reports no tap on the call pill itself, so this is the hook.
    func appBecameActive() {
        // background → inactive → active: the flag, not the previous phase.
        let returning = wasInBackground
        if returning, voiceConversation != nil {
            liveWindows.first?.route = .voice
        }
        wasInBackground = false
        endBackgroundRunTime()
        voiceConversation?.controller.appBecameActive()
        if !isLocked { voicePromptNotifier.appBecameActive() }
        agentActivities.appBecameActive()
        guard let connection else { return }
        if returning { holdReconnectBanner() }
        let probeTimeout = foregroundProbeTimeout
        Task {
            await connection.pokeReconnect()
            // A socket that survived suspension can still be half-open (the
            // NAT or the server dropped it while we couldn't hear). Quiet
            // looks healthy here, so ping now rather than let the next
            // prompt hang on it.
            if returning {
                await connection.verifyConnection(timeout: probeTimeout)
                // Keep-alive usage frames were missed while suspended.
                for chat in self.openChats { await chat.refreshCacheDeadline() }
            }
        }
    }

    func appEnteredBackground() {
        wasInBackground = true
        sharesDeferred = false
        beginBackgroundRunTime()
        voicePromptNotifier.appEnteredBackground()
        agentActivities.appEnteredBackground()
    }

    /// Keep the process (and so the gateway socket) alive for the OS's
    /// background allowance — about 30s on iOS — so a quick app switch
    /// comes back to the same connection.
    private func beginBackgroundRunTime() {
        guard connection != nil, backgroundTaskToken == nil else { return }
        backgroundTaskToken = backgroundTasks?.begin(name: "Hermes connection") { [weak self] in
            self?.endBackgroundRunTime()
        }
    }

    private func endBackgroundRunTime() {
        guard let token = backgroundTaskToken else { return }
        backgroundTaskToken = nil
        backgroundTasks?.end(token)
    }

    private func holdReconnectBanner() {
        holdsReconnectBanner = true
        bannerHoldTask?.cancel()
        let grace = foregroundBannerGrace
        bannerHoldTask = Task { [weak self] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled else { return }
            self?.holdsReconnectBanner = false
        }
    }

    private func releaseReconnectBanner() {
        bannerHoldTask?.cancel()
        bannerHoldTask = nil
        holdsReconnectBanner = false
    }

    /// A voice prompt notification was tapped or one of its actions chosen.
    /// An action only answers the approval it was posted for; anything else
    /// brings the voice screen forward.
    func handleVoiceNotification(promptKey: String, action: VoiceNotificationAction) {
        guard let controller = voiceConversation?.controller else { return }
        if action != .open, let front = controller.frontPrompt, front.kind == .approval,
            front.key == promptKey,
            action == .deny || !front.needsSheet
        {
            controller.respondApproval(choice: action == .approveOnce ? "once" : "deny")
            return
        }
        whenUnlocked { [weak self] in self?.liveWindows.first?.route = .voice }
    }

    /// The unreachable banner's retry button.
    func retryConnection() {
        guard let connection else { return }
        Task { await connection.pokeReconnect() }
    }

    // MARK: Network-path watching

    private var pathMonitor: NWPathMonitor?

    /// Re-dial the moment the network comes back (or changes) instead of
    /// waiting out a backoff — a poke also restarts a given-up supervisor.
    private func startPathMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor [weak self] in
                guard let self, let connection = self.connection else { return }
                await connection.pokeReconnect()
            }
        }
        monitor.start(queue: DispatchQueue(label: "mercury.path-monitor"))
        pathMonitor = monitor
    }

    private func stopPathMonitor() {
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    /// Open the new-session flow in `navigation`'s window only (#112).
    func requestNewSession(cwd: String? = nil, in navigation: WindowNavigation) {
        guard isConnected else { return }
        navigation.route = .newSession(cwd: cwd, request: UUID())
    }

    // MARK: Session management (stored sessions, no resume needed)

    func renameSession(_ session: SessionSummary, to title: String) async {
        guard let connection else { return }
        // A session titled "Bot Chat" is (or is indistinguishable from) a
        // bot's canonical forever-chat — the gateway registry resolves by
        // that exact name, so renaming severs the bot relationship and the
        // next open mints a replacement. The sidebar hides Rename for these
        // rows; this covers any other caller.
        guard !BotChatPolicy.isCanonicalRow(rootTitle: nil, title: session.title) else {
            browseError =
                "That's a bot's canonical Bot Chat — its title is its identity and can't change."
            return
        }
        do {
            try await connection.rest.updateSession(
                storedID: session.storedID, title: title, profile: session.profile)
            await refreshProjects()
        } catch {
            browseError = error.localizedDescription
        }
    }

    func togglePin(_ session: SessionSummary) async {
        guard let connection else { return }
        do {
            try await connection.rest.updateSession(
                storedID: session.storedID, pinned: !session.pinned, profile: session.profile)
            // Only after a success: a refresh that lands clears browseError,
            // which would swallow the refusal.
            await refreshProjects()
        } catch {
            browseError = error.localizedDescription
        }
    }

    /// Soft-hide a stored session: it leaves the lists but its transcript
    /// stays on the server, so an open chat on it keeps working.
    func archiveSession(_ session: SessionSummary) async {
        guard let connection else { return }
        do {
            try await connection.rest.updateSession(
                storedID: session.storedID, archived: true, profile: session.profile)
            // Only after a success: a refresh that lands clears browseError,
            // which would swallow the refusal.
            await refreshProjects()
        } catch {
            browseError = error.localizedDescription
        }
    }

    func deleteSession(_ session: SessionSummary) async {
        guard let connection else { return }
        let generation = connectGeneration
        do {
            try await connection.rest.deleteSession(
                storedID: session.storedID, profile: session.profile)
            guard generation == connectGeneration else { return }
            let deleted = ChatController.UnsentKey(profile: session.profile, storedIDs: [session.storedID])
            deletedSessions.append(deleted)
            takeUnsent(deleted)
            drafts.removeAll { matches($0.key, deleted) }
            // Close it wherever it's shown — and only there (#112).
            for window in liveWindows {
                if case .session(let selected) = window.route,
                    selected.storedKey == session.storedKey
                {
                    window.route = nil
                }
            }
            // The voice conversation on it ends too: its session is gone.
            if let host = voiceConversation, host.profile == session.profile,
                host.controller.sessionClaims.contains(.stored(session.storedID))
            {
                endVoice(refresh: false)
            }
            await refreshProjects()
        } catch {
            guard generation == connectGeneration else { return }
            browseError = error.localizedDescription
        }
    }

    // MARK: Branching

    /// Every session row the lists hold: recents, then workspace previews.
    var knownSessionRows: [SessionSummary] {
        var seen = Set<StoredSessionKey>()
        let previews = projectTree?.projects.flatMap(\.previewSessions) ?? []
        return (recentSessions + previews).map { $0.scoped(to: selectedProfile) }
            .filter { seen.insert($0.storedKey).inserted }
    }

    /// The listed row for `storedID`, else a bare summary that opens it.
    func sessionSummary(for storedID: String, profile: String?) -> SessionSummary? {
        let profile = profile ?? selectedProfile
        if let known = knownSessionRows.first(where: {
            $0.storedID == storedID && (profile == nil || profile == $0.profile)
        }) { return known }
        var fields: [String: JSONValue] = ["session_id": .string(storedID)]
        if let profile { fields["profile"] = .string(profile) }
        return SessionSummary(json: .object(fields))
    }

    /// The fork point of a listed branch (the transcript's fork marker).
    func forkPoint(for storedID: String, profile: String? = nil) -> ForkPoint? {
        let rows = knownSessionRows.filter { profile == nil || $0.profile == profile }
        return SessionBranchTree.forkPoint(for: storedID, in: rows)
    }

    /// The chats with a branch in flight (branch plus list refresh). A
    /// second Branch or Retry for one of them is ignored, so a double tap
    /// doesn't make two server branches (the kit coalesces too).
    private(set) var branchesInFlight: Set<StoredSessionKey> = []

    /// Branch a chat: the canonical branch, then a list refresh so the
    /// branch shows nested under its parent. A branch of the window's open
    /// chat replaces it (the route changes; RootView keys the chat view by
    /// stored id); one from another row only lists.
    func branch(_ request: BranchRequest, in navigation: WindowNavigation) async -> BranchOutcome {
        guard let connection else {
            return .failed(HermesError.notConnected.errorDescription ?? "Not connected.")
        }
        let key = StoredSessionKey(profile: request.profile, storedID: request.sessionID)
        guard branchesInFlight.insert(key).inserted else { return .ignored }
        defer { branchesInFlight.remove(key) }
        let startRoute = navigation.route
        let result: BranchResult
        do {
            result = try await connection.branchSession(
                sessionID: request.sessionID, throughRowID: request.throughRowID,
                profile: request.profile)
        } catch {
            let hermes = error as? HermesError
            if hermes?.isMethodNotFound == true { sessionTools.noteMissing(.branch) }
            return .failed(hermes?.errorDescription ?? error.localizedDescription)
        }
        await refreshProjects()
        guard request.replacesOpenChat else { return .listed(result.branchedSessionID) }
        // A slow branch must not yank the window to the new chat after the
        // user has moved on: navigate only from the chat it started from.
        guard Self.sameDestination(navigation.route, startRoute) else {
            return .listed(result.branchedSessionID)
        }
        if let child = sessionSummary(for: result.branchedSessionID, profile: request.profile) {
            navigation.route = .session(child)
        }
        return .opened(result.branchedSessionID)
    }

    /// The same destination: one stored session (its summary may have been
    /// refreshed meanwhile), else an equal route.
    private static func sameDestination(_ a: Route?, _ b: Route?) -> Bool {
        if case .session(let x)? = a, case .session(let y)? = b { return x.storedKey == y.storedKey }
        return a == b
    }

    private func startUpdatePump(
        _ connection: HermesConnection, credentialsToSave: ServerCredentials?
    ) {
        // The pump belongs to this connect. Its branches suspend (keychain
        // read, browse load, provider lookup), and a connect to another
        // server can supersede it meanwhile — cancelling the pump doesn't
        // stop a branch already past the loop-entry check, so each one
        // re-checks ownership after every await before publishing (#90).
        let generation = connectGeneration
        updatePump = Task { [weak self] in
            var pendingSave = credentialsToSave
            for await update in await connection.updates() {
                guard let self, !Task.isCancelled else { return }
                let keepGoing = await self.handleUpdate(
                    update, from: connection, generation: generation, pendingSave: &pendingSave)
                guard keepGoing else { return }
            }
        }
    }

    /// Test seam (plan Ruling 2): run one update through the pump's handling
    /// as this connect's pump would, without a socket to produce it.
    func handleUpdateForTesting(_ update: HermesConnection.Update) async {
        guard let connection else { return }
        var pendingSave: ServerCredentials?
        _ = await handleUpdate(
            update, from: connection, generation: connectGeneration, pendingSave: &pendingSave)
    }

    /// One pump step. False when the pump must stop (its connect was
    /// superseded, or the connection is being torn down).
    private func handleUpdate(
        _ update: HermesConnection.Update, from connection: HermesConnection,
        generation: Int, pendingSave: inout ServerCredentials?
    ) async -> Bool {
        switch update {
        case .phase(let phase):
            self.phase = phase
            // The voice conversation shows its reconnecting state off these.
            if case .disconnected = phase { voiceConversation?.controller.connectionLost() }
            if case .connecting = phase { voiceConversation?.controller.connectionLost() }
            if case .ready(let isReconnect) = phase {
                if let credentials = pendingSave, let endpoint = self.endpoint {
                    // Authed probe + live socket: now the connection
                    // has earned a spot in the saved list. Persist the
                    // authenticator's LIVE credentials, not the pair
                    // connect() started with: the validation probe may
                    // have rotated tokens (401 → refresh), and writing
                    // the pre-rotation refresh token back strands the
                    // next launch on a token the server already burned
                    // — Nous reuse-detection then revokes the whole
                    // session, forcing a browser sign-in (#37).
                    let live = await connection.authenticator.credentials
                    guard generation == self.connectGeneration else { return false }
                    // One still lent from an earlier sign-in is replaced by this.
                    for saves in self.signInSaves[endpoint.key] ?? []
                    where saves.authenticator !== connection.authenticator { saves.stop() }
                    self.persistValidatedServer(
                        endpoint: endpoint, credentials: live ?? credentials)
                    if self.lentAuthenticators[endpoint.key]?.authenticator !== connection.authenticator {
                        self.lentAuthenticators[endpoint.key] = nil
                    }
                    pendingSave = nil
                }
                let isAuthority = await connection.isSessionAuthority
                guard generation == self.connectGeneration else { return false }
                self.sessionTools.connectionReady(isAuthority: isAuthority, isReconnect: isReconnect)
                if !isReconnect {
                    await self.loadBrowseData()
                    guard generation == self.connectGeneration else { return false }
                }
                if let key = endpoint?.key, isReconnect || !push.settings(for: key).pendingRevocations.isEmpty {
                    Task { await self.syncPush(reconnected: isReconnect) }
                }
                self.startInboxPolling(isReconnect: isReconnect)
                // Every open chat re-binds (#112) — concurrently, so
                // one window's resume + replay doesn't queue the
                // rest behind it — and so does the voice conversation.
                // The pump still waits for all.
                let chats = self.openChats
                let voice = self.voiceConversation?.controller
                await withTaskGroup(of: Void.self) { group in
                    for chat in chats {
                        group.addTask {
                            await chat.connectionBecameReady(isReconnect: isReconnect)
                        }
                    }
                    if let voice {
                        group.addTask {
                            await voice.connectionBecameReady(isReconnect: isReconnect)
                        }
                    }
                }
            }
            if case .unreachable = phase {
                // The connection gave up: nothing can reach the voice
                // session any more (spec §1). No recents refresh — there
                // is no server to ask.
                endVoice(refresh: false)
            }
            if case .refused = phase {
                endVoice(refresh: false)
            }
            if case .authExpired = phase {
                // Credentials are dead. Token mode: the ephemeral
                // token died with a backend restart — ask for a fresh
                // dashboard URL. Gated mode: re-run sign-in. Present
                // BEFORE disconnect — disconnect cancels this pump.
                if self.serverStatus?.authRequired == true,
                    let endpoint = self.endpoint
                {
                    await self.presentGatedLogin(
                        endpoint: endpoint,
                        note: HermesError.sessionExpired.errorDescription,
                        generation: generation)
                    // Superseded while the lookup was out: the
                    // teardown belongs to a connection already gone,
                    // and running it would kill its replacement.
                    guard generation == self.connectGeneration else { return false }
                } else {
                    self.connectError = HermesError.unauthorized.errorDescription
                }
                await VoiceMessageRecorder.Turn.shared.end()
                guard generation == self.connectGeneration else { return false }
                self.disconnect()
                return false
            }
        case .event(let event):
            // Fan out (#112): each chat keeps only its runtime's
            // events, and two windows on one session both get them.
            for chat in self.openChats { chat.handle(event: event) }
            voiceConversation?.controller.handle(event: event)
            self.handleGlobalEvent(event)
        }
        return true
    }

    private func persistValidatedServer(
        endpoint: ServerEndpoint, credentials: ServerCredentials
    ) {
        do {
            try tokenStore.setCredentials(credentials, for: endpoint)
        } catch {
            keychainNotice = Self.keychainWriteFailureNotice
        }
        defaults.set(endpoint.key, forKey: "lastServer")
        if !savedServers.contains(where: { $0.urlString == endpoint.key }) {
            savedServers.append(SavedServer(urlString: endpoint.key))
            persistServers()
        }
    }

    private func handleGlobalEvent(_ event: GatewayEvent) {
        switch event.type {
        case GatewayEvent.Kind.sessionsChanged:
            Task { await refreshProjects() }
            scheduleInboxRefresh()
            // Keep the visible roster's previews/ordering fresh; loadBots'
            // throttle absorbs the per-turn burst of these events.
            if sidebarTab == .bots {
                Task { await loadBots() }
            }
        case GatewayEvent.Kind.cronChanged:
            cronEpoch += 1
            scheduleInboxRefresh()
        default:
            break
        }
    }

    // MARK: Browse data

    func loadBrowseData() async {
        guard let connection else { return }
        browseError = nil
        // These tasks outlive a switch to another server (disconnect can't
        // cancel them, and the REST profile list survives the socket), so
        // each re-checks that its connection is still the current one (#95).
        let generation = connectGeneration

        // Profiles are slow (walks skill trees) — load independently so they
        // never block the sessions list.
        if profiles.isEmpty {
            profilesLoading = true
            profileLoad = Task {
                let loaded = try? await connection.rest.profiles()
                guard generation == connectGeneration else { return }
                profilesLoading = false
                guard let loaded else { return }
                profiles = loaded
                if selectedProfile == nil {
                    selectedProfile =
                        loaded.first(where: \.isDefault)?.name ?? loaded.first?.name
                    // The first refresh went out before the list landed
                    // (unscoped: every profile's sessions) — re-fetch for the
                    // profile the picker now shows (#95).
                    if selectedProfile != nil {
                        Task { await refreshInbox() }
                        await refreshProjects()
                    }
                }
                // A waiting tap opens first: navigation never waits on the push
                // sync (one pairing check per profile, queued behind any other
                // coordinator work).
                guard generation == connectGeneration else { return }
                if let route = pendingPushRoute {
                    pendingPushRoute = nil
                    await openPushRoute(route, in: switchWindow)
                }
                guard generation == connectGeneration else { return }  // the tap switched servers
                await syncPush()
            }
        }
        // Bot Mode probe: once per connection (reconnects keep the verdict; a
        // transport-shaped failure leaves nil so the next connect re-probes).
        if botModeSupported == nil {
            Task {
                if let supported = await connection.probeBotModeSupport(),
                    generation == connectGeneration
                {
                    botModeSupported = supported
                }
            }
        }
        await refreshProjects()
        await checkContractVersion()
    }

    /// Rows on the sidebar's "Recent sessions" list.
    static let recentSessionsShown = 30

    func refreshProjects() async {
        guard let connection else { return }
        // One profile for the whole refresh, and a token: a newer refresh
        // (profile switch, sessions.changed) or a disconnect supersedes this
        // one, which then publishes nothing — not its tree, not recents
        // fetched for another profile, not the end of the newer spinner (#95).
        browseRequest += 1
        let request = browseRequest
        let profile = selectedProfile
        let isCurrent = { request == self.browseRequest }
        browseLoading = true
        defer { if request == browseRequest { browseLoading = false } }
        do {
            let tree = try await connection.projectsTree(profile: profile)
            let recents = try await connection.rest.profileSessions(
                profile: profile ?? "all",
                limit: Self.recentSessionsShown,
                excludeSources: ScheduledSessionFilter.excludedSources(
                    hidingScheduled: ScheduledSessionFilter.isHiding()))
            guard isCurrent() else { return }
            projectTree = tree
            recentSessions = recents
            browseError = nil
            for chat in openChats { chat.refreshForkPoint() }
        } catch let error as HermesError {
            if case .rpcError(HermesError.RPCCode.methodNotFound, _, _) = error {
                // Older backend without projects.* — degrade to grouping the
                // flat list by repo root / cwd.
                await degradeToFlatSessions(profile: profile, isCurrent: isCurrent)
            } else if isCurrent() {
                browseError = error.errorDescription
            }
        } catch {
            if isCurrent() { browseError = error.localizedDescription }
        }
    }

    private func degradeToFlatSessions(
        profile: String?, isCurrent: () -> Bool
    ) async {
        guard let connection else { return }
        guard
            let sessions = try? await connection.rest.profileSessions(
                profile: profile ?? "all", limit: 50,
                excludeSources: ScheduledSessionFilter.excludedSources(
                    hidingScheduled: ScheduledSessionFilter.isHiding())),
            isCurrent()
        else { return }
        let keys = Set(sessions.map { $0.gitRepoRoot ?? $0.cwd ?? ProjectInfo.noProjectID })
        let projects = keys.map { key -> ProjectInfo in
            var json: [String: JSONValue] = [
                "id": .string(key),
                "name": .string(
                    key == ProjectInfo.noProjectID
                        ? "Home" : (key as NSString).lastPathComponent),
            ]
            if key != ProjectInfo.noProjectID { json["primary_path"] = .string(key) }
            return ProjectInfo(json: .object(json))!
        }
        projectTree = ProjectTree(json: .object(["projects": .array([])]))
        projectTree?.projects = projects.sorted { $0.name < $1.name }
        recentSessions = sessions
    }

    func selectProfile(_ name: String) async {
        guard selectedProfile != name else { return }
        selectedProfile = name
        // A profile is a whole isolated HERMES_HOME — drop the stale rows so
        // the sessions page shows its loading state, then refresh everything.
        recentSessions = []
        projectTree = nil
        Task { await refreshInbox() }
        await refreshProjects()
    }

    // MARK: Inbox

    private func resetInbox() {
        inboxGeneration += 1
        inbox = nil
        inboxWrites = [:]
        settledDuringRefresh = [:]
    }

    /// Reload the active profile's inbox. A failure keeps the old value; a
    /// nil page (server without the method) hides the Inbox.
    func refreshInbox() async {
        guard let connection else { return }
        let generation = inboxGeneration
        let profile = selectedProfile
        inboxReadSequence += 1
        let sequence = inboxReadSequence
        settledDuringRefresh.removeAll()
        let page: InboxPage?
        do {
            page = try await connection.inboxList(profile: profile)
        } catch {
            return  // transient failure: keep what we have
        }
        // Dropped if the server or profile changed while the read was out.
        guard generation == inboxGeneration, sequence == inboxReadSequence else { return }
        inbox = page.map(applyingPendingInbox)
    }

    /// A refresh that lands mid-write must not undo the optimistic flip.
    private func applyingPendingInbox(_ page: InboxPage) -> InboxPage {
        guard !inboxWrites.isEmpty || !settledDuringRefresh.isEmpty else { return page }
        var page = page
        for i in page.items.indices {
            let id = page.items[i].id
            if let unread = inboxWrites[id]?.unread ?? settledDuringRefresh[id] {
                page.items[i].unread = unread
            }
        }
        page.unreadCount = page.items.filter(\.unread).count
        return page
    }

    /// Coalesce bursts of `sessions.changed` / `cron.changed` into one read.
    func scheduleInboxRefresh() {
        guard inboxTrailingRefresh == nil, connection != nil else { return }
        let generation = connectGeneration
        inboxTrailingRefresh = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, generation == connectGeneration else { return }
            inboxTrailingRefresh = nil
            await refreshInbox()
        }
    }

    /// Refresh now, then every 60s as a backstop while connected.
    /// On a reconnect the loop already exists, so read now: a `cron.changed`
    /// or `sessions.changed` fired during the outage was lost.
    private func startInboxPolling(isReconnect: Bool) {
        guard inboxPollTask == nil else {
            if isReconnect { Task { await refreshInbox() } }
            return
        }
        let generation = connectGeneration
        inboxPollTask = Task {
            while !Task.isCancelled, generation == connectGeneration {
                await refreshInbox()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    private func stopInboxPolling() {
        inboxPollTask?.cancel()
        inboxPollTask = nil
        inboxTrailingRefresh?.cancel()
        inboxTrailingRefresh = nil
    }

    /// Optimistically flip an item's read state, then tell the server; roll
    /// back if the call fails (including a server without `inbox.mark_read`).
    func setInboxRead(_ item: InboxItem, read: Bool, generation: Int) async {
        guard generation == inboxGeneration, let connection, var page = inbox,
            let index = page.items.firstIndex(where: { $0.id == item.id }),
            page.items[index].unread == read
        else { return }
        let id = item.id
        let before = page.items[index].unread
        page.items[index].unread = !read
        page.unreadCount = page.items.filter(\.unread).count
        inbox = page
        let profile = selectedProfile
        // Each write rolls back to the preceding server result, never to a
        // speculative flip. Only the last queued intent owns the visible row.
        let previous = inboxWrites[id]?.result
        let write = Task {
            let confirmed = await previous?.value ?? before
            guard generation == inboxGeneration else { return confirmed }
            do {
                return try await connection.markInboxRead(
                    sessionID: item.sessionID, read: read, profile: profile)
            } catch {
                return confirmed
            }
        }
        inboxWrites[id] = InboxWrite(unread: !read, result: write)
        let settled = await write.value
        guard generation == inboxGeneration, inboxWrites[id]?.result == write else { return }
        inboxWrites[id] = nil
        settledDuringRefresh[id] = settled
        guard var current = inbox, let i = current.items.firstIndex(where: { $0.id == id })
        else { return }
        current.items[i].unread = settled
        current.unreadCount = current.items.filter(\.unread).count
        inbox = current
    }

    // MARK: Bot Mode roster

    /// Refresh the Bots roster. The full listing walks every profile's
    /// state.db, so unforced refreshes within `botsRefreshThrottle` of the
    /// last read are deferred to one trailing read at the window's end;
    /// forced ones (pull-to-refresh, post-write) skip the throttle.
    ///
    /// Returns once a read that STARTED after this call has finished, so
    /// callers awaiting a post-write refresh see post-write rows. Reads never
    /// overlap: a request during an in-flight read coalesces into exactly one
    /// follow-up read rather than being dropped, and an older read can never
    /// publish over a newer one (#106).
    func loadBots(force: Bool = false) async {
        guard let connection, botModeSupported == true else { return }
        if !force, let last = lastBotsRefresh {
            let remaining = botsRefreshThrottle - Date().timeIntervalSince(last)
            if remaining > 0 {
                scheduleTrailingBotsRefresh(after: remaining)
                return
            }
        }
        let generation = connectGeneration
        if botsRefreshTask != nil {
            botsRefreshPending = true
            onBotRefreshQueuedForTesting?()
        } else {
            botsRefreshTask = Task { await runBotReads(on: connection, generation: generation) }
        }
        await botsRefreshTask?.value
    }

    /// The single roster read loop: one `profiles.list` per pass, another
    /// pass while a request arrived meanwhile. Only this generation's loop
    /// publishes, owns `botsLoading`, or clears the task slot (#95, #106).
    private func runBotReads(on connection: HermesConnection, generation: Int) async {
        // A listing outliving a server switch belongs to the old roster —
        // neither its bots nor its failure are the new server's (#95).
        guard generation == connectGeneration else { return }
        botsLoading = true
        repeat {
            botsRefreshPending = false
            lastBotsRefresh = Date()
            do {
                let listed = try await connection.listBots()
                guard generation == connectGeneration else { return }
                bots = listed
                botsError = nil
            } catch {
                guard generation == connectGeneration else { return }
                // Keep the stale roster visible; surface the failure alongside.
                botsError = error.localizedDescription
            }
        } while botsRefreshPending
        botsLoading = false
        botsRefreshTask = nil
    }

    /// Arm one trailing refresh for when the throttle window closes; further
    /// throttled requests ride on it.
    private func scheduleTrailingBotsRefresh(after delay: TimeInterval) {
        guard botsTrailingRefresh == nil else { return }
        let generation = connectGeneration
        botsTrailingRefresh = Task {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, generation == connectGeneration else { return }
            botsTrailingRefresh = nil
            await loadBots(force: true)
        }
    }

    /// Kick off the avatar fetch for a roster row when the server has one we
    /// haven't cached. Fire-and-forget from row `.task`s; failures just leave
    /// the geometric fallback face.
    func fetchBotAvatarIfNeeded(_ bot: BotSummary) {
        guard bot.hasAvatar, botAvatars[bot.name] == nil,
            !botAvatarFetchesInFlight.contains(bot.name),
            let connection
        else { return }
        botAvatarFetchesInFlight.insert(bot.name)
        // Profile names ("default") repeat across servers: a fetch finishing
        // after a switch must not cache its image for, or clear the in-flight
        // mark of, the new server's same-named bot (#95).
        let generation = connectGeneration
        Task {
            let asset = try? await connection.profileAvatar(name: bot.name)
            guard generation == connectGeneration else { return }
            botAvatarFetchesInFlight.remove(bot.name)
            if let asset { botAvatars[bot.name] = asset.data }
        }
    }

    /// Write a bot's ui_meta look fields (nil = leave unchanged; empty string
    /// clears). Read-modify-write of the COMPLETE `hermes-bots` object — the
    /// gateway replaces the namespace wholesale — armed with the roster row's
    /// CAS revision so a concurrent desktop edit conflicts instead of being
    /// clobbered. Returns nil on success, else a user-facing failure message.
    func saveBotLook(
        _ bot: BotSummary, title: String? = nil, description: String? = nil,
        hidden: Bool? = nil
    ) async -> String? {
        guard let connection else { return "Not connected." }
        var meta = bot.uiMetaRaw?.objectValue ?? [:]
        if let title { meta["title"] = .string(title) }
        if let description { meta["description"] = .string(description) }
        if let hidden { meta["hidden"] = .bool(hidden) }
        do {
            let outcome = try await connection.configureBotMeta(
                name: bot.name, meta: .object(meta),
                expectedRevision: bot.uiMetaRevision)
            switch outcome {
            case .persisted:
                await loadBots(force: true)
                return nil
            case .conflict:
                await loadBots(force: true)
                return
                    "This bot was edited from another device since the roster loaded — it has been refreshed, try again."
            case .failed:
                return "The gateway didn't confirm the change — try again."
            }
        } catch {
            return (error as? HermesError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// Upload (or clear, with nil) a bot's avatar, then refresh the cached
    /// image and roster row. Returns nil on success, else a failure message.
    func saveBotAvatar(_ bot: BotSummary, jpegData: Data?) async -> String? {
        guard let connection else { return "Not connected." }
        let generation = connectGeneration
        do {
            let dataURL = jpegData.map {
                "data:image/jpeg;base64,\($0.base64EncodedString())"
            }
            try await connection.setProfileAvatar(name: bot.name, dataURL: dataURL)
            guard generation == connectGeneration else { return "Server changed." }
            botAvatars[bot.name] = jpegData
            await loadBots(force: true)
            return nil
        } catch {
            return (error as? HermesError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// The advanced editor's snapshot of a bot's profile.
    func loadBotProfile(_ name: String) async -> Result<ProfileDescription, BotEditorError> {
        guard let connection else { return .failure(.init(message: "Not connected.")) }
        do {
            return .success(try await connection.describeProfile(name: name))
        } catch {
            return .failure(.init(message: (error as? HermesError)?.errorDescription ?? error.localizedDescription))
        }
    }

    /// The models a bot can pin; nil when the gateway can't list them (the
    /// editor then keeps the current pin read-only).
    func botModelInventory(_ name: String) async -> ModelInventory? {
        try? await connection?.modelInventory(profile: name)
    }

    /// Save the advanced editor's changed sections. A guarded model comes
    /// back as `needsModelConfirmation`, with every other section applied.
    func saveBotProfile(_ name: String, draft: BotProfileDraft) async -> BotProfileSaveResult {
        let changes = draft.changes()
        guard changes != ProfileChanges() else { return .saved }
        guard let connection else { return .failed("Not connected.") }
        do {
            let outcome = try await connection.configureProfile(name: name, changes: changes)
            if !outcome.failedSections.isEmpty {
                let names = outcome.failedSections.map(Self.sectionName).joined(separator: ", ")
                return .failed("The gateway couldn't save: \(names). Try again.")
            }
            // A blank pin (empty model or provider) is silently skipped
            // upstream rather than reported as failed or guarded — catch
            // that here so a model change never appears to have saved when
            // it didn't.
            if changes.model != nil, outcome.applied[.model] == nil, !outcome.confirmationRequired {
                return .failed("The gateway couldn't save: Model. Try again.")
            }
            if outcome.confirmationRequired {
                let message = outcome.confirmationMessage.flatMap { $0.isEmpty ? nil : $0 }
                return .needsModelConfirmation(message ?? "This model needs confirmation.")
            }
            return .saved
        } catch {
            return .failed((error as? HermesError)?.errorDescription ?? error.localizedDescription)
        }
    }

    /// Resend only the model, confirmed. Returns nil on success.
    func confirmBotModel(_ name: String, pin: ProfileDescription.ModelPin) async -> String? {
        guard let connection else { return "Not connected." }
        do {
            let outcome = try await connection.configureProfile(
                name: name, changes: ProfileChanges(model: pin, confirmExpensiveModel: true))
            return outcome.applied[.model] == true ? nil : "The gateway didn't confirm the model change. Try again."
        } catch {
            return (error as? HermesError)?.errorDescription ?? error.localizedDescription
        }
    }

    private static func sectionName(_ section: ProfileConfigureOutcome.Section) -> String {
        switch section {
        case .soul: "Soul"
        case .description: "Description"
        case .model: "Model"
        case .skills: "Skills"
        case .toolsets: "Toolsets"
        case .mcpServers: "MCP servers"
        }
    }

    /// Create a bot from the New Bot quick path, the way hermes desktop does
    /// (#27 Phase 3): the profile id comes from the typed name
    /// (`BotCreation`), the profile clones `cloneFrom`'s config (or starts
    /// fresh when nil) and shares the launch profile's auth, and its SOUL
    /// carries the bot's identity. Then the look gets its title, the roster
    /// refreshes, and the new bot's Bot Chat opens with its
    /// self-introduction. Returns nil on success, else a user-facing failure
    /// message; nothing is created on a refusal.
    func createBot(
        name: String, title: String, description: String, cloneFrom: String? = "default",
        openIn navigation: WindowNavigation? = nil
    ) async -> String? {
        guard let connection else { return "Not connected." }
        let generation = connectGeneration
        let identity = BotCreation.identity(name: name, title: title)
        let slug = identity.slug
        guard BotCreation.isValidProfileID(slug) else {
            return "Give the bot a name with letters or numbers. It becomes the bot's profile id."
        }
        if bots.contains(where: { $0.name == slug }) {
            return "A bot with the profile id “\(slug)” already exists. Pick another name."
        }
        let mission = description.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            _ = try await connection.createProfile(
                name: slug,
                options: ProfileCreateOptions(
                    description: BotCreation.profileDescription(title: identity.title, description: mission),
                    cloneFrom: cloneFrom,
                    soul: BotCreation.soul(slug: slug, title: identity.title, description: mission),
                    shareAuth: true))
        } catch {
            return (error as? HermesError)?.errorDescription ?? error.localizedDescription
        }
        // The look, as the desktop writes it (`created` in epoch ms). Best
        // effort: the bot exists either way, and Edit Bot can set a title.
        var look: [String: JSONValue] = [
            "created": .number((Date().timeIntervalSince1970 * 1000).rounded())
        ]
        if !identity.title.isEmpty { look["title"] = .string(identity.title) }
        _ = try? await connection.configureBotMeta(
            name: slug, meta: .object(look), expectedRevision: nil)
        await loadBots(force: true)
        // The user moved to another server meanwhile: the bot exists on the
        // one that made it, but its chat must not open on this one (#95).
        guard generation == connectGeneration else { return nil }
        // The Bot Chat opens in the window that asked for the bot (#112).
        navigation?.route = .botChat(
            BotChatTarget(
                profile: slug,
                displayTitle: BotCreation.displayName(slug: slug, title: identity.title),
                storedID: nil,
                kickoff: true))
        return nil
    }

    /// A roster row's click target. The canonical chat's server-resolved
    /// live tip is read fresh from the row (never cached across opens);
    /// a bot with no canonical chat yet gets one created on open.
    func botChatTarget(for bot: BotSummary) -> BotChatTarget {
        BotChatTarget(
            profile: bot.name,
            displayTitle: bot.title,
            storedID: bot.canonicalSession?.resolvedID ?? bot.canonicalSession?.storedID)
    }

    /// The oldest backend Chat supports: prompts arrive as contract-7
    /// server requests, and the contract-6 prompt events aren't handled.
    static let contractRequirement = DesktopContractRequirement.serverRequests

    /// Warn when the backend is older than `contractRequirement`. A newer
    /// one is fine: later contracts only add opt-in features. The throwaway
    /// lazy session the probe needs lives in `probeDesktopContract()`, which
    /// guarantees the close (and retries it once) so a cancelled or failed
    /// probe can't leave a ghost session in the sidebar (issue #49).
    private func checkContractVersion() async {
        guard let connection, contractNotice == nil else { return }
        let generation = connectGeneration
        let contract: Int?
        do {
            contract = try await connection.probeDesktopContract()
        } catch {
            return
        }
        guard generation == connectGeneration else { return }  // not another server's verdict (#95)
        if let contract, case .older(let reported) = Self.contractRequirement.assess(contract) {
            contractNotice =
                "This server speaks desktop contract v\(reported); Mercury Chat needs v\(Self.contractRequirement.minimum) or newer. Approval, clarify, sudo and secret prompts won't appear until the backend is updated."
        }
        contractChecked = true
    }

    // MARK: Push

    /// A push tap for a route that can't open yet (cold launch, or mid-switch).
    private var pushNavigation = 0
    private var pendingPushRoute: PushTapRoute?

    /// Filled by a push tap for a server with no saved credentials; ConnectView consumes it.
    var connectPrefill: String?

    /// A push tap for another server while work would be lost: the UI asks first.
    struct PendingPushSwitch: Equatable {
        var route: PushTapRoute
        var fromName: String
        var toName: String
        /// False when the user picked the server in the app.
        var fromNotification = true
    }
    /// The window that asked for the switch; nil for a notification, which
    /// opens in the first one.
    @ObservationIgnored private weak var switchWindow: WindowNavigation?
    private(set) var pendingPushSwitch: PendingPushSwitch?

    /// A disabled server may still owe confirmation of a device removal.
    func syncPush(reconnected: Bool = false) async {
        guard let connection, let endpoint else { return }
        let choice = push.settings(for: endpoint.key)
        guard !choice.pendingRevocations.isEmpty || (choice.enabled && !profiles.isEmpty) else { return }
        await push.sync(server: connection.rest, profiles: profiles.map(\.name), reconnected: reconnected)
    }

    /// A running turn, a send, a draft or a failed message in any open chat,
    /// or a draft a closed one left, or a message it's still sending or
    /// couldn't send. A saved draft isn't at risk.
    var hasWorkAtRisk: Bool {
        voiceConversation != nil || !leavingChats.isEmpty || !unsentWork.isEmpty || drafts.contains(where: wouldLose) || openChats.contains {
            $0.store.running || $0.draft.map(wouldLose) == true
                || $0.submissionsInFlight > 0 || $0.unsentWork() != nil
        }
    }

    /// Foreground rule: hide a banner only when a window already shows that
    /// session on this server.
    func shouldPresentPush(_ route: PushTapRoute, appActive: Bool) -> Bool {
        guard appActive, let id = route.sessionID else { return true }
        if let key = route.serverKey, key != endpoint?.key { return true }
        if let host = voiceConversation, host.controller.storedSessionID == id,
            (host.profile ?? "default") == route.profile { return false }
        return !liveWindows.contains { window in
            guard case .session(let session)? = window.route else { return false }
            return session.storedID == id && (session.profile ?? "default") == route.profile
        }
    }

    func openPushRoute(_ route: PushTapRoute, in target: WindowNavigation? = nil) async {
        switchWindow = target
        pushNavigation += 1
        let navigation = pushNavigation
        let generation = connectGeneration
        pendingPushSwitch = nil
        pendingPushRoute = nil
        guard launchSettled else {
            pendingPushRoute = route
            return
        }
        if let key = route.serverKey, key != endpoint?.key {
            let toName = (try? ServerEndpoint.parse(key).endpoint).map(serverName) ?? key
            if hasWorkAtRisk {
                pendingPushSwitch = PendingPushSwitch(
                    route: route, fromName: endpoint.map(serverName) ?? "", toName: toName,
                    fromNotification: target == nil)
                return
            }
            await switchServer(for: route)
            return
        }
        guard connection != nil, !profiles.isEmpty else {
            pendingPushRoute = route
            return
        }
        if route.profile != selectedProfile, profiles.contains(where: { $0.name == route.profile }) {
            await selectProfile(route.profile)
        }
        guard navigation == pushNavigation, generation == connectGeneration,
            let id = route.sessionID, let window = target ?? liveWindows.first,
            let session = SessionSummary(
                json: .object(["session_id": .string(id), "profile": .string(route.profile)]))
        else { return }
        window.route = .session(session)
    }

    func confirmPushSwitch(_ pending: PendingPushSwitch) {
        guard pendingPushSwitch == pending else { return }
        pendingPushSwitch = nil
        let navigation = pushNavigation
        let generation = connectGeneration
        Task {
            guard navigation == pushNavigation, generation == connectGeneration else { return }
            await switchServer(for: pending.route)
        }
    }

    func cancelPushSwitch() {
        pendingPushSwitch = nil
    }

    private func switchServer(for route: PushTapRoute) async {
        guard let key = route.serverKey, let target = try? ServerEndpoint.parse(key).endpoint else { return }
        let tap = pushNavigation
        let generation = connectGeneration
        await VoiceMessageRecorder.Turn.shared.end()
        guard tap == pushNavigation, generation == connectGeneration else { return }
        guard let credentials = tokenStore.credentials(for: target) else {
            disconnect()
            connectPrefill = key
            return
        }
        let navigation = pushNavigation
        pendingPushRoute = route
        await openConnection(endpoint: target, credentials: credentials, saved: true)
        // Failed, or stopped at a sign-in / plaintext prompt: drop the tap so it
        // can't fire on some later, unrelated connection.
        if navigation == pushNavigation, connection == nil, pendingPushRoute == route { pendingPushRoute = nil }
    }

    /// Launch finished connecting. Connected: the profiles-loaded path opens a
    /// waiting tap (switching servers then if it names another). Not connected
    /// (no saved server, or the connect failed): a tap naming another server
    /// switches to it now; one for the failed or unknown server is dropped.
    private func settleLaunch() async {
        launchSettled = true
        guard connection == nil, let route = pendingPushRoute else { return }
        pendingPushRoute = nil
        if let key = route.serverKey, key != endpoint?.key {
            await switchServer(for: route)
        }
    }
}

/// One branch to make (Desktop "Branch in new chat"): of a whole chat when
/// `throughRowID` is nil. `replacesOpenChat` when the request came from the
/// window's open chat; the branch then opens in its place.
struct BranchRequest: Equatable, Sendable {
    var sessionID: String
    var throughRowID: Int?
    var profile: String?
    var replacesOpenChat: Bool
}

enum BranchOutcome: Equatable {
    case opened(String)
    case listed(String)
    case failed(String)
    /// A branch of the same chat was already running; nothing was sent.
    case ignored
}

/// A failed branch, for the Retry / Cancel alert.
struct BranchFailure: Identifiable {
    let id = UUID()
    var request: BranchRequest
    var message: String
}

/// One window's navigation (#112): which route its detail pane shows. Owned
/// by the scene's root view, so every window navigates independently; the
/// app-wide operations that must reach every window go through
/// `AppModel.register(_:)`.
@MainActor
@Observable
final class WindowNavigation {
    var route: AppModel.Route?
    /// Something another app shared, while this window asks where it goes.
    var shareOffer: ShareInbox.Share?
    /// The one going to the chat this window is opening.
    var incomingShare: IncomingShare?

    init(route: AppModel.Route? = nil) {
        self.route = route
    }
}

extension AppModel: VoiceCallCenterDelegate {
    func voiceCallEndedBySystem() { endVoice() }
    func voiceCallSetMuted(_ muted: Bool) { voiceConversation?.controller.setMuted(muted) }
    func voiceCallAudioSuspended() { voiceConversation?.controller.audioSuspended() }
    func voiceCallAudioResumed() { voiceConversation?.controller.audioResumed() }
}
