import ChatCore
import Foundation
import MercuryKit
import Testing

/// Composer slash commands, `/btw`, and prompts forwarded to the gateway
/// that owns the chat (hermes v0.23, desktop contract 8). Slash text must
/// never reach `prompt.submit` as a message, a skill's expanded body must
/// never show in the bubble, and an unconfirmed forward must not offer a
/// retry that could run the prompt twice.
@Suite("Slash commands and shared-chat sends", .timeLimit(.minutes(1)))
@MainActor
struct SlashCommandControllerTests {
    private func requests(_ server: HermesTestServer, _ method: String) -> [TestRPCRequest] {
        server.rpcRequests.filter { $0.method == method }
    }

    private func notices(_ chat: ChatController) -> [SystemNotice] {
        chat.store.items.compactMap { item in
            if case .notice(let notice) = item { return notice }
            return nil
        }
    }

    @Test func legacyWindowsShareTheRuntimeAttachmentQueue() async throws {
        let script = LegacyChatScript()
        let gate = TestReplyGate()
        script.set("image.attach_bytes", .held(.result(["attached": true, "path": "staged.png"]), gate))
        script.set("prompt.submit", .result(["status": "streaming"]))
        var second: ChatController?
        let (chat, server, cleanup) = try await openScriptedChat(script) { second = $0.openChat(profile: nil) }
        defer { gate.open(); cleanup() }
        let other = try #require(second)
        await other.begin(.create(cwd: nil, title: nil))
        try #require(other.runtimeID == chat.runtimeID)
        let image = PendingAttachment(id: "a", filename: "a.png", data: Data([1]), kind: .image)
        let firstSend = Task { await chat.submit("with image", attachments: [image]) }
        try #require(await gate.reached.wait())
        let secondSend = Task { await other.submit("text only") }
        try #require(await eventually { chatUserMessages(other).first?.sendState == .sending })
        gate.open()
        await firstSend.value
        await secondSend.value
        #expect(requests(server, "prompt.submit").map { $0.params["text"] } == ["with image", "text only"])
    }

    @Test func commandOutputIsShownAndNothingIsSubmitted() async throws {
        let script = LegacyChatScript()
        script.set("slash.exec", .result(["output": "Current model: gpt-x"]))
        let (chat, server, cleanup) = try await openScriptedChat(script)
        defer { cleanup() }

        await chat.submit("/model gpt-x")

        #expect(requests(server, "slash.exec").last?.params["command"] == "model gpt-x")
        #expect(requests(server, "prompt.submit").isEmpty)
        #expect(chatUserMessages(chat).isEmpty)
        let notice = try #require(notices(chat).last)
        #expect(notice.text == "/model gpt-x\nCurrent model: gpt-x")
        #expect(notice.level == .output)
    }

    @Test func skillSendsItsBodyButShowsTheInvocation() async throws {
        let script = LegacyChatScript()
        script.set(
            "slash.exec",
            .result(["type": "skill", "name": "work", "message": "EXPANDED BODY", "display": "/work fix it"]))
        script.set("prompt.submit", .result(["status": "streaming"]))
        let (chat, server, cleanup) = try await openScriptedChat(script)
        defer { cleanup() }

        await chat.submit("/work fix it")

        #expect(requests(server, "prompt.submit").last?.params["text"] == "EXPANDED BODY")
        #expect(chatUserMessages(chat).map(\.text) == ["/work fix it"])
        #expect(chatUserMessages(chat).first?.sendState == .sent)
    }

    @Test func aSkillTakesTheReply() async throws {
        let script = LegacyChatScript()
        script.set("slash.exec", .result(["type": "skill", "name": "work", "message": "BODY", "display": "/work"]))
        script.set("prompt.submit", .result(["status": "streaming"]))
        let (chat, server, cleanup) = try await openScriptedChat(script)
        defer { cleanup() }
        chat.replyTarget = ReplyTarget(author: .assistant, text: "the answer", messageID: "m1", rowID: 2)

        await chat.submit("/work")

        #expect(requests(server, "prompt.submit").last?.params["reply_to"]?["excerpt"] == "the answer")
        #expect(chatUserMessages(chat).first?.replyTo?.excerpt == "the answer")
        #expect(chat.replyTarget == nil)
    }

