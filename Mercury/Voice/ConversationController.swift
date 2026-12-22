import Foundation
import MercuryKit
import Observation
import MercuryVoiceEngine

#if os(iOS) || os(visionOS)
    import AVFoundation
    import CallKit
    import UIKit
#endif

/// Glue for one voice conversation: owns the session, routes gateway events
/// into the turn tracker, drives the voice engine, and surfaces
/// approval/clarify prompts to the UI.
@MainActor
@Observable
final class ConversationController {
    enum Mode {
        case create(cwd: String?, title: String?)
        case resume(storedID: String)
    }

    /// The hardware-facing engine inputs, grouped behind one seam so an
    /// app-level test can drive the real `begin()` — session open, the
    /// torn-down interleaving, and `startVoiceLoop` itself — without arming
    /// the microphone (issue #77). Production passes nil and gets
    /// `liveAudioStack()`, which is the construction `startVoiceLoop` used
    /// inline before; the engine, its callbacks and its clock are the same on
    /// both paths.
    struct AudioStack {
        var recorder: any VoiceRecording
        var bargeMonitor: any BargeMonitoring
        var transcriber: any Transcribing
        var microphone: any MicrophoneAuthorizing
    }

    // MARK: Published state

    private(set) var voiceState = ConversationUIState()
    private(set) var sessionTitle: String?
    private(set) var profileName: String?
    private(set) var projectName: String?
    private(set) var assistantCaption: String = ""
    private(set) var toolTicker: String?
    private(set) var micLevel: Double = 0
    private(set) var setupError: String? {
        didSet {
            if let setupError, setupError != oldValue { onSetupError?(setupError) }
        }
    }
    private(set) var notice: String?
    private(set) var connectionHealthy = true
    /// Latest usage snapshot: live `session.usage` ticks mid-turn, settled by
    /// the authoritative `message.complete` usage. nil until the first turn
    /// reports, or when the backend doesn't report usage at all.
    private(set) var usage: SessionUsage?
    // Every sheet write retires its previous notice, including UI dismissal,
    // confirmed responses and authoritative reconnect reads. Cancellation is
    // synchronous and scoped to that notice, not the shared speech output.
    var approval: ApprovalRequest? {
        willSet {
            guard !stampingApprovalInPlace else { return }
            approvalAnnouncement?.cancel()
        }
        didSet { reportFrontPrompt() }
    }
    /// True only while `present(approval:)` stamps an srq id onto the sheet
    /// already on screen (issue #125). That write is the *same* prompt, so
    /// the notice announcing it must survive it — cancelling would leave
    /// the prompt unannounced when the upgrade lands before it is spoken.
    private var stampingApprovalInPlace = false
    var clarify: ClarifyRequest? {
        willSet {
            guard !mergingClarifyLocksInPlace else { return }
            clarifyAnnouncement?.cancel()
        }
        didSet { reportFrontPrompt() }
    }
    /// True only while `present(clarify:)` merges newly locked batch answers
    /// into the sheet already on screen — the same prompt, so its notice
    /// must survive, as with `stampingApprovalInPlace` (PR #126 review).
    private var mergingClarifyLocksInPlace = false
    /// Sudo and secret requests waiting for the user's value, oldest first;
    /// the sheet shows the first. A change of the front request retires its
    /// notice and announces the next one.
    private(set) var credentialPrompts: [CredentialPrompt] = [] {
        didSet {
            reportFrontPrompt()
            guard oldValue.first?.id != credentialPrompts.first?.id else { return }
            if let next = credentialPrompts.first {
                announce(.credential(id: next.id, text: next.spokenNotice))
            } else {
                credentialAnnouncement?.cancel()
            }
        }
    }
    var currentCredentialPrompt: CredentialPrompt? { credentialPrompts.first }
    /// True while any prompt sheet holds the voice loop paused.
    private var hasPrompt: Bool { approval != nil || clarify != nil || !credentialPrompts.isEmpty }
    /// An approval, clarify or credential prompt is waiting on the user:
    /// what the background bar shows instead of its usual status.
    var needsInput: Bool { hasPrompt }
    /// Ends the conversation view when the user speaks a stop word.
    var didEndByStopWord = false
    /// Set by the host (`AppModel`): the user spoke a stop word. The
    /// conversation screen may not be showing (Voice tab, spec §1), so the
    /// host ends the conversation from here rather than from the view.
    @ObservationIgnored var onStopWord: (() -> Void)?
    /// The last prompt was admitted behind another turn in this session (a
    /// text window, a bot, the CLI): `queued` on a session authority,
    /// `forwarded` on the legacy wire. Not a failure — it runs once that turn
    /// ends. Clears at our own turn's `message.start` (see
    /// `TurnAttribution`), on a failed submit and on teardown; a reconnect
    /// re-derives it (spec "Revision: authority wire"). Stored, so views
    /// observing it change only on transitions, not per turn event.
    private(set) var isWaitingForTurn = false
    /// Which turn events on this runtime are this conversation's own. Not
    /// observed: `classify` mutates it on every turn event. What the views
    /// and the engine read is mirrored on each change.
    @ObservationIgnored private var turnAttribution = TurnAttribution() {
        didSet { mirrorTurnAttribution() }
    }

    private func mirrorTurnAttribution() {
        let waiting = turnAttribution.isWaiting
        if isWaitingForTurn != waiting { isWaitingForTurn = waiting }
        sessionBox.setBargeGate(
            mayArm: !waiting, mayInterrupt: turnAttribution.mayInterrupt)
    }

    // MARK: Shared-session coordination (Chat #112, spec §2)

    /// The runtime session this conversation holds — what `session.close`
    /// and server-request settlement are keyed by.
    var runtimeID: String? { sessionBox.runtimeID }
    /// The stored session a resume was asked for — set before the RPC goes
    /// out, so a conversation still opening a session already claims it.
    @ObservationIgnored private var requestedStoredID: String?

    /// What this conversation holds or is opening, in Chat's terms, so
    /// chats and voice never close a runtime the other holds.
    var sessionClaims: Set<ChatController.SessionClaim> {
        var claims: Set<ChatController.SessionClaim> = []
        if let runtimeID = sessionBox.runtimeID { claims.insert(.runtime(runtimeID)) }
        if let storedID = sessionBox.storedID { claims.insert(.stored(storedID)) }
        if let requestedStoredID { claims.insert(.stored(requestedStoredID)) }
        return claims
    }

    /// Set by the host: whether an open chat holds or is opening any of
    /// these claims. `session.close` has no viewer check server-side, so
    /// closing a shared runtime would kill that chat's live session.
    @ObservationIgnored var isHeldElsewhere: ((Set<ChatController.SessionClaim>) -> Bool)?
    /// Set by the host: this conversation settled server request
    /// `requestID` on runtime `runtimeID`. Answering emits nothing on the
    /// wire, so the chats on that runtime are told here.
    @ObservationIgnored var serverRequestSettled: ((_ requestID: String, _ runtimeID: String) -> Void)?

    // Dev screen transcript (text path).
    struct DevMessage: Identifiable {
        let id = UUID()
        var role: String
        var text: String
    }
    private(set) var devMessages: [DevMessage] = []
    var textDraft = ""
    private(set) var pendingText: String?
    private(set) var failedText: String?
    /// The submission id `failedText` went out with: an explicit retry of
    /// that text reuses it (the owner admits an id once).
    @ObservationIgnored private var failedSubmissionID: String?
    private(set) var textSubmissionError: String?
    private(set) var textSubmissionTask: Task<Void, Never>?

    // MARK: Wiring

    private let connection: HermesConnection
    /// Session RPCs, seamed for the reconnect-ordering tests. Defaults to
    /// `connection`; nothing else about the connection is abstracted.
    private let sessionService: any SessionServicing
    /// Replaces the microphone/transcription half of the engine under test.
    /// nil in production: `startVoiceLoop` builds the live stack.
    private let audio: AudioStack?
    private let profile: String?
    /// Names this controller's claim on the server-side TTS model
    /// (`POST /api/audio/tts-lease`, issue #125). Minted once per
    /// controller — NOT a fixed shared name — because upstream keys leases
    /// by name only: a shared name would let one device's release drop
    /// another's warm-up.
    private let ttsLeaseName = "mercury:conversation:\(UUID().uuidString)"
    /// This controller's claim on the backend's local STT model
    /// (`POST /api/audio/stt-lease`, issue #146), per controller for the same
    /// reason. `RestTranscriber` acquires it at every listen start; the
    /// release in `closeSessionIfOpen` is unordered against a late acquire
    /// on purpose — releasing never unloads the model (only the holder count
    /// moves), so a lost race costs nothing and close never waits on a
    /// minutes-long cold load.
    let sttLeaseName = "mercury:voice-input:\(UUID().uuidString)"
    /// Fire-and-forget handle for the acquire kicked off in `openSession`.
    /// `closeSessionIfOpen` consumes this (sets it nil) so the release task
    /// it spawns can await this exact acquire before sending `active:
    /// false` — the acquire is slow by design (the backend preloads the TTS
    /// model off-loop, which can take seconds), so ordering the release
    /// after it must never block teardown/close itself. Also joined by
    /// `diagnosticAwaitTTSLeaseAcquire()` in tests.
    private var ttsLeaseAcquireTask: Task<Void, Never>?
    /// Fire-and-forget handle for the release spawned by
    /// `closeSessionIfOpen`; joined only by
    /// `diagnosticAwaitTTSLeaseRelease()` in tests.
    private var ttsLeaseReleaseTask: Task<Void, Never>?
    /// The STT release spawned by `closeSessionIfOpen`; joined only by
    /// `diagnosticAwaitSTTLeaseRelease()` in tests.
    private var sttLeaseReleaseTask: Task<Void, Never>?

    private let tracker: AgentTurnTracker
    private var engine: ConversationEngine<ContinuousClock>?
    private let speech: any SpeechPlaying
    private let voiceStore: VoiceConfigStore
    private let capture: AudioCaptureService
    private let cues = ConversationCuePlayer()
    private var stateTask: Task<Void, Never>?

    #if os(iOS) || os(visionOS)
        // Background-audio lifecycle (issue #31). The keepalive stream pins
        // the capture engine on for the whole conversation, so iOS never
        // sees a stopped-audio gap to suspend into, and audio only ever
        // CONTINUES in the background (allowed) rather than STARTING
        // (refused). Recorder/monitor consumers still decide what is heard.
        private var keepaliveStreamID: UUID?
        private var keepaliveDrain: Task<Void, Never>?
        private var interruptionObserver: (any NSObjectProtocol)?
        /// Observation-only CallKit: a phone call's interruption `.ended` is
        /// often never delivered, but CXCallObserver reports the call ending
        /// reliably — that's the auto-resume trigger.
        private var callObserver: CXCallObserver?
        private var callObserverDelegate: CallEndWatcher?
        /// True between an interruption's begin and end notifications.
        private(set) var audioInterrupted = false
    #endif

    /// Runtime session id lives in a box the tracker's submit closure reads,
    /// so a reconnect-resume transparently re-routes prompts.
    private let sessionBox = SessionBox()

    final class SessionBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _runtimeID: String?
        private var _storedID: String?
        private var _recover: (@Sendable (_ reResume: Bool) async -> Bool)?
        private var _receipt: (@Sendable (_ receipt: PromptSubmission?) async -> Void)?
        private var _offeredSubmission: (text: String, id: String)?
        private var _submitsInFlight = 0
        private var _bargeMayArm = true
        private var _mayInterrupt = true
        private var _interruptDropped = false

        var runtimeID: String? {
            get {
                lock.lock()
                defer { lock.unlock() }
                return _runtimeID
            }
            set {
                lock.lock()
                _runtimeID = newValue
                lock.unlock()
            }
        }

        var storedID: String? {
            get {
                lock.lock()
                defer { lock.unlock() }
                return _storedID
            }
            set {
                lock.lock()
                _storedID = newValue
                lock.unlock()
            }
        }

        /// The controller's reattach-refusal recovery (issue #125), set once
        /// in init; the tracker's submit closure cannot capture self.
        var recover: (@Sendable (_ reResume: Bool) async -> Bool)? {
            get { lock.withLock { _recover } }
            set { lock.withLock { _recover = newValue } }
        }

        /// Hands each submit's outcome back to the controller: the receipt,
        /// or nil when the submit threw. Set once in init, like `recover`.
        var receipt: (@Sendable (_ receipt: PromptSubmission?) async -> Void)? {
            get { lock.withLock { _receipt } }
            set { lock.withLock { _receipt = newValue } }
        }

        /// The submission id an explicit retry of `text` must reuse; taken
        /// by the next submit of exactly that text.
        func offerSubmissionID(_ id: String, for text: String) {
            lock.withLock { _offeredSubmission = (text, id) }
        }

