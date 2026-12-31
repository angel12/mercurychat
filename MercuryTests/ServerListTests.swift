import Foundation
import MercuryKit
import Testing

/// The All Servers page: every saved server read with its own sign-in while
/// one stays connected, and opening a chat on another one.
@Suite("Server list", .timeLimit(.minutes(1)))
@MainActor
struct ServerListTests {
    final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var _rejects = false
        private var _seen: [TestHTTPRequest] = []
        var rejects: Bool { lock.withLock { _rejects } }
        func rejectSignIn() { lock.withLock { _rejects = true } }
        func record(_ request: TestHTTPRequest) { lock.withLock { _seen.append(request) } }
        var listReads: [TestHTTPRequest] {
            lock.withLock { _seen.filter { $0.path == "/api/profiles/sessions" } }
        }
    }

    private func hermes(_ name: String, _ script: Script = Script()) async throws -> HermesTestServer {
        try await HermesTestServer.start { request in
            script.record(request)
            switch request.path {
            case "/api/status": return TestHTTPResponse(200, #"{"auth_required": false}"#)
            case _ where script.rejects: return TestHTTPResponse(401)
            case "/api/profiles":
                return TestHTTPResponse(200, #"{"profiles": [{"name": "default", "is_default": true}, {"name": "sol"}]}"#)
            case "/api/profiles/sessions":
                return TestHTTPResponse(
                    200, #"{"sessions": [{"id": "\#(name)-1", "title": "Chat on \#(name)", "profile": "sol"}]}"#)
            default: return TestHTTPResponse(200)
            }
        }
    }

    private func endpoint(_ server: HermesTestServer) throws -> ServerEndpoint {
        try ServerEndpoint.parse("http://127.0.0.1:\(server.port)").endpoint
    }

    /// Both servers saved, the second connected.
    private func connectBoth(_ model: AppModel, _ first: ServerEndpoint, _ second: ServerEndpoint) async throws {
        for endpoint in [first, second] {
            await model.connect(endpoint: endpoint, credentials: .sessionToken("tok-\(endpoint.key)"))
            try #require(await eventually {
                !model.profiles.isEmpty && model.savedServers.contains { $0.urlString == endpoint.key }
            })
        }
    }

    private func titles(_ row: ServerList.Row?) -> [String?]? {
        guard case .ready(let chats)? = row?.status else { return nil }
        return chats.map(\.title)
    }

    @Test func listsEveryServerWithItsOwnSignInAndStaysConnected() async throws {
        let script = Script()
        let one = try await hermes("one", script), two = try await hermes("two")
        defer { one.stop(); two.stop() }
        let (first, second) = (try endpoint(one), try endpoint(two))
        let fixture = LoginFixture([first, second])
        defer { fixture.cleanUp() }
        try await connectBoth(fixture.model, first, second)
        let before = script.listReads.count

        let list = ServerList()
        await list.refresh(fixture.model)

        #expect(list.rows.map(\.id) == [second.key, first.key])  // the connected one first
        #expect(titles(list.rows.first) == ["Chat on two"])
        #expect(titles(list.rows.last) == ["Chat on one"])
        #expect(fixture.model.endpoint == second)
        let read = try #require(script.listReads.dropFirst(before).first)
        #expect(read.headers["x-hermes-session-token"] == "tok-\(first.key)")
        #expect(read.query.contains("limit=\(ServerList.chatsShown)"))
    }

    /// A server that needs no sign-in is never saved, but it's still listed
    /// while it's the connected one.
    @Test func listsTheConnectedServerEvenWhenItIsNotSaved() async throws {
        let open = try await hermes("open")
        defer { open.stop() }
        let connected = try endpoint(open)
        let fixture = LoginFixture([connected])
        defer { fixture.cleanUp() }
        await fixture.model.connect(endpoint: connected, credentials: nil)
        try #require(await eventually { !fixture.model.profiles.isEmpty })
        try #require(fixture.model.savedServers.isEmpty)

        let list = ServerList()
        await list.refresh(fixture.model)

        #expect(list.rows.map(\.id) == [connected.key])
        #expect(titles(list.rows.first) == ["Chat on open"])
    }

    @Test func aServerThatIsDownOrSignedOutDoesNotHideTheRest() async throws {
        let script = Script()
        let one = try await hermes("one", script), two = try await hermes("two")
        defer { one.stop(); two.stop() }
        let (first, second) = (try endpoint(one), try endpoint(two))
        let fixture = LoginFixture([first, second])
        defer { fixture.cleanUp() }
        try await connectBoth(fixture.model, first, second)
        let list = ServerList()

        script.rejectSignIn()
        await list.refresh(fixture.model)
        #expect(list.rows.last?.status == .signInNeeded)
        #expect(titles(list.rows.first) == ["Chat on two"])

        // Stopping isn't instant: the listener can still answer for a moment.
        one.stop()
        let deadline = ContinuousClock.now + .seconds(10)
        repeat {
            await list.refresh(fixture.model)
        } while list.rows.last?.status == .signInNeeded && ContinuousClock.now < deadline
        guard case .unreachable? = list.rows.last?.status else {
            Issue.record("expected unreachable, got \(String(describing: list.rows.last?.status))")
            return
        }
        #expect(titles(list.rows.first) == ["Chat on two"])
    }

    @Test func removingAServerForgetsItAndOnlyTheConnectedOneDisconnects() async throws {
        let one = try await hermes("one"), two = try await hermes("two")
        defer { one.stop(); two.stop() }
        let (first, second) = (try endpoint(one), try endpoint(two))
        let fixture = LoginFixture([first, second])
        defer { fixture.cleanUp() }
        let model = fixture.model
        try await connectBoth(model, first, second)

        model.removeServer(serverKey: first.key)
        #expect(model.savedEndpoints.map(\.key) == [second.key])
        #expect(model.savedCredentials(for: first) == nil)
        #expect(model.endpoint == second)

        model.removeServer(serverKey: second.key)
        #expect(model.savedEndpoints.isEmpty)
        #expect(!model.isConnected)
    }

    /// The list may be renewing a server's sign-in when it's removed.
    @Test func aRemovedServersSignInDoesNotComeBack() async throws {
        let refreshing = TestLatch(), answered = TestLatch()
        let server = try await HermesTestServer.start { request in
            switch request.path {
            case "/auth/native/refresh":
                refreshing.signal()
                while !answered.isSet { Thread.sleep(forTimeInterval: 0.01) }
                return TestHTTPResponse(200, #"{"access_token": "new", "refresh_token": "new"}"#)
            case "/api/profiles/sessions" where request.headers["authorization"] != "Bearer new":
                return TestHTTPResponse(401)
            default: return TestHTTPResponse(200, #"{"sessions": []}"#)
            }
        }
        defer { answered.signal(); server.stop() }
        let endpoint = try endpoint(server)
        let fixture = LoginFixture([endpoint])
        defer { fixture.cleanUp() }
        let model = fixture.model
        try fixture.save(
            .password(PasswordSession(provider: "nous", username: "u", accessToken: "old", refreshToken: "old")),
            for: endpoint)

        let read = Task { await model.latestChats(on: endpoint, limit: 5) }
        #expect(await refreshing.wait())
        model.forgetServer(.init(urlString: endpoint.key))
        answered.signal()
        #expect(await read.value == .ready([]))
        #expect(model.savedCredentials(for: endpoint) == nil)
    }

    @Test func showsOnlyTheLatestChatsHoweverManyArePinned() async throws {
        let server = try await HermesTestServer.start { request in
            let rows = (1...7).map { #"{"id": "c\#($0)", "profile": "default", "last_active": \#($0 * 100)}"# }
            return TestHTTPResponse(200, #"{"sessions": [\#(rows.joined(separator: ","))]}"#)
        }
        defer { server.stop() }
        let endpoint = try endpoint(server)
        let fixture = LoginFixture([endpoint])
        defer { fixture.cleanUp() }
        try fixture.save(.sessionToken("t"), for: endpoint)
        guard case .ready(let chats) = await fixture.model.latestChats(on: endpoint, limit: 5) else {
            Issue.record("not read")
            return
        }
        #expect(chats.map(\.storedID) == ["c7", "c6", "c5", "c4", "c3"])
    }

    @Test func aServersNameReplacesItsAddressAndSurvivesReconnecting() async throws {
        let one = try await hermes("one"), two = try await hermes("two")
        defer { one.stop(); two.stop() }
        let (first, second) = (try endpoint(one), try endpoint(two))
        let fixture = LoginFixture([first, second])
        defer { fixture.cleanUp() }
        let model = fixture.model
        try await connectBoth(model, first, second)
        #expect(model.serverName(first) == first.displayName)

        model.renameServer(serverKey: first.key, to: "  Mac mini \n")
        #expect(model.serverName(first) == "Mac mini")
        #expect(model.serverName(second) == second.displayName)
        await model.connect(endpoint: first, credentials: .sessionToken("again"))
        try #require(await eventually { model.savedCredentials(for: first) == .sessionToken("again") })
        #expect(model.serverName(first) == "Mac mini")
        let data = try #require(fixture.defaults.data(forKey: "savedServers"))
        #expect(try JSONDecoder().decode([AppModel.SavedServer].self, from: data) == model.savedServers)

        model.renameServer(serverKey: first.key, to: " ")
        #expect(model.serverName(first) == first.displayName)
    }

    /// Servers saved before names existed still load.
    @Test func aServerSavedWithoutANameStillLoads() throws {
        let saved = try JSONDecoder().decode(
            [AppModel.SavedServer].self, from: Data(#"[{"urlString": "http://127.0.0.1:9119"}]"#.utf8))
        #expect(saved == [.init(urlString: "http://127.0.0.1:9119")])
    }

    /// Nothing may go to a server over plain HTTP before the user agrees.
    @Test func aPlaintextServerIsNotContacted() async throws {
        let endpoint = try ServerEndpoint.parse("http://192.0.2.1:9119").endpoint
        let fixture = LoginFixture([endpoint])
        defer { fixture.cleanUp() }
        #expect(await fixture.model.latestChats(on: endpoint, limit: 5) == .signInNeeded)
        try KeychainTokenStore(service: "com.mercury.tokens.tests").setCredentials(.sessionToken("t"), for: endpoint)
        defer { try? KeychainTokenStore(service: "com.mercury.tokens.tests").deleteToken(for: endpoint) }
        #expect(await PushRoutingTests.model().latestChats(on: endpoint, limit: 5) == .unencrypted)
    }

    @Test func aChatOnAnotherServerOpensInTheWindowThatAsked() async throws {
        let one = try await hermes("one"), two = try await hermes("two")
        defer { one.stop(); two.stop() }
        let (first, second) = (try endpoint(one), try endpoint(two))
        let fixture = LoginFixture([first, second])
        defer { fixture.cleanUp() }
        let model = fixture.model
        let other = WindowNavigation(), asked = WindowNavigation()
        model.register(other)
        model.register(asked)
        try await connectBoth(model, first, second)
        let list = ServerList()
        await list.refresh(model)
        guard case .ready(let chats)? = list.rows.last?.status, let chat = chats.first else {
            Issue.record("no chat to open")
            return
        }

        await model.open(chat, on: first.key, in: asked)

        #expect(await eventually {
            if case .session(let session)? = asked.route { return session.storedID == "one-1" && session.profile == "sol" }
            return false
        })
        #expect(other.route == nil)
        #expect(model.endpoint == first)
        #expect(model.selectedProfile == "sol")
    }

    @Test func switchingAsksBeforeLosingWorkAndKeepsTheDefaultProfile() async throws {
        let one = try await hermes("one"), two = try await hermes("two")
        defer { one.stop(); two.stop() }
        let (first, second) = (try endpoint(one), try endpoint(two))
        let fixture = LoginFixture([first, second])
        defer { fixture.cleanUp() }
        let model = fixture.model
        let window = WindowNavigation()
        model.register(window)
        try await connectBoth(model, first, second)
        let chat = try #require(model.openChat(profile: "default"))
        chat.composerText = "draft"

        await model.switchTo(serverKey: first.key, in: window)
        let pending = try #require(model.pendingPushSwitch)
        #expect(!pending.fromNotification)
        #expect(model.endpoint == second)

        model.confirmPushSwitch(pending)
        #expect(await eventually { model.endpoint == first && model.selectedProfile == "default" })
        #expect(window.route == nil)
    }
}
