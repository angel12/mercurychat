import Foundation
import MercuryKit
import Testing

/// Issue #37: opening the app with a lapsed access token silently refreshes
/// during the connect probe — rotating BOTH tokens server-side — but the
/// ready-time persist then wrote the PRE-rotation pair back to the keychain.
/// The next launch replayed the dead refresh token; Nous reuse-detection
/// revokes the whole session on replay, forcing a fresh browser sign-in
/// almost every launch.
@Suite("AppModel credential persistence", .timeLimit(.minutes(1)))
@MainActor
struct AppModelCredentialPersistenceTests {
    private final class RefreshCount: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func increment() -> Int {
            lock.withLock {
                count += 1
                return count
            }
        }
    }

    @Test func readyPersistsRotatedTokensNotTheStalePair() async throws {
        // A gated server where the stored access token has lapsed: validation
        // 401s, the refresh rotates to a fresh pair, and everything after
        // authenticates only with the fresh access token.
        let refreshes = RefreshCount()
        let server = try await HermesTestServer.start { request in
            switch (request.method, request.path) {
            case ("GET", "/api/status"):
                return TestHTTPResponse(200, #"{"auth_required": true}"#)
            case ("GET", "/api/profiles/active"):
                guard request.headers["authorization"] == "Bearer fresh-at" else {
                    return TestHTTPResponse(401)
                }
                return TestHTTPResponse(200, "{}")
            case ("POST", "/auth/native/refresh"):
                let body = try? JSONDecoder().decode(JSONValue.self, from: request.body)
                guard refreshes.increment() == 1, body?["refresh_token"]?.stringValue == "stale-rt" else {
                    // A replayed (already-rotated) refresh token is exactly
                    // the Nous failure mode — reject it like the portal does.
                    return TestHTTPResponse(401)
                }
                return TestHTTPResponse(
                    200,
                    #"{"access_token": "fresh-at", "refresh_token": "fresh-rt", "expires_at": 99}"#
                )
            case ("POST", "/api/auth/ws-ticket"):
                guard request.headers["authorization"] == "Bearer fresh-at" else {
                    return TestHTTPResponse(401)
                }
                return TestHTTPResponse(200, #"{"ticket": "tik-1"}"#)
            default:
                return TestHTTPResponse(404)
            }
        }
        defer { server.stop() }

        let endpoint = try ServerEndpoint.parse("http://127.0.0.1:\(server.port)").endpoint
        let fixture = LoginFixture([endpoint])
        defer { fixture.cleanUp() }
        let model = fixture.model
        await model.connect(
            endpoint: endpoint,
            credentials: .password(
                PasswordSession(
                    provider: "nous", username: "spencer",
                    accessToken: "stale-at", refreshToken: "stale-rt", expiresAt: 0)))

        let becameReady = await eventually { model.phase == .ready(isReconnect: false) }
        try #require(becameReady, "connection never reached ready: \(model.phase)")
        // The phase is published before the ready-time save runs (it awaits
        // the authenticator's live credentials first), so wait for the save
        // itself: it adds the server to this model's list right after the
        // Keychain write.
        let persisted = await eventually {
            model.savedServers.contains { $0.urlString == endpoint.key }
        }
        try #require(persisted, "the ready-time save never ran")

        #expect(fixture.defaults.string(forKey: "lastServer") == endpoint.key)
        let data = try #require(fixture.defaults.data(forKey: "savedServers"))
        let servers = try JSONDecoder().decode([AppModel.SavedServer].self, from: data)
        #expect(servers == model.savedServers)

        // Reuse the exact endpoint while the first fixture is still alive.
        let other = LoginFixture([endpoint])
        defer { other.cleanUp() }
        #expect(other.model.savedServers.isEmpty)
        #expect(other.defaults.string(forKey: "lastServer") == nil)
        #expect(other.model.savedCredentials(for: endpoint) == nil)

        // Persisting the stale pair strands next launch on a burned refresh token.
        guard case .password(let saved)? = model.savedCredentials(for: endpoint) else {
            Issue.record("no password credentials were persisted")
            return
        }
        #expect(refreshes.value == 1)
        #expect(saved.accessToken == "fresh-at")
        #expect(saved.refreshToken == "fresh-rt")
    }

    private final class Logouts: @unchecked Sendable {
        private let lock = NSLock()
        private var bodies: [JSONValue] = []
        var all: [JSONValue] { lock.withLock { bodies } }
        func record(_ body: Data) {
            guard let json = try? JSONDecoder().decode(JSONValue.self, from: body) else { return }
            lock.withLock { bodies.append(json) }
        }
    }

    /// Forgetting a server also ends its sign-in there (hermes v1.1.0+).
    @Test func forgettingAServerEndsItsSignIn() async throws {
        let logouts = Logouts()
        let server = try await HermesTestServer.start { request in
            switch (request.method, request.path) {
            case ("GET", "/api/status"):
                return TestHTTPResponse(200, #"{"auth_required": true}"#)
            case ("POST", "/api/auth/ws-ticket"):
                return TestHTTPResponse(200, #"{"ticket": "tik-1"}"#)
            case ("POST", "/auth/native/logout"):
                logouts.record(request.body)
                return TestHTTPResponse(200, #"{"revoked": true}"#)
            default:
                return TestHTTPResponse(200, "{}")
            }
        }
        defer { server.stop() }
        let endpoint = try ServerEndpoint.parse("http://127.0.0.1:\(server.port)").endpoint
        let fixture = LoginFixture([endpoint])
        defer { fixture.cleanUp() }
        let model = fixture.model
        await model.connect(
            endpoint: endpoint,
            credentials: .password(PasswordSession(
                provider: "nous", username: "u", accessToken: "at", refreshToken: "rt", loginID: "native:1")))
        #expect(await eventually { model.savedServers.contains { $0.urlString == endpoint.key } })

        model.forgetServer(try #require(model.savedServers.first))

        #expect(model.savedCredentials(for: endpoint) == nil)
        #expect(await eventually { !logouts.all.isEmpty })
        #expect(logouts.all == [["login_id": "native:1", "token": "rt", "access_token": "at"]])
    }
}

/// Each suspended test owns its defaults, token service and push state.
/// Reusing a loopback port cannot expose a different test's credentials.
@MainActor
struct LoginFixture {
    let model: AppModel
    private let suite: String
    let defaults: UserDefaults
    private let store: KeychainTokenStore
    private let endpoints: [ServerEndpoint]

    init(_ endpoints: [ServerEndpoint], calls: KeychainCalls = .live) {
        let suite = "com.mercury.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let store = KeychainTokenStore(service: suite, calls: calls)
        let keychain = InMemoryPushKeychain()
        let push = PushCoordinator(
            pairing: PushPairing(
                store: PushPairingStore(service: suite, calls: keychain.calls, read: keychain.read),
                bundleID: "com.spencermcguire.mercurychat", environment: .sandbox),
            system: FakePushSystem(), settingsStore: PushSettingsStore(defaults: defaults))
        self.suite = suite
        self.defaults = defaults
        self.store = store
        self.endpoints = endpoints
        model = AppModel(tokenStore: store, push: push, defaults: defaults)
    }

    /// A sign-in saved by an earlier run.
    func save(_ credentials: ServerCredentials, for endpoint: ServerEndpoint) throws {
        try store.setCredentials(credentials, for: endpoint)
    }

    func cleanUp() {
        model.disconnect()
        for endpoint in endpoints { try? store.deleteToken(for: endpoint) }
        defaults.removePersistentDomain(forName: suite)
    }
}
