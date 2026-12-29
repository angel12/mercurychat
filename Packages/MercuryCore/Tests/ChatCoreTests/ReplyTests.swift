import Foundation
import MercuryKit
import Testing

@testable import ChatCore

/// Replies quote an earlier message (hermes v1.0.8 `reply_to`).
@MainActor
@Suite("Replies")
struct ReplyTests {
    private let quote = ReplyTarget(author: .assistant, text: "the earlier answer", messageID: "m1", rowID: 2)!

    private func users(_ store: TranscriptStore) -> [UserMessage] {
        store.items.compactMap { if case .user(let message) = $0 { message } else { nil } }
    }

    @Test func onlyFinishedMessagesCanBeRepliedTo() {
        func user(_ text: String, _ state: UserMessage.SendState, files: [MessageAttachment] = []) -> ReplyTarget? {
            TranscriptItem.user(UserMessage(id: "u", text: text, attachments: files, sendState: state, rowID: 4)).replyTarget
        }
        #expect(user("hi", .sent) == ReplyTarget(author: .user, text: "hi", messageID: "u", rowID: 4))
        #expect(user("hi", .queued) != nil)
        #expect(user("hi", .sending) == nil)
        #expect(user("hi", .failed) == nil)
        #expect(user("hi", .unconfirmed) == nil)
        let photo = MessageAttachment(id: "p", kind: .image, filename: "photo.jpg")
        #expect(user("", .sent, files: [photo])?.excerpt == "photo.jpg")

        #expect(TranscriptItem.assistant(AssistantMessage(id: "a", text: "done")).replyTarget?.author == .assistant)
        #expect(TranscriptItem.assistant(AssistantMessage(id: "a", text: "do", isStreaming: true)).replyTarget == nil)
        #expect(TranscriptItem.assistant(AssistantMessage(id: "a", reasoning: "hm")).replyTarget == nil)
        #expect(TranscriptItem.notice(SystemNotice(id: "n", text: "note")).replyTarget == nil)
    }

    @Test func aStoredReplyShowsItsQuoteAndReplacesTheEcho() {
        let store = TranscriptStore()
        store.appendUserMessage("why?", replyTo: quote)
        #expect(users(store).first?.replyTo == quote)
        store.hydrate(transcriptRows(
            #"[{"id":5,"role":"user","content":"why?","display_metadata":{"reply_to":{"author":"assistant","excerpt":"the earlier answer","row_id":2}}}]"#))
        #expect(users(store).count == 1)
        #expect(users(store).first?.replyTo?.excerpt == "the earlier answer")
    }

    @Test func aResumedReplyKeepsItsQuote() {
        let store = TranscriptStore()
        store.restoreInflight(user: "why?", replyTo: quote, assistant: "", streaming: true)
        #expect(users(store).first?.replyTo == quote)
    }

    /// Another device's reply starts without its quote. Its stored row has it.
    @Test func anothersReplyGetsItsQuoteWhenTheTurnEnds() {
        let store = TranscriptStore()
        store.apply(event(
            "message.start", #"{"turn_id":"t1","user_text":"why?","user_submission_id":"d1","user_prompt_deferred":true}"#))
        #expect(users(store).map(\.text) == ["why?"])
        #expect(store.takeIncompletePromptRow() == nil)
        store.apply(event(
            "message.complete",
            #"{"text":"ok","persisted_turn":{"row_ids":[5,6],"complete":true,"user_row_id":5,"final_assistant_row_id":6}}"#))
        store.setRunning(false)
        #expect(store.takeIncompletePromptRow() == 5)
        #expect(store.takeIncompletePromptRow() == nil)

        // A turn that began since is left alone.
        store.apply(event("message.start", #"{"turn_id":"t2","user_text":"next","user_submission_id":"d2"}"#))
        let before = store.items.count
        store.adoptReply(
            from: transcriptRows(
                #"[{"id":5,"role":"user","content":"why?","display_metadata":{"reply_to":{"author":"assistant","excerpt":"the earlier answer","row_id":2}}}]"#),
            rowID: 5)
        #expect(store.items.count == before)
        #expect(users(store).map { $0.replyTo?.excerpt } == ["the earlier answer", nil])
    }

    @Test func aPlainPromptFromAnotherDeviceNeedsNoRead() {
        let store = TranscriptStore()
        store.apply(event("message.start", #"{"turn_id":"t1","user_text":"hi","user_submission_id":"d1"}"#))
        store.apply(event(
            "message.complete",
            #"{"text":"ok","persisted_turn":{"row_ids":[5,6],"complete":true,"user_row_id":5,"final_assistant_row_id":6}}"#))
        store.setRunning(false)
        #expect(store.takeIncompletePromptRow() == nil)
    }
}
