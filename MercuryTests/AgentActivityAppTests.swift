import ChatCore
import Foundation
import MercuryKit
import Testing

/// AppModel, a chat and Mercury Push behind the Live Activity coordinator.
@Suite("Agent Live Activity in the app", .timeLimit(.minutes(1)))
@MainActor
struct AgentActivityAppTests {
    @MainActor final class Harness {
        let backend = FakePushBackend()
        let server: HermesTestServer
        let model: AppModel
        let endpoint: ServerEndpoint
        let clock = FakeAgentActivityClock()
        let system = FakeAgentActivitySystem()
        let tokens = KeychainTokenStore(service: "com.mercury.tokens.tests")
        var chat: ChatController!

        init(liveActivities: Bool = true, submitStatus: String = "streaming") async throws {
            let backend = backend
            backend.supportsLiveActivities = liveActivities
            server = try await HermesTestServer.start(rpc: { method, _ in
                switch method {
                case "session.create": ["session_id": "rt-1", "stored_session_id": "stored-1"]
                case "prompt.submit": ["status": .string(submitStatus), "admission_id": "a1"]
                default: .object([:])
                }
            }) { request in
                if let response = backend.handle(request) { return response }
                switch request.path {
                case "/api/status": return TestHTTPResponse(200, #"{"auth_required": false}"#)
                case "/api/profiles":
                    return TestHTTPResponse(200, #"{"profiles": [{"name": "default", "is_default": true}]}"#)
                default: return TestHTTPResponse(200, #"{"messages": []}"#)
                }
            }
            endpoint = try ServerEndpoint.parse("http://127.0.0.1:\(server.port)").endpoint
            let defaults = UserDefaults(suiteName: "agent-app-\(UUID().uuidString)")!
            let keychain = InMemoryPushKeychain()
            let pushSystem = FakePushSystem()
            let push = PushCoordinator(
                pairing: PushPairing(
                    relay: PushRelayClient(baseURL: URL(string: "http://127.0.0.1:\(server.port)")!),
                    store: PushPairingStore(service: "com.mercury.push.tests", calls: keychain.calls, read: keychain.read),
                    bundleID: "com.spencermcguire.mercurychat", environment: .sandbox),
                system: pushSystem, settingsStore: PushSettingsStore(defaults: defaults),
                tokenTimeout: .seconds(30))
            pushSystem.onRegister = { [weak push] in
                Task { await push?.didRegister(deviceToken: Data(repeating: 0xab, count: 32)) }
            }
            model = AppModel(tokenStore: tokens, push: push, defaults: defaults)
            model.agentActivities = AgentLiveActivityCoordinator(system: system, clock: clock, defaults: defaults)
            await model.autoConnectOnLaunch(lastServer: nil)
            await model.connect(endpoint: endpoint, credentials: .sessionToken("tok"))
            let model = model
            let isUp = await eventually {
                if case .ready = model.phase { return !model.profiles.isEmpty }
                return false
            }
            try #require(isUp)
            await push.enable(server: model.connection!.rest, profiles: ["default"])
            chat = try #require(model.openChat(profile: "default"))
            await chat.begin(.create(cwd: nil, title: nil))
            try #require(chat.storedID == "stored-1")
        }

        func event(_ type: String, _ payload: JSONValue = [:]) {
            chat.handle(event: GatewayEvent(type: type, sessionID: "rt-1", payload: payload))
        }

        /// Sends a prompt and waits until its activity shows.
        func start() async throws {
            await chat.submit("count the invoices")
            event(GatewayEvent.Kind.messageStart)
            let started = await eventually {
                self.clock.advance(1)
                return !self.system.starts.isEmpty
            }
            try #require(started)
        }

        func stop() {
            model.disconnect()
            server.stop()
            try? tokens.deleteToken(for: endpoint)
        }
    }

    @Test func aTurnIsShownRegisteredAndTakenAway() async throws {
        let h = try await Harness(); defer { h.stop() }
        try await h.start()
        let start = try #require(h.system.starts.first)
        #expect(start.pushes)
        h.system.onToken?(start.id, String(repeating: "cd", count: 40))
        #expect(await eventually { h.backend.liveActivities[start.link.uuidString] != nil })
        let body = try #require(h.backend.liveActivities[start.link.uuidString])
        #expect(body["session_id"] == .string("stored-1"))
        #expect(Set(body.objectValue?.keys.map { $0 } ?? []) == ["token", "session_id", "state", "since", "now"])

        h.event(GatewayEvent.Kind.clarifyRequest, ["prompt_id": "q1", "question": "Which month?"])
        #expect(await eventually { h.system.existing.first?.content.state == .answer })

        h.event(GatewayEvent.Kind.messageComplete, ["status": "complete", "text": "12"])
        h.event(GatewayEvent.Kind.sessionInfo, ["running": false])
        let isGone = await eventually {
            h.clock.advance(1)
            return h.system.existing.isEmpty && h.backend.liveActivities.isEmpty
        }
        #expect(isGone)
    }

    @Test func aQueuedPromptWaitsForItsOwnTurn() async throws {
        let h = try await Harness(submitStatus: "queued"); defer { h.stop() }
        h.event(GatewayEvent.Kind.messageStart, ["user_text": "from the desk", "user_submission_id": "other"])
        await h.chat.submit("count the invoices")
        #expect(h.chat.acceptedSends == 0)
        await h.model.agentActivities.settled()
        h.clock.advance(600)
        h.event(GatewayEvent.Kind.messageComplete, ["status": "complete", "text": "done"])
        h.event(GatewayEvent.Kind.messageStart, ["user_text": "count the invoices"])
        #expect(h.chat.acceptedSends == 1)
        let started = await eventually {
            h.clock.advance(1)
            return !h.system.starts.isEmpty
        }
        #expect(started)
        let since = try #require(h.system.starts.first).content.startedAt
        #expect(h.clock.now.timeIntervalSince(since) < 60)
    }

    @Test func aCancelledQueuedPromptIsNotTheNextTurn() async throws {
        let h = try await Harness(submitStatus: "queued"); defer { h.stop() }
        h.event(GatewayEvent.Kind.messageStart, ["user_text": "from the desk", "user_submission_id": "other"])
        await h.chat.submit("count the invoices")
        let echo = try #require(
            h.chat.store.items.compactMap { if case .user(let m) = $0, m.sendState == .queued { m.id } else { nil } }.first)
        h.chat.store.bindEcho(echo, admissionID: "a1")
        h.event(GatewayEvent.Kind.sessionInfo, [
            "running": true, "pending": [["admission_id": "a1", "sequence": 1, "status": "queued", "text": "count the invoices"]],
        ])
        h.event(GatewayEvent.Kind.messageComplete, ["admission_id": "a1", "outcome": "cancelled", "status": "complete"])
        #expect(!h.chat.store.items.contains { $0.id == echo })
        h.event(GatewayEvent.Kind.messageStart, ["user_text": "again", "user_submission_id": "other-2"])
        #expect(h.chat.acceptedSends == 0)
    }

    /// Hermes before v1.1.1 on a gateway listener: every prompt is admitted
    /// as queued, and the queue says it runs only after the turn's start.
    @Test(arguments: [false, true])
    func aStartThatDoesNotNameItsPromptIsCountedFromTheQueue(receiptIsLate: Bool) async throws {
        let h = try await Harness(submitStatus: "queued"); defer { h.stop() }
        let running: JSONValue = [
            "running": true, "pending": [["admission_id": "a1", "sequence": 1, "status": "started", "text": "count the invoices"]],
        ]
        if receiptIsLate {
            h.event(GatewayEvent.Kind.messageStart, ["turn_id": "t1"])
            h.event(GatewayEvent.Kind.sessionInfo, running)
        }
        await h.chat.submit("count the invoices")
        if !receiptIsLate {
            let echo = try #require(
                h.chat.store.items.compactMap { if case .user(let m) = $0 { m.id } else { nil } }.first)
            h.chat.store.bindEcho(echo, admissionID: "a1")
            h.event(GatewayEvent.Kind.messageStart, ["turn_id": "t1"])
            #expect(h.chat.acceptedSends == 0)
            h.event(GatewayEvent.Kind.sessionInfo, running)
        }
        #expect(h.chat.acceptedSends == 1)
    }

