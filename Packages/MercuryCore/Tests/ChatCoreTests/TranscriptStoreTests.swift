import Foundation
import Testing
import MercuryKit

@testable import ChatCore

private func serverRequest(_ id: String, _ method: String, _ params: String, session: String = "ab12cd34")
    -> GatewayEvent
{
    var object = json(params).objectValue ?? [:]
    object["session_id"] = .string(session)
    return GatewayEvent(serverRequest: ServerRequest(id: id, method: method, params: .object(object)))
}

private func connectionPayload(op: String, seq: Int, settled: Bool? = nil) -> String {
    let settledField = settled.map { #", "settled": \#($0)"# } ?? ""
    return #"{"op_id": "\#(op)", "seq": \#(seq), "deadline_at": 1790000000, "timeout_seconds": 600, "targets": [{"name": "linear", "kind": "mcp", "action": "install", "state": "pending"}]\#(settledField)}"#
}

@MainActor
@Suite("TranscriptStore reduction")
struct TranscriptStoreTests {
    @Test func turnOutcomeFollowsTheLastReply() {
        let store = TranscriptStore()
        for (status, outcome) in [
            ("complete", TranscriptStore.TurnOutcome.finished), ("error", .failed), ("interrupted", .stopped),
        ] {
            store.apply(event("message.start", "{}"))
            #expect(store.lastTurnOutcome == nil)
            store.apply(event("message.complete", #"{"status": "\#(status)", "text": "x"}"#))
            store.apply(event("session.info", #"{"running": false}"#))
            #expect(store.lastTurnOutcome == outcome)
        }
        // The end of this one was missed.
        store.setRunning(true)
        store.setRunning(false)
        #expect(store.lastTurnOutcome == nil)
    }

    @Test func unsavedReplyAddsTheServersWarning() {
        let store = TranscriptStore()
        store.appendUserMessage("hello")
        store.apply(event("message.start"))
        store.apply(event(
            "message.complete",
            #"{"text": "Hi!", "status": "complete", "unsaved": "disk", "warning": "Reply not saved: disk full."}"#))
        let notices = store.items.compactMap { item -> SystemNotice? in
            if case .notice(let notice) = item { return notice } else { return nil }
        }
        #expect(notices.map(\.text) == ["Reply not saved: disk full."])
        #expect(notices.first?.level == .error)
        // The reply itself still shows.
        #expect(store.items.contains { if case .assistant(let b) = $0 { b.text == "Hi!" } else { false } })
    }

    @Test func unsavedReplyWithoutAWarningUsesTheFallback() {
        let store = TranscriptStore()
        store.apply(event("message.start"))
        store.apply(event("message.complete", #"{"text": "Hi!", "status": "complete", "unsaved": "disk"}"#))
        #expect(store.items.contains {
            if case .notice(let n) = $0 { n.text == TranscriptStore.unsavedReplyNotice } else { false }
        })
    }

    @Test func savedReplyAddsNoNotice() {
        let store = TranscriptStore()
        store.apply(event("message.start"))
        store.apply(event("message.complete", #"{"text": "Hi!", "status": "complete", "warning": ""}"#))
        #expect(!store.items.contains { if case .notice = $0 { true } else { false } })
    }

    @Test func streamsASimpleTurn() {
        let store = TranscriptStore()
        store.appendUserMessage("hello")
        store.apply(event("session.info", #"{"running": true}"#))
        store.apply(event("message.start"))
        store.apply(event("message.delta", #"{"text": "Hel"}"#))
        store.apply(event("message.delta", #"{"text": "lo!"}"#))
        #expect(store.running)
        guard case .assistant(let streaming) = store.items.last else {
            Issue.record("expected assistant bubble")
            return
        }
        #expect(streaming.text == "Hello!")
        #expect(streaming.isStreaming)

        store.apply(event("message.complete", #"{"text": "Hello!", "status": "ok"}"#))
        store.apply(event("session.info", #"{"running": false}"#))
        #expect(!store.running)
        guard case .assistant(let done) = store.items.last else {
            Issue.record("expected assistant bubble")
            return
        }
        #expect(!done.isStreaming)
        #expect(done.error == nil)
        #expect(store.items.count == 2)
    }

    // The backend marks a turn running without saying so: at turn start it
    // emits only `message.start`, and the one turn-bound `session.info` is
    // the settle at the end (#83; tui_gateway/prompt_turn.py).

    @Test func messageStartMarksTheTurnRunningUntilItSettles() {
        let store = TranscriptStore()
        store.appendUserMessage("write a paragraph")
        store.apply(event("message.start"))
        #expect(store.running)

        store.apply(event("tool.start", #"{"tool_id": "t1", "name": "terminal"}"#))
        store.apply(
            serverRequest(
                "srq-ddddddddddd1", "approval",
                #"{"request_id": "ap1", "command": "ls", "allow_permanent": false}"#))
        #expect(store.running)
        #expect(store.pendingApproval != nil)

        // Not the end of the turn: it can chain.
        store.apply(event("message.complete", #"{"text": "Done.", "status": "ok"}"#))
        #expect(store.running)

        store.apply(event("session.info", #"{"running": false}"#))
        #expect(!store.running)
        #expect(store.pendingApproval == nil)
        let toolRows = store.items.compactMap { item -> ToolActivity? in
            if case .tool(let row) = item { return row }
            return nil
        }
        #expect(toolRows.count == 1)
        #expect(toolRows.allSatisfy { !$0.isRunning })
    }

    @Test func lateTurnEventsDoNotRestartASettledTurn() {
        let store = TranscriptStore()
        store.apply(event("message.start"))
        store.apply(event("session.info", #"{"running": false}"#))
        store.apply(event("message.delta", #"{"text": "late"}"#))
        store.apply(event("message.complete", #"{"text": "late", "status": "ok"}"#))
        store.apply(event("tool.complete", #"{"tool_id": "t9", "name": "terminal"}"#))
        store.apply(event("session.usage", #"{"usage": {"input": 1, "output": 1}}"#))
        store.apply(event("session.info", #"{"title": "Renamed"}"#))
        #expect(!store.running)
    }

    @Test func aChainedTurnAfterTheSettleRunsAgain() {
        let store = TranscriptStore()
        store.apply(event("message.start"))
        store.apply(event("message.complete", #"{"text": "One.", "status": "ok"}"#))
        store.apply(event("session.info", #"{"running": false}"#))
        // A queued prompt or goal follow-up: the gateway settles, then
        // starts the next turn with its own message.start.
        store.apply(event("message.start"))
        #expect(store.running)
        store.apply(event("session.info", #"{"running": false}"#))
        #expect(!store.running)
    }

    @Test func userEchoCounterTracksLiveEchoesOnly() {
        let store = TranscriptStore()
        #expect(store.userEchoCounter == 0)
        // Live echoes bump the counter — the transcript view keys its
        // snap-to-bottom on it (items.count coalescing can hide the echo).
        store.appendUserMessage("first")
        #expect(store.userEchoCounter == 1)
        store.restoreQueuedPrompt("queued while busy")
        #expect(store.userEchoCounter == 2)
        // Hydration replaces history without bumping: a reconnect must not
        // yank a reader who scrolled away back to the bottom.
        store.hydrate([
            TranscriptMessage(json: json(#"{"role": "user", "content": "old", "id": 1}"#))!,
            TranscriptMessage(json: json(#"{"role": "assistant", "content": "reply", "id": 2}"#))!,
        ])
        #expect(store.userEchoCounter == 2)
    }

    @Test func reasoningAccumulatesSeparately() {
        let store = TranscriptStore()
        store.apply(event("message.start"))
        store.apply(event("reasoning.delta", #"{"text": "thinking "}"#))
        store.apply(event("thinking.delta", #"{"text": "harder"}"#))
        store.apply(event("message.delta", #"{"text": "answer"}"#))
        guard case .assistant(let bubble) = store.items.last else {
            Issue.record("expected assistant bubble")
            return
        }
        #expect(bubble.reasoning == "thinking harder")
        #expect(bubble.text == "answer")
    }

    @Test func interimSealsAndNextDeltaOpensNewBubble() throws {
        let store = TranscriptStore()
        store.apply(event("message.start"))
        store.apply(event("message.delta", #"{"text": "first"}"#))
        store.apply(event("message.interim", #"{"text": "first", "already_streamed": true}"#))
        store.apply(event("message.delta", #"{"text": "second"}"#))
        let bubbles = replies(store)
        try #require(bubbles.count == 2)
        #expect(bubbles[0].text == "first")
        #expect(bubbles[0].isInterim)
        #expect(!bubbles[0].isStreaming)
        #expect(bubbles[1].text == "second")
        #expect(bubbles[1].isStreaming)
    }

    @Test func interimWithoutStreamedTextSetsText() {
        let store = TranscriptStore()
        store.apply(event("message.start"))
        store.apply(event("message.interim", #"{"text": "commentary", "already_streamed": false}"#))
        guard case .assistant(let bubble) = store.items.last else {
            Issue.record("expected assistant bubble")
            return
        }
        #expect(bubble.text == "commentary")
    }

    @Test func toolGeneratingIsHintNotRow() {
        let store = TranscriptStore()
        store.apply(event("tool.generating", #"{"name": "terminal"}"#))
        #expect(store.generatingToolName == "terminal")
        #expect(store.items.isEmpty)

        store.apply(
            event(
                "tool.start",
                #"{"tool_id": "t1", "name": "terminal", "context": "ls", "args_text": "{\"cmd\": \"ls\"}"}"#
            ))
        #expect(store.generatingToolName == nil)
        guard case .tool(let row) = store.items.last else {
            Issue.record("expected tool row")
            return
        }
        #expect(row.isRunning)
        #expect(row.name == "terminal")
        #expect(row.context == "ls")

        store.apply(
            event(
                "tool.complete",
                #"{"tool_id": "t1", "name": "terminal", "summary": "listed 4 files", "duration_s": 1.2, "result_text": "a b c d"}"#
            ))
        guard case .tool(let done) = store.items.last else {
            Issue.record("expected tool row")
            return
        }
        #expect(!done.isRunning)
        #expect(done.summary == "listed 4 files")
        #expect(done.durationSeconds == 1.2)
        #expect(done.resultText == "a b c d")
    }

    @Test func toolCompleteWithoutStartCreatesCollapsedRow() {
        // Reconnect mid-turn: the start event was on the dead socket.
        let store = TranscriptStore()
        store.apply(
            event("tool.complete", #"{"tool_id": "t9", "name": "web", "summary": "fetched"}"#))
        guard case .tool(let row) = store.items.last else {
            Issue.record("expected tool row")
            return
        }
        #expect(!row.isRunning)
        #expect(row.summary == "fetched")
    }

    @Test func errorCompleteKeepsPartialText() {
        let store = TranscriptStore()
        store.apply(event("message.start"))
        store.apply(event("message.delta", #"{"text": "partial answer"}"#))
        store.apply(
            event(
                "message.complete",
                #"{"text": "partial answer", "status": "error", "error": "provider 500", "partial": true}"#
            ))
        guard case .assistant(let bubble) = store.items.last else {
            Issue.record("expected assistant bubble")
            return
        }
        #expect(bubble.text == "partial answer")
        #expect(bubble.error == "provider 500")
        #expect(store.lastError == "provider 500")
    }

    // Contract ≥ 7: blocking prompts arrive as server requests, routed onto
    // the event stream by MercuryKit (`GatewayEvent(serverRequest:)`), and
    // are withdrawn by `request.cancel`. Chat requires contract 7 (#27, M2),
    // so the contract-6 `<kind>.request` events are no longer handled.

    @Test func blockingPromptsSurfaceAndClearOnTurnEnd() {
        let store = TranscriptStore()
        store.apply(
            serverRequest(
                "srq-aaaaaaaaaaa1", "approval",
                #"{"request_id": "ap1", "command": "rm -rf build", "allow_permanent": false}"#))
        #expect(store.pendingApproval?.command == "rm -rf build")
        #expect(store.pendingApproval?.choices == ["once", "session", "deny"])
        #expect(store.pendingApproval?.serverRequestID == "srq-aaaaaaaaaaa1")

        store.apply(serverRequest("srq-aaaaaaaaaaa2", "clarify", #"{"question": "Which env?"}"#))
        #expect(store.pendingClarify?.question == "Which env?")
        #expect(store.pendingClarify?.requestID == "srq-aaaaaaaaaaa2")

        store.apply(serverRequest("srq-aaaaaaaaaaa3", "sudo", #"{"command": "apt install jq"}"#))
        #expect(store.pendingSudo?.command == "apt install jq")

        store.apply(
            serverRequest(
                "srq-aaaaaaaaaaa4", "secret", #"{"env_var": "OPENAI_API_KEY", "prompt": "API key?"}"#))
        #expect(store.pendingSecret?.envVar == "OPENAI_API_KEY")

        store.apply(event("session.info", #"{"running": false}"#))
        #expect(store.pendingApproval == nil)
        #expect(store.pendingClarify == nil)
        #expect(store.pendingSudo == nil)
        #expect(store.pendingSecret == nil)
    }

    @Test func batchClarifyKeepsItsQuestions() {
        let store = TranscriptStore()
        store.apply(
            serverRequest(
                "srq-bbbbbbbbbbb1", "clarify",
                #"{"questions": [{"qid": "q1", "question": "Env?", "choices": ["dev", "prod"]}, {"qid": "q2", "question": "Branch?"}]}"#
            ))
        #expect(store.pendingClarify?.questions.map(\.qid) == ["q1", "q2"])
        #expect(store.pendingClarify?.requestID == "srq-bbbbbbbbbbb1")
    }

    /// A request method Chat doesn't answer never becomes a card, even if
    /// one reaches the store (MercuryKit leaves those for other clients).
    @Test func unknownServerRequestMethodsShowNothing() {
        let store = TranscriptStore()
        store.apply(serverRequest("srq-ccccccccccc1", "vault.read", #"{"path": "notes"}"#))
        #expect(store.pendingApproval == nil)
        #expect(store.pendingClarify == nil)
        #expect(store.pendingSudo == nil)
        #expect(store.pendingSecret == nil)
    }

    @Test func requestCancelClearsOnlyTheMatchingCard() {
        let store = TranscriptStore()
        store.apply(serverRequest("srq-ddddddddddd1", "clarify", #"{"question": "A?"}"#))
        store.apply(
            serverRequest("srq-ddddddddddd2", "approval", #"{"request_id": "ap1", "command": "ls"}"#))

        store.apply(event("request.cancel", #"{"id": "srq-other0000000", "method": "clarify", "reason": "timeout"}"#))
        #expect(store.pendingClarify != nil)
        #expect(store.pendingApproval != nil)

        store.apply(event("request.cancel", #"{"id": "srq-ddddddddddd1", "method": "clarify", "reason": "timeout"}"#))
        #expect(store.pendingClarify == nil)
        #expect(store.pendingApproval != nil)

        // Approval is cancelled by its server-request id, not its request_id.
        store.apply(event("request.cancel", #"{"id": "ap1", "method": "approval", "reason": "resolved"}"#))
        #expect(store.pendingApproval != nil)
        store.apply(event("request.cancel", #"{"id": "srq-ddddddddddd2", "method": "approval", "reason": "resolved"}"#))
        #expect(store.pendingApproval == nil)
    }

    /// #94: an authoritative `open_requests` snapshot is the whole set the
    /// backend still waits on — a card it doesn't list was resolved while
    /// we weren't listening and must go, per kind, by server-request id.
    @Test func reconcilingKeepsListedCardsAndClearsTheRest() {
        let store = TranscriptStore()
        store.apply(
            serverRequest("srq-fffffffffff1", "approval", #"{"request_id": "ap1", "command": "ls"}"#))
        store.apply(serverRequest("srq-fffffffffff2", "clarify", #"{"question": "A?"}"#))
        store.apply(serverRequest("srq-fffffffffff3", "sudo", #"{"command": "apt install jq"}"#))
        store.apply(
            serverRequest("srq-fffffffffff4", "secret", #"{"env_var": "KEY", "prompt": "Key?"}"#))

        store.reconcileServerRequests(keeping: ["srq-fffffffffff1", "srq-fffffffffff3"])
        #expect(store.pendingApproval?.serverRequestID == "srq-fffffffffff1")
        #expect(store.pendingClarify == nil)
        #expect(store.pendingSudo?.serverRequestID == "srq-fffffffffff3")
        #expect(store.pendingSecret == nil)

        store.reconcileServerRequests(keeping: ["srq-fffffffffff2", "srq-fffffffffff4"])
        #expect(store.pendingApproval == nil)
        #expect(store.pendingSudo == nil)
    }

    @Test(arguments: ["approval", "clarify", "sudo", "secret"])
    func reconcilingAnEmptySnapshotClearsEachKind(_ method: String) {
        let store = TranscriptStore()
        let params =
            switch method {
            case "approval": #"{"request_id": "ap1", "command": "ls"}"#
            case "clarify": #"{"question": "A?"}"#
            case "sudo": #"{"command": "ls"}"#
            default: #"{"env_var": "KEY", "prompt": "Key?"}"#
            }
        store.apply(serverRequest("srq-ggggggggggg1", method, params))
        let shown = [
            store.pendingApproval?.serverRequestID, store.pendingClarify?.requestID,
            store.pendingSudo?.serverRequestID, store.pendingSecret?.serverRequestID,
        ].compactMap { $0 }
        #expect(shown == ["srq-ggggggggggg1"])

        store.reconcileServerRequests(keeping: ["srq-ggggggggggg1"])
        #expect(store.pendingApproval != nil || store.pendingClarify != nil
            || store.pendingSudo != nil || store.pendingSecret != nil)

        store.reconcileServerRequests(keeping: [])
        #expect(store.pendingApproval == nil)
        #expect(store.pendingClarify == nil)
        #expect(store.pendingSudo == nil)
        #expect(store.pendingSecret == nil)
    }

    /// Nothing pending: reconciling is a no-op, and it never touches the
    /// connection card, which `pending_connection` owns, not `open_requests`.
    @Test func reconcilingLeavesNothingPendingAndTheConnectionCardAlone() {
        let store = TranscriptStore()
        store.reconcileServerRequests(keeping: [])
        #expect(store.pendingApproval == nil)
        #expect(store.pendingClarify == nil)

        store.apply(event("connection.request", connectionPayload(op: "op-1", seq: 1)))
        store.reconcileServerRequests(keeping: [])
        #expect(store.pendingConnection?.opID == "op-1")
    }

    @Test func staleResponseCannotClearNewerPrompt() {
        // Actor reentrancy: while response A's RPC is in flight, request B
        // replaces the pending prompt — A's confirmation must not clear B.
        let store = TranscriptStore()
        store.apply(serverRequest("srq-eeeeeeeeeee1", "clarify", #"{"question": "A?"}"#))
        store.apply(serverRequest("srq-eeeeeeeeeee2", "clarify", #"{"question": "B?"}"#))
        store.clearClarify(requestID: "srq-eeeeeeeeeee1")
        #expect(store.pendingClarify?.requestID == "srq-eeeeeeeeeee2")
        store.clearClarify(requestID: "srq-eeeeeeeeeee2")
        #expect(store.pendingClarify == nil)

        store.apply(
            serverRequest("srq-eeeeeeeeeee3", "approval", #"{"request_id": "ap1", "command": "rm old"}"#))
        let first = store.pendingApproval!
        store.apply(
            serverRequest("srq-eeeeeeeeeee4", "approval", #"{"request_id": "ap2", "command": "rm new"}"#))
        store.clearApproval(matching: first)
        #expect(store.pendingApproval?.command == "rm new")
        store.clearApproval(matching: store.pendingApproval!)
        #expect(store.pendingApproval == nil)
    }

    @Test func connectionRequestLifecycle() {
        let store = TranscriptStore()
        store.apply(event("connection.request", connectionPayload(op: "op-1", seq: 1)))
        #expect(store.pendingConnection?.opID == "op-1")
        #expect(store.pendingConnection?.targets.map(\.name) == ["linear"])

        // A transition that doesn't settle keeps the card; so does another
        // operation settling.
        store.apply(event("connection.update", connectionPayload(op: "op-1", seq: 2, settled: false)))
        #expect(store.pendingConnection != nil)
        store.apply(event("connection.update", connectionPayload(op: "op-other", seq: 9, settled: true)))
        #expect(store.pendingConnection != nil)

        store.apply(event("connection.update", connectionPayload(op: "op-1", seq: 3, settled: true)))
        #expect(store.pendingConnection == nil)

        // Cleared at end of turn like every blocking prompt.
        store.apply(event("connection.request", connectionPayload(op: "op-2", seq: 1)))
        store.apply(event("session.info", #"{"running": false}"#))
        #expect(store.pendingConnection == nil)
    }

    @Test func aConnectionRequestMissingRequiredFieldsShowsNothing() {
        let store = TranscriptStore()
        store.apply(event("connection.request", #"{"op_id": "op-1", "targets": []}"#))
        #expect(store.pendingConnection == nil)
    }

    /// The contract-6 prompt events are no longer handled: a backend that
    /// still sends them is below Chat's minimum contract.
    @Test func contract6PromptEventsAreIgnored() {
        let store = TranscriptStore()
        store.apply(event("approval.request", #"{"command": "ls", "request_id": "ap1"}"#))
        store.apply(event("clarify.request", #"{"request_id": "c1", "question": "A?"}"#))
        #expect(store.pendingApproval == nil)
        #expect(store.pendingClarify == nil)
    }

    @Test func usageSnapshotsReplaceNotSum() {
        // The server's usage counters are session-cumulative on BOTH
        // message.complete and the mid-turn session.usage ticks — the second
        // snapshot already contains the first turn's tokens.
        let store = TranscriptStore()
        store.apply(
            event(
                "message.complete",
                #"{"text": "a", "usage": {"calls": 1, "input": 100, "output": 20, "total": 120}}"#
            ))
        store.apply(
            event(
                "message.complete",
                #"{"text": "b", "usage": {"calls": 2, "input": 300, "output": 60, "total": 360}}"#
            ))
        #expect(store.sessionUsage?.calls == 2)
        #expect(store.sessionUsage?.totalTokens == 360)
    }

    @Test func sessionUsageTicksUpdateLiveSnapshot() {
        let store = TranscriptStore()
        store.apply(
            event(
                "session.usage",
                #"{"usage": {"calls": 1, "input": 50, "output": 10, "total": 60, "context_used": 8000, "context_max": 128000, "context_percent": 6}}"#
            ))
        #expect(store.sessionUsage?.totalTokens == 60)
        #expect(store.sessionUsage?.contextPercent == 6)
        #expect(store.sessionUsage?.contextMax == 128000)
        // A malformed tick must not wipe the last good snapshot.
        store.apply(event("session.usage", #"{}"#))
        #expect(store.sessionUsage?.totalTokens == 60)
    }

    @Test func sessionInfoMetadataAndLazySkip() {
        let store = TranscriptStore()
        store.apply(event("session.info", #"{"lazy": true, "title": "placeholder"}"#))
        #expect(store.title == nil)

        store.apply(
            event(
                "session.info",
                #"{"title": "Fix the bug", "model": "hermes-4", "profile_name": "work", "stored_session_id": "20260811_120000_ab12", "running": true}"#
            ))
        #expect(store.title == "Fix the bug")
        #expect(store.model == "hermes-4")
        #expect(store.profileName == "work")
        #expect(store.storedSessionID == "20260811_120000_ab12")
        #expect(store.running)
    }

    @Test func aSeededTitleFillsInUntilSessionInfoSuppliesOne() {
        let store = TranscriptStore()
        store.seedTitle("")
        store.seedTitle(nil)
        #expect(store.title == nil)

        store.apply(event("session.info", #"{"lazy": true, "title": "placeholder"}"#))
        store.seedTitle("Parent chat #2")
        #expect(store.title == "Parent chat #2")

        store.seedTitle("Something else")  // never replaces a title
        #expect(store.title == "Parent chat #2")

        store.apply(event("session.info", #"{"title": "Fix the bug"}"#))
        #expect(store.title == "Fix the bug")  // session.info wins
        store.seedTitle("Parent chat #2")
        #expect(store.title == "Fix the bug")
    }

    @Test func unknownEventsAreTolerated() {
        let store = TranscriptStore()
        store.apply(event("pet.changed", #"{"mood": "happy"}"#))
        store.apply(event("some.future.event"))
        #expect(store.items.isEmpty)
    }

    @Test func subagentFlattensToLabeledRow() {
        let store = TranscriptStore()
        store.apply(
            event(
                "subagent.start",
                #"{"subagent_id": "sa1", "goal": "research the API", "task_count": 2, "task_index": 0}"#
            ))
        guard case .tool(let row) = store.items.last else {
            Issue.record("expected subagent row")
            return
        }
        #expect(row.isRunning)
        #expect(row.subagentLabel == "Subagent 1/2")
        #expect(row.context == "research the API")

        store.apply(
            event(
                "subagent.tool",
                #"{"subagent_id": "sa1", "tool_name": "web", "tool_preview": "GET /docs"}"#))
        guard case .tool(let progress) = store.items.last else {
            Issue.record("missing subagent progress")
            return
        }
        #expect(progress.id == row.id)
        #expect(progress.context == "web: GET /docs")
        #expect(progress.isRunning)
        store.apply(
            event(
                "subagent.complete",
                #"{"subagent_id": "sa1", "summary": "found 3 endpoints", "duration_seconds": 8.5}"#
            ))
        guard case .tool(let done) = store.items.last else {
            Issue.record("expected subagent row")
            return
        }
        #expect(!done.isRunning)
        #expect(done.summary == "found 3 endpoints")
        #expect(done.durationSeconds == 8.5)
    }

    @Test func echoCarriesAttachments() {
        let store = TranscriptStore()
        let attachment = MessageAttachment(
            id: "att-1", kind: .image, filename: "photo.jpg",
            previewData: Data([0xFF, 0xD8]))
        store.appendUserMessage("look at this", attachments: [attachment], state: .sending)
        guard case .user(let message) = store.items.last else {
            Issue.record("expected user echo")
            return
        }
        #expect(message.attachments == [attachment])
        #expect(message.sendState == .sending)
    }
}

@MainActor
@Suite("TranscriptStore hydration")
struct TranscriptHydrationTests {
    @Test func hydratesBasicTranscript() {
        let store = TranscriptStore()
        store.hydrate(
            transcriptRows(
                """
                [{"id": 1, "role": "user", "content": "hi"},
                 {"id": 2, "role": "assistant", "content": "hello", "reasoning": "greet"},
                 {"id": 3, "role": "tool", "tool_name": "terminal", "context": "ls", "content": "files"},
                 {"id": 4, "role": "system", "content": "internal"}]
                """))
        #expect(store.items.count == 3)  // system row dropped
        guard case .assistant(let bubble) = store.items[1] else {
            Issue.record("expected assistant")
            return
        }
        #expect(bubble.reasoning == "greet")
        #expect(bubble.rowID == 2)
    }

    /// A rewind reload (checkpoint restore that removed the newest turn):
    /// the page is the whole truth, so a turn that streamed live and is no
    /// longer on it goes; a prompt not yet accepted stays. The default
    /// hydrate keeps that live turn, as it always has.
    @Test func replacingHydrateDropsTheLiveTurnButKeepsUnsentPrompts() {
        func liveTurn(_ store: TranscriptStore) {
            store.hydrate(transcriptRows(#"[{"id": 1, "role": "user", "content": "first ask"}, {"id": 2, "role": "assistant", "content": "first reply"}]"#))
            store.appendUserMessage("second ask")
            store.apply(event("message.start", #"{"turn_id": "t2"}"#))
            store.apply(event("tool.start", #"{"tool_id": "c1", "name": "terminal", "context": "ls"}"#))
            store.apply(event("tool.complete", #"{"tool_id": "c1", "name": "terminal", "result": "files"}"#))
            store.apply(event("message.delta", #"{"text": "second reply"}"#))
            store.apply(event("message.complete", #"{"text": "second reply", "status": "complete"}"#))
            store.apply(event("session.info", #"{"running": false}"#))
            store.appendUserMessage("never sent", state: .failed)
        }
        let rewound = transcriptRows(#"[{"id": 1, "role": "user", "content": "first ask"}, {"id": 2, "role": "assistant", "content": "first reply"}]"#)
        func texts(_ store: TranscriptStore) -> [String] {
            store.items.compactMap { item in
                switch item {
                case .user(let m): return "u:" + m.text
                case .assistant(let m): return "a:" + m.text
                case .tool: return "tool"
                case .notice: return nil
                }
            }
        }

        let kept = TranscriptStore()
        liveTurn(kept)
        kept.hydrate(rewound)
        #expect(texts(kept).contains("u:second ask"))
        #expect(texts(kept).contains("a:second reply"))

        let replaced = TranscriptStore()
        liveTurn(replaced)
        #expect(!replaced.running)
        replaced.hydrate(rewound, replacingLive: true)
        #expect(texts(replaced) == ["u:first ask", "a:first reply", "u:never sent"])
        #expect(replaced.items.count == 3)  // the live turn's header notice is gone too
        guard case .user(let failed) = replaced.items[2] else {
            Issue.record("expected the failed echo last")
            return
        }
        #expect(failed.sendState == .failed)

        // The store keeps working: the next live turn appends after the page.
        replaced.apply(event("message.start", #"{"turn_id": "t3"}"#))
        replaced.apply(event("message.delta", #"{"text": "third"}"#))
        #expect(texts(replaced).last == "a:third")
        // A later default hydrate still reconciles against the new prefix.
        replaced.apply(event("message.complete", #"{"text": "third", "status": "complete"}"#))
        replaced.apply(event("session.info", #"{"running": false}"#))
        replaced.hydrate(rewound + transcriptRows(#"[{"id": 3, "role": "assistant", "content": "third"}]"#))
        #expect(texts(replaced) == ["u:first ask", "a:first reply", "a:third", "u:never sent"])
    }

    @Test func hydrationDropsPersistedLiveEchoesKeepsStreaming() {
        let store = TranscriptStore()
        store.appendUserMessage("hi")
        store.apply(event("message.start"))
        store.apply(event("message.delta", #"{"text": "streaming still"}"#))

        // Re-hydration after reconnect: the user row is now persisted, the
        // assistant turn is still inflight.
        store.hydrate(transcriptRows(#"[{"id": 1, "role": "user", "content": "hi"}]"#))

        #expect(store.items.count == 2)
        guard case .user(let user) = store.items[0] else {
            Issue.record("expected hydrated user row first")
            return
        }
        #expect(user.rowID == 1)
        guard case .assistant(let bubble) = store.items[1] else {
            Issue.record("expected surviving live bubble")
            return
        }
        #expect(bubble.isStreaming)
        #expect(bubble.text == "streaming still")

        // The still-open bubble must keep receiving deltas after re-index.
        store.apply(event("message.delta", #"{"text": " more"}"#))
        guard case .assistant(let updated) = store.items[1] else {
            Issue.record("expected assistant")
            return
        }
        #expect(updated.text == "streaming still more")
    }

    @Test func prependOlderPagesAndDedupes() {
        let store = TranscriptStore()
        store.hydrate(transcriptRows(#"[{"id": 10, "role": "user", "content": "recent"}]"#))
        store.prependOlder(
            transcriptRows(
                """
                [{"id": 8, "role": "user", "content": "older"},
                 {"id": 10, "role": "user", "content": "recent"}]
                """))
        #expect(store.items.count == 2)
        guard case .user(let first) = store.items[0] else {
            Issue.record("expected user row")
            return
        }
        #expect(first.rowID == 8)
    }

    @Test func reconnectRestoreDoesNotDuplicateInflightTurn() {
        // Stream part of a turn, drop the socket, re-hydrate, and restore the
        // same inflight snapshot: exactly one user/assistant pair remains.
        let store = TranscriptStore()
        store.appendUserMessage("do the thing")
        store.apply(event("message.start"))
        store.apply(event("message.delta", #"{"text": "working on"}"#))

        // Reconnect: the user row persisted server-side; the turn is inflight.
        store.hydrate(transcriptRows(#"[{"id": 1, "role": "user", "content": "do the thing"}]"#))
        store.restoreInflight(
            user: "do the thing", assistant: "working on it", streaming: true)

        #expect(store.items.count == 2)
        guard case .user(let user) = store.items[0] else {
            Issue.record("expected single user row")
            return
        }
        #expect(user.text == "do the thing")
        guard case .assistant(let bubble) = store.items[1] else {
            Issue.record("expected single assistant bubble")
            return
        }
        // The snapshot is authoritative for text emitted while the socket
        // was down (missed deltas are never replayed): it extends the
        // streamed prefix, so the missing suffix is appended.
        #expect(bubble.text == "working on it")
        #expect(bubble.isStreaming)

        // The surviving bubble must still receive deltas.
        store.apply(event("message.delta", #"{"text": " now"}"#))
        guard case .assistant(let updated) = store.items[1] else {
            Issue.record("expected assistant")
            return
        }
        #expect(updated.text == "working on it now")
    }

    @Test func turnCompletedOfflineDropsStalePartialBubble() {
        // The turn finished while the socket was down: hydration already
        // carries the persisted final reply, and resume reports idle with
        // no inflight payload — the stale partial must not linger.
        let store = TranscriptStore()
        store.appendUserMessage("question")
        store.apply(event("message.start"))
        store.apply(event("message.delta", #"{"text": "final ans"}"#))

        store.hydrate(
            transcriptRows(
                """
                [{"id": 1, "role": "user", "content": "question"},
                 {"id": 2, "role": "assistant", "content": "final answer"}]
                """))
        store.setRunning(false)

        let assistants = replies(store)
        #expect(assistants.count == 1)
        #expect(assistants[0].text == "final answer")
        #expect(!assistants[0].isStreaming)
        #expect(store.items.count == 2)
    }

    @Test func setRunningFalseSealsUnmatchedSurvivor() {
        // The partial can't be lined up with the persisted reply (not a
        // prefix) — it survives, but must at least stop claiming to stream.
        let store = TranscriptStore()
        store.apply(event("message.start"))
        store.apply(event("message.delta", #"{"text": "some other tangent"}"#))
        store.hydrate(transcriptRows(#"[{"id": 2, "role": "assistant", "content": "final answer"}]"#))
        store.setRunning(false)

        let sealed = replies(store)
        #expect(sealed.map(\.text) == ["final answer", "some other tangent"])
        #expect(sealed.map(\.isStreaming) == [false, false])
        #expect(!store.running)
    }

    @Test func snapshotRestoresTextEmittedWhileDisconnected() {
        // Hermes kept generating while the socket was down; the resume
        // snapshot is the only carrier of the missing suffix.
        let store = TranscriptStore()
        store.appendUserMessage("question")
        store.apply(event("message.start"))
        store.apply(event("message.delta", #"{"text": "working"}"#))

        store.hydrate(transcriptRows("[]"))
        store.restoreInflight(
            user: "question", assistant: "working while offline", streaming: true)

        guard case .assistant(let bubble) = store.items.last else {
            Issue.record("expected assistant bubble")
            return
        }
        #expect(bubble.text == "working while offline")
        #expect(bubble.isStreaming)
    }

    @Test func snapshotSuffixRespectsToolBoundaryBubbles() {
        // The snapshot is the whole turn's text; bubbles sealed at tool
        // boundaries already hold their parts — only the suffix past the
        // rendered total may be appended, and only to the open bubble.
        let store = TranscriptStore()
        store.appendUserMessage("go")
        store.apply(event("message.start"))
        store.apply(event("message.delta", #"{"text": "first. "}"#))
        store.apply(event("tool.start", #"{"tool_id": "t1", "name": "terminal"}"#))
        store.apply(event("tool.complete", #"{"tool_id": "t1", "summary": "ran"}"#))
        store.apply(event("message.delta", #"{"text": "second"}"#))

        store.hydrate(transcriptRows("[]"))
        store.restoreInflight(
            user: "go", assistant: "first. second half", streaming: true)

        let assistants = replies(store)
        #expect(assistants.map(\.text) == ["first. ", "second half"])
        #expect(assistants.last?.isStreaming == true)
    }

    @Test func unalignableSnapshotKeepsStreamedText() {
        let store = TranscriptStore()
        store.apply(event("message.start"))
        store.apply(event("message.delta", #"{"text": "alpha"}"#))
        store.restoreInflight(user: "", assistant: "beta gamma", streaming: true)

        guard case .assistant(let bubble) = store.items.last else {
            Issue.record("expected assistant bubble")
            return
        }
        #expect(bubble.text == "alpha")
        #expect(bubble.isStreaming)
    }

    @Test func duplicateCorrectionsInSnapshotAppendOnce() {
        let store = TranscriptStore()
        store.restoreInflight(
            user: "base", corrections: ["same correction", "same correction"],
            assistant: "", streaming: true)

        let userTexts = users(store).map(\.text)
        #expect(userTexts == ["base", "same correction"])
    }

    @Test func sealedReplyMatchAdoptsSnapshotError() {
        // The reply sealed just before the drop; the snapshot carries the
        // turn's error — it must attach to the existing bubble, not vanish
        // (and no twin bubble may appear).
        let store = TranscriptStore()
        store.appendUserMessage("hi")
        store.apply(event("message.start"))
        store.apply(event("message.delta", #"{"text": "done"}"#))
        store.apply(event("message.complete", #"{"text": "done", "status": "ok"}"#))

        store.hydrate(transcriptRows("[]"))
        store.restoreInflight(
            user: "hi", assistant: "done", streaming: false, error: "provider died")

        let assistants = replies(store)
        #expect(assistants.count == 1)
        #expect(assistants[0].error == "provider died")
        #expect(store.lastError == "provider died")
    }

    @Test func reconnectRestoreSkipsCorrectionsAlreadyEchoed() {
        let store = TranscriptStore()
        store.appendUserMessage("do the thing")
        store.appendUserMessage("actually use option B")
        store.apply(event("message.start"))
        store.apply(event("message.delta", #"{"text": "ok"}"#))

        store.hydrate(transcriptRows("[]"))
        store.restoreInflight(
            user: "do the thing", corrections: ["actually use option B"],
            assistant: "ok", streaming: true)

        let userTexts = users(store).map(\.text)
        #expect(userTexts == ["do the thing", "actually use option B"])
        #expect(store.items.count == 3)
    }

    @Test func freshRestoreStillAppendsInflightTurn() {
        // App relaunch: nothing on screen yet — restore must build the turn.
        let store = TranscriptStore()
        store.hydrate(transcriptRows(#"[{"id": 1, "role": "user", "content": "earlier"}]"#))
        store.restoreInflight(
            user: "new prompt", assistant: "partial reply", streaming: true)

        #expect(store.items.count == 3)
        guard case .assistant(let bubble) = store.items[2] else {
            Issue.record("expected restored bubble")
            return
        }
        #expect(bubble.text == "partial reply")
        #expect(bubble.isStreaming)
    }

    @Test func restoreWithSealedReplyAlreadyPresentDoesNotAppendTwin() {
        // The turn finished (bubble sealed) right as the socket dropped; the
        // resume snapshot carries the same final text with streaming=false.
        let store = TranscriptStore()
        store.appendUserMessage("hi")
        store.apply(event("message.start"))
        store.apply(event("message.delta", #"{"text": "done"}"#))
        store.apply(event("message.complete", #"{"text": "done", "status": "ok"}"#))

        store.hydrate(transcriptRows("[]"))
        store.restoreInflight(user: "hi", assistant: "done", streaming: false)

        let bubbles = store.items.filter {
            if case .assistant = $0 { return true }
            return false
        }
        #expect(bubbles.count == 1)
    }

    @Test func restoreAfterToolStartDoesNotDuplicateAssistantText() {
        // Reconnect lands after tool.start sealed the bubble but before any
        // post-tool delta: the tool row is last, so neither the open-bubble
        // nor the sealed-last reconciliation path applies. The snapshot text
        // is already fully rendered — nothing may be appended (#9).
        let store = TranscriptStore()
        store.appendUserMessage("go")
        store.apply(event("message.start"))
        store.apply(event("message.delta", #"{"text": "first"}"#))
        store.apply(event("tool.start", #"{"tool_id": "t1", "name": "terminal"}"#))

        store.hydrate(transcriptRows("[]"))
        store.restoreInflight(user: "go", assistant: "first", streaming: true)

        let assistants = replies(store)
        #expect(assistants.map(\.text) == ["first"])

        // A post-tool delta still opens a fresh bubble below the tool row.
        store.apply(event("message.delta", #"{"text": "second"}"#))
        guard case .assistant(let post) = store.items.last else {
            Issue.record("expected post-tool bubble")
            return
        }
        #expect(post.text == "second")
    }

    @Test func restoreAfterToolStartAppendsOnlySnapshotSuffix() {
        // Same boundary, but the snapshot carries text emitted while the
        // socket was down — only the suffix past the rendered total may
        // appear, in a new streaming bubble below the tool row.
        let store = TranscriptStore()
        store.appendUserMessage("go")
        store.apply(event("message.start"))
        store.apply(event("message.delta", #"{"text": "first"}"#))
        store.apply(event("tool.start", #"{"tool_id": "t1", "name": "terminal"}"#))

        store.hydrate(transcriptRows("[]"))
        store.restoreInflight(user: "go", assistant: "firstsecond", streaming: true)

        let assistants = replies(store)
        #expect(assistants.map(\.text) == ["first", "second"])
        #expect(assistants.last?.isStreaming == true)
        guard case .tool = store.items[2] else {
            Issue.record("expected tool row between the segments")
            return
        }
    }

    @Test func restoreWithPersistedMidTurnSegmentsAppendsOnlySuffix() {
        // A mid-turn redirect (message sent while the agent runs) persists
        // the partial reply and the correction as rows. On reconnect the
        // hydrated turn already shows them; the snapshot concatenates the
        // whole turn and must not be appended verbatim below the correction
        // (#5: "my message appears again under the latest response").
        let store = TranscriptStore()
        store.hydrate(
            transcriptRows(
                """
                [{"id": 1, "role": "user", "content": "build it"},
                 {"id": 2, "role": "assistant", "content": "part one. "},
                 {"id": 3, "role": "user", "content": "use option B"}]
                """))
        store.restoreInflight(
            user: "build it", corrections: ["use option B"],
            assistant: "part one. part two", streaming: true)

        let userTexts = users(store).map(\.text)
        #expect(userTexts == ["build it", "use option B"])

        let assistants = replies(store)
        #expect(assistants.map(\.text) == ["part one. ", "part two"])
        // The suffix renders BELOW the correction, matching emission order.
        guard case .assistant(let last) = store.items.last else {
            Issue.record("expected suffix bubble last")
            return
        }
        #expect(last.text == "part two")
        #expect(last.isStreaming)
    }

    @Test func restoreWithFullyRenderedTurnAppendsNothing() {
        // Rendered segments already account for the whole snapshot (sealed
        // at an interim/tool boundary, correction echo last): no append.
        let store = TranscriptStore()
        store.hydrate(
            transcriptRows(
                """
                [{"id": 1, "role": "user", "content": "build it"},
                 {"id": 2, "role": "assistant", "content": "part one"},
                 {"id": 3, "role": "user", "content": "use option B"}]
                """))
        let before = store.items.count
        store.restoreInflight(
            user: "build it", corrections: ["use option B"],
            assistant: "part one", streaming: true)
        #expect(store.items.count == before)
    }

    @Test func restoreUnalignableRenderedTurnKeepsSegments() {
        // The rendered turn can't be lined up with the snapshot (mid-turn
        // deltas were lost): keep what's on screen, never append a twin.
        let store = TranscriptStore()
        store.appendUserMessage("go")
        store.apply(event("message.start"))
        store.apply(event("message.delta", #"{"text": "tangent"}"#))
        store.apply(event("tool.start", #"{"tool_id": "t1", "name": "terminal"}"#))

        store.hydrate(transcriptRows("[]"))
        store.restoreInflight(user: "go", assistant: "different text", streaming: true)

        let assistants = replies(store)
        #expect(assistants.map(\.text) == ["tangent"])
    }

    @Test func hydrationDropsStreamingBubbleMatchingPersistedSegment() {
        // A turn with a mid-turn redirect completed while the socket was
        // down: the live partial equals a PERSISTED mid-turn segment (not a
        // prefix of the latest reply). It must not survive as a duplicate
        // under the final response (#5).
        let store = TranscriptStore()
        store.appendUserMessage("build it")
        store.apply(event("message.start"))
        store.apply(event("message.delta", #"{"text": "part one"}"#))

        store.hydrate(
            transcriptRows(
                """
                [{"id": 1, "role": "user", "content": "build it"},
                 {"id": 2, "role": "assistant", "content": "part one"},
                 {"id": 3, "role": "user", "content": "use option B"},
                 {"id": 4, "role": "assistant", "content": "part two final"}]
                """))
        store.setRunning(false)

        let assistants = replies(store)
        #expect(assistants.map(\.text) == ["part one", "part two final"])
        #expect(store.items.count == 4)
    }

    @Test func idleResumeReconcilesRunningToolWithPersistedRow() {
        // A tool completed while the socket was down: hydration carries the
        // persisted completed row (same tool_call_id) and resume reports
        // idle. Exactly one non-running row must remain — not a persisted
        // copy plus a live twin spinning forever (#10).
        let store = TranscriptStore()
        store.appendUserMessage("go")
        store.apply(event("message.start"))
        store.apply(event("tool.start", #"{"tool_id": "t1", "name": "terminal"}"#))

        store.hydrate(
            transcriptRows(
                """
                [{"id": 1, "role": "user", "content": "go"},
                 {"id": 2, "role": "tool", "tool_name": "terminal",
                  "tool_call_id": "t1", "content": "ran fine"}]
                """))
        store.setRunning(false)

        let tools = store.items.compactMap { item -> ToolActivity? in
            if case .tool(let t) = item { return t }
            return nil
        }
        #expect(tools.count == 1)
        #expect(tools[0].isRunning == false)
        #expect(tools[0].resultText == "ran fine")
    }

    @Test(arguments: [false, true])
    func idleWithoutPersistedRowStillSealsRunningTool(started: Bool) throws {
        // The completion event was lost AND the row isn't persisted (or has
        // no matching id): end-of-turn cleanup must still stop the spinner.
        let store = TranscriptStore()
        if started { store.apply(event("message.start", #"{"turn_id":"first"}"#)) }
        store.apply(event("tool.start", #"{"tool_id": "t1", "name": "terminal"}"#))
        store.apply(
            event(
                "subagent.start",
                #"{"subagent_id": "sa1", "goal": "explore", "task_index": 0, "task_count": 1}"#
            ))
        store.setRunning(false)

        func tools() -> [ToolActivity] {
            store.items.compactMap {
                if case .tool(let row) = $0 { return row }
                return nil
            }
        }
        let original = tools()
        try #require(original.count == 2)
        #expect(original.allSatisfy { !$0.isRunning })
        store.apply(event("tool.complete", #"{"tool_id": "t1", "summary": "late"}"#))
        #expect(tools().map(\.id) == original.map(\.id))
        #expect(tools().filter { $0.toolID == "t1" }.map(\.summary) == ["late"])
        #expect(tools().allSatisfy { !$0.isRunning })

        // A second, metadata-only completion must preserve the first result.
        store.apply(event("tool.complete", #"{"tool_id":"t1","result_text":"output"}"#))
        store.apply(event("tool.complete", #"{"tool_id":"t1","duration_s":1}"#))
        #expect(tools().first { $0.toolID == "t1" }?.resultText == "output")

        store.apply(event("message.start", #"{"turn_id":"second"}"#))
        store.apply(event("tool.complete", #"{"tool_id": "t1", "summary": "new"}"#))
        #expect(tools().filter { $0.toolID == "t1" }.map(\.summary) == ["late", "new"])
    }

    @Test func progressReadsGatewayMessage() throws {
        let store = TranscriptStore()
        store.apply(event("tool.start", #"{"tool_id":"t","name":"terminal","context":"initial"}"#))
        store.apply(event("tool.progress", #"{"tool_id":"t","message":"Downloading 43%"}"#))
        guard case .tool(let row) = store.items.last else {
            Issue.record("Expected progress on the tool row")
            return
        }
        #expect(row.context == "Downloading 43%")
    }

    @Test(arguments: [true, false])
    func repeatedPromptInCompletedHistoryCannotConsumeInflightOrQueuedText(running: Bool) {
        let store = TranscriptStore()
        store.hydrate(transcriptRows(#"[{"id":1,"role":"user","content":"again"},{"id":2,"role":"assistant","content":"old"}]"#))
        store.setRunning(running)
        store.restoreInflight(user: "again", assistant: "fresh", streaming: true)
        store.restoreQueuedPrompt("again")
        let states = store.items.compactMap { item -> UserMessage.SendState? in
            if case .user(let user) = item { return user.sendState }
            return nil
        }
        let answers = store.items.compactMap { item -> String? in
            if case .assistant(let reply) = item { return reply.text }
            return nil
        }
        #expect(states == [.sent, .sent, .queued])
        #expect(answers == ["old", "fresh"])
    }

    @Test func subagentIdentitySurvivesHydrationAndPagination() {
        // Progress/completion events key by subagent_id; the display label
        // ("Subagent") must never become the reducer identity across a
        // hydration or prepend reindex (#12).
        let store = TranscriptStore()
        store.apply(
            event(
                "subagent.start",
                #"{"subagent_id": "sa1", "goal": "explore", "task_index": 0, "task_count": 2}"#
            ))
        store.hydrate(transcriptRows("[]"))
        store.prependOlder(transcriptRows(#"[{"id": 1, "role": "user", "content": "earlier"}]"#))

        store.apply(
            event("subagent.complete", #"{"subagent_id": "sa1", "summary": "found it"}"#))

        let subagents = store.items.compactMap { item -> ToolActivity? in
            if case .tool(let t) = item, t.subagentLabel != nil { return t }
            return nil
        }
        #expect(subagents.count == 1)
        #expect(subagents[0].isRunning == false)
        #expect(subagents[0].summary == "found it")
    }

    @Test func echoStateTracksIdentityNotText() {
        // Two echoes with identical text: marking one failed must not touch
        // the other (#17 — stable submission identity).
        let store = TranscriptStore()
        let first = store.appendUserMessage("same", state: .sending)
        let second = store.appendUserMessage("same", state: .sending)
        store.setUserMessageState(id: first, .failed)
        store.setUserMessageState(id: second, .sent)

        let states = users(store).map(\.sendState)
        #expect(states == [.failed, .sent])
    }

    @Test func queuedPromptRestoresOnceAndSettlesWhenTurnStarts() {
        let store = TranscriptStore()
        store.appendUserMessage("current turn")
        store.apply(event("message.start"))
        store.apply(event("message.delta", #"{"text": "working"}"#))

        // Fresh app open: no echo for the queued prompt — restore it.
        store.restoreQueuedPrompt("next thing")
        // A second resume (reconnect) must not duplicate it.
        store.restoreQueuedPrompt("next thing")

        let queued = store.items.compactMap { item -> UserMessage? in
            if case .user(let m) = item, m.sendState == .queued { return m }
            return nil
        }
        #expect(queued.map(\.text) == ["next thing"])

        // Its turn starting drains the queue: the chip settles to sent.
        store.apply(event("message.start"))
        let states = users(store).map(\.sendState)
        #expect(!states.contains(.queued))
    }

    @Test func queuedPromptSkippedWhenEchoSurvived() {
        // Socket-drop reconnect: the local echo survived — the resume's
        // queued payload must not append a twin.
        let store = TranscriptStore()
        store.appendUserMessage("do it next", state: .queued)
        store.restoreQueuedPrompt("do it next")

        let userTexts = users(store).map(\.text)
        #expect(userTexts == ["do it next"])
    }

    @Test func hiddenRowsAreSkipped() {
        let store = TranscriptStore()
        store.hydrate(
            transcriptRows(
                #"[{"id": 1, "role": "assistant", "content": "x", "display_kind": "hidden"}]"#))
        #expect(store.items.isEmpty)
    }

    @Test func hydrationTurnsImageRefRowsIntoAttachmentChips() {
        let store = TranscriptStore()
        let row = TranscriptMessage(
            json: json(
                #"{"role": "user", "id": 7, "content": "what is this?\n@image:/tmp/photo.jpg"}"#
            ))!
        store.hydrate([row])
        guard case .user(let message) = store.items.first else {
            Issue.record("expected hydrated user row")
            return
        }
        #expect(message.text == "what is this?")
        #expect(message.attachments.map(\.filename) == ["photo.jpg"])
    }

    @Test func hydrationStripsFlattenedNativeVisionProjection() {
        // The REST projection flattens a native-vision row's parts list into
        // one string: caption, `@image:` refs, then a literal [screenshot]
        // placeholder per image part. None of it may reach the bubble.
        let store = TranscriptStore()
        let row = TranscriptMessage(
            json: json(
                #"{"role": "user", "id": 7, "content": "what is this?\n@image:/tmp/upload_1.jpg\n[screenshot]"}"#
            ))!
        store.hydrate([row])
        guard case .user(let message) = store.items.first else {
            Issue.record("expected hydrated user row")
            return
        }
        #expect(message.text == "what is this?")
        #expect(message.attachments.map(\.filename) == ["upload_1.jpg"])
    }

    @Test func hydrationKeepsADifferentImageOnlyEcho() {
        let store = TranscriptStore()
        // A persisted image-only message…
        let row = TranscriptMessage(
            json: json(
                #"{"role": "user", "id": 8, "content": "@image:/tmp/a.png"}"#
            ))!
        // …and a live text echo must not be mistaken for it.
        store.appendUserMessage("hello", state: .sending)
        store.hydrate([row])
        let userRows = store.items.filter { if case .user = $0 { true } else { false } }
        #expect(userRows.count == 2)
    }

    @Test func hydrationKeepsAnEchoWhoseAttachmentCountDiffers() {
        let store = TranscriptStore()
        // A live echo carrying an image the server hasn't persisted yet…
        store.appendUserMessage(
            "look",
            attachments: [
                MessageAttachment(
                    id: "att-1", kind: .image, filename: "shot.png",
                    previewData: Data([0x01]))
            ],
            state: .sending)
        // …and an EARLIER persisted text-only row with the same caption. The
        // attachment count is what tells them apart ("u:look#0" vs
        // "u:look#1"); a text-only key would drop the echo and its image.
        store.hydrate(transcriptRows(#"[{"role": "user", "id": 10, "content": "look"}]"#))
        let userRows = store.items.filter { if case .user = $0 { true } else { false } }
        #expect(userRows.count == 2)
    }

    @Test func hydrationClaimsAPDFEchoAgainstItsPageChipRow() {
        let store = TranscriptStore()
        // A PDF echo carries ONE `.pdf` attachment…
        store.appendUserMessage(
            "summarize this",
            attachments: [
                MessageAttachment(id: "att-1", kind: .pdf, filename: "report.pdf")
            ],
            state: .sent)
        // …but its persisted row records the RENDERED PAGES: three `@image:`
        // refs. The count-keyed key ("…#1" vs "…#3") can never match, so
        // without the PDF fallback pass the echo survives NEXT TO the
        // hydrated row and the bubble is duplicated.
        store.hydrate(
            transcriptRows(
                #"[{"role": "user", "id": 40, "content": "summarize this\n@image:/img/pdf_p1.png\n@image:/img/pdf_p2.png\n@image:/img/pdf_p3.png"}]"#
            ))
        let userRows = store.items.filter { if case .user = $0 { true } else { false } }
        #expect(userRows.count == 1)
    }

    @Test func hydrationDoesNotLetAPDFEchoStealASameCaptionImageRow() {
        let store = TranscriptStore()
        // Captionless attach-only sends: a PDF, then an image. Both settled,
        // both keyed "u:#1" while live — the PDF's page chips only appear on
        // the persisted row.
        store.appendUserMessage(
            "",
            attachments: [
                MessageAttachment(id: "att-1", kind: .pdf, filename: "report.pdf")
            ],
            state: .sent)
        store.appendUserMessage(
            "",
            attachments: [
                MessageAttachment(
                    id: "att-2", kind: .image, filename: "shot.png",
                    previewData: Data([0x01]))
            ],
            state: .sent)
        // Both are persisted: three page chips for the PDF, one for the image.
        // If the PDF echo may claim on the count it eats the image's row
        // oldest-first, leaving the image echo beside its own hydrated row.
        store.hydrate(
            transcriptRows(
                #"[{"role": "user", "id": 50, "content": "@image:/img/pdf_p1.png\n@image:/img/pdf_p2.png\n@image:/img/pdf_p3.png"}, {"role": "user", "id": 51, "content": "@image:/tmp/shot.png"}]"#
            ))
        let userRows = users(store)
        #expect(userRows.count == 2)
        // Both survivors are the HYDRATED rows (3 page chips, then 1 image
        // chip) — a surviving live echo would show up as a third row, or as a
        // 1-chip row in first position.
        #expect(userRows.map(\.attachments.count) == [3, 1])
    }

    @Test func hydrationClaimsAPDFEchoAgainstAOneChipFileRow() {
        let store = TranscriptStore()
        // Poppler-fallback shape: the server couldn't render pages, so the PDF
        // persists as a single `@file` chip. The count pass never runs for a
        // PDF echo, so the text-only fallback's any-row branch has to claim it
        // even though the counts happen to agree.
        store.appendUserMessage(
            "summarize this",
            attachments: [
                MessageAttachment(id: "att-1", kind: .pdf, filename: "report.pdf")
            ],
            state: .sent)
        store.hydrate(
            transcriptRows(
                #"[{"role": "user", "id": 52, "content": "summarize this\n@file:/docs/report.pdf"}]"#
            ))
        let userRows = store.items.filter { if case .user = $0 { true } else { false } }
        #expect(userRows.count == 1)
    }

    @Test func hydrationKeepsANonPDFEchoWhoseAttachmentCountDiffers() {
        let store = TranscriptStore()
        // The text-only fallback is scoped to `.pdf` echoes: every other kind
        // keeps the exact count-keyed behaviour, so a one-file echo is NOT
        // swallowed by a same-text row carrying three chips.
        store.appendUserMessage(
            "look",
            attachments: [
                MessageAttachment(id: "att-1", kind: .file, filename: "notes.txt")
            ],
            state: .sending)
        store.hydrate(
            transcriptRows(
                #"[{"role": "user", "id": 41, "content": "look\n@file:/a.txt\n@file:/b.txt\n@file:/c.txt"}]"#
            ))
        let userRows = store.items.filter { if case .user = $0 { true } else { false } }
        #expect(userRows.count == 2)
    }

    @Test func hydrationLetsOnePersistedRowClaimOnlyOnePDFEcho() {
        let store = TranscriptStore()
        let pdf = MessageAttachment(id: "att-1", kind: .pdf, filename: "report.pdf")
        // Two identical PDF sends, only the first persisted.
        store.appendUserMessage("summarize this", attachments: [pdf], state: .sent)
        store.appendUserMessage("summarize this", attachments: [pdf], state: .sending)
        store.hydrate(
            transcriptRows(
                #"[{"role": "user", "id": 42, "content": "summarize this\n@image:/img/pdf_p1.png\n@image:/img/pdf_p2.png"}]"#
            ))
        let userRows = users(store)
        // The fallback stays one-to-one: the in-flight send survives with its
        // retry affordance intact.
        #expect(userRows.count == 2)
        #expect(userRows.contains { $0.sendState == .sending })
    }

    @Test func hydrationRendersTwoImageOnlyRows() {
        // Both persisted images share the same key. Only live echoes
        // compete for newly persisted rows during reconciliation.
        let store = TranscriptStore()
        let rows = [
            TranscriptMessage(
                json: json(#"{"role": "user", "id": 8, "content": "@image:/tmp/a.png"}"#))!,
            TranscriptMessage(
                json: json(#"{"role": "user", "id": 9, "content": "@image:/tmp/b.png"}"#))!,
        ]
        store.hydrate(rows)
        let filenames = store.items.compactMap { item -> String? in
            if case .user(let m) = item { return m.attachments.first?.filename }
            return nil
        }
        #expect(filenames == ["a.png", "b.png"])
    }

    @Test func hydrationConsumesOnlyAsManyEchoesAsPersistedRows() {
        let store = TranscriptStore()
        let attachment = MessageAttachment(
            id: "att-1", kind: .image, filename: "a.png", previewData: Data([0x01]))
        // Two captionless one-image sends: the first persisted, the second
        // still in flight when the reconnect hydration lands.
        store.appendUserMessage("", attachments: [attachment], state: .sent)
        store.appendUserMessage("", attachments: [attachment], state: .sending)
        let row = TranscriptMessage(
            json: json(#"{"role": "user", "id": 20, "content": "@image:/tmp/a.png"}"#))!
        store.hydrate([row])
        let userRows = users(store)
        // One hydrated row consumes ONE echo; the in-flight send survives
        // with its retry affordance intact.
        #expect(userRows.count == 2)
        #expect(userRows.contains { $0.sendState == .sending })
    }

    @Test func hydrationConsumesSentEchoBeforeFailedOne() {
        let store = TranscriptStore()
        let attachment = MessageAttachment(
            id: "att-1", kind: .image, filename: "a.png", previewData: Data([0x01]))
        // First identical send FAILED, second succeeded and persisted.
        store.appendUserMessage("", attachments: [attachment], state: .failed)
        store.appendUserMessage("", attachments: [attachment], state: .sent)
        let row = TranscriptMessage(
            json: json(#"{"role": "user", "id": 30, "content": "@image:/tmp/a.png"}"#))!
        store.hydrate([row])
        let userRows = users(store)
        // The persisted row replaces the SENT echo; the failed echo keeps
        // its retry control.
        #expect(userRows.count == 2)
        #expect(userRows.contains { $0.sendState == .failed })
    }

    @Test func hydrationConsumesSendingEchoBeforeFailedOne() {
        let store = TranscriptStore()
        let attachment = MessageAttachment(
            id: "att-1", kind: .image, filename: "a.png", previewData: Data([0x01]))
        // An OLD failed send the user has not retried away, then an identical
        // resend still in flight. The server persisted the resend before its
        // submit RPC returned, so the single hydrated row belongs to the
        // `.sending` echo — not to the older failure sitting above it.
        store.appendUserMessage("", attachments: [attachment], state: .failed)
        store.appendUserMessage("", attachments: [attachment], state: .sending)
        let row = TranscriptMessage(
            json: json(#"{"role": "user", "id": 40, "content": "@image:/tmp/a.png"}"#))!
        store.hydrate([row])
        let userRows = users(store)
        // Oldest-first within one `.sending`/`.failed` class would consume the
        // FAILED echo here, dropping its retry control and leaving the live
        // echo to settle into a duplicate of the row it already matches.
        #expect(userRows.count == 2)
        #expect(userRows.contains { $0.sendState == .failed })
        #expect(!userRows.contains { $0.sendState == .sending })
    }
}

@MainActor
@Suite("Tool-boundary interleaving")
struct ToolInterleaveTests {
    @Test func textAfterToolOpensNewBubbleBelowRow() {
        let store = TranscriptStore()
        store.apply(event("message.start"))
        store.apply(event("reasoning.delta", #"{"text": "plan"}"#))
        store.apply(event("tool.start", #"{"tool_id": "t1", "name": "terminal", "context": "echo hi"}"#))
        store.apply(event("tool.complete", #"{"tool_id": "t1", "summary": "ran"}"#))
        store.apply(event("message.delta", #"{"text": "It printed hi."}"#))
        store.apply(event("message.complete", #"{"text": "It printed hi.", "status": "ok"}"#))

        // Order: sealed (reasoning-only) bubble, tool row, reply bubble.
        #expect(store.items.count == 3)
        guard case .tool = store.items[1] else {
            Issue.record("expected tool row in the middle")
            return
        }
        guard case .assistant(let reply) = store.items[2] else {
            Issue.record("expected reply bubble after the tool row")
            return
        }
        #expect(reply.text == "It printed hi.")
        #expect(!reply.isStreaming)
    }

    @Test func completeKeepsStreamedTextWhenPresent() {
        let store = TranscriptStore()
        store.apply(event("message.delta", #"{"text": "streamed"}"#))
        store.apply(event("message.complete", #"{"text": "streamed PLUS full echo", "status": "ok"}"#))
        guard case .assistant(let bubble) = store.items.last else {
            Issue.record("expected bubble")
            return
        }
        #expect(bubble.text == "streamed")
    }
}

@MainActor
@Suite("TranscriptStore tool details (issue #76)")
struct TranscriptToolDetailTests {
    // Non-verbose gateway sessions (Mercury never enables verbose) send the
    // full arguments as a JSON object under `args`, never `args_text`.
    @Test func toolStartFallsBackToArgsObjectForArgsText() {
        let store = TranscriptStore()
        store.apply(
            event(
                "tool.start",
                #"{"tool_id": "t1", "name": "honcho_search", "context": "qwen best settings", "args": {"query": "qwen best settings", "limit": 5}}"#
            ))
        guard case .tool(let row) = store.items.last else {
            Issue.record("expected tool row")
            return
        }
        let args = row.argsText ?? ""
        #expect(args.contains("\"query\""))
        #expect(args.contains("qwen best settings"))
        #expect(args.contains("\"limit\""))
    }

    @Test func toolStartPrefersArgsTextWhenPresent() {
        let store = TranscriptStore()
        store.apply(
            event(
                "tool.start",
                #"{"tool_id": "t1", "name": "terminal", "args": {"cmd": "ls"}, "args_text": "VERBOSE"}"#
            ))
        guard case .tool(let row) = store.items.last else {
            Issue.record("expected tool row")
            return
        }
        #expect(row.argsText == "VERBOSE")
    }

    // The gateway `json.loads` the result when it can, so `result` is often
    // an object or array rather than a string.
    @Test func toolCompleteRendersObjectResult() {
        let store = TranscriptStore()
        store.apply(event("tool.start", #"{"tool_id": "t1", "name": "web", "args": {}}"#))
        store.apply(
            event(
                "tool.complete",
                #"{"tool_id": "t1", "name": "web", "args": {}, "result": {"hits": [{"title": "Qwen"}], "count": 1}, "summary": "1 hit"}"#
            ))
        guard case .tool(let row) = store.items.last else {
            Issue.record("expected tool row")
            return
        }
        let result = row.resultText ?? ""
        #expect(result.contains("\"hits\""))
        #expect(result.contains("Qwen"))
    }

    @Test func toolCompleteKeepsStringResultVerbatim() {
        let store = TranscriptStore()
        store.apply(
            event(
                "tool.complete",
                #"{"tool_id": "t2", "name": "terminal", "args": {"cmd": "ls"}, "result": "a\nb\nc"}"#
            ))
        guard case .tool(let row) = store.items.last else {
            Issue.record("expected tool row")
            return
        }
        #expect(row.resultText == "a\nb\nc")
        #expect((row.argsText ?? "").contains("\"cmd\""))
    }

    @Test func toolCompleteDoesNotOverwriteArgsWithEmptyObject() {
        let store = TranscriptStore()
        store.apply(event("tool.start", #"{"tool_id": "t1", "name": "web", "args": {"url": "x"}}"#))
        store.apply(event("tool.complete", #"{"tool_id": "t1", "name": "web", "args": {}}"#))
        guard case .tool(let row) = store.items.last else {
            Issue.record("expected tool row")
            return
        }
        #expect((row.argsText ?? "").contains("\"url\""))
    }

    // Stored transcripts keep the call arguments on the ASSISTANT row's
    // `tool_calls`, keyed to the following tool row by `tool_call_id`.
    @Test(arguments: [0, 1, 2, 3])
    func hydrationAttachesToolCallArgumentsToToolRows(older: Int) {
        let store = TranscriptStore()
        let history = transcriptRows(
                """
                [{"id": 1, "role": "user", "content": "list files"},
                 {"id": 2, "role": "assistant", "content": "",
                  "tool_calls": [{"id": "call_1", "type": "function",
                                  "function": {"name": "terminal", "arguments": "{\\"cmd\\": \\"ls\\"}"}}]},
                 {"id": 3, "role": "tool", "tool_name": "terminal", "tool_call_id": "call_1", "content": "a b"},
                 {"id": 4, "role": "assistant", "content": "two files"}]
                """)
        store.hydrate(Array(history.dropFirst(older)))
        store.prependOlder(Array(history.prefix(older)))
        guard case .tool(let row) = store.items[1] else {
            Issue.record("expected tool row second; got \(store.items)")
            return
        }
        #expect(row.name == "terminal")
        #expect(row.resultText == "a b")
        #expect(row.argsText == #"{"cmd": "ls"}"#)
    }

    @Test func sessionInfoCarriesTheSessionSettings() {
        let store = TranscriptStore()
        store.apply(event("session.info", #"{"lazy": true, "model": "ignored"}"#))
        #expect(store.model == nil)
        store.apply(
            event(
                "session.info",
                #"{"model": "gpt-x", "provider": "openai", "reasoning_effort": "high", "yolo": true, "approval_mode": "smart"}"#))
        #expect(store.model == "gpt-x")
        #expect(store.provider == "openai")
        #expect(store.reasoningEffort == "high")
        #expect(store.yolo == true)
        #expect(store.approvalMode == "smart")
        // A later partial snapshot keeps what it doesn't mention, and turns YOLO off explicitly.
        store.apply(event("session.info", #"{"yolo": false, "reasoning_effort": ""}"#))
        #expect(store.yolo == false)
        #expect(store.reasoningEffort == "high")
    }

    @Test func sideAnswerLandsAsANoteWithoutTouchingTheTurn() {
        let store = TranscriptStore()
        store.apply(event("message.start"))
        store.apply(event("btw.complete", #"{"task_id": "t1", "question": "why?", "text": "Because."}"#))
        guard case .notice(let notice)? = store.items.last else {
            Issue.record("expected a notice")
            return
        }
        #expect(notice.text == "/btw why?\n\nBecause.")
        #expect(store.running)
    }

    // MARK: Session authority

    @Test func authorityPromptEventsOpenAndSettleCards() {
        let store = TranscriptStore()
        store.apply(event("approval.request", #"{"prompt_id": "p1", "execution_generation": 2, "command": "rm x", "choices": ["once", "deny"]}"#))
        #expect(store.pendingApproval?.requestID == "p1")
        #expect(store.pendingApproval?.executionGeneration == 2)
        #expect(store.pendingApproval?.serverRequestID == nil)
        store.apply(event("approval.settled", #"{"prompt_id": "other"}"#))
        #expect(store.pendingApproval != nil)
        store.apply(event("approval.settled", #"{"prompt_id": "p1"}"#))
        #expect(store.pendingApproval == nil)

        store.apply(event("clarify.request", #"{"prompt_id": "c1", "execution_generation": 2, "question": "A?"}"#))
        #expect(store.pendingClarify?.requestID == "c1")
        store.apply(event("clarify.settled", #"{"prompt_id": "c1"}"#))
        #expect(store.pendingClarify == nil)
    }

    @Test func remoteMatchCannotConsumeWaitingAdmission() throws {
        let store = TranscriptStore()
        let id = store.appendUserMessage("same", state: .queued)
        store.bindEcho(id, admissionID: "local")
        store.apply(event("session.info", #"{"pending":[{"admission_id":"local","status":"queued","text":"same","sequence":1}]}"#))
        try #require(store.waitingRow(forEcho: id) != nil)
        store.hydrate(transcriptRows(#"[{"id":7,"role":"user","content":"same"}]"#))
        #expect(store.items.count == 2)
        #expect(user(store, id)?.sendState == .queued)
    }

    @Test func queuedEchoesFollowTheSharedQueue() {
        let store = TranscriptStore()
        let first = store.appendUserMessage("one", state: .sending)
        let second = store.appendUserMessage("two", state: .sending)
        store.bindEcho(first, admissionID: "a1")
        store.bindEcho(second, admissionID: "a2")
        store.apply(event("session.info", #"{"revision": 1, "pending": [{"admission_id": "a1", "sequence": 1, "status": "queued", "text": "one", "controls": ["steer", "replace"]}, {"admission_id": "a2", "sequence": 2, "status": "queued", "text": "two", "controls": ["steer", "replace"]}]}"#))
        #expect(store.queue.map(\.admissionID) == ["a1", "a2"])
        #expect(store.waitingRow(forEcho: second)?.admissionID == "a2")

        // The first starts: its echo is sent, the second is still waiting.
        store.apply(event("message.start"))
        store.apply(event("session.info", #"{"running": true, "pending": [{"admission_id": "a1", "sequence": 1, "status": "started", "text": "one", "controls": []}, {"admission_id": "a2", "sequence": 2, "status": "queued", "text": "two", "controls": ["steer", "replace"]}]}"#))
        #expect(user(store, first)?.sendState == .sent)
        #expect(user(store, second)?.sendState == .queued)
        #expect(store.waitingRow(forEcho: first) == nil)

        // Removing the waiting one retires its echo without ending the running turn.
        store.apply(event("message.complete", #"{"admission_id": "a2", "outcome": "cancelled", "status": "complete", "text": ""}"#))
        #expect(user(store, second) == nil)
        #expect(store.running)
    }

    @Test(arguments: [true, false])
    func aReplacedPromptKeepsItsEchoWithTheNewText(cancelFirst: Bool) async {
        let store = TranscriptStore()
        let echo = store.appendUserMessage("draft", state: .sending)
        store.bindEcho(echo, admissionID: "a1")
        store.apply(event("session.info", #"{"pending": [{"admission_id": "a1", "sequence": 1, "status": "queued", "text": "draft", "controls": ["replace"]}]}"#))
        let cancellation = event("message.complete", #"{"admission_id": "a1", "outcome": "cancelled", "status": "complete"}"#)
        await store.editQueuedEcho(admissionID: "a1", text: "final") {
            if cancelFirst { store.apply(cancellation) }
            return "a9"
        }
        if !cancelFirst { store.apply(cancellation) }
        #expect(user(store, echo)?.text == "final")
        #expect(store.admissionID(forEcho: echo) == "a9")
    }

    @Test(arguments: [true, false])
    func failedEditOnlyRetiresCancelledEcho(cancelled: Bool) async {
        let store = TranscriptStore()
        let echo = store.appendUserMessage("draft", state: .queued)
        store.bindEcho(echo, admissionID: "a1")
        store.apply(event("session.info", #"{"pending": [{"admission_id": "a1", "sequence": 1, "status": "queued", "text": "draft"}]}"#))
        do {
            try await store.editQueuedEcho(admissionID: "a1", text: "final") {
                if cancelled {
                    store.apply(event("message.complete", #"{"admission_id": "a1", "outcome": "cancelled"}"#))
                }
                throw CancellationError()
            }
            Issue.record("Expected edit failure")
        } catch {
            #expect(user(store, echo)?.text == (cancelled ? nil : "draft"))
            #expect(store.echoID(forAdmission: "a1") == (cancelled ? nil : echo))
        }
    }

    @Test func cancellationReindexesFollowingToolAndStreamingBubble() throws {
        let store = TranscriptStore()
        store.apply(event("message.start"))
        let echo = store.appendUserMessage("later", state: .queued)
        store.bindEcho(echo, admissionID: "a2")
        store.apply(event("session.info", #"{"running": true, "pending": [{"admission_id": "a2", "sequence": 2, "status": "queued", "text": "later"}]}"#))
        store.apply(event("tool.start", #"{"tool_id": "t1", "name": "terminal"}"#))
        store.apply(event("message.delta", #"{"text": "still "}"#))
        store.apply(event("message.complete", #"{"admission_id": "a2", "outcome": "cancelled"}"#))
        try #require(user(store, echo) == nil)
        store.apply(event("tool.complete", #"{"tool_id": "t1", "summary": "ran"}"#))
        store.apply(event("message.delta", #"{"text": "going"}"#))
        let tools = store.items.compactMap { item -> ToolActivity? in
            if case .tool(let tool) = item { return tool }
            return nil
        }
        #expect(tools.map(\.toolID) == ["t1"])
        #expect(tools.first?.isRunning == false)
        #expect(tools.first?.summary == "ran")
        guard case .assistant(let bubble) = store.items.last else {
            Issue.record("Missing active bubble")
            return
        }
        #expect(bubble.text == "still going")
        #expect(bubble.isStreaming)
    }

    @Test func aCancellationReportedAfterTheRowLeftStillRetiresTheEcho() {
        // Live order on v0.23: the owner drops the row from `pending` first,
        // then reports the cancelled admission.
        let store = TranscriptStore()
        store.apply(event("message.start"))
        let echo = store.appendUserMessage("later", state: .sending)
        store.bindEcho(echo, admissionID: "a2")
        store.apply(event("session.info", #"{"running": true, "pending": [{"admission_id": "a2", "sequence": 2, "status": "queued", "text": "later", "controls": ["steer", "replace"]}]}"#))
        store.apply(event("message.delta", #"{"text": "streaming"}"#))
        store.apply(event("session.info", #"{"running": true, "pending": []}"#))
        store.apply(event("message.complete", #"{"admission_id": "a2", "outcome": "cancelled", "status": "complete"}"#))
        #expect(user(store, echo) == nil)
        #expect(store.running)
    }

    @Test func aSteeredSettleAfterTheJoinedTurnEndsDoesNotEndTheNextTurn() {
        // Live order on v0.23: a steer lists the row `started` + `steering`,
        // the joined turn completes, and only then does the row's `steered`
        // settle arrive — here after the next queued turn has started.
        let store = TranscriptStore()
        store.apply(event("message.start"))
        store.apply(event("message.delta", #"{"text": "first"}"#))
        let steer = store.appendUserMessage("also this", state: .sending)
        store.bindEcho(steer, admissionID: "a2")
        store.apply(event("session.info", #"{"running": true, "pending": [{"admission_id": "a2", "sequence": 2, "status": "started", "steering": true, "text": "also this", "controls": []}, {"admission_id": "a3", "sequence": 3, "status": "queued", "text": "next", "controls": ["steer", "replace"]}]}"#))
        store.apply(event("message.complete", #"{"status": "complete", "text": "first", "usage": {"input": 10, "output": 5, "total": 15}}"#))
        let usageAfterTurn = store.sessionUsage

        store.apply(event("message.start"))
        store.apply(event("message.delta", #"{"text": "second "}"#))
        store.apply(event("message.complete", #"{"admission_id": "a2", "outcome": "steered", "status": "complete", "text": "also this"}"#))
        store.apply(event("message.delta", #"{"text": "turn"}"#))

        let bubbles = replies(store)
        #expect(bubbles.map(\.text) == ["first", "second turn"])
        #expect(bubbles.last?.isStreaming == true)
        #expect(user(store, steer)?.text == "also this")
        #expect(store.sessionUsage == usageAfterTurn)
        #expect(store.running)
    }

    @Test func aSteeredSettleLeavesNoBubbleWhenNothingRuns() {
        let store = TranscriptStore()
        store.apply(event("message.start"))
        store.apply(event("message.delta", #"{"text": "answer"}"#))
        store.apply(event("message.complete", #"{"status": "complete", "text": "answer"}"#))
        store.apply(event("session.info", #"{"running":false}"#))
        #expect(!store.running)
        store.apply(event("message.complete", #"{"admission_id": "a2", "outcome": "steered", "status": "complete", "text": "steered text"}"#))
        let texts = replies(store).map(\.text)
        #expect(texts == ["answer"])
    }

    @Test func aQueuedRowCancelledMidTurnKeepsTheRunningBubbleOpen() {
        let store = TranscriptStore()
        store.apply(event("message.start"))
        store.apply(event("session.info", #"{"running": true, "pending": [{"admission_id": "a1", "sequence": 1, "status": "started", "text": "one", "controls": []}, {"admission_id": "a2", "sequence": 2, "status": "queued", "text": "two", "controls": ["steer", "replace"]}]}"#))
        store.apply(event("message.delta", #"{"text": "still "}"#))
        store.apply(event("session.info", #"{"running": true, "pending": [{"admission_id": "a1", "sequence": 1, "status": "started", "text": "one", "controls": []}]}"#))
        store.apply(event("message.complete", #"{"admission_id": "a2", "outcome": "cancelled", "status": "complete"}"#))
        store.apply(event("message.delta", #"{"text": "going"}"#))

        let bubbles = replies(store)
        #expect(bubbles.map(\.text) == ["still going"])
        #expect(bubbles.last?.isStreaming == true)

        // The running turn's own cancel (an interrupt) is its end.
        store.apply(event("message.complete", #"{"admission_id": "a1", "outcome": "cancelled", "status": "complete"}"#))
        guard case .assistant(let ended) = store.items.last else {
            Issue.record("expected the turn's bubble last")
            return
        }
        #expect(!ended.isStreaming)
    }

    @Test func heldQueueAndHiddenRows() {
        let store = TranscriptStore()
        store.apply(event("session.info", #"{"revision": 1, "queue_held": true, "pending": [{"admission_id": "a1", "sequence": 1, "status": "queued", "text": "one", "controls": []}, {"admission_id": "h1", "sequence": 2, "status": "queued", "text": "bg", "display_kind": "hidden", "controls": []}]}"#))
        #expect(store.queue.count == 2)
        #expect(store.visibleQueue.map(\.admissionID) == ["a1"])
        #expect(store.queueHeld)
        // No key: unchanged.
        store.apply(event("session.info", #"{"running": false}"#))
        #expect(store.queueHeld)
        store.apply(event("session.info", #"{"queue_held": false}"#))
        #expect(!store.queueHeld)
    }

    @Test func hiddenAdmissionCreatesNoEchoRow() {
        let store = TranscriptStore()
        let before = store.items.count
        store.apply(event("session.info", #"{"pending": [{"admission_id": "h1", "sequence": 1, "status": "started", "text": "bg", "display_kind": "hidden", "controls": []}]}"#))
        #expect(store.items.count == before)
        #expect(store.visibleQueue.isEmpty)
    }

    @Test func pausedCompletionSealsBubbleAndKeepsRunning() {
        let store = TranscriptStore()
        store.appendUserMessage("hello")
        store.apply(event("session.info", #"{"running": true}"#))
        store.apply(event("message.start"))
        store.apply(event("message.delta", #"{"text": "part"}"#))
        store.apply(event("message.complete", #"{"paused": true, "status": "interrupted", "text": "partial"}"#))
        #expect(store.running)
        guard case .assistant(let bubble) = store.items.last else {
            Issue.record("expected assistant bubble")
            return
        }
        #expect(!bubble.isStreaming)
        #expect(bubble.text == "part")
    }

    private func user(_ store: TranscriptStore, _ id: String) -> UserMessage? {
        for item in store.items { if case .user(let m) = item, m.id == id { return m } }
        return nil
    }
}

@MainActor
@Suite("Failed messages")
struct FailedMessageTests {
    @Test func onlyAFailedMessageCanBeDiscarded() {
        let store = TranscriptStore()
        let sent = store.appendUserMessage("sent")
        let failed = store.appendUserMessage("failed", state: .failed)
        store.discardFailedMessage(id: sent)
        store.discardFailedMessage(id: failed)
        #expect(store.items.map(\.id) == [sent])
    }

    /// Its confirmation was lost, but the server runs it after all.
    @Test func aDiscardedMessageIsDrawnIfItsTurnStarts() {
        let store = TranscriptStore()
        let failed = store.appendUserMessage("hi", state: .failed)
        store.bindEcho(failed, submissionID: "s1")
        store.discardFailedMessage(id: failed)
        store.apply(
            GatewayEvent(
                type: "message.start", sessionID: "s",
                payload: ["turn_id": "t1", "user_text": "hi", "user_submission_id": "s1"]))
        let users = store.items.compactMap { if case .user(let message) = $0 { message.text } else { nil } }
        #expect(users == ["hi"])
    }
}
