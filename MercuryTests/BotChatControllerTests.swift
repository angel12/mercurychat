import Foundation
import MercuryKit
import Testing

/// PR #78 review findings: the canonical Bot Chat must be resolved at open
/// time by the registry lookup (never a cached roster row), compact commands
/// must run REAL compression (`session.compress`, not a `prompt.submit` with
/// slash text), and nothing may rewrite the canonical title.
@Suite("Canonical Bot Chat controller", .timeLimit(.minutes(1)))
@MainActor
struct BotChatControllerTests {
    /// Scripted RPC state shared with the fake gateway. `@unchecked` because
    /// access is guarded by the lock.
    final class GatewayScript: @unchecked Sendable {
        private let lock = NSLock()
        private var canonicalExists = false
        private let running: Bool

        init(running: Bool = false) { self.running = running }

        func setCanonicalExists(_ exists: Bool) {
            lock.withLock { canonicalExists = exists }
        }

        func respond(method: String, params: JSONValue) -> JSONValue? {
            switch method {
            case "session.list":
                let exists = lock.withLock { canonicalExists }
                guard exists else { return .object(["sessions": .array([])]) }
                let stored = params["profile"]?.stringValue == "writer" ? "stored-writer" : "stored-canonical"
                return .object([
                    "sessions": .array([
                        .object([
                            "id": .string(stored),
                            "resolved_id": .string(stored),
                            "title": .string("Bot Chat"),
                            "message_count": .number(3),
                        ])
                    ])
                ])
            case "session.create":
                // AppModel's connect-time contract probe also creates (and
                // closes) a throwaway session — only a create carrying the
                // canonical title is the Bot Chat mint, and only that one
                // becomes findable for later lookups.
                guard params["title"]?.stringValue == "Bot Chat" else {
                    return .object(["session_id": .string("rt-probe")])
                }
                lock.withLock { canonicalExists = true }
                return .object(["session_id": .string("rt-created")])
            case "session.resume":
                let writer = params["session_id"]?.stringValue == "stored-writer"
                return .object([
                    "session_id": .string(writer ? "rt-writer" : "rt-resumed"),
                    "stored_session_id": .string(writer ? "stored-writer" : "stored-canonical"),
                    "running": .bool(running && !writer),
                    "inflight": running && !writer
                        ? ["user": "hi", "assistant": "Hel", "streaming": true] : .null,
                ])
            case "slash.exec":
                return ["type": "alias", "target": "reset"]
            case "session.compress":
                return .object(["status": .string("pending")])
            default:
                return .object([:])
            }
        }
    }

    /// Hold only A's second history request: the first A and intervening B
    /// open normally, then returning to A exposes the slow-history window.
    final class ReopenHistory: @unchecked Sendable {
        let reached = TestLatch()
        private let released = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var requests = 0

        func waitIfReopening(_ path: String) {
            guard path.hasPrefix("/api/sessions/stored-canonical/messages") else { return }
            let count = lock.withLock { requests += 1; return requests }
            guard count == 2 else { return }
            reached.signal()
            waitForRelease(released)
        }
        func release() { released.signal() }
    }

