import Foundation
import MercuryKit
import Observation
import Testing

/// Voice on the v0.23 session-authority wire (spec "Revision: authority
/// wire"). A prompt sent while another turn runs is admitted `queued` (or
/// `forwarded` on the legacy wire): the controller waits for its turn rather
/// than failing. A retried submit carries the same `submissionID`, so the
/// owner admits it once. The owner's two refusals show app copy (never the
/// server's text); `SESSION_OWNER_UNCONFIRMED` offers no retry (a second copy
/// could run).
///
/// Turn attribution (fix round 1): while our prompt waits, the turn ahead of
/// it is someone else's and never reaches the tracker; our turn is the next
/// `message.start` after our row leaves the queue.
///
/// The text path drives the same tracker submit closure a spoken turn does.
@Suite(.timeLimit(.minutes(1)))
@MainActor
struct AuthorityWireVoiceTests {
    private static let notLive = HermesError.rpcError(
        code: 4007, message: "session no longer live; retry resume", data: nil)

    private func refusal(_ reason: String) -> HermesError {
        .rpcError(
            code: HermesError.RPCCode.sessionSlotRefused, message: "owner says no",
            data: ["reason": .string(reason)])
    }

    private func makeWireController(
        _ service: ScriptedSessionService,
        fed: FedEvents? = nil,
        submit: @escaping @Sendable (String, String, Bool, String) async throws -> PromptSubmission
    ) -> ConversationController {
        var beforeTrackerEvent: (@Sendable (GatewayEvent) async -> Void)?
        if let fed {
            beforeTrackerEvent = { event in await fed.record(event) }
        }
        return ConversationController(
            connection: makeUndialedConnection(), profile: nil,
            sessionService: service, speech: RecordingSpeech(),
            beforeTrackerEvent: beforeTrackerEvent,
            submitPrompt: submit, retryDelay: { _ in })
    }

    private func openedController(
        receipt: PromptSubmission, fed: FedEvents? = nil
    ) async throws -> ConversationController {
        let service = ScriptedSessionService()
        service.setAuthority(!receipt.forwarded)
        service.enqueueCreate(Fixtures.resumeResult(runtimeID: "runtime", storedID: "stored"))
        let controller = makeWireController(service, fed: fed) { _, _, _, _ in receipt }
        try await controller.openSession(mode: .create(cwd: nil, title: nil))
        return controller
    }

    // MARK: Events

    private func turnEvent(
        _ type: String, _ payload: [String: JSONValue] = [:], session: String = "runtime"
    ) -> GatewayEvent {
        GatewayEvent(type: type, sessionID: session, payload: .object(payload))
    }

    private func start(_ payload: [String: JSONValue] = [:]) -> GatewayEvent {
        turnEvent(GatewayEvent.Kind.messageStart, payload)
    }

    private func delta(_ text: String) -> GatewayEvent {
        turnEvent(GatewayEvent.Kind.messageDelta, ["text": .string(text)])
    }

    private func complete(_ text: String = "", _ extra: [String: JSONValue] = [:]) -> GatewayEvent {
        var payload = extra
        payload["text"] = .string(text)
        return turnEvent(GatewayEvent.Kind.messageComplete, payload)
    }

    /// A queued row's settling complete (`cancelled` or `steered`).
    private func settled(_ admission: String, _ outcome: String) -> GatewayEvent {
        turnEvent(
            GatewayEvent.Kind.messageComplete,
            ["admission_id": .string(admission), "outcome": .string(outcome)])
    }

    private static func row(
        _ admission: String, _ sequence: Int, _ status: String, steering: Bool = false
    ) -> JSONValue {
        .object([
            "admission_id": .string(admission), "sequence": .number(Double(sequence)),
            "text": .string("prompt \(admission)"), "status": .string(status),
            "steering": .bool(steering),
        ])
    }

    private func queue(_ rows: JSONValue...) -> GatewayEvent {
        turnEvent(GatewayEvent.Kind.sessionInfo, ["pending": .array(rows)])
    }

    private func submitQueued(_ controller: ConversationController) async {
        controller.submitTextPrompt("mine")
        await controller.textSubmissionTask?.value
    }

    @Test func queuedReceiptShowsWaitingAndIsNotAFailure() async throws {
        let controller = try await openedController(
            receipt: PromptSubmission(status: "queued", admissionID: "a1"))
        #expect(!controller.isWaitingForTurn)
        controller.submitTextPrompt("behind the bot")
        await controller.textSubmissionTask?.value
        #expect(controller.isWaitingForTurn)
        #expect(controller.textSubmissionError == nil)
        #expect(controller.failedText == nil)
        #expect(await controller.diagnosticTrackerState().busy)
        await controller.teardown()
    }

    @Test func forwardedReceiptShowsWaiting() async throws {
        let controller = try await openedController(
            receipt: PromptSubmission(status: nil, forwarded: true))
        controller.submitTextPrompt("forwarded")
        await controller.textSubmissionTask?.value
        #expect(controller.isWaitingForTurn)
        #expect(controller.failedText == nil)
        await controller.teardown()
    }

    @Test func streamingReceiptDoesNotWait() async throws {
        let controller = try await openedController(
            receipt: PromptSubmission(status: "streaming"))
        controller.submitTextPrompt("runs now")
        await controller.textSubmissionTask?.value
        #expect(!controller.isWaitingForTurn)
        await controller.teardown()
    }

    @Test func waitingClearsOnTeardown() async throws {
        let ended = try await openedController(
            receipt: PromptSubmission(status: "queued", admissionID: "a2"))
        await submitQueued(ended)
        #expect(ended.isWaitingForTurn)
        ended.supersede()
        #expect(!ended.isWaitingForTurn)
        await ended.teardown()
        #expect(!ended.isWaitingForTurn)
    }

    // MARK: Turn attribution
    //
    // Fixtures follow the authority's real order (hermes v0.23): a claim
    // publishes the turn's `message.start` FIRST and then the `pending` list
    // showing the claimed row started or gone; a cancel/steer publishes the
    // `pending` list FIRST and then the row's settling `message.complete`.

