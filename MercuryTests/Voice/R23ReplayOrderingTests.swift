import Foundation
import MercuryKit
import Testing

/// A resume snapshot predates the replay. Reconciling from it last could
/// erase a new question or restore one already answered, and the watermark
/// suppresses redelivery. Verify the post-batch activation before applying events.
@MainActor
@Suite("R23 resume snapshot vs replay ordering")
struct R23ReplayOrderingTests {

    static let runtimeID = "rt1"
    static let storedID = "st1"
    static let watermark = 10

    /// A controller with a live session open at `watermark`, exactly as it
    /// would be just before the socket dropped.
    private func openedController(
        service: ScriptedSessionService,
        speech: RecordingSpeech = RecordingSpeech(),
        pendingClarify: JSONValue? = nil
    ) async throws -> ConversationController {
        service.enqueueResume(
            Fixtures.resumeResult(
                runtimeID: Self.runtimeID, storedID: Self.storedID,
                pendingClarify: pendingClarify))
        let controller = makeController(service: service, speech: speech)
        try await controller.openSession(mode: .resume(storedID: Self.storedID))
        // Everything up to `watermark` was seen before the outage.
        controller.handle(
            event: Fixtures.event(
                Fixtures.messageComplete(sessionID: Self.runtimeID, seq: Self.watermark)))
        return controller
    }

    /// The reconnect's `session.resume` answer.
    private func enqueueReconnectResume(
        _ service: ScriptedSessionService,
        pendingApproval: JSONValue? = nil,
        pendingClarify: JSONValue? = nil
    ) {
        service.enqueueResume(
            Fixtures.resumeResult(
                runtimeID: Self.runtimeID, storedID: Self.storedID,
                pendingApproval: pendingApproval, pendingClarify: pendingClarify))
    }

    /// The post-batch `session.activate` answer for the same session.
    private func enqueuePromptRead(
        _ service: ScriptedSessionService,
        status: String = "idle",
        pendingApproval: JSONValue? = nil,
        pendingClarify: JSONValue? = nil
    ) {
        service.enqueueActivation(
            Fixtures.activateResult(
                runtimeID: Self.runtimeID, sessionKey: Self.storedID, status: status,
                pendingApproval: pendingApproval, pendingClarify: pendingClarify))
    }

    @Test(arguments: [true, false])
    func lateColdResumeRespectsAnotherOwner(adopted: Bool) async throws {
        let service = ScriptedSessionService()
        let controller = try await openedController(service: service)
        service.enqueueResume(Fixtures.resumeResult(runtimeID: "new", storedID: Self.storedID))
        let gate = CallGate()
        service.resumeGate = gate
        let ready = Task { await controller.connectionBecameReady(isReconnect: true) }
        await gate.waitUntilEntered()
        await controller.teardown()
        controller.isHeldElsewhere = { claims in adopted && claims.contains(.runtime("new")) }
        await gate.release()
        await ready.value
        #expect(service.closedIDs == (adopted ? [Self.runtimeID] : [Self.runtimeID, "new"]))
    }

    // MARK: An older snapshot must not clear a newly replayed prompt

    @Test("a question raised during the outage is on screen after the reconnect")
    func replayedClarifyIsNotClearedByTheOlderSnapshot() async throws {
        let service = ScriptedSessionService()
        let controller = try await openedController(service: service)

        // The resume snapshot was taken before the agent asked; the question
        // is in the replay batch and still pending at the post-batch read.
        enqueueReconnectResume(service)
        service.enqueueBatch(
            Fixtures.replayBatch([
                Fixtures.clarifyRequest(
                    sessionID: Self.runtimeID, seq: 11, requestID: "q1",
                    question: "Which branch?")
            ]))
        enqueuePromptRead(
            service, status: "waiting",
            pendingClarify: Fixtures.clarifyPayload(requestID: "q1", question: "Which branch?"))

        await controller.connectionBecameReady(isReconnect: true)

        #expect(controller.clarify?.requestID == "q1")
        #expect(controller.clarify?.question == "Which branch?")
        #expect(service.eventsSinceCalls.map(\.lastSeen) == [Self.watermark, 11])
        // The prompt read is taken after the batch, not instead of it.
        #expect(service.activatedIDs == [Self.runtimeID])
        await controller.teardown()
    }

