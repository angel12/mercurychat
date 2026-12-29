import ChatCore
import Foundation
import MercuryKit
import Testing

/// Issue #112: every window's ChatView registered its controller in ONE
/// app-wide `activeChat` slot, and gateway events reached only that slot —
/// opening a chat in a second window silently stopped the first window's
/// updates, and closing either cleared the slot for both. Navigation was one
/// app-wide route too. Now each window owns its route, every open chat
/// receives the event stream, and a runtime two windows share (the backend
/// resumes a live stored session onto the SAME runtime) is closed only by
/// the last chat to leave it.
@Suite("Multiple windows", .timeLimit(.minutes(1)))
@MainActor
struct MultiWindowChatTests {
    /// Scripted gateway: `stored-X` resumes onto runtime `rt-X` — every time,
    /// like the backend's live-session fast path. Lock-guarded.
    final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var resumes: [String: Int] = [:]
        private var holdNextResumeOf: (String, TestReplyGate)?

        /// Hold the next `session.resume` of `storedID` until `gate` opens.
        func holdNextResume(of storedID: String, _ gate: TestReplyGate) {
            lock.withLock { holdNextResumeOf = (storedID, gate) }
        }

        private var replies: [String: TestRPCReply] = [:]
        /// Answer `method` with `reply` from now on; nil as before.
        func set(_ method: String, _ reply: TestRPCReply?) { lock.withLock { replies[method] = reply } }
        func reply(_ method: String) -> TestRPCReply? { lock.withLock { replies[method] } }

        func resumeCount(_ storedID: String) -> Int {
            lock.withLock { resumes[storedID] ?? 0 }
        }

        func respond(method: String, params: JSONValue) -> JSONValue? {
            switch method {
            case "session.resume":
                let stored = params["session_id"]?.stringValue ?? ""
                lock.withLock { resumes[stored, default: 0] += 1 }
                let runtime = "rt-" + stored.replacingOccurrences(of: "stored-", with: "")
                return .object([
                    "session_id": .string(runtime), "stored_session_id": .string(stored),
                ])
            case "session.create":
                if params["title"]?.stringValue == MultiWindowChatTests.createTitle {
                    return .object([
                        "session_id": "rt-new", "stored_session_id": "stored-new",
                    ])
                }
                return .object(["session_id": "rt-probe"])  // the contract probe
            case "session.close":
                return .object(["closed": true])
            case "request.answer":
                return .object(["status": "ok"])
            default:
                return .object([:])
            }
        }

