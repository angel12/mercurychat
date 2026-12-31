import ChatCore
import Foundation
import MercuryKit
import Testing

/// The Routines sheet's store against a scripted server: full rows over
/// REST, the older list-only fallback, and runs that outlive their request.
@Suite("Routine store", .timeLimit(.minutes(1)))
@MainActor
struct RoutineStoreTests {
    final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [TestHTTPRequest] = []
        private var _running = false
        private var _trigger = TestHTTPResponse(200, "{}")
        private var _hasRoutes = true
        private var _saveStatus = 200
        private var _readsUntilRunning: Int?

        var requests: [TestHTTPRequest] { lock.withLock { _requests } }
        func setRunning(_ on: Bool) { lock.withLock { _running = on } }
        func answerTrigger(_ response: TestHTTPResponse) { lock.withLock { _trigger = response } }
        /// The list shows the run only from its `after`th read on.
        func startRunning(after reads: Int) { lock.withLock { _readsUntilRunning = reads } }
        func removeRoutes() { lock.withLock { _hasRoutes = false } }
        func refuseSaves() { lock.withLock { _saveStatus = 400 } }

        func respond(_ request: TestHTTPRequest) -> TestHTTPResponse {
            lock.withLock {
                if request.path == "/api/status" { return TestHTTPResponse(200, #"{"auth_required": false}"#) }
                guard request.path.hasPrefix("/api/cron") else { return TestHTTPResponse(200, #"{"messages": []}"#) }
                _requests.append(request)
                guard _hasRoutes else { return TestHTTPResponse(404, #"{"detail":"No such API endpoint"}"#) }
                if request.method == "GET", let reads = _readsUntilRunning {
                    _readsUntilRunning = reads > 0 ? reads - 1 : nil
                    if reads == 0 { _running = true }
                }
                let status = _running ? "running" : "completed"
                let job = """
                    {"id":"j1","name":"[bot:sol] Digest","prompt":"Summarise","enabled":true,"deliver":"inbox",
                     "schedule":{"kind":"cron","expr":"0 9 * * *"},"latest_execution":{"id":"e","status":"\(status)"}}
                    """
                if request.path.hasSuffix("/trigger") { return _trigger }
                if request.path.hasSuffix("/cancel") { return TestHTTPResponse(200, #"{"cancelled":true}"#) }
                if request.method == "GET" { return TestHTTPResponse(200, "[\(job)]") }
                return _saveStatus == 200
                    ? TestHTTPResponse(200, job)
                    : TestHTTPResponse(_saveStatus, #"{"detail":"Invalid schedule 'soon'"}"#)
            }
        }
    }

    private func withStore(_ script: Script, _ body: (RoutineStore) async throws -> Void) async throws {
        let server = try await HermesTestServer.start(rpc: { method, _ in
            switch method {
            case "cron.manage":
                [
                    "success": true,
                    "jobs": [
                        ["job_id": "a", "name": "[bot:sol] Mine"], ["job_id": "b", "name": "[bot:luna] Hers"],
                    ],
                ]
            case "session.list": ["sessions": []]
            default: [:]
            }
        }) { script.respond($0) }
        let endpoint = try ServerEndpoint.parse("http://127.0.0.1:\(server.port)").endpoint
        let tokens = KeychainTokenStore(service: "com.mercury.tokens.tests")
        let model = AppModel(tokenStore: tokens)
        defer {
            model.disconnect()
            server.stop()
            try? tokens.deleteToken(for: endpoint)
        }
        await model.connect(endpoint: endpoint, credentials: nil)
        try #require(await eventually { if case .ready = model.phase { return true } else { return false } })
        let store = RoutineStore(profile: "sol") { model.connection }
        store.claimSettleTime = .milliseconds(10)
        try await body(store)
    }

    @Test func loadsFullRows() async throws {
        let script = Script()
        try await withStore(script) { store in
            await store.load()
            #expect(store.canManage)
            #expect(store.jobs.map(\.prompt) == ["Summarise"])
            #expect(script.requests.map(\.query) == ["profile=sol"])
            #expect(!store.anyRunning)
        }
    }

    @Test func anOlderServerStillListsItsOwnRoutines() async throws {
        let script = Script()
        script.removeRoutes()
        try await withStore(script) { store in
            await store.load()
            #expect(!store.canManage)
            #expect(store.jobs.map(\.displayName) == ["Mine"])
            #expect(store.errorMessage == nil)
        }
    }

    @Test func aRunIsFollowedUntilItEnds() async throws {
        let script = Script()
        try await withStore(script) { store in
            await store.load()
            script.setRunning(true)
            await store.run(try #require(store.jobs.first))
            #expect(store.anyRunning)
            #expect(store.errorMessage == nil)
            script.setRunning(false)
            await store.followRuns(every: .milliseconds(10))
            #expect(!store.anyRunning)
        }
    }

    @Test func aRunTheListShowsLateIsStillFollowed() async throws {
        let script = Script()
        try await withStore(script) { store in
            await store.load()
            script.startRunning(after: 1)
            await store.run(try #require(store.jobs.first))
            #expect(store.jobs.first?.isRunning == true)
        }
    }

    @Test func aRefusedRunSaysWhy() async throws {
        let script = Script()
        try await withStore(script) { store in
            await store.load()
            let job = try #require(store.jobs.first)
            script.answerTrigger(TestHTTPResponse(409, #"{"detail":"Job is already running"}"#))
            await store.run(job)
            #expect(store.errorMessage == "“Digest” is already running.")
            script.answerTrigger(TestHTTPResponse(503, #"{"detail":"gateway_unavailable"}"#))
            await store.run(job)
            #expect(store.errorMessage?.contains("gateway_unavailable") == true)
            #expect(!store.isRunning(job))
        }
    }

    @Test func stoppingShowsUntilTheRunEnds() async throws {
        let script = Script()
        script.setRunning(true)
        try await withStore(script) { store in
            await store.load()
            let job = try #require(store.jobs.first)
            await store.stop(job)
            #expect(store.isStopping(job))
            script.setRunning(false)
            await store.load()
            #expect(!store.isStopping(job))
        }
    }

    @Test func anEditSendsOnlyTheChangeAndKeepsTheTag() async throws {
        let script = Script()
        try await withStore(script) { store in
            await store.load()
            var draft = RoutineDraft(try #require(store.jobs.first))
            draft.name = "News"
            try await store.save(draft)
            let put = try #require(script.requests.first { $0.method == "PUT" })
            #expect(put.path == "/api/cron/jobs/j1")
            let body = try JSONDecoder().decode(JSONValue.self, from: put.body)
            #expect(body == ["updates": ["name": "[bot:sol] News"]])
        }
    }

    @Test func aRefusedSaveThrowsTheServersReason() async throws {
        let script = Script()
        script.refuseSaves()
        try await withStore(script) { store in
            var draft = RoutineDraft(deliver: "local")
            draft.prompt = "Hi"
            await #expect {
                try await store.save(draft)
            } throws: { $0.localizedDescription.contains("Invalid schedule 'soon'") }
        }
    }

    @Test func aRunOpensItsOwnProfilesChat() async throws {
        let store = RoutineStore(profile: "sol") { nil }
        let job = try #require(CronJob(json: ["id": "j1", "name": "Digest"]))
        let chat = try #require(CronRun(json: ["id": "local-1", "source": "cron"]))
        let session = try #require(store.session(for: chat, of: job))
        #expect(session.storedID == "local-1")
        #expect(session.profile == "sol")
        #expect(session.title == "Digest")
        let script = try #require(CronRun(json: ["id": "cron_output:j1:x", "source": "cron_output"]))
        #expect(store.session(for: script, of: job) == nil)
    }
}