    @Test func disconnectingEndsItAndTellsTheServer() async throws {
        let h = try await Harness(); defer { h.stop() }
        try await h.start()
        h.system.onToken?("a0", String(repeating: "cd", count: 40))
        #expect(await eventually { !h.backend.liveActivities.isEmpty })
        await h.model.agentActivities.settled()
        h.model.disconnect()
        #expect(await eventually { h.system.existing.isEmpty && h.backend.liveActivities.isEmpty })
    }

    @Test func anOlderPluginLeavesItToTheApp() async throws {
        let h = try await Harness(liveActivities: false); defer { h.stop() }
        #expect(h.model.push.profileStatus["default"] == .paired)
        #expect(h.model.push.liveActivityProfiles.isEmpty)
        try await h.start()
        #expect(h.system.starts.first?.pushes == false)
        #expect(!h.backend.log.contains { $0.contains("live-activities") })
    }

    @Test func theSettingTakesItAway() async throws {
        let h = try await Harness(); defer { h.stop() }
        try await h.start()
        h.model.push.setLiveActivities(false, serverKey: h.endpoint.key)
        #expect(await eventually { h.system.existing.isEmpty })
    }

    @Test func aTapOpensTheChatUnlessItIsOnScreen() async throws {
        let h = try await Harness(); defer { h.stop() }
        try await h.start()
        let navigation = WindowNavigation()
        h.model.register(navigation)
        let url = AgentActivityLink.url(try #require(h.system.starts.first).link)
        await h.model.openAgentActivity(url)
        guard case .session(let session)? = navigation.route else { Issue.record("no session route"); return }
        #expect(session.storedID == "stored-1")
        navigation.route = nil
        await h.model.openAgentActivity(URL(string: "mercurychat://activity/nonsense")!)
        #expect(navigation.route == nil)
    }
}