    @Test("an approval raised during the outage is on screen after the reconnect")
    func replayedApprovalIsNotClearedByTheOlderSnapshot() async throws {
        let service = ScriptedSessionService()
        let controller = try await openedController(service: service)

        enqueueReconnectResume(service)
        service.enqueueBatch(
            Fixtures.replayBatch([
                Fixtures.approvalRequest(
                    sessionID: Self.runtimeID, seq: 11, command: "rm -rf /tmp/build",
                    requestID: "a1")
            ]))
        enqueuePromptRead(
            service,
            pendingApproval: Fixtures.approvalPayload(
                command: "rm -rf /tmp/build", requestID: "a1"))

        await controller.connectionBecameReady(isReconnect: true)

        #expect(controller.approval?.command == "rm -rf /tmp/build")
        #expect(controller.approval?.requestID == "a1")
        await controller.teardown()
    }

    // MARK: An older snapshot must not resurrect a resolved prompt

    @Test("a question answered during the outage is not put back on screen")
    func expiredClarifyIsNotResurrectedByTheOlderSnapshot() async throws {
        let service = ScriptedSessionService()
        let controller = try await openedController(service: service)

        // The resume snapshot still lists q1; the expiry is newer, and the
        // post-batch read agrees nothing is pending.
        enqueueReconnectResume(
            service,
            pendingClarify: Fixtures.clarifyPayload(requestID: "q1", question: "Which branch?"))
        service.enqueueBatch(
            Fixtures.replayBatch([
                Fixtures.clarifyExpire(sessionID: Self.runtimeID, seq: 11, requestID: "q1")
            ]))
        enqueuePromptRead(service)

        await controller.connectionBecameReady(isReconnect: true)

        #expect(controller.clarify == nil)
        await controller.teardown()
    }

    @Test("a superseded approval is not restored over the newer one")
    func supersededApprovalIsNotRestoredByTheOlderSnapshot() async throws {
        let service = ScriptedSessionService()
        let controller = try await openedController(service: service)

        enqueueReconnectResume(
            service, pendingApproval: Fixtures.approvalPayload(command: "git status"))
        service.enqueueBatch(
            Fixtures.replayBatch([
                Fixtures.approvalRequest(
                    sessionID: Self.runtimeID, seq: 11, command: "git push --force",
                    requestID: "a2")
            ]))
        enqueuePromptRead(
            service,
            pendingApproval: Fixtures.approvalPayload(
                command: "git push --force", requestID: "a2"))

        await controller.connectionBecameReady(isReconnect: true)

        #expect(controller.approval?.command == "git push --force")
        await controller.teardown()
    }

    /// The counterexample that defeats every scheme which classifies replayed
    /// frames against a marker taken *before* them: the client is at
    /// watermark 10 and drops; the agent registers approval A; another client
    /// approves A before A's frame is emitted (the gateway appends to the
    /// queue, releases the lock, runs the `pre_approval_request` hook, and
    /// only then emits); A's frame is stamped seq 11. On reconnect the resume
    /// snapshot has no pending approval and the batch carries A at seq 11, so
    /// "frames above the snapshot win" shows a dead sheet.
    ///
    /// Reading prompt state after the batch answers it without a rule: the
    /// read happens after the resolution, so it reports nothing pending.
    @Test("an approval resolved before its own frame does not open a dead sheet")
    func approvalResolvedBeforeItsFrameIsNotPresented() async throws {
        let service = ScriptedSessionService()
        let controller = try await openedController(service: service)

        enqueueReconnectResume(service)
        service.enqueueBatch(
            Fixtures.replayBatch([
                Fixtures.approvalRequest(
                    sessionID: Self.runtimeID, seq: 11, command: "rm -rf /", requestID: "a3")
            ]))
        enqueuePromptRead(service)  // A was answered; nothing is pending.

        await controller.connectionBecameReady(isReconnect: true)

        #expect(controller.approval == nil)
        await controller.teardown()
    }

    // MARK: A request racing the prompt read — before and after it

