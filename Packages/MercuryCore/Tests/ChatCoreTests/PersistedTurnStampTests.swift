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

/// A reply that just finished carries no row id until a re-hydrate, so it
/// could not be branched from. `message.complete`'s `persisted_turn` stamps
/// the turn's echo and final reply (Desktop does the same with its live
/// messages).
@MainActor
@Suite("persisted_turn stamping")
struct PersistedTurnStampTests {
    private func users(_ store: TranscriptStore) -> [UserMessage] {
        store.items.compactMap { if case .user(let m) = $0 { return m } else { return nil } }
    }

    private func replies(_ store: TranscriptStore) -> [AssistantMessage] {
        store.items.compactMap { if case .assistant(let m) = $0 { return m } else { return nil } }
    }

    private func runTurn(_ store: TranscriptStore, _ text: String, user: Int, reply: Int) {
        _ = store.appendUserMessage(text)
        store.apply(event("message.start", #"{"turn_id":"t-\#(user)"}"#))
        store.apply(event("message.delta", #"{"text":"Reply to \#(text)"}"#))
        store.apply(event(
            "message.complete",
            #"{"text":"Reply to \#(text)","persisted_turn":{"row_ids":[\#(user),\#(reply)],"complete":true,"user_row_id":\#(user),"final_assistant_row_id":\#(reply)}}"#))
    }

    @Test func aFinishedTurnStampsItsEchoAndFinalReply() {
        let store = TranscriptStore()
        runTurn(store, "hi", user: 7, reply: 8)
        #expect(users(store).map(\.rowID) == [7])
        #expect(replies(store).map(\.rowID) == [8])
        #expect(store.items.map(\.rowID) == [7, 8])
    }

    @Test func onlyTheFinalReplyWithContentIsStamped() {
        let store = TranscriptStore()
        _ = store.appendUserMessage("check")
        store.apply(event("message.start", #"{"turn_id":"t1"}"#))
        store.apply(event("message.delta", #"{"text":"Looking"}"#))
        store.apply(event("tool.start", #"{"tool_id": "t1", "name": "web"}"#))
        store.apply(event("tool.complete", #"{"tool_id": "t1", "name": "web"}"#))
        store.apply(event("message.delta", #"{"text":"Found it"}"#))
        store.apply(event(
            "message.complete",
            #"{"text":"Looking Found it","persisted_turn":{"row_ids":[3,4,5,6],"complete":true,"user_row_id":3,"final_assistant_row_id":6}}"#))
        let stamped = replies(store).filter { $0.rowID != nil }
        #expect(stamped.map(\.text) == ["Found it"])
        #expect(stamped.map(\.rowID) == [6])
    }

    @Test func aRowIDIsNeverOverwritten() {
        let store = TranscriptStore()
        store.hydrate(rows(#"[{"id":1,"role":"user","content":"a"},{"id":2,"role":"assistant","content":"b"}]"#))
        store.apply(event(
            "message.complete",
            // No `text`: with no open bubble, a completion's text opens a
            // fresh reply bubble (#110), which would rightly take the stamp.
            #"{"persisted_turn":{"row_ids":[9,10],"complete":true,"user_row_id":9,"final_assistant_row_id":10}}"#))
        #expect(store.items.map(\.rowID) == [1, 2])
    }

    @Test func aPausedCompletionStampsToo() {
        let store = TranscriptStore()
        _ = store.appendUserMessage("long job")
        store.apply(event("message.start", #"{"turn_id":"t1"}"#))
        store.apply(event("message.delta", #"{"text":"Halfway"}"#))
        store.apply(event(
            "message.complete",
            #"{"text":"Halfway","paused":true,"persisted_turn":{"row_ids":[4,5],"complete":false,"user_row_id":4,"final_assistant_row_id":5}}"#))
        #expect(store.items.map(\.rowID) == [4, 5])
    }

    @Test func aSteeredSettleStampsNothing() {
        let store = TranscriptStore()
        _ = store.appendUserMessage("go")
        store.apply(event("message.start", #"{"turn_id":"t1"}"#))
        store.apply(event("message.delta", #"{"text":"Working"}"#))
        store.apply(event(
            "message.complete",
            #"{"admission_id":"a9","outcome":"steered","persisted_turn":{"row_ids":[4,5],"complete":true,"user_row_id":4,"final_assistant_row_id":5}}"#))
        #expect(store.items.allSatisfy { $0.rowID == nil })
    }

    @Test func reHydrationDropsStampedItemsByRowID() {
        let store = TranscriptStore()
        runTurn(store, "hi", user: 7, reply: 8)
        // The persisted reply text differs from the streamed one (the server
        // stored a cleaned copy): text matching alone would keep both.
        store.hydrate(rows(#"[{"id":7,"role":"user","content":"hi"},{"id":8,"role":"assistant","content":"Reply to hi, cleaned"}]"#))
        #expect(store.items.count == 2)
        #expect(store.items.map(\.rowID) == [7, 8])
    }

    /// #89 interaction: the stamped echo claims its own row, so a newer
    /// failed same-text echo keeps its bubble and retry control.
    @Test func aStampedEchoClaimsItsOwnRowFirst() {
        let store = TranscriptStore()
        store.hydrate(rows(#"[{"id":1,"role":"user","content":"repeat"},{"id":2,"role":"assistant","content":"done"}]"#))
        runTurn(store, "repeat", user: 3, reply: 4)
        let failed = store.appendUserMessage("repeat", state: .failed)

        store.hydrate(rows(#"""
            [{"id":1,"role":"user","content":"repeat"},{"id":2,"role":"assistant","content":"done"},
             {"id":3,"role":"user","content":"repeat"},{"id":4,"role":"assistant","content":"Reply to repeat"}]
            """#))

        #expect(users(store).map(\.rowID) == [1, 3, nil])
        #expect(users(store).last?.id == failed)
    }

    private func complete(_ store: TranscriptStore, _ text: String, user: Int, reply: Int) {
        store.apply(event(
            "message.complete",
            #"{"text":"\#(text)","persisted_turn":{"row_ids":[\#(user),\#(reply)],"complete":true,"user_row_id":\#(user),"final_assistant_row_id":\#(reply)}}"#))
    }

    /// I-1: a turn a queued prompt started stamps THAT prompt's echo (it
    /// sits in the previous segment), never a prompt still waiting in the
    /// newest segment. Misstamping the waiting one made re-hydrate drop it
    /// and resurrect the drained echo as a duplicate.
    @Test func aQueueStartedTurnStampsItsOwnPromptNotAWaitingOne() {
        let store = TranscriptStore()
        _ = store.appendUserMessage("one")
        store.apply(event("message.start", #"{"turn_id":"t1"}"#))
        store.apply(event("message.delta", #"{"text":"Answer one"}"#))
        let two = store.appendUserMessage("two", state: .queued)
        complete(store, "Answer one", user: 1, reply: 2)
        store.apply(event("message.start", #"{"turn_id":"t2"}"#))
        store.apply(event("message.delta", #"{"text":"Answer two"}"#))
        let three = store.appendUserMessage("three", state: .queued)
        complete(store, "Answer two", user: 3, reply: 4)

        #expect(users(store).map(\.rowID) == [1, 3, nil])
        #expect(users(store).first { $0.rowID == 3 }?.id == two)
        #expect(replies(store).map(\.rowID) == [2, 4])

        store.hydrate(rows(#"""
            [{"id":1,"role":"user","content":"one"},{"id":2,"role":"assistant","content":"Answer one"},
             {"id":3,"role":"user","content":"two"},{"id":4,"role":"assistant","content":"Answer two"}]
            """#))

        #expect(users(store).map(\.text) == ["one", "two", "three"])
        #expect(users(store).map(\.rowID) == [1, 3, nil])
        #expect(users(store).last?.id == three)
        #expect(users(store).last?.sendState == .queued)
    }

    /// I-1: a backend-started turn has no echo of its own: a prompt queued
    /// during it is not its echo and stays unstamped.
    @Test func anEchoLessTurnStampsNoQueuedEcho() {
        let store = TranscriptStore()
        store.apply(event("message.start", #"{"turn_id":"t1"}"#))
        store.apply(event("message.delta", #"{"text":"Job report"}"#))
        _ = store.appendUserMessage("later", state: .queued)
        complete(store, "Job report", user: 5, reply: 6)

        #expect(users(store).map(\.rowID) == [nil])
        #expect(replies(store).map(\.rowID) == [6])
    }
}
