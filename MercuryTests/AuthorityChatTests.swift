import ChatCore
import Foundation
import MercuryKit
import Testing

/// Chat on a session authority (hermes v0.23 gateway listener, e.g. the
/// Webapp): sends carry a stable submission id and bind to their admission,
/// the shared queue drives the composer's queue panel, event-raised
/// approvals are answered by `prompt_id`, and the queue's Edit and Remove
/// reach the owner. The wire shapes are MercuryKit's (AuthorityQueueTests).
@Suite("Chat on a session authority", .timeLimit(.minutes(1)))
@MainActor
struct AuthorityChatTests {
    final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var replies: [String: TestRPCReply] = [
            "runtime.describe": .result(["capabilities": ["slash-exec-attachments-v1"]])
        ]
        private var history = #"{"messages": []}"#
        private var historyFetches = 0

        /// The REST transcript page (`/api/sessions/<id>/messages`) served from now on.
        func setHistory(_ rows: [JSONValue], hasMore: Bool = false) {
            let text = Self.page(rows, hasMore: hasMore)
            lock.withLock { history = text }
        }

        /// Hold every older-page request (one with `offset=` or a cursor)
        /// until `olderGate` is signalled, then answer with `rows`.
        func holdOlderPages(answering rows: [JSONValue]) {
            let text = Self.page(rows, hasMore: false)
            lock.withLock { olderPage = text }
        }

        let olderGate = DispatchSemaphore(value: 0)
        private var olderPage: String?
        private var olderRequests = 0

        var historyFetchCount: Int { lock.withLock { historyFetches } }
        var olderRequestCount: Int { lock.withLock { olderRequests } }

        func historyPage(query: String) -> String {
            let isOlder = query.contains("offset=") || query.contains("cursor")
            let older: String? = lock.withLock {
                guard isOlder, let olderPage else { return nil }
                olderRequests += 1
                return olderPage
            }
            if let older {
                olderGate.wait()
                return older
            }
            return lock.withLock {
                historyFetches += 1
                return history
            }
        }

        private static func page(_ rows: [JSONValue], hasMore: Bool) -> String {
            let body: JSONValue = [
                "messages": .array(rows),
                "pagination": [
                    "limit": 100, "offset": 0, "returned": .number(Double(rows.count)), "has_more": .bool(hasMore),
                ],
            ]
            return String(decoding: (try? JSONEncoder().encode(body)) ?? Data(), as: UTF8.self)
        }

        func set(_ method: String, _ reply: TestRPCReply) {
            lock.withLock { replies[method] = reply }
        }

        /// Refuse `reply_to`, as a gateway before v1.0.8 does.
        func refuseReplies() { lock.withLock { refusesReplies = true } }
        private var refusesReplies = false

        /// What `slash.exec` answers when it names files.
        func setCommandFiles(_ reply: TestRPCReply) { lock.withLock { commandFiles = reply } }
        private var commandFiles: TestRPCReply?

