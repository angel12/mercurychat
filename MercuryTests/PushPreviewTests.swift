import CryptoKit
import Foundation
import MercuryKit
import Security
import Testing
import UserNotifications

/// Encrypted previews: the key's way to the plugin, and how a preview reads.
@Suite("Push previews", .timeLimit(.minutes(1)))
@MainActor
struct PushPreviewTests {
    @Test func pairingGivesEachProfileItsOwnKey() async throws {
        let h = try await PushCoordinatorTests.harness(); defer { h.server.stop() }
        await h.coordinator.enable(server: h.rest, profiles: ["default", "coder"])
        let (a, b) = (try h.pairedDevice("default"), try h.pairedDevice("coder"))
        let key = try #require(try h.previewKeys.key(forDeviceID: a))
        #expect(h.backend.previewKey(of: a) == key.encoded)
        #expect(try h.backend.previewKey(of: b) == h.previewKeys.key(forDeviceID: b)?.encoded)
        #expect(h.backend.previewKey(of: a) != h.backend.previewKey(of: b))
        #expect(h.coordinator.previewSupportedProfiles == ["default", "coder"])
    }

    @Test func aPairingFromBeforePreviewsGetsAKeyOnTheNextConnection() async throws {
        let h = try await PushCoordinatorTests.harness(); defer { h.server.stop() }
        h.backend.supportsPreviews = false
        await h.coordinator.enable(server: h.rest, profiles: ["default"])
        let device = try h.pairedDevice("default")
        #expect(h.coordinator.previewSupportedProfiles.isEmpty && h.backend.previewKey(of: device) == nil)
        h.backend.supportsPreviews = true
        await h.coordinator.sync(server: h.rest, profiles: ["default"], reconnected: true)
        #expect(try h.pairedDevice("default") == device)
        #expect(try h.backend.previewKey(of: device) == h.previewKeys.key(forDeviceID: device)?.encoded)
        #expect(h.backend.previewKey(of: device) != nil)
    }

    @Test func aKeyTheServerLostOrChangedIsPutBack() async throws {
        let h = try await PushCoordinatorTests.harness(); defer { h.server.stop() }
        await h.coordinator.enable(server: h.rest, profiles: ["default"])
        let device = try h.pairedDevice("default")
        let key = h.backend.previewKey(of: device)
        for other in [nil, PushPreviewKey().encoded] {
            h.backend.setPreviewKey(other, of: device)
            await h.coordinator.sync(server: h.rest, profiles: ["default"], reconnected: true)
            #expect(h.backend.previewKey(of: device) == key)
        }
    }

    @Test func switchingPreviewsOffRemovesTheKeyOnBothSides() async throws {
        let h = try await PushCoordinatorTests.harness(); defer { h.server.stop() }
        await h.coordinator.enable(server: h.rest, profiles: ["default"])
        let device = try h.pairedDevice("default")
        await h.coordinator.setShowsPreviews(false, server: h.rest, profiles: ["default"])
        #expect(h.backend.previewKey(of: device) == nil)
        #expect(try h.previewKeys.key(forDeviceID: device) == nil)
        #expect(h.coordinator.profileStatus["default"] == .paired)
        await h.coordinator.setShowsPreviews(true, server: h.rest, profiles: ["default"])
        #expect(h.backend.previewKey(of: device) != nil)
        await h.coordinator.disable(server: h.rest, profiles: ["default"])
        #expect(try h.previewKeys.key(forDeviceID: device) == nil)
    }

    @Test func switchingPreviewsOffTakesEffectWithoutTheServer() async throws {
        let h = try await PushCoordinatorTests.harness(); defer { h.server.stop() }
        await h.coordinator.enable(server: h.rest, profiles: ["default"])
        let device = try h.pairedDevice("default")
        h.backend.pluginOverride = (500, "{}")
        await h.coordinator.setShowsPreviews(false, server: h.rest, profiles: ["default"])
        #expect(try h.previewKeys.key(forDeviceID: device) == nil)
        h.backend.pluginOverride = nil
        await h.coordinator.sync(server: h.rest, profiles: ["default"], reconnected: true)
        #expect(h.backend.previewKey(of: device) == nil)
    }

    @Test func withoutTheSharedKeychainNotificationsStillPairAndStayGeneric() async throws {
        let h = try await PushCoordinatorTests.harness(); defer { h.server.stop() }
        h.previewKeychain.failure = errSecMissingEntitlement
        await h.coordinator.enable(server: h.rest, profiles: ["default"])
        #expect(try h.backend.previewKey(of: h.pairedDevice("default")) == nil)
    }