    @Test("a request that reaches the read is presented once, not twice")
    func requestArrivingBeforeThePromptReadIsPresentedOnce() async throws {
        let service = ScriptedSessionService()
        let controller = try await openedController(service: service)

        enqueueReconnectResume(service)
        service.enqueueBatch(
            Fixtures.replayBatch([
                Fixtures.messageComplete(sessionID: Self.runtimeID, seq: 11)
            ]))
        // The read is taken after the frame was emitted, so it lists a1 too.
        enqueuePromptRead(
            service,
            pendingApproval: Fixtures.approvalPayload(command: "deploy", requestID: "a1"))

        let gate = CallGate()
        service.activateGate = gate
        let ready = Task { await controller.connectionBecameReady(isReconnect: true) }
        await gate.waitUntilEntered()
        // The live frame for the same approval, held until the drain. Its
        // command differs only so the assertion can tell the two copies
        // apart — a real duplicate is identical.
        controller.handle(
            event: Fixtures.event(
                Fixtures.approvalRequest(
                    sessionID: Self.runtimeID, seq: 12, command: "deploy-live",
                    requestID: "a1")))
        await gate.release()
        await ready.value

        // "deploy" means the drain recognised a1 as the sheet already up and
        // left it alone; a second presentation would have bumped the response
        // epoch (discarding an answer in flight) and re-spoken the notice.
        #expect(controller.approval?.command == "deploy")
        #expect(controller.approval?.requestID == "a1")
        await controller.teardown()
    }

    @Test("a request that misses the read is still presented by the drain")
    func requestArrivingAfterThePromptReadIsStillPresented() async throws {
        let service = ScriptedSessionService()
        let controller = try await openedController(service: service)

        enqueueReconnectResume(service)
        service.enqueueBatch(
            Fixtures.replayBatch([
                Fixtures.messageComplete(sessionID: Self.runtimeID, seq: 11)
            ]))
        // Read taken before the request was registered: nothing pending.
        enqueuePromptRead(service)

        let gate = CallGate()
        service.activateReturnGate = gate
        let ready = Task { await controller.connectionBecameReady(isReconnect: true) }
        await gate.waitUntilEntered()
        controller.handle(
            event: Fixtures.event(
                Fixtures.approvalRequest(
                    sessionID: Self.runtimeID, seq: 12, command: "later", requestID: "a4")))
        await gate.release()
        await ready.value

        // The read cleared the sheets; the held frame is newer than the read
        // and must not be dropped by that clear.
        #expect(controller.approval?.command == "later")
        await controller.teardown()
    }

    // MARK: The prompt read fails — the batch must leave no trace

    @Test("a failed prompt read discards the batch and keeps the resume snapshot")
    func failedPromptReadDiscardsTheBatch() async throws {
        let service = ScriptedSessionService()
        let controller = try await openedController(service: service)

        enqueueReconnectResume(
            service, pendingApproval: Fixtures.approvalPayload(command: "make install"))
        service.enqueueBatch(
            Fixtures.replayBatch([
                Fixtures.clarifyRequest(
                    sessionID: Self.runtimeID, seq: 11, requestID: "q-batch",
                    question: "From the batch?"),
                Fixtures.messageComplete(sessionID: Self.runtimeID, seq: 12, text: "batched"),
            ]))
        // The runtime session went away between the two calls (4001), or the
        // backend does not have the method at all.
        service.enqueueActivationFailure(
            HermesError.rpcError(code: 4001, message: "session not found", data: nil))

        let gate = CallGate()
        service.resumeGate = gate
        let ready = Task { await controller.connectionBecameReady(isReconnect: true) }
        await gate.waitUntilEntered()
        // A live frame at the same seq as one the batch carried. On the
        // fallback path the batch is never applied, so the watermark never
        // advanced past it and this must still be applied on the drain.
        controller.handle(
            event: Fixtures.event(
                Fixtures.clarifyRequest(
                    sessionID: Self.runtimeID, seq: 11, requestID: "q-live",
                    question: "From the socket?")))
        await gate.release()
        await ready.value

        // The resume snapshot is the only prompt authority on this path.
        #expect(controller.approval?.command == "make install")
        // Nothing from the batch reached the UI…
        #expect(!controller.devMessages.contains { $0.text == "batched" })
        // …and the held frame was neither dropped nor swallowed by a
        // watermark the discarded batch would have advanced.
        #expect(controller.clarify?.requestID == "q-live")
        await controller.teardown()
    }

    // MARK: Identity and epoch across the read

