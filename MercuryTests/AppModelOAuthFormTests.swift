import Foundation
import MercuryKit
import Testing

/// Issue #108: the OAuth browser sign-in form (`pendingOAuthLogin`) belongs to
/// the server that presented it. Recent servers stay tappable while it shows,
/// and a connect to another server must drop it — otherwise A's form sits
/// next to B's error (the form names only the provider, not the host), or
/// hides while B is connected and resurfaces on the next disconnect.
@Suite("AppModel OAuth form replacement", .timeLimit(.minutes(1)))
@MainActor
struct AppModelOAuthFormTests {
    /// A gated, OAuth-only server that advertises the native PKCE flow.
    private static func startOAuthOnlyServer() async throws -> HermesTestServer {
        try await HermesTestServer.start { request in
            switch (request.method, request.path) {
            case ("GET", "/api/status"):
                return TestHTTPResponse(
                    200, #"{"auth_required": true, "auth_flows": ["cookie", "native_pkce"]}"#)
            case ("GET", "/api/auth/providers"):
                return TestHTTPResponse(
                    200,
                    #"{"providers": [{"name": "github", "display_name": "GitHub", "supports_password": false}]}"#
                )
            default:
                return TestHTTPResponse(401)
            }
        }
    }

    @Test(arguments: [false, true])
    func abandonedBrowserStartCannotOpenOrReportAnError(replace: Bool) async throws {
        let server = try await Self.startOAuthOnlyServer()
        defer { server.stop() }
        let endpoint = try ServerEndpoint.parse("http://127.0.0.1:\(server.port)").endpoint
        let fixture = LoginFixture([endpoint])
        defer { fixture.cleanUp() }
        let model = fixture.model
        await model.connect(input: "127.0.0.1:\(server.port)", token: nil)
        try #require(model.pendingOAuthLogin != nil)
        var opened: [String] = []
        let first = try #require(model.signInWithBrowser { _ in opened.append("first") })
        if replace {
            let second = try #require(model.signInWithBrowser { _ in opened.append("second") })
            try #require(await eventually(within: 5) { !opened.isEmpty })
            model.cancelPasswordLogin()
            await second.value
        } else {
            model.cancelPasswordLogin()
        }
        await first.value
        #expect(opened == (replace ? ["second"] : []))
        #expect(model.connectError == nil)
        #expect(model.pendingOAuthLogin == nil)
    }

    @Test func aFailedConnectToAnotherServerDropsTheOAuthForm() async throws {
        let serverA = try await Self.startOAuthOnlyServer()
        defer { serverA.stop() }
        let serverB = try await HermesTestServer.start { request in
            switch (request.method, request.path) {
            case ("GET", "/api/status"):
                return TestHTTPResponse(500)
            default:
                return TestHTTPResponse(404)
            }
        }
        defer { serverB.stop() }

        let endpointA = try ServerEndpoint.parse("http://127.0.0.1:\(serverA.port)").endpoint
        let endpointB = try ServerEndpoint.parse("http://127.0.0.1:\(serverB.port)").endpoint

        let fixture = LoginFixture([endpointA, endpointB])
        defer { fixture.cleanUp() }
        let model = fixture.model

        await model.connect(endpoint: endpointA, credentials: nil)
        #expect(model.pendingOAuthLogin?.endpoint == endpointA, "A never offered OAuth sign-in")
        #expect(model.pendingOAuthLogin?.providerName == "github")

        // The user taps B under Recent servers instead; B fails.
        await model.connect(endpoint: endpointB, credentials: .sessionToken("synthetic-b"))
        #expect(model.connectError != nil, "B's failure never surfaced")
        #expect(model.pendingOAuthLogin == nil, "A's OAuth form stayed next to B's error")
    }

    @Test func anOAuthFormDoesNotResurfaceAfterAnotherServerConnects() async throws {
        let serverA = try await Self.startOAuthOnlyServer()
        defer { serverA.stop() }
        let serverB = try await HermesTestServer.start { request in
            switch (request.method, request.path) {
            case ("GET", "/api/status"):
                return TestHTTPResponse(200, #"{"auth_required": false}"#)
            default:
                return TestHTTPResponse(200, "{}")
            }
        }
        defer { serverB.stop() }

        let endpointA = try ServerEndpoint.parse("http://127.0.0.1:\(serverA.port)").endpoint
        let endpointB = try ServerEndpoint.parse("http://127.0.0.1:\(serverB.port)").endpoint

        let fixture = LoginFixture([endpointA, endpointB])
        defer { fixture.cleanUp() }
        let model = fixture.model

        await model.connect(endpoint: endpointA, credentials: nil)
        #expect(model.pendingOAuthLogin?.endpoint == endpointA, "A never offered OAuth sign-in")

        await model.connect(endpoint: endpointB, credentials: .sessionToken("synthetic-b"))
        let readyOnB = await eventually { model.phase == .ready(isReconnect: false) }
        try #require(readyOnB, "B never reached ready (phase: \(model.phase))")

        // Leaving B returns to the connect screen: A's form must not be
        // waiting there.
        model.disconnect()
        #expect(model.pendingOAuthLogin == nil, "A's OAuth form came back after leaving B")
    }

    /// The flip side: auth expiry on the current OAuth-only server presents
    /// the browser sign-in and THEN disconnects (#50), so the reset must stay
    /// in connect() — clearing in disconnect() would strand the user.
    @Test func authExpiryOnAnOAuthServerKeepsTheBrowserSignIn() async throws {
        let expiry = GatedExpiry()
        let server = try await HermesTestServer.start { request in
            switch (request.method, request.path) {
            case ("GET", "/api/status"):
                return TestHTTPResponse(
                    200, #"{"auth_required": true, "auth_flows": ["cookie", "native_pkce"]}"#)
            case ("GET", "/api/profiles/active"):
                return TestHTTPResponse(200, "{}")
            case ("GET", "/api/auth/providers"):
                return TestHTTPResponse(
                    200,
                    #"{"providers": [{"name": "github", "display_name": "GitHub", "supports_password": false}]}"#
                )
            default:
                return expiry.respond(to: request)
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
                    provider: "github", username: "",
                    accessToken: "dead-at", refreshToken: "dead-rt", expiresAt: 0)))

        let presented = await eventually { model.pendingOAuthLogin != nil }
        expiry.verify()
        #expect(presented, "browser sign-in was never re-presented (phase: \(model.phase))")
        #expect(model.pendingOAuthLogin?.endpoint == endpoint)
        #expect(model.connection == nil)
    }
}