    /// The brief's real-order case: our own start precedes the list that
    /// releases our row.
    @Test func ourTurnInRealWireOrderIsSpoken() async throws {
        let fed = FedEvents()
        let controller = try await openedController(
            receipt: PromptSubmission(status: "queued", admissionID: "a1"), fed: fed)
        await submitQueued(controller)
        controller.handle(event: queue(Self.row("a1", 1, "queued")))

        controller.handle(event: start())
        controller.handle(event: delta("theirs"))
        controller.handle(event: complete("theirs"))
        #expect(controller.isWaitingForTurn, "the turn ahead ended our wait")

        controller.handle(event: start())  // our claim…
        #expect(controller.isWaitingForTurn, "nothing says this start is ours yet")
        controller.handle(event: queue(Self.row("a1", 1, "started")))  // …then its list
        #expect(!controller.isWaitingForTurn)
        controller.handle(event: delta("ours"))
        controller.handle(event: complete("ours"))

        await controller.diagnosticFinishTrackerEvents()
        #expect(await fed.texts.allSatisfy { !$0.contains("theirs") })
        #expect(await fed.types == [
            GatewayEvent.Kind.messageStart, GatewayEvent.Kind.messageDelta,
            GatewayEvent.Kind.messageComplete,
        ])
        let state = await controller.diagnosticTrackerState()
        #expect(state.pendingText == "ours")
        #expect(!state.busy)
        await controller.teardown()
    }

    /// Each claim ahead of ours is a start followed by a list that still
    /// queues our row: those buffers are discarded; ours is flushed.
    @Test func aQueuedPromptDoesNotSpeakTheTurnAheadOfIt() async throws {
        let fed = FedEvents()
        let controller = try await openedController(
            receipt: PromptSubmission(status: "queued", admissionID: "a1"), fed: fed)
        await submitQueued(controller)
        controller.handle(event: queue(Self.row("b1", 1, "queued"), Self.row("a1", 2, "queued")))

        controller.handle(event: start())
        controller.handle(event: queue(Self.row("b1", 1, "started"), Self.row("a1", 2, "queued")))
        controller.handle(event: delta("theirs"))
        controller.handle(event: complete("theirs"))
        #expect(controller.isWaitingForTurn)

        controller.handle(event: start())
        controller.handle(event: delta("ours"))  // may land before the list
        controller.handle(event: queue(Self.row("a1", 2, "started")))
        #expect(!controller.isWaitingForTurn)
        controller.handle(event: complete("ours"))

        await controller.diagnosticFinishTrackerEvents()
        #expect(await fed.texts.allSatisfy { !$0.contains("theirs") })
        #expect(await fed.types == [
            GatewayEvent.Kind.messageStart, GatewayEvent.Kind.messageDelta,
            GatewayEvent.Kind.messageComplete,
        ])
        let state = await controller.diagnosticTrackerState()
        #expect(state.pendingText == "ours")
        #expect(!state.busy)
        await controller.teardown()
    }

    @Test func aForeignStartFollowedByAListStillQueuingUsIsDiscarded() async throws {
        let fed = FedEvents()
        let controller = try await openedController(
            receipt: PromptSubmission(status: "queued", admissionID: "a1"), fed: fed)
        await submitQueued(controller)
        controller.handle(event: queue(Self.row("a1", 1, "queued")))
        controller.handle(event: start())
        controller.handle(event: delta("theirs"))
        controller.handle(event: queue(Self.row("a1", 1, "queued")))
        controller.handle(event: delta(" more"))
        controller.handle(event: complete("theirs more"))
        #expect(controller.isWaitingForTurn)
        await controller.diagnosticFinishTrackerEvents()
        #expect(await fed.types.isEmpty)
        #expect(await controller.diagnosticTrackerState().busy)
        await controller.teardown()
    }

    /// The receipt can land after the `pending` list that already shows the
    /// row; the list is kept for it.
    @Test func aQueueListBeforeTheReceiptStillCounts() async throws {
        let fed = FedEvents()
        let controller = try await openedController(
            receipt: PromptSubmission(status: "queued", admissionID: "a1"), fed: fed)
        controller.handle(event: queue(Self.row("a1", 1, "queued")))
        await submitQueued(controller)
        #expect(controller.isWaitingForTurn)
        controller.handle(event: start())
        controller.handle(event: queue(Self.row("a1", 1, "started")))
        #expect(!controller.isWaitingForTurn)
        controller.handle(event: delta("ours"))
        await controller.diagnosticFinishTrackerEvents()
        #expect(await controller.diagnosticTrackerState().pendingText == "ours")
        await controller.teardown()
    }

    /// `unknown` (the owner restarted mid-turn) keeps the wait.
    @Test func anUnknownRowKeepsWaiting() async throws {
        let fed = FedEvents()
        let controller = try await openedController(
            receipt: PromptSubmission(status: "queued", admissionID: "a1"), fed: fed)
        await submitQueued(controller)
        controller.handle(event: queue(Self.row("a1", 1, "queued")))
        controller.handle(event: queue(Self.row("a1", 1, "unknown")))
        #expect(controller.isWaitingForTurn)
        controller.handle(event: start())
        controller.handle(event: queue(Self.row("a1", 1, "unknown")))
        controller.handle(event: delta("theirs"))
        #expect(controller.isWaitingForTurn)
        await controller.diagnosticFinishTrackerEvents()
        #expect(await fed.types.isEmpty)
        await controller.teardown()
    }

    @Test(arguments: ["cancelled", "steered"])
    func foreignSettleDoesNotEndOurTurn(outcome: String) async throws {
        let fed = FedEvents()
        let controller = try await openedController(
            receipt: PromptSubmission(status: "streaming", admissionID: "a1"), fed: fed)
        await submitQueued(controller)
        controller.handle(event: start())
        controller.handle(event: delta("ours"))
        controller.handle(event: queue())
        controller.handle(event: settled("b9", outcome))
        controller.handle(event: delta(" still"))
        controller.handle(event: complete("ours still"))

        await controller.diagnosticFinishTrackerEvents()
        #expect(await fed.types == [
            GatewayEvent.Kind.messageStart, GatewayEvent.Kind.messageDelta,
            GatewayEvent.Kind.messageDelta, GatewayEvent.Kind.messageComplete,
        ])
        let state = await controller.diagnosticTrackerState()
        #expect(state.pendingText == "ours still", "the \(outcome) row sealed our bubble")
        #expect(!state.busy)
        await controller.teardown()
    }

    /// Our queued row was steered into the running turn (hermes v0.23): the
    /// list shows it `started` + `steering` at once; the `steered` settle
    /// comes only after the running turn's own complete. That turn's
    /// remaining output is ours, and a later claim is not.
    @Test func aSteeredQueuedRowJoinsTheRunningTurn() async throws {
        let fed = FedEvents()
        let controller = try await openedController(
            receipt: PromptSubmission(status: "queued", admissionID: "a1"), fed: fed)
        await submitQueued(controller)
        controller.handle(event: queue(Self.row("a1", 1, "queued")))
        controller.handle(event: delta("before the steer"))
        controller.handle(event: queue(Self.row("a1", 1, "started", steering: true)))
        #expect(!controller.isWaitingForTurn)
        controller.handle(event: delta("ours"))
        controller.handle(event: complete("ours"))
        controller.handle(event: queue())
        controller.handle(event: settled("a1", "steered"))
        #expect(!controller.isWaitingForTurn)

        // The next claim belongs to someone else.
        controller.handle(event: start())
        controller.handle(event: queue(Self.row("b2", 2, "started")))
        controller.handle(event: delta("theirs"))
        controller.handle(event: complete("theirs"))

        await controller.diagnosticFinishTrackerEvents()
        #expect(await fed.types == [
            GatewayEvent.Kind.messageDelta, GatewayEvent.Kind.messageComplete,
        ])
        let state = await controller.diagnosticTrackerState()
        #expect(state.pendingText == "ours")
        #expect(!state.busy)
        await controller.teardown()
    }

    /// An undelivered steer goes back to its queue place.
    @Test func aSteerThatGoesBackToTheQueueWaitsAgain() async throws {
        let controller = try await openedController(
            receipt: PromptSubmission(status: "queued", admissionID: "a1"))
        await submitQueued(controller)
        controller.handle(event: queue(Self.row("a1", 1, "started", steering: true)))
        #expect(!controller.isWaitingForTurn)
        controller.handle(event: queue(Self.row("a1", 1, "queued")))
        #expect(controller.isWaitingForTurn)
        await controller.teardown()
    }

    /// A claim's start followed by a list WITHOUT our row is not our claim
    /// (ours would be listed `started`): our row was cancelled or steered,
    /// and its own settle decides.
    @Test func aGoneRowDiscardsTheClaimBuffer() async throws {
        let fed = FedEvents()
        let controller = try await openedController(
            receipt: PromptSubmission(status: "queued", admissionID: "a1"), fed: fed)
        await submitQueued(controller)
        controller.handle(event: queue(Self.row("a1", 1, "queued")))
        controller.handle(event: start())
        controller.handle(event: delta("theirs"))
        controller.handle(event: queue())
        controller.handle(event: settled("a1", "cancelled"))

        #expect(!controller.isWaitingForTurn)
        #expect(controller.notice == "Your message was removed from the queue.")
        await controller.diagnosticFinishTrackerEvents()
        #expect(await fed.types.isEmpty)
        let state = await controller.diagnosticTrackerState()
        #expect(!state.busy)
        #expect(state.pendingText == nil)
        await controller.teardown()
    }

    /// The claim (start, then a list showing us `started`) landed before the
    /// receipt: our start already passed, so nothing more is waited for.
    @Test func aReceiptAfterAStartedListIsOpen() async throws {
        let fed = FedEvents()
        let controller = try await openedController(
            receipt: PromptSubmission(status: "queued", admissionID: "a1"), fed: fed)
        controller.handle(event: start())
        controller.handle(event: queue(Self.row("a1", 1, "started")))
        await submitQueued(controller)
        #expect(!controller.isWaitingForTurn)
        controller.handle(event: delta("ours"))
        controller.handle(event: complete("ours"))
        await controller.diagnosticFinishTrackerEvents()
        #expect(await controller.diagnosticTrackerState().pendingText == "ours")
        await controller.teardown()
    }

    /// The socket drops between our claim's start and its list: the buffer
    /// is kept, and the resume snapshot's `pending` decides it.
    @Test(arguments: [true, false])
    func reconnectMidClaimDecidesFromTheSnapshot(started: Bool) async throws {
        let service = ScriptedSessionService()
        service.setAuthority(true)
        service.enqueueCreate(Fixtures.resumeResult(runtimeID: "runtime", storedID: "stored"))
        service.enqueueResume(
            Fixtures.livePayload(
                runtimeID: "runtime", sessionKey: "stored", running: true,
                extra: [
                    "stored_session_id": .string("stored"),
                    "pending": .array([Self.row("a1", 1, started ? "started" : "queued")]),
                ]))
        let fed = FedEvents()
        let controller = makeWireController(service, fed: fed) { _, _, _, _ in
            PromptSubmission(status: "queued", admissionID: "a1")
        }
        try await controller.openSession(mode: .create(cwd: nil, title: nil))
        await submitQueued(controller)
        controller.handle(event: queue(Self.row("a1", 1, "queued")))
        controller.handle(event: start())

        controller.handle(event: GatewayEvent(
            type: GatewayEvent.Kind.sessionInfo, sessionID: "runtime", payload: [:], seq: 10))
        service.enqueueBatch(Fixtures.replayBatch([], latestSeq: 10))
        service.enqueueActivation(Fixtures.activateResult(runtimeID: "runtime", sessionKey: "stored"))
        controller.connectionLost()
        await controller.connectionBecameReady(isReconnect: true)
        #expect(service.eventsSinceCalls.map(\.lastSeen) == [10])
        #expect(service.activatedIDs == ["runtime"])
        #expect(controller.isWaitingForTurn == !started)
        controller.handle(event: delta(started ? "ours" : "theirs"))
        await controller.diagnosticFinishTrackerEvents()
        if started {
            #expect(await fed.types == [
                GatewayEvent.Kind.messageStart, GatewayEvent.Kind.messageDelta,
            ])
            #expect(await controller.diagnosticTrackerState().pendingText == "ours")
        } else {
            #expect(await fed.types.isEmpty)
        }
        await controller.teardown()
    }

    @Test func ourQueuedPromptCancelledElsewhereGoesIdleWithANotice() async throws {
        let fed = FedEvents()
        let controller = try await openedController(
            receipt: PromptSubmission(status: "queued", admissionID: "a1"), fed: fed)
        await submitQueued(controller)
        controller.handle(event: queue(Self.row("a1", 1, "queued")))
        controller.handle(event: queue())
        controller.handle(event: settled("a1", "cancelled"))

        #expect(!controller.isWaitingForTurn)
        #expect(controller.notice == "Your message was removed from the queue.")
        await controller.diagnosticFinishTrackerEvents()
        #expect(await fed.types.isEmpty)
        let state = await controller.diagnosticTrackerState()
        #expect(!state.busy)
        #expect(state.pendingText == nil)
        await controller.teardown()
    }

    @Test func aRowAheadOfOursDoesNotClearTheWait() async throws {
        let fed = FedEvents()
        let controller = try await openedController(
            receipt: PromptSubmission(status: "queued", admissionID: "a1"), fed: fed)
        await submitQueued(controller)
        controller.handle(event: queue(Self.row("b1", 1, "queued"), Self.row("a1", 2, "queued")))
        controller.handle(event: start())
        controller.handle(event: queue(Self.row("b1", 1, "started"), Self.row("a1", 2, "queued")))
        controller.handle(event: delta("b1's reply"))
        #expect(controller.isWaitingForTurn)
        controller.handle(event: complete("b1's reply"))
        controller.handle(event: queue(Self.row("a1", 2, "queued")))
        #expect(controller.isWaitingForTurn)
        await controller.diagnosticFinishTrackerEvents()
        #expect(await fed.types.isEmpty)
        #expect(await controller.diagnosticTrackerState().busy)
        await controller.teardown()
    }

    /// The resume snapshot carries the authority's `pending` rows: a row
    /// still queued keeps the wait (and the tracker busy) across a reconnect.
    @Test func reconnectKeepsTheWait() async throws {
        let service = ScriptedSessionService()
        service.setAuthority(true)
        service.enqueueCreate(Fixtures.resumeResult(runtimeID: "runtime", storedID: "stored"))
        service.enqueueResume(
            Fixtures.livePayload(
                runtimeID: "runtime", sessionKey: "stored", running: true,
                extra: [
                    "stored_session_id": .string("stored"),
                    "pending": .array([Self.row("a1", 1, "queued")]),
                ]))
        let fed = FedEvents()
        let controller = makeWireController(service, fed: fed) { _, _, _, _ in
            PromptSubmission(status: "queued", admissionID: "a1")
        }
        try await controller.openSession(mode: .create(cwd: nil, title: nil))
        await submitQueued(controller)
        controller.handle(event: queue(Self.row("a1", 1, "queued")))

        controller.handle(event: GatewayEvent(
            type: GatewayEvent.Kind.sessionInfo, sessionID: "runtime", payload: [:], seq: 10))
        service.enqueueBatch(Fixtures.replayBatch([], latestSeq: 10))
        service.enqueueActivation(Fixtures.activateResult(runtimeID: "runtime", sessionKey: "stored"))
        controller.connectionLost()
        #expect(controller.isWaitingForTurn)
        await controller.connectionBecameReady(isReconnect: true)
        #expect(service.eventsSinceCalls.map(\.lastSeen) == [10])
        #expect(service.activatedIDs == ["runtime"])
        #expect(controller.isWaitingForTurn)

        // The turn ahead still finishes without reaching the tracker.
        controller.handle(event: delta("theirs"))
        controller.handle(event: complete("theirs"))
        controller.handle(event: start())
        controller.handle(event: queue(Self.row("a1", 1, "started")))
        #expect(!controller.isWaitingForTurn)
        controller.handle(event: delta("ours"))
        await controller.diagnosticFinishTrackerEvents()
        #expect(await fed.texts.allSatisfy { !$0.contains("theirs") })
        let state = await controller.diagnosticTrackerState()
        #expect(state.pendingText == "ours")
        #expect(state.busy)
        await controller.teardown()
    }

    /// Our row started while the socket was down: the snapshot no longer
    /// lists it, so the next start is ours.
    @Test(arguments: [true, false])
    func reconnectReleasesARowThatLeftTheQueue(stamped: Bool) async throws {
        let service = ScriptedSessionService()
        service.setAuthority(true)
        service.enqueueCreate(Fixtures.resumeResult(runtimeID: "runtime", storedID: "stored"))
        service.enqueueResume(
            Fixtures.livePayload(
                runtimeID: "runtime", sessionKey: "stored", running: true,
                extra: ["stored_session_id": .string("stored"), "pending": .array([])]))
        let fed = FedEvents()
        let controller = makeWireController(service, fed: fed) { _, _, _, _ in
            PromptSubmission(status: "queued", admissionID: "a1")
        }
        try await controller.openSession(mode: .create(cwd: nil, title: nil))
        await submitQueued(controller)
        controller.handle(event: queue(Self.row("a1", 1, "queued")))
        controller.handle(event: GatewayEvent(
            type: GatewayEvent.Kind.sessionInfo, sessionID: "runtime", payload: [:], seq: 10))
        #expect(controller.isWaitingForTurn)
        var replayedStart = try #require(Fixtures.eventParams(
            type: GatewayEvent.Kind.messageStart, sessionID: "runtime", seq: 11).objectValue)
        if stamped { replayedStart["admission_id"] = "a1" }
        service.enqueueBatch(Fixtures.replayBatch([.object(replayedStart)]))
        service.enqueueActivation(Fixtures.activateResult(runtimeID: "runtime", sessionKey: "stored"))
        controller.connectionLost()
        await controller.connectionBecameReady(isReconnect: true)
        #expect(service.eventsSinceCalls.map(\.lastSeen) == [10])
        #expect(service.activatedIDs == ["runtime"])
        #expect(!controller.isWaitingForTurn)
        await controller.diagnosticFinishTrackerEvents()
        #expect(await fed.types == [GatewayEvent.Kind.messageStart])
        await controller.teardown()
    }

    @Test(arguments: [true, false])
    func stampedTurnWithMissingReplayUsesTheIdleQueue(stillWaiting: Bool) async throws {
        let service = ScriptedSessionService()
        service.setAuthority(true)
        service.enqueueCreate(Fixtures.resumeResult(runtimeID: "runtime", storedID: "stored"))
        let pending = stillWaiting ? [Self.row("a1", 1, "queued")] : []
        service.enqueueResume(Fixtures.livePayload(
            runtimeID: "runtime", sessionKey: "stored", running: false,
            extra: ["stored_session_id": .string("stored"), "pending": .array(pending)]))
        service.enqueueBatchFailure()
        let controller = makeWireController(service) { _, _, _, _ in
            PromptSubmission(status: "queued", admissionID: "a1")
        }
        try await controller.openSession(mode: .create(cwd: nil, title: nil))
        await submitQueued(controller)
        controller.handle(event: GatewayEvent(
            type: GatewayEvent.Kind.messageStart, sessionID: "runtime", payload: .object([:]),
            seq: 10, admissionID: stillWaiting ? "other" : "a1"))
        controller.connectionLost()
        await controller.connectionBecameReady(isReconnect: true)
        #expect(service.eventsSinceCalls.map(\.lastSeen) == [10])
        #expect(controller.isWaitingForTurn == stillWaiting)
        #expect(await controller.diagnosticTrackerState().busy == stillWaiting)
        await controller.teardown()
    }

    /// The socket drops right after our claim's start; our turn runs during
    /// the outage. The snapshot no longer lists us (the buffered start is
    /// discarded), and the replayed list shows us `started`: our claim has
    /// passed, so the replayed reply is ours.
    @Test func reconnectMidClaimWhoseTurnFinishedDuringTheOutage() async throws {
        let service = ScriptedSessionService()
        service.setAuthority(true)
        service.enqueueCreate(Fixtures.resumeResult(runtimeID: "runtime", storedID: "stored"))
        service.enqueueResume(
            Fixtures.livePayload(
                runtimeID: "runtime", sessionKey: "stored", running: false,
                extra: ["stored_session_id": .string("stored"), "pending": .array([])]))
        service.enqueueBatch(
            Fixtures.replayBatch([
                Fixtures.eventParams(
                    type: GatewayEvent.Kind.sessionInfo, sessionID: "runtime", seq: 3,
                    payload: .object(["pending": .array([Self.row("a1", 1, "started")])])),
                Fixtures.eventParams(
                    type: GatewayEvent.Kind.messageDelta, sessionID: "runtime", seq: 4,
                    payload: .object(["text": .string("ours")])),
                Fixtures.messageComplete(sessionID: "runtime", seq: 5, text: "ours"),
            ]))
        service.enqueueActivation(Fixtures.activateResult(runtimeID: "runtime", sessionKey: "stored"))
        let fed = FedEvents()
        let controller = makeWireController(service, fed: fed) { _, _, _, _ in
            PromptSubmission(status: "queued", admissionID: "a1")
        }
        try await controller.openSession(mode: .create(cwd: nil, title: nil))
        await submitQueued(controller)
        controller.handle(
            event: Fixtures.event(
                Fixtures.eventParams(
                    type: GatewayEvent.Kind.sessionInfo, sessionID: "runtime", seq: 1,
                    payload: .object(["pending": .array([Self.row("a1", 1, "queued")])]))))
        controller.handle(
            event: Fixtures.event(
                Fixtures.eventParams(
                    type: GatewayEvent.Kind.messageStart, sessionID: "runtime", seq: 2)))

        controller.connectionLost()
        await controller.connectionBecameReady(isReconnect: true)
        #expect(service.eventsSinceCalls.map(\.lastSeen) == [2])
        #expect(!controller.isWaitingForTurn)
        await controller.diagnosticFinishTrackerEvents()
        #expect(await fed.texts == ["ours", "ours"])
        let state = await controller.diagnosticTrackerState()
        #expect(state.pendingText == "ours")
        #expect(!state.busy)
        await controller.teardown()
    }

    /// The steering list opened the gate, but the turn our text joined
    /// completed before it (its complete was never fed): the `steered`
    /// settle says our turn is already over — idle, no notice.
    @Test func aSteeredSettleWithNoCompleteSinceTheSteerIsAlreadyOver() async throws {
        let fed = FedEvents()
        let controller = try await openedController(
            receipt: PromptSubmission(status: "queued", admissionID: "a1"), fed: fed)
        await submitQueued(controller)
        controller.handle(event: queue(Self.row("a1", 1, "queued")))
        controller.handle(event: queue(Self.row("a1", 1, "started", steering: true)))
        controller.handle(event: queue())
        controller.handle(event: settled("a1", "steered"))
        #expect(!controller.isWaitingForTurn)
        #expect(controller.notice == nil)

        // Later turns are not ours.
        controller.handle(event: start())
        controller.handle(event: delta("theirs"))
        await controller.diagnosticFinishTrackerEvents()
        #expect(await fed.types.isEmpty)
        let state = await controller.diagnosticTrackerState()
        #expect(!state.busy, "the tracker still waits for a turn that is over")
        #expect(state.pendingText == nil)
        await controller.teardown()
    }

    /// Steered while we never saw the steering list (its settle trails the
    /// joined turn's complete): the turn is already over.
    @Test func aSteeredSettleWhileStillQueuedIsAlreadyOver() async throws {
        let fed = FedEvents()
        let controller = try await openedController(
            receipt: PromptSubmission(status: "queued", admissionID: "a1"), fed: fed)
        await submitQueued(controller)
        controller.handle(event: queue(Self.row("a1", 1, "queued")))
        controller.handle(event: delta("theirs"))
        controller.handle(event: complete("theirs"))
        controller.handle(event: queue())
        controller.handle(event: settled("a1", "steered"))
        #expect(!controller.isWaitingForTurn)
        #expect(controller.notice == nil)
        await controller.diagnosticFinishTrackerEvents()
        #expect(await fed.types.isEmpty)
        #expect(await !controller.diagnosticTrackerState().busy)
        await controller.teardown()
    }

    /// After an admitted turn completes, other apps' turns are held
    /// (`.finished`); our next submit reopens the gate even when its start
    /// lands before its receipt.
    @Test func consecutiveAdmittedTurnsAreBothSpoken() async throws {
        let service = ScriptedSessionService()
        service.setAuthority(true)
        service.enqueueCreate(Fixtures.resumeResult(runtimeID: "runtime", storedID: "stored"))
        let fed = FedEvents()
        let calls = SubmissionIDLog()
        let secondGate = CallGate()
        let controller = makeWireController(service, fed: fed) { _, _, _, id in
            if await calls.record(id) == 0 {
                return PromptSubmission(status: "streaming", admissionID: "a1")
            }
            await secondGate.arrive()
            return PromptSubmission(status: "streaming", admissionID: "a2")
        }
        try await controller.openSession(mode: .create(cwd: nil, title: nil))

        controller.submitTextPrompt("first")
        await controller.textSubmissionTask?.value
        controller.handle(event: start())
        controller.handle(event: delta("first"))
        controller.handle(event: complete("first"))

        // Another app's claim while we are finished.
        controller.handle(event: start())
        controller.handle(event: queue(Self.row("b1", 1, "started")))
        controller.handle(event: delta("theirs"))
        controller.handle(event: complete("theirs"))

        controller.submitTextPrompt("second")
        await secondGate.waitUntilEntered()
        controller.handle(event: start())  // before the receipt
        controller.handle(event: delta("sec"))
        await secondGate.release()
        await controller.textSubmissionTask?.value
        controller.handle(event: delta("ond"))
        controller.handle(event: complete("second"))

        await controller.diagnosticFinishTrackerEvents()
        #expect(await fed.texts.allSatisfy { !$0.contains("theirs") })
        #expect(await fed.types == [
            GatewayEvent.Kind.messageStart, GatewayEvent.Kind.messageDelta,
            GatewayEvent.Kind.messageComplete,
            GatewayEvent.Kind.messageStart, GatewayEvent.Kind.messageDelta,
            GatewayEvent.Kind.messageDelta, GatewayEvent.Kind.messageComplete,
        ])
        #expect(await fed.texts == ["first", "first", "sec", "ond", "second"])
        let state = await controller.diagnosticTrackerState()
        #expect(state.pendingText == "first\n\nsecond")
        #expect(!state.busy)
        await controller.teardown()
    }

    /// MercuryKit 0.10.0 stamps frames with their admission: two queued voice
    /// prompts are both spoken, another app's turn between them is not, and
    /// a turn that starts before its receipt is fed once the receipt names it.
    @Test func stampedFramesAttributeEveryTurnByAdmission() async throws {
        let service = ScriptedSessionService()
        service.setAuthority(true)
        service.enqueueCreate(Fixtures.resumeResult(runtimeID: "runtime", storedID: "stored"))
        let fed = FedEvents()
        let calls = SubmissionIDLog()
        let thirdGate = CallGate()
        let controller = makeWireController(service, fed: fed) { _, _, _, id in
            switch await calls.record(id) {
            case 0: return PromptSubmission(status: "queued", admissionID: "a1")
            case 1: return PromptSubmission(status: "queued", admissionID: "a2")
            default:
                await thirdGate.arrive()
                return PromptSubmission(status: "streaming", admissionID: "a3")
            }
        }
        try await controller.openSession(mode: .create(cwd: nil, title: nil))
        func stamped(_ event: GatewayEvent, _ admission: String) -> GatewayEvent {
            var event = event
            event.admissionID = admission
            return event
        }

        controller.submitTextPrompt("first")
        await controller.textSubmissionTask?.value
        controller.submitTextPrompt("second")
        await controller.textSubmissionTask?.value

        for (admission, text) in [("a1", "one"), ("b1", "theirs"), ("a2", "two")] {
            controller.handle(event: stamped(start(), admission))
            controller.handle(event: stamped(delta(text), admission))
            controller.handle(event: stamped(complete(text), admission))
        }
        #expect(!controller.isWaitingForTurn)

        controller.submitTextPrompt("third")
        await thirdGate.waitUntilEntered()
        controller.handle(event: stamped(start(), "a3"))  // before the receipt
        controller.handle(event: stamped(delta("three"), "a3"))
        await thirdGate.release()
        await controller.textSubmissionTask?.value
        controller.handle(event: stamped(complete("three"), "a3"))

        await controller.diagnosticFinishTrackerEvents()
        #expect(await fed.texts.allSatisfy { !$0.contains("theirs") })
        #expect(await fed.events.filter { $0.type == GatewayEvent.Kind.messageDelta }.compactMap { $0.payload["text"]?.stringValue } == ["one", "two", "three"])
        let state = await controller.diagnosticTrackerState()
        #expect(state.pendingText == "one\n\ntwo\n\nthree")
        #expect(!state.busy)
        await controller.teardown()
    }

    /// Legacy wire: no admission ids. Everything before the next start
    /// belongs to the turn ahead; that start is ours.
    @Test func forwardedReceiptSkipsTheRunningTurn() async throws {
        let fed = FedEvents()
        let controller = try await openedController(
            receipt: PromptSubmission(status: nil, forwarded: true), fed: fed)
        controller.handle(event: start())  // the other app's turn, before ours
        await submitQueued(controller)
        #expect(controller.isWaitingForTurn)
        controller.handle(event: delta("theirs"))
        controller.handle(event: complete("theirs"))
        #expect(controller.isWaitingForTurn)
        controller.handle(event: start())
        #expect(!controller.isWaitingForTurn)
        controller.handle(event: delta("ours"))
        controller.handle(event: complete("ours"))

        await controller.diagnosticFinishTrackerEvents()
        #expect(await fed.texts.allSatisfy { !$0.contains("theirs") })
        #expect(await controller.diagnosticTrackerState().pendingText == "ours")
        await controller.teardown()
    }

    @Test func waitingClearsWhenTheNextSubmitThrows() async throws {
        let service = ScriptedSessionService()
        service.enqueueCreate(Fixtures.resumeResult(runtimeID: "runtime", storedID: "stored"))
        let calls = SubmissionIDLog()
        let controller = makeWireController(service) { _, _, _, id in
            if await calls.record(id) == 0 {
                return PromptSubmission(status: "queued", admissionID: "a1")
            }
            throw HermesError.notConnected
        }
        try await controller.openSession(mode: .create(cwd: nil, title: nil))
        controller.submitTextPrompt("queued")
        await controller.textSubmissionTask?.value
        #expect(controller.isWaitingForTurn)
        controller.submitTextPrompt("fails")
        await controller.textSubmissionTask?.value
        #expect(controller.failedText == "fails")
        #expect(!controller.isWaitingForTurn)
        await controller.teardown()
    }

    @Test func reattachResubmitReusesSubmissionID() async throws {
        let service = ScriptedSessionService()
        service.enqueueCreate(Fixtures.resumeResult(runtimeID: "runtime", storedID: "stored"))
        service.enqueueResume(Fixtures.resumeResult(runtimeID: "runtime-2", storedID: "stored"))
        let calls = SubmissionIDLog()
        let notLive = Self.notLive
        let controller = makeWireController(service) { _, _, _, id in
            if await calls.record(id) == 0 { throw notLive }
            return PromptSubmission(status: "streaming")
        }
        try await controller.openSession(mode: .create(cwd: nil, title: nil))

        controller.submitTextPrompt("hello")
        await controller.textSubmissionTask?.value
        #expect(controller.failedText == nil)
        var ids = await calls.ids
        try #require(ids.count == 2)
        #expect(!ids[0].isEmpty)
        #expect(ids[0] == ids[1])

        controller.submitTextPrompt("again")
        await controller.textSubmissionTask?.value
        ids = await calls.ids
        try #require(ids.count == 3)
        #expect(!ids[2].isEmpty)
        #expect(ids[2] != ids[0])
        await controller.teardown()
    }

    @Test func textSubmitOwnerBusyShowsAppCopy() async throws {
        let service = ScriptedSessionService()
        service.enqueueCreate(Fixtures.resumeResult(runtimeID: "runtime", storedID: "stored"))
        let error = refusal(HermesError.RefusalReason.sessionOwnerBusy)
        let controller = makeWireController(service) { _, _, _, _ in throw error }
        try await controller.openSession(mode: .create(cwd: nil, title: nil))
        controller.submitTextPrompt("busy")
        await controller.textSubmissionTask?.value
        #expect(
            controller.textSubmissionError
                == "Another app is running a turn in this chat and couldn't queue this. Send it again when that turn ends."
        )
        // Nothing was sent: retry stays offered.
        #expect(controller.failedText == "busy")
        #expect(!controller.isWaitingForTurn)
        await controller.teardown()
    }

    @Test func textSubmitOwnerUnconfirmedOffersNoRetry() async throws {
        let service = ScriptedSessionService()
        service.enqueueCreate(Fixtures.resumeResult(runtimeID: "runtime", storedID: "stored"))
        let error = refusal(HermesError.RefusalReason.sessionOwnerUnconfirmed)
        let controller = makeWireController(service) { _, _, _, _ in throw error }
        try await controller.openSession(mode: .create(cwd: nil, title: nil))
        controller.submitTextPrompt("maybe queued")
        await controller.textSubmissionTask?.value
        #expect(
            controller.textSubmissionError
                == "Delivery is uncertain: the app running this chat didn't confirm it. Check the conversation before sending again."
        )
        // It may already be queued with the owner: a retry could run it twice.
        #expect(controller.failedText == nil)
        await controller.teardown()
    }

    /// An explicit retry of the same failed text is the same send: it keeps
    /// the submission id, so an owner that did admit it admits it once.
    @Test func explicitRetryReusesTheSubmissionID() async throws {
        let service = ScriptedSessionService()
        service.enqueueCreate(Fixtures.resumeResult(runtimeID: "runtime", storedID: "stored"))
        let calls = SubmissionIDLog()
        let controller = makeWireController(service) { _, _, _, id in
            let index = await calls.record(id)
            if index == 0 || index == 2 { throw HermesError.connectionClosed("gone") }
            return PromptSubmission(status: "streaming")
        }
        try await controller.openSession(mode: .create(cwd: nil, title: nil))

        controller.submitTextPrompt("first")  // fails
        await controller.textSubmissionTask?.value
        controller.submitTextPrompt("first")  // explicit retry: succeeds
        await controller.textSubmissionTask?.value
        #expect(controller.failedText == nil)
        controller.submitTextPrompt("first")  // a new send of the same text: fails
        await controller.textSubmissionTask?.value
        controller.dismissFailedText()
        controller.submitTextPrompt("second")  // different text
        await controller.textSubmissionTask?.value

        let ids = await calls.ids
        try #require(ids.count == 4)
        #expect(ids[1] == ids[0], "the retry minted a new id")
        #expect(ids[2] != ids[1], "a successful send's id was reused")
        #expect(ids[3] != ids[2], "a different text reused the failed id")
        await controller.teardown()
    }

    // MARK: Idle voice on an authority (final review item 5)
    //
    // On an authority voice speaks only replies to its own prompts: idle, a
    // turn on the shared session is another app's, so it is held — never
    // fed, never spoken. The legacy wire keeps feeding it (no attribution).

    private func foreignTurn(_ controller: ConversationController) {
        controller.handle(event: start())
        controller.handle(event: delta("theirs"))
        controller.handle(event: complete("theirs"))
    }

    /// hermes v0.23 raises non-terminal `error` events inside a running turn
    /// (a model switch needing confirmation, a failed compression) and the
    /// turn carries on; only `message.complete` ends it. An error must not
    /// close our turn on an authority.
    @Test func anErrorInsideOurTurnDoesNotEndIt() async throws {
        let service = ScriptedSessionService()
        service.setAuthority(true)
        service.enqueueCreate(Fixtures.resumeResult(runtimeID: "runtime", storedID: "stored"))
        let fed = FedEvents()
        let controller = makeWireController(service, fed: fed) { _, _, _, _ in
            PromptSubmission(status: "streaming")
        }
        try await controller.openSession(mode: .create(cwd: nil, title: nil))

        controller.submitTextPrompt("mine")
        await controller.textSubmissionTask?.value
        controller.handle(event: start())
        controller.handle(event: turnEvent(GatewayEvent.Kind.error, ["message": .string("confirm model")]))
        controller.handle(event: delta("ours"))
        controller.handle(event: complete("ours"))
        await controller.diagnosticFinishTrackerEvents()

        #expect(await fed.types == [
            GatewayEvent.Kind.messageStart, GatewayEvent.Kind.error,
            GatewayEvent.Kind.messageDelta, GatewayEvent.Kind.messageComplete,
        ])
        await controller.teardown()
    }

    @Test func idleVoiceOnAnAuthorityDoesNotHearAnotherAppsTurn() async throws {
        let service = ScriptedSessionService()
        service.setAuthority(true)
        service.enqueueCreate(Fixtures.resumeResult(runtimeID: "runtime", storedID: "stored"))
        let fed = FedEvents()
        let controller = makeWireController(service, fed: fed) { _, _, _, _ in
            PromptSubmission(status: "streaming", admissionID: "a1")
        }
        try await controller.openSession(mode: .create(cwd: nil, title: nil))

        foreignTurn(controller)
        // A submit reopens as before: our own turn is spoken.
        controller.submitTextPrompt("mine")
        await controller.textSubmissionTask?.value
        controller.handle(event: start())
        controller.handle(event: delta("ours"))
        controller.handle(event: complete("ours"))
        await controller.diagnosticFinishTrackerEvents()

        #expect(await fed.texts == ["ours", "ours"])
        let state = await controller.diagnosticTrackerState()
        #expect(state.pendingText == "ours")
        #expect(!state.busy)
        await controller.teardown()
    }

    /// A session opened while another app's turn runs: the tracker does not
    /// take that turn as busy, or the mic would never open.
    @Test func openingAnAuthoritySessionMidTurnDoesNotAdoptIt() async throws {
        let service = ScriptedSessionService()
        service.setAuthority(true)
        service.enqueueCreate(
            Fixtures.resumeResult(runtimeID: "runtime", storedID: "stored", running: true))
        let fed = FedEvents()
        let controller = makeWireController(service, fed: fed) { _, _, _, _ in
            PromptSubmission(status: "streaming", admissionID: "a1")
        }
        try await controller.openSession(mode: .create(cwd: nil, title: nil))
        #expect(!(await controller.diagnosticTrackerState().busy))
        controller.handle(event: delta("theirs"))
        controller.handle(event: complete("theirs"))
        await controller.diagnosticFinishTrackerEvents()
        #expect(await fed.types.isEmpty)
        await controller.teardown()
    }

    @Test func afterAReconnectResetIdleVoiceStillHoldsAnotherAppsTurn() async throws {
        let service = ScriptedSessionService()
        service.setAuthority(true)
        service.enqueueCreate(Fixtures.resumeResult(runtimeID: "runtime", storedID: "stored"))
        service.enqueueResume(
            Fixtures.livePayload(
                runtimeID: "runtime", sessionKey: "stored", running: true,
                extra: ["stored_session_id": .string("stored"), "pending": .array([])]))
        let fed = FedEvents()
        let controller = makeWireController(service, fed: fed) { _, _, _, _ in
            PromptSubmission(status: "streaming", admissionID: "a1")
        }
        try await controller.openSession(mode: .create(cwd: nil, title: nil))
        controller.handle(event: GatewayEvent(
            type: GatewayEvent.Kind.sessionInfo, sessionID: "runtime", payload: [:], seq: 10))
        service.enqueueBatchFailure()
        controller.connectionLost()
        await controller.connectionBecameReady(isReconnect: true)
        #expect(service.eventsSinceCalls.map(\.lastSeen) == [10])
        // The snapshot's running turn is another app's: not adopted as busy.
        #expect(!(await controller.diagnosticTrackerState().busy))

        controller.handle(event: delta("theirs"))
        controller.handle(event: complete("theirs"))
        foreignTurn(controller)
        await controller.diagnosticFinishTrackerEvents()
        #expect(await fed.types.isEmpty)
        let state = await controller.diagnosticTrackerState()
        #expect(state.pendingText == nil)
        #expect(!state.busy)
        await controller.teardown()
    }

    @Test func afterAFailedSubmitIdleVoiceOnAnAuthorityHoldsAnotherAppsTurn() async throws {
        let service = ScriptedSessionService()
        service.setAuthority(true)
        service.enqueueCreate(Fixtures.resumeResult(runtimeID: "runtime", storedID: "stored"))
        let fed = FedEvents()
        let controller = makeWireController(service, fed: fed) { _, _, _, _ in
            throw HermesError.notConnected
        }
        try await controller.openSession(mode: .create(cwd: nil, title: nil))
        controller.submitTextPrompt("fails")
        await controller.textSubmissionTask?.value
        #expect(controller.failedText == "fails")

        foreignTurn(controller)
        await controller.diagnosticFinishTrackerEvents()
        #expect(await fed.types.isEmpty)
        await controller.teardown()
    }

    @Test func afterOurQueuedPromptIsCancelledIdleVoiceOnAnAuthorityHoldsTheNextTurn()
        async throws
    {
        let service = ScriptedSessionService()
        service.setAuthority(true)
        service.enqueueCreate(Fixtures.resumeResult(runtimeID: "runtime", storedID: "stored"))
        let fed = FedEvents()
        let controller = makeWireController(service, fed: fed) { _, _, _, _ in
            PromptSubmission(status: "queued", admissionID: "a1")
        }
        try await controller.openSession(mode: .create(cwd: nil, title: nil))
        await submitQueued(controller)
        controller.handle(event: queue(Self.row("a1", 1, "queued")))
        controller.handle(event: queue())
        controller.handle(event: settled("a1", "cancelled"))
        #expect(!controller.isWaitingForTurn)

        foreignTurn(controller)
        await controller.diagnosticFinishTrackerEvents()
        #expect(await fed.types.isEmpty)
        await controller.teardown()
    }

    /// The legacy wire has no attribution: idle voice still hears the
    /// session's turns, as before.
    @Test func legacyIdleVoiceStillHearsTheSessionsTurns() async throws {
        let service = ScriptedSessionService()
        service.enqueueCreate(Fixtures.resumeResult(runtimeID: "runtime", storedID: "stored"))
        let fed = FedEvents()
        let controller = makeWireController(service, fed: fed) { _, _, _, _ in
            PromptSubmission(status: "streaming")
        }
        try await controller.openSession(mode: .create(cwd: nil, title: nil))
        foreignTurn(controller)
        await controller.diagnosticFinishTrackerEvents()
        #expect(await fed.texts == ["theirs", "theirs"])
        #expect(await controller.diagnosticTrackerState().pendingText == "theirs")
        await controller.teardown()
    }

    // MARK: Waiting state is stored (final review item 8)

    /// `isWaitingForTurn` is observed by the views: it changes on the
    /// transitions only, not on every turn event the attribution classifies.
    @Test func waitingStateChangesOnlyOnTransitions() async throws {
        let controller = try await openedController(
            receipt: PromptSubmission(status: "queued", admissionID: "a1"))
        let changes = ObservationCounter()
        changes.track { _ = controller.isWaitingForTurn }
        controller.handle(event: delta("idle"))
        #expect(changes.count == 0, "a fed event invalidated isWaitingForTurn")

        await submitQueued(controller)
        #expect(changes.count == 1)
        changes.track { _ = controller.isWaitingForTurn }
        controller.handle(event: start())
        controller.handle(event: delta("theirs"))
        #expect(changes.count == 1, "a held event invalidated isWaitingForTurn")
        await controller.teardown()
    }
}

/// Counts `withObservationTracking` invalidations of whatever `track` reads.
@MainActor
private final class ObservationCounter {
    private(set) var count = 0

    func track(_ read: @escaping @MainActor () -> Void) {
        withObservationTracking {
            read()
        } onChange: { [weak self] in
            MainActor.assumeIsolated { self?.count += 1 }
        }
    }
}

/// The turn events the tracker was fed, in order.
private actor FedEvents {
    private(set) var events: [GatewayEvent] = []
    func record(_ event: GatewayEvent) { events.append(event) }
    var types: [String] { events.map(\.type) }
    var texts: [String] { events.compactMap { $0.payload["text"]?.stringValue } }
}

/// Every `submissionID` the seam saw, in call order.
private actor SubmissionIDLog {
    private(set) var ids: [String] = []

    /// Returns this call's zero-based index.
    func record(_ id: String) -> Int {
        ids.append(id)
        return ids.count - 1
    }
}
