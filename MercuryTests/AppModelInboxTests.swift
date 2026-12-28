import Foundation
import MercuryKit
import Testing

/// The Inbox of scheduled-job results: loaded on ready, optimistic mark
/// with rollback, hidden on a server without it.
@Suite("AppModel inbox", .timeLimit(.minutes(1)))
@MainActor
struct AppModelInboxTests {
    final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var listError: Int?
        func failLists(code: Int = -32000) { lock.withLock { listError = code } }
        var listFailure: Int? { lock.withLock { listError } }
        private var preview = "hi"
        func updatePreview() { lock.withLock { preview = "updated" } }
        var currentPreview: String { lock.withLock { preview } }
        private var failRead = false
        func failMarkRead() { lock.withLock { failRead = true } }
        var readFails: Bool { lock.withLock { failRead } }
    }

    nonisolated static func page(preview: String) -> JSONValue {
        .object([
            "items": .array([
                .object([
                    "session_id": "run-1", "job_id": "j1", "job_name": "Digest",
                    "delivered_at": 1_700_000_000, "preview": .string(preview), "unread": true, "running": false,
                ]),
                .object([
                    "session_id": "run-2", "job_id": "j1", "job_name": "Digest",
                    "delivered_at": 1_699_000_000, "preview": "old", "unread": false, "running": false,
                ]),
            ]),
            "unread_count": 1,
        ])
    }

    private func connected(
        authority: Bool, script: Script = Script(),
        readGate: TestReplyGate? = nil
    ) async throws -> (AppModel, HermesTestServer, () -> Void) {
        let server = try await HermesTestServer.start(
            rpc: { method, _ in
                switch method {
                case "inbox.list": return Self.page(preview: script.currentPreview)
                case "inbox.read": return .object(["unread": false])
                case "session.list": return .object(["sessions": .array([])])
                default: return .object([:])
                }
            },
            rpcError: { method, _ in
                if method == "inbox.list", let code = script.listFailure {
                    return (code, code == -32601 ? "method not found" : "offline")
                }
                if method == "inbox.read" && script.readFails { return (-32601, "method not found") }
                return nil
            },
            rpcHold: { method, _ in method == "inbox.read" ? readGate : nil }
        ) { request in
            request.path == "/api/status"
                ? TestHTTPResponse(200, #"{"auth_required": false}"#)
                : TestHTTPResponse(200, #"{"messages": []}"#)
        }
        server.sessionAuthority = authority
        let endpoint = try ServerEndpoint.parse("http://127.0.0.1:\(server.port)").endpoint
        let store = KeychainTokenStore(service: "com.mercury.tokens.tests")
        let model = AppModel(tokenStore: store)
        await model.connect(endpoint: endpoint, credentials: nil)
        try #require(await eventually { if case .ready = model.phase { return true } else { return false } })
        return (model, server, {
            model.disconnect()
            server.stop()
            try? store.deleteToken(for: endpoint)
        })
    }

    @Test func loadsOnReady() async throws {
        let (model, _, cleanup) = try await connected(authority: true)
        defer { cleanup() }
        try #require(await eventually { model.inboxAvailable })
        #expect(model.inbox?.items.count == 2)
        #expect(model.inbox?.unreadCount == 1)
    }

    @Test func failedProfileLoadClearsPreviousInbox() async throws {
        let script = Script()
        let (model, _, cleanup) = try await connected(authority: true, script: script)
        defer { cleanup() }
        try #require(await eventually { model.inboxAvailable })
        script.failLists()
        await model.selectProfile("other")
        await model.refreshInbox()
        #expect(model.inbox == nil)
    }

    @Test func staleActionCannotMarkMatchingSessionInAnotherProfile() async throws {
        let (model, server, cleanup) = try await connected(authority: true)
        defer { cleanup() }
        try #require(await eventually { model.inboxAvailable })
        let generation = model.inboxGeneration
        let item = try #require(model.inbox?.items.first)
        await model.selectProfile("other")
        try #require(await eventually { model.inbox?.items.first?.id == item.id })
        await model.setInboxRead(item, read: true, generation: generation)
        #expect(model.inbox?.items.first?.unread == true)
        #expect(!server.rpcRequests.contains { $0.method == "inbox.read" })
    }

    @Test func legacySocketHasNoInbox() async throws {
        let (model, server, cleanup) = try await connected(authority: false)
        defer { cleanup() }
        await model.refreshInbox()
        #expect(model.inbox == nil)
        #expect(!model.inboxAvailable)
        #expect(!server.rpcRequests.contains { $0.method == "inbox.list" })
    }

    @Test(arguments: [-32601, -32000])
    func refreshHidesOnlyAnUnsupportedInbox(code: Int) async throws {
        let script = Script()
        let (model, server, cleanup) = try await connected(authority: true, script: script)
        defer { cleanup() }
        try #require(await eventually { model.inbox?.items.count == 2 })
        let original = try #require(model.inbox)
        let before = server.rpcRequests.count
        script.failLists(code: code)
        await model.refreshInbox()
        #expect(server.rpcRequests.dropFirst(before).contains { $0.method == "inbox.list" })
        #expect(model.inbox == (code == -32601 ? nil : original))
        #expect(model.inboxAvailable == (code != -32601))
    }

    @Test(arguments: [false, true])
    func markingReadIsOptimisticAndRollsBackOnFailure(rejected: Bool) async throws {
        let script = Script()
        if rejected { script.failMarkRead() }
        let gate = TestReplyGate()
        let (model, server, cleanup) = try await connected(authority: true, script: script, readGate: gate)
        defer { gate.open(); cleanup() }
        try #require(await eventually { model.inboxAvailable })
        let item = try #require(model.inbox?.items.first)
        try #require(item.unread)
        let generation = model.inboxGeneration
        let write = Task { await model.setInboxRead(item, read: true, generation: generation) }
        try #require(await gate.reached.wait())
        #expect(model.inbox?.items.first?.unread == false)
        #expect(model.inbox?.unreadCount == 0)
        let call = try #require(server.rpcRequests.last { $0.method == "inbox.read" })
        #expect(call.params["session_id"] == "run-1")
        #expect(call.params["read"] == true)
        gate.open()
        await write.value
        #expect(model.inbox?.items.first?.unread == rejected)
        #expect(model.inbox?.unreadCount == (rejected ? 1 : 0))
    }

    @Test func twoRejectedTogglesRestoreTheLastConfirmedState() async throws {
        let script = Script()
        script.failMarkRead()
        let gate = TestReplyGate()
        let (model, server, cleanup) = try await connected(authority: true, script: script, readGate: gate)
        defer { gate.open(); gate.open(); cleanup() }
        try #require(await eventually { model.inboxAvailable })
        let item = try #require(model.inbox?.items.first)
        let generation = model.inboxGeneration
        let first = Task { await model.setInboxRead(item, read: true, generation: generation) }
        try #require(await gate.reached.wait())
        #expect(model.inbox?.unreadCount == 0)
        let second = Task { await model.setInboxRead(item, read: false, generation: generation) }
        try #require(await eventually { model.inbox?.unreadCount == 1 })
        #expect(server.rpcRequests.filter { $0.method == "inbox.read" }.count == 1)
        gate.open()
        await first.value
        try #require(await eventually { server.rpcRequests.filter { $0.method == "inbox.read" }.count == 2 })
        let calls = server.rpcRequests.filter { $0.method == "inbox.read" }
        #expect(calls.map { $0.params["read"] } == [true, false])
        #expect(model.inbox?.items.first?.unread == true)
        gate.open()
        await second.value
        #expect(model.inbox?.items.first?.unread == true)
        #expect(model.inbox?.unreadCount == 1)
    }

    /// A refresh landing while the write is out must not flip the row back.
    @Test func aRefreshMidWriteKeepsTheOptimisticState() async throws {
        let gate = TestReplyGate()
        let script = Script()
        let (model, server, cleanup) = try await connected(authority: true, script: script, readGate: gate)
        defer { gate.open(); cleanup() }
        try #require(await eventually { model.inboxAvailable })
        let item = try #require(model.inbox?.items.first)
        let write = Task { await model.setInboxRead(item, read: true, generation: model.inboxGeneration) }
        try #require(await gate.reached.wait())
        try #require(model.inbox?.items.first?.unread == false)
        try #require(item.preview == "hi")
        let before = server.rpcRequests.count
        script.updatePreview()
        await model.refreshInbox()  // server still says unread
        #expect(server.rpcRequests.dropFirst(before).contains { $0.method == "inbox.list" })
        try #require(model.inbox?.items.first?.preview == "updated")
        #expect(model.inbox?.items.first?.unread == false)
        #expect(model.inbox?.unreadCount == 0)
        gate.open()
        await write.value
        #expect(model.inbox?.items.first?.unread == false)
    }

    /// The poll loop survives a reconnect, so a reconnect must read the
    /// Inbox itself: events fired during the outage were lost.
    @Test func reconnectRefreshesTheInboxAtOnce() async throws {
        let (model, server, cleanup) = try await connected(authority: true)
        defer { cleanup() }
        try #require(await eventually { model.inboxAvailable })
        func lists() -> Int { server.rpcRequests.filter { $0.method == "inbox.list" }.count }
        let before = lists()
        server.dropSockets()
        // The 60s poll tick can't explain a read inside this window.
        #expect(await eventually { lists() > before })
    }
}

/// The Voice sheet and the chat card share this copy, so the two surfaces
/// can't drift on what "Always allow" is called for each approval kind.
@Suite("Approval choice copy")
struct ApprovalChoiceCopyTests {
    @Test func accessAndNetworkUseSentenceCase() {
        let access = ApprovalKind.access(path: "~/Docs", readWrite: true)
        let network = ApprovalKind.network(host: "example.com", label: nil)
        for kind in [access, network] {
            #expect(ApprovalChoiceCopy.label(for: "once", kind: kind) == "Allow")
            #expect(ApprovalChoiceCopy.label(for: "session", kind: kind) == "Allow for this chat")
            #expect(ApprovalChoiceCopy.label(for: "always", kind: kind) == "Always allow")
            #expect(ApprovalChoiceCopy.label(for: "deny", kind: kind) == "Deny")
        }
    }

    @Test func alwaysOnAScheduleCardCoversOnlyNewJobs() {
        #expect(ApprovalChoiceCopy.label(for: "once", kind: .schedule) == "Allow")
        #expect(ApprovalChoiceCopy.label(for: "always", kind: .schedule) == "Always allow new jobs")
        #expect(ApprovalChoiceCopy.label(for: "once", kind: .scheduleEdit) == "Allow")
    }

    @Test func commandKeepsTitleCase() {
        #expect(ApprovalChoiceCopy.label(for: "once", kind: .command) == "Allow Once")
        #expect(ApprovalChoiceCopy.label(for: "always", kind: .command) == "Always Allow")
    }

    @Test func accessLevelNamesWhatIsGranted() {
        #expect(ApprovalChoiceCopy.accessLevel(readWrite: true) == "Read & write")
        #expect(ApprovalChoiceCopy.accessLevel(readWrite: false) == "Read only")
    }
}
