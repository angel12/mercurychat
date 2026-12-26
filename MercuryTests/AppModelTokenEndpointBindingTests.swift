import ChatCore
import Foundation
import MercuryKit
import Testing

/// Issue #104: a token autofilled from A's dashboard URL (or typed for A and
/// submitted) stayed in the connect form after the user edited the server to
/// B, and the next Connect sent A's token to B. Drives the connect form state
/// the way ConnectView does against two real fake servers, with synthetic
/// tokens only, and checks what B actually receives.
@Suite("AppModel token endpoint binding", .timeLimit(.minutes(1)))
@MainActor
struct AppModelTokenEndpointBindingTests {
    final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [TestHTTPRequest] = []
        func record(_ request: TestHTTPRequest) {
            lock.withLock { requests.append(request) }
        }
        var all: [TestHTTPRequest] { lock.withLock { requests } }
    }

    @Test func autofilledTokenForAIsNotSentToB() async throws {
        try await assertBNeverSeesAToken { form, aPort in
            form.setServer("http://127.0.0.1:\(aPort)/?token=synthetic-a")
        }
    }

    @Test func manuallyEnteredTokenForAIsNotSentToB() async throws {
        try await assertBNeverSeesAToken { form, aPort in
            form.setServer("127.0.0.1:\(aPort)")
            form.setToken("synthetic-a")
        }
    }

    /// Server A accepts the probe but rejects the token, so the attempt
    /// fails the way a stale dashboard token does. Server B is ungated and
    /// validates whatever token arrives — the case where a leaked token
    /// would actually be transmitted.
    private func assertBNeverSeesAToken(
        fill: (inout ConnectFormState, UInt16) -> Void
    ) async throws {
        let seenByA = Requests()
        let serverA = try await HermesTestServer.start { request in
            seenByA.record(request)
            switch request.path {
            case "/api/status": return TestHTTPResponse(200, #"{"auth_required": false}"#)
            default: return TestHTTPResponse(401)
            }
        }
        defer { serverA.stop() }
        let seenByB = Requests()
        let serverB = try await HermesTestServer.start { request in
            seenByB.record(request)
            switch request.path {
            case "/api/status": return TestHTTPResponse(200, #"{"auth_required": false}"#)
            default: return TestHTTPResponse(200)
            }
        }
        defer { serverB.stop() }

        let endpoints = try [serverA, serverB].map {
            try ServerEndpoint.parse("http://127.0.0.1:\($0.port)").endpoint
        }

        let fixture = LoginFixture(endpoints)
        defer { fixture.cleanUp() }
        let model = fixture.model
        var form = ConnectFormState()

        fill(&form, serverA.port)
        form.recordAttempt()
        await model.connect(input: form.server, token: form.connectToken)
        #expect(model.connectError != nil, "A was scripted to reject the token")
        #expect(seenByA.all.contains { $0.headers["x-hermes-session-token"] == "synthetic-a" }, "A never received its own token")

        form.setServer(form.server.replacingOccurrences(of: ":\(serverA.port)", with: ":\(serverB.port)"))
        #expect(form.tokenWasCleared)
        form.recordAttempt()
        await model.connect(input: form.server, token: form.connectToken)

        try #require(await eventually { model.phase == .ready(isReconnect: false) })
        let requests = seenByB.all
        #expect(requests.contains { $0.method == "GET" && $0.path == "/api/profiles/active" })
        #expect(requests.contains { $0.headers["upgrade"]?.lowercased() == "websocket" })
        for request in requests {
            #expect(request.headers["x-hermes-session-token"] == nil)
            let query = try #require(URLComponents(string: "?" + request.query))
            #expect(query.queryItems?.contains { $0.name == "token" } != true)
        }
    }
}