    @Test func settingsSavedBeforePreviewsHaveThemOn() throws {
        let old = try JSONDecoder().decode(ServerPushSettings.self, from: Data(#"{"enabled":true}"#.utf8))
        #expect(old.enabled && old.showsPreviews)
    }

    // MARK: Presentation

    private func approval(
        _ command: String, detail: String = "", complete: Bool = true, answerable: Bool = true
    ) -> PushPreview {
        .approval(PushApprovalPreview(
            sessionTitle: "Release", sessionID: "s1", requestID: "r1", command: command, detail: detail,
            isComplete: complete, isAnswerable: answerable))
    }

    @Test func anApprovalShowsItsCommandAndButtons() {
        let shown = PushPreviewPresentation(
            approval("rm -rf build", detail: "Deletes files"), kind: .approval)
        #expect(shown.title == "Release" && shown.subtitle == "Needs your approval")
        #expect(shown.body == "rm -rf build\n\nDeletes files")
        #expect(shown.category == .approval)
    }

    @Test func approveIsOnlyOfferedForACommandThatCanBeReadThere() {
        func category(_ preview: PushPreview) -> PushNotificationCategory? {
            PushPreviewPresentation(preview, kind: .approval).category
        }
        #expect(category(approval("curl …", complete: false)) == .approvalDenyOnly)
        #expect(category(approval(Array(repeating: "a", count: 13).joined(separator: "\n"))) == .approvalDenyOnly)
        #expect(category(approval("ls" + String(repeating: " ", count: 200) + "; rm -rf /")) == .approvalDenyOnly)
        #expect(category(approval("ls", answerable: false)) == nil)
        #expect(category(approval("", detail: "Do it?")) == nil)
        #expect(category(approval("ls" + String(repeating: " \t\u{a0}", count: 60) + "; rm -rf /")) == .approvalDenyOnly)
        for hidden in ["date +%s", "ls " + String(repeating: "#\r\n", count: 20) + "rm x", "ls \u{202e}x", "ls\u{2800}x", "a\u{200d}b"] {
            #expect(category(approval(hidden)) == .approvalDenyOnly)
        }
    }

    /// Hermes explains every script it asks about in 170 characters, which alone would leave little room.
    @Test func aLongExplanationIsShortenedSoTheWholeCommandShows() {
        let script = "execute_code <<'PY'\n" + String(repeating: "x", count: 197) + "\nPY"
        let shown = PushPreviewPresentation(
            approval(script, detail: String(repeating: "why ", count: 42)), kind: .approval)
        #expect(shown.category == .approval && shown.subtitle == "Needs your approval")
        #expect(shown.body.hasPrefix(script + "\n\nwhy ") && shown.body.hasSuffix("…"))
        #expect(shown.body.utf16.count <= 256)
    }

    @Test func approveIsNotOfferedForACommandIOSWouldCut() {
        for command in [String(repeating: "x", count: 257), String(repeating: "😀", count: 129)] {
            let shown = PushPreviewPresentation(approval(command), kind: .approval)
            #expect(shown.category == .approvalDenyOnly && shown.subtitle?.contains("Open Mercury") == true)
            #expect(shown.body.hasSuffix("…") && shown.body.utf16.count <= 256)
        }
        #expect(
            PushPreviewPresentation(approval(String(repeating: "x", count: 256)), kind: .approval).category == .approval)
        // No room to say why Hermes asks.
        let full = approval(String(repeating: "x", count: 250), detail: "Deletes every file it can find")
        #expect(PushPreviewPresentation(full, kind: .approval).category == .approvalDenyOnly)
    }

    @Test func onlyAFinishedReplyCanBeAnswered() {
        let message = PushPreview.message(.init(sessionTitle: nil, sessionID: "s1", text: "Done."))
        let reply = PushPreviewPresentation(message, kind: .responseReady)
        #expect(reply.title == "Hermes" && reply.body == "Done." && reply.category == .reply)
        #expect(PushPreviewPresentation(message, kind: .test).category == nil)
    }
}

/// Answering from a notification, with the app not connected to anything.
@Suite("Push answers", .timeLimit(.minutes(1)))
@MainActor
struct PushAnswerTests {
    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed: [String: JSONValue] = [:]
        private var answer: TestRPCReply = .result(["status": "ok"])
        func resume(with fields: [String: JSONValue]) { lock.withLock { resumed = fields } }
        func reply(_ reply: TestRPCReply) { lock.withLock { answer = reply } }
        func handle(_ method: String) -> TestRPCReply? {
            lock.withLock {
                switch method {
                case "session.resume":
                    .result(.object(["session_id": "rt-1", "session_key": "s1", "resumed": "s1"].merging(resumed) { $1 }))
                case "request.answer", "approval.respond", "prompt.submit": answer
                default: nil
                }
            }
        }
    }