        func reply(_ method: String, _ params: JSONValue) -> TestRPCReply? {
            if method == "slash.exec", params["attachments"] != nil, let reply = lock.withLock({ commandFiles }) {
                return reply
            }
            if params["reply_to"] != nil, lock.withLock({ refusesReplies }) {
                return .error(code: 4001, message: "invalid_params", data: ["reason": "invalid_params"])
            }
            if method == "session.create" {
                return .result([
                    "session_id": "local-abc", "stored_session_id": "local-abc", "messages": [],
                    "running": false, "authority_epoch": 1, "replay_epoch": "ep", "last_sequence": 0,
                    "subscription_id": "sub-1", "revision": 3, "execution_generation": 2,
                    "pending": [], "prompts": [], "info": ["desktop_protocol": "hermes-gateway-v1"],
                ])
            }
            return lock.withLock { replies[method] }
        }
    }

    private func openChat(_ script: Script, profile: String? = nil) async throws
        -> (ChatController, HermesTestServer, () -> Void)
    {
        let server = try await HermesTestServer.start(
            rpcReply: { method, params in script.reply(method, params) }
        ) { request in
            request.path == "/api/status"
                ? TestHTTPResponse(200, #"{"auth_required": false}"#)
                : request.path.hasPrefix("/api/sessions/local-abc/messages")
                    ? TestHTTPResponse(200, script.historyPage(query: request.query))
                : request.path == "/api/sessions/local-abc/mutation-snapshot"
                    ? TestHTTPResponse(200, #"{"exists": true, "runtime_revision": 3, "runtime_generation": 2}"#)
                    : TestHTTPResponse(200, #"{"messages": []}"#)
        }
        server.sessionAuthority = true
        let endpoint = try ServerEndpoint.parse("http://127.0.0.1:\(server.port)").endpoint
        let store = KeychainTokenStore(service: "com.mercury.tokens.tests")
        let model = AppModel(tokenStore: store)
        await model.connect(endpoint: endpoint, credentials: nil)
        let ready = await eventually {
            if case .ready = model.phase { return model.sessionTools.isAuthority }
            return false
        }
        try #require(ready)
        let chat = try #require(model.openChat(profile: profile))
        await chat.begin(.create(cwd: nil, title: nil))
        try #require(chat.runtimeID == "local-abc")
        try #require(chat.sessionTools.isAuthority)
        return (
            chat, server,
            {
                model.disconnect()
                server.stop()
                try? store.deleteToken(for: endpoint)
            }
        )
    }

    private func requests(_ server: HermesTestServer, _ method: String) -> [TestRPCRequest] {
        server.rpcRequests.filter { $0.method == method }
    }

    private func users(_ chat: ChatController) -> [UserMessage] {
        chat.store.items.compactMap { item in
            if case .user(let message) = item { return message }
            return nil
        }
    }

    private func assistantTexts(_ chat: ChatController) -> [String] {
        chat.store.items.compactMap { item in
            if case .assistant(let message) = item { return message.text }
            return nil
        }
    }

    private func notices(_ chat: ChatController) -> [String?] {
        chat.store.items.compactMap { item in
            if case .notice(let notice) = item { return notice.text }
            return nil
        }
    }

    private func pushQueue(_ server: HermesTestServer, _ rows: [JSONValue]) {
        server.pushEvent(
            "session.info", sessionID: "local-abc",
            payload: ["revision": 3, "execution_generation": 2, "running": true, "pending": .array(rows)])
    }

    private static let image = PendingAttachment(id: "a", filename: "a.png", data: Data([1]), kind: .image)

    @Test(arguments: ["review", "rv"])
    func aReviewTakesItsFiles(name: String) async throws {
        let script = Script()
        script.set("image.attach_bytes", .result(["attached": true, "path": "/s/a.png", "mime": "image/png"]))
        script.set(
            "commands.catalog", .result(["categories": [["name": "User commands", "pairs": [["/rv", "my review"]]]]]))
        script.setCommandFiles(.result(["type": "exec", "output": "Reviewing", "attachments_used": true]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }

        await chat.submit("/\(name) the layout", attachments: [Self.image])
        let run = requests(server, "slash.exec").map(\.params)
        #expect(run.map { $0["command"] } == [.string("\(name) the layout")])
        #expect(run.last?["attachments"] == [["path": "/s/a.png", "mime": "image/png"]])
        #expect(notices(chat) == ["/\(name) the layout\nReviewing"])
        #expect(chat.attachments.items.isEmpty)

        // A usage line, say: they weren't used.
        script.setCommandFiles(.result(["type": "exec", "output": "Nothing to review", "attachments_used": false]))
        await chat.submit("/\(name)", attachments: [Self.image])
        #expect(chat.attachments.items.map(\.id) == ["a"])
    }

    @Test func sideQuestionTakesItsFiles() async throws {
        let script = Script()
        script.set("image.attach_bytes", .result(["attached": true, "path": "/s/a.png", "mime": "image/png"]))
        script.set("file.attach", .result(["attached": true, "name": "n.txt", "path": "/s/n.txt", "ref_text": "@file:/s/n.txt"]))
        script.set("prompt.btw", .result(["task_id": "t1"]))
        let (chat, server, cleanup) = try await openChat(script)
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
        #expect(notices(chat).last == "Asking on the side: what is this? (a.png, n.txt)")

        // Refused: everything goes back.
        script.set("prompt.btw", .error(code: 4001, message: "invalid_params"))
        await chat.submit("/btw and now?", attachments: files)
        #expect(chat.attachments.items.map(\.id) == ["a", "n"])
        #expect(chat.composerText == "/btw and now?")

        // An older server would take the question and drop n.txt: not asked.
        script.set("runtime.describe", .result(["capabilities": ["session-client-v1"]]))
        chat.attachments.items.removeAll()
        chat.composerText = ""
        await chat.submit("/btw this one?", attachments: [files[1]])
        #expect(requests(server, "prompt.btw").count == 2)
        #expect(requests(server, "file.attach").count == 2)
        #expect(chat.attachments.items.map(\.id) == ["n"])
        #expect(chat.composerText == "/btw this one?")
    }

    /// The server never said whether it takes files: an older one would take
    /// the question and drop them, so it isn't asked.
    @Test func aCommandWhoseFileCheckFailsIsNotRun() async throws {
        let script = Script()
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        let gate = TestReplyGate()
        defer { gate.open() }
        script.set("runtime.describe", .held(.result([:]), gate))

        let sent = Task { await chat.submit("/btw this one?", attachments: [Self.image]) }
        try #require(await gate.reached.wait())
        script.set("runtime.describe", .result(["capabilities": ["slash-exec-attachments-v1"]]))
        server.dropSockets()
        await sent.value
        #expect(requests(server, "image.attach_bytes").isEmpty)
        #expect(requests(server, "prompt.btw").isEmpty)
        #expect(chat.attachments.items.map(\.id) == ["a"])
        #expect(chat.composerText == "/btw this one?")
        #expect(notices(chat).contains { $0?.hasPrefix("/btw failed: ") == true })
    }

    /// The server refuses the files before it runs anything, so the command
    /// runs once, without them.
    @Test func aUserCommandThatTakesNoFilesStillRuns() async throws {
        let script = Script()
        script.set("image.attach_bytes", .result(["attached": true, "path": "/s/a.png", "mime": "image/png"]))
        script.set("commands.catalog", .result(["categories": [["name": "User commands", "pairs": [["/Up_now", "x"]]]]]))
        script.setCommandFiles(
            .error(
                code: 4001, message: "invalid_params",
                data: ["reason": "invalid_params", "detail": "/up_now does not take attachments"]))
        script.set("slash.exec", .result(["type": "exec", "output": "3 days"]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }

        await chat.submit("/up-now", attachments: [Self.image])
        #expect(requests(server, "slash.exec").count == 2)
        #expect(notices(chat).first == "/up-now\n3 days")
        #expect(chat.attachments.items.map(\.id) == ["a"])

        // Another name for /loop would start it without them.
        chat.attachments.clear()
        script.setCommandFiles(
            .error(
                code: 4001, message: "invalid_params",
                data: ["reason": "invalid_params", "detail": "/loop does not take attachments"]))
        await chat.submit("/up-now 1h", attachments: [Self.image])
        #expect(requests(server, "slash.exec").count == 3)
        #expect(chat.composerText == "/up-now 1h")
        #expect(chat.attachments.items.map(\.id) == ["a"])

        // Not knowing whose command it is, don't run it without them.
        chat.attachments.clear()
        chat.composerText = ""
        script.set("commands.catalog", .error(code: 5020, message: "boom"))
        await chat.submit("/up-now 2h", attachments: [Self.image])
        #expect(requests(server, "slash.exec").count == 3)
        #expect(chat.composerText == "/up-now 2h")
        #expect(chat.attachments.items.map(\.id) == ["a"])
    }

    @Test func aSendBindsToItsAdmissionAndWaitsInTheQueue() async throws {
        let script = Script()
        script.set("prompt.submit", .result(["status": "queued", "admission_id": "a1", "sequence": 1]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }

        await chat.submit("later please")

        let sent = try #require(requests(server, "prompt.submit").last)
        #expect(sent.params["submission_id"]?.stringValue?.isEmpty == false)
        #expect(sent.params["source"] == nil)
        #expect(chat.hasSharedQueue)
        let echo = try #require(users(chat).first)
        #expect(chat.store.admissionID(forEcho: echo.id) == "a1")

        pushQueue(server, [["admission_id": "a1", "sequence": 1, "status": "queued", "text": "later please", "controls": ["steer", "replace"]]])
        #expect(await eventually { chat.store.waitingRow(forEcho: echo.id) != nil })
    }

    /// A shared multi-profile socket (the Webapp listener) routes a frame to
    /// a non-default profile only by `params.profile`; without it the launch
    /// profile's authority refuses the session (4001 permission_denied).
    /// `clarify.lock` names no session, so the chat hands the kit its own.
    @Test func aNonDefaultProfileRoutesItsSessionCalls() async throws {
        let script = Script()
        script.set("prompt.submit", .result(["status": "queued", "admission_id": "a1", "sequence": 1]))
        script.set("clarify.lock", .result(["status": "ok", "remaining": ["q2"]]))
        let (chat, server, cleanup) = try await openChat(script, profile: "work")
        defer { cleanup() }

        #expect(requests(server, "session.create").last?.params["profile"] == "work")
        await chat.submit("hello")
        #expect(requests(server, "prompt.submit").last?.params["profile"] == "work")

        _ = await chat.respondClarifyQuestion(requestID: "srq-1", questionID: "q1", answer: "dev")
        let lock = try #require(requests(server, "clarify.lock").last)
        #expect(lock.params == ["request_id": "srq-1", "question_id": "q1", "answer": "dev", "profile": "work"])
    }

    @Test func aRetryReusesTheSubmissionID() async throws {
        let script = Script()
        script.set("prompt.submit", .error(code: 5000, message: "lost"))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }

        await chat.submit("hello")
        let echo = try #require(users(chat).first)
        script.set("prompt.submit", .result(["status": "queued", "admission_id": "a1"]))
        await chat.retrySend(messageID: echo.id)

        let ids = requests(server, "prompt.submit").compactMap { $0.params["submission_id"]?.stringValue }
        #expect(ids.count == 2)
        #expect(Set(ids).count == 1)
    }

    @Test func scrollHoldBuffersOnlyTranscriptWhileAuthorityPromptsSettle() async throws {
        let (chat, _, cleanup) = try await openChat(Script())
        defer { cleanup() }
        func apply(_ type: String, _ payload: JSONValue) {
            chat.handle(event: GatewayEvent(type: type, sessionID: "local-abc", payload: payload))
        }
        chat.setTranscriptHold(true)
        apply("message.delta", ["text": "one"])
        apply("approval.request", ["prompt_id": "a", "execution_generation": 2, "command": "ls", "choices": ["once"]])
        apply("clarify.request", ["prompt_id": "q", "execution_generation": 2, "question": "Where?"])
        #expect(chat.store.pendingApproval?.requestID == "a")
        #expect(chat.store.pendingClarify?.requestID == "q")
        apply("message.delta", ["text": "two"])
        apply("approval.settled", ["prompt_id": "a"])
        apply("clarify.settled", ["prompt_id": "q"])
        #expect(chat.store.pendingApproval == nil)
        #expect(chat.store.pendingClarify == nil)
        #expect(assistantTexts(chat).isEmpty)
        chat.setTranscriptHold(false)
        #expect(assistantTexts(chat) == ["onetwo"])
    }

    @Test func anEventApprovalIsAnsweredByPromptID() async throws {
        let script = Script()
        script.set("approval.respond", .result(["status": "resolved"]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }

        server.pushEvent(
            "approval.request", sessionID: "local-abc",
            payload: ["prompt_id": "p1", "execution_generation": 2, "command": "rm x", "choices": ["once", "deny"]])
        try await waitForMarker(server, chat)
        let approval = try #require(chat.store.pendingApproval)
        #expect(approval.requestID == "p1")
        #expect(await chat.respondApproval(approval, choice: "deny"))

        let sent = try #require(requests(server, "approval.respond").last)
        #expect(sent.params == ["session_id": "local-abc", "execution_generation": 2, "prompt_id": "p1", "choice": "deny"])
        #expect(requests(server, "request.answer").isEmpty)
        #expect(chat.store.pendingApproval == nil)
    }

    @Test func aBatchedScheduleApprovalNamesTheKeptJobs() async throws {
        let script = Script()
        script.set("approval.respond", .result(["status": "resolved"]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }

        server.pushEvent(
            "approval.request", sessionID: "local-abc",
            payload: [
                "kind": "approval", "approval_kind": "schedule", "prompt_id": "p1", "execution_generation": 2,
                "command": "<cronjob_manage> create", "choices": ["once", "deny"],
                "jobs": [["index": 1, "name": "News", "summary": "daily"], ["index": 2, "name": "Report", "summary": "weekly"]],
            ])
        try await waitForMarker(server, chat)
        let approval = try #require(chat.store.pendingApproval)
        #expect(approval.kind == .schedule)
        #expect(approval.displayedCommand == nil)
        #expect(!approval.canChoose("once", keeping: []))
        #expect(approval.canChoose("deny", keeping: []))
        #expect(await chat.respondApproval(approval, choice: "once", include: approval.include(keeping: [2])))
        #expect(requests(server, "approval.respond").last?.params == [
            "session_id": "local-abc", "execution_generation": 2, "prompt_id": "p1", "choice": "once", "include": [2],
        ])
    }

    /// The card shows its price, and an answer covers this one job.
    @Test func aPaidVideoAsksWithItsPrice() async throws {
        let script = Script()
        script.set("approval.respond", .result(["status": "resolved"]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }

        func ask(_ id: String, _ description: JSONValue) {
            server.pushEvent(
                "approval.request", sessionID: "local-abc",
                payload: [
                    "kind": "approval", "approval_kind": "spend", "prompt_id": .string(id), "execution_generation": 2,
                    "command": "<video_generate> (start a paid video)", "description": description, "choices": ["once", "deny"],
                ])
        }
        ask("p1", "$2.58 for Veo 3.1, 8s, 1080p.")
        try await waitForMarker(server, chat)
        let approval = try #require(chat.store.pendingApproval)
        #expect(approval.kind == .spend && approval.displayedCommand == nil)
        #expect(approval.description == "$2.58 for Veo 3.1, 8s, 1080p.")
        #expect(approval.choices.map { ApprovalChoiceCopy.label(for: $0, kind: approval.kind) } == ["Allow", "Deny"])
        #expect(await chat.respondApproval(approval, choice: "once", include: nil))
        #expect(requests(server, "approval.respond").last?.params == [
            "session_id": "local-abc", "execution_generation": 2, "prompt_id": "p1", "choice": "once",
        ])

        // Never a card that says nothing about what it buys.
        ask("p2", "")
        #expect(await eventually { chat.store.pendingApproval?.displayedCommand == "<video_generate> (start a paid video)" })
    }

    private func resumeReply(epoch: String, prompts: [JSONValue]) -> TestRPCReply {
        .result([
            "session_id": "local-abc", "stored_session_id": "local-abc", "messages": [],
            "running": true, "authority_epoch": 1, "replay_epoch": .string(epoch), "last_sequence": 9,
            "subscription_id": "sub-2", "revision": 4, "execution_generation": 3,
            "pending": [], "prompts": .array(prompts), "info": ["desktop_protocol": "hermes-gateway-v1"],
        ])
    }

    private func spend(_ id: String) -> JSONValue {
        [
            "kind": "approval", "approval_kind": "spend", "prompt_id": .string(id), "execution_generation": 3,
            "command": "<video_generate> (start a paid video)", "description": "$2.58 for Veo 3.1.",
            "choices": ["once", "deny"],
        ]
    }

    /// A prompt raised while the chat was closed, or answered elsewhere while
    /// it was disconnected, is only in the resume's snapshot.
    @Test func aResumeShowsWhatIsWaitingForAnAnswer() async throws {
        let script = Script()
        script.set("approval.respond", .result(["status": "resolved"]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        func resume(epoch: String, prompts: [JSONValue]) async {
            script.set("session.resume", resumeReply(epoch: epoch, prompts: prompts))
            await chat.connectionBecameReady(isReconnect: true)
        }
        let question: JSONValue = [
            "kind": "clarify", "prompt_id": "q1", "execution_generation": 3, "question": "Which?", "choices": ["a", "b"],
        ]
        await resume(epoch: "ep2", prompts: [spend("p1"), question])
        let approval = try #require(chat.store.pendingApproval)
        #expect(approval.kind == .spend && approval.description == "$2.58 for Veo 3.1.")
        #expect(chat.store.pendingClarify?.requestID == "q1")
        #expect(await chat.respondApproval(approval, choice: "deny", include: nil))
        #expect(requests(server, "approval.respond").last?.params["prompt_id"] == "p1")

        await resume(epoch: "ep3", prompts: [spend("p2")])
        #expect(chat.store.pendingApproval?.requestID == "p2" && chat.store.pendingClarify == nil)
        // The card on screen isn't swapped for an older one.
        await resume(epoch: "ep4", prompts: [spend("p0"), spend("p2")])
        #expect(chat.store.pendingApproval?.requestID == "p2")
        await resume(epoch: "ep5", prompts: [])
        #expect(chat.store.pendingApproval == nil)
    }

    /// Events can overtake the resume reply they postdate.
    @Test func aPromptSettledOrRaisedDuringAResumeWins() async throws {
        let script = Script()
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        func raise(_ id: String) { server.pushEvent("approval.request", sessionID: "local-abc", payload: spend(id)) }
        func settle(_ id: String) {
            server.pushEvent("approval.settled", sessionID: "local-abc", payload: ["prompt_id": .string(id)])
        }
        func resume(epoch: String, prompts: [JSONValue], meanwhile: () async -> Void) async throws {
            let gate = TestReplyGate()
            script.set("session.resume", .held(resumeReply(epoch: epoch, prompts: prompts), gate))
            async let done: Void = chat.connectionBecameReady(isReconnect: true)
            try #require(await gate.reached.wait())
            await meanwhile()
            gate.open()
            await done
        }
        raise("p1")
        #expect(await eventually { chat.store.pendingApproval?.requestID == "p1" })
        try await resume(epoch: "ep2", prompts: [spend("p1")]) {
            settle("p1")
            #expect(await eventually { chat.store.pendingApproval == nil })
        }
        #expect(chat.store.pendingApproval == nil)
        try await resume(epoch: "ep3", prompts: []) {
            raise("p2")
            #expect(await eventually { chat.store.pendingApproval?.requestID == "p2" })
        }
        #expect(chat.store.pendingApproval?.requestID == "p2")
    }

    @Test func stopIsAlwaysMarkedAsAPersons() async throws {
        let script = Script()
        script.set("session.interrupt", .result(["session_id": "local-abc", "execution_generation": 2]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }

        server.pushEvent(
            "session.info", sessionID: "local-abc",
            payload: ["pending": [], "queue_held": false, "execution_generation": 2])
        try await waitForMarker(server, chat)
        await chat.interrupt()
        #expect(requests(server, "session.interrupt").last?.params["hold_queue"] == false)
    }

    @Test func editAndRemoveReachTheOwner() async throws {
        let script = Script()
        script.set("prompt.submit", .result(["status": "queued", "admission_id": "a1"]))
        script.set("prompt.replace_queued", .result(["admission_id": "a2", "status": "queued"]))
        script.set("prompt.cancel", .result(["admission_id": "a2", "status": "terminal", "outcome": "cancelled"]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }

        await chat.submit("draft")
        let echo = try #require(users(chat).first)
        pushQueue(server, [["admission_id": "a1", "sequence": 1, "status": "queued", "text": "draft", "controls": ["replace"]]])
        try await waitForMarker(server, chat)
        let row = try #require(chat.store.queue.first { $0.admissionID == "a1" })

        #expect(await chat.editQueued(row, text: "final") == nil)
        let replaced = try #require(requests(server, "prompt.replace_queued").last)
        #expect(replaced.params["admission_id"] == "a1")
        #expect(replaced.params["text"] == "final")
        #expect(users(chat).first?.text == "final")
        #expect(chat.store.admissionID(forEcho: echo.id) == "a2")

        pushQueue(server, [["admission_id": "a2", "sequence": 2, "status": "queued", "text": "final", "controls": ["replace"]]])
        try await waitForMarker(server, chat)
        let edited = try #require(chat.store.queue.first { $0.admissionID == "a2" })
        await chat.removeQueued(edited)
        #expect(requests(server, "prompt.cancel").last?.params == ["session_id": "local-abc", "admission_id": "a2"])
        server.pushEvent(
            "message.complete", sessionID: "local-abc",
            payload: ["admission_id": "a2", "outcome": "cancelled", "status": "complete"])
        #expect(await eventually { users(chat).isEmpty })
    }

    @Test func statsRefreshTheCacheDeadline() async throws {
        let script = Script()
        script.set("session.stats", .result(["api_calls": 2, "prompt_cache_warm_until": 1765200421.0]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        await chat.refreshCacheDeadline()
        #expect(chat.store.cacheWarmUntil == Date(timeIntervalSince1970: 1_765_200_421))
        #expect(requests(server, "session.stats").last?.params == ["session_id": "local-abc"])
    }

    /// Frames and replies can arrive out of order: a live usage frame that
    /// lands while `session.stats` is in flight is newer than the reply, so
    /// the reply is dropped.
    @Test func aLiveFrameDuringStatsBeatsTheReply() async throws {
        let script = Script()
        let gate = TestReplyGate()
        script.set("session.stats", .held(.result(["api_calls": 2, "prompt_cache_warm_until": 0.0]), gate))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        let fresh = Date(timeIntervalSince1970: 1_765_200_421)
        let refresh = Task { await chat.refreshCacheDeadline() }
        #expect(await gate.reached.wait())
        server.pushEvent(
            "session.usage", sessionID: "local-abc",
            payload: ["usage": ["calls": 3, "input": 1, "output": 1, "cache_warm_until": 1765200421.0]])
        #expect(await eventually { chat.store.cacheWarmUntil == fresh })
        gate.open()
        await refresh.value
        #expect(chat.store.cacheWarmUntil == fresh)
    }

    @Test func aReconnectRefreshesTheCacheDeadline() async throws {
        let script = Script()
        script.set("session.stats", .result(["api_calls": 2, "prompt_cache_warm_until": 1765200421.0]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        let before = requests(server, "session.stats").count
        server.dropSockets()
        #expect(await eventually { requests(server, "session.stats").count > before })
        // The request lands before its reply is applied.
        #expect(await eventually { chat.store.cacheWarmUntil == Date(timeIntervalSince1970: 1_765_200_421) })
    }

    @Test func accountUsageAsksForThisChatAndHidesOnMethodNotFound() async throws {
        let script = Script()
        script.set("session.account_usage", .result(["lines": ["Plan: Pro", "5h: 38% left"], "nous_lines": []]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }

        let usage = try await chat.loadAccountUsage()
        #expect(usage.lines == ["Plan: Pro", "5h: 38% left"])
        #expect(requests(server, "session.account_usage").last?.params["session_id"] == "local-abc")

        script.set("session.account_usage", .error(code: -32601, message: "unknown method"))
        _ = try? await chat.loadAccountUsage()
        #expect(!chat.sessionTools.isAvailable(.accountUsage))
    }

    @Test func worktreesLoadForThisChatAndHideOnMethodNotFound() async throws {
        let script = Script()
        script.set("session.worktrees", .result(["worktrees": [
            ["path": "/srv/repo-feature", "branch": "feature", "repo": "/srv/repo", "subagent_id": .null, "goal": .null],
        ]]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }

        let worktrees = await chat.loadWorktrees()
        #expect(worktrees.map(\.path) == ["/srv/repo-feature"])
        #expect(requests(server, "session.worktrees").last?.params["session_id"] == "local-abc")

        script.set("session.worktrees", .error(code: -32601, message: "unknown method"))
        #expect(await chat.loadWorktrees().isEmpty)
        #expect(!chat.sessionTools.isAvailable(.worktrees))
        #expect(requests(server, "session.worktrees").count == 2)
        #expect(await chat.loadWorktrees().isEmpty)
        #expect(requests(server, "session.worktrees").count == 2)  // hidden: not asked again
    }

    @Test func subagentsLoadAndHideOnMethodNotFound() async throws {
        let script = Script()
        script.set("subagent.list", .result(["subagents": [
            ["subagent_id": "sa1", "goal": "index the repo", "status": "running", "accepting_steer": true],
        ], "delegations": []]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }

        let roster = try await chat.loadSubagents()
        #expect(roster.subagents.map(\.id) == ["sa1"])
        #expect(roster.subagents.first?.status == .running)
        #expect(requests(server, "subagent.list").last?.params["session_id"] == "local-abc")

        script.set("subagent.list", .error(code: -32601, message: "unknown method"))
        await #expect(throws: HermesError.self) { try await chat.loadSubagents() }
        #expect(!chat.sessionTools.isAvailable(.subagents))
        #expect(requests(server, "subagent.list").count == 2)
        // Hidden: not asked again, and the error reads as plain copy.
        let hidden = await #expect(throws: SessionToolUnavailable.self) { try await chat.loadSubagents() }
        #expect(hidden?.localizedDescription == "Not available on this server.")
        #expect(requests(server, "subagent.list").count == 2)
    }

    @Test func subagentTailSteerAndStopCarryTheIDs() async throws {
        let script = Script()
        script.set("subagent.tail", .result(["available": true, "text": "step 3", "truncated": false]))
        script.set("subagent.steer", .result(["status": "queued"]))
        script.set("subagent.interrupt", .result(["found": true]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }

        let tail = try await chat.loadSubagentTail("sa1")
        #expect(tail == SubagentTail(available: true, text: "step 3", truncated: false))
        let tailParams = try #require(requests(server, "subagent.tail").last?.params)
        #expect(tailParams["session_id"] == "local-abc")
        #expect(tailParams["subagent_id"] == "sa1")

        #expect(try await chat.steerSubagent("sa1", text: "go") == .queued)
        let steer = try #require(requests(server, "subagent.steer").last?.params)
        #expect(steer["session_id"] == "local-abc")
        #expect(steer["subagent_id"] == "sa1")
        #expect(steer["text"] == "go")

        #expect(try await chat.stopSubagent("sa1"))
        let stop = try #require(requests(server, "subagent.interrupt").last?.params)
        #expect(stop["session_id"] == "local-abc")
        #expect(stop["subagent_id"] == "sa1")

        script.set("subagent.steer", .error(code: -32601, message: "unknown method"))
        await #expect(throws: HermesError.self) { try await chat.steerSubagent("sa1", text: "go") }
        #expect(!chat.sessionTools.isAvailable(.subagents))
    }

    @Test func checkpointsLoadDiffAndHideOnMethodNotFound() async throws {
        let script = Script()
        script.set("rollback.list", .result(["enabled": true, "checkpoints": [
            ["hash": "abcdef1234567890", "timestamp": "2026-12-08T10:00:00", "message": "before edit"],
        ]]))
        script.set("rollback.diff", .result(["stat": " a.txt | 2 +-", "diff": "-old\n+new"]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }

        let list = try await chat.loadCheckpoints()
        #expect(list.enabled)
        #expect(list.checkpoints.map(\.hash) == ["abcdef1234567890"])
        #expect(requests(server, "rollback.list").last?.params["session_id"] == "local-abc")

        let diff = try await chat.loadCheckpointDiff("abcdef1234567890")
        #expect(diff.stat == " a.txt | 2 +-")
        #expect(diff.diff == "-old\n+new")
        let diffParams = try #require(requests(server, "rollback.diff").last?.params)
        #expect(diffParams["session_id"] == "local-abc")
        #expect(diffParams["hash"] == "abcdef1234567890")

        script.set("rollback.list", .error(code: -32601, message: "unknown method"))
        await #expect(throws: HermesError.self) { try await chat.loadCheckpoints() }
        #expect(!chat.sessionTools.isAvailable(.checkpoints))
    }

    @Test func restoreWhileRunningRefusesLocally() async throws {
        let script = Script()
        script.set("rollback.restore", .result(["success": true, "history_removed": 0]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }

        server.pushEvent(
            "message.start", sessionID: "local-abc", payload: ["execution_generation": 2, "turn_id": "t1"])
        #expect(await eventually { chat.store.running })

        do {
            _ = try await chat.restoreCheckpoint("h")
            Issue.record("restore should refuse while a turn runs")
        } catch HermesError.sessionBusy {
        } catch {
            Issue.record("unexpected error \(error)")
        }
        #expect(requests(server, "rollback.restore").isEmpty)
    }

    @Test func restoreThatRewindsReloadsTheTranscript() async throws {
        let script = Script()
        let firstTurn: [JSONValue] = [
            ["id": 1, "role": "user", "content": "first ask"],
            ["id": 2, "role": "assistant", "content": "first reply"],
        ]
        let secondTurn: [JSONValue] = [
            ["id": 3, "role": "user", "content": "second ask"],
            ["id": 4, "role": "assistant", "content": "second reply"],
        ]
        script.setHistory(firstTurn + secondTurn)
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        await chat.retryHistory()  // hydrate from the REST page
        #expect(users(chat).map(\.text) == ["first ask", "second ask"])

        // No rows removed: the transcript is left alone.
        script.set("rollback.restore", .result(["success": true, "history_removed": 0, "restored_files": ["a.txt"]]))
        let fetchesBefore = script.historyFetchCount
        let kept = try await chat.restoreCheckpoint("h0")
        #expect(kept.historyRemoved == 0)
        #expect(script.historyFetchCount == fetchesBefore)
        #expect(users(chat).map(\.text) == ["first ask", "second ask"])

        script.set("rollback.restore", .result(["success": true, "history_removed": 2, "restored_files": ["a.txt"]]))
        script.setHistory(firstTurn)
        let result = try await chat.restoreCheckpoint("h1")
        #expect(result.historyRemoved == 2)
        #expect(result.restoredFiles == ["a.txt"])
        let restore = try #require(requests(server, "rollback.restore").last?.params)
        #expect(restore["session_id"] == "local-abc")
        #expect(restore["hash"] == "h1")
        #expect(script.historyFetchCount == fetchesBefore + 1)
        #expect(users(chat).map(\.text) == ["first ask"])
        #expect(!chat.store.items.contains { item in
            if case .assistant(let message) = item { return message.text == "second reply" }
            return false
        })
    }

    // MARK: Commands the gateway leaves to the client

    private static let twoTurns: [JSONValue] = [
        ["id": 1, "role": "user", "content": "first ask"],
        ["id": 2, "role": "assistant", "content": "first reply"],
        ["id": 3, "role": "user", "content": "second ask"],
        ["id": 4, "role": "assistant", "content": "second reply"],
    ]
    private static let undone: TestRPCReply = .result([
        "rewound_count": 2, "revision": 5, "execution_generation": 3,
        "target_message": ["id": 3, "role": "user", "content": "second ask"],
    ])

    @Test func undoTakesBackTheLastMessage() async throws {
        let script = Script()
        script.setHistory(Self.twoTurns)
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        await chat.retryHistory()

        // The server's own `session.updated` reloads the chat too, around the
        // reply. The notice outlives both reloads.
        let gate = TestReplyGate()
        script.set("session.mutate", .held(Self.undone, gate))
        let undo = Task { await chat.submit("/undo") }
        try #require(await gate.reached.wait())
        script.setHistory(Array(Self.twoTurns.prefix(2)))
        server.pushEvent(
            "session.updated", sessionID: "local-abc",
            payload: ["operation": "rewind", "rewound_count": 2, "revision": 5, "execution_generation": 3])
        gate.open()
        await undo.value

        let sent = try #require(requests(server, "session.mutate").last?.params)
        #expect(sent["operation"] == "rewind")
        #expect(sent["payload"] == ["target_message_id": 3])
        #expect(sent["expected_revision"] == 3)
        #expect(await eventually {
            users(chat).map(\.text) == ["first ask"]
                && notices(chat).last??.hasPrefix("Took back your last message") == true
        })
        #expect(chat.composerText == "second ask")
        #expect(requests(server, "slash.exec").isEmpty)
        #expect(requests(server, "prompt.submit").isEmpty)
    }

    /// A draft typed while /undo ran is kept, and the removed text isn't lost.
    @Test func undoKeepsANewDraft() async throws {
        let script = Script()
        script.setHistory(Self.twoTurns)
        script.set("session.mutate", Self.undone)
        let (chat, _, cleanup) = try await openChat(script)
        defer { cleanup() }

        chat.composerText = "new thought"
        await chat.submit("/undo")
        #expect(chat.composerText == "new thought")
        #expect(notices(chat).last??.hasSuffix("Its text was:\nsecond ask") == true)

        // Nothing else holds the text, so a later reload keeps it too.
        script.set("session.mutate", .result(["status": "compressed", "summary": ["headline": "Compressed"]]))
        await chat.submit("/compress")
        #expect(notices(chat).contains { $0?.hasSuffix("Its text was:\nsecond ask") == true })
        #expect(notices(chat).last == "Compressed")
    }

    /// It may have gone through: only a repeat brings the text back.
    @Test func undoWithoutAReplySaysToRepeatIt() async throws {
        let script = Script()
        script.setHistory(Self.twoTurns)
        let gate = TestReplyGate()
        script.set("session.mutate", .held(Self.undone, gate))
        let (chat, server, cleanup) = try await openChat(script)
        defer { gate.open(); cleanup() }

        let undo = Task { await chat.submit("/undo") }
        try #require(await gate.reached.wait())
        server.dropSockets()
        await undo.value
        #expect(notices(chat).contains { $0?.contains("run /undo again before sending anything") == true })
    }

    @Test func undoThatCannotRunChangesNothing() async throws {
        let script = Script()
        script.setHistory(Self.twoTurns)
        script.set("session.mutate", .error(code: 4001, message: "session_busy", data: ["reason": "session_busy"]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }

        await chat.submit("/undo everything")
        await chat.submit("/undo 3")
        #expect(requests(server, "session.mutate").isEmpty)
        #expect(notices(chat).last == "This chat has fewer than 3 messages to undo.")

        await chat.submit("/undo")
        #expect(chat.composerText.isEmpty)
        #expect(notices(chat).last == "/undo failed: This chat is busy. Stop the current turn, then try again.")
    }

    private static let accepted: TestRPCReply = .result(["status": "accepted", "admission_id": "a1", "sequence": 1])

    @Test func retrySendsTheLastMessageAgain() async throws {
        let script = Script()
        var turns = Self.twoTurns
        turns[2] = [
            "id": 3, "role": "user", "content": "second ask",
            "display_metadata": ["reply_to": ["author": "assistant", "excerpt": "first reply", "row_id": 2]],
        ]
        script.setHistory(turns)
        script.set("prompt.submit", Self.accepted)
        let gate = TestReplyGate()
        script.set("session.mutate", .held(Self.undone, gate))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        await chat.retryHistory()

        chat.composerText = "new thought"
        let retry = Task { await chat.submit("/retry") }
        try #require(await gate.reached.wait())
        script.setHistory(Array(turns.prefix(2)))
        gate.open()
        await retry.value

        #expect(requests(server, "session.mutate").map { $0.params["payload"] } == [["target_message_id": 3]])
        let sent = requests(server, "prompt.submit")
        #expect(sent.map { $0.params["text"] } == ["second ask"])
        #expect(sent.last?.params["reply_to"]?["row_id"] == 2)
        #expect(users(chat).map(\.text) == ["first ask", "second ask"])
        #expect(users(chat).last?.replyTo?.excerpt == "first reply")
        #expect(assistantTexts(chat) == ["first reply"])
        #expect(chat.composerText == "new thought")
        #expect(notices(chat).last??.hasPrefix("Sending your last message again.") == true)
    }

    /// The removed message is only in the failed bubble then.
    @Test func aRetryThatCannotBeSentKeepsTheMessage() async throws {
        let script = Script()
        script.setHistory(Self.twoTurns)
        let gate = TestReplyGate()
        script.set("session.mutate", .held(Self.undone, gate))
        script.set("prompt.submit", .error(code: 5000, message: "no"))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        await chat.retryHistory()

        let retry = Task { await chat.submit("/retry") }
        try #require(await gate.reached.wait())
        script.setHistory(Array(Self.twoTurns.prefix(2)))
        gate.open()
        await retry.value
        #expect(users(chat).map(\.text) == ["first ask", "second ask"])
        #expect(users(chat).last?.sendState == .failed)

        // Another /retry sends that one, and removes nothing more.
        script.set("prompt.submit", Self.accepted)
        await chat.submit("/retry")
        #expect(requests(server, "session.mutate").count == 1)
        #expect(requests(server, "prompt.submit").map { $0.params["text"] } == ["second ask", "second ask"])
        #expect(users(chat).map(\.text) == ["first ask", "second ask"])
        #expect(users(chat).last?.sendState != .failed)
    }

    /// A skill's row shows the command with its line breaks gone.
    @Test func retrySendsASkillsPromptAgain() async throws {
        let body = "[IMPORTANT: The user has invoked the \"Fix Bugs\" skill.]\n\nfix:\n    - b"
        func row(_ content: String) -> JSONValue {
            ["id": 3, "role": "user", "content": .string(content), "display_content": "/Fix Bugs fix: - b"]
        }
        let script = Script()
        script.setHistory(Array(Self.twoTurns.prefix(2)) + [row(body)])
        script.set("session.mutate", Self.undone)
        script.set("prompt.submit", Self.accepted)
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        await chat.retryHistory()

        await chat.submit("/retry")
        #expect(requests(server, "slash.exec").isEmpty)
        #expect(requests(server, "prompt.submit").map { $0.params["text"] } == [.string(body)])
        #expect(users(chat).last?.text == "/Fix Bugs fix: - b")

        // Its file shows only in the prompt.
        script.setHistory(Array(Self.twoTurns.prefix(2)) + [row(body + "\n@file:/s/a.csv")])
        await chat.submit("/retry")
        #expect(requests(server, "prompt.submit").count == 1)
        #expect(chat.composerText == "/Fix Bugs fix: - b")
        #expect(notices(chat).last??.contains("Attach the message's files again") == true)
    }

    /// Hermes would run it: `/steer /help` sent it to the model.
    @Test func retryHandsBackTextThatWouldRunAsACommand() async throws {
        let script = Script()
        script.setHistory(
            Array(Self.twoTurns.prefix(2)) + [
                ["id": 3, "role": "user", "content": "[steer] /help", "display_content": "/help", "display_kind": "steer"]
            ])
        script.set("session.mutate", Self.undone)
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        await chat.retryHistory()

        await chat.submit("/retry")
        #expect(requests(server, "prompt.submit").isEmpty)
        #expect(chat.composerText == "/help")
    }

    /// The next rewind returns what an unanswered /undo removed.
    @Test func retryHandsBackAMessageNotShownLast() async throws {
        let script = Script()
        script.setHistory(Self.twoTurns)
        script.set("session.mutate", Self.undone)
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        await chat.retryHistory()
        // Shown without the message the server hands back.
        script.setHistory(Array(Self.twoTurns.prefix(2)))
        await chat.submit("/compress")
        try #require(await eventually { users(chat).map(\.text) == ["first ask"] })
        script.setHistory(Self.twoTurns)

        await chat.submit("/retry")
        #expect(requests(server, "prompt.submit").isEmpty)
        #expect(chat.composerText == "second ask")
    }

    /// The message before it would go too.
    @Test func aSecondRetryWaitsForTheFirst() async throws {
        let script = Script()
        script.setHistory(Self.twoTurns)
        script.set("session.mutate", Self.undone)
        let gate = TestReplyGate()
        script.set("prompt.submit", .held(Self.accepted, gate))
        let (chat, server, cleanup) = try await openChat(script)
        defer { gate.open(); cleanup() }
        await chat.retryHistory()

        let first = Task { await chat.submit("/retry") }
        try #require(await gate.reached.wait())
        await chat.submit("/undo")
        await chat.submit("/retry")
        #expect(requests(server, "session.mutate").count == 1)
        gate.open()
        await first.value
        #expect(requests(server, "prompt.submit").count == 1)
    }

    @Test func retryRemovesNothingItCannotSendAgain() async throws {
        let script = Script()
        script.setHistory(
            Array(Self.twoTurns.prefix(2)) + [["id": 3, "role": "user", "content": "look\n@image:/s/a.png"]])
        script.set("session.mutate", Self.undone)
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        await chat.retryHistory()

        await chat.submit("/retry now")
        #expect(notices(chat).last??.hasPrefix("Usage: /retry") == true)
        await chat.submit("/retry")
        #expect(notices(chat).last??.hasPrefix("/retry can't send files again.") == true)
        #expect(requests(server, "session.mutate").isEmpty)
    }

    /// Another device's newer message, not on screen here yet, has a file.
    @Test func retryHandsBackAFileMessageItHadNotSeen() async throws {
        let script = Script()
        script.setHistory(Array(Self.twoTurns.prefix(2)))
        script.set("session.mutate", Self.undone)
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        await chat.retryHistory()
        script.setHistory(
            Array(Self.twoTurns.prefix(2)) + [["id": 3, "role": "user", "content": "look\n@image:/s/a.png"]])

        await chat.submit("/retry")
        #expect(chat.composerText == "look")
        #expect(requests(server, "prompt.submit").isEmpty)
    }

    /// Another client's message, which isn't shown here at all.
    @Test func undoHandsBackTextStoredInParts() async throws {
        let script = Script()
        script.setHistory([["id": 3, "role": "user", "content": ["Please ", ["type": "text", "text": "continue"]]]])
        script.set("session.mutate", Self.undone)
        let (chat, _, cleanup) = try await openChat(script)
        defer { cleanup() }

        await chat.submit("/undo")
        #expect(chat.composerText == "Please continue")
    }

    /// The stored text holds what the server read for its reference.
    @Test func retrySendsAReferenceAsItWasTyped() async throws {
        let script = Script()
        script.setHistory(Array(Self.twoTurns.prefix(2)))
        script.set("session.mutate", Self.undone)
        script.set("prompt.submit", Self.accepted)
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        await chat.retryHistory()
        await chat.submit("explain @file:a.py please")
        let echo = try #require(users(chat).last?.id)
        chat.store.setUserMessageState(id: echo, .sent)
        server.pushEvent(
            "message.complete", sessionID: "local-abc",
            payload: ["text": "ok", "status": "complete", "persisted_turn": ["row_ids": [3, 4], "complete": true, "user_row_id": 3, "final_assistant_row_id": 4]])
        script.setHistory(
            Array(Self.twoTurns.prefix(2)) + [
                [
                    "id": 3, "role": "user",
                    "content": "explain @file:a.py please\n\n--- Attached Context ---\n\nprint(1)",
                ]
            ])
        try #require(await eventually { users(chat).last?.rowID == 3 })

        await chat.submit("/retry")
        #expect(
            requests(server, "prompt.submit").map { $0.params["text"] }
                == ["explain @file:a.py please", "explain @file:a.py please"])
    }

    @Test func stopSteerQueueAndCompressRunHere() async throws {
        let script = Script()
        script.set("process.stop", .result(["killed": 2, "delegations": 0]))
        script.set("session.steer", .result(["status": "queued"]))
        script.set("prompt.submit", .result(["status": "accepted", "admission_id": "a1", "sequence": 1]))
        script.set(
            "session.mutate",
            .result(["status": "noop", "summary": ["headline": "No changes", "token_line": "~1k tokens"]]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }

        await chat.submit("/stop")
        #expect(requests(server, "session.interrupt").count == 1)
        #expect(notices(chat).last == "Stopped 2 background processes.")

        await chat.submit("/steer use blue")
        #expect(requests(server, "session.steer").last?.params["text"] == "use blue")
        #expect(notices(chat).last == "Added to the running turn: use blue")

        await chat.submit("/compress here 2")
        #expect(requests(server, "session.mutate").last?.params["payload"] == ["focus": "here 2"])
        #expect(notices(chat).last == "No changes\n~1k tokens")

        // Hermes's own subcommands are never sent as messages.
        await chat.submit("/queue clear")
        #expect(requests(server, "prompt.submit").isEmpty)
        await chat.submit("/queue then the tests")
        #expect(requests(server, "prompt.submit").map { $0.params["text"] } == ["then the tests"])

        // No turn to steer: the text is the next message.
        script.set("session.steer", .error(code: 4001, message: "stale", data: ["reason": "stale_generation"]))
        await chat.submit("/s and lint")
        #expect(requests(server, "prompt.submit").last?.params["text"] == "and lint")
        #expect(requests(server, "slash.exec").isEmpty)
    }

    @Test func refusedCommandsAreNotSuggested() async throws {
        let script = Script()
        script.set(
            "commands.catalog",
            .result([
                "commands": [
                    "/skin": ["slash_exec": false], "/undo": ["slash_exec": false], "/status": ["slash_exec": true],
                ],
                "categories": [],
            ]))
        script.set(
            "complete.slash",
            .result([
                "items": [["text": "skin"], ["text": "undo"], ["text": "status"], ["text": "work"]],
                "replace_from": 1,
            ]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }

        #expect(await chat.slashCompletions(for: "/s")?.items.map(\.text) == ["undo", "status", "work"])
        #expect(await chat.slashCompletions(for: "/skin d")?.items.isEmpty == true)
        #expect(requests(server, "commands.catalog").count == 1)
    }

    /// Another viewer restored a checkpoint (or ran /undo): the server's
    /// `session.updated` rewind notice makes this chat refetch, so the
    /// removed turn goes here too.
    @Test func anotherViewersRewindReloadsTheTranscript() async throws {
        let script = Script()
        let firstTurn: [JSONValue] = [
            ["id": 1, "role": "user", "content": "first ask"],
            ["id": 2, "role": "assistant", "content": "first reply"],
        ]
        let secondTurn: [JSONValue] = [
            ["id": 3, "role": "user", "content": "second ask"],
            ["id": 4, "role": "assistant", "content": "second reply"],
        ]
        script.setHistory(firstTurn + secondTurn)
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        await chat.retryHistory()
        #expect(users(chat).map(\.text) == ["first ask", "second ask"])
        let fetchesBefore = script.historyFetchCount

        // Not a rewind: a rename leaves the transcript alone.
        server.pushEvent(
            "session.updated", sessionID: "local-abc",
            payload: ["operation": "title", "title": "Renamed", "revision": 4])
        try await waitForMarker(server, chat)
        #expect(script.historyFetchCount == fetchesBefore)
        #expect(users(chat).map(\.text) == ["first ask", "second ask"])

        script.setHistory(firstTurn)
        server.pushEvent(
            "session.updated", sessionID: "local-abc",
            payload: ["operation": "rewind", "rewound_count": 2, "revision": 5, "execution_generation": 3])
        #expect(await eventually { users(chat).map(\.text) == ["first ask"] })
        #expect(assistantTexts(chat) == ["first reply"])
        #expect(script.historyFetchCount == fetchesBefore + 1)
    }

    /// Another viewer reset the chat: the session keeps its id but continues
    /// in a fresh conversation, so the refetched page is empty, and a notice
    /// says why the messages went.
    @Test func anotherViewersResetEmptiesTheTranscript() async throws {
        let script = Script()
        script.setHistory([
            ["id": 1, "role": "user", "content": "first ask"],
            ["id": 2, "role": "assistant", "content": "first reply"],
        ])
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        await chat.retryHistory()
        #expect(users(chat).map(\.text) == ["first ask"])

        script.setHistory([])
        server.pushEvent(
            "session.updated", sessionID: "local-abc",
            payload: [
                "operation": "reset", "revision": 5, "execution_generation": 3,
                "target_session_id": "t2", "previous_target_session_id": "local-abc",
            ])
        #expect(await eventually { users(chat).isEmpty && assistantTexts(chat).isEmpty })
        #expect(await eventually { notices(chat) == [SessionHistoryChange.reset.notice] })
    }

    /// Another viewer compacted the chat: the transcript is refetched, with
    /// no notice (the conversation itself goes on).
    @Test func anotherViewersCompactionReloadsTheTranscript() async throws {
        let script = Script()
        let rows: [JSONValue] = [
            ["id": 1, "role": "user", "content": "first ask"],
            ["id": 2, "role": "assistant", "content": "first reply"],
            ["id": 3, "role": "user", "content": "second ask"],
            ["id": 4, "role": "assistant", "content": "second reply"],
        ]
        script.setHistory(rows)
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        await chat.retryHistory()
        let fetchesBefore = script.historyFetchCount

        script.setHistory(Array(rows.suffix(2)))
        server.pushEvent(
            "session.updated", sessionID: "local-abc",
            payload: ["operation": "compress", "revision": 5, "message_count": 2])
        #expect(await eventually { users(chat).map(\.text) == ["second ask"] })
        #expect(script.historyFetchCount == fetchesBefore + 1)
        #expect(notices(chat).isEmpty)
    }

    /// A reconnect that can't replay re-resumes while a reply is streaming.
    /// The authority's resume has no `inflight` snapshot, so the deltas sent
    /// while the socket was down are gone: the reply on screen has a hole
    /// (or, when hydrate drops the partial, only its tail). When the turn
    /// ends, the saved transcript is refetched and the whole reply shows.
    @Test(arguments: [
        // The partial survives hydrate; " is" was sent while away.
        ("first reply", "The answer"),
        // The partial is a prefix of the previous reply, so hydrate drops it
        // and the tail opens a bubble of its own.
        ("The answer was 41.", "The answer"),
    ])
    func aFullResumeMidReplyShowsTheWholeReplyWhenTheTurnEnds(
        previousReply: String, beforeDrop: String
    ) async throws {
        let script = Script()
        let earlier: [JSONValue] = [
            ["id": 1, "role": "user", "content": "first ask"],
            ["id": 2, "role": "assistant", "content": .string(previousReply)],
        ]
        script.setHistory(earlier)
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        await chat.retryHistory()

        server.pushEvent("message.start", sessionID: "local-abc", payload: [:])
        server.pushEvent("message.delta", sessionID: "local-abc", payload: ["text": .string(beforeDrop)])
        #expect(await eventually { assistantTexts(chat).last == beforeDrop })

        // The socket drops; the reconnect can't replay and re-resumes. The
        // turn is still running and nothing of it is saved yet.
        script.setHistory(earlier + [["id": 3, "role": "user", "content": "second ask"]])
        script.set(
            "session.resume",
            .result([
                "session_id": "local-abc", "stored_session_id": "local-abc", "messages": [],
                "running": true, "authority_epoch": 1, "replay_epoch": "ep2", "last_sequence": 9,
                "subscription_id": "sub-2", "revision": 4, "execution_generation": 3,
                "pending": [], "prompts": [], "info": ["desktop_protocol": "hermes-gateway-v1"],
            ]))
        await chat.connectionBecameReady(isReconnect: true)
        #expect(chat.store.running)

        server.pushEvent("message.delta", sessionID: "local-abc", payload: ["text": " 42."])
        script.setHistory(
            earlier + [
                ["id": 3, "role": "user", "content": "second ask"],
                ["id": 4, "role": "assistant", "content": "The answer is 42."],
            ])
        server.pushEvent(
            "message.complete", sessionID: "local-abc", payload: ["text": "The answer is 42."])
        server.pushEvent("session.info", sessionID: "local-abc", payload: ["running": false])
        let whole = await eventually {
            assistantTexts(chat).filter { !$0.isEmpty } == [previousReply, "The answer is 42."]
        }
        #expect(whole, "\(assistantTexts(chat))")
        #expect(users(chat).map(\.text) == ["first ask", "second ask"])
    }

    /// `message.start` names the submission it runs (hermes v1.1.1): this
    /// device's send keeps its one bubble even when the frame rewords it, and
    /// another device's prompt shows.
    @Test func aStartedPromptShowsOnceWhoeverSentIt() async throws {
        let script = Script()
        script.set("prompt.submit", .result(["status": "accepted", "admission_id": "a1", "sequence": 1]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        await chat.submit("mine")
        let submission = try #require(requests(server, "prompt.submit").first?.params["submission_id"]?.stringValue)
        server.pushEvent(
            "message.start", sessionID: "local-abc",
            payload: ["turn_id": "t1", "user_text": "mine, reworded", "user_submission_id": .string(submission)])
        server.pushEvent("message.complete", sessionID: "local-abc", payload: ["text": "one"])
        server.pushEvent("session.info", sessionID: "local-abc", payload: ["running": false])
        server.pushEvent(
            "message.start", sessionID: "local-abc",
            payload: ["turn_id": "t2", "user_text": "theirs", "user_submission_id": "desktop-1"])
        #expect(await eventually { users(chat).count == 2 })
        #expect(users(chat).map(\.text) == ["mine", "theirs"])
        #expect(assistantTexts(chat).first == "one")
    }

    /// The next prompt takes the pending reply, a retry sends it again, and a
    /// slash command leaves it for the prompt after.
    @Test func aReplyGoesOutWithTheNextPromptAndItsRetry() async throws {
        let script = Script()
        script.set("prompt.submit", .result(["status": "accepted", "admission_id": "a1", "sequence": 1]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        await chat.submit("first")
        let quoted = try #require(users(chat).first)
        chat.reply(to: quoted.id)
        #expect(chat.replyTarget?.excerpt == "first")
        await chat.submit("/new")
        #expect(chat.replyTarget != nil)

        script.set("prompt.submit", .error(code: 5000, message: "boom"))
        await chat.submit("why?")
        #expect(chat.replyTarget == nil)
        let failed = try #require(users(chat).last)
        #expect(failed.sendState == .failed)
        script.set("prompt.submit", .result(["status": "accepted", "admission_id": "a2", "sequence": 2]))
        await chat.retrySend(messageID: failed.id)
        await chat.submit("plain")

        let sent = requests(server, "prompt.submit").map { $0.params["reply_to"]?["excerpt"]?.stringValue }
        #expect(sent == [nil, "first", "first", nil])
        #expect(users(chat).map { $0.replyTo?.excerpt } == [nil, "first", nil])
    }

    /// A server too old for replies takes the message; the chat says the quote
    /// didn't go with it.
    @Test func aServerWithoutRepliesTakesTheMessagePlain() async throws {
        let script = Script()
        script.set("prompt.submit", .result(["status": "accepted", "admission_id": "a1", "sequence": 1]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        await chat.submit("first")
        chat.reply(to: try #require(users(chat).first).id)
        script.refuseReplies()
        await chat.submit("why?")
        #expect(users(chat).last?.sendState == .sent)
        #expect(users(chat).last?.replyTo == nil)
        #expect(requests(server, "prompt.submit").count == 3)
        #expect(notices(chat).contains { $0?.contains("without the quote") == true })
    }

    /// Another device's reply shows at once and gets its quote from the stored
    /// row when its turn ends.
    @Test func anotherDevicesReplyGetsItsQuote() async throws {
        let script = Script()
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        script.setHistory([
            ["id": 5, "role": "user", "content": "why?",
             "display_metadata": ["reply_to": ["author": "assistant", "excerpt": "the earlier answer", "row_id": 2]]],
            ["id": 6, "role": "assistant", "content": "because"],
        ])
        server.pushEvent(
            "message.start", sessionID: "local-abc",
            payload: ["turn_id": "t1", "user_text": "why?", "user_submission_id": "d1", "user_prompt_deferred": true])
        #expect(await eventually { users(chat).count == 1 })
        server.pushEvent(
            "message.complete", sessionID: "local-abc",
            payload: ["text": "because", "persisted_turn": ["row_ids": [5, 6], "complete": true, "user_row_id": 5, "final_assistant_row_id": 6]])
        server.pushEvent("session.info", sessionID: "local-abc", payload: ["running": false])
        #expect(await eventually { users(chat).first?.replyTo?.excerpt == "the earlier answer" })
        #expect(chat.store.items.count == 2)
    }

    /// A rewind notice for another session on the socket is not this chat's.
    @Test func aRewindOfAnotherSessionIsIgnored() async throws {
        let script = Script()
        let turn: [JSONValue] = [
            ["id": 1, "role": "user", "content": "first ask"],
            ["id": 2, "role": "assistant", "content": "first reply"],
        ]
        script.setHistory(turn)
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        await chat.retryHistory()
        let fetchesBefore = script.historyFetchCount

        server.pushEvent(
            "session.updated", sessionID: "other-session",
            payload: ["operation": "rewind", "rewound_count": 2])
        // A later event for this chat proves the first was handled.
        try await waitForMarker(server, chat)
        #expect(script.historyFetchCount == fetchesBefore)
        #expect(users(chat).map(\.text) == ["first ask"])
    }

    /// The usual restore: the turn being rewound streamed live in this chat,
    /// so its rows were never hydrated. They go once the page is refetched.
    @Test func restoreRemovesATurnThatStreamedLive() async throws {
        let script = Script()
        let firstTurn: [JSONValue] = [
            ["id": 1, "role": "user", "content": "first ask"],
            ["id": 2, "role": "assistant", "content": "first reply"],
        ]
        script.setHistory(firstTurn)
        script.set("prompt.submit", .result(["status": "accepted", "admission_id": "a1", "sequence": 1]))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        await chat.retryHistory()

        await chat.submit("second ask")
        server.pushEvent(
            "message.start", sessionID: "local-abc",
            payload: ["execution_generation": 2, "turn_id": "t2", "admission_id": "a1"])
        server.pushEvent("message.delta", sessionID: "local-abc", payload: ["text": "second reply"])
        server.pushEvent(
            "message.complete", sessionID: "local-abc",
            payload: ["admission_id": "a1", "text": "second reply", "status": "complete"])
        server.pushEvent(
            "session.info", sessionID: "local-abc",
            payload: ["revision": 4, "execution_generation": 2, "running": false, "pending": []])
        #expect(await eventually { !chat.store.running && assistantTexts(chat).contains("second reply") })
        #expect(users(chat).map(\.text) == ["first ask", "second ask"])

        script.set("rollback.restore", .result(["success": true, "history_removed": 2, "restored_files": ["a.txt"]]))
        _ = try await chat.restoreCheckpoint("h1")
        #expect(users(chat).map(\.text) == ["first ask"])
        #expect(assistantTexts(chat) == ["first reply"])
    }

    /// A rewind lands while an older page is loading: the reload doesn't wait
    /// or skip, and the stale older page is dropped when it arrives.
    @Test func aRewindReloadSupersedesAnOlderPageInFlight() async throws {
        let script = Script()
        let firstTurn: [JSONValue] = [
            ["id": 11, "role": "user", "content": "first ask"],
            ["id": 12, "role": "assistant", "content": "first reply"],
        ]
        let secondTurn: [JSONValue] = [
            ["id": 13, "role": "user", "content": "second ask"],
            ["id": 14, "role": "assistant", "content": "second reply"],
        ]
        script.setHistory(firstTurn + secondTurn, hasMore: true)
        let (chat, _, cleanup) = try await openChat(script)
        defer { cleanup() }
        await chat.retryHistory()
        #expect(chat.canLoadOlder)

        script.holdOlderPages(answering: [["id": 5, "role": "user", "content": "stale older"]])
        defer { script.olderGate.signal() }  // never strand the server thread
        let older = Task { await chat.loadOlderMessages() }
        #expect(await eventually { script.olderRequestCount == 1 })
        #expect(chat.isLoading)

        script.set("rollback.restore", .result(["success": true, "history_removed": 2]))
        script.setHistory(firstTurn)
        _ = try await chat.restoreCheckpoint("h1")
        #expect(users(chat).map(\.text) == ["first ask"])
        #expect(!chat.canLoadOlder)

        script.olderGate.signal()
        await older.value
        #expect(users(chat).map(\.text) == ["first ask"])
        #expect(!chat.isLoading)
    }

    /// A turn that starts while the restore is in flight (the shared queue
    /// released a row, another device sent) keeps its live rows: the reload
    /// falls back to the ordinary merge instead of replacing them.
    @Test func aTurnStartedDuringTheRestoreKeepsItsLiveRows() async throws {
        let script = Script()
        let firstTurn: [JSONValue] = [
            ["id": 1, "role": "user", "content": "first ask"],
            ["id": 2, "role": "assistant", "content": "first reply"],
        ]
        let secondTurn: [JSONValue] = [
            ["id": 3, "role": "user", "content": "second ask"],
            ["id": 4, "role": "assistant", "content": "second reply"],
        ]
        script.setHistory(firstTurn + secondTurn)
        let gate = TestReplyGate()
        script.set("rollback.restore", .held(.result(["success": true, "history_removed": 2]), gate))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }
        await chat.retryHistory()

        let restore = Task { try await chat.restoreCheckpoint("h1") }
        #expect(await gate.reached.wait())
        server.pushEvent(
            "message.start", sessionID: "local-abc", payload: ["execution_generation": 2, "turn_id": "t9"])
        server.pushEvent("message.delta", sessionID: "local-abc", payload: ["text": "still streaming"])
        #expect(await eventually { assistantTexts(chat).contains("still streaming") })
        script.setHistory(firstTurn)
        gate.open()
        _ = try await restore.value

        #expect(chat.store.running)
        #expect(users(chat).map(\.text) == ["first ask"])
        #expect(assistantTexts(chat) == ["first reply", "still streaming"])
        #expect(chat.store.items.contains { item in
            if case .assistant(let message) = item { return message.isStreaming }
            return false
        })
    }

    /// Each server restore rewinds a turn, so a second restore while the
    /// first is in flight is refused locally and never sent.
    @Test func overlappingRestoresAreRefusedLocally() async throws {
        let script = Script()
        let gate = TestReplyGate()
        script.set("rollback.restore", .held(.result(["success": true, "history_removed": 0]), gate))
        let (chat, server, cleanup) = try await openChat(script)
        defer { cleanup() }

        let first = Task { try await chat.restoreCheckpoint("h1") }
        #expect(await gate.reached.wait())
        #expect(chat.restoreInFlight)
        do {
            _ = try await chat.restoreCheckpoint("h2")
            Issue.record("a second restore should refuse while the first runs")
        } catch HermesError.sessionBusy {
        } catch {
            Issue.record("unexpected error \(error)")
        }
        gate.open()
        _ = try await first.value
        #expect(!chat.restoreInFlight)
        #expect(requests(server, "rollback.restore").map { $0.params["hash"] } == ["h1"])
    }

    @Test func restoreFailureSurfacesTheMessage() async throws {
        let script = Script()
        script.set("rollback.restore", .result(["success": false, "error": "nope"]))
        let (chat, _, cleanup) = try await openChat(script)
        defer { cleanup() }

        do {
            _ = try await chat.restoreCheckpoint("h")
            Issue.record("restore should fail")
        } catch HermesError.checkpointRestoreFailed(let message) {
            #expect(message == "nope")
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    /// A distinct title on the same socket fences all preceding events.
    private func waitForMarker(_ server: HermesTestServer, _ chat: ChatController) async throws {
        let marker = UUID().uuidString
        server.pushEvent("session.title", sessionID: "local-abc", payload: ["title": .string(marker)])
        try #require(await eventually { chat.store.title == marker })
    }
}