    @Test func aSkillTakesItsAttachments() async throws {
        let script = LegacyChatScript()
        script.set("slash.exec", .result(["type": "skill", "name": "work", "message": "BODY", "display": "/work fix it"]))
        script.set("image.attach_bytes", .result(["attached": true, "path": "staged.png"]))
        script.set("prompt.submit", .error(code: 5000, message: "boom"))
        let (chat, server, cleanup) = try await openScriptedChat(script)
        defer { cleanup() }
        let image = PendingAttachment(id: "a", filename: "a.png", data: Data([1]), kind: .image)

        await chat.submit("/work fix it", attachments: [image])
        let echo = try #require(chatUserMessages(chat).first)
        #expect(echo.text == "/work fix it")
        #expect(echo.attachments.map(\.filename) == ["a.png"])

        // A retry sends the file again.
        script.set("prompt.submit", .result(["status": "streaming"]))
        await chat.retrySend(messageID: echo.id)
        #expect(requests(server, "image.attach_bytes").count == 2)
        #expect(requests(server, "prompt.submit").map { $0.params["text"] } == ["BODY", "BODY"])
        #expect(chat.attachments.items.isEmpty)
    }

    /// Nothing went out for the files to go with.
    @Test func otherCommandsLeaveAttachmentsInTheComposer() async throws {
        let script = LegacyChatScript()
        script.set("slash.exec", .result(["output": "fine"]))
        let (chat, server, cleanup) = try await openScriptedChat(script)
        defer { cleanup() }
        let image = PendingAttachment(id: "a", filename: "a.png", data: Data([1]), kind: .image)

        await chat.submit("/status", attachments: [image])
        #expect(chat.attachments.items.map(\.id) == ["a"])
        #expect(notices(chat).last?.text.contains("still in the composer") == true)

        // These would act without the files, so they don't run. /review takes
        // them only on a session authority.
        for refused in ["/steer look at this", "/review look at this"] {
            chat.attachments.clear()
            await chat.submit(refused, attachments: [image])
            #expect(chat.attachments.items.map(\.id) == ["a"])
            #expect(chat.composerPrefill == refused)
        }
        #expect(requests(server, "slash.exec").count == 1)
        #expect(requests(server, "image.attach_bytes").isEmpty)

        // A failed command gives its text back with them.
        chat.attachments.clear()
        script.set("slash.exec", .error(code: 5000, message: "boom"))
        script.set("command.dispatch", .error(code: 5000, message: "boom"))
        await chat.submit("/work fix it", attachments: [image])
        #expect(chat.attachments.items.map(\.id) == ["a"])
        #expect(chat.composerPrefill == "/work fix it")
    }

    /// A gateway refuses /queue as a command, so its text goes as a prompt,
    /// never as a command of its own.
    @Test func queueSendsItsTextWithTheFiles() async throws {
        let script = LegacyChatScript()
        script.set("image.attach_bytes", .result(["attached": true, "path": "staged.png"]))
        script.set("prompt.submit", .result(["status": "streaming"]))
        let (chat, server, cleanup) = try await openScriptedChat(script)
        defer { cleanup() }

        await chat.submit(
            "/queue /undo",
            attachments: [PendingAttachment(id: "a", filename: "a.png", data: Data([1]), kind: .image)])
        #expect(requests(server, "slash.exec").isEmpty)
        #expect(requests(server, "prompt.submit").map { $0.params["text"] } == ["/undo"])
        #expect(requests(server, "image.attach_bytes").count == 1)
    }

    @Test func retryingAFailedSkillResendsTheBody() async throws {
        let script = LegacyChatScript()
        script.set(
            "slash.exec", .result(["type": "skill", "name": "work", "message": "BODY", "display": "/work"]))
        script.set("prompt.submit", .error(code: 5000, message: "boom"))
        let (chat, server, cleanup) = try await openScriptedChat(script)
        defer { cleanup() }

        await chat.submit("/work")
        let echo = try #require(chatUserMessages(chat).first)
        #expect(echo.sendState == .failed)

        script.set("prompt.submit", .result(["status": "streaming"]))
        await chat.retrySend(messageID: echo.id)

        #expect(requests(server, "prompt.submit").map { $0.params["text"] } == ["BODY", "BODY"])
        #expect(chatUserMessages(chat).first?.sendState == .sent)
    }

    @Test func prefillGoesToTheComposer() async throws {
        let script = LegacyChatScript()
        script.set("slash.exec", .result(["type": "prefill", "message": "my last message"]))
        let (chat, _, cleanup) = try await openScriptedChat(script)
        defer { cleanup() }

        await chat.submit("/undo")

        #expect(chat.composerPrefill == "my last message")
    }

    @Test func newChatAndBarePickersAreHandledLocally() async throws {
        let (chat, server, cleanup) = try await openScriptedChat(LegacyChatScript())
        defer { cleanup() }
        var newChats = 0
        chat.onNewChatRequested = { newChats += 1 }

        await chat.submit("/new")
        await chat.submit("/model")

        #expect(newChats == 1)
        #expect(chat.settingsRequested)
        #expect(requests(server, "slash.exec").isEmpty)
    }