    @Test("a prompt read for a different session incarnation is refused")
    func startedAtMismatchRoutesToTheFallback() async throws {
        let service = ScriptedSessionService()
        let controller = try await openedController(service: service)

        enqueueReconnectResume(
            service, pendingApproval: Fixtures.approvalPayload(command: "make install"))
        service.enqueueBatch(
            Fixtures.replayBatch([
                Fixtures.messageComplete(sessionID: Self.runtimeID, seq: 11, text: "batched")
            ]))
        // Same short runtime id, reminted for a different session inside one
        // process: the batch belongs to the earlier one.
        service.enqueueActivation(
            Fixtures.activateResult(
                runtimeID: Self.runtimeID, sessionKey: Self.storedID,
                startedAt: 1_700_009_999))

        await controller.connectionBecameReady(isReconnect: true)

        #expect(controller.approval?.command == "make install")
        #expect(!controller.devMessages.contains { $0.text == "batched" })
        await controller.teardown()
    }

    @Test("a backend restart discovered after the prompt read is refused")
    func epochChangeAcrossThePromptReadRoutesToTheFallback() async throws {
        let service = ScriptedSessionService()
        let controller = try await openedController(service: service)

        enqueueReconnectResume(
            service, pendingApproval: Fixtures.approvalPayload(command: "make install"))
        service.enqueueBatch(
            Fixtures.replayBatch([
                Fixtures.messageComplete(sessionID: Self.runtimeID, seq: 11, text: "batched")
            ]))
        enqueuePromptRead(service)
        // The epoch the fetch-time checks saw is gone by the time the read
        // answers, so nothing may be applied across it.
        service.setEpochAfterActivate("epoch-2")

        await controller.connectionBecameReady(isReconnect: true)

        #expect(controller.approval?.command == "make install")
        #expect(!controller.devMessages.contains { $0.text == "batched" })
        await controller.teardown()
    }

    @Test("an unrecognised prompt-read payload is refused, not read as empty")
    func malformedPromptReadRoutesToTheFallback() async throws {
        let service = ScriptedSessionService()
        let controller = try await openedController(service: service)

        enqueueReconnectResume(
            service, pendingApproval: Fixtures.approvalPayload(command: "make install"))
        service.enqueueBatch(
            Fixtures.replayBatch([
                Fixtures.messageComplete(sessionID: Self.runtimeID, seq: 11, text: "batched")
            ]))
        // Envelope field the builder always writes is missing: this is an
        // unvalidated shape, which is a different thing from a valid payload
        // with no pending prompts.
        service.enqueueActivation(
            .object([
                "session_id": .string(Self.runtimeID),
                "started_at": .number(1_700_000_000),
                "status": .string("idle"),
                "running": .bool(false),
            ]))

        await controller.connectionBecameReady(isReconnect: true)

        #expect(controller.approval?.command == "make install")
        #expect(!controller.devMessages.contains { $0.text == "batched" })
        await controller.teardown()
    }

    /// The envelope can be perfect and the prompt field still unusable. A
    /// *present* pending key is the backend asserting something is pending,
    /// so a value the sheet decoders cannot read is an unvalidated shape —
    /// and the two failure modes are the exact damage R23 is about: a
    /// clarify with no `request_id` decodes to nil and clears the live
    /// sheet, and a non-object approval presents a sheet with nothing in it.
    @Test("a clarify with no request id is refused, not read as answered")
    func presentButUnusableClarifyRoutesToTheFallback() async throws {
        let service = ScriptedSessionService()
        let controller = try await openedController(
            service: service,
            pendingClarify: Fixtures.clarifyPayload(requestID: "q0", question: "Old?"))
        #expect(controller.clarify?.requestID == "q0")

        enqueueReconnectResume(
            service,
            pendingClarify: Fixtures.clarifyPayload(requestID: "q0", question: "Old?"))
        service.enqueueBatch(
            Fixtures.replayBatch([
                Fixtures.messageComplete(sessionID: Self.runtimeID, seq: 11, text: "batched")
            ]))
        enqueuePromptRead(
            service, status: "waiting",
            pendingClarify: .object(["question": .string("Which branch?")]))

        await controller.connectionBecameReady(isReconnect: true)

        // The still-pending question survives, on the resume snapshot's
        // authority, and the batch is discarded with the read.
        #expect(controller.clarify?.requestID == "q0")
        #expect(!controller.devMessages.contains { $0.text == "batched" })
        await controller.teardown()
    }

