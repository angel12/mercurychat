import ChatCore
import Foundation
import MercuryKit
import Testing

@Suite("Session status: background processes", .timeLimit(.minutes(1)))
@MainActor
struct SessionStatusTests {
    final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var replies: [String: TestRPCReply] = [:]
        func set(_ method: String, _ reply: TestRPCReply) { lock.withLock { replies[method] = reply } }
        func reply(_ method: String) -> TestRPCReply? {
            // Legacy-wire create reply, as SlashCommandControllerTests uses.
            if method == "session.create" { return .result(["session_id": "rt-1"]) }
            return lock.withLock { replies[method] }
        }
    }

    private func openChat(_ script: Script) async throws -> (ChatController, HermesTestServer, () -> Void) {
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
        return (chat, server, { model.disconnect(); server.stop(); try? store.deleteToken(for: endpoint) })
    }

    private func calls(_ server: HermesTestServer, _ method: String) -> Int {
        server.rpcRequests.filter { $0.method == method }.count
    }

    private static let runningRow: JSONValue = [
        "session_id": "proc_1", "command": "sleep 600", "status": "running", "uptime_seconds": 3,
    ]

    @Test func openingTheSessionListsItsProcesses() async throws {
        let script = Script()
        script.set("process.list", .result(["processes": [Self.runningRow]]))
        let (chat, server, done) = try await openChat(script)
        defer { done() }
        #expect(await eventually { chat.status.processes.map(\.id) == ["proc_1"] })
        #expect(server.rpcRequests.first { $0.method == "process.list" }?.params["session_id"]?.stringValue == "rt-1")
    }

    @Test func aTerminalToolCompletionRefreshes() async throws {
        let script = Script()
        script.set("process.list", .result(["processes": []]))
        let (chat, server, done) = try await openChat(script)
        defer { done() }
        #expect(await eventually { self.calls(server, "process.list") == 1 })
        script.set("process.list", .result(["processes": [Self.runningRow]]))
        server.pushEvent("tool.complete", sessionID: "rt-1", payload: ["tool_id": "t1", "name": "terminal"])
        #expect(await eventually { chat.status.processes.count == 1 })
    }

    @Test func turnEndRefreshes() async throws {
        let script = Script()
        script.set("process.list", .result(["processes": []]))
        let (chat, server, done) = try await openChat(script)
        defer { done() }
        #expect(await eventually { self.calls(server, "process.list") == 1 })
        server.pushEvent("message.complete", sessionID: "rt-1", payload: ["text": "ok"])
        #expect(await eventually { self.calls(server, "process.list") >= 2 })
        _ = chat
    }

    @Test func stopKillsThenRefreshes() async throws {
        let script = Script()
        script.set("process.list", .result(["processes": [Self.runningRow]]))
        script.set("process.kill", .result(["status": "killed"]))
        let (chat, server, done) = try await openChat(script)
        defer { done() }
        #expect(await eventually { chat.status.processes.count == 1 })
        script.set("process.list", .result(["processes": [
            ["session_id": "proc_1", "command": "sleep 600", "status": "exited", "exit_code": -15],
        ]]))
        await chat.stopProcess(chat.status.processes[0])
        let kill = server.rpcRequests.first { $0.method == "process.kill" }
        #expect(kill?.params["process_id"]?.stringValue == "proc_1")
        #expect(await eventually { chat.status.processes.first?.status == .exited })
        #expect(chat.errorMessage == nil)
    }

    @Test func stoppingAGoneProcessIsNotAnError() async throws {
        let script = Script()
        script.set("process.list", .result(["processes": [Self.runningRow]]))
        script.set("process.kill", .error(code: 4044, message: "no such process: proc_1"))
        let (chat, _, done) = try await openChat(script)
        defer { done() }
        #expect(await eventually { chat.status.processes.count == 1 })
        await chat.stopProcess(chat.status.processes[0])
        #expect(chat.errorMessage == nil)
    }
}