    private func connectedModel(
        _ script: GatewayScript, history: ReopenHistory? = nil
    ) async throws -> (AppModel, HermesTestServer, () -> Void) {
        let server = try await HermesTestServer.start(
            rpc: { method, params in script.respond(method: method, params: params) }
        ) { request in
            switch (request.method, request.path) {
            case ("GET", "/api/status"):
                return TestHTTPResponse(200, #"{"auth_required": false}"#)
            default:
                history?.waitIfReopening(request.path)
                // Transcript hydration and friends: an empty page is fine —
                // begin() tolerates hydration failure independently.
                return TestHTTPResponse(200, #"{"messages": []}"#)
            }
        }
        let endpoint = try ServerEndpoint.parse("http://127.0.0.1:\(server.port)").endpoint
        let store = KeychainTokenStore(service: "com.mercury.tokens.tests")
        let model = AppModel(tokenStore: store)
        await model.connect(endpoint: endpoint, credentials: nil)
        // Wait for the actual `.ready` phase, not `isConnected` — that is
        // already true while the socket is still dialing (`.connecting` with
        // a connection installed), and a begin() fired in that window throws
        // "not connected" instead of exercising the flow under test. Locally
        // the dial always won this race; CI's runner lost it.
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

    private func rpcMethods(_ server: HermesTestServer) -> [String] {
        server.rpcRequests.map(\.method)
    }

    /// The session.create calls that mint a canonical Bot Chat — filtered by
    /// title because AppModel's contract probe creates throwaway sessions of
    /// its own on connect.
    private func canonicalCreates(_ server: HermesTestServer) -> [TestRPCRequest] {
        server.rpcRequests.filter {
            $0.method == "session.create"
                && $0.params["title"]?.stringValue == "Bot Chat"
        }
    }

    @Test func compactCommandRunsCompressionNotPromptSubmit() async throws {
        let script = GatewayScript()
        script.setCanonicalExists(true)
        let (model, server, cleanup) = try await connectedModel(script)
        defer { cleanup() }

        let chat = try #require(model.openChat(profile: "researcher"))
        chat.isCanonicalBotChat = true
        await chat.begin(.bot(profile: "researcher", expectCanonical: true))
        #expect(chat.runtimeID == "rt-resumed")

        var forked = false
        chat.onNewChatRequested = { forked = true }
        for command in ["/new", "/new\tmore", "/reset\nnow", "/fresh"] {
            await chat.submit(command)
        }

        let methods = rpcMethods(server)
        #expect(!forked)
        #expect(methods.filter { $0 == "session.compress" }.count == 4)
        #expect(!methods.contains("prompt.submit"))
    }

    @Test func staleRosterReopenResolvesInsteadOfDuplicating() async throws {
        // The reviewed race: the roster row said "no canonical chat" (nil
        // stored id), one was created, and a reopen while the roster is still
        // stale must FIND it — not mint a twin.
        let script = GatewayScript()
        let (model, server, cleanup) = try await connectedModel(script)
        defer { cleanup() }

        // First open: confirmed absence → create, titled "Bot Chat".
        let first = try #require(model.openChat(profile: "researcher"))
        await first.begin(.bot(profile: "researcher", expectCanonical: false))
        #expect(first.runtimeID == "rt-created")
        let creates = canonicalCreates(server)
        #expect(creates.count == 1)
        #expect(creates.first?.params["profile"]?.stringValue == "researcher")
        model.closeChat(first)

        // Reopen with the SAME stale expectation (roster never refreshed):
        // the open-time lookup finds the chat and resumes it.
        let second = try #require(model.openChat(profile: "researcher"))
        await second.begin(.bot(profile: "researcher", expectCanonical: false))
        #expect(second.runtimeID == "rt-resumed")

        #expect(canonicalCreates(server).count == 1)
        #expect(rpcMethods(server).contains("session.resume"))
    }

    /// The sessions list opens a Bot Chat by its session, without its bot.
    @Test func aDraftLeftFromTheSessionsListIsThereFromTheBotsList() async throws {
        let script = GatewayScript()
        script.setCanonicalExists(true)
        let (model, _, cleanup) = try await connectedModel(script)
        defer { cleanup() }

        let listed = try #require(model.openChat(profile: "researcher"))
        let session = try #require(
            SessionSummary(json: ["session_id": "stored-canonical", "profile": "researcher"]))
        await listed.begin(.resume(session))
        listed.composerText = "half a thought"
        await model.closeChat(listed)?.value

        let bot = try #require(model.openChat(profile: "researcher"))
        await bot.begin(.bot(profile: "researcher", expectCanonical: true))
        #expect(bot.runtimeID == "rt-resumed")
        #expect(bot.composerText == "half a thought")
        #expect(bot.draft?.key.bot == "researcher")
    }

    /// Leaving a canonical chat is navigation, not a request to end its
    /// runtime. Exercise the real AppModel close path and await teardown
    /// directly too, so the absence of a close is not a timing assertion.
    @Test func switchingBotsDoesNotCloseTheirCanonicalRuntimes() async throws {
        let script = GatewayScript(running: true)
        script.setCanonicalExists(true)
        let history = ReopenHistory()
        let (model, server, cleanup) = try await connectedModel(script, history: history)
        defer { history.release(); cleanup() }

        let a = try #require(model.openChat(profile: "researcher"))
        a.isCanonicalBotChat = true
        await a.begin(.bot(profile: "researcher", expectCanonical: true))
        #expect(a.store.running)
        model.closeChat(a)
        await a.teardown()
        #expect(a.isInvalidated)
        #expect(!model.openChats.contains { $0 === a })

        let b = try #require(model.openChat(profile: "writer"))
        b.isCanonicalBotChat = true
        await b.begin(.bot(profile: "writer", expectCanonical: true))
        model.closeChat(b)
        await b.teardown()

        let reopened = try #require(model.openChat(profile: "researcher"))
        reopened.isCanonicalBotChat = true
        let resuming = Task {
            await reopened.begin(.bot(profile: "researcher", expectCanonical: true))
        }
        try #require(await history.reached.wait())
        try #require(await eventually { reopened.runtimeID == "rt-resumed" })
        #expect(reopened !== a)
        #expect(reopened.store.items.isEmpty)
        #expect(reopened.loadingMessage == "Loading history…")
        #expect(b.runtimeID == "rt-writer")
        history.release()
        await resuming.value
        #expect(reopened.store.running)
        #expect(reopened.loadingMessage == nil)
        server.pushEvent(GatewayEvent.Kind.messageDelta, sessionID: "rt-resumed", payload: ["text": "lo"])
        #expect(await eventually {
            reopened.store.items.contains {
                if case .assistant(let message) = $0 { return message.text == "Hello" }
                return false
            }
        }, "reopened A must receive events through AppModel's update pump")
        let runtimeCloses = server.rpcRequests.filter {
            $0.method == "session.close" && $0.params["session_id"]?.stringValue != "rt-probe"
        }
        #expect(runtimeCloses.isEmpty, "switching bots must not terminate their server runtimes")
        #expect(canonicalCreates(server).isEmpty)
    }

