import Foundation
import MercuryKit
import Security
import Testing

/// Adopting the shared MercuryKit (#27, Phase 2.5 M1). Its Keychain store
/// throws where the embedded kit returned `false`, and takes the service
/// name from the app. These pin the two things the swap must not change:
/// the service existing sign-ins live under, and the "couldn't save" notice
/// on a failed write. The fakes replace only the SecItem writes, so nothing
/// here touches a real Keychain item.
@Suite("AppModel Keychain adoption", .timeLimit(.minutes(1)))
@MainActor
struct AppModelKeychainAdoptionTests {
    /// Every saved sign-in predates the rename to Mercury Chat and lives
    /// under this service. A new string would strand all of them.
    @Test func keychainServiceIsUnchanged() {
        #expect(AppModel.keychainService == "com.mercury.tokens")
    }

    /// The first `failures` writes fail with `errSecIO`; later ones
    /// succeed.
    private final class WriteBudget: @unchecked Sendable {
        private let lock = NSLock()
        private var attempts = 0
        var count: Int { lock.withLock { attempts } }
        private var remainingFailures: Int
        init(failures: Int) { remainingFailures = failures }
        func add() -> OSStatus {
            lock.withLock {
                attempts += 1
                guard remainingFailures > 0 else { return errSecSuccess }
                remainingFailures -= 1
                return errSecIO
            }
        }
    }

    private func calls(_ budget: WriteBudget) -> KeychainCalls {
        KeychainCalls(
            // No existing item, so every save takes the add path.
            update: { _, _ in errSecItemNotFound },
            add: { _ in budget.add() },
            delete: { _ in errSecSuccess })
    }

    private func tokenServer() async throws -> HermesTestServer {
        try await HermesTestServer.start { request in
            switch request.path {
            case "/api/status": return TestHTTPResponse(200, #"{"auth_required": false}"#)
            default: return TestHTTPResponse(200, "{}")
            }
        }
    }

    /// The ready-time save of a new server's credentials. A session-token
    /// connect never rotates, so this is the only write.
    @Test(arguments: [(1, true), (0, false)])
    func aFailedSaveAtReadyShowsTheNotice(failures: Int, expectNotice: Bool) async throws {
        let server = try await tokenServer()
        defer { server.stop() }
        let endpoint = try ServerEndpoint.parse("http://127.0.0.1:\(server.port)").endpoint

        let budget = WriteBudget(failures: failures)
        let fixture = LoginFixture([endpoint], calls: calls(budget))
        defer { fixture.cleanUp() }
        let model = fixture.model
        await model.connect(endpoint: endpoint, credentials: .sessionToken("tok"))

        let ready = await eventually { model.phase == .ready(isReconnect: false) }
        try #require(ready, "connection never reached ready: \(model.phase)")
        // The phase is published before the ready-time save runs (it
        // awaits the authenticator first), so wait for the save itself:
        // it adds the server to this model's list right after the write
        // and the notice.
        let saved = await eventually {
            model.savedServers.contains { $0.urlString == endpoint.key }
        }
        try #require(saved, "the ready-time save never ran")
        #expect(budget.count == 1)
        #expect((model.keychainNotice != nil) == expectNotice)
    }

    /// A token rotation during the connect probe. Only the first write (the
    /// rotation) fails; the later ready-time save succeeds, so the notice can
    /// only come from the rotation path.
    @Test func aFailedSaveOfRotatedTokensShowsTheNotice() async throws {
        let ticket = RequestHold()
        let server = try await HermesTestServer.start { request in
            switch (request.method, request.path) {
            case ("GET", "/api/status"):
                return TestHTTPResponse(200, #"{"auth_required": true}"#)
            case ("GET", "/api/profiles/active"):
                return request.headers["authorization"] == "Bearer fresh-at"
                    ? TestHTTPResponse(200, "{}") : TestHTTPResponse(401)
            case ("POST", "/auth/native/refresh"):
                return TestHTTPResponse(
                    200, #"{"access_token": "fresh-at", "refresh_token": "fresh-rt", "expires_at": 99}"#)
            case ("POST", "/api/auth/ws-ticket"):
                ticket.wait()
                return TestHTTPResponse(200, #"{"ticket": "tik-1"}"#)
            default:
                return TestHTTPResponse(404)
            }
        }
        defer { server.stop() }
        defer { ticket.release() }
        let endpoint = try ServerEndpoint.parse("http://127.0.0.1:\(server.port)").endpoint

        let budget = WriteBudget(failures: 1)
        let fixture = LoginFixture([endpoint], calls: calls(budget))
        defer { fixture.cleanUp() }
        let model = fixture.model
        await model.connect(
            endpoint: endpoint,
            credentials: .password(
                PasswordSession(
                    provider: "nous", username: "spencer",
                    accessToken: "stale-at", refreshToken: "stale-rt", expiresAt: 0)))

        try #require(await ticket.reached.wait())
        try #require(budget.count == 1)
        #expect(model.savedServers.isEmpty)
        try #require(await eventually(within: 5) { model.keychainNotice != nil })
        ticket.release()
        try #require(await eventually { model.savedServers.contains { $0.urlString == endpoint.key } })
        #expect(model.phase == .ready(isReconnect: false))
        #expect(budget.count == 2)
        #expect(model.keychainNotice != nil)
    }
}
