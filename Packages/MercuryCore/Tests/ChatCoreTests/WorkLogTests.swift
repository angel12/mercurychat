import Foundation
import MercuryKit
import Testing

@testable import ChatCore

private func json(_ text: String) -> JSONValue {
    try! JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

private func rows(_ text: String) -> [TranscriptMessage] {
    json(text).arrayValue!.compactMap(TranscriptMessage.init(json:))
}

private func event(_ type: String, _ payload: String = "{}") -> GatewayEvent {
    GatewayEvent(type: type, sessionID: "ab12cd34", payload: json(payload))
}

private func event(_ type: String, _ payload: String = "{}", admission: String) -> GatewayEvent {
    GatewayEvent(type: type, sessionID: "ab12cd34", payload: json(payload), admissionID: admission)
}

private extension TranscriptStore {
    func toolItemID(_ toolID: String) -> String? {
        items.first { if case .tool(let t) = $0 { return t.toolID == toolID } else { return false } }?.id
    }

    func bubbleID(_ text: String) -> String? {
        items.first { if case .assistant(let m) = $0 { return m.text == text } else { return false } }?.id
    }

    func runTool(_ id: String, admission: String? = nil) {
        let start = #"{"tool_id":"\#(id)","name":"terminal"}"#
        if let admission {
            apply(event("tool.start", start, admission: admission))
            apply(event("tool.complete", start, admission: admission))
        } else {
            apply(event("tool.start", start))
            apply(event("tool.complete", start))
        }
    }
}

/// Desktop's turn work fold (`turn-work-fold.tsx`): a settled turn's work
/// folds into one "Worked for …" row above its answer.
@MainActor
@Suite("Work log folds")
struct WorkLogTests {
    private static let turn = #"""
        [{"id":1,"role":"user","content":"fix it","timestamp":1765200000},
         {"id":2,"role":"assistant","content":"","reasoning":"look first","timestamp":1765200002},
         {"id":3,"role":"tool","tool_name":"terminal","tool_call_id":"c1","content":"ok","timestamp":1765200010},
         {"id":4,"role":"tool","tool_name":"todo_list","tool_call_id":"c2","timestamp":1765200011},
         {"id":5,"role":"assistant","content":"Done.","timestamp":1765200072}]
        """#

    @Test func aHydratedToolTurnFoldsItsWork() throws {
        let store = TranscriptStore()
        store.hydrate(rows(Self.turn))
        let fold = try #require(store.workFolds["row-1"])
        #expect(fold.firstItemID == "row-2")
        #expect(fold.itemIDs == ["row-2", "row-3"])
        #expect(fold.duration == 72)
        #expect(fold.title == "Worked for 1m 12s")
        #expect(store.workFoldByItem["row-3"] == "row-1")
        #expect(store.workFoldByItem["row-5"] == nil)
        #expect(store.workFoldByItem["row-1"] == nil)
    }

    @Test func aTurnWithoutToolsDoesNotFold() {
        let store = TranscriptStore()
        store.hydrate(rows(#"""
            [{"id":1,"role":"user","content":"hi","timestamp":1765200000},
             {"id":2,"role":"assistant","content":"Hello","reasoning":"greet","timestamp":1765200003}]
            """#))
        #expect(store.workFolds.isEmpty)
    }

    @Test func todoToolsAloneAreNotWork() {
        let store = TranscriptStore()
        store.hydrate(rows(#"""
            [{"id":1,"role":"user","content":"plan","timestamp":1765200000},
             {"id":2,"role":"tool","tool_name":"todo_list","tool_call_id":"c1","timestamp":1765200001},
             {"id":3,"role":"assistant","content":"Planned.","timestamp":1765200002}]
            """#))
        #expect(store.workFolds.isEmpty)
    }

    @Test func reasoningAfterTheLastToolIsWorkButTheAnswerStays() throws {
        let store = TranscriptStore()
        store.hydrate(rows(#"""
            [{"id":1,"role":"user","content":"go","timestamp":1765200000},
             {"id":2,"role":"tool","tool_name":"terminal","tool_call_id":"c1","timestamp":1765200005},
             {"id":3,"role":"assistant","content":"","reasoning":"check output","timestamp":1765200008},
             {"id":4,"role":"assistant","content":"Answer","reasoning":"final","timestamp":1765200009}]
            """#))
        let fold = try #require(store.workFolds["row-1"])
        #expect(fold.itemIDs == ["row-2", "row-3"])
    }

    @Test func noticesAndUsersInsideATurnNeverFold() throws {
        let store = TranscriptStore()
        store.hydrate(rows(#"""
            [{"id":1,"role":"user","content":"go","timestamp":1765200000},
             {"id":2,"role":"tool","tool_name":"terminal","tool_call_id":"c1","timestamp":1765200001},
             {"id":3,"role":"user","content":"[m]","display_kind":"model_switch","display_metadata":{"display_text":"Switched"}},
             {"id":4,"role":"tool","tool_name":"terminal","tool_call_id":"c2","timestamp":1765200004},
             {"id":5,"role":"assistant","content":"Done.","timestamp":1765200005}]
            """#))
        let fold = try #require(store.workFolds["row-1"])
        #expect(fold.itemIDs == ["row-2", "row-4"])
    }

    @Test func noTimingReadsWorked() throws {
        let store = TranscriptStore()
        store.hydrate(rows(#"""
            [{"id":1,"role":"user","content":"go"},
             {"id":2,"role":"tool","tool_name":"terminal","tool_call_id":"c1"},
             {"id":3,"role":"assistant","content":"Done."}]
            """#))
        let fold = try #require(store.workFolds["row-1"])
        #expect(fold.duration == nil)
        #expect(fold.title == "Worked")
    }

    @Test func aLiveTurnStaysOpenUntilItSettles() throws {
        let store = TranscriptStore()
        store.appendUserMessage("go")
        guard case .user(let echo) = store.items[0], let sent = echo.timestamp else {
            Issue.record("expected the echo first")
            return
        }
        store.clock = { sent.addingTimeInterval(72) }
        store.apply(event("message.start"))
        store.apply(event("tool.start", #"{"tool_id":"t1","name":"terminal"}"#))
        store.apply(event("tool.complete", #"{"tool_id":"t1","name":"terminal","duration_s":1.0}"#))
        store.apply(event("message.delta", #"{"text":"Done."}"#))
        store.apply(event("message.complete", #"{"text":"Done.","status":"complete"}"#))
        // message.complete is not the turn's end: chained turns can follow.
        #expect(store.workFolds.isEmpty)
        store.apply(event("session.info", #"{"running": false}"#))
        let fold = try #require(store.workFolds[echo.id])
        #expect(fold.itemIDs.count == 2)
        #expect(fold.title == "Worked for 1m 12s")
        #expect(store.workFoldRevision > 0)
    }

    @Test func pausedAndSteeredSettlesDoNotEndTheTurn() {
        let store = TranscriptStore()
        store.appendUserMessage("go")
        store.apply(event("message.start"))
        store.apply(event("tool.start", #"{"tool_id":"t1","name":"terminal"}"#))
        store.apply(event("tool.complete", #"{"tool_id":"t1","name":"terminal"}"#))
        store.apply(event("message.complete", #"{"paused":true,"status":"interrupted","text":""}"#))
        #expect(store.workFolds.isEmpty)
        store.apply(event("message.complete", #"{"admission_id":"a1","outcome":"steered"}"#))
        #expect(store.workFolds.isEmpty)
        store.apply(event("session.info", #"{"running": false}"#))
        #expect(store.workFolds.count == 1)
    }

    @Test func aCancelledTurnStillFoldsWhenItEnds() {
        let store = TranscriptStore()
        store.appendUserMessage("go")
        store.apply(event("message.start"))
        store.apply(event("tool.start", #"{"tool_id":"t1","name":"terminal"}"#))
        store.apply(event("message.complete", #"{"status":"interrupted","text":""}"#))
        store.apply(event("session.info", #"{"running": false}"#))
        #expect(store.workFolds.count == 1)
    }

    @Test func aMidTurnResumeStartsFromTurnStartedAt() throws {
        let store = TranscriptStore()
        store.hydrate(rows(#"""
            [{"id":1,"role":"user","content":"go","timestamp":1765200000},
             {"id":2,"role":"tool","tool_name":"terminal","tool_call_id":"c1","timestamp":1765200030}]
            """#))
        store.setRunning(true)
        #expect(store.workFolds.isEmpty)
        store.seedTurnStart(Date(timeIntervalSince1970: 1_765_199_990))
        store.clock = { Date(timeIntervalSince1970: 1_765_200_050) }
        store.apply(event("message.delta", #"{"text":"Done."}"#))
        store.apply(event("session.info", #"{"running": false}"#))
        let fold = try #require(store.workFolds["row-1"])
        #expect(fold.duration == 60)
        #expect(fold.title == "Worked for 1m")
    }

    @Test func anIdleResumeStampsNoEnd() throws {
        let store = TranscriptStore()
        store.hydrate(rows(Self.turn))
        store.clock = { Date(timeIntervalSince1970: 1_800_000_000) }
        store.setRunning(false)
        #expect(try #require(store.workFolds["row-1"]).duration == 72)
    }

    @Test func durationFormat() {
        #expect(WorkLog.formatDuration(45) == "45s")
        #expect(WorkLog.formatDuration(594) == "9m 54s")
        #expect(WorkLog.formatDuration(60) == "1m")
        #expect(WorkLog.formatDuration(3720) == "1h 2m")
        #expect(WorkLog.formatDuration(3600) == "1h")
        #expect(WorkLog.formatDuration(0.4) == "0s")
    }

    // MARK: Fix round 1: turn boundaries

    @Test func aPromptQueuedMidTurnDoesNotSplitTheTurn() throws {
        let store = TranscriptStore()
        let first = store.appendUserMessage("one")
        guard case .user(let echo) = store.items[0], let sent = echo.timestamp else {
            Issue.record("expected the echo first")
            return
        }
        store.apply(event("message.start", admission: "a1"))
        store.runTool("t1", admission: "a1")
        // Sent mid-turn: the authority queues it behind the running turn.
        let second = store.appendUserMessage("two")
        store.bindEcho(second, admissionID: "a2")
        store.apply(
            event(
                "session.info",
                #"{"pending":[{"admission_id":"a2","status":"queued","input_id":"x","text":"two"}]}"#,
                admission: "a1"))
        store.runTool("t2", admission: "a1")
        store.apply(event("message.delta", #"{"text":"Answer one"}"#, admission: "a1"))
        store.apply(event("message.complete", #"{"text":"Answer one","status":"complete"}"#, admission: "a1"))
        store.clock = { sent.addingTimeInterval(40) }
        store.apply(event("session.info", #"{"running": false}"#))

        let foldOne = try #require(store.workFolds[first])
        #expect(store.workFolds.count == 1)
        #expect(foldOne.itemIDs.contains(try #require(store.toolItemID("t2"))))
        let answerOne = try #require(store.bubbleID("Answer one"))
        #expect(store.workFoldByItem[answerOne] == nil)
        #expect(foldOne.duration == 40)

        // The queued prompt runs and settles.
        store.apply(
            event(
                "session.info",
                #"{"running": true, "pending":[{"admission_id":"a2","status":"running","input_id":"x","text":"two"}]}"#,
                admission: "a2"))
        store.apply(event("message.start", admission: "a2"))
        store.runTool("t3", admission: "a2")
        store.apply(event("message.delta", #"{"text":"Answer two"}"#, admission: "a2"))
        store.apply(event("message.complete", #"{"text":"Answer two","status":"complete"}"#, admission: "a2"))
        store.clock = { sent.addingTimeInterval(100) }
        store.apply(event("session.info", #"{"running": false, "pending":[]}"#))

        #expect(store.workFolds.count == 2)
        #expect(store.workFoldByItem[answerOne] == nil)
        #expect(store.workFolds[first]?.duration == 40)
        let foldTwo = try #require(store.workFolds[second])
        #expect(foldTwo.itemIDs.contains(try #require(store.toolItemID("t3"))))
        #expect(!foldTwo.itemIDs.contains(try #require(store.toolItemID("t2"))))
        #expect(store.workFoldByItem[try #require(store.bubbleID("Answer two"))] == nil)
    }

    @Test func aLegacyQueuedPromptStartsItsTurnWhereItRuns() throws {
        let store = TranscriptStore()
        let first = store.appendUserMessage("one")
        store.apply(event("message.start"))
        store.runTool("t1")
        let second = store.appendUserMessage("two", state: .queued)
        store.runTool("t2")
        store.apply(event("message.delta", #"{"text":"Answer one"}"#))
        store.apply(event("message.complete", #"{"text":"Answer one","status":"complete"}"#))
        // Chained: the queued prompt drains without an idle frame between.
        store.apply(event("message.start"))
        store.runTool("t3")
        store.apply(event("message.delta", #"{"text":"Answer two"}"#))
        store.apply(event("message.complete", #"{"text":"Answer two","status":"complete"}"#))
        store.apply(event("session.info", #"{"running": false}"#))

        #expect(store.workFolds.count == 2)
        #expect(store.workFoldByItem[try #require(store.bubbleID("Answer one"))] == nil)
        #expect(store.workFoldByItem[try #require(store.toolItemID("t2"))] == first)
        #expect(store.workFoldByItem[try #require(store.toolItemID("t3"))] == second)
    }

    @Test func aBackendStartedTurnGetsItsOwnFold() throws {
        let store = TranscriptStore()
        let first = store.appendUserMessage("go")
        guard case .user(let echo) = store.items[0], let sent = echo.timestamp else {
            Issue.record("expected the echo first")
            return
        }
        store.apply(event("message.start"))
        store.runTool("t1")
        store.apply(event("message.delta", #"{"text":"Answer"}"#))
        store.apply(event("message.complete", #"{"text":"Answer","status":"complete"}"#))
        store.clock = { sent.addingTimeInterval(72) }
        store.apply(event("session.info", #"{"running": false}"#))
        #expect(store.workFolds[first]?.duration == 72)

        // An hour later a background process finishes and the gateway runs a
        // turn on its own.
        store.clock = { sent.addingTimeInterval(3600) }
        store.apply(
            event(
                "message.start",
                #"{"display_kind":"process_complete","display_text":"Background Process Finished: sleep 6","text":"[IMPORTANT: done]"}"#))
        store.runTool("t2")
        store.apply(event("message.delta", #"{"text":"Noted"}"#))
        store.apply(event("message.complete", #"{"text":"Noted","status":"complete"}"#))
        store.clock = { sent.addingTimeInterval(3700) }
        store.apply(event("session.info", #"{"running": false}"#))

        #expect(store.workFolds.count == 2)
        #expect(store.workFolds[first]?.duration == 72)
        #expect(store.workFoldByItem[try #require(store.bubbleID("Answer"))] == nil)
        #expect(store.workFoldByItem[try #require(store.toolItemID("t2"))] != first)
        let header = store.items.contains {
            if case .notice(let n) = $0 { return n.text == "Background Process Finished: sleep 6" }
            return false
        }
        #expect(header)
    }

    @Test func aHydratedBackendTurnIsItsOwnTurn() throws {
        let store = TranscriptStore()
        store.hydrate(rows(#"""
            [{"id":1,"role":"user","content":"go","timestamp":1765200000},
             {"id":2,"role":"tool","tool_name":"terminal","tool_call_id":"c1","timestamp":1765200030},
             {"id":3,"role":"assistant","content":"Answer","timestamp":1765200072},
             {"id":4,"role":"user","content":"[IMPORTANT: done]","display_kind":"process_complete","display_metadata":{"display_text":"Background Process Finished"},"timestamp":1765203600},
             {"id":5,"role":"tool","tool_name":"terminal","tool_call_id":"c2","timestamp":1765203610},
             {"id":6,"role":"assistant","content":"Noted","timestamp":1765203620}]
            """#))
        #expect(store.workFolds.count == 2)
        #expect(store.workFolds["row-1"]?.duration == 72)
        #expect(store.workFolds["row-4"]?.itemIDs == ["row-5"])
        #expect(store.workFoldByItem["row-3"] == nil)
    }

    @Test func aSettleWithoutActivityKeepsTheEarlierEnd() throws {
        let store = TranscriptStore()
        let first = store.appendUserMessage("go")
        guard case .user(let echo) = store.items[0], let sent = echo.timestamp else {
            Issue.record("expected the echo first")
            return
        }
        store.apply(event("message.start"))
        store.runTool("t1")
        store.clock = { sent.addingTimeInterval(30) }
        store.apply(event("session.info", #"{"running": false}"#))
        store.clock = { sent.addingTimeInterval(900) }
        store.apply(event("session.info", #"{"running": true}"#))
        store.apply(event("session.info", #"{"running": false}"#))
        #expect(store.workFolds[first]?.duration == 30)
    }

    // MARK: Fix round 2: an echo queued after it was sent

    @Test func anEchoQueuedAfterItsSendStillStartsItsTurnWhereItRuns() throws {
        let store = TranscriptStore()
        let first = store.appendUserMessage("one")
        // Sent before the first turn's start arrives; the authority queues it.
        let second = store.appendUserMessage("two", state: .sending)
        store.bindEcho(second, admissionID: "a2")
        store.apply(
            event(
                "session.info",
                #"{"pending":[{"admission_id":"a2","status":"queued","input_id":"x","text":"two"}]}"#))
        store.apply(event("message.start", #"{"turn_id":"t-1"}"#, admission: "a1"))
        store.runTool("t1", admission: "a1")
        store.apply(event("message.delta", #"{"text":"Answer one"}"#, admission: "a1"))
        store.apply(event("message.complete", #"{"text":"Answer one","status":"complete"}"#, admission: "a1"))
        store.apply(event("session.info", #"{"running": false}"#))
        #expect(store.workFolds.keys.sorted() == [first])

        // Its start is published before the queue update that says it runs.
        store.apply(event("message.start", #"{"turn_id":"t-2"}"#, admission: "a2"))
        store.apply(
            event(
                "session.info",
                #"{"running": true, "pending":[{"admission_id":"a2","status":"running","input_id":"x","text":"two"}]}"#,
                admission: "a2"))
        store.runTool("t3", admission: "a2")
        store.apply(event("message.delta", #"{"text":"Answer two"}"#, admission: "a2"))
        store.apply(event("message.complete", #"{"text":"Answer two","status":"complete"}"#, admission: "a2"))
        store.apply(event("session.info", #"{"running": false, "pending":[]}"#))

        #expect(Set(store.workFolds.keys) == [first, second])
        #expect(store.workFoldByItem[try #require(store.toolItemID("t1"))] == first)
        #expect(store.workFoldByItem[try #require(store.toolItemID("t3"))] == second)
        #expect(store.workFoldByItem[try #require(store.bubbleID("Answer one"))] == nil)
        #expect(store.workFoldByItem[try #require(store.bubbleID("Answer two"))] == nil)
    }

    @Test func aLegacyEchoQueuedAfterTheTurnStartedDoesNotSplitIt() throws {
        let store = TranscriptStore()
        let first = store.appendUserMessage("one")
        let second = store.appendUserMessage("two", state: .sending)
        store.apply(event("message.start"))
        // The legacy submit reply lands after the first turn started.
        store.setUserMessageState(id: second, .queued)
        store.runTool("t1")
        store.apply(event("message.delta", #"{"text":"Answer one"}"#))
        store.apply(event("message.complete", #"{"text":"Answer one","status":"complete"}"#))
        store.apply(event("message.start"))
        store.runTool("t3")
        store.apply(event("message.delta", #"{"text":"Answer two"}"#))
        store.apply(event("message.complete", #"{"text":"Answer two","status":"complete"}"#))
        store.apply(event("session.info", #"{"running": false}"#))

        #expect(Set(store.workFolds.keys) == [first, second])
        #expect(store.workFoldByItem[try #require(store.toolItemID("t1"))] == first)
        #expect(store.workFoldByItem[try #require(store.toolItemID("t3"))] == second)
        #expect(store.workFoldByItem[try #require(store.bubbleID("Answer one"))] == nil)
    }

    @Test func aReplayedBackendStartAddsNoSecondHeader() {
        let store = TranscriptStore()
        let start = #"{"turn_id":"t-9","display_kind":"process_complete","display_text":"Background Process Finished: sleep 6"}"#
        store.apply(event("message.start", start, admission: "a9"))
        store.runTool("t1", admission: "a9")
        store.apply(event("message.start", start, admission: "a9"))
        let headers = store.items.filter {
            if case .notice(let n) = $0 { return n.opensTurn }
            return false
        }
        #expect(headers.count == 1)
    }

    /// The chat opened mid-turn with nothing persisted: the echo of a prompt
    /// sent then is the first item, and the turn it ran later is anchored
    /// to it. The unloaded turn before it gets its own key.
    @Test func anAnchoredEchoAtIndexZeroDoesNotShareItsKey() throws {
        let items: [TranscriptItem] = [
            .user(UserMessage(id: "u1", text: "two")),
            .tool(ToolActivity(id: "t1", name: "terminal")),
            .assistant(AssistantMessage(id: "a1", text: "Answer one")),
            .assistant(AssistantMessage(id: "b0", reasoning: "think")),
            .tool(ToolActivity(id: "t2", name: "terminal")),
            .assistant(AssistantMessage(id: "b1", text: "Answer two")),
        ]
        let boundaries = TurnBoundaries(deferred: ["u1"], anchors: ["b0": "u1"])
        let segments = WorkLog.segments(of: items, boundaries)
        #expect(segments.map(\.key) == ["lead:u1", "u1"])
        #expect(segments.map(\.range) == [0..<3, 3..<6])

        let folds = WorkLog.folds(in: items, running: false, boundaries: boundaries)
        #expect(Set(folds.map(\.id)).count == folds.count)
        let lead = try #require(folds.first { $0.id == "lead:u1" })
        #expect(lead.itemIDs == ["t1"])
        let second = try #require(folds.first { $0.id == "u1" })
        #expect(second.itemIDs == ["b0", "t2"])
        // An unanchored first item keeps its own id as its key.
        #expect(WorkLog.segments(of: items, TurnBoundaries()).first?.key == "u1")
    }

    @Test func expansionIsRememberedPerFold() {
        var expansion = WorkLogExpansion()
        #expect(!expansion.isExpanded("a", expandAll: false))
        #expect(expansion.isExpanded("a", expandAll: true))
        expansion.toggle("a", expandAll: false)
        #expect(expansion.isExpanded("a", expandAll: false))
        // The reader's choice outlives a later change of the setting.
        #expect(expansion.isExpanded("a", expandAll: true))
        expansion.toggle("b", expandAll: true)
        #expect(!expansion.isExpanded("b", expandAll: true))
        #expect(!expansion.isExpanded("c", expandAll: false))
    }
}