    @Test("a non-object approval is refused, not presented as an empty sheet")
    func presentButUnusableApprovalRoutesToTheFallback() async throws {
        let service = ScriptedSessionService()
        let controller = try await openedController(service: service)

        enqueueReconnectResume(
            service, pendingApproval: Fixtures.approvalPayload(command: "make install"))
        service.enqueueBatch(
            Fixtures.replayBatch([
                Fixtures.messageComplete(sessionID: Self.runtimeID, seq: 11, text: "batched")
            ]))
        enqueuePromptRead(service, pendingApproval: .string("make install"))

        await controller.connectionBecameReady(isReconnect: true)

        #expect(controller.approval?.command == "make install")
        #expect(!controller.devMessages.contains { $0.text == "batched" })
        await controller.teardown()
    }

    // MARK: Absent pending keys are a valid answer, not a missing one

    @Test("a waiting snapshot with no pending keys clears the sheets")
    func absentPendingKeysAreTreatedAsNothingPending() async throws {
        let service = ScriptedSessionService()
        let controller = try await openedController(
            service: service,
            pendingClarify: Fixtures.clarifyPayload(requestID: "q0", question: "Old?"))
        #expect(controller.clarify?.requestID == "q0")

        enqueueReconnectResume(
            service,
            pendingClarify: Fixtures.clarifyPayload(requestID: "q0", question: "Old?"))
        service.enqueueBatch(
            Fixtures.replayBatch([
                Fixtures.messageComplete(sessionID: Self.runtimeID, seq: 11, text: "batched")
            ]))
        // `status: waiting` with neither pending key is a legitimate state —
        // another blocking prompt family (secret/sudo/terminal.read/tour)
        // sets the status, and only `clarify.request` populates
        // `pending_clarify`. It must not be read as a malformed response.
        enqueuePromptRead(service, status: "waiting")

        await controller.connectionBecameReady(isReconnect: true)

        #expect(controller.clarify == nil)
        #expect(controller.approval == nil)
        // The batch was applied, so this took the replay path rather than
        // failing the read.
        #expect(controller.devMessages.contains { $0.text == "batched" })
        await controller.teardown()
    }

    // MARK: Paths with no usable replay

    @Test("a truncated batch skips the prompt read entirely")
    func truncatedBatchSkipsThePromptRead() async throws {
        let service = ScriptedSessionService()
        let controller = try await openedController(service: service)

        enqueueReconnectResume(
            service, pendingApproval: Fixtures.approvalPayload(command: "make install"))
        service.enqueueBatch(
            Fixtures.replayBatch(
                [Fixtures.messageComplete(sessionID: Self.runtimeID, seq: 11, text: "batched")],
                truncated: true))

        await controller.connectionBecameReady(isReconnect: true)

        #expect(service.activatedIDs.isEmpty)
        #expect(controller.approval?.command == "make install")
        #expect(!controller.devMessages.contains { $0.text == "batched" })
        await controller.teardown()
    }

    @Test("without a replay contract the resume snapshot stays authoritative")
    func snapshotIsAuthoritativeWhenReplayIsUnavailable() async throws {
        let service = ScriptedSessionService()
        let controller = try await openedController(service: service)

        enqueueReconnectResume(
            service, pendingApproval: Fixtures.approvalPayload(command: "make install"))
        service.enqueueBatchFailure()

        await controller.connectionBecameReady(isReconnect: true)

        #expect(service.activatedIDs.isEmpty)
        #expect(controller.approval?.command == "make install")
        await controller.teardown()
    }

    // MARK: Preservation

    @Test("a prompt only the registry knows about is still adopted")
    func registryOnlyApprovalIsStillAdopted() async throws {
        let service = ScriptedSessionService()
        let controller = try await openedController(service: service)

        enqueueReconnectResume(service)
        service.enqueueBatch(
            Fixtures.replayBatch([
                Fixtures.messageComplete(sessionID: Self.runtimeID, seq: 11)
            ]))
        enqueuePromptRead(
            service, pendingApproval: Fixtures.approvalPayload(command: "sudo reboot"))

        await controller.connectionBecameReady(isReconnect: true)

        #expect(controller.approval?.command == "sudo reboot")
        await controller.teardown()
    }

