import ChatCore
import Foundation
import MercuryKit
import Testing

/// Issue #96: `loadOlderMessages` captured neither the begin generation nor
/// the stored id it was paging, and cleared `isLoading` unconditionally. A
/// resume that re-anchors to a continuation session (reconnect, compression)
/// while an older page is in flight then let that late page write into the
/// new session — prepending the old session's rows, inflating the paging
/// offset, overwriting `canLoadOlder` — and clear the new resume's loading
/// state. These hold the older page and release it around the new resume.
@Suite("Older page generation", .timeLimit(.minutes(1)))
@MainActor
struct OlderPageGenerationTests {
    final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var resumedStoredID = "stored-1"
        private var paths: [String] = []
        let olderPage = RequestHold()
        let continuationPage = RequestHold()
        private var holdContinuation = false

        func reanchor(holdingItsHistory hold: Bool) {
            lock.withLock {
                resumedStoredID = "stored-2"
                holdContinuation = hold
            }
        }
        var requestedPaths: [String] { lock.withLock { paths } }

        func resume() -> JSONValue {
            lock.withLock {
                [
                    "session_id": "rt-1", "stored_session_id": .string(resumedStoredID),
                    "info": ["desktop_contract": 8],
                ]
            }
        }

        func http(_ request: TestHTTPRequest) -> TestHTTPResponse {
            lock.withLock { paths.append(request.path + "?" + request.query) }
            if request.path == "/api/status" {
                return TestHTTPResponse(200, #"{"auth_required": false}"#)
            }
            // The client omits `offset` for the first (latest) page.
            let isOlderPage = request.query.contains("offset=")
            if request.path.hasPrefix("/api/sessions/stored-1/messages") {
                if !isOlderPage { return Self.page(prefix: "first", count: 100) }
                olderPage.wait()
                return Self.page(prefix: "stale older", count: 5)
            }
            if request.path.hasPrefix("/api/sessions/stored-2/messages") {
                if lock.withLock({ holdContinuation }) { continuationPage.wait() }
                return Self.page(prefix: "continuation", count: 100)
            }
            return TestHTTPResponse(200, "{}")
        }

        /// A page of `count` rows; a full page (100) means more are older.
        static func page(prefix: String, count: Int) -> TestHTTPResponse {
            let rows = (0..<count).map { index -> JSONValue in
                [
                    "id": .number(Double(prefix.hashValue & 0xFFFF) * 1000 + Double(index)),
                    "role": index.isMultiple(of: 2) ? "user" : "assistant",
                    "content": .string("\(prefix) \(index)"),
                ]
            }
            let body: JSONValue = [
                "messages": .array(rows),
                "pagination": ["limit": 100, "offset": 0, "returned": .number(Double(count))],
            ]
            let data = (try? JSONEncoder().encode(body)) ?? Data()
            return TestHTTPResponse(200, String(decoding: data, as: UTF8.self))
        }
    }

