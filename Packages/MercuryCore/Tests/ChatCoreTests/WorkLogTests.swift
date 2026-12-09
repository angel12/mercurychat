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
}