    @Test("a sheet the registry no longer lists is still cleared")
    func staleSheetIsStillCleared() async throws {
        let service = ScriptedSessionService()
        let controller = try await openedController(
            service: service,
            pendingClarify: Fixtures.clarifyPayload(requestID: "q0", question: "Old?"))
        #expect(controller.clarify?.requestID == "q0")

        enqueueReconnectResume(service)
        service.enqueueBatch(
            Fixtures.replayBatch([
                Fixtures.messageComplete(sessionID: Self.runtimeID, seq: 11)
            ]))
        enqueuePromptRead(service)

        await controller.connectionBecameReady(isReconnect: true)

        #expect(controller.clarify == nil)
        await controller.teardown()
    }

    @Test("a pending question survives a successful or unavailable recheck", arguments: [true, false])
    func newerLiveEventStillAppliesAfterTheDrain(recheck: Bool) async throws {
        let service = ScriptedSessionService()
        let controller = try await openedController(service: service)

        enqueueReconnectResume(service)
        service.enqueueBatch(
            Fixtures.replayBatch([
                Fixtures.clarifyRequest(
                    sessionID: Self.runtimeID, seq: 11, requestID: "q1", question: "Old?")
            ]))
        enqueuePromptRead(
            service, pendingClarify: Fixtures.clarifyPayload(requestID: "q1", question: "Old?"))

        if recheck {
            enqueuePromptRead(
                service, pendingClarify: Fixtures.clarifyPayload(requestID: "q2", question: "New?"))
        }
        let gate = CallGate()
        service.resumeGate = gate
        let ready = Task { await controller.connectionBecameReady(isReconnect: true) }
        await gate.waitUntilEntered()
        controller.handle(
            event: Fixtures.event(
                Fixtures.clarifyRequest(
                    sessionID: Self.runtimeID, seq: 12, requestID: "q2", question: "New?")))
        await gate.release()
        await ready.value

        #expect(controller.clarify?.requestID == "q2")
        await controller.teardown()
    }

    @Test("a legacy prompt answered during the read stays closed", arguments: [false, true])
    func resolvedPromptStaysClosed(approval: Bool) async throws {
        let service = ScriptedSessionService()
        let controller = try await openedController(service: service)
        enqueueReconnectResume(service)
        service.enqueueBatch(Fixtures.replayBatch([
            Fixtures.messageComplete(sessionID: Self.runtimeID, seq: 11)
        ]))
        enqueuePromptRead(service)
        enqueuePromptRead(service)
        let ask = approval
            ? Fixtures.approvalRequest(sessionID: Self.runtimeID, seq: 12, command: "make", requestID: "a1")
            : Fixtures.clarifyRequest(sessionID: Self.runtimeID, seq: 12, requestID: "q1", question: "Answered?")
        // The update pump delivers the socket copy only after resume returns.
        service.enqueueBatch(Fixtures.replayBatch([ask]))
        await controller.connectionBecameReady(isReconnect: true)

        #expect(service.activatedIDs == [Self.runtimeID, Self.runtimeID])
        controller.handle(event: Fixtures.event(ask))  // duplicate still fails the seq gate
        #expect(controller.clarify == nil)
        #expect(controller.approval == nil)
        await controller.teardown()
    }

    @Test("a question arriving during the recheck survives its empty snapshot")
    func questionDuringRecheckSurvives() async throws {
        let service = ScriptedSessionService()
        let controller = try await openedController(service: service)
        enqueueReconnectResume(service)
        service.enqueueBatch(Fixtures.replayBatch([
            Fixtures.messageComplete(sessionID: Self.runtimeID, seq: 11)
        ]))
        enqueuePromptRead(service)
        enqueuePromptRead(service)
        let first = CallGate()
        let second = CallGate()
        service.activateReturnGate = first
        let ready = Task { await controller.connectionBecameReady(isReconnect: true) }
        await first.waitUntilEntered()
        controller.handle(event: Fixtures.event(Fixtures.clarifyRequest(
            sessionID: Self.runtimeID, seq: 12, requestID: "old", question: "Old?")))
        service.activateReturnGate = second
        await first.release()
        await second.waitUntilEntered()
        controller.handle(event: Fixtures.event(Fixtures.clarifyRequest(
            sessionID: Self.runtimeID, seq: 13, requestID: "new", question: "New?")))
        await second.release()
        await ready.value
        #expect(controller.clarify?.requestID == "new")
        await controller.teardown()
    }
}
