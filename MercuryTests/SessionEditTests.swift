import ChatCore
import Foundation
import MercuryKit
import Testing

/// The sidebar's Archive action soft-hides a stored session through the
/// fenced `PATCH /api/sessions/{id}`, and a refused pin or archive stays in
/// `browseError` — the refresh after an edit must not wipe it.
@Suite("Session edits", .timeLimit(.minutes(1)))
@MainActor
struct SessionEditTests {
    /// Lock-guarded record of the PATCH bodies the server received.
    final class Patches: @unchecked Sendable {
        private let lock = NSLock()
        private var bodies: [JSONValue] = []
        func record(_ body: Data) {
            guard let json = try? JSONDecoder().decode(JSONValue.self, from: body) else { return }
            lock.withLock { bodies.append(json) }
        }
        var all: [JSONValue] { lock.withLock { bodies } }
    }

    private func connectedModel(
        patchStatus: Int, patches: Patches
    ) async throws -> (AppModel, () -> Void) {
        // A working projects.tree, so the post-edit refresh succeeds (and
        // would clear browseError if it ran after a refusal).
        let server = try await HermesTestServer.start(
            rpc: { method, _ in
                method == "projects.tree" ? .object(["projects": .array([])]) : nil
            }
        ) { request in
            switch (request.method, request.path) {
            case ("GET", "/api/status"):
                return TestHTTPResponse(200, #"{"auth_required": false}"#)
            case ("GET", "/api/sessions/stored-a/mutation-snapshot"):
                return TestHTTPResponse(200, #"{"exists": true, "runtime_revision": 4}"#)
            case ("PATCH", "/api/sessions/stored-a"):
                patches.record(request.body)
                return patchStatus == 200
                    ? TestHTTPResponse(200)
                    : TestHTTPResponse(patchStatus, #"{"detail": "archive refused"}"#)
            default:
                return TestHTTPResponse(200, #"{"sessions": []}"#)
            }
        }
        let endpoint = try ServerEndpoint.parse("http://127.0.0.1:\(server.port)").endpoint
        let store = KeychainTokenStore(service: "com.mercury.tokens.tests")
        let model = AppModel(tokenStore: store)
        await model.connect(endpoint: endpoint, credentials: nil)
        try #require(
            await eventually {
                if case .ready = model.phase { return true }
                return false
            })
        return (
            model,
            {
                model.disconnect()
                server.stop()
                try? store.deleteToken(for: endpoint)
            }
        )
    }

    private func session() throws -> SessionSummary {
        try #require(
            SessionSummary(
                json: .object(["session_id": .string("stored-a"), "profile": .string("work")])))
    }

    @Test func archiveSendsTheArchivedFlagForTheSessionsProfile() async throws {
        let patches = Patches()
        let (model, cleanup) = try await connectedModel(patchStatus: 200, patches: patches)
        defer { cleanup() }

        await model.archiveSession(try session())

        #expect(model.browseError == nil)
        let body = try #require(patches.all.first)
        #expect(body["archived"]?.boolValue == true)
        #expect(body["profile"]?.stringValue == "work")
        #expect(body["title"] == nil && body["pinned"] == nil)
    }

    @Test func aRefusedArchiveShowsInBrowseError() async throws {
        let patches = Patches()
        let (model, cleanup) = try await connectedModel(patchStatus: 500, patches: patches)
        defer { cleanup() }

        await model.archiveSession(try session())

        #expect(patches.all.count == 1)
        #expect(model.browseError != nil)
    }

    @Test func aRefusedPinShowsInBrowseError() async throws {
        let patches = Patches()
        let (model, cleanup) = try await connectedModel(patchStatus: 409, patches: patches)
        defer { cleanup() }

        await model.togglePin(try session())

        #expect(patches.all.first?["pinned"]?.boolValue == true)
        #expect(model.browseError != nil)
    }
}

/// "Branch" on a session row and "Branch in new chat" on a reply: the
/// canonical branch, the list refresh that nests the new branch, and the
/// route change only when the open chat was branched.
@Suite("Branching from the session list", .timeLimit(.minutes(1)))
@MainActor
struct SessionBranchActionTests {
    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        static let branchResult: TestRPCReply = .result([
            "session_id": "stored-p", "operation": "branch", "revision": 8,
            "branched_session_id": "stored-c", "copied_messages": 4,
        ])
        private var childListed: Bool
        private var lists = 0
        init(childListed: Bool = false) { self.childListed = childListed }
        var listCount: Int { lock.withLock { lists } }
        func publishChild() { lock.withLock { childListed = true } }
        func sessions() -> String {
            lock.withLock {
                lists += 1
                return childListed ? SessionBranchActionTests.sessions : SessionBranchActionTests.parentOnly
            }
        }

        private var mutateReply = Calls.branchResult
        func setMutateReply(_ reply: TestRPCReply) { lock.withLock { mutateReply = reply } }
        func reply(_ method: String) -> TestRPCReply? {
            switch method {
            case "session.mutate":
                return lock.withLock {
                    if case .result = mutateReply { childListed = true }
                    return mutateReply
                }
            case "projects.tree": return .result(["projects": .array([])])
            default: return nil
            }
        }
    }

    private nonisolated static let parentOnly = #"""
        {"sessions":[
          {"id":"stored-p","title":"Parent chat","title_source":"user","updated_at":100,"profile":"work"}]}
        """#

    private nonisolated static let sessions = #"""
        {"sessions":[
          {"id":"stored-p","title":"Parent chat","title_source":"user","updated_at":100,"profile":"work"},
          {"id":"stored-c","title":"Parent chat #2","title_source":"derived","_branched_from":"stored-p",
           "parent_session_id":"stored-p","fork_after_row_id":12,"first_branch_message":"Other way",
           "updated_at":200,"profile":"work"}]}
        """#

    private func connectedModel(_ calls: Calls) async throws -> (AppModel, HermesTestServer, () -> Void) {
        let server = try await HermesTestServer.start(rpcReply: { method, _ in calls.reply(method) }) { request in
            switch (request.method, request.path) {
            case ("GET", "/api/status"):
                return TestHTTPResponse(200, #"{"auth_required": false}"#)
            case ("GET", "/api/sessions/stored-p/mutation-snapshot"):
                return TestHTTPResponse(200, #"{"session_id":"stored-p","exists":true,"runtime_revision":7,"runtime_generation":3}"#)
            case ("GET", "/api/profiles/sessions"):
                return TestHTTPResponse(200, calls.sessions())
            default:
                return TestHTTPResponse(200, #"{"messages": []}"#)
            }
        }
        server.sessionAuthority = true
        let endpoint = try ServerEndpoint.parse("http://127.0.0.1:\(server.port)").endpoint
        let store = KeychainTokenStore(service: "com.mercury.tokens.tests")
        let model = AppModel(tokenStore: store)
        await model.connect(endpoint: endpoint, credentials: nil)
        try #require(
            await eventually {
                if case .ready = model.phase { return model.sessionTools.isAvailable(.branch) }
                return false
            })
        return (model, server, {
            model.disconnect()
            server.stop()
            try? store.deleteToken(for: endpoint)
        })
    }

    private func mutations(_ server: HermesTestServer) -> [JSONValue] {
        server.rpcRequests.filter { $0.method == "session.mutate" }.map(\.params)
    }

    private func request(replacing: Bool, row: Int? = nil) -> BranchRequest {
        BranchRequest(sessionID: "stored-p", throughRowID: row, profile: "work", replacesOpenChat: replacing)
    }

    private func initialParent(_ model: AppModel) async throws -> SessionSummary {
        try #require(await eventually { model.knownSessionRows.map(\.storedID) == ["stored-p"] })
        return try #require(model.knownSessionRows.first)
    }

    private func checkRefresh(_ model: AppModel, calls: Calls, before: Int) throws {
        try #require(calls.listCount > before)
        let child = try #require(model.knownSessionRows.first { $0.storedID == "stored-c" })
        #expect(child.firstBranchMessage == "Other way")
        #expect(child.forkAfterRowID == 12)
        #expect(model.forkPoint(for: "stored-c")?.parentID == "stored-p")
    }

    @Test func aRowBranchOfAnUnopenedChatSeedsFencesAndOnlyLists() async throws {
        let calls = Calls()
        let (model, server, cleanup) = try await connectedModel(calls)
        defer { cleanup() }
        let window = WindowNavigation()

        _ = try await initialParent(model)
        let before = calls.listCount
        let outcome = await model.branch(request(replacing: false), in: window)
        try checkRefresh(model, calls: calls, before: before)

        #expect(outcome == .listed("stored-c"))
        #expect(window.route == nil)
        let sent = try #require(mutations(server).last)
        #expect(sent["operation"] == "branch")
        #expect(sent["payload"] == [:])
        #expect(sent["expected_revision"] == 7)
        #expect(sent["expected_generation"] == 3)
        // session.mutate is _PROFILE_IMPLICIT: the kit stamps the seeded
        // profile for shared-socket routing and the authority strips it.
        #expect(sent["profile"] == "work")
    }

    @Test func branchingTheOpenChatReplacesTheRoute() async throws {
        let calls = Calls()
        let (model, server, cleanup) = try await connectedModel(calls)
        defer { cleanup() }
        let window = WindowNavigation()

        window.route = .session(try await initialParent(model))
        let before = calls.listCount
        let outcome = await model.branch(request(replacing: true, row: 12), in: window)
        try checkRefresh(model, calls: calls, before: before)

        #expect(outcome == .opened("stored-c"))
        guard case .session(let child)? = window.route else {
            Issue.record("no session route")
            return
        }
        #expect(child.storedID == "stored-c")
        #expect(child.forkAfterRowID == 12)  // the refreshed list's row
        #expect(mutations(server).last?["payload"] == ["through_message_id": 12])
    }

    @Test func aSlowBranchDoesNotNavigateAfterTheUserMovedOn() async throws {
        let calls = Calls()
        let gate = TestReplyGate()
        defer { gate.open() }
        calls.setMutateReply(.held(Calls.branchResult, gate))
        let (model, _, cleanup) = try await connectedModel(calls)
        defer { cleanup() }
        let window = WindowNavigation()
        let parent = try #require(SessionSummary(json: ["session_id": "stored-p", "profile": "work"]))
        let other = try #require(SessionSummary(json: ["session_id": "stored-o", "profile": "work"]))
        window.route = .session(parent)

        let branching = Task { await model.branch(request(replacing: true, row: 12), in: window) }
        try #require(await gate.reached.wait())
        window.route = .session(other)  // the user opened another chat meanwhile
        calls.publishChild()
        gate.open()
        let outcome = await branching.value

        #expect(outcome == .listed("stored-c"))
        #expect(window.route == .session(other))
    }

    @Test func aSecondBranchOfTheSameChatWhileOneRunsIsIgnored() async throws {
        let calls = Calls()
        let gate = TestReplyGate()
        defer { gate.open() }
        calls.setMutateReply(.held(Calls.branchResult, gate))
        let (model, server, cleanup) = try await connectedModel(calls)
        defer { cleanup() }
        let window = WindowNavigation()

        let first = Task { await model.branch(request(replacing: false), in: window) }
        try #require(await gate.reached.wait())
        let second = await model.branch(request(replacing: false), in: window)
        calls.publishChild()
        gate.open()
        let firstOutcome = await first.value

        #expect(second == .ignored)
        #expect(firstOutcome == .listed("stored-c"))
        #expect(mutations(server).count == 1)
        // Once it settles, the chat can be branched again.
        calls.setMutateReply(
            .result([
                "session_id": "stored-p", "operation": "branch", "revision": 9,
                "branched_session_id": "stored-d", "copied_messages": 4,
            ]))
        #expect(await model.branch(request(replacing: false), in: window) == .listed("stored-d"))
    }

    @Test func aBusyParentFailsWithTheBusyCopy() async throws {
        let calls = Calls()
        calls.setMutateReply(.error(code: 4001, message: "session_busy", data: ["reason": "session_busy"]))
        let (model, _, cleanup) = try await connectedModel(calls)
        defer { cleanup() }
        let window = WindowNavigation()

        let outcome = await model.branch(request(replacing: true, row: 12), in: window)

        #expect(outcome == .failed(HermesError.sessionBusy(message: "session_busy").errorDescription!))
        #expect(window.route == nil)
        #expect(model.sessionTools.isAvailable(.branch))
    }

    @Test func methodNotFoundHidesBranching() async throws {
        let calls = Calls()
        calls.setMutateReply(.error(code: -32601, message: "unknown method", data: ["reason": "unknown_method"]))
        let (model, _, cleanup) = try await connectedModel(calls)
        defer { cleanup() }

        _ = await model.branch(request(replacing: false), in: WindowNavigation())

        #expect(!model.sessionTools.isAvailable(.branch))
    }

    @Test func knownRowsResolveSummaries() async throws {
        let (model, _, cleanup) = try await connectedModel(Calls(childListed: true))
        defer { cleanup() }
        try #require(await eventually { model.knownSessionRows.count == 2 })

        #expect(model.sessionSummary(for: "stored-c", profile: nil)?.firstBranchMessage == "Other way")
        let unknown = model.sessionSummary(for: "stored-z", profile: "work")
        #expect(unknown?.storedID == "stored-z" && unknown?.profile == "work")
    }

    @Test func aListedBranchHasItsForkPoint() async throws {
        let (model, _, cleanup) = try await connectedModel(Calls(childListed: true))
        defer { cleanup() }
        try #require(await eventually { model.forkPoint(for: "stored-c") != nil })

        let point = try #require(model.forkPoint(for: "stored-c"))
        #expect(point.parentID == "stored-p")
        #expect(point.parentTitle == "Parent chat")
        #expect(point.afterRowID == 12)
        #expect(model.forkPoint(for: "stored-p") == nil)
    }
}
