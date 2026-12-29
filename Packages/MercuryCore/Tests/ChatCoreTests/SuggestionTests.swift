import Foundation
import MercuryKit
import Testing

@testable import ChatCore

/// The likely next message Hermes offers after a turn (`prompt.suggestion`).
@MainActor
@Suite("Suggested messages")
struct SuggestionTests {
    private func afterTurn(_ id: String) -> TranscriptStore {
        let store = TranscriptStore()
        store.apply(event("message.start", #"{"turn_id":"\#(id)","user_text":"hi"}"#))
        store.apply(event("message.complete", #"{"text":"ok"}"#))
        store.setRunning(false)
        return store
    }

    private func suggest(_ store: TranscriptStore, turn: String) {
        store.apply(event("prompt.suggestion", #"{"text":" run the tests ","turn_id":"\#(turn)"}"#))
    }

    @Test func aSuggestionLastsUntilTheNextMessage() {
        let store = afterTurn("t1")
        suggest(store, turn: "t1")
        #expect(store.suggestion == "run the tests")
        store.appendUserMessage("something else")
        #expect(store.suggestion == nil)
        // Published before the server had that message.
        suggest(store, turn: "t1")
        #expect(store.suggestion == nil)

        // Another device's prompt starts a turn here too.
        let other = afterTurn("t1")
        suggest(other, turn: "t1")
        other.apply(event("message.start", #"{"turn_id":"t2","user_text":"theirs"}"#))
        #expect(other.suggestion == nil)
    }

    @Test func aSuggestionForAnOlderTurnIsIgnored() {
        let store = afterTurn("t2")
        suggest(store, turn: "t1")
        #expect(store.suggestion == nil)
    }
}