    @Test func emptyLookupAgainstRosterSightingFailsClosed() async throws {
        // The roster saw a canonical chat, but the registry lookup answers
        // empty (profile backend mid-restart). Creating here would fork the
        // forever-chat — the open must fail with a retryable error instead.
        let script = GatewayScript()  // canonicalExists = false → empty lookups
        let (model, server, cleanup) = try await connectedModel(script)
        defer { cleanup() }

        let chat = try #require(model.openChat(profile: "researcher"))
        await chat.begin(.bot(profile: "researcher", expectCanonical: true))

        #expect(chat.errorMessage != nil)
        #expect(chat.runtimeID == nil)
        #expect(canonicalCreates(server).isEmpty)
    }

    @Test func canonicalRenameIsRefusedBeforeTheWire() async throws {
        let script = GatewayScript()
        script.setCanonicalExists(true)
        let (model, server, cleanup) = try await connectedModel(script)
        defer { cleanup() }

        let chat = try #require(model.openChat(profile: "researcher"))
        chat.isCanonicalBotChat = true
        await chat.begin(.bot(profile: "researcher", expectCanonical: true))

        try #require(chat.runtimeID == "rt-resumed")
        try #require(chat.isCanonicalBotChat)
        await chat.rename("Notes")
        guard case .notice(let refusal) = chat.store.items.last else {
            Issue.record("Expected a canonical rename refusal")
            return
        }
        #expect(refusal.level == .error)
        #expect(refusal.text.contains("canonical Bot Chat"))

        #expect(!rpcMethods(server).contains("session.title"))
    }

    // MARK: Entry point independence (#92)

    /// The Sessions sidebar opens a "Bot Chat" row as an ordinary session:
    /// ChatView has no bot context, so it leaves the flag false. The chat is
    /// still the canonical one, and the controller must know it from the
    /// session itself.
    private func openedFromSessions(
        title: String, _ model: AppModel
    ) async throws -> ChatController {
        let chat = try #require(model.openChat(profile: "researcher"))
        chat.isCanonicalBotChat = false  // What ChatView sets for a .session route.
        let summary = try #require(
            SessionSummary(
                json: [
                    "id": "stored-canonical", "title": .string(title), "profile": "researcher",
                ]))
        await chat.begin(.resume(summary))
        try #require(chat.runtimeID == "rt-resumed")
        return chat
    }

    @Test(arguments: ["Bot Chat", "  Bot Chat "])
    func aBotChatOpenedFromSessionsRefusesRename(title: String) async throws {
        let (model, server, cleanup) = try await connectedModel(GatewayScript())
        defer { cleanup() }

        let chat = try await openedFromSessions(title: title, model)
        #expect(chat.isCanonicalBotChat)
        await chat.rename("Notes")

        #expect(!rpcMethods(server).contains("session.title"))
    }

    @Test func aBotChatOpenedFromSessionsRunsRealCompression() async throws {
        let (model, server, cleanup) = try await connectedModel(GatewayScript())
        defer { cleanup() }

        let chat = try await openedFromSessions(title: "Bot Chat", model)
        await chat.submit("/compact")

        let methods = rpcMethods(server)
        #expect(methods.contains("session.compress"))
        #expect(!methods.contains("prompt.submit"))
    }

    /// The sidebar's rename path uses the same rule, so a padded title the
    /// chat treats as canonical can't be renamed from the row either.
    @Test func aPaddedBotChatTitleRefusesSidebarRename() async throws {
        let (model, _, cleanup) = try await connectedModel(GatewayScript())
        defer { cleanup() }

        let row = try #require(
            SessionSummary(json: ["id": "stored-canonical", "title": "  Bot Chat ", "profile": "researcher"]))
        await model.renameSession(row, to: "Notes")

        #expect(model.browseError?.contains("canonical Bot Chat") == true)
    }

    @Test func anOrdinarySessionStaysRenameable() async throws {
        let (model, server, cleanup) = try await connectedModel(GatewayScript())
        defer { cleanup() }

        let chat = try await openedFromSessions(title: "Bot Chat notes", model)
        #expect(!chat.isCanonicalBotChat)
        await chat.rename("Notes")

        let title = server.rpcRequests.last { $0.method == "session.title" }
        #expect(title?.params["title"]?.stringValue == "Notes")
    }
}
