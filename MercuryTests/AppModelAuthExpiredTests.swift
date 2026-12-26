import Foundation
import MercuryKit
import Testing

/// Issue #50: when the gateway gives up with `.authExpired` the pump forks on
/// `serverStatus?.authRequired` — a gated server re-presents sign-in, a token
/// server asks for a fresh dashboard URL — and both must present BEFORE the
/// `disconnect()` that follows, because disconnect cancels the very pump task
/// running this branch. Present after, and the user is dropped to a bare
/// disconnected screen with no way back in.
///
/// A refused upgrade and a refused refresh both end the redial loop.
@Suite("AppModel auth expiry", .timeLimit(.minutes(1)))
@MainActor
struct AppModelAuthExpiredTests {
    @Test(arguments: [false, true])
    func aGatedServerRepresentsSignIn(refuseTicket: Bool) async throws {
        let expiry = GatedExpiry(refuseTicket: refuseTicket)
        let server = try await HermesTestServer.start { request in
            switch (request.method, request.path) {
            case ("GET", "/api/status"):
                return TestHTTPResponse(200, #"{"auth_required": true}"#)
            case ("GET", "/api/profiles/active"):
                return TestHTTPResponse(200, "{}")
            case ("GET", "/api/auth/providers"):
                return TestHTTPResponse(
                    200,
                    #"{"providers": [{"name": "basic", "display_name": "Password", "supports_password": true}]}"#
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
                    provider: "basic", username: "spencer",
                    accessToken: "dead-at", refreshToken: "dead-rt", expiresAt: 0)))

        let presented = await eventually { model.pendingPasswordLogin != nil }
        expiry.verify()
        #expect(presented, "gated sign-in was never re-presented (phase: \(model.phase))")
        #expect(model.pendingPasswordLogin?.providerName == "basic")
        #expect(model.connectError == HermesError.sessionExpired.errorDescription)
        // Presented first, then torn down — not the other way round.
        #expect(model.connection == nil)
    }

    @Test func aTokenServerAsksForAFreshDashboardURL() async throws {
        let upgrade = TestLatch()
        let server = try await HermesTestServer.start { request in
            switch (request.method, request.path) {
            case ("GET", "/api/status"):
                return TestHTTPResponse(200, #"{"auth_required": false}"#)
            case ("GET", "/api/profiles/active"):
                return TestHTTPResponse(200, "{}")
            default:
                guard request.headers["upgrade"]?.lowercased() == "websocket" else {
                    return TestHTTPResponse(404)
                }
                upgrade.signal()
                return TestHTTPResponse(401)
            }
        }
        defer { server.stop() }

        let endpoint = try ServerEndpoint.parse("http://127.0.0.1:\(server.port)").endpoint

        let fixture = LoginFixture([endpoint])
        defer { fixture.cleanUp() }
        let model = fixture.model
        await model.connect(endpoint: endpoint, credentials: .sessionToken("dead-token"))

        let surfaced = await eventually { model.connectError != nil }
        #expect(upgrade.isSet)
        #expect(surfaced, "no error ever surfaced (phase: \(model.phase))")
        // An ephemeral token that died with a backend restart: there is no
        // sign-in form to show, so the banner must say where a fresh one
        // comes from rather than offering a password box.
        #expect(model.connectError == HermesError.unauthorized.errorDescription)
        #expect(model.pendingPasswordLogin == nil)
        #expect(model.connection == nil)
    }
}

/// These failures have the same UI. Witness the request that actually failed.
struct GatedExpiry: Sendable {
    var refuseTicket = false
    let ticket = TestLatch()
    let refresh = TestLatch()
    let upgrade = TestLatch()

    func respond(to request: TestHTTPRequest) -> TestHTTPResponse {
        switch (request.method, request.path) {
        case ("POST", "/api/auth/ws-ticket"):
            ticket.signal()
            return refuseTicket ? TestHTTPResponse(401) : TestHTTPResponse(200, #"{"ticket":"expiry-ticket"}"#)
        case ("POST", "/auth/native/refresh"):
            refresh.signal()
            return TestHTTPResponse(401)
        default:
            guard request.headers["upgrade"]?.lowercased() == "websocket" else {
                return TestHTTPResponse(404)
            }
            if request.query.split(separator: "&").contains("ticket=expiry-ticket") {
                upgrade.signal()
            }
            return TestHTTPResponse(401)
        }
    }

    func verify() {
        #expect(ticket.isSet)
        #expect(refresh.isSet == refuseTicket)
        #expect(upgrade.isSet == !refuseTicket)
    }
}
