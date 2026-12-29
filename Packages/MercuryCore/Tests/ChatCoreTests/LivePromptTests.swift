import Foundation
import MercuryKit
import Testing

@testable import ChatCore

/// `message.start` carries the turn's human prompt (hermes v1.1.1), so a
/// prompt sent from another device shows in an open chat when its turn starts.
@MainActor
@Suite("Prompts from other devices")
struct LivePromptTests {
    private func start(_ fields: String, admission: String? = nil) -> GatewayEvent {
        event("message.start", "{\(fields)}", admission: admission)
    }

    private func queueOwn(_ store: TranscriptStore, _ text: String, submission: String) {
        let echo = store.appendUserMessage(text, state: .queued)
        store.bindEcho(echo, submissionID: submission)
        store.bindEcho(echo, admissionID: "admission-" + submission)
    }

    private func finish(_ store: TranscriptStore, reply: String, persisted: String = "") {
        store.apply(event("message.delta", #"{"text":"\#(reply)"}"#))
        store.apply(event("message.complete", #"{"text":"\#(reply)"\#(persisted)}"#))
        store.setRunning(false)
    }

    private func texts(_ store: TranscriptStore) -> [String] {
        store.items.map { item in
            switch item {
            case .user(let m): "u:" + m.text
            case .assistant(let m): "a:" + m.text
            case .tool(let t): "t:" + t.name
            case .notice(let n): "n:" + n.text
            }
        }
    }

    @Test func anotherDevicesPromptShowsAboveItsReply() {
        let store = TranscriptStore()
        let echoes = store.userEchoCounter
        store.apply(start(#""turn_id":"t1","user_text":"from the Mac","user_submission_id":"s1""#))
        #expect(store.running)
        finish(
            store, reply: "Hi",
            persisted: #","persisted_turn":{"row_ids":[5,6],"complete":true,"user_row_id":5,"final_assistant_row_id":6}"#)
        #expect(texts(store) == ["u:from the Mac", "a:Hi"])
        #expect(store.items.map(\.rowID) == [5, 6])
        // Not this device's send: the view must not jump to it.
        #expect(store.userEchoCounter == echoes)

        store.hydrate(transcriptRows(
            #"[{"id":5,"role":"user","content":"from the Mac"},{"id":6,"role":"assistant","content":"Hi"}]"#))
        #expect(texts(store) == ["u:from the Mac", "a:Hi"])
    }

    @Test func attachmentsShowAsChipsAndTheStoredRowReplacesThem() {
        let store = TranscriptStore()
        store.apply(start(
            #""turn_id":"t1","user_text":"look","user_attachment_refs":["@image:/tmp/a.png","@file:`/tmp/my notes.txt`"],"user_submission_id":"s1""#))
        #expect(users(store).first?.text == "look")
        #expect(users(store).first?.attachments.map(\.filename) == ["a.png", "my notes.txt"])
        #expect(users(store).first?.attachments.map(\.kind) == [.image, .file])
        finish(store, reply: "Nice")
        store.hydrate(transcriptRows(
            #"[{"id":1,"role":"user","content":"look\n@image:/tmp/a.png\n@file:`/tmp/my notes.txt`"},{"id":2,"role":"assistant","content":"Nice"}]"#))
        #expect(texts(store) == ["u:look", "a:Nice"])
    }

    @Test func aRepeatedStartAddsNothing() {
        let store = TranscriptStore()
        let frame = start(#""turn_id":"t1","user_text":"hello""#)
        store.apply(frame)
        store.apply(frame)
        #expect(texts(store) == ["u:hello", "a:"])
    }

    @Test func serversAndTurnsWithoutAPromptDrawNone() {
        let store = TranscriptStore()
        store.apply(start(#""turn_id":"t1""#))
        #expect(texts(store) == ["a:"])
        finish(store, reply: "one")
        store.apply(start(
            #""turn_id":"t2","display_kind":"process_complete","display_text":"Build finished","user_text":"raw""#))
        #expect(texts(store) == ["a:one", "n:Build finished", "a:"])
    }

    // MARK: This device's own sends

    @Test func anOwnSendIsMatchedBeforeItsReceiptEvenWhenReworded() {
        let store = TranscriptStore()
        let echo = store.appendUserMessage("/plan it", state: .sending)
        store.bindEcho(echo, submissionID: "s1")
        store.apply(start(#""turn_id":"t1","user_text":"/plan  it","user_submission_id":"s1""#, admission: "a1"))
        #expect(texts(store) == ["u:/plan it", "a:"])
    }

    @Test func aStartForAnotherSubmissionIsNotAnIdenticalOwnSend() {
        let store = TranscriptStore()
        let echo = store.appendUserMessage("continue", state: .sending)
        store.bindEcho(echo, submissionID: "mine")
        store.apply(start(#""turn_id":"t1","user_text":"continue","user_submission_id":"theirs""#))
        #expect(texts(store) == ["u:continue", "u:continue", "a:"])
        finish(store, reply: "ok")
        store.apply(start(#""turn_id":"t2","user_text":"continue","user_submission_id":"mine""#))
        #expect(users(store).count == 2)
    }

    @Test func theLegacyWireMatchesAnOwnSendByText() {
        let store = TranscriptStore()
        // Bound here, but the legacy wire never sends the id on.
        let echo = store.appendUserMessage("hi", state: .sending)
        store.bindEcho(echo, submissionID: "s1")
        store.apply(start(#""turn_id":"t1","user_text":"hi""#))
        #expect(texts(store) == ["u:hi", "a:"])
        finish(store, reply: "Hello")
        // Answered once: the same words again are another device's.
        store.apply(start(#""turn_id":"t2","user_text":"hi""#))
        #expect(texts(store) == ["u:hi", "a:Hello", "u:hi", "a:"])
    }

    @Test func anotherDevicesTurnLeavesAnOwnQueuedPromptWaiting() {
        let store = TranscriptStore()
        store.apply(start(#""turn_id":"t1","user_text":"first""#))
        let echo = store.appendUserMessage("mine", state: .sending)
        store.setUserMessageState(id: echo, .queued)
        finish(store, reply: "one")
        store.apply(start(#""turn_id":"t2","user_text":"theirs""#))
        #expect(users(store).first { $0.id == echo }?.sendState == .queued)
        #expect(users(store).map(\.text) == ["first", "mine", "theirs"])
        finish(store, reply: "two")
        store.apply(start(#""turn_id":"t3","user_text":"mine""#))
        #expect(users(store).first { $0.id == echo }?.sendState == .sent)
        // Drawn where it runs, below the prompt that ran before it.
        #expect(texts(store) == ["u:first", "a:one", "u:theirs", "a:two", "u:mine", "a:"])
    }

    /// Which bubbles a joined prompt leaves: ours in place, the rest drawn.
    @Test(arguments: [
        // A photo without a caption, from another device, then ours.
        (["one"], #""one\n\n""#, #"["@image:/a.png"]"#, ["one:0", ":1"]),
        (["one", ""], #""one\n\n""#, #"["@image:/a.png"]"#, ["one:0", ":1"]),
        ([""], #""\n\ntheirs""#, #"["@image:/a.png"]"#, [":1", "theirs:0"]),
        ([""], #""theirs\n\n""#, #"["@image:/a.png"]"#, [":1", "theirs:0"]),
        // Their file, above our text.
        (["one"], #""look\n@file:/x.txt\n\none""#, "[]", ["one:0", "look:1"]),
        // Their text starts with ours.
        (["ok"], #""ok\nplus this\n\nok""#, "[]", ["ok:0", "ok\nplus this:0"]),
        // Their text ends in a line break.
        (["one"], #""theirs\n\n\none""#, "[]", ["one:0", "theirs:0"]),
    ] as [([String], String, String, [String])])
    func aBatchTellsItsSendsApart(_ own: [String], _ text: String, _ refs: String, _ shown: [String]) {
        let store = TranscriptStore()
        for (index, caption) in own.enumerated() {
            let photo = MessageAttachment(id: "p", kind: .image, filename: "a.png")
            let echo = store.appendUserMessage(caption, attachments: caption.isEmpty ? [photo] : [], state: .queued)
            store.bindEcho(echo, submissionID: "s\(index)")
            store.bindEcho(echo, admissionID: "a\(index)")
        }
        // Text first means another device heads the batch.
        let head = text.hasPrefix("\"theirs") || text.contains("look") || text.contains("plus") ? "x" : "s0"
        store.apply(start(
            #""turn_id":"t1","user_text":\#(text),"user_attachment_refs":\#(refs),"user_submission_id":"\#(head)","user_prompt_deferred":true,"user_prompt_batch":true"#))
        #expect(users(store).map { "\($0.text):\($0.attachments.count)" } == shown)
        #expect(users(store).allSatisfy { $0.sendState == .sent })
    }

    /// Nothing names the sender, but ours is still going out.
    @Test func aLegacySendGoingOutDoesntHideAnothersPrompt() {
        let store = TranscriptStore()
        let echo = store.appendUserMessage("mine", state: .sending)
        store.apply(start(#""turn_id":"t1","user_text":"other""#))
        #expect(users(store).map(\.text) == ["mine", "other"])
        #expect(users(store).first?.sendState == .sending)
        #expect(!store.hasStarted(echo))
    }

    // MARK: Reopened chats

    @Test func aResumedTurnsPromptIsNotDrawnTwice() {
        let store = TranscriptStore()
        store.restoreInflight(user: "long job", assistant: "", streaming: true)
        store.setRunning(true)
        store.apply(start(#""turn_id":"t1","user_text":"long job, reworded","user_submission_id":"s1""#))
        #expect(users(store).map(\.text) == ["long job"])
        finish(store, reply: "Done")
        store.apply(start(#""turn_id":"t2","user_text":"next","user_submission_id":"s2""#))
        #expect(users(store).map(\.text) == ["long job", "next"])
    }

    @Test func aPromptAlreadyInHistoryIsNotDrawnAgain() {
        let store = TranscriptStore()
        store.hydrate(transcriptRows(
            #"[{"id":1,"role":"user","content":"hi","display_metadata":{"submission_id":"s1"}}]"#))
        store.apply(start(#""turn_id":"t1","user_text":"hi","user_submission_id":"s1""#))
        #expect(users(store).count == 1)

        let legacy = TranscriptStore()
        legacy.hydrate(transcriptRows(#"[{"id":1,"role":"user","content":"hi"}]"#))
        legacy.apply(start(#""turn_id":"t1","user_text":"hi""#))
        #expect(users(legacy).count == 1)
    }

    @Test func aRestoredQueuedPromptStartsInPlace() {
        let store = TranscriptStore()
        store.restoreQueuedPrompt("next up")
        store.apply(start(#""turn_id":"t1","user_text":"next up","user_submission_id":"desktop-1""#))
        #expect(users(store).map(\.text) == ["next up"])
        #expect(users(store).first?.sendState == .sent)
    }

    // MARK: Prompts the frame doesn't fully carry

    @Test func ownSendsRunAsOneTurnStayAndShareTheirStoredRow() {
        let store = TranscriptStore()
        for (text, id) in [("one", "s1"), ("two", "s2")] {
            queueOwn(store, text, submission: id)
        }
        store.apply(start(
            #""turn_id":"t1","user_text":"one\n\ntwo","user_submission_id":"s1","user_prompt_deferred":true,"user_prompt_batch":true"#))
        #expect(users(store).map(\.text) == ["one", "two"])
        finish(store, reply: "both")
        store.hydrate(transcriptRows(
            #"[{"id":1,"role":"user","content":"one\n\ntwo","display_metadata":{"submission_id":"s1","submission_ids":["s1","s2"]}},{"id":2,"role":"assistant","content":"both"}]"#))
        #expect(texts(store) == ["u:one\n\ntwo", "a:both"])
    }

    /// `hermes serve` joins queued sends too, but names no sender or batch.
    @Test func theLegacyWiresJoinedSendsStayOurs() {
        let store = TranscriptStore()
        store.setRunning(true)
        for text in ["one", "two"] { store.appendUserMessage(text, state: .queued) }
        store.apply(start(#""turn_id":"t2","user_text":"one\n\ntwo""#))
        #expect(texts(store) == ["u:one", "u:two", "a:"])
        #expect(users(store).allSatisfy { $0.sendState == .sent })
    }

    /// The server stores a joined turn as one row, whoever sent its parts, and
    /// whether or not its end was seen here.
    @Test(arguments: ["one\\n\\ntheirs", "theirs\\n\\none", "one\\n\\ntwo"], [true, false])
    func aLegacyJoinedTurnGivesWayToItsStoredRow(_ text: String, _ endSeen: Bool) {
        let store = TranscriptStore()
        store.setRunning(true)
        for own in ["one", "two"] where text.contains(own) { store.appendUserMessage(own, state: .queued) }
        store.apply(start(#""turn_id":"t2","user_text":"\#(text)""#))
        #expect(users(store).count == 2)
        if endSeen {
            finish(
                store, reply: "both",
                persisted: #","persisted_turn":{"row_ids":[5,6],"complete":true,"user_row_id":5,"final_assistant_row_id":6}"#)
        }
        store.hydrate(transcriptRows(
            #"[{"id":5,"role":"user","content":"\#(text)"},{"id":6,"role":"assistant","content":"both"}]"#))
        #expect(users(store).count == 1)
        #expect(texts(store).last == "a:both")
        #expect(store.items.count == 2)
    }

    /// Reconnecting before the row is stored: the snapshot's prompt is the
    /// bubbles already here.
    @Test func aResumeMatchesALegacyJoinedTurn() {
        let store = TranscriptStore()
        store.setRunning(true)
        store.appendUserMessage("one", state: .queued)
        store.apply(start(#""turn_id":"t2","user_text":"one\n\ntheirs""#))
        store.hydrate([])
        store.restoreInflight(user: "one\n\ntheirs", assistant: "so far", streaming: true)
        #expect(texts(store) == ["u:one", "u:theirs", "a:so far"])
    }

    @Test(arguments: [
        (#""user_text":"one\n\ntheirs","user_submission_id":"s1""#),
        (#""user_text":"theirs\n\none","user_submission_id":"theirs""#),
    ])
    func aBatchShowsOnlyWhatIsntHere(_ fields: String) {
        let store = TranscriptStore()
        queueOwn(store, "one", submission: "s1")
        store.apply(start(
            #""turn_id":"t1",\#(fields),"user_prompt_deferred":true,"user_prompt_batch":true"#))
        #expect(users(store).map(\.text) == ["one", "theirs"])
        finish(store, reply: "both")
        // The stored row holds both, whether or not the turn's end was seen.
        store.hydrate(transcriptRows(
            #"[{"id":1,"role":"user","content":"joined","display_metadata":{"submission_id":"s1","submission_ids":["s1","theirs"]}},{"id":2,"role":"assistant","content":"both"}]"#))
        #expect(texts(store) == ["u:joined", "a:both"])
    }

    /// The echo's submit hasn't gone out: the same words in a batch aren't it.
    @Test func aBatchDoesntClaimASendStillGoingOut() {
        let store = TranscriptStore()
        let echo = store.appendUserMessage("continue", state: .sending)
        store.bindEcho(echo, submissionID: "mine")
        store.apply(start(
            #""turn_id":"t1","user_text":"look\n\ncontinue","user_submission_id":"x","user_prompt_deferred":true,"user_prompt_batch":true"#))
        #expect(users(store).map(\.text) == ["continue", "look\n\ncontinue"])
        #expect(users(store).first?.sendState == .sending)
    }

    @Test func aJoinedSendsFilesStayWithTheirSender() {
        let store = TranscriptStore()
        store.setRunning(true)
        store.appendUserMessage(
            "look", attachments: [MessageAttachment(id: "f", kind: .file, filename: "x")], state: .queued)
        store.appendUserMessage("two", state: .queued)
        store.apply(start(#""turn_id":"t2","user_text":"look\n@file:/x\n\ntwo""#))
        #expect(users(store).map(\.text) == ["look", "two"])

    }

    /// A steer that came too late for its turn runs as the next one.
    @Test func aSteerIsOursForTheNextStartOnly() {
        let store = TranscriptStore()
        store.setRunning(true)
        store.noteJoinedTurn(store.appendUserMessage("focus"))
        finish(store, reply: "ok")
        store.apply(start(#""turn_id":"t2","user_text":"focus""#))
        #expect(users(store).count == 1)

        store.noteJoinedTurn(store.appendUserMessage("again"))
        finish(store, reply: "ok")
        store.apply(start(#""turn_id":"t3","user_text":"other""#))
        finish(store, reply: "ok")
        store.apply(start(#""turn_id":"t4","user_text":"again""#))
        #expect(users(store).map(\.text) == ["focus", "again", "other", "again"])
    }

    @Test func aFailedLegacySendThatRanIsSentNotDuplicated() {
        let store = TranscriptStore()
        store.appendUserMessage("hi", state: .failed)
        store.apply(start(#""turn_id":"t1","user_text":"hi""#))
        #expect(users(store).map(\.sendState) == [.sent])
    }

    @Test func aResumeMatchesAPromptDrawnWithItsFile() {
        let store = TranscriptStore()
        store.apply(start(#""turn_id":"t1","user_text":"look\n@file:/tmp/a.txt""#))
        store.restoreInflight(user: "look\n@file:/tmp/a.txt", assistant: "", streaming: true)
        #expect(users(store).map(\.text) == ["look"])
        #expect(users(store).first?.attachments.count == 1)
    }
}