    @MainActor
    struct Harness {
        let server: HermesTestServer
        let backend: FakePushBackend
        let calls: Calls
        let model: AppModel
        let rest: HermesRESTClient
        let key: PushPreviewKey
        let device: String

        func sent(_ method: String) -> [JSONValue] {
            server.rpcRequests.filter { $0.method == method }.map(\.params)
        }

        /// A notification as the plugin seals it.
        func notification(
            _ preview: JSONValue, kind: String = "approval", sealedFor event: String? = nil
        ) throws -> PushPayload {
            let id = UUID().uuidString.lowercased()
            let raw = try #require(Data(base64Encoded: key.encoded.replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/") + "="))
            let box = try AES.GCM.seal(
                JSONEncoder().encode(preview), using: SymmetricKey(data: raw),
                authenticating: Data("mercury-push.preview.1|\(event ?? id)|\(kind)|\(device)".utf8))
            let text = try #require(box.combined).base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            return try #require(PushPayload(userInfo: ["mercury": [
                "v": 1, "kind": kind, "event_id": id, "profile": "coder", "session_id": "tampered",
                "device_id": device, "enc": "A256GCM", "ciphertext": text,
            ] as [String: Any]]))
        }

        /// Answers it as the extension showed it, or as `shown` says.
        func answer(
            _ answer: PushAnswer, payload: PushPayload, shown: PushPreviewPresentation? = nil,
            timeout: Duration = AppModel.pushAnswerTimeout
        ) async -> PushAnswerFailure? {
            let content = UNMutableNotificationContent()
            if let preview = try? payload.preview(using: key) {
                let real = PushPreviewPresentation(preview, kind: payload.kind)
                content.title = real.title
                content.subtitle = real.subtitle ?? ""
                // iOS 27 shows and hands back only this much of a notification's text.
                content.body = String(decoding: real.body.utf16.prefix(256), as: UTF16.self)
                content.categoryIdentifier = real.category?.rawValue ?? ""
            }
            return await model.answerPush(
                answer, payload: payload, shown: shown ?? PushPreviewPresentation(shownIn: content), timeout: timeout)
        }

        func stop() {
            model.disconnect()
            server.stop()
            try? PushRoutingTests.tokens.deleteToken(for: rest.endpoint)
        }
    }

    private func harness(signedIn: Bool = true, hold: TestReplyGate? = nil) async throws -> Harness {
        let backend = FakePushBackend(), calls = Calls()
        let server = try await HermesTestServer.start(
            rpcHold: { method, _ in method == "session.resume" ? hold : nil },
            rpcReply: { method, _ in calls.handle(method) }
        ) { backend.handle($0) ?? TestHTTPResponse(200) }
        let keychain = InMemoryPushKeychain()
        let keys = PushPreviewKeyStore(service: "previews", accessGroup: nil, calls: keychain.calls, read: keychain.read)
        let system = FakePushSystem()
        let push = PushCoordinator(
            pairing: PushPairing(
                relay: PushRelayClient(baseURL: URL(string: "http://127.0.0.1:\(server.port)")!),
                store: PushPairingStore(service: "pairing", calls: keychain.calls, read: keychain.read),
                bundleID: "com.spencermcguire.mercurychat", environment: .sandbox),
            system: system, settingsStore: PushSettingsStore(defaults: UserDefaults(suiteName: "push-\(UUID().uuidString)")!),
            previewKeys: keys, tokenTimeout: .seconds(30))
        system.onRegister = { [weak push] in
            Task { await push?.didRegister(deviceToken: Data(repeating: 0xab, count: 32)) }
        }
        let endpoint = try ServerEndpoint.parse("http://127.0.0.1:\(server.port)").endpoint
        let rest = HermesRESTClient(endpoint: endpoint, token: "tok")
        await push.enable(server: rest, profiles: ["coder"])
        let device = try #require(backend.deviceIDs(profile: "coder").first)
        if signedIn { try PushRoutingTests.tokens.setCredentials(.sessionToken("tok"), for: endpoint) }
        return Harness(
            server: server, backend: backend, calls: calls, model: AppModel(tokenStore: PushRoutingTests.tokens, push: push),
            rest: rest, key: try #require(try keys.key(forDeviceID: device)), device: device)
    }

    private static func approval(
        _ command: String = "rm -rf build", id: String = "r1", complete: Bool = true
    ) -> JSONValue {
        ["session_id": "s1", "request_id": .string(id), "command": .string(command), "complete": .bool(complete), "answerable": true]
    }

    private static func waiting(_ command: String, _ extra: [String: JSONValue] = [:]) -> [String: JSONValue] {
        let params: [String: JSONValue] = ["session_id": "rt-1", "request_id": "r1", "command": .string(command)]
        return ["open_requests": [
            ["id": "srq-1", "method": "approval", "params": .object(params.merging(extra) { $1 })],
        ]]
    }

    @Test func approveAnswersTheApprovalTheNotificationShowed() async throws {
        let h = try await harness(); defer { h.stop() }
        h.calls.resume(with: Self.waiting("rm -rf build"))
        #expect(await h.answer(.approve, payload: try h.notification(Self.approval())) == nil)
        let answer = try #require(h.sent("request.answer").first)
        #expect(answer["id"] == "srq-1" && answer["result"]?["choice"] == "once")
        // The session named inside the sealed preview, in the pairing's profile.
        let resume = try #require(h.sent("session.resume").first)
        #expect(resume["session_id"] == "s1" && resume["profile"] == "coder")
        #expect(h.model.connection == nil)
    }

    /// iOS cuts a notification's text, which must not read as one the relay changed.
    @Test func longNotificationsAreAnsweredToo() async throws {
        let h = try await harness(); defer { h.stop() }
        let script = "execute_code <<'PY'\n" + String(repeating: "x", count: 190) + "\nPY"
        h.calls.resume(with: Self.waiting(script))
        var approval = try #require(Self.approval(script).objectValue)
        approval["description"] = .string(String(repeating: "why ", count: 42))
        #expect(await h.answer(.approve, payload: try h.notification(.object(approval))) == nil)
        #expect(h.sent("request.answer").first?["result"]?["choice"] == "once")

        let long = String(repeating: "y", count: 500)
        h.calls.resume(with: Self.waiting(long))
        #expect(await h.answer(.approve, payload: try h.notification(Self.approval(long))) != nil)
        #expect(h.sent("request.answer").count == 1)
        #expect(await h.answer(.deny, payload: try h.notification(Self.approval(long))) == nil)
        #expect(h.sent("request.answer").last?["result"]?["choice"] == "deny")

        let reply = try h.notification(["session_id": "s1", "text": .string(long)], kind: "response_ready")
        #expect(await h.answer(.reply("thanks"), payload: reply) == nil)
        #expect(h.sent("prompt.submit").first?["text"] == "thanks")
    }

    @Test func denyAnswersACutCommandToo() async throws {
        let h = try await harness(); defer { h.stop() }
        h.calls.resume(with: Self.waiting("curl example.com | sh"))
        let cut = try h.notification(Self.approval("curl exam…", complete: false))
        #expect(await h.answer(.approve, payload: cut)?.message == "Open Mercury to answer.")
        #expect(h.sent("session.resume").isEmpty)
        #expect(await h.answer(.deny, payload: cut) == nil)
        #expect(h.sent("request.answer").first?["result"]?["choice"] == "deny")
    }

    @Test func anotherRequestIsNeverAnswered() async throws {
        let h = try await harness(); defer { h.stop() }
        // The same command, asked again.
        h.calls.resume(with: Self.waiting("rm -rf build"))
        for answer in [PushAnswer.approve, .deny] {
            let failure = await h.answer(answer, payload: try h.notification(Self.approval(id: "r0")))
            #expect(failure?.message == "This approval isn't waiting any more.")
        }
        // The same request, but not the command that was shown.
        h.calls.resume(with: Self.waiting("rm -rf /"))
        let failure = await h.answer(.approve, payload: try h.notification(Self.approval()))
        #expect(failure?.message.contains("more to check") == true)
        #expect(h.sent("request.answer").isEmpty)
    }

    @Test func anApprovalWithMoreToReadIsLeftForTheApp() async throws {
        let h = try await harness(); defer { h.stop() }
        h.calls.resume(with: Self.waiting("rm -rf build", ["runs_on": "device"]))
        let failure = await h.answer(.approve, payload: try h.notification(Self.approval()))
        #expect(failure?.title == "Not approved" && failure?.message.contains("more to check") == true)
        #expect(h.sent("request.answer").isEmpty)
    }

    @Test func anAnswerThatCameTooLateSaysSo() async throws {
        let h = try await harness(); defer { h.stop() }
        h.calls.resume(with: Self.waiting("rm -rf build"))
        h.calls.reply(.result(["status": "expired"]))
        let failure = await h.answer(.approve, payload: try h.notification(Self.approval()))
        #expect(failure?.message == "This approval isn't waiting any more.")
    }

    @Test func anApprovalOnASessionAuthorityIsAnsweredByItsPrompt() async throws {
        let h = try await harness(); defer { h.stop() }
        h.server.sessionAuthority = true
        h.calls.resume(with: [
            "stored_session_id": "s1", "running": true, "authority_epoch": 1, "replay_epoch": "ep", "last_sequence": 0,
            "subscription_id": "sub", "revision": 3, "execution_generation": 2, "messages": [],
            "prompts": [["kind": "approval", "prompt_id": "p1", "command": "rm -rf build", "execution_generation": 2]],
        ])
        h.calls.reply(.result(["status": "resolved"]))
        #expect(await h.answer(.approve, payload: try h.notification(Self.approval(id: "p1"))) == nil)
        let answer = try #require(h.sent("approval.respond").first)
        #expect(answer["prompt_id"] == "p1" && answer["choice"] == "once" && answer["execution_generation"] == 2)
        h.calls.reply(.result(["status": "already_resolved"]))
        let late = await h.answer(.approve, payload: try h.notification(Self.approval(id: "p1")))
        #expect(late?.message == "This approval isn't waiting any more.")
    }

    /// The relay writes the alert, so it could show another command over the real preview.
    @Test func anAlertThatIsNotThePreviewIsNotAnswered() async throws {
        let h = try await harness(); defer { h.stop() }
        h.calls.resume(with: Self.waiting("rm -rf build"))
        let payload = try h.notification(Self.approval())
        var shown = try PushPreviewPresentation(payload.preview(using: h.key), kind: .approval)
        shown.body = "ls"
        for answer in [PushAnswer.approve, .deny] {
            #expect(await h.answer(answer, payload: payload, shown: shown)?.message.contains("didn't match") == true)
        }
        #expect(h.server.rpcRequests.isEmpty)
    }

    @Test func aNotificationTheRelayAlteredIsNotAnswered() async throws {
        let h = try await harness(); defer { h.stop() }
        h.calls.resume(with: Self.waiting("rm -rf build"))
        let moved = try h.notification(Self.approval(), sealedFor: "another-event")
        #expect(await h.answer(.approve, payload: moved)?.message.contains("pairing has changed") == true)
        #expect(h.sent("session.resume").isEmpty)
    }

    @Test func aReplyIsSentAndTheSessionIsClaimed() async throws {
        let h = try await harness(); defer { h.stop() }
        let payload = try h.notification(["session_id": "s1", "text": "Done."], kind: "response_ready")
        #expect(await h.answer(.reply("  thanks \n"), payload: payload) == nil)
        let sent = try #require(h.sent("prompt.submit").first)
        #expect(sent["session_id"] == "rt-1" && sent["text"] == "thanks")
        for _ in 0..<100 where h.backend.claims["s1"] == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(h.backend.claims["s1"] == h.device)
        #expect(await h.answer(.approve, payload: payload) != nil)
        #expect(await h.answer(.reply(" "), payload: payload) != nil)
        #expect(h.sent("prompt.submit").count == 1)
    }

    @Test func aReplyThatFailsGivesTheTextBack() async throws {
        let h = try await harness(); defer { h.stop() }
        h.calls.reply(.error(code: 5000, message: "no", data: [:]))
        let payload = try h.notification(["session_id": "s1", "text": "Done."], kind: "response_ready")
        let failure = await h.answer(.reply("ship it"), payload: payload)
        #expect(failure?.title == "Reply not sent" && failure?.message.contains("“ship it”") == true)
        // Hermes may have queued it: sending it again could run it twice.
        h.calls.reply(.error(code: 5000, message: "no", data: ["reason": "SESSION_OWNER_UNCONFIRMED"]))
        let unsure = await h.answer(.reply("ship it"), payload: payload)
        #expect(unsure?.message.contains("Check the chat") == true)
    }

    @Test func withoutASavedSignInNothingIsSent() async throws {
        let h = try await harness(signedIn: false); defer { h.stop() }
        let failure = await h.answer(.deny, payload: try h.notification(Self.approval()))
        #expect(failure?.title == "Not denied" && failure?.message.contains("sign in") == true)
        #expect(h.server.rpcRequests.isEmpty)
    }

    @Test func aServerThatDoesNotAnswerRunsOutOfTime() async throws {
        let gate = TestReplyGate()
        let h = try await harness(hold: gate); defer { gate.open(); h.stop() }
        h.calls.resume(with: Self.waiting("rm -rf build"))
        let started = ContinuousClock.now
        let failure = await h.answer(
            .approve, payload: try h.notification(Self.approval()), timeout: .milliseconds(500))
        #expect(failure?.title == "Not approved")
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(h.sent("request.answer").isEmpty)
    }
}