        func hold(method: String, params: JSONValue) -> TestReplyGate? {
            guard method == "session.resume" else { return nil }
            return lock.withLock {
                guard let (stored, gate) = holdNextResumeOf,
                    params["session_id"]?.stringValue == stored
                else { return nil }
                holdNextResumeOf = nil
                return gate
            }
        }
    }

    nonisolated static let createTitle = "Multi-window create"

    private func connectedModel(
        _ script: Script,
        createGate: TestReplyGate? = nil
    ) async throws -> (AppModel, HermesTestServer, () -> Void) {
        let server = try await HermesTestServer.start(
            rpc: { method, params in script.respond(method: method, params: params) },
            rpcHold: { method, params in
                if method == "session.create",
                    params["title"]?.stringValue == Self.createTitle
                {
                    return createGate
                }
                return script.hold(method: method, params: params)
            },
            rpcReply: { method, _ in script.reply(method) }
        ) { request in
            switch (request.method, request.path) {
            case ("GET", "/api/status"):
                return TestHTTPResponse(200, #"{"auth_required": false}"#)
            default:
                return TestHTTPResponse(200, #"{"messages": []}"#)
            }
        }
        let endpoint = try ServerEndpoint.parse("http://127.0.0.1:\(server.port)").endpoint
        let store = KeychainTokenStore(service: "com.mercury.tokens.tests")
        let model = AppModel(tokenStore: store)
        await model.connect(endpoint: endpoint, credentials: nil)
        let ready = await eventually {
            if case .ready = model.phase { return true }
            return false
        }
        try #require(ready)
        return (
            model, server,
            {
                model.disconnect()
                server.stop()
                try? store.deleteToken(for: endpoint)
            }
        )
    }

    private func session(_ storedID: String) throws -> SessionSummary {
        try #require(SessionSummary(json: .object(["session_id": .string(storedID)])))
    }

    /// Open a chat and resume `storedID` onto its runtime, as ChatView does.
    private func resumedChat(_ model: AppModel, _ storedID: String) async throws -> ChatController {
        let chat = try #require(model.openChat(profile: nil))
        await chat.begin(.resume(try session(storedID)))
        try #require(chat.runtimeID != nil)
        return chat
    }

    private func closes(_ server: HermesTestServer, _ runtimeID: String) -> Int {
        server.rpcRequests.filter {
            $0.method == "session.close" && $0.params["session_id"]?.stringValue == runtimeID
        }.count
    }

    private func pushTitle(_ server: HermesTestServer, _ runtimeID: String, _ title: String) {
        server.pushEvent("session.title", sessionID: runtimeID, payload: ["title": .string(title)])
    }

    // MARK: Event routing

    @Test func twoChatsEachReceiveTheirOwnEventsAndSurviveTheOthersClose() async throws {
        let (model, server, cleanup) = try await connectedModel(Script())
        defer { cleanup() }

        let a = try await resumedChat(model, "stored-a")
        let b = try await resumedChat(model, "stored-b")

        pushTitle(server, "rt-a", "A1")
        pushTitle(server, "rt-b", "B1")
        #expect(await eventually { a.store.title == "A1" && b.store.title == "B1" })

        // Closing one window's chat must not unregister (or close) the other.
        model.closeChat(a)
        #expect(await eventually { closes(server, "rt-a") == 1 })
        pushTitle(server, "rt-b", "B2")
        #expect(await eventually { b.store.title == "B2" }, "closing A cleared B's recipient")
        #expect(closes(server, "rt-b") == 0)
        #expect(model.openChats.count == 1 && model.openChats.first === b)
    }

    /// A closed chat is out of the fan-out: nothing more reaches it.
    @Test func aClosedChatStopsReceiving() async throws {
        let (model, server, cleanup) = try await connectedModel(Script())
        defer { cleanup() }

        let a = try await resumedChat(model, "stored-a")
        let b = try await resumedChat(model, "stored-b")
        model.closeChat(a)
        pushTitle(server, "rt-a", "late")
        pushTitle(server, "rt-b", "B1")
        #expect(await eventually { b.store.title == "B1" })
        #expect(a.store.title == nil)
    }

    // MARK: Resume title

    /// A resume whose handle carries no title (a fresh branch's info is
    /// lazy) heads the chat with the listed row's title, not "Session"; a
    /// later session.info title still wins.
    @Test func aResumeWithoutATitleSeedsTheRowsTitle() async throws {
        let (model, server, cleanup) = try await connectedModel(Script())
        defer { cleanup() }
        let chat = try #require(model.openChat(profile: nil))
        let row = try #require(
            SessionSummary(json: ["session_id": "stored-t", "title": "Parent chat #2"]))

        await chat.begin(.resume(row))
        try #require(chat.runtimeID != nil)
        #expect(chat.store.title == "Parent chat #2")

        server.pushEvent("session.info", sessionID: "rt-t", payload: ["title": "Fix the bug"])
        #expect(await eventually { chat.store.title == "Fix the bug" })
    }

    // MARK: Shared runtimes

    @Test func aSharedRuntimeIsClosedOnlyByTheLastChat() async throws {
        let (model, server, cleanup) = try await connectedModel(Script())
        defer { cleanup() }

        let a = try await resumedChat(model, "stored-a")
        let b = try await resumedChat(model, "stored-a")
        #expect(a.runtimeID == "rt-a" && b.runtimeID == "rt-a")

        // Both windows show the session's live events.
        pushTitle(server, "rt-a", "shared")
        #expect(await eventually { a.store.title == "shared" && b.store.title == "shared" })

        model.closeChat(a)
        // Give a stray close time to land: B still shows this runtime.
        try await Task.sleep(for: .milliseconds(500))
        #expect(closes(server, "rt-a") == 0, "closing A killed B's runtime")
        pushTitle(server, "rt-a", "still live")
        #expect(await eventually { b.store.title == "still live" })

        model.closeChat(b)
        #expect(await eventually { closes(server, "rt-a") == 1 })
        try await Task.sleep(for: .milliseconds(300))
        #expect(closes(server, "rt-a") == 1)
    }

    /// Window B is still resuming the session A shows when A closes: B has no
    /// runtime yet, but the backend will hand it A's live one — so A must not
    /// close it out from under B.
    @Test func aResumeInFlightKeepsTheRuntimeOpen() async throws {
        let script = Script()
        let (model, server, cleanup) = try await connectedModel(script)
        let gate = TestReplyGate()
        defer {
            gate.open()
            cleanup()
        }

        let a = try await resumedChat(model, "stored-a")
        script.holdNextResume(of: "stored-a", gate)
        let b = try #require(model.openChat(profile: nil))
        let resuming = Task { await b.begin(.resume(try session("stored-a"))) }
        #expect(await gate.reached.wait(), "B's resume never arrived")

        model.closeChat(a)
        try await Task.sleep(for: .milliseconds(300))
        #expect(closes(server, "rt-a") == 0, "A closed the runtime B is resuming onto")
        gate.open()
        _ = await resuming.result
        #expect(b.runtimeID == "rt-a")
        try await Task.sleep(for: .milliseconds(200))
        #expect(closes(server, "rt-a") == 0)
    }

    // MARK: Leaving while a message goes out

    private static let note = PendingAttachment(id: "n", filename: "n.txt", data: Data([1]), kind: .file)

    private func users(_ chat: ChatController) -> [UserMessage] {
        chat.store.items.compactMap { if case .user(let message) = $0 { message } else { nil } }
    }

    /// Send `text` with a file, and close the chat while the file uploads.
    private func closedWhileUploading(
        _ text: String, _ model: AppModel, _ script: Script
    ) async throws -> (TestReplyGate, Task<Void, Never>, Task<Void, Never>) {
        let gate = TestReplyGate()
        let uploaded: JSONValue = ["attached": true, "name": "n.txt", "path": "/s/n.txt", "ref_text": "@file:/s/n.txt"]
        script.set("file.attach", .held(.result(uploaded), gate))
        let chat = try await resumedChat(model, "stored-a")
        let sent = Task { await chat.submit(text, attachments: [Self.note]) }
        try #require(await gate.reached.wait())
        let closed = try #require(model.closeChat(chat))
        script.set("file.attach", .result(uploaded))
        return (gate, sent, closed)
    }

    @Test func aChatStaysOpenUntilItsMessageIsSent() async throws {
        let script = Script()
        let (model, server, cleanup) = try await connectedModel(script)
        defer { cleanup() }
        let (gate, sent, closed) = try await closedWhileUploading("read this", model, script)
        defer { gate.open() }
        #expect(model.hasWorkAtRisk)

        // Another chat that opens and closes the session doesn't close it either.
        let visitor = try await resumedChat(model, "stored-a")
        await model.closeChat(visitor)?.value
        #expect(closes(server, "rt-a") == 0)

        gate.open()
        await sent.value
        await closed.value
        let wire = server.rpcRequests.filter { ["prompt.submit", "session.close"].contains($0.method) }
            .filter { $0.params["session_id"] == "rt-a" }
        #expect(wire.map(\.method) == ["prompt.submit", "session.close"])
        #expect(!model.hasWorkAtRisk)
        #expect(users(try await resumedChat(model, "stored-a")).isEmpty)
    }

    @Test func aMessageThatFailsAfterItsChatClosedWaitsInTheNextOne() async throws {
        let script = Script()
        let (model, server, cleanup) = try await connectedModel(script)
        defer { cleanup() }
        script.set("prompt.submit", .error(code: 5000, message: "no"))
        let (gate, sent, closed) = try await closedWhileUploading("read this", model, script)
        gate.open()
        await sent.value
        await closed.value
        #expect(model.hasWorkAtRisk)

        // Only its own session gets it.
        #expect(users(try await resumedChat(model, "stored-b")).isEmpty)
        let next = try await resumedChat(model, "stored-a")
        let failed = try #require(users(next).first)
        #expect(failed.text == "read this" && failed.sendState == .failed)
        #expect(failed.attachments.map(\.filename) == ["n.txt"])

        // It's still there after leaving again, and Retry sends its file too.
        await model.closeChat(next)?.value
        let last = try await resumedChat(model, "stored-a")
        script.set("prompt.submit", nil)
        await last.retrySend(messageID: try #require(users(last).first).id)
        #expect(users(last).map(\.sendState) == [.sent])
        let texts = server.rpcRequests.filter { $0.method == "prompt.submit" }.map { $0.params["text"] }
        #expect(texts == ["read this\n@file:/s/n.txt", "read this\n@file:/s/n.txt"])
        await model.closeChat(last)?.value
        #expect(users(try await resumedChat(model, "stored-a")).isEmpty)
    }

    @Test func aFailureReachesAChatAlreadyOpenAndCanBeDeleted() async throws {
        let script = Script()
        let (model, _, cleanup) = try await connectedModel(script)
        defer { cleanup() }
        script.set("prompt.submit", .error(code: 5000, message: "no"))
        let (gate, sent, closed) = try await closedWhileUploading("read this", model, script)
        let next = try await resumedChat(model, "stored-a")
        #expect(users(next).isEmpty)
        gate.open()
        await sent.value
        await closed.value
        let failed = try #require(users(next).first)
        #expect(failed.sendState == .failed)

        next.discardFailed(messageID: failed.id)
        await model.closeChat(next)?.value
        #expect(users(try await resumedChat(model, "stored-a")).isEmpty)
    }

    @Test func commandsThatFailAfterTheirChatClosedCanBeRetried() async throws {
        let script = Script()
        let (model, server, cleanup) = try await connectedModel(script)
        defer { cleanup() }
        let gate = TestReplyGate()
        script.set("slash.exec", .held(.error(code: 5000, message: "no"), gate))
        script.set("command.dispatch", .error(code: 5000, message: "no"))
        let chat = try await resumedChat(model, "stored-a")
        chat.attachments.items = [PendingAttachment(id: "d", filename: "d.txt", data: Data([1]), kind: .file)]
        // Counted from the tap, before its task runs.
        chat.startSubmission { await chat.submit("/plan this", attachments: [Self.note]) }
        chat.startSubmission { await chat.submit("/goal that") }
        let closed = model.closeChat(chat)
        try #require(await gate.reached.wait())
        script.set("slash.exec", .error(code: 5000, message: "no"))
        gate.open()
        gate.open()
        await closed?.value

        // The draft's file stays a draft's.
        let next = try await resumedChat(model, "stored-a")
        #expect(Set(users(next).map(\.text)) == ["/plan this", "/goal that"])
        #expect(users(next).allSatisfy { $0.sendState == .failed })
        #expect(next.attachments.items.map(\.id) == ["d"] && next.composerText.isEmpty)

        // A retry that fails too keeps the bubble, file included.
        let plan = { try #require(self.users(next).first { $0.text == "/plan this" }) }
        await next.retrySend(messageID: try plan().id)
        #expect(try plan().sendState == .failed && plan().attachments.map(\.filename) == ["n.txt"])
        #expect(next.attachments.items.map(\.id) == ["d"] && next.composerText.isEmpty)

        script.set("slash.exec", .result(["type": "send", "message": "make a plan"]))
        script.set(
            "file.attach",
            .result(["attached": true, "name": "n.txt", "path": "/s/n.txt", "ref_text": "@file:/s/n.txt"]))
        await next.retrySend(messageID: try plan().id)
        #expect(server.rpcRequests.last { $0.method == "slash.exec" }?.params["command"] == "plan this")
        #expect(
            server.rpcRequests.last { $0.method == "prompt.submit" }?.params["text"]
                == "make a plan\n@file:/s/n.txt")
        #expect(users(next).filter { $0.sendState == .failed }.map(\.text) == ["/goal that"])
    }

    // MARK: Drafts

    @Test func aDraftIsThereWhenItsChatIsOpenedAgain() async throws {
        let script = Script()
        let (model, _, cleanup) = try await connectedModel(script)
        defer { cleanup() }
        let quote = try #require(ReplyTarget(author: .assistant, text: "the answer", messageID: "m", rowID: 2))
        let chat = try await resumedChat(model, "stored-a")
        chat.composerText = "half a thou"
        chat.replyTarget = quote
        chat.attachments.items = [Self.note]
        // Still being prepared as the chat closes.
        #expect(chat.attachments.reserveSlots(1) == 1)
        model.closeChat(chat)
        chat.attachments.append(PendingAttachment(id: "late", filename: "late.txt", data: Data([1]), kind: .file))
        chat.attachments.endPreparation()
        #expect(model.hasWorkAtRisk)

        #expect(try await resumedChat(model, "stored-b").draft == nil)
        // Before the session answers, and once only.
        let gate = TestReplyGate()
        script.holdNextResume(of: "stored-a", gate)
        let next = try #require(model.openChat(profile: nil))
        let opening = Task { await next.begin(.resume(try session("stored-a"))) }
        try #require(await gate.reached.wait())
        #expect(next.composerText == "half a thou" && next.replyTarget == quote)
        #expect(next.attachments.items.map(\.id) == ["n", "late"])
        gate.open()
        try await opening.value
        next.composerText = ""
        next.attachments.clear()
        await model.closeChat(next)?.value
        #expect(try await resumedChat(model, "stored-a").draft == nil)
    }

    @Test func eachWindowsDraftIsKept() async throws {
        let (model, _, cleanup) = try await connectedModel(Script())
        defer { cleanup() }
        let one = try await resumedChat(model, "stored-a")
        let two = try await resumedChat(model, "stored-a")
        one.composerText = "one"
        model.closeChat(one)
        // A reconnect opens the session again, but brings no draft in.
        await two.begin(.resume(try session("stored-a")))
        #expect(two.composerText.isEmpty)
        two.composerText = "two"
        model.closeChat(two)
        let next = try await resumedChat(model, "stored-a")
        #expect(next.composerText == "two")
        #expect(try await resumedChat(model, "stored-a").composerText == "one")
    }

    @Test func aNewChatsDraftWaitsInTheNextNewChatAndADeletedOnesIsDropped() async throws {
        let (model, _, cleanup) = try await connectedModel(Script())
        defer { cleanup() }
        let fresh = try #require(model.openChat(profile: nil))
        await fresh.begin(.create(cwd: nil, title: nil))
        fresh.composerText = "first words"
        model.closeChat(fresh)
        let next = try #require(model.openChat(profile: nil))
        await next.begin(.create(cwd: nil, title: nil))
        #expect(next.composerText == "first words")
        next.composerText = ""

        let left = try await resumedChat(model, "stored-a")
        let shown = try await resumedChat(model, "stored-a")
        left.composerText = "left before"
        model.closeChat(left)
        shown.composerText = "on screen"
        await model.deleteSession(try session("stored-a"))
        await model.closeChat(shown)?.value
        #expect(!model.hasWorkAtRisk)
    }

    /// The next message typed under a new chat's first one, which then fails,
    /// goes where that one does.
    @Test func aDraftFollowsAFirstMessageThatFails() async throws {
        let script = Script()
        let (model, _, cleanup) = try await connectedModel(script)
        defer { cleanup() }
        let gate = TestReplyGate()
        script.set("prompt.submit", .held(.error(code: 5000, message: "no"), gate))
        let chat = try #require(model.openChat(profile: nil))
        await chat.begin(.create(cwd: "/work", title: nil))
        chat.composerText = "first"
        chat.sendComposer()
        #expect(chat.composerText.isEmpty)
        // The keyboard puts the sent text back: not a draft.
        chat.composerText = "first"
        #expect(chat.draft == nil)
        try #require(await gate.reached.wait())
        #expect(chat.composerText.isEmpty)
        chat.composerText = "second"
        let closed = model.closeChat(chat)
        gate.open()
        await closed?.value

        let next = try #require(model.openChat(profile: nil))
        await next.begin(.create(cwd: "/work", title: nil))
        #expect(users(next).map(\.text) == ["first"])
        #expect(next.composerText == "second")
    }

    @Test func aFileThatFailsToPrepareLeavesNoDraft() async throws {
        let (model, _, cleanup) = try await connectedModel(Script())
        defer { cleanup() }
        let one = try await resumedChat(model, "stored-a")
        let two = try await resumedChat(model, "stored-a")
        one.composerText = "one"
        model.closeChat(one)
        two.attachments.reserveSlots(1)
        await model.closeChat(two)?.value
        two.attachments.endPreparation()
        let next = try await resumedChat(model, "stored-a")
        #expect(next.composerText == "one")

        next.composerText = ""
        next.attachments.reserveSlots(1)
        await model.closeChat(next)?.value
        #expect(model.hasWorkAtRisk)
        next.attachments.endPreparation()
        #expect(!model.hasWorkAtRisk)
    }

    /// /undo removed the prompt from the chat before handing its text back.
    @Test func textUndoHandsBackAfterItsChatClosedIsKept() async throws {
        let script = Script()
        let (model, server, cleanup) = try await connectedModel(script)
        defer { cleanup() }
        let gate = TestReplyGate()
        script.set("slash.exec", .held(.result(["type": "prefill", "message": "my long prompt"]), gate))
        let chat = try await resumedChat(model, "stored-a")
        chat.startSubmission { await chat.submit("/undo") }
        try #require(await gate.reached.wait())
        #expect(model.hasWorkAtRisk)
        let closed = model.closeChat(chat)
        gate.open()
        await closed?.value

        let next = try await resumedChat(model, "stored-a")
        #expect(users(next).map(\.text) == ["my long prompt"])
        await next.retrySend(messageID: try #require(users(next).first).id)
        #expect(server.rpcRequests.last { $0.method == "prompt.submit" }?.params["text"] == "my long prompt")
    }

    /// A new chat may never be listed, so the next one in its folder takes
    /// what it failed to send, even if it closed while still opening.
    @Test func theNextNewChatTakesAnUnsentFirstMessage() async throws {
        let script = Script()
        let gate = TestReplyGate()
        let (model, server, cleanup) = try await connectedModel(script, createGate: gate)
        defer { cleanup() }
        func newChat(_ cwd: String) async throws -> ChatController {
            let chat = try #require(model.openChat(profile: nil))
            await chat.begin(.create(cwd: cwd, title: Self.createTitle))
            return chat
        }
        gate.open()
        let alreadyOpen = try await newChat("/work")
        let chat = try #require(model.openChat(profile: nil))
        let opening = Task { await chat.begin(.create(cwd: "/work", title: Self.createTitle)) }
        try #require(
            await eventually {
                server.rpcRequests.filter {
                    $0.method == "session.create" && $0.params["title"]?.stringValue == Self.createTitle
                }.count == 2
            })
        chat.startSubmission { await chat.submit("read this", attachments: [Self.note]) }
        let closed = model.closeChat(chat)
        gate.open()
        gate.open()
        gate.open()
        await opening.value
        await closed?.value

        #expect(users(alreadyOpen).isEmpty)
        #expect(users(try await newChat("/elsewhere")).isEmpty)
        #expect(users(try await resumedChat(model, "stored-a")).isEmpty)
        #expect(users(try await newChat("/work")).map(\.text) == ["read this"])
    }

    /// An imported profile keeps its source's stored ids.
    @Test func anotherProfilesChatDoesNotGetTheMessage() async throws {
        let script = Script()
        let (model, _, cleanup) = try await connectedModel(script)
        defer { cleanup() }
        script.set("prompt.submit", .error(code: 5000, message: "no"))
        let (gate, _, closed) = try await closedWhileUploading("read this", model, script)
        gate.open()
        await closed.value
        let copy = try #require(model.openChat(profile: "copy"))
        await copy.begin(.resume(try session("stored-a").scoped(to: "copy")))
        #expect(users(copy).isEmpty)
        #expect(users(try await resumedChat(model, "stored-a")).map(\.text) == ["read this"])
    }

    @Test func nothingIsKeptForADeletedSession() async throws {
        let script = Script()
        let (model, _, cleanup) = try await connectedModel(script)
        defer { cleanup() }
        script.set("prompt.submit", .error(code: 5000, message: "no"))
        let (gate, _, closed) = try await closedWhileUploading("read this", model, script)
        await model.deleteSession(try session("stored-a"))
        gate.open()
        await closed.value
        #expect(!model.hasWorkAtRisk)
    }

    @Test func disconnectLetsGoOfAChatStillSending() async throws {
        let script = Script()
        let (model, _, cleanup) = try await connectedModel(script)
        defer { cleanup() }
        let (gate, _, closed) = try await closedWhileUploading("read this", model, script)
        defer { gate.open() }
        #expect(model.hasWorkAtRisk)
        model.disconnect()
        #expect(!model.hasWorkAtRisk)
        await closed.value
        #expect(!model.hasWorkAtRisk)
    }

    @Test func aMessageHistoryAlreadyHoldsIsNotRestored() async throws {
        let (model, _, cleanup) = try await connectedModel(Script())
        defer { cleanup() }
        let chat = try await resumedChat(model, "stored-a")
        let row = try #require(
            TranscriptMessage(json: ["id": 1, "role": "user", "content": "hi", "display_metadata": ["submission_id": "s1"]]))
        chat.store.hydrate([row])
        func message(_ id: String) -> ChatController.UnsentWork.Message {
            .init(text: "hi", attachments: [], submissionID: id)
        }
        chat.restore(
            .init(key: .init(), messages: [message("s1"), message("s2")], unusedFiles: []))
        #expect(users(chat).map(\.sendState) == [.sent, .failed])
    }

    /// #111's relinquish of an abandoned create is guarded the same way: a
    /// chat that picked the new session up keeps its runtime.
    @Test func anAbandonedCreateSparesARuntimeAnotherChatHolds() async throws {
        let script = Script()
        let gate = TestReplyGate()
        let (model, server, cleanup) = try await connectedModel(script, createGate: gate)
        defer {
            gate.open()
            cleanup()
        }

        let creator = try #require(model.openChat(profile: nil))
        let creating = Task { await creator.begin(.create(cwd: nil, title: Self.createTitle)) }
        #expect(await gate.reached.wait(), "the create never arrived")
        // Another window resumes the new session onto its runtime meanwhile.
        let other = try await resumedChat(model, "stored-new")
        #expect(other.runtimeID == "rt-new")

        model.closeChat(creator)
        gate.open()
        await creating.value
        try await Task.sleep(for: .milliseconds(500))
        #expect(closes(server, "rt-new") == 0, "the abandoned create closed another chat's runtime")
    }

    /// One socket delivers a server request once and answering it emits
    /// nothing, so the answering chat tells its runtime's other chats.
    @Test func anAnsweredPromptClearsInEveryWindowOnTheRuntime() async throws {
        let (model, server, cleanup) = try await connectedModel(Script())
        defer { cleanup() }

        let a = try await resumedChat(model, "stored-a")
        let b = try await resumedChat(model, "stored-a")
        let elsewhere = try await resumedChat(model, "stored-b")
        server.push([
            "jsonrpc": "2.0", "id": "srq-aaaaaaaaaaa1", "method": "approval",
            "params": ["session_id": "rt-a", "request_id": "ap1", "command": "rm -rf build"],
        ])
        server.push([
            "jsonrpc": "2.0", "id": "srq-bbbbbbbbbbb1", "method": "approval",
            "params": ["session_id": "rt-b", "request_id": "ap2", "command": "ls"],
        ])
        #expect(
            await eventually {
                a.store.pendingApproval != nil && b.store.pendingApproval != nil
                    && elsewhere.store.pendingApproval != nil
            })

        let approval = try #require(a.store.pendingApproval)
        #expect(await a.respondApproval(approval, choice: "once"))
        #expect(await eventually { b.store.pendingApproval == nil }, "B kept the answered card")
        // Another runtime's request is untouched.
        #expect(elsewhere.store.pendingApproval?.serverRequestID == "srq-bbbbbbbbbbb1")
    }

    // MARK: Reconnect and disconnect

    @Test func aReconnectReachesEveryOpenChat() async throws {
        let script = Script()
        let (model, server, cleanup) = try await connectedModel(script)
        defer { cleanup() }

        _ = try await resumedChat(model, "stored-a")
        _ = try await resumedChat(model, "stored-b")
        #expect(script.resumeCount("stored-a") == 1 && script.resumeCount("stored-b") == 1)

        server.dropSockets()
        // No seq watermark, so each chat takes the full re-resume path.
        #expect(
            await eventually {
                script.resumeCount("stored-a") >= 2 && script.resumeCount("stored-b") >= 2
            }, "a window's chat never re-bound after the reconnect")
    }

    @Test func disconnectInvalidatesEveryChatAndClearsEveryWindow() async throws {
        let (model, _, cleanup) = try await connectedModel(Script())
        defer { cleanup() }

        let one = WindowNavigation(route: .session(try session("stored-a")))
        let two = WindowNavigation(route: .newSession(cwd: nil, request: UUID()))
        model.register(one)
        model.register(two)
        let a = try await resumedChat(model, "stored-a")
        let b = try await resumedChat(model, "stored-b")

        model.disconnect()
        #expect(a.isInvalidated && b.isInvalidated)
        #expect(model.openChats.isEmpty)
        #expect(one.route == nil && two.route == nil)
    }

    // MARK: Per-window navigation

    @Test func deletingASessionClearsOnlyTheWindowsShowingIt() async throws {
        let (model, _, cleanup) = try await connectedModel(Script())
        defer { cleanup() }

        let deleted = try session("stored-a")
        let showingIt = WindowNavigation(route: .session(deleted))
        let alsoShowingIt = WindowNavigation(route: .session(deleted))
        let otherProfile = WindowNavigation(route: .session(deleted.scoped(to: "other")))
        model.register(otherProfile)
        let showingAnother = WindowNavigation(route: .session(try session("stored-b")))
        let creating = WindowNavigation(route: .newSession(cwd: nil, request: UUID()))
        for window in [showingIt, alsoShowingIt, showingAnother, creating] {
            model.register(window)
        }

        await model.deleteSession(deleted)
        #expect(model.browseError == nil)
        #expect(showingIt.route == nil && alsoShowingIt.route == nil)
        #expect(otherProfile.route == .session(deleted.scoped(to: "other")))
        #expect(showingAnother.route == .session(try session("stored-b")))
        guard case .newSession = creating.route else {
            Issue.record("the new-session window lost its route: \(String(describing: creating.route))")
            return
        }
    }

    @Test func newSessionInOneWindowLeavesTheOthersAlone() async throws {
        let (model, _, cleanup) = try await connectedModel(Script())
        defer { cleanup() }

        let shown = try session("stored-a")
        let other = WindowNavigation(route: .session(shown))
        let focused = WindowNavigation()
        model.register(other)
        model.register(focused)

        model.requestNewSession(cwd: "/work/repo", in: focused)
        #expect(other.route == .session(shown))
        guard case .newSession(let cwd, _) = focused.route else {
            Issue.record("expected a new-session route, got \(String(describing: focused.route))")
            return
        }
        #expect(cwd == "/work/repo")
    }
}
