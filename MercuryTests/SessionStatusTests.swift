import ChatCore
import Foundation
import MercuryKit
import Testing

final class LegacyChatScript: @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [String: TestRPCReply] = [:]
    private var firstReplies: [String: TestRPCReply] = [:]
    func sequence(_ method: String, first: TestRPCReply, then next: TestRPCReply) {
        lock.withLock {
            firstReplies[method] = first
            replies[method] = next
        }
    }
    func set(_ method: String, _ reply: TestRPCReply) { lock.withLock { replies[method] = reply } }
    func reply(_ method: String) -> TestRPCReply? {
        if method == "session.create" { return .result(["session_id": "rt-1"]) }
        return lock.withLock { firstReplies.removeValue(forKey: method) ?? replies[method] }
    }
}

@MainActor
func openScriptedChat(_ script: LegacyChatScript, onOpen: (AppModel) -> Void = { _ in }) async throws
    -> (ChatController, HermesTestServer, () -> Void)
{
    let server = try await HermesTestServer.start(
        rpcReply: { method, _ in script.reply(method) }
    ) { request in
        request.path == "/api/status"
            ? TestHTTPResponse(200, #"{"auth_required": false}"#)
            : TestHTTPResponse(200, #"{"messages": []}"#)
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
    let chat = try #require(model.openChat(profile: nil))
    await chat.begin(.create(cwd: nil, title: nil))
    try #require(chat.runtimeID == "rt-1")
    onOpen(model)
    return (chat, server, { model.disconnect(); server.stop(); try? store.deleteToken(for: endpoint) })
}

@Suite("Session status: background processes", .timeLimit(.minutes(1)))
@MainActor
struct SessionStatusTests {
    private func calls(_ server: HermesTestServer, _ method: String) -> Int {
        server.rpcRequests.filter { $0.method == method }.count
    }

    private static let runningRow: JSONValue = [
        "session_id": "proc_1", "command": "sleep 600", "status": "running", "uptime_seconds": 3,
    ]

    @Test func openingTheSessionListsItsProcesses() async throws {
        let script = LegacyChatScript()
        script.set("process.list", .result(["processes": [Self.runningRow]]))
        let (chat, server, done) = try await openScriptedChat(script)
        defer { done() }
        #expect(await eventually { chat.status.processes.map(\.id) == ["proc_1"] })
        #expect(server.rpcRequests.first { $0.method == "process.list" }?.params["session_id"]?.stringValue == "rt-1")
    }

    @Test func aTerminalToolCompletionRefreshes() async throws {
        let script = LegacyChatScript()
        script.sequence(
            "process.list", first: .result(["processes": []]),
            then: .result(["processes": [Self.runningRow]]))
        let (chat, server, done) = try await openScriptedChat(script)
        defer { done() }
        try #require(await eventually { chat.status.receivedAt != .distantPast })
        try #require(chat.status.processes.isEmpty)
        try #require(calls(server, "process.list") == 1)
        server.pushEvent("tool.complete", sessionID: "rt-1", payload: ["tool_id": "t1", "name": "terminal"])
        try #require(await eventually { chat.status.processes.map(\.id) == ["proc_1"] })
        let lists = server.rpcRequests.filter { $0.method == "process.list" }
        #expect(lists.count == 2)
        #expect(lists.allSatisfy { $0.params["session_id"] == "rt-1" })
    }

    @Test func turnEndRefreshes() async throws {
        let script = LegacyChatScript()
        script.set("process.list", .result(["processes": []]))
        let (chat, server, done) = try await openScriptedChat(script)
        defer { done() }
        try #require(await eventually { chat.status.receivedAt != .distantPast })
        try #require(calls(server, "process.list") == 1)
        server.pushEvent("message.complete", sessionID: "rt-1", payload: ["text": "ok"])
        #expect(await eventually { self.calls(server, "process.list") >= 2 })
    }

    private func checkKill(_ server: HermesTestServer) throws {
        let kills = server.rpcRequests.filter { $0.method == "process.kill" }
        try #require(kills.count == 1)
        #expect(kills.first?.params["session_id"] == "rt-1")
        #expect(kills.first?.params["process_id"] == "proc_1")
    }

    @Test func stopKillsThenRefreshes() async throws {
        let script = LegacyChatScript()
        script.sequence(
            "process.list", first: .result(["processes": [Self.runningRow]]),
            then: .result(["processes": [
                ["session_id": "proc_1", "command": "sleep 600", "status": "exited", "exit_code": -15],
            ]]))
        script.set("process.kill", .result(["status": "killed"]))
        let (chat, server, done) = try await openScriptedChat(script)
        defer { done() }
        try #require(await eventually { chat.status.processes.map(\.id) == ["proc_1"] })
        let process = try #require(chat.status.processes.first)
        await chat.stopProcess(process)
        try checkKill(server)
        #expect(await eventually { chat.status.processes.first?.status == .exited })
        let methods = server.rpcRequests.map(\.method).filter { $0 == "process.list" || $0 == "process.kill" }
        #expect(methods == ["process.list", "process.kill", "process.list"])
        #expect(chat.errorMessage == nil)
    }

    @Test func stoppingAGoneProcessIsNotAnError() async throws {
        let script = LegacyChatScript()
        script.set("process.list", .result(["processes": [Self.runningRow]]))
        script.set("process.kill", .error(code: 4044, message: "no such process: proc_1"))
        let (chat, server, done) = try await openScriptedChat(script)
        defer { done() }
        try #require(await eventually { chat.status.processes.map(\.id) == ["proc_1"] })
        let process = try #require(chat.status.processes.first)
        await chat.stopProcess(process)
        try checkKill(server)
        #expect(chat.errorMessage == nil)
    }
}