        func takeSubmissionID(for text: String) -> String? {
            lock.withLock {
                guard let offered = _offeredSubmission, offered.text == text else { return nil }
                _offeredSubmission = nil
                return offered.id
            }
        }

        /// prompt.submit calls (including a reattach retry) not yet returned.
        /// A reconnect reset must not clear `busy` under one (issue #125).
        var submitsInFlight: Int { lock.withLock { _submitsInFlight } }
        func beginSubmit() { lock.withLock { _submitsInFlight += 1 } }
        func endSubmit() { lock.withLock { _submitsInFlight -= 1 } }

        /// Barge-in may cut short only a turn that is ours (final review
        /// item 1). Mirrored from `TurnAttribution` on the main actor; read
        /// by the engine's `bargeInEnabled` and the tracker's closures.
        func setBargeGate(mayArm: Bool, mayInterrupt: Bool) {
            lock.withLock {
                _bargeMayArm = mayArm
                _mayInterrupt = mayInterrupt
            }
        }

        /// Waiting behind another turn: the engine must not arm barge-in,
        /// since the tracker's busy turn is not ours to interrupt.
        var bargeMayArm: Bool { lock.withLock { _bargeMayArm } }

        /// Whether the engine's interrupt may go out. A dropped one is
        /// remembered so the barge capture's submit is not sent as an
        /// interruption of a turn nobody interrupted.
        func admitInterrupt() -> Bool {
            lock.withLock {
                _interruptDropped = !_mayInterrupt
                return _mayInterrupt
            }
        }