    /// Resume "stored-1" (a full first page, so older pages exist) and start
    /// an older-page fetch that the server holds.
    private func pagingChat(retry: Bool = false) async throws -> (ChatController, Script, Task<Void, Never>, () -> Void) {
        let script = Script()
        let server = try await HermesTestServer.start(
            rpc: { method, _ in
                switch method {
                case "session.resume": return script.resume()
                case "session.events.since":
                    return ["events": [], "latest_seq": 10, "truncated": false, "count": 0,
                            "epoch": "e1", "open_requests": []]
                case "session.create": return ["session_id": "rt-probe", "info": ["desktop_contract": 8]]
                default: return .object([:])
                }
            }, replayEpoch: "e1"
        ) { request in script.http(request) }
        var cleanupOnFailure: (() -> Void)? = { server.stop() }
        defer { cleanupOnFailure?() }
        let endpoint = try ServerEndpoint.parse("http://127.0.0.1:\(server.port)").endpoint
        let store = KeychainTokenStore(service: "com.mercury.tokens.tests")
        let model = AppModel(tokenStore: store)
        let cleanup = {
            script.olderPage.release()
            script.continuationPage.release()
            model.disconnect()
            server.stop()
            try? store.deleteToken(for: endpoint)
        }
        cleanupOnFailure = cleanup
        await model.connect(endpoint: endpoint, credentials: nil)
        let ready = await eventually {
            if case .ready = model.phase { return true }
            return false
        }
        try #require(ready)

        let chat = try #require(model.openChat(profile: nil))
        await chat.begin(.resume(try #require(SessionSummary(json: ["id": "stored-1"]))))
        try #require(chat.canLoadOlder)
        let loadingOlder = Task {
            if retry { await chat.retryHistory() }
            else { await chat.loadOlderMessages() }
        }
        try #require(await script.olderPage.reached.wait(), "the older page was never requested")
        cleanupOnFailure = nil
        return (chat, script, loadingOlder, cleanup)
    }

    private func texts(_ chat: ChatController) -> [String] {
        chat.store.items.compactMap { item in
            switch item {
            case .user(let message): return message.text
            case .assistant(let message): return message.text
            default: return nil
            }
        }
    }

    @Test func aSuccessfulReplayReleasesSupersededPaging() async throws {
        let (chat, script, loadingOlder, cleanup) = try await pagingChat()
        defer { cleanup() }
        try #require(chat.isLoading)
        chat.handle(event: GatewayEvent(type: "session.info", sessionID: "rt-1", payload: ["running": false], seq: 10))
        await chat.connectionBecameReady(isReconnect: true)
        script.olderPage.release()
        await loadingOlder.value

        #expect(!chat.isLoading)
        #expect(!texts(chat).contains("stale older 0"))
        #expect(script.requestedPaths.filter { $0.contains("/messages") }.count == 2)
        script.olderPage.release()
        await chat.loadOlderMessages()
        #expect(texts(chat).first == "stale older 0")
    }

    @Test(arguments: [false, true])
    func pagingDoesNotInsertTheOpeningSpinner(retry: Bool) async throws {
        let (chat, script, loadingOlder, cleanup) = try await pagingChat(retry: retry)
        defer { cleanup() }
        #expect(chat.isLoading)
        #expect(chat.loadingMessage == nil)
        script.olderPage.release()
        await loadingOlder.value
        #expect(!chat.isLoading)
        #expect(chat.loadingMessage == nil)
    }

    /// The stale page lands while the new resume is still loading its
    /// history: its cleanup must not clear the new resume's loading state.
    @Test func aStaleOlderPageLeavesTheNewResumeLoading() async throws {
        let (chat, script, loadingOlder, cleanup) = try await pagingChat()
        defer { cleanup() }

        script.reanchor(holdingItsHistory: true)
        let resuming = Task {
            await chat.begin(.resume(SessionSummary(json: ["id": "stored-1"])!))
        }
        try #require(await script.continuationPage.reached.wait(), "the continuation page was never requested")
        #expect(chat.isLoading)

        script.olderPage.release()
        await loadingOlder.value
        #expect(chat.isLoading, "the stale older page cleared the new resume's loading state")
        #expect(chat.loadingMessage == "Loading history…")

        script.continuationPage.release()
        await resuming.value
        #expect(!chat.isLoading)
        #expect(chat.loadingMessage == nil)
    }

    /// The stale page lands after the new resume has hydrated the
    /// continuation: none of it may reach the new session.
    @Test func aStaleOlderPageNeverWritesIntoTheContinuation() async throws {
        let (chat, script, loadingOlder, cleanup) = try await pagingChat()
        defer { cleanup() }

        script.reanchor(holdingItsHistory: false)
        await chat.begin(.resume(SessionSummary(json: ["id": "stored-1"])!))
        #expect(texts(chat).first == "continuation 0")

        script.olderPage.release()
        await loadingOlder.value

        #expect(!texts(chat).contains { $0.hasPrefix("stale older") }, "stale rows were prepended")
        #expect(texts(chat).count == 100)
        #expect(chat.canLoadOlder, "the stale short page cleared canLoadOlder")
        #expect(!chat.isLoading)

        // Paging continues from the continuation's own offset, not one the
        // stale page inflated.
        let before = script.requestedPaths.count
        await chat.loadOlderMessages()
        let olderRequest = script.requestedPaths.dropFirst(before)
            .first { $0.hasPrefix("/api/sessions/stored-2/messages?") }
        let query = olderRequest.flatMap { URLComponents(string: $0)?.queryItems }
        #expect(query?.contains(URLQueryItem(name: "offset", value: "100")) == true, "requested: \(olderRequest ?? "none")")
    }
}