    @Test func sideQuestionUsesPromptBtw() async throws {
        let script = LegacyChatScript()
        script.set("prompt.btw", .result(["task_id": "t1"]))
        let (chat, server, cleanup) = try await openScriptedChat(script)
        defer { cleanup() }

        await chat.submit("/btw what are you doing?")

        #expect(requests(server, "prompt.btw").last?.params["text"] == "what are you doing?")
        #expect(requests(server, "prompt.submit").isEmpty)
    }

    @Test func sideQuestionTakesItsFiles() async throws {
        let script = LegacyChatScript()
        script.set("image.attach_bytes", .result(["attached": true, "path": "/s/a.png", "mime": "image/png"]))
        script.set("file.attach", .result(["attached": true, "name": "n.txt", "path": "/s/n.txt", "ref_text": "@file:/s/n.txt"]))
        script.set("prompt.btw", .result(["task_id": "t1"]))
        let (chat, server, cleanup) = try await openScriptedChat(script)
        defer { cleanup() }
        let files = [
            PendingAttachment(id: "a", filename: "a.png", data: Data([1]), kind: .image),
            PendingAttachment(id: "n", filename: "n.txt", data: Data([1]), kind: .file),
        ]

        await chat.submit("/btw what is this?", attachments: files)
        let asked = try #require(requests(server, "prompt.btw").last?.params)
        #expect(asked["text"] == "what is this?\n@file:/s/n.txt")
        #expect(asked["attachments"] == [["path": "/s/a.png", "mime": "image/png"]])
        #expect(chat.attachments.items.isEmpty)
        #expect(notices(chat).last?.text == "Asking on the side: what is this? (a.png, n.txt)")

        // Refused: everything goes back, and nothing stays staged for the
        // next prompt to pick up.
        script.set("prompt.btw", .error(code: 4000, message: "unknown parameter"))
        await chat.submit("/btw and now?", attachments: files)
        #expect(chat.attachments.items.map(\.id) == ["a", "n"])
        #expect(chat.composerPrefill == "/btw and now?")
        #expect(requests(server, "image.detach").map { $0.params["path"] } == ["/s/a.png"])
    }

    @Test func pathsAreOrdinaryMessages() async throws {
        let script = LegacyChatScript()
        script.set("prompt.submit", .result(["status": "streaming"]))
        let (chat, server, cleanup) = try await openScriptedChat(script)
        defer { cleanup() }

        await chat.submit("/usr/bin/env is missing")

        #expect(requests(server, "slash.exec").isEmpty)
        #expect(requests(server, "prompt.submit").last?.params["text"] == "/usr/bin/env is missing")
    }

    @Test func forwardedPromptIsQueuedAndExplained() async throws {
        let script = LegacyChatScript()
        script.set(
            "prompt.submit", .result(["status": "queued", "admission_id": "a1", "forwarded": true]))
        let (chat, _, cleanup) = try await openScriptedChat(script)
        defer { cleanup() }

        await chat.submit("hello")

        #expect(chatUserMessages(chat).first?.sendState == .queued)
        #expect(notices(chat).contains { $0.text.contains("queued behind it") })
    }

    /// Hermes forwards only the text.
    @Test func aForwardedReplySaysItLostItsQuote() async throws {
        let script = LegacyChatScript()
        script.set("prompt.submit", .result(["status": "queued", "admission_id": "a1", "forwarded": true]))
        let (chat, _, cleanup) = try await openScriptedChat(script)
        defer { cleanup() }
        chat.replyTarget = ReplyTarget(author: .assistant, text: "the answer", messageID: "m1", rowID: 2)

        await chat.submit("why?")

        #expect(chatUserMessages(chat).first?.replyTo == nil)
        #expect(notices(chat).contains { $0.text.contains("goes without it") })
    }

    @Test func unconfirmedForwardOffersNoRetry() async throws {
        let script = LegacyChatScript()
        script.set(
            "prompt.submit",
            .error(
                code: 4090, message: "check the chat before sending it again",
                data: ["reason": "SESSION_OWNER_UNCONFIRMED"]))
        let (chat, server, cleanup) = try await openScriptedChat(script)
        defer { cleanup() }

        await chat.submit("hello")
        let echo = try #require(chatUserMessages(chat).first)
        #expect(echo.sendState == .unconfirmed)
        #expect(chat.errorMessage?.contains("check the chat") == true)

        // retrySend only resends a `.failed` echo.
        await chat.retrySend(messageID: echo.id)
        #expect(requests(server, "prompt.submit").count == 1)
    }

    @Test func busyOwnerRefusalStaysRetryable() async throws {
        let script = LegacyChatScript()
        script.set(
            "prompt.submit",
            .error(code: 4090, message: "Send it again when the current turn ends.",
                   data: ["reason": "SESSION_OWNER_BUSY"]))
        let (chat, _, cleanup) = try await openScriptedChat(script)
        defer { cleanup() }

        await chat.submit("hello")

        #expect(chatUserMessages(chat).first?.sendState == .failed)
    }
}