        func takeInterruptDropped() -> Bool {
            lock.withLock {
                defer { _interruptDropped = false }
                return _interruptDropped
            }
        }
    }

    /// MainActor admits both events and resets to this one FIFO. A direct
    /// tracker reset would overtake old deltas still buffered in the stream.
    private var trackerEventContinuation: AsyncStream<TrackerInput>.Continuation?
    private var trackerEventPump: Task<Void, Never>?
    private enum TrackerInput: Sendable {
        case event(GatewayEvent)
        case reset(busy: Bool, id: UUID)
    }

    /// Owns reset acknowledgements independently of the pump's buffered inputs.
    /// Removal under the lock makes completion/cancellation/retirement single-shot.
    private final class TrackerResets: @unchecked Sendable {
        private let lock = NSLock()
        private var pending: [UUID: AsyncStream<Bool>.Continuation] = [:]
        private var retired = false

        func register(_ id: UUID) -> AsyncStream<Bool> {
            let pair = AsyncStream.makeStream(of: Bool.self)
            lock.lock()
            if retired { pair.continuation.finish() } else { pending[id] = pair.continuation }
            lock.unlock()
            return pair.stream
        }

        func complete(_ id: UUID, applied: Bool) {
            lock.lock()
            let continuation = pending.removeValue(forKey: id)
            lock.unlock()
            if applied { continuation?.yield(true) }
            continuation?.finish()
        }

        var count: Int { lock.withLock { pending.count } }

        func retire() {
            lock.lock()
            retired = true
            let continuations = Array(pending.values)
            pending.removeAll()
            lock.unlock()
            for continuation in continuations { continuation.finish() }
        }
    }

    private let trackerResets = TrackerResets()
    private let trackerResetRequested: (@MainActor @Sendable () -> Void)?
    private let trackerPumpWillJoin: (@MainActor @Sendable () -> Void)?
    /// Backoff before a reattach-refusal retry; seamed so tests don't wait.
    private let retryDelay: @Sendable (Duration) async throws -> Void
    /// Test hook: a 4007 recovery is about to await a reconnect resume;
    /// true when it joins one already in flight rather than starting its own.
    private let reattachRecoveryWillResume: (@MainActor @Sendable (Bool) -> Void)?
    /// The user's barge-in setting; seamed so a test does not depend on the
    /// host app's stored preference.
    private let bargeInPreference: @Sendable () -> Bool

    init(
        connection: HermesConnection,
        profile: String?,
        sessionService: (any SessionServicing)? = nil,
        speech: (any SpeechPlaying)? = nil,
        audio: AudioStack? = nil,
        capture: AudioCaptureService? = nil,
        beforeTrackerEvent: (@Sendable (GatewayEvent) async -> Void)? = nil,
        trackerResetRequested: (@MainActor @Sendable () -> Void)? = nil,
        trackerPumpWillJoin: (@MainActor @Sendable () -> Void)? = nil,
        submitPrompt: (
            @Sendable (
                _ sessionID: String, _ text: String, _ interrupted: Bool, _ submissionID: String
            ) async throws -> PromptSubmission
        )? = nil,
        retryDelay: (@Sendable (Duration) async throws -> Void)? = nil,
        reattachRecoveryWillResume: (@MainActor @Sendable (Bool) -> Void)? = nil,
        interruptSession: (@Sendable (_ sessionID: String) async throws -> Void)? = nil,
        bargeInEnabled: (@Sendable () -> Bool)? = nil
    ) {
        self.connection = connection
        self.sessionService = sessionService ?? connection
        self.audio = audio
        self.trackerResetRequested = trackerResetRequested
        self.trackerPumpWillJoin = trackerPumpWillJoin
        self.retryDelay = retryDelay ?? { try await Task.sleep(for: $0) }
        self.reattachRecoveryWillResume = reattachRecoveryWillResume
        self.bargeInPreference = bargeInEnabled ?? { BargeInPreference.isEnabled }
        self.capture = capture ?? .shared
        self.profile = profile
        self.profileName = profile
        // One client-direct voice-config cache per conversation: STT and TTS
        // share the fetch, and its keys die with the controller (memory only).
        let voiceStore = VoiceConfigStore(rest: connection.rest, profile: profile)
        self.voiceStore = voiceStore
        self.speech =
            speech
            ?? HermesSpeechOutput(
                rest: connection.rest, profile: profile, voiceConfig: voiceStore)

        let box = sessionBox
        self.tracker = AgentTurnTracker(
            submit: { text, interrupted in
                box.beginSubmit()
                defer { box.endSubmit() }
                // One id per user send, shared by its reattach retry and by
                // an explicit retry of the same failed text: a session
                // authority admits a submission id once.
                let submissionID =
                    box.takeSubmissionID(for: text) ?? UUID().uuidString.lowercased()
                // A barge whose interrupt was dropped (the running turn was
                // another app's) interrupted nothing: say so on the wire.
                let interrupted = interrupted && !box.takeInterruptDropped()
                @Sendable func send() async throws -> PromptSubmission {
                    guard let sid = box.runtimeID else { throw HermesError.notConnected }
                    if let submitPrompt {
                        return try await submitPrompt(sid, text, interrupted, submissionID)
                    }
                    return try await connection.submit(
                        sessionID: sid, text: text, interrupted: interrupted,
                        voiceTurn: true, submissionID: submissionID)
                }
                let receipt: PromptSubmission
                do {
                    do {
                        receipt = try await send()
                    } catch let error as HermesError
                        where error.isSessionNotLive || error.isInterruptSettling
                    {
                        // Reattach refusals (issue #125) come before the gateway
                        // accepts the prompt, so exactly one resubmit cannot
                        // duplicate the turn. A second refusal surfaces as-is.
                        guard await box.recover?(error.isSessionNotLive) == true else {
                            throw error
                        }
                        receipt = try await send()
                    }
                } catch {
                    await box.receipt?(nil)
                    throw error
                }
                await box.receipt?(receipt)
            },
            interrupt: {
                // Never stop a turn that isn't ours (final review item 1).
                guard box.admitInterrupt(), let sid = box.runtimeID else { return }
                if let interruptSession {
                    try? await interruptSession(sid)
                    return
                }
                try? await connection.interruptSession(sessionID: sid)
            })

        box.recover = { [weak self] reResume in
            await self?.recoverRefusedSubmit(reResume: reResume) ?? false
        }
        box.receipt = { [weak self] receipt in
            await self?.noteSubmitReceipt(receipt)
        }

        let (stream, continuation) = AsyncStream.makeStream(of: TrackerInput.self)
        trackerEventContinuation = continuation
        let tracker = self.tracker
        let resets = trackerResets
        trackerEventPump = Task.detached {
            defer { resets.retire() }
            for await input in stream {
                guard !Task.isCancelled else { break }
                switch input {
                case .event(let event):
                    if let beforeTrackerEvent { await beforeTrackerEvent(event) }
                    guard !Task.isCancelled else { break }
                    await tracker.handle(event: event)
                case .reset(let busy, let id):
                    await tracker.reset(busy: busy)
                    resets.complete(id, applied: !Task.isCancelled)
                }
            }
        }
    }

    /// Diagnostic only: drain the finite input and join the actual detached
    /// pump without cancelling buffered events. Not used by live lifecycle.
    func diagnosticFinishTrackerEvents() async {
        trackerEventContinuation?.finish()
        await trackerEventPump?.value
    }

    var diagnosticPendingTrackerResets: Int { trackerResets.count }

    func diagnosticCancelTrackerEvents() {
        trackerEventPump?.cancel()
    }

    /// Diagnostic only: join the fire-and-forget TTS-lease acquire kicked
    /// off by `openSession`, so a test can assert on it deterministically
    /// instead of racing the detached task.
    func diagnosticAwaitTTSLeaseAcquire() async {
        await ttsLeaseAcquireTask?.value
    }

    /// Diagnostic only: join the fire-and-forget TTS-lease release spawned
    /// by `closeSessionIfOpen`.
    func diagnosticAwaitTTSLeaseRelease() async {
        await ttsLeaseReleaseTask?.value
    }

    /// Diagnostic only: join the STT-lease release.
    func diagnosticAwaitSTTLeaseRelease() async {
        await sttLeaseReleaseTask?.value
    }

    /// Read the same actor that the real voice engine uses, without starting
    /// that engine or installing any process-global audio handlers.
    func diagnosticTrackerState() async -> (text: String, busy: Bool, pendingText: String?) {
        let text = await tracker.visibleAssistantText
        let busy = await tracker.isBusy
        let pendingText = await tracker.pendingSpeech()?.text
        return (text, busy, pendingText)
    }

    /// Enqueue on MainActor with live events; success means the pump applied
    /// the reset, not merely admitted it. Internal for deterministic lifecycle tests.
    /// Cancelling a waiter does not retract its already-admitted reset: it
    /// remains a FIFO boundary for live events drained behind it. Retirement
    /// instead cancels the whole pump and resolves every outstanding waiter.
    func resetTracker(busy: Bool) async -> Bool {
        guard !isTornDown, !Task.isCancelled else { return false }
        // A new session identity (fresh conversation or reconnect resume)
        // starts with no subagents running, whatever the old runtime last
        // reported — otherwise a dropped subagent.complete would leak a
        // stuck "Delegating: …" ticker across the reset.
        runningSubagents.removeAll()
        let id = UUID()
        let resets = trackerResets
        let completion = resets.register(id)
        switch trackerEventContinuation?.yield(.reset(busy: busy, id: id)) {
        case .enqueued: break
        default: resets.complete(id, applied: false)
        }
        trackerResetRequested?()
        return await withTaskCancellationHandler {
            for await applied in completion {
                return applied && !Task.isCancelled && !isTornDown
            }
            return false
        } onCancel: {
            resets.complete(id, applied: false)
        }
    }

    // MARK: Lifecycle

    /// True once this controller has been dropped. begin() re-checks it after
    /// every suspension point: the conversation can be ended (issue #38) or
    /// superseded by a newer launch (issue #77) while session opening is
    /// still in flight, and nothing may start after that — the drop happened
    /// against a controller with no engine or session yet, so a resumed
    /// begin() would otherwise arm the mic and hold a backend session that
    /// nobody can reach anymore.
    private var isTornDown = false

    /// Drop this controller *synchronously*, without waiting for the async
    /// teardown below. `AppModel` calls this the moment a newer launch (or
    /// the end button) takes ownership, so a `begin()` suspended inside
    /// `session.create`/`session.resume` bails at its next resume rather than
    /// opening its engine — the flag has to be set before the caller's first
    /// await, which a `Task { await teardown() }` cannot promise. Every
    /// caller still follows with `teardown()` to end the engine and close the
    /// session (issue #77).
    func supersede() {
        isTornDown = true
        turnAttribution = TurnAttribution()
        trackerResets.retire()
        trackerEventContinuation?.finish()
        trackerEventPump?.cancel()
        pendingText = nil
        textSubmissionTask?.cancel()
        approvalAnnouncement?.cancel()
        clarifyAnnouncement?.cancel()
        credentialAnnouncement?.cancel()
    }

    func begin(mode: Mode) async {
        do {
            try await openSession(mode: mode)
        } catch {
            guard !isTornDown, !Task.isCancelled else { return }
            setupError = (error as? HermesError)?.errorDescription ?? error.localizedDescription
            return
        }
        guard !isTornDown else {
            // Torn down while the open was in flight: teardown couldn't see
            // the session (the handle didn't exist yet), so close it here.
            await closeSessionIfOpen()
            return
        }
        await startVoiceLoop()
    }

    func openSession(mode: Mode) async throws {
        let handle: SessionHandle
        switch mode {
        case .create(let cwd, let title):
            handle = try await sessionService.createSession(
                cwd: cwd, profile: profile, title: title)
        case .resume(let storedID):
            requestedStoredID = storedID
            do {
                handle = try await sessionService.resumeSession(storedID: storedID, profile: profile)
            } catch {
                // Nothing was opened: stop claiming the session.
                requestedStoredID = nil
                throw error
            }
        }
        sessionBox.runtimeID = handle.runtimeID
        sessionBox.storedID = handle.storedID
        if case .create = mode { noteSessionActivity() } else { noteStoredIDChanged() }
        // Acquire the TTS lease as the conversation starts. Fire-and-forget:
        // warm-up is a nicety the backend reports failures for in its own
        // body (never an HTTP error), and it must never delay `begin()`
        // reaching `startVoiceLoop()` — i.e. never delay listening.
        let leaseService = sessionService
        let leaseName = ttsLeaseName
        let leaseProfile = profile
        ttsLeaseAcquireTask = Task {
            await leaseService.ttsLease(leaseName, active: true, profile: leaseProfile)
        }
        sessionTitle = handle.title?.isEmpty == false ? handle.title : nil
        projectName = handle.project
        if let contract = handle.desktopContract,
            case .older = DesktopContractRequirement.serverRequests.assess(contract)
        {
            setNotice(
                "This Hermes backend is older than the app was built for (contract \(contract) < \(DesktopContractRequirement.serverRequests.minimum)); some features may misbehave."
            )
        }
        let running = handle.raw["running"]?.truthy ?? false
        usage = nil  // new session identity; the first turn re-reports
        lastSeenSeq = nil
        replayEpoch = await sessionService.replayEpoch
        // On an authority a turn already running is another app's: idle
        // voice neither hears it nor waits on it (spec "Revision: authority
        // wire"). The legacy wire follows it as before.
        let authority = await sessionService.isSessionAuthority
        turnAttribution.noteSessionOpened(authority: authority)
        guard await resetTracker(busy: running && !authority) else {
            await closeSessionIfOpen()
            throw CancellationError()
        }
        // A resumed live session can be parked on a prompt that was emitted
        // while no client was attached; replay it. Nothing to clear on a
        // fresh controller.
        adoptPendingPrompts(from: handle, clearStale: false)
        noteHydration(from: handle)
    }

    /// A deferred cold resume answers immediately with `hydrating: true` and
    /// loads the transcript in a background worker. The voice loop is usable
    /// right away (the first prompt.submit waits server-side), but a slow
    /// hydration should be visible; the resume_progress events clear or fail
    /// it.
    private static let hydrationNotice = "Loading session history…"
    private static let compactingTicker = "Compacting context…"

    private func noteHydration(from handle: SessionHandle) {
        if handle.raw["hydrating"]?.truthy == true {
            setNotice(Self.hydrationNotice)
        }
    }

    // MARK: Shared capture level meter

    /// The controller that currently owns the shared mic-level meter.
    ///
    /// `AudioCaptureService.shared.setLevelHandler` is process-global and
    /// last-writer-wins, and a superseded controller's `teardown()` is
    /// asynchronous — so an unconditional clear there can in principle land
    /// after the replacement has already installed its handler and leave the
    /// live conversation's meter dead. The launch path happens to enqueue the
    /// outgoing teardown before the replacement can install, but that is
    /// scheduler behaviour, not a contract, so ownership is checked rather
    /// than assumed (issue #77).
    ///
    /// One isolation boundary: this static and both operations below are
    /// main-actor state on a `@MainActor` type, and every install and clear in
    /// the app goes through them, so no ordering between two teardowns can
    /// take the meter from its owner.
    ///
    /// Weak: the owner is always the controller `AppModel.conversation` holds,
    /// and that is only released after a teardown which clears this, so it does
    /// not dangle in practice — weak just guarantees the static can never keep
    /// a dead controller alive.
    private(set) static weak var levelMeterOwner: ConversationController?

    private func takeLevelMeter() {
        Self.levelMeterOwner = self
        capture.setLevelHandler { [weak self] level in
            Task { @MainActor in self?.micLevel = level }
        }
    }

    /// Clear the shared meter only while this controller still owns it. A
    /// superseded controller reaching here after the replacement installed
    /// must leave the replacement's handler alone.
    private func releaseLevelMeterIfOwned() {
        guard Self.levelMeterOwner === self else { return }
        Self.levelMeterOwner = nil
        capture.setLevelHandler(nil)
    }

    /// The production audio stack: the shared capture service's recorder and
    /// barge monitor, REST transcription, and the system permission.
    private func liveAudioStack() -> AudioStack {
        AudioStack(
            recorder: MicRecorder(capture: capture),
            bargeMonitor: BargeInMonitor(capture: capture),
            transcriber: RestTranscriber(
                rest: connection.rest, profile: profile, voiceConfig: voiceStore,
                sttLease: sttLeaseName, liveCapture: capture),
            microphone: SystemMicrophoneAuthorization())
    }

    private func startVoiceLoop() async {
        let audio = self.audio ?? liveAudioStack()
        let engine = ConversationEngine(
            recorder: audio.recorder,
            bargeMonitor: audio.bargeMonitor,
            transcriber: audio.transcriber,
            speech: speech,
            agent: tracker,
            microphone: audio.microphone,
            callbacks: ConversationCallbacks(
                onStopWord: { [weak self] in
                    Task { @MainActor in
                        guard let self else { return }
                        self.didEndByStopWord = true
                        // A superseded controller's late stop word must not
                        // end whatever conversation replaced it.
                        guard !self.isTornDown else { return }
                        self.onStopWord?()
                    }
                },
                onFatalError: { [weak self] message in
                    Task { @MainActor in self?.setupError = message }
                },
                onNotice: { [weak self] message in
                    Task { @MainActor in self?.setNotice(message) }
                },
                onTurnCaptured: { [cues] in cues.playTurnCaptured() },
                onThinkingTick: { [cues] in cues.playThinkingTick() },
                micFailureIsFatal: { @MainActor [weak self] in
                    // Background / interruption refusals are transient
                    // (issue #31); real device or permission problems in the
                    // foreground stay fatal.
                    #if os(iOS) || os(visionOS)
                        guard let self else { return true }
                        if self.audioInterrupted { return false }
                        if UIApplication.shared.applicationState != .active { return false }
                    #endif
                    return true
                },
                spokenSubmitFailure: AgentErrorCopy.spokenSubmitFailure,
                bargeInEnabled: { [bargeInPreference, sessionBox] in
                    // Not while waiting behind another app's turn: the
                    // tracker is busy with our gate, not with a turn of ours.
                    bargeInPreference() && sessionBox.bargeMayArm
                }),
            clock: ContinuousClock())
        self.engine = engine

        await tracker.setOnChange { [weak self] in
            Task { await self?.agentChanged() }
        }
        // Teardown may have interleaved during the hop above; it already
        // ended the (never-started) engine and closed the session — bail
        // before arming handlers, keepalive, or the mic.
        guard !isTornDown else { return }

        stateTask = Task { [weak self] in
            for await state in await engine.uiStates() {
                guard let self else { return }
                let wasMuted = self.voiceState.muted
                self.voiceState = state
                if state.muted != wasMuted {
                    #if os(iOS) || os(visionOS)
                        self.applyMuteToCapture(muted: state.muted)
                    #endif
                    self.onMuteChanged?(state.muted)
                }
            }
        }
        takeLevelMeter()
        // A CallKit call's audio session must be active before the mic arms
        // (sub-project 3); the host's hook returns at once without a call.
        if let audioReady {
            await audioReady()
            guard !isTornDown else { return }
        }
        #if os(iOS) || os(visionOS)
            startAudioKeepalive()
            observeAudioInterruptions()
        #endif

        // A prompt replayed from the resume payload arrived before the engine
        // existed, so present() couldn't pause it — park the loop before the
        // mic ever arms; answering the prompt unpauses via resumeIfUnprompted.
        if hasPrompt {
            await engine.setPaused(true)
        }
        await engine.start()
    }

    func teardown() async {
        onFrontPromptChanged = nil
        supersede()
        stateTask?.cancel()
        muteTask?.cancel()
        muteTask = nil
        approvalAnnouncement?.cancel()
        clarifyAnnouncement?.cancel()
        credentialAnnouncement?.cancel()
        releaseLevelMeterIfOwned()
        #if os(iOS) || os(visionOS)
            stopAudioKeepalive()
            if let interruptionObserver {
                NotificationCenter.default.removeObserver(interruptionObserver)
                self.interruptionObserver = nil
            }
            callObserver?.setDelegate(nil, queue: nil)
            callObserver = nil
            callObserverDelegate = nil
        #endif
        await tracker.setOnChange(nil)
        if let engine { await engine.end() }
        await closeSessionIfOpen()
        trackerPumpWillJoin?()
        await trackerEventPump?.value
    }

    /// Consumes the runtime session id so teardown and a torn-down begin()
    /// can both call this without double-closing.
    private func closeSessionIfOpen() async {
        guard let sid = sessionBox.runtimeID else { return }
        // Read before the runtime is consumed: it is one of the claims.
        let claims = sessionClaims
        sessionBox.runtimeID = nil
        // Paired with the acquire in `openSession`: this guard only passes
        // once per session, so the release below fires exactly once per
        // acquire.
        releaseTTSLease()
        releaseSTTLease()
        // A text chat on the same session keeps its runtime: release only
        // this conversation's leases (spec §2).
        guard isHeldElsewhere?(claims) != true else { return }
        await sessionService.closeSession(sessionID: sid)
    }

    /// A chat on this runtime answered server request `requestID`: drop the
    /// matching prompt here too, through the normal event path so a pending
    /// resume snapshot can't resurrect it afterwards — the same contract as
    /// `ChatController.withdrawSettledRequest`.
    func withdrawSettledRequest(_ requestID: String) {
        handle(
            event: GatewayEvent(
                type: GatewayEvent.Kind.requestCancel, sessionID: sessionBox.runtimeID,
                payload: ["id": .string(requestID), "reason": "answered"]))
    }

    /// Spawns the release (`active: false`) as its own fire-and-forget task
    /// that first awaits the stored acquire task, then sends the release —
    /// never the other way around, and never awaited here. The acquire can
    /// take seconds (the backend preloads the TTS model off-loop), so
    /// close/teardown must complete without waiting on it; ordering the
    /// release after it, off this call's critical path, is what stops a
    /// short conversation's release racing ahead of its acquire and leaving
    /// this controller's uniquely-named lease held forever.
    private func releaseTTSLease() {
        let acquireTask = ttsLeaseAcquireTask
        ttsLeaseAcquireTask = nil
        let leaseService = sessionService
        let leaseName = ttsLeaseName
        let leaseProfile = profile
        ttsLeaseReleaseTask = Task {
            _ = await acquireTask?.value
            await leaseService.ttsLease(leaseName, active: false, profile: leaseProfile)
        }
    }

    /// Fire-and-forget like the TTS release; upstream treats releasing a
    /// never-acquired lease as a no-op, so this is unconditional.
    private func releaseSTTLease() {
        let leaseService = sessionService
        let leaseName = sttLeaseName
        let leaseProfile = profile
        sttLeaseReleaseTask = Task {
            await leaseService.sttLease(leaseName, active: false, profile: leaseProfile)
        }
    }

    /// AppModel forwards scene-active. Foregrounding is authoritative: an
    /// interruption's `.ended` notification is NOT guaranteed (a phone call
    /// can end without one), so clear the flag, revive a silently-dead
    /// capture engine, and resume — every branch no-ops when nothing is
    /// actually paused or stopped.
    func appBecameActive() {
        #if os(iOS) || os(visionOS)
            audioInterrupted = false
            // Starting audio is allowed again: restore a keepalive that was
            // dropped by a mute (or refused while backgrounded), or the rest
            // of the conversation runs without the issue #31 guard. No-ops
            // when one is already open.
            if !voiceState.muted { startAudioKeepalive() }
            capture.ensureRunning()
            resumeIfUnprompted()
        #endif
    }

    #if os(iOS) || os(visionOS)
        private func startAudioKeepalive() {
            guard keepaliveStreamID == nil,
                let opened = try? capture.openStream()
            else { return }
            keepaliveStreamID = opened.id
            keepaliveDrain = Task.detached {
                for await _ in opened.stream {}  // discard; consumers decide what's heard
            }
        }

        /// Mute has to stop the microphone, not just discard its samples.
        /// The engine's own mute cancels the recorder and the barge monitor,
        /// but the keepalive stream above holds the capture engine and the
        /// `.playAndRecord` session open for the whole conversation — so
        /// without this the hardware mic and the system privacy indicator
        /// stay live behind a UI that says "Muted".
        ///
        /// Tradeoff: dropping the keepalive gives up the issue #31 guarantee
        /// for as long as the mute lasts, so unmuting from the Live Activity
        /// while backgrounded can no longer start the mic immediately — iOS
        /// refuses to START audio there. That refusal is already modelled:
        /// the engine parks and `appBecameActive()` re-arms on foreground.
        /// Holding the mic open through a mute is the worse of the two.
        private func applyMuteToCapture(muted: Bool) {
            if muted {
                stopAudioKeepalive()
            } else {
                startAudioKeepalive()
            }
        }

        private func stopAudioKeepalive() {
            if let keepaliveStreamID {
                capture.closeStream(keepaliveStreamID)
                self.keepaliveStreamID = nil
            }
            keepaliveDrain?.cancel()
            keepaliveDrain = nil
        }

        /// Pause the loop for the interruption's duration; the capture
        /// service separately rebuilds its engine on the ended signal.
        ///
        /// Both callbacks target `self`, not `AppModel.shared.conversation`.
        /// Every controller installs its own pair in `startVoiceLoop`, so the
        /// live conversation still hears the system exactly once — but a
        /// superseded controller can no longer reach into whatever
        /// conversation is current now. Removing the observers in `teardown()`
        /// is not enough on its own: these are delivered on `OperationQueue`
        /// `.main`, so a callback enqueued before the removal still runs after
        /// it. The `isTornDown` checks in the two handlers are what make that
        /// late delivery inert (issue #77).
        private func observeAudioInterruptions() {
            interruptionObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil, queue: .main
            ) { [weak self] notification in
                guard
                    let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey]
                        as? UInt,
                    let type = AVAudioSession.InterruptionType(rawValue: raw)
                else { return }
                MainActor.assumeIsolated {
                    self?.audioInterruption(began: type == .began)
                }
            }

            let watcher = CallEndWatcher { [weak self] in
                MainActor.assumeIsolated {
                    self?.systemCallsEnded()
                }
            }
            let observer = CXCallObserver()
            observer.setDelegate(watcher, queue: .main)
            callObserver = observer
            callObserverDelegate = watcher
        }

        /// Every system call is over — the reliable stand-in for the
        /// unreliable interruption `.ended`. Same recovery as foregrounding.
        ///
        /// Internal rather than private only because `CXCall` cannot be
        /// constructed in a test, so the superseded-controller coverage has to
        /// invoke this entry point directly. The interruption path next door
        /// needs no such hook — a real `AVAudioSession` notification reaches
        /// it (issue #77).
        func systemCallsEnded() {
            guard !isTornDown else { return }
            audioInterrupted = false
            capture.ensureRunning()
            resumeIfUnprompted()
        }

        private func audioInterruption(began: Bool) {
            guard !isTornDown else { return }
            audioInterrupted = began
            if began {
                Task { await engine?.setPaused(true) }
            } else {
                resumeIfUnprompted()
            }
        }
    #endif

    private func agentChanged() async {
        await engine?.agentStateChanged()
        let caption = await tracker.visibleAssistantText
        // Keep the full source: a suffix can discard an opening fence. The view bounds
        // what it renders. Skip no-op writes so observers don't re-render per tick.
        if caption != assistantCaption { assistantCaption = caption }
    }

    // MARK: Gateway events

    /// Replay-contract state: the last `seq` observed for the runtime
    /// session, and the `replay_epoch` its numbering belongs to. Both reset
    /// whenever the runtime session identity changes.
    private var lastSeenSeq: Int?
    private var replayEpoch: String?
    /// The `key` of the `notification.show` currently shown as `notice`, so
    /// `notification.clear {key}` only withdraws the notice it named — not
    /// one from an unrelated code path (reconnect banner, resume failure,
    /// live-activity report). Every other site that writes `notice` resets
    /// this to nil so a stale clear can never reach it.
    private var noticeKey: String?
    /// Subagents currently delegating, keyed by `subagent_id` (falling back
    /// to the string task index when absent, since parallel children without
    /// an id are otherwise indistinguishable). Drives the "Delegating: …"
    /// ticker while non-empty; reset wherever turn state resets so a
    /// dropped `subagent.complete` can't leak a stuck ticker forever.
    private var runningSubagents: Set<String> = []
    /// The newest "Delegating: …" text `subagent.start` set, so a
    /// `tool.complete` landing mid-delegation can hand the ticker back to it
    /// instead of blanking it (PR #126 review). Only read while
    /// `runningSubagents` is non-empty, and every insert rewrites it, so a
    /// stale value from an earlier delegation is never shown.
    private var delegatingTicker: String?
    /// While a reconnect-resume is deciding between event replay and a tracker
    /// reset, live events are parked here so replayed frames can't interleave
    /// out of order with them; the seq gate dedups any overlap on drain.
    private var holdingEvents = false
    private var heldEvents: [GatewayEvent] = []
    /// Server-request ids withdrawn by a `request.cancel` in the replay batch
    /// just applied. A server request is never seq-stamped, so a held copy of
    /// one cancelled during the outage would pass the seq gate on drain and
    /// be presented again — while the live copy of its cancel, which *is*
    /// stamped, is dropped there as already seen. Consumed by the drain.
    private var replayCancelledRequestIDs: Set<String> = []

    /// Called by AppModel's pump for every gateway event.
    func handle(event: GatewayEvent) {
        // Session-scoped events only, except title/info which some backends
        // emit with the stored id.
        let ours =
            event.sessionID == nil
            || event.sessionID == sessionBox.runtimeID
            || event.sessionID == sessionBox.storedID
        guard ours else { return }

        if holdingEvents {
            heldEvents.append(event)
            return
        }
        apply(event)
    }

    private static func isLegacyAsk(_ event: GatewayEvent) -> Bool {
        event.type == GatewayEvent.Kind.clarifyRequest || event.type == GatewayEvent.Kind.approvalRequest
    }

    private func drainHeldEvents(coveredAsks: Int) {
        holdingEvents = false
        let held = heldEvents
        let cancelled = replayCancelledRequestIDs
        heldEvents = []
        replayCancelledRequestIDs = []
        for (index, event) in held.enumerated() {
            if event.type == GatewayEvent.Kind.serverRequest,
                let id = event.payload["id"]?.stringValue, cancelled.contains(id)
            {
                continue
            }
            // Advance the seq even for an ask already decided by the registry.
            apply(event, skippingPromptFamilies: index < coveredAsks && Self.isLegacyAsk(event))
        }
    }

    /// The event families whose state a post-batch prompt read owns.
    private static let promptFamilyEvents: Set<String> = [
        GatewayEvent.Kind.approvalRequest,
        GatewayEvent.Kind.clarifyRequest,
        GatewayEvent.Kind.clarifyExpire,
        // Session authority (v0.23): a prompt resolved anywhere.
        GatewayEvent.Kind.approvalSettled,
        GatewayEvent.Kind.clarifySettled,
        // Contract ≥ 7 (issue #125): the same two sheets, raised as
        // server→client requests and withdrawn by `request.cancel`.
        GatewayEvent.Kind.serverRequest,
        GatewayEvent.Kind.requestCancel,
    ]

    /// `skippingPromptFamilies` is set while applying a replay batch: the
    /// sheets are decided afterwards by a read that is newer than every frame
    /// in the batch, so re-deciding them here would only flash a prompt (and
    /// speak its announcement) on its way to being overwritten. The frames
    /// still pass the seq gate first, so the watermark advances exactly as if
    /// they had been applied in full.
    private func apply(_ event: GatewayEvent, skippingPromptFamilies: Bool = false) {
        // Seq gate (runtime-session events only — that's the id the replay
        // ring is keyed by): drop anything at or below the watermark, so a
        // replay batch overlapping the live stream can't double-apply deltas.
        if let seq = event.seq, event.sessionID == sessionBox.runtimeID {
            if let last = lastSeenSeq, seq <= last { return }
            lastSeenSeq = seq
        }
        if skippingPromptFamilies, Self.promptFamilyEvents.contains(event.type) { return }

        switch event.type {
        case GatewayEvent.Kind.messageStart,
            GatewayEvent.Kind.messageDelta,
            GatewayEvent.Kind.messageInterim,
            GatewayEvent.Kind.messageComplete,
            GatewayEvent.Kind.error:
            // Only this conversation's own turn reaches the tracker: the turn
            // a queued prompt waits behind belongs to another app.
            // A submit going out reopens a finished gate: its turn's start
            // can land before its receipt.
            if sessionBox.submitsInFlight > 0 { turnAttribution.noteSubmitInFlight() }
            switch turnAttribution.classify(event) {
            case .feed:
                trackerEventContinuation?.yield(.event(event))
            case .hold:
                // Someone else's turn, or our claim awaiting the `pending`
                // list that releases it (flushed from `sessionInfo`).
                break
            case .retiredRow:
                // A queued row's cancel/steer settle: no turn ended.
                return
            case .ownQueuedPromptCancelled:
                // Our prompt will never run. Same FIFO enqueue as
                // `resetTracker`, without its acknowledgement wait: events
                // after this one must land behind the reset.
                runningSubagents.removeAll()
                trackerEventContinuation?.yield(.reset(busy: false, id: UUID()))
                setNotice("Your message was removed from the queue.")
                return
            case .ownTurnAlreadyOver:
                // Steered into a turn that has already ended: nothing of ours
                // is left to say.
                runningSubagents.removeAll()
                trackerEventContinuation?.yield(.reset(busy: false, id: UUID()))
                return
            }
            if event.type == GatewayEvent.Kind.error {
                // The tracker speaks it when it ended a turn; on screen it
                // always shows, since most of these arrive outside a turn
                // (a background agent build failing at session open).
                setNotice(
                    AgentErrorCopy.errorEvent(
                        message: event.payload["message"]?.stringValue,
                        code: event.payload["code"]?.stringValue
                    ).display)
            }
            if event.type == GatewayEvent.Kind.messageComplete {
                appendDevMessage(
                    role: "assistant", text: event.payload["text"]?.stringValue ?? "")
                toolTicker = nil
                runningSubagents.removeAll()
                // End-of-turn usage is authoritative; the server guarantees no
                // stale session.usage tick lands after this event.
                if let complete = event.payload["usage"].flatMap(SessionUsage.init(json:)) {
                    usage = complete
                }
            }

        case GatewayEvent.Kind.sessionUsage:
            if let tick = event.payload["usage"].flatMap(SessionUsage.init(json:)) {
                usage = tick
            }

        case GatewayEvent.Kind.toolStart:
            let name = event.payload["name"]?.stringValue ?? "tool"
            toolTicker = "Running: \(name)…"

        case GatewayEvent.Kind.toolComplete:
            // A delegating parent runs tools of its own; once one finishes,
            // the delegation still in progress owns the ticker again.
            toolTicker = runningSubagents.isEmpty ? nil : delegatingTicker

        case GatewayEvent.Kind.approvalRequest:
            if let request = ApprovalRequest(event: event) {
                present(approval: request)
            }

        case GatewayEvent.Kind.clarifyRequest:
            if let request = ClarifyRequest(event: event) {
                present(clarify: request)
            }

        case GatewayEvent.Kind.clarifyExpire:
            if clarify?.requestID == event.payload["request_id"]?.stringValue {
                clarify = nil
                promptSendError = nil
                resumeIfUnprompted()
            }

        case GatewayEvent.Kind.clarifySettled:
            // Session authority (v0.23): another viewer, an interrupt or the
            // timeout resolved this prompt. `prompt_id` is the request id the
            // authority's `clarify.request` carried, so only that sheet goes.
            if let promptID = event.payload["prompt_id"]?.stringValue,
                clarify?.requestID == promptID
            {
                clarify = nil
                promptSendError = nil
                resumeIfUnprompted()
            }

        case GatewayEvent.Kind.approvalSettled:
            // Same, for an approval: matched by `prompt_id`, which is the
            // authority's `approval.request` id (`ApprovalRequest.requestID`).
            if let promptID = event.payload["prompt_id"]?.stringValue,
                approval?.requestID == promptID
            {
                approval = nil
                approvalEpoch += 1
                promptSendError = nil
                resumeIfUnprompted()
            }

        case GatewayEvent.Kind.serverRequest:
            // Contract ≥ 7 (issue #125). GatewayClient only routes the
            // methods this app renders or can show for a decline (#130);
            // anything that decodes as none of the sheets is ignored.
            guard let request = ServerRequest(event: event) else { break }
            if let approvalRequest = ApprovalRequest(serverRequest: request) {
                present(approval: approvalRequest)
            } else if let clarifyRequest = ClarifyRequest(serverRequest: request) {
                present(clarify: clarifyRequest)
            } else if let credential = CredentialPrompt(serverRequest: request) {
                present(credential: credential)
            }

        case GatewayEvent.Kind.requestCancel:
            // The server withdrew a request (answered on another surface,
            // timed out, interrupted). Matched by srq id only, so a sheet
            // that came from a legacy event — which has none — is never
            // cleared by it, and only the card the id names comes down.
            guard let id = event.payload["id"]?.stringValue else { break }
            var withdrew = false
            if approval?.serverRequestID == id {
                approval = nil
                // A late confirmation for the withdrawn approval must not
                // dismiss the next one (issue #39).
                approvalEpoch += 1
                withdrew = true
            }
            if clarify?.serverRequestID == id {
                clarify = nil
                withdrew = true
            }
            if credentialPrompts.contains(where: { $0.id == id }) {
                credentialPrompts.removeAll { $0.id == id }
                withdrew = true
            }
            if withdrew {
                promptSendError = nil
                resumeIfUnprompted()
            }

        case GatewayEvent.Kind.sessionTitle:
            sessionTitle =
                event.payload["title"]?.stringValue
                ?? event.payload["text"]?.stringValue ?? sessionTitle

        case GatewayEvent.Kind.sessionInfo:
            // Ignore lazy placeholders; adopt real info fields.
            if event.payload["lazy"]?.truthy != true {
                if let title = event.payload["title"]?.stringValue, !title.isEmpty {
                    sessionTitle = title
                }
                if let project = event.payload["project"]?["name"]?.stringValue {
                    projectName = project
                }
                if let profile = event.payload["profile_name"]?.stringValue, !profile.isEmpty {
                    profileName = profile
                }
                // Session authority: the shared queue, which says when our
                // queued prompt starts.
                if let rows = QueuedPrompt.list(from: event.payload) {
                    // A claim's start precedes the list that releases our
                    // row: the turn buffered since that start is ours.
                    for buffered in turnAttribution.noteQueue(rows) {
                        trackerEventContinuation?.yield(.event(buffered))
                    }
                }
            }

        case GatewayEvent.Kind.sessionResumeProgress:
            switch event.payload["status"]?.stringValue {
            case "complete":
                if notice == Self.hydrationNotice { setNotice(nil) }
            case "failed":
                // The gateway discards the session on hydration failure; the
                // setup-error alert offers the way back to the session list.
                setupError =
                    event.payload["message"]?.stringValue
                    ?? "Resuming the session's history failed."
            default:
                break  // "loading" — the resume handle already set the notice
            }

        case GatewayEvent.Kind.notificationShow:
            setNotice(
                event.payload["text"]?.stringValue ?? event.payload["message"]?.stringValue,
                key: event.payload["key"]?.stringValue)

        case GatewayEvent.Kind.notificationClear:
            // Withdraws the notice `notification.show` set with this key —
            // only that one; a stale or unrelated key leaves `notice` alone,
            // and a notice with no key was never eligible to be cleared.
            if let key = event.payload["key"]?.stringValue, key == noticeKey {
                setNotice(nil)
            }

        case GatewayEvent.Kind.statusUpdate:
            switch event.payload["kind"]?.stringValue {
            case "compacting":
                toolTicker = Self.compactingTicker
            case "compacted":
                // The terminal edge of a compaction (upstream
                // conversation_compression.py `_emit_compaction_done`). The
                // turn continues, so without this the ticker would stick
                // until `message.complete`. Only our own ticker comes down:
                // a tool or delegation that started since owns it now.
                if toolTicker == Self.compactingTicker { toolTicker = nil }
            default:
                break
            }

        case GatewayEvent.Kind.subagentStart:
            let goal = event.payload["goal"]?.stringValue ?? "subtask"
            runningSubagents.insert(subagentKey(for: event))
            delegatingTicker = "Delegating: \(Self.truncatedGoal(goal))…"
            toolTicker = delegatingTicker

        case GatewayEvent.Kind.subagentComplete:
            runningSubagents.remove(subagentKey(for: event))
            // Only retire the ticker once every child is done, and only if
            // it's still the delegating ticker this family set — a tool
            // ticker started since (or another family's) must survive.
            if runningSubagents.isEmpty, toolTicker?.hasPrefix("Delegating: ") == true {
                toolTicker = nil
            }

        case GatewayEvent.Kind.approvalCancelled:
            // Broadcast: the backend deny-resolved pending approvals on an
            // interrupt, reap or teardown (issue #146). `request.cancel`
            // usually took an srq sheet down already; this catches a legacy
            // `approval.request` sheet, which has no srq id to match. The
            // ids are the approval queue's own `request_id`s, so a cancelled
            // id never clears a newer approval; no ids at all clears the
            // session's approval wholesale, as the desktop does.
            let runtime = event.payload["session_id"]?.stringValue
            let stored = event.payload["stored_session_id"]?.stringValue
            let isOurs =
                (runtime != nil && runtime == sessionBox.runtimeID)
                || (stored != nil && stored == sessionBox.storedID)
            guard isOurs, let current = approval else { break }
            let ids = (event.payload["request_ids"]?.arrayValue ?? [])
                .compactMap(\.stringValue).filter { !$0.isEmpty }
            let matches = ids.isEmpty || current.requestID.map(ids.contains) == true
            guard matches else { break }
            approval = nil
            approvalEpoch += 1
            promptSendError = nil
            resumeIfUnprompted()

        case GatewayEvent.Kind.sessionReclaimed:
            // Broadcast (no session_id on the frame): the server reaped a
            // session out from under its client — idle TTL, LRU cap, or the
            // WS-orphan reap. Without this, the next prompt just fails
            // against an id the backend has forgotten.
            let runtime = event.payload["session_id"]?.stringValue
            let stored = event.payload["stored_session_id"]?.stringValue
            let isOurs =
                (runtime != nil && runtime == sessionBox.runtimeID)
                || (stored != nil && stored == sessionBox.storedID)
            if isOurs {
                let reason = event.payload["reason"]?.stringValue ?? "reclaimed"
                setupError =
                    "The backend reclaimed this session (\(reason)). Go back and resume it to continue."
            }

        default:
            break
        }
    }

    /// Identifies one child of a `subagent.start`/`subagent.complete` pair
    /// for `runningSubagents`. `subagent_id` when the payload carries one;
    /// otherwise `task_index`, which is stable across the pair for a given
    /// child even when several run in parallel.
    private func subagentKey(for event: GatewayEvent) -> String {
        event.payload["subagent_id"]?.stringValue
            ?? "\(event.payload["task_index"]?.intValue ?? 0)"
    }

    /// The ticker shows the goal's first line, capped at 60 characters, so a
    /// multi-line or long delegation goal can't blow out the status line.
    private static func truncatedGoal(_ goal: String) -> String {
        let firstLine = goal.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? goal
        guard firstLine.count > 60 else { return firstLine }
        return String(firstLine.prefix(60)) + "…"
    }

    /// Bumped each time an approval sheet is presented. Approvals are
    /// session-keyed (no request_id), so a late confirmation for A must not
    /// dismiss B (issue #39).
    private var approvalEpoch = 0

    private func present(approval request: ApprovalRequest) {
        // Idempotent by request id. On a reconnect the same approval can
        // arrive twice — once in the post-batch prompt read and once as the
        // live frame that was held while that read was in flight — and
        // presenting it again would bump `approvalEpoch` (discarding an
        // answer the user may already have sent) and re-speak the
        // announcement. Only a gateway-stamped id establishes sameness: two
        // approvals that both lack one are not assumed to be the same
        // approval, so a backend that does not stamp ids keeps today's
        // behaviour.
        //
        // Contract ≥ 7 reports one approval twice over — as the `srq-`
        // request and as `pending_approval` — and both carry the same
        // gateway `request_id`. When the sheet on screen came from the
        // legacy source and this copy carries the srq id, adopt the id in
        // place (no epoch bump, no re-announce): the answer then goes
        // through `request.answer`, which is the only reply the server
        // request is resolved by (issue #125).
        if let requestID = request.requestID, approval?.requestID == requestID {
            if approval?.serverRequestID == nil, let serverRequestID = request.serverRequestID {
                stampingApprovalInPlace = true
                defer { stampingApprovalInPlace = false }
                approval?.serverRequestID = serverRequestID
            }
            return
        }
        approvalEpoch += 1
        approval = request
        promptSendError = nil
        announce(.approval(epoch: approvalEpoch))
    }

    private func present(clarify request: ClarifyRequest) {
        // Idempotent by request id, for the same reason as the approval
        // sheet; clarify requests always carry one. No in-place srq upgrade
        // is needed here, unlike approvals: an srq clarify's request id *is*
        // its `srq-` id, which never equals a legacy `clarify.request` id,
        // and a contract ≥ 7 backend reports clarify only as a server
        // request (no `pending_clarify` twin).
        //
        // The one thing a repeat can bring is a batch's new locks: another
        // client answered a question (`clarify.lock`) while this phone was
        // away, and the reconnect's `open_requests` snapshot carries it as
        // `params.answers` (PR #126 review). Merge those in place — no
        // re-announce, same sheet identity; `ClarifySheet` rebases its
        // paging on them. If that leaves nothing unlocked, upstream already
        // resolved the request on its last lock, so the sheet comes down and
        // nothing is sent (see the fully-locked case below).
        if let current = clarify, current.requestID == request.requestID {
            guard !current.questions.isEmpty else { return }
            let merged = current.lockedAnswers.merging(request.lockedAnswers) { _, new in new }
            guard merged != current.lockedAnswers else { return }
            if current.questions.allSatisfy({ merged[$0.qid] != nil }) {
                clarify = nil
                promptSendError = nil
                resumeIfUnprompted()
                return
            }
            mergingClarifyLocksInPlace = true
            defer { mergingClarifyLocksInPlace = false }
            clarify?.lockedAnswers = merged
            return
        }
        let isBatch = !request.questions.isEmpty
        let remaining =
            isBatch
            ? request.questions.filter { request.lockedAnswers[$0.qid] == nil }.count : 1
        // A batch that arrived with every question already locked has
        // nothing left to ask (review round 1, issue #125): presenting it
        // would show "Question 1 of 0" and speak "Hermes has 0 questions for
        // you.", and its "Skip all" would send `{}` — cancel-all — discarding
        // the locked answers instead of confirming them. Nor is anything
        // sent: upstream resolves the request the moment its last question
        // locks, so it is already settled and a `request.answer` could only
        // come back `expired`. It is simply not shown.
        if isBatch, remaining == 0 { return }
        clarify = request
        promptSendError = nil
        announce(
            .clarify(requestID: request.requestID, remainingQuestions: remaining, isBatch: isBatch)
        )
    }

    /// Queue a credential prompt. Idempotent by srq id — a reconnect
    /// reports a still-open request again.
    private func present(credential prompt: CredentialPrompt) {
        guard !credentialPrompts.contains(where: { $0.id == prompt.id }) else { return }
        credentialPrompts.append(prompt)
        promptSendError = nil
    }

    // MARK: Spoken prompt notices

    /// A queued prompt notice, identified by whatever makes its sheet the one
    /// on screen: an approval by the epoch that presented it (approvals are
    /// session-keyed and a backend need not stamp a request id — issue #39), a
    /// clarify by its request id.
    private enum PromptNotice {
        case approval(epoch: Int)
        /// `isBatch` distinguishes a `questions`-carrying request, whose
        /// wording counts its unlocked questions, from a single legacy/srq
        /// clarify. One remaining question is always "a question": upstream
        /// sends even a lone question as a one-entry batch (5eea87882a).
        /// `remainingQuestions` is the unlocked count.
        case clarify(requestID: String, remainingQuestions: Int, isBatch: Bool)
        /// The front credential prompt, by srq id. Fixed text only.
        case credential(id: String, text: String)

        var text: String {
            switch self {
            case .approval: "Hermes is asking for approval to run a command."
            case .clarify(_, let remaining, let isBatch):
                isBatch && remaining > 1
                    ? "Hermes has \(remaining) questions for you."
                    : "Hermes has a question for you."
            case .credential(_, let text): text
            }
        }
    }

    /// The newest notice for each sheet. Every notice one of these replaced
    /// was cancelled and is then awaited by its successor, so these two
    /// handles are the whole of the outstanding notice work: cancelling them
    /// at teardown reaches all of it, and so does awaiting them.
    private var approvalAnnouncement: Task<Void, Never>?
    private var clarifyAnnouncement: Task<Void, Never>?
    private var credentialAnnouncement: Task<Void, Never>?

    /// A notice is only ever replaced by the next notice for the *same*
    /// sheet. The two sheets are independent state — a payload can carry both
    /// — and neither retires the other.
    private func announce(_ notice: PromptNotice) {
        switch notice {
        case .approval:
            approvalAnnouncement = queue(notice, replacing: approvalAnnouncement)
        case .clarify:
            clarifyAnnouncement = queue(notice, replacing: clarifyAnnouncement)
        case .credential:
            credentialAnnouncement = queue(notice, replacing: credentialAnnouncement)
        }
    }

    private func queue(_ notice: PromptNotice, replacing replaced: Task<Void, Never>?)
        -> Task<Void, Never>
    {
        // The notice this one replaces can no longer be worth hearing, and
        // cancelling it here is synchronous — it lands before the replacement
        // reaches its own first suspension. Keeping it rather than dropping it
        // is what makes the new handle stand for the older one as well.
        replaced?.cancel()
        return Task { [weak self] in
            await self?.speak(notice)
            await replaced?.value
        }
    }

    /// Speak a prompt notice — unless, by the time it could be heard, it is
    /// no longer the prompt the user is looking at.
    ///
    /// Every hop below outlives the fact that justified the notice. The pause
    /// reaches the engine actor and the synthesis inside `playFallback`
    /// reaches the network, and across that window the conversation can be
    /// ended or superseded (issues #38, #77), the prompt can expire, be
    /// answered, be replaced, or be retired by the post-reconnect prompt read,
    /// and playback can be stopped. Cancelling the task is not enough on its
    /// own: the output must consume it after synthesis and stop that notice's
    /// single-use player during delivery. Before handing off, each controller
    /// fact is captured before suspension and re-checked after it.
    ///
    /// The speech generation is one of those facts, which is why this passes
    /// its own snapshot rather than calling the `playFallback(text:)`
    /// convenience: that overload reads `sequence` at entry — after the pause
    /// — so it would adopt the bump `end()`'s own `stopPlayback()` had just
    /// made and play the notice into a conversation that is over.
    ///
    /// Deliberate consequence: any stop landing in that window suppresses the
    /// notice, including one from a reply that started streaming into it. The
    /// sheet is on screen either way, and re-reading the generation is the bug.
    private func speak(_ notice: PromptNotice) async {
        guard isCurrent(notice) else { return }
        let sequence = await speech.sequence
        // Pausing for a prompt that has already gone would strand the loop:
        // the `resumeIfUnprompted()` that retired it has already run.
        guard isCurrent(notice) else { return }
        await engine?.setPaused(true)
        guard isCurrent(notice) else { return }
        _ = await speech.playAnnouncement(text: notice.text, expectedSequence: sequence)
    }

    /// True while `notice` still describes a prompt on screen, in a
    /// conversation this controller still owns, for a task nobody cancelled.
    private func isCurrent(_ notice: PromptNotice) -> Bool {
        guard !isTornDown, !Task.isCancelled else { return false }
        switch notice {
        case .approval(let epoch): return approval != nil && approvalEpoch == epoch
        case .clarify(let requestID, _, _): return clarify?.requestID == requestID
        case .credential(let id, _): return currentCredentialPrompt?.id == id
        }
    }

    /// Test seam: await every prompt notice still in flight. These tasks are
    /// the only unstructured work `present()` starts, and a test asserting
    /// that a stale notice stayed *silent* has no other signal to wait on
    /// (issue #79).
    func awaitPromptAnnouncements() async {
        await approvalAnnouncement?.value
        await clarifyAnnouncement?.value
        await credentialAnnouncement?.value
    }

    /// Adopt the `pending_approval` / `pending_clarify` fields of a
    /// live-session payload: a prompt that arrived while this client was
    /// detached would otherwise never be seen — the agent thread stays parked
    /// on it until timeout. On a re-read (`clearStale`), the registry is
    /// authoritative the other way too: an absent field means the prompt was
    /// answered elsewhere, expired, or died with the backend, so the stale
    /// sheet is cleared and listening resumes.
    ///
    /// Absent is the only "nothing pending" encoding the builder produces
    /// (`if value: payload[key] = value`), so nil here is a real answer and
    /// not a missing one — with the caveat recorded on `LiveSessionSnapshot`
    /// that a backend omitting the fields entirely reads the same way.
    ///
    /// `openRequests` (contract ≥ 7, issue #125) outranks the legacy fields
    /// per family: an approval/clarify entry there is the authority for its
    /// sheet and `pending_approval` / `pending_clarify` are ignored, because
    /// only the srq entry carries the id `request.answer` needs. The legacy
    /// field is the fallback only when no usable entry of that family exists
    /// — the contract-6 case. Entries are taken oldest first, as the gateway
    /// lists them, matching `pending_approval`'s oldest-unresolved choice.
    ///
    /// Entries of any other method (sudo, secret, vault.*, …) are ignored,
    /// deliberately *not* refused — as `GatewayClient` also drops such a
    /// live frame: the first response to a server request settles it
    /// for every surface, and another attached client (the desktop) may
    /// still answer it through `request.answer` or its own response frame.
    /// If the phone is the only client, the request waits out its
    /// server-side deadline (upstream `_ask`); instant failure while another
    /// advertising client may be attached would need an upstream change.
    private func adoptPendingPrompts(
        sessionID: String,
        approvalPayload: JSONValue?,
        clarifyPayload: JSONValue?,
        openRequests: [ServerRequest],
        clearStale: Bool
    ) {
        let approvalRequest =
            openRequests.lazy.compactMap { ApprovalRequest(serverRequest: $0) }.first
            ?? approvalPayload.flatMap { ApprovalRequest(payload: $0, sessionID: sessionID) }
        let clarifyRequest =
            openRequests.lazy.compactMap { ClarifyRequest(serverRequest: $0) }.first
            ?? clarifyPayload.flatMap { ClarifyRequest(payload: $0, sessionID: sessionID) }

        if let approvalRequest {
            present(approval: approvalRequest)
        } else if clearStale, approval != nil {
            // Invalidate error ownership too: a late failure for A must not
            // write into the next sheet (clarify B) via the shared footer.
            approval = nil
            approvalEpoch += 1
        }

        if let clarifyRequest {
            present(clarify: clarifyRequest)
        } else if clearStale, clarify != nil {
            clarify = nil
        }

        // Credential prompts exist only as srq entries, so `open_requests`
        // is their whole authority: on a re-read, anything no longer listed
        // was answered elsewhere, withdrawn or died with the backend.
        let openCredentials = openRequests.compactMap(CredentialPrompt.init(serverRequest:))
        if clearStale {
            let openIDs = Set(openCredentials.map(\.id))
            credentialPrompts.removeAll { !openIDs.contains($0.id) }
        }
        for prompt in openCredentials { present(credential: prompt) }

        if clearStale { resumeIfUnprompted() }
    }

    /// The `session.resume` snapshot as prompt authority — the first read of
    /// the reconnect, and the only one on any path where the replay is not
    /// usable.
    ///
    /// `open_requests` is decoded fail-soft here — a non-array reads as
    /// empty and an unreadable entry is dropped — which is how this path
    /// already treats `pending_*` (passed through unvalidated; a value the
    /// decoders cannot use reads as absent). Unlike the `session.activate`
    /// read, whose snapshot fails closed into this path, there is no more
    /// conservative read to fall back to: refusing the handle would fail the
    /// whole resume. A dropped entry only means its family falls back to the
    /// legacy field, as on a contract-6 backend.
    private func adoptPendingPrompts(from handle: SessionHandle, clearStale: Bool) {
        adoptPendingPrompts(
            sessionID: handle.runtimeID,
            approvalPayload: handle.raw["pending_approval"],
            clarifyPayload: handle.raw["pending_clarify"],
            openRequests: handle.raw["open_requests"]?.arrayValue?
                .compactMap { ServerRequest(snapshot: $0) } ?? [],
            clearStale: clearStale)
    }

    /// The post-batch `session.activate` read as prompt authority. Its
    /// payload is used for the sheets and nothing else: the session handle,
    /// the hydration notice and the busy flag all stay owned by the resume.
    private func adoptPendingPrompts(from snapshot: LiveSessionSnapshot, clearStale: Bool) {
        adoptPendingPrompts(
            sessionID: snapshot.runtimeID,
            approvalPayload: snapshot.pendingApproval,
            clarifyPayload: snapshot.pendingClarify,
            openRequests: snapshot.openRequests,
            clearStale: clearStale)
    }

    /// After a reconnect, re-resume by stored id. When the gateway kept the
    /// session alive (same runtime id back, same replay epoch), the missed
    /// events are replayed through `session.events.since` so a reply that
    /// streamed while we were away is spoken from where it left off; anything
    /// else (cold resume, backend restart, replay ring overrun, old backend)
    /// falls back to the tracker reset.
    ///
    /// ## Read order (issue #75)
    ///
    /// The prompt sheets are decided by a read taken *after* the replay
    /// batch, not by the resume snapshot the batch is newer than. The
    /// original bug was the reverse order: the resume snapshot was
    /// reconciled after every replayed frame had been applied, so the older
    /// fact won — a question raised during the outage was cleared as "no
    /// longer pending", and one answered during it was put back on screen.
    ///
    /// Reordering rather than merging is deliberate. The snapshot carries
    /// resolutions but no seq, the frames carry seq but never a resolution
    /// (on contract 6, nothing is emitted when an approval or clarify is
    /// answered), so the two cannot be placed on one axis at all; taking the
    /// last read as the whole answer needs no ordering rule.
    ///
    /// The batch is fetched before that read but applied only after it
    /// succeeds, so a failure leaves the watermark and every sheet exactly
    /// where the un-replayed path would have them.
    ///
    /// **Resolution frames.** Contract ≥ 7 does have one: a server request
    /// is withdrawn by `request.cancel {id}` (answered elsewhere, timed out,
    /// interrupted). A held srq whose cancel is in the replay batch is
    /// dropped on drain (`replayCancelledRequestIDs`), since the srq carries
    /// no seq and its held cancel would be gated out as already seen; a
    /// cancel that is itself still held clears the sheet as it drains.
    ///
    /// Legacy requests can resolve silently. If an ask overlaps the read,
    /// recheck the registry once after receiving it. Only the buffered prefix
    /// before that check is covered. Later events still drain normally.
    func connectionBecameReady(isReconnect: Bool) async {
        guard !isTornDown else { return }
        connectionHealthy = true
        guard isReconnect else { return }
        // A 4007 recovery may already be resuming on the old routing. Let it
        // finish before this socket runs its own resume: two resumes share
        // one event hold, and the first to finish would drain it under the
        // second while that one is still deciding replay vs reset. This
        // socket still resumes afterwards — the recovery's attach may have
        // gone to the socket this one replaced.
        if let inFlight = reconnectResume {
            _ = await inFlight.value
            guard !isTornDown, !Task.isCancelled else { return }
        }
        let task = startReconnectResume(recovering: false)
        await withTaskCancellationHandler {
            _ = await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// The reconnect resume in flight, so a 4007 recovery joins it instead of
    /// racing a second resume on the same stored id — two would interleave
    /// the event hold and could refuse each other (issue #125).
    private var reconnectResume: Task<Bool, Never>?
    private var reconnectResumeGeneration = 0

    private func startReconnectResume(recovering: Bool) -> Task<Bool, Never> {
        reconnectResumeGeneration += 1
        let generation = reconnectResumeGeneration
        let task = Task {
            let resumed = await resumeAfterReconnect(recovering: recovering)
            if reconnectResumeGeneration == generation { reconnectResume = nil }
            return resumed
        }
        reconnectResume = task
        return task
    }

    /// The reconnect resume proper; true when the session was reattached.
    /// `recovering` is a 4007 recovery the user never saw a disconnect for:
    /// no "Reconnected." notice, and a failure is left to the refused submit
    /// to surface rather than also raised as a setup error.
    private func resumeAfterReconnect(recovering: Bool) async -> Bool {
        guard let storedID = sessionBox.storedID else { return false }
        let previousRuntimeID = sessionBox.runtimeID
        let previousEpoch = replayEpoch
        let watermark = lastSeenSeq
        holdingEvents = true
        var coveredAsks = 0
        defer {
            if isTornDown {
                holdingEvents = false
                heldEvents.removeAll()
                replayCancelledRequestIDs.removeAll()
            } else {
                drainHeldEvents(coveredAsks: coveredAsks)
            }
        }
        do {
            let handle: SessionHandle
            do {
                handle = try await sessionService.resumeSession(
                    storedID: storedID, profile: profile)
            } catch let error as HermesError where error.isInterruptSettling {
                // The previous socket's client-gone interrupt is still
                // settling (issue #125): wait once rather than abandon.
                try await retryDelay(.milliseconds(500))
                guard !isTornDown else { return false }
                handle = try await sessionService.resumeSession(
                    storedID: storedID, profile: profile)
            }
            guard !isTornDown else {
                // Teardown owns the old runtime; consume it only if it has
                // not already been closed. A cold resume returned a new
                // runtime that teardown never saw, so close it directly.
                if handle.runtimeID == previousRuntimeID {
                    await closeSessionIfOpen()
                } else {
                    await sessionService.closeSession(sessionID: handle.runtimeID)
                }
                return false
            }
            sessionBox.runtimeID = handle.runtimeID
            sessionBox.storedID = handle.storedID
            noteStoredIDChanged()
            let authority = await sessionService.isSessionAuthority
            turnAttribution.noteWire(authority: authority)
            // The authority's snapshot lists the shared queue: re-derive
            // whether our prompt still waits before any replayed turn event.
            // A claim buffered when the socket dropped is decided here too.
            for buffered in turnAttribution.noteResume(queue: QueuedPrompt.list(from: handle.raw)) {
                trackerEventContinuation?.yield(.event(buffered))
            }
            let currentEpoch = await sessionService.replayEpoch
            guard !isTornDown else {
                await closeSessionIfOpen()
                return false
            }
            replayEpoch = currentEpoch

            // Nothing below touches applied state until both reads are in.
            var batch = await fetchMissedEvents(
                handle: handle,
                previousRuntimeID: previousRuntimeID,
                previousEpoch: previousEpoch,
                watermark: watermark)
            guard !isTornDown else {
                await closeSessionIfOpen()
                return false
            }
            var prompts =
                batch == nil
                ? nil
                : await readPromptState(handle: handle, previousEpoch: previousEpoch)
            guard !isTornDown else {
                await closeSessionIfOpen()
                return false
            }

            if !authority, prompts != nil, let initial = batch {
                // AppModel awaits this resume before delivering queued socket events.
                // Read the replay tail so an ask queued during activation is covered
                // even when it hasn't reached heldEvents yet.
                let through = initial.last?.seq ?? watermark
                // These optional reads share a short budget because the update
                // pump also serves other chats. MercuryKit cancels pending RPCs.
                let check = Task { () -> ([GatewayEvent], LiveSessionSnapshot, Int)? in
                    let tail = await self.fetchMissedEvents(
                        handle: handle, previousRuntimeID: previousRuntimeID,
                        previousEpoch: previousEpoch, watermark: through) ?? []
                    guard !Task.isCancelled, !self.isTornDown,
                        tail.contains(where: Self.isLegacyAsk) || self.heldEvents.contains(where: Self.isLegacyAsk)
                    else { return nil }
                    let count = self.heldEvents.count
                    guard let checked = await self.readPromptState(handle: handle, previousEpoch: previousEpoch),
                        !Task.isCancelled else { return nil }
                    return (tail, checked, count)
                }
                let timer = Task {
                    try await Task.sleep(for: .seconds(2))
                    check.cancel()
                }
                let result = await withTaskCancellationHandler {
                    await check.value
                } onCancel: { check.cancel() }
                timer.cancel()
                if let (tail, checked, count) = result {
                    prompts = checked
                    batch = initial + tail
                    coveredAsks = count
                }
                if await sessionService.replayEpoch != previousEpoch {
                    prompts = nil
                    coveredAsks = 0
                }
                guard !isTornDown else {
                    await closeSessionIfOpen()
                    return false
                }
            }

            if let batch, let prompts {
                for event in batch {
                    if event.type == GatewayEvent.Kind.requestCancel,
                        let id = event.payload["id"]?.stringValue
                    {
                        replayCancelledRequestIDs.insert(id)
                    }
                    apply(event, skippingPromptFamilies: true)
                }
                adoptPendingPrompts(from: prompts, clearStale: true)
            } else {
                // No usable replay: the batch (if one was fetched) is
                // discarded unapplied, so the watermark never advanced past
                // it and no prompt frame in it was seen. Dropping the
                // watermark is what makes the drain safe — a restarted
                // backend numbers from 1 again, and a retained watermark
                // would swallow every frame after it.
                lastSeenSeq = nil
                let running = handle.raw["running"]?.truthy ?? false
                // Whose turn the snapshot's `running` is: on an authority,
                // only one of ours keeps the tracker busy.
                let followsRunning = turnAttribution.noteTrackerReset(running: running)
                // A submit still awaiting its ACK (a 4007 recovery's retry)
                // owns a turn the snapshot cannot show yet; clearing `busy`
                // under it would make the engine skip the reply.
                let resetApplied = await resetTracker(
                    busy: followsRunning || sessionBox.submitsInFlight > 0
                        || turnAttribution.holdsQueuedPrompt)
                guard !isTornDown else {
                    await closeSessionIfOpen()
                    return false
                }
                guard resetApplied else { return false }
                adoptPendingPrompts(from: handle, clearStale: true)
            }
            if !recovering { setNotice("Reconnected.") }
            noteHydration(from: handle)
            return true
        } catch {
            guard !isTornDown, !recovering else { return false }
            setupError = "Reconnected, but resuming the session failed: \(error.localizedDescription)"
            return false
        }
    }

    /// One recovery step before resubmitting a reattach-refused prompt
    /// (issue #125): 4007 re-resumes (joining a reconnect resume already in
    /// flight) so the retry routes to the live runtime, 4009 waits out the
    /// settling interrupt. False when
    /// the conversation ended meanwhile — the refusal then surfaces.
    private func recoverRefusedSubmit(reResume: Bool) async -> Bool {
        guard !isTornDown else { return false }
        if reResume {
            // A failed re-resume leaves only the stale runtime: resubmitting
            // there would just be refused again, so the refusal surfaces.
            let inFlight = reconnectResume
            reattachRecoveryWillResume?(inFlight != nil)
            let task = inFlight ?? startReconnectResume(recovering: true)
            guard await task.value else { return false }
        } else {
            guard (try? await retryDelay(.milliseconds(500))) != nil else { return false }
        }
        return !isTornDown
    }

    /// Fetch the frames missed during the outage, or nil when a lossless
    /// replay is not available (no watermark, a recycled runtime id, a
    /// changed replay epoch, a backend without the method, a batch that
    /// overran the ring, a ring that was evicted and renumbered under us, or
    /// an answer that cannot be shown to be the whole gap). Applies nothing:
    /// the caller decides that after the prompt read, so a fetch that turns
    /// out to be unusable costs one discarded round trip and no state.
    private func fetchMissedEvents(
        handle: SessionHandle,
        previousRuntimeID: String?,
        previousEpoch: String?,
        watermark: Int?
    ) async -> [GatewayEvent]? {
        guard let watermark, let previousEpoch,
            handle.runtimeID == previousRuntimeID,
            await sessionService.replayEpoch == previousEpoch,
            !isTornDown
        else { return nil }
        guard
            let batch = try? await sessionService.eventsSince(
                sessionID: handle.runtimeID, lastSeen: watermark),
            !isTornDown,
            // Fail closed (issue #58): only a response that proves it carries
            // every frame after the watermark — this session's frames, this
            // epoch's numbering, contiguous from `watermark + 1` — may stand
            // in for the refresh. A batch that leaves any of that unsaid is
            // not evidence of "nothing was missed", and is refused whole:
            // nothing here is applied, so the watermark never advances past a
            // frame this answer failed to account for.
            batch.isLossless(
                under: previousEpoch, forSession: handle.runtimeID, after: watermark)
        else { return nil }
        return batch.events
    }

    /// Re-read the prompt registry after the batch, and validate that it
    /// describes the same session the batch was fetched for.
    ///
    /// `session.activate` resolves a live runtime id only, so a session that
    /// went away answers 4001 and lands here as nil. The identity check
    /// closes the case a live answer cannot: a runtime id reaped and reminted
    /// inside one process would answer for a different session, and applying
    /// the earlier runtime's batch to it would be a gap, not a replay. The
    /// epoch is re-read afterwards for the same reason — nothing may be
    /// applied across a restart the fetch-time checks could not see.
    ///
    /// nil for any of it (including a backend without the method) means the
    /// batch is discarded and the caller takes the un-replayed path.
    private func readPromptState(
        handle: SessionHandle, previousEpoch: String?
    ) async -> LiveSessionSnapshot? {
        guard
            let snapshot = try? await sessionService.activateSession(
                sessionID: handle.runtimeID),
            !isTornDown,
            snapshot.describesSameSession(as: handle)
        else { return nil }
        guard await sessionService.replayEpoch == previousEpoch, !isTornDown else { return nil }
        return snapshot
    }

    /// Keeps the wait and any half-seen claim: the reconnect resume's
    /// snapshot decides them.
    func connectionLost() {
        connectionHealthy = false
    }

    /// A submit's outcome (nil: it threw). Queued behind another turn is a
    /// wait, not a failure (spec "Revision: authority wire").
    private func noteSubmitReceipt(_ receipt: PromptSubmission?) {
        guard !isTornDown else { return }
        // Exact attribution: our turn's frames that beat the receipt here.
        for event in turnAttribution.noteReceipt(receipt) {
            trackerEventContinuation?.yield(.event(event))
        }
        if receipt != nil { noteSessionActivity() }
    }

    // MARK: User controls

    func toggleMute() {
        Task { await engine?.toggleMute() }
    }

    // MARK: Prompt identity and push activity (sub-project 3)

    /// The prompt the sheets present first: approval, then clarify, then the
    /// oldest credential.
    var frontPrompt: VoicePrompt? {
        if let approval {
            return VoicePrompt(
                key: "approval-\(conversationNonce)-\(approvalEpoch)", kind: .approval,
                pushRequestID: approval.requestID)
        }
        if let clarify {
            return VoicePrompt(
                key: "clarify-\(clarify.requestID)", kind: .clarify, pushRequestID: nil)
        }
        if let credential = credentialPrompts.first {
            let kind: VoicePrompt.Kind = if case .sudo = credential { .sudo } else { .secret }
            return VoicePrompt(key: "credential-\(credential.id)", kind: kind, pushRequestID: nil)
        }
        return nil
    }

    /// Per-controller, so an approval key never matches another
    /// conversation's (the epoch restarts with every controller and process).
    private let conversationNonce = String(UUID().uuidString.prefix(8))

    @ObservationIgnored var onFrontPromptChanged: ((VoicePrompt?) -> Void)?
    @ObservationIgnored private var lastFrontPrompt: VoicePrompt?

    private func reportFrontPrompt() {
        let now = frontPrompt
        guard now != lastFrontPrompt else { return }
        lastFrontPrompt = now
        onFrontPromptChanged?(now)
    }

    /// The stored session this conversation runs on, once known.
    var storedSessionID: String? { sessionBox.storedID }

    /// Set by the host: this device created the session or sent in it, so it
    /// claims the session's push notifications (as Chat does).
    @ObservationIgnored var onSessionActivity: ((_ storedID: String, _ profile: String?) -> Void)?
    @ObservationIgnored private var activity = SessionActivityTracker()

    private func noteSessionActivity() {
        if let id = activity.activity(storedID: sessionBox.storedID) { onSessionActivity?(id, profile) }
    }

    private func noteStoredIDChanged() {
        if let id = activity.storedIDChanged(sessionBox.storedID) { onSessionActivity?(id, profile) }
    }

    // MARK: System call (sub-project 3)

    static let callUnavailableNotice = "Couldn't start as a call, so voice stops if you leave the app."

    /// Set by the host before `begin`: awaited after the engine is built
    /// and before the mic arms.
    @ObservationIgnored var audioReady: (@MainActor () async -> Void)?
    /// Set by the host: the conversation's mute changed (any source).
    @ObservationIgnored var onMuteChanged: ((Bool) -> Void)?
    /// Set by the host: a new setup error appeared.
    @ObservationIgnored var onSetupError: ((String) -> Void)?

    /// Idempotent mute for the system call UI; `toggleMute` stays for buttons.
    ///
    /// Calls are chained so they act in order, and each compares against the
    /// engine's own state: `voiceState` lags it by the async UI stream.
    func setMuted(_ muted: Bool) {
        let previous = muteTask
        muteTask = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled, let engine = self.engine else { return }
            if await engine.uiState.muted != muted {
                await engine.toggleMute()
            }
        }
    }

    @ObservationIgnored private var muteTask: Task<Void, Never>?

    /// Mute for Shortcuts and the macOS hotkey: `target` nil toggles.
    /// Chained with `setMuted`, and the answer is the engine's own state
    /// afterward; nil while the engine isn't built yet. The change reaches
    /// the system call through `onMuteChanged` like any other.
    func applyMute(_ target: Bool?) async -> Bool? {
        let previous = muteTask
        let change = Task { [weak self] () -> Bool? in
            await previous?.value
            guard let self, !Task.isCancelled, let engine = self.engine else { return nil }
            let current = await engine.uiState.muted
            if current != (target ?? !current) {
                await engine.toggleMute()
            }
            return await engine.uiState.muted
        }
        muteTask = Task { _ = await change.value }
        return await change.value
    }

    /// The call's audio session was taken (another call, hold): pause like
    /// an interruption.
    func audioSuspended() {
        #if os(iOS) || os(visionOS)
            audioInterruption(began: true)
        #endif
    }

    /// The call's audio session is back: same recovery as a system call ending.
    func audioResumed() {
        #if os(iOS) || os(visionOS)
            systemCallsEnded()
        #endif
    }

    func noteCallUnavailable() {
        setNotice(Self.callUnavailableNotice)
    }

    func endTurnNow() {
        Task { await engine?.stopTurnNow() }
    }

    func stopSpeech() {
        Task { await engine?.stopSpeech() }
    }

    /// The Listen button doubles as the manual escape hatch from a stranded
    /// interruption pause (a phone call whose `.ended` never arrived): clear
    /// the interruption state, revive the capture engine if the system
    /// killed it, unpause, and re-arm.
    func listenNow() {
        #if os(iOS) || os(visionOS)
            audioInterrupted = false
            capture.ensureRunning()
        #endif
        Task {
            guard let engine else { return }
            if !hasPrompt {
                await engine.setPaused(false)
            }
            await engine.listenNow()
        }
    }

    /// The backend stays blocked until a prompt response actually arrives, so
    /// the prompt is kept (and the sheet stays up) until the RPC confirms —
    /// a transient send failure surfaces in the sheet and the same request
    /// can be retried (issue #40). While a send is in flight this flag blocks
    /// duplicate submissions, which the old clear-before-send did implicitly.
    private(set) var promptResponseInFlight = false
    /// Non-nil after a response failed to send; shown inside the prompt sheet.
    private(set) var promptSendError: String?

    func respondApproval(choice: String) {
        guard let request = approval, !promptResponseInFlight else { return }
        let epoch = approvalEpoch
        sendPromptResponse(settling: request.serverRequestID) {
            // A server-request approval (contract ≥ 7, issue #125) is only
            // resolved by `request.answer`. `.expired` counts as confirmed:
            // the backend has already moved on, so the sheet closes.
            if let serverRequestID = request.serverRequestID {
                return try await $0.answerServerRequest(
                    id: serverRequestID, result: .object(["choice": .string(choice)]))
            }
            try await $0.respondApproval(request, choice: choice)
            return nil
        } onConfirmed: { [weak self] in
            guard let self, self.approvalEpoch == epoch else { return }
            self.approval = nil
        } applyError: { [weak self] in
            guard let self else { return false }
            return self.approval != nil && self.approvalEpoch == epoch
        }
    }

    func respondClarify(answer: String) {
        guard let request = clarify, !promptResponseInFlight else { return }
        let requestID = request.requestID
        let serverRequestID = request.serverRequestID
        sendPromptResponse(settling: serverRequestID) {
            // Same routing and `.expired` rule as `respondApproval`.
            if let serverRequestID {
                return try await $0.answerServerRequest(
                    id: serverRequestID, result: .object(["answer": .string(answer)]))
            }
            try await $0.respondClarify(request, answer: answer)
            return nil
        } onConfirmed: { [weak self] in
            guard let self, self.clarify?.requestID == requestID else { return }
            self.clarify = nil
        } applyError: { [weak self] in
            self?.clarify?.requestID == requestID
        }
    }

    /// Answers a batch `clarify` (issue #125 Task 5) with the whole set of
    /// `qid: answer` pairs at once — locked answers included, since the
    /// server never re-asks something it already has. `answers` empty means
    /// "Skip all": `ClarifyResult` treats a result with neither `answer` nor
    /// `answers` as cancel-all, so that case sends a bare `{}` rather than
    /// `{"answers": {}}` (`tui_gateway/contracts/server_requests.py`).
    ///
    /// Batch answers only exist for a contract-≥7 server request — legacy
    /// `clarify.request` has no `questions`/`answers` shape to submit, so a
    /// request without `serverRequestID` is a no-op guard rather than a
    /// fallback to the single-answer RPC.
    func respondClarify(answers: [String: String]) {
        guard let request = clarify, let serverRequestID = request.serverRequestID,
            !promptResponseInFlight
        else { return }
        let requestID = request.requestID
        // Server-held locks win over anything the sheet collected for the
        // same qid: upstream merges `{answers}` *over* `req.locked`, so a
        // stale local answer would silently overwrite another client's lock
        // (PR #126 review). "Skip all" stays a bare `{}` — cancel-all.
        let submitted = answers.merging(request.lockedAnswers) { _, locked in locked }
        let result: JSONValue =
            answers.isEmpty
            ? .object([:])
            : .object(["answers": .object(submitted.mapValues(JSONValue.string))])
        sendPromptResponse(settling: serverRequestID) {
            try await $0.answerServerRequest(id: serverRequestID, result: result)
        } onConfirmed: { [weak self] in
            guard let self, self.clarify?.requestID == requestID else { return }
            self.clarify = nil
        } applyError: { [weak self] in
            self?.clarify?.requestID == requestID
        }
    }

    /// Shown when an answer arrived after its request expired: the agent
    /// never saw it. Fixed copy, never the server's text or the value.
    static let expiredAnswerNotice = "The request expired before your answer reached Hermes."

    /// Answer the credential prompt `id` — the one the sheet showed — with
    /// `value`. A prompt no longer present (withdrawn or answered while the
    /// user typed) is over: nothing is sent, so the value can never reach
    /// whatever prompt is now in front. The value goes only into the
    /// `request.answer` result: never logged, never spoken. Kept until
    /// confirmed; `.expired` counts as delivered (the backend moved on).
    func answerCredential(id: String, _ value: String) async -> CredentialSubmitOutcome {
        guard credentialPrompts.contains(where: { $0.id == id }) else { return .done }
        guard !promptResponseInFlight else {
            return .failed("Another answer is still being sent.")
        }
        promptResponseInFlight = true
        promptSendError = nil
        defer { promptResponseInFlight = false }
        // The runtime the request arrived on; a reconnect may re-anchor the
        // box before the answer returns.
        let runtimeID = sessionBox.runtimeID
        let status: PromptResponseStatus
        do {
            status = try await sessionService.answerServerRequest(
                id: id, result: ServerRequestResult.value(value))
        } catch {
            return .failed(
                (error as? HermesError)?.errorDescription ?? error.localizedDescription)
        }
        credentialPrompts.removeAll { $0.id == id }
        if let runtimeID { serverRequestSettled?(id, runtimeID) }
        if status == .expired { setNotice(Self.expiredAnswerNotice) }
        resumeIfUnprompted()
        return .done
    }

    /// Chat's decline: an empty value, which the backend reads as skipped.
    func declineCredential(id: String) async -> CredentialSubmitOutcome {
        await answerCredential(id: id, "")
    }

    /// The in-flight prompt response, kept only so a test can await it.
    private var promptResponseTask: Task<Void, Never>?

    /// Test seam: await the prompt response `respondApproval` /
    /// `respondClarify` started, the same way `awaitPromptAnnouncements`
    /// exposes the notice tasks — the sheet closing on the reply has no
    /// other signal to wait on (issue #125).
    func awaitPromptResponse() async {
        await promptResponseTask?.value
    }

    /// `settling` is the server request this response answers, if it is
    /// one: once the answer is confirmed (delivered or expired — over either
    /// way) the host is told, so chats on the same runtime drop their copy.
    private func sendPromptResponse(
        settling serverRequestID: String? = nil,
        _ send: @escaping (any SessionServicing) async throws -> PromptResponseStatus?,
        onConfirmed: @escaping @MainActor () -> Void,
        applyError: @escaping @MainActor () -> Bool
    ) {
        promptResponseInFlight = true
        promptSendError = nil
        // The runtime the request arrived on; a reconnect may re-anchor the
        // box before the answer returns.
        let runtimeID = sessionBox.runtimeID
        promptResponseTask = Task {
            defer { promptResponseInFlight = false }
            do {
                let status = try await send(sessionService)
                onConfirmed()
                if status == .expired { setNotice(Self.expiredAnswerNotice) }
                if let serverRequestID, let runtimeID {
                    serverRequestSettled?(serverRequestID, runtimeID)
                }
                if applyError() { promptSendError = nil }
                resumeIfUnprompted()
            } catch {
                guard applyError() else { return }
                promptSendError =
                    (error as? HermesError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    private func resumeIfUnprompted() {
        guard !hasPrompt else { return }
        #if os(iOS) || os(visionOS)
            guard !audioInterrupted else { return }
        #endif
        Task { await engine?.setPaused(false) }
    }

    func clearNotice() {
        setNotice(nil)
    }

    /// Show an out-of-band notice from outside the engine (the Live
    /// Activity controller reports a failed request this way).
    func showNotice(_ message: String) {
        setNotice(message)
    }

    /// The one place `notice` is written. `key` is the `notification.show`
    /// key this notice can be withdrawn by (nil for every other source), so
    /// a later `notification.clear` can only ever reach the notice it named.
    private func setNotice(_ message: String?, key: String? = nil) {
        notice = message
        noticeKey = key
    }

    /// Try the microphone again after a permission denial (the user may
    /// have flipped the switch in system settings). `start()` clears the
    /// denied state and re-runs the permission check before arming.
    func retryMicrophone() {
        Task { await engine?.start() }
    }

    func clearSetupError() {
        setupError = nil
    }

    // MARK: Dev text path

    func dismissFailedText() {
        guard !isTornDown, pendingText == nil else { return }
        failedText = nil
        failedSubmissionID = nil
        textSubmissionError = nil
    }

    func submitTextPrompt(_ text: String) {
        guard !isTornDown, pendingText == nil else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, failedText == nil || failedText == trimmed else { return }
        guard connectionHealthy else {
            failedText = trimmed
            textSubmissionError =
                textSubmissionError
                ?? "Not connected to the Hermes server. Reconnect, then retry."
            return
        }
        let draftAtSubmission = textDraft
        // Completion events may arrive before the submit ACK. Reserve the
        // ordering boundary, not a sent bubble; failed delivery stays uncertain.
        let precedingMessageID = devMessages.last?.id
        pendingText = trimmed
        textSubmissionError = nil
        let submissionID =
            (failedText == trimmed ? failedSubmissionID : nil) ?? UUID().uuidString.lowercased()
        textSubmissionTask = Task {
            guard !isTornDown else { return }
            do {
                sessionBox.offerSubmissionID(submissionID, for: trimmed)
                try await tracker.submit(text: trimmed, interrupted: false)
                guard !isTornDown else { return }
                let insertionIndex =
                    precedingMessageID.flatMap { id in
                        devMessages.firstIndex { $0.id == id }.map { $0 + 1 }
                    } ?? 0
                appendDevMessage(role: "user", text: trimmed, at: insertionIndex)
                failedText = nil
                failedSubmissionID = nil
                if textDraft == draftAtSubmission,
                    draftAtSubmission.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
                {
                    textDraft = ""
                }
            } catch {
                guard !isTornDown else { return }
                failedText = trimmed
                failedSubmissionID = submissionID
                // Transport failures may follow server acceptance. Never echo
                // raw error text (which can contain tokens, paths or IDs).
                textSubmissionError =
                    "Delivery is uncertain. Check the conversation before retrying; "
                    + "retrying may send this message twice."
                if let hermesError = error as? HermesError,
                    let reason = hermesError.rpcReason,
                    [
                        HermesError.RefusalReason.sessionNotOwned,
                        HermesError.RefusalReason.maxConcurrentSessions,
                        HermesError.RefusalReason.coordinationUnavailable,
                    ].contains(reason)
                {
                    textSubmissionError = hermesError.errorDescription
                }
                // The owner refusals have no kit copy (its fallback carries
                // the server's text), so they get the app's own.
                switch (error as? HermesError)?.rpcReason {
                case HermesError.RefusalReason.sessionOwnerBusy:
                    // Nothing was sent: retry stays offered.
                    textSubmissionError =
                        "Another app is running a turn in this chat and couldn't queue this. "
                        + "Send it again when that turn ends."
                case HermesError.RefusalReason.sessionOwnerUnconfirmed:
                    // The owning gateway may already have queued it: a retry
                    // could run a second copy, so none is offered.
                    textSubmissionError =
                        "Delivery is uncertain: the app running this chat didn't confirm it. "
                        + "Check the conversation before sending again."
                    failedText = nil
                    failedSubmissionID = nil
                default:
                    break
                }
            }
            pendingText = nil
        }
    }

    private func appendDevMessage(role: String, text: String, at index: Int? = nil) {
        guard !text.isEmpty else { return }
        devMessages.insert(DevMessage(role: role, text: text), at: index ?? devMessages.endIndex)
        if devMessages.count > 100 { devMessages.removeFirst(devMessages.count - 100) }
    }
}

#if os(iOS) || os(visionOS)
    /// CXCallObserver delegate reporting the moment no system call remains
    /// (phone, FaceTime, or VoIP). Observation-only CallKit — review-safe,
    /// no entitlement. Delegate callbacks arrive on the queue given to
    /// setDelegate (main).
    private final class CallEndWatcher: NSObject, CXCallObserverDelegate {
        private let onAllCallsEnded: () -> Void

        init(onAllCallsEnded: @escaping () -> Void) {
            self.onAllCallsEnded = onAllCallsEnded
        }

        func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
            guard call.hasEnded, callObserver.calls.allSatisfy(\.hasEnded) else { return }
            onAllCallsEnded()
        }
    }
#endif
