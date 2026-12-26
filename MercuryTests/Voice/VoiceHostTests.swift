import Foundation
import MercuryKit
@testable import MercuryVoiceEngine
import Testing

/// The Voice tab's app-wide conversation (spec §1–§2): `AppModel` owns at
/// most one `VoiceConversationHost`, feeds it Chat's update pump, and lets it
/// join Chat's multi-window coordination (#112) — neither side closes a
/// runtime the other holds, and a server request answered on one side is
/// withdrawn on the other.
///
/// The connection is real (`HermesTestServer`, scripted like
/// `MultiWindowChatTests`), so chats resume over the wire and gateway events
/// arrive through the real pump. Voice controllers come from
/// `ConversationRecorder`: their session RPCs are scripted per launch and
/// their audio is silent. Phases the test server cannot produce on demand
/// (`.unreachable`) go through `AppModel.handleUpdateForTesting`.
///
/// Includes R25 ownership and race scenarios. Joins the
/// shared-meter parent: every successful voice `begin` installs the
/// process-global level meter.
extension SharedMeterTests {
    @MainActor
    @Suite("Voice conversation host")
    struct VoiceHostTests {

        // MARK: Harness

        @MainActor
        final class Harness {
            let model: AppModel
            let server: HermesTestServer
            let voices: ConversationRecorder
            let cleanup: () -> Void
            private(set) var starts: [Task<Void, Never>] = []

            init(model: AppModel, server: HermesTestServer, voices: ConversationRecorder,
                 cleanup: @escaping () -> Void) {
                self.model = model
                self.server = server
                self.voices = voices
                self.cleanup = cleanup
            }

            // A throwing requirement can skip the test's own join.
            func start(_ target: VoiceConversationHost.Target) -> Task<Void, Never> {
                let task = Task { [model] in await model.startVoice(target) }
                starts.append(task)
                return task
            }
        }

        /// Every voice launch `i` answers its open with runtime `rt-<x>` and
        /// stored `stored-<x>`, where `<x>` comes from `ids[i]` (default
        /// `v<i>`). The ids line up with `MultiWindowChatTests.Script`, so a
        /// chat resuming `stored-a` lands on the voice launch's `rt-a`.
        func connected(
            ids: [Int: String] = [:], gates: [Int: CallGate] = [:],
            failOpen: Bool = false, includeRecent: Bool = false,
            configure: (AppModel) -> Void = { _ in }
        ) async throws -> Harness {
            let script = MultiWindowChatTests.Script()
            let server = try await HermesTestServer.start(
                rpc: { method, params in script.respond(method: method, params: params) }
            ) { request in
                switch (request.method, request.path) {
                case ("GET", "/api/status"):
                    return TestHTTPResponse(200, #"{"auth_required": false}"#)
                case ("GET", "/api/profiles/sessions") where includeRecent:
                    return TestHTTPResponse(200, #"{"sessions": [{"session_id": "s-1", "title": ""}]}"#)
                default:
                    return TestHTTPResponse(200, #"{"messages": []}"#)
                }
            }
            let endpoint = try ServerEndpoint.parse("http://127.0.0.1:\(server.port)").endpoint
            let store = KeychainTokenStore(service: "com.mercury.tokens.tests")
            let model = AppModel(tokenStore: store)
            let voices = ConversationRecorder()
            voices.script = { index, service in
                guard !failOpen else { return }
                let id = ids[index] ?? "v\(index)"
                let answer = Fixtures.resumeResult(
                    runtimeID: "rt-\(id)", storedID: "stored-\(id)")
                service.enqueueCreate(answer)
                service.enqueueResume(answer)
                if let gate = gates[index] {
                    service.createGate = gate
                    service.resumeGate = gate
                }
            }
            model.makeVoiceController = { voices.make(connection: $0, profile: $1) }
            configure(model)
            let harness = Harness(
                model: model, server: server, voices: voices,
                cleanup: {
                    server.stop()
                    try? store.deleteToken(for: endpoint)
                })
            await model.connect(endpoint: endpoint, credentials: nil)
            let ready = await eventually { if case .ready = model.phase { true } else { false } }
            if !ready { await finish(harness) }
            try #require(ready)
            return harness
        }

        /// Join every launch before the shared parent admits the next test,
        /// as R25's `finish` does.
        func finish(_ harness: Harness) async {
            await harness.model.pendingVoiceTeardown?.value
            harness.model.disconnect()
            await harness.model.pendingVoiceTeardown?.value
            for start in harness.starts { await start.value }
            await harness.model.voiceCallCenter.pendingEnd?.value
            for launch in harness.voices.launches {
                await launch.controller.teardown()
                await launch.controller.diagnosticAwaitTTSLeaseRelease()
                await launch.controller.diagnosticAwaitSTTLeaseRelease()
            }
            #expect(ConversationController.levelMeterOwner == nil)
            #expect(!AudioCaptureService.shared.hasLevelHandler)
            harness.cleanup()
        }

        func session(_ id: String, profile: String? = nil)
            -> VoiceConversationHost.Target
        {
            .session(storedID: "stored-\(id)", title: nil, profile: profile)
        }

        private func newSession(_ cwd: String) -> VoiceConversationHost.Target {
            .new(cwd: cwd, profile: nil, request: UUID())
        }

        private func resumedChat(_ model: AppModel, _ storedID: String) async throws
            -> ChatController
        {
            let chat = try #require(model.openChat(profile: nil))
            let summary = try #require(
                SessionSummary(json: .object(["session_id": .string(storedID)])))
            await chat.begin(.resume(summary))
            try #require(chat.runtimeID != nil)
            return chat
        }

        private func closes(_ server: HermesTestServer, _ runtimeID: String) -> Int {
            server.rpcRequests.filter {
                $0.method == "session.close"
                    && $0.params["session_id"]?.stringValue == runtimeID
            }.count
        }

        private func closeChatAndJoin(_ h: Harness, _ chat: ChatController) async throws {
            let close = try #require(h.model.closeChat(chat))
            await close.value
        }

        // MARK: One conversation, app-wide

        /// R25 `launchingOverASettledConversationTearsTheOldOneDown`.
        @Test func startVoiceHoldsOneConversationAndSwitchingEndsTheOld() async throws {
            try await withVoiceHost(ids: [0: "a", 1: "b"]) { h in
                let model = h.model

                await model.startVoice(session("a"))
                try #require(h.voices.launches.count > 0)
                let a = h.voices.launches[0]
                #expect(model.voiceConversation?.controller === a.controller)
                #expect(a.recorder.startCalls == 1)

                await model.startVoice(session("b"))
                await model.pendingVoiceTeardown?.value
                try #require(h.voices.launches.count > 1)
                let b = h.voices.launches[1]

                #expect(model.voiceConversation?.target == session("b"))
                #expect(model.voiceConversation?.controller === b.controller)
                #expect(a.service.closedIDs == ["rt-a"])
                #expect(b.service.closedIDs.isEmpty)
                #expect(b.recorder.startCalls == 1)
                #expect(b.service.resumedIDs == ["stored-b"])
            }
        }

        @Test func startingTheRunningTargetAgainKeepsIt() async throws {
            try await withVoiceHost(ids: [0: "a"]) { h in
                let model = h.model

                await model.startVoice(session("a"))
                let host = try #require(model.voiceConversation)
                await model.startVoice(session("a"))

                #expect(model.voiceConversation === host)
                try #require(h.voices.launches.count == 1)
                #expect(h.voices.launches[0].service.resumedIDs == ["stored-a"])
                #expect(h.voices.launches[0].service.closedIDs.isEmpty)
            }
        }

        /// A new-session request is its own target: a second "New session"
        /// starts a second conversation even in the same cwd.
        @Test func eachNewSessionRequestIsADistinctTarget() async throws {
            try await withVoiceHost() { h in
                await h.model.startVoice(newSession("/one"))
                await h.model.startVoice(newSession("/one"))
                await h.model.pendingVoiceTeardown?.value
                try #require(h.voices.launches.count == 2)
                try #require(h.voices.launches.count > 0)
                #expect(h.voices.launches[0].service.closedIDs == ["rt-v0"])
            }
        }

        /// R25 `aSecondCreateSupersedesTheFirstInFlightLaunch`, and the
        /// brief's `aLateBeginAfterASwitchIsTornDown`.
        @Test func aLateBeginAfterASwitchIsTornDown() async throws {
            let firstOpen = CallGate()
            let secondOpen = CallGate()
            try await withVoiceHost(gates: [0: firstOpen, 1: secondOpen]) { h in
                let model = h.model

                let first = h.start(newSession("/one"))
                await firstOpen.waitUntilEntered()
                try #require(h.voices.launches.count == 1)
                #expect(model.voiceConversation?.controller === h.voices.launches[0].controller)

                let second = h.start(newSession("/two"))
                await secondOpen.waitUntilEntered()

                // Ownership moved before the replacement even opened its session.
                try #require(h.voices.launches.count == 2)
                #expect(model.voiceConversation?.controller === h.voices.launches[1].controller)
                #expect(h.voices.launches[0].service.createdCWDs == ["/one"])
                #expect(h.voices.launches[1].service.createdCWDs == ["/two"])

                await secondOpen.release()
                await second.value
                #expect(model.voiceConversation?.controller === h.voices.launches[1].controller)

                await firstOpen.release()
                await first.value

                // The superseded launch never armed the mic, closed the session it
                // was handed, and did not take ownership back.
                #expect(h.voices.launches[0].recorder.startCalls == 0)
                #expect(h.voices.launches[0].bargeMonitor.startCalls == 0)
                #expect(h.voices.launches[0].service.closedIDs == ["rt-v0"])
                #expect(model.voiceConversation?.controller === h.voices.launches[1].controller)
                #expect(h.voices.launches[1].recorder.startCalls == 1)
                #expect(h.voices.launches[1].service.closedIDs.isEmpty)
            }
        }

        /// R25 `aResumeSupersedesAnInFlightCreate`: the other entry point,
        /// with the target's own profile.
        @Test func aResumeSupersedesAnInFlightCreate() async throws {
            let createOpen = CallGate()
            let resumeOpen = CallGate()
            try await withVoiceHost(ids: [1: "abc"], gates: [0: createOpen, 1: resumeOpen]) { h in
                let model = h.model

                let create = h.start(newSession("/one"))
                await createOpen.waitUntilEntered()

                let resume = h.start(session("abc", profile: "work"))
                await resumeOpen.waitUntilEntered()

                try #require(h.voices.launches.count > 1)
                #expect(model.voiceConversation?.controller === h.voices.launches[1].controller)
                #expect(h.voices.launches[1].profile == "work")
                #expect(h.voices.launches[1].service.resumedIDs == ["stored-abc"])

                await resumeOpen.release()
                await resume.value
                await createOpen.release()
                await create.value

                #expect(h.voices.launches[0].recorder.startCalls == 0)
                #expect(h.voices.launches[0].service.closedIDs == ["rt-v0"])
                #expect(model.voiceConversation?.controller === h.voices.launches[1].controller)
                #expect(h.voices.launches[1].recorder.startCalls == 1)
            }
        }

        // MARK: Ending

        /// R25 `aSingleLaunchOwnsTheConversationAndTearsDownCleanly`'s end half.
        @Test func endVoiceTearsDownAndClears() async throws {
            try await withVoiceHost(ids: [0: "a"]) { h in
                let model = h.model

                await model.startVoice(session("a"))
                try #require(h.voices.launches.count > 0)
                let launch = h.voices.launches[0]
                #expect(launch.controller.setupError == nil)
                #expect(launch.recorder.startCalls == 1)

                model.endVoice()
                #expect(model.voiceConversation == nil)
                await model.pendingVoiceTeardown?.value
                #expect(launch.service.closedIDs == ["rt-a"])
                #expect(launch.recorder.cancelCalls >= 1)
            }
        }

        /// R25 `endingDuringAnInFlightLaunchLeavesNothingRunning`.
        @Test func endingDuringAnInFlightLaunchLeavesNothingRunning() async throws {
            let open = CallGate()
            try await withVoiceHost(gates: [0: open]) { h in
                let model = h.model

                let launch = h.start(newSession("/one"))
                await open.waitUntilEntered()

                model.endVoice()
                #expect(model.voiceConversation == nil)

                await open.release()
                await launch.value
                await model.pendingVoiceTeardown?.value

                #expect(model.voiceConversation == nil)
                try #require(h.voices.launches.count > 0)
                #expect(h.voices.launches[0].recorder.startCalls == 0)
                #expect(h.voices.launches[0].service.closedIDs == ["rt-v0"])
            }
        }

        @Test func stopWordEndsTheConversationWithoutTheView() async throws {
            try await withVoiceHost(ids: [0: "a"]) { h in
                await h.model.startVoice(session("a"))
                let controller = try #require(h.model.voiceConversation?.controller)

                controller.onStopWord?()

                #expect(h.model.voiceConversation == nil)
                await h.model.pendingVoiceTeardown?.value
                try #require(h.voices.launches.count > 0)
                #expect(h.voices.launches[0].service.closedIDs == ["rt-a"])
            }
        }

        /// A superseded controller's late stop word must not end its
        /// replacement.
        @Test func aSupersededControllersStopWordLeavesTheReplacement() async throws {
            try await withVoiceHost(ids: [0: "a", 1: "b"]) { h in
                await h.model.startVoice(session("a"))
                try #require(h.voices.launches.count > 0)
                let old = h.voices.launches[0].controller
                await h.model.startVoice(session("b"))

                old.onStopWord?()

                try #require(h.voices.launches.count > 1)
                #expect(h.model.voiceConversation?.controller === h.voices.launches[1].controller)
            }
        }

        // MARK: Chat's pump

        @Test func eventsReachVoiceAndChats() async throws {
            try await withVoiceHost(ids: [0: "a"]) { h in
                let chat = try await resumedChat(h.model, "stored-a")
                await h.model.startVoice(session("a"))
                try #require(h.voices.launches.count > 0)
                let voice = h.voices.launches[0].controller

                h.server.pushEvent(
                    "session.title", sessionID: "rt-a", payload: ["title": "Spoken"])

                #expect(await eventually { chat.store.title == "Spoken" })
                #expect(await eventually { voice.sessionTitle == "Spoken" })
            }
        }

        @Test func connectionPhasesReachVoice() async throws {
            try await withVoiceHost(ids: [0: "a"]) { h in
                await h.model.startVoice(session("a"))
                try #require(h.voices.launches.count > 0)
                let voice = h.voices.launches[0].controller
                #expect(voice.connectionHealthy)

                await h.model.handleUpdateForTesting(.phase(.disconnected(reason: nil)))
                #expect(!voice.connectionHealthy)
                await h.model.handleUpdateForTesting(.phase(.ready(isReconnect: false)))
                #expect(voice.connectionHealthy)
                await h.model.handleUpdateForTesting(.phase(.connecting(attempt: 1)))
                #expect(!voice.connectionHealthy)
            }
        }

        /// R25 `aSingleLaunchOwnsTheConversationAndTearsDownCleanly`'s
        /// disconnect half.
        @Test func disconnectEndsVoice() async throws {
            try await withVoiceHost(ids: [0: "a"]) { h in
                await h.model.startVoice(session("a"))
                try #require(h.voices.launches.count > 0)
                let launch = h.voices.launches[0]

                h.model.disconnect()
                #expect(h.model.voiceConversation == nil)
                await h.model.pendingVoiceTeardown?.value
                #expect(launch.service.closedIDs == ["rt-a"])
                #expect(launch.recorder.cancelCalls >= 1)
            }
        }

        /// A teardown already pending from `endVoice()` still closes its
        /// session before a disconnect right behind it stops the socket.
        @Test func disconnectStopsTheSocketAfterAPendingEndsClose() async throws {
            try await withVoiceHost(ids: [0: "a"]) { h in
                await h.model.startVoice(session("a"))
                let connection = try #require(h.model.connection)
                try #require(h.voices.launches.count > 0)
                let launch = h.voices.launches[0]
                let phaseAtClose = PhaseBox()
                launch.service.onClose = { _ in phaseAtClose.set(await connection.phase) }

                h.model.endVoice()
                h.model.disconnect()
                await h.model.pendingVoiceTeardown?.value

                #expect(launch.service.closedIDs == ["rt-a"])
                let atClose = try #require(phaseAtClose.value)
                if case .stopped = atClose {
                    Issue.record("the socket stopped before the pending end's session.close")
                }
                if case .stopped = await connection.phase {} else {
                    Issue.record("the connection was not stopped")
                }
            }
        }

        /// R25 `disconnectingDuringAnInFlightLaunchLeavesNothingRunning`.
        @Test func disconnectingDuringAnInFlightLaunchLeavesNothingRunning() async throws {
            let open = CallGate()
            try await withVoiceHost(gates: [0: open]) { h in
                let model = h.model

                let launch = h.start(newSession("/one"))
                await open.waitUntilEntered()

                model.disconnect()
                #expect(model.voiceConversation == nil)
                #expect(model.connection == nil)

                await open.release()
                await launch.value
                await model.pendingVoiceTeardown?.value

                #expect(model.voiceConversation == nil)
                try #require(h.voices.launches.count > 0)
                #expect(h.voices.launches[0].recorder.startCalls == 0)
                #expect(h.voices.launches[0].service.closedIDs == ["rt-v0"])
            }
        }

        @Test func unreachableEndsVoice() async throws {
            try await withVoiceHost(ids: [0: "a"]) { h in
                await h.model.startVoice(session("a"))

                let navigation = WindowNavigation()
                h.model.register(navigation)
                navigation.route = .voice

                await h.model.handleUpdateForTesting(.phase(.unreachable(reason: "gone")))

                #expect(h.model.voiceConversation == nil)
                #expect(navigation.route == nil, "window left on the Voice route")
                await h.model.pendingVoiceTeardown?.value
                try #require(h.voices.launches.count > 0)
                #expect(h.voices.launches[0].service.closedIDs == ["rt-a"])
            }
        }

        @Test func refusedEndsVoice() async throws {
            try await withVoiceHost(ids: [0: "a"]) { h in
                await h.model.startVoice(session("a"))

                let navigation = WindowNavigation()
                h.model.register(navigation)
                navigation.route = .voice

                await h.model.handleUpdateForTesting(.phase(.refused(reason: nil)))

                #expect(h.model.voiceConversation == nil)
                #expect(navigation.route == nil, "window left on the Voice route")
            }
        }

        // MARK: Shared runtimes (#112)

        @Test func voiceTeardownSkipsCloseWhenAChatHoldsTheRuntime() async throws {
            try await withVoiceHost(ids: [0: "a"]) { h in
                let chat = try await resumedChat(h.model, "stored-a")
                #expect(chat.runtimeID == "rt-a")
                await h.model.startVoice(session("a"))
                try #require(h.voices.launches.count > 0)
                let launch = h.voices.launches[0]

                h.model.endVoice()
                await h.model.pendingVoiceTeardown?.value

                #expect(launch.service.closedIDs.isEmpty, "voice closed the chat's runtime")
                // Leases are still released.
                await launch.controller.diagnosticAwaitSTTLeaseRelease()
                await launch.controller.diagnosticAwaitTTSLeaseRelease()
                let stt = launch.service.sttLeaseCalls
                #expect(stt.map(\.active) == [false])
                #expect(stt.map(\.lease) == [launch.controller.sttLeaseName])
                let tts = launch.service.ttsLeaseCalls
                #expect(tts.map(\.active) == [true, false])
                #expect(Set(tts.map(\.lease)).count == 1)
            }
        }

        /// Two targets on one stored session (the title differs, so they are
        /// distinct targets): that is the running conversation, so it is
        /// shown, not restarted (final review item 2).
        @Test func switchingTargetsOnTheSameStoredSessionKeepsTheRuntime() async throws {
            try await withVoiceHost(ids: [0: "a", 1: "a"]) { h in
                let model = h.model

                await model.startVoice(.session(storedID: "stored-a", title: nil, profile: nil))
                try #require(h.voices.launches.count > 0)
                let running = h.voices.launches[0]
                await model.startVoice(.session(storedID: "stored-a", title: "Foo", profile: nil))
                await model.pendingVoiceTeardown?.value

                try #require(h.voices.launches.count == 1, "the running conversation was restarted")
                #expect(model.voiceConversation?.controller === running.controller)
                #expect(running.controller.runtimeID == "rt-a")
                #expect(running.service.closedIDs.isEmpty)
            }
        }

        /// A new conversation shows up in the sidebar as a session row;
        /// clicking that row shows the same conversation (item 2).
        @Test func clickingTheNewConversationsRowShowsIt() async throws {
            try await withVoiceHost(ids: [0: "a"]) { h in
                let model = h.model
                let navigation = WindowNavigation()
                model.register(navigation)

                await model.startVoice(newSession("/work"))
                let running = try #require(model.voiceConversation)
                model.openVoice(
                    .session(storedID: "stored-a", title: "Fresh", profile: nil), in: navigation)
                await model.voiceLaunch?.value

                #expect(navigation.route == .voice)
                try #require(h.voices.launches.count == 1, "the running conversation was restarted")
                #expect(model.voiceConversation === running)
                try #require(h.voices.launches.count > 0)
                #expect(h.voices.launches[0].service.closedIDs.isEmpty)
            }
        }

        /// A row whose profile differs from the running conversation's is a
        /// different conversation.
        @Test func aRowInAnotherProfileStartsItsOwnConversation() async throws {
            try await withVoiceHost(ids: [0: "a", 1: "a"]) { h in
                await h.model.startVoice(.session(storedID: "stored-a", title: nil, profile: "work"))
                await h.model.startVoice(.session(storedID: "stored-a", title: nil, profile: "home"))
                try #require(h.voices.launches.count == 2)
                #expect(h.voices.launches[1].profile == "home")
            }
        }

        // MARK: Deleting the session (item 6)

        @Test func deletingTheVoiceConversationsSessionEndsIt() async throws {
            try await withVoiceHost(ids: [0: "a"]) { h in
                await h.model.startVoice(session("a"))
                let other = try #require(
                    SessionSummary(json: .object(["session_id": .string("stored-b")])))
                await h.model.deleteSession(other)
                #expect(h.model.voiceConversation != nil, "deleting another session ended voice")

                let deleted = try #require(
                    SessionSummary(json: .object(["session_id": .string("stored-a")])))
                await h.model.deleteSession(deleted)
                #expect(h.model.browseError == nil)
                #expect(h.model.voiceConversation == nil)
            }
        }

        @Test func chatTeardownSkipsCloseWhenVoiceHoldsTheRuntime() async throws {
            try await withVoiceHost(ids: [0: "a"]) { h in
                await h.model.startVoice(session("a"))
                let chat = try await resumedChat(h.model, "stored-a")
                #expect(chat.runtimeID == "rt-a")

                try await closeChatAndJoin(h, chat)
                #expect(closes(h.server, "rt-a") == 0, "the chat closed voice's runtime")

                // Without voice holding it, the chat's close goes out as before.
                let other = try await resumedChat(h.model, "stored-b")
                try await closeChatAndJoin(h, other)
                #expect(await eventually { closes(h.server, "rt-b") == 1 })
            }
        }

        /// Voice still opening the stored session counts as holding it.
        @Test func aVoiceResumeInFlightKeepsTheChatsRuntimeOpen() async throws {
            let open = CallGate()
            try await withVoiceHost(ids: [0: "a"], gates: [0: open]) { h in
                let chat = try await resumedChat(h.model, "stored-a")

                let launch = h.start(session("a"))
                await open.waitUntilEntered()

                try await closeChatAndJoin(h, chat)
                #expect(closes(h.server, "rt-a") == 0, "the chat closed the runtime voice is resuming")

                await open.release()
                await launch.value
            }
        }

        /// The in-flight claim lasts only as long as the resume: one that
        /// fails stops claiming the stored session.
        @Test func aFailedResumeStopsClaimingTheStoredSession() async throws {
            let service = ScriptedSessionService()
            let gate = CallGate()
            service.resumeGate = gate
            service.enqueueResumeFailure(URLError(.notConnectedToInternet))
            let controller = makeController(service: service)

            let open = Task { try await controller.openSession(mode: .resume(storedID: "stored-a")) }
            await gate.waitUntilEntered()
            #expect(controller.sessionClaims == [.stored("stored-a")])

            await gate.release()
            await #expect(throws: (any Error).self) { try await open.value }
            #expect(controller.sessionClaims.isEmpty)
            await controller.teardown()
        }

        @Test func voiceSettlingARequestWithdrawsItFromChatsOnTheRuntime() async throws {
            try await withVoiceHost(ids: [0: "a"]) { h in
                let chat = try await resumedChat(h.model, "stored-a")
                let elsewhere = try await resumedChat(h.model, "stored-b")
                await h.model.startVoice(session("a"))
                try #require(h.voices.launches.count > 0)
                let voice = h.voices.launches[0].controller

                h.server.push([
                    "jsonrpc": "2.0", "id": "srq-aaaaaaaaaaa1", "method": "approval",
                    "params": ["session_id": "rt-a", "request_id": "ap1", "command": "rm -rf build"],
                ])
                h.server.push([
                    "jsonrpc": "2.0", "id": "srq-bbbbbbbbbbb1", "method": "approval",
                    "params": ["session_id": "rt-b", "request_id": "ap2", "command": "ls"],
                ])
                #expect(
                    await eventually {
                        chat.store.pendingApproval != nil && voice.approval != nil
                            && elsewhere.store.pendingApproval != nil
                    })
                #expect(voice.approval?.serverRequestID == "srq-aaaaaaaaaaa1")

                voice.respondApproval(choice: "once")
                await voice.awaitPromptResponse()

                #expect(voice.approval == nil)
                #expect(await eventually { chat.store.pendingApproval == nil }, "the chat kept the card")
                #expect(elsewhere.store.pendingApproval?.serverRequestID == "srq-bbbbbbbbbbb1")
            }
        }

        @Test func chatSettlingARequestWithdrawsItFromVoice() async throws {
            try await withVoiceHost(ids: [0: "a"]) { h in
                let chat = try await resumedChat(h.model, "stored-a")
                await h.model.startVoice(session("a"))
                try #require(h.voices.launches.count > 0)
                let voice = h.voices.launches[0].controller

                h.server.push([
                    "jsonrpc": "2.0", "id": "srq-aaaaaaaaaaa1", "method": "approval",
                    "params": ["session_id": "rt-a", "request_id": "ap1", "command": "rm -rf build"],
                ])
                #expect(await eventually { chat.store.pendingApproval != nil && voice.approval != nil })

                let approval = try #require(chat.store.pendingApproval)
                #expect(await chat.respondApproval(approval, choice: "once"))

                #expect(voice.approval == nil, "voice kept the answered prompt")
                #expect(h.voices.launches[0].service.promptResponses.isEmpty)
            }
        }

        // MARK: Prompt-id prompts (authority wire)

        /// An authority-wire prompt event (`prompt_id`, no server request id)
        /// on runtime `rt-a`, delivered through the pump.
        private func promptEvent(_ type: String, _ payload: [String: JSONValue]) -> HermesConnection.Update {
            .event(GatewayEvent(type: type, sessionID: "rt-a", payload: .object(payload)))
        }

        /// Wraps the host's settle hook so a test sees whether it fired.
        private func recordSettles(_ voice: ConversationController) -> SettleLog {
            let log = SettleLog()
            let host = voice.serverRequestSettled
            voice.serverRequestSettled = { requestID, runtimeID in
                log.append(requestID)
                host?(requestID, runtimeID)
            }
            return log
        }

        /// Spec "Revision: authority wire": a prompt-id approval is answered
        /// by `approval.respond` (prompt id + generation) and closed for every
        /// viewer by the server's `approval.settled` — no app-side fan-out.
        @Test func promptIDApprovalSettledClearsVoiceAndChat() async throws {
            try await withVoiceHost(ids: [0: "a"]) { h in
                let chat = try await resumedChat(h.model, "stored-a")
                await h.model.startVoice(session("a"))
                try #require(h.voices.launches.count > 0)
                let launch = h.voices.launches[0]
                let voice = launch.controller
                let settles = recordSettles(voice)

                await h.model.handleUpdateForTesting(
                    promptEvent(
                        GatewayEvent.Kind.approvalRequest,
                        [
                            "prompt_id": .string("p1"), "execution_generation": .number(3),
                            "command": .string("rm -rf build"),
                        ]))
                #expect(await eventually { chat.store.pendingApproval != nil && voice.approval != nil })
                #expect(voice.approval?.serverRequestID == nil)

                // Hold voice's answer in flight: the settle, not the reply,
                // must close the sheet.
                let gate = CallGate()
                launch.service.promptResponseGate = gate
                voice.respondApproval(choice: "once")
                await gate.waitUntilEntered()
                guard let answered = launch.service.respondedApprovals.first else {
                    await gate.release()
                    await voice.awaitPromptResponse()
                    Issue.record("No approval response reached the service")
                    return
                }
                #expect(answered.requestID == "p1")
                #expect(answered.executionGeneration == 3)
                #expect(!launch.service.promptResponses.contains {
                    if case .requestAnswer = $0 { return true }
                    return false
                })

                await h.model.handleUpdateForTesting(
                    promptEvent(GatewayEvent.Kind.approvalSettled, ["prompt_id": .string("p1")]))
                #expect(voice.approval == nil, "voice kept the settled prompt")
                #expect(await eventually { chat.store.pendingApproval == nil }, "the chat kept the card")

                await gate.release()
                await voice.awaitPromptResponse()
                #expect(settles.values.isEmpty, "a prompt-id answer went through the server-request fan-out")
            }
        }

        @Test func promptIDClarifySettledClearsVoiceAndChat() async throws {
            try await withVoiceHost(ids: [0: "a"]) { h in
                let chat = try await resumedChat(h.model, "stored-a")
                await h.model.startVoice(session("a"))
                try #require(h.voices.launches.count > 0)
                let launch = h.voices.launches[0]
                let voice = launch.controller
                let settles = recordSettles(voice)

                await h.model.handleUpdateForTesting(
                    promptEvent(
                        GatewayEvent.Kind.clarifyRequest,
                        [
                            "prompt_id": .string("p1"), "execution_generation": .number(4),
                            "question": .string("Which branch?"),
                        ]))
                #expect(await eventually { chat.store.pendingClarify != nil && voice.clarify != nil })
                #expect(voice.clarify?.serverRequestID == nil)

                let gate = CallGate()
                launch.service.promptResponseGate = gate
                voice.respondClarify(answer: "main")
                await gate.waitUntilEntered()
                guard let answered = launch.service.respondedClarifies.first else {
                    await gate.release()
                    await voice.awaitPromptResponse()
                    Issue.record("No clarification response reached the service")
                    return
                }
                #expect(answered.requestID == "p1")
                #expect(answered.executionGeneration == 4)
                #expect(!launch.service.promptResponses.contains {
                    if case .requestAnswer = $0 { return true }
                    return false
                })

                await h.model.handleUpdateForTesting(
                    promptEvent(GatewayEvent.Kind.clarifySettled, ["prompt_id": .string("p1")]))
                #expect(voice.clarify == nil, "voice kept the settled prompt")
                #expect(await eventually { chat.store.pendingClarify == nil }, "the chat kept the card")

                await gate.release()
                await voice.awaitPromptResponse()
                #expect(settles.values.isEmpty, "a prompt-id answer went through the server-request fan-out")
            }
        }

        // MARK: Shared level meter (R25)

        /// R25 `delayedCleanupCannotTakeTheLevelMeterFromTheReplacement` and
        /// `anotherFixtureCanOwnTheMeterWhenR25CleanupReturns`, through the
        /// host: a superseded controller's late teardown leaves the
        /// replacement's meter alone.
        ///
        /// As in R25, the assertions are on the capture service itself, not
        /// on the ownership bookkeeping alone: an unconditional
        /// `setLevelHandler(nil)` leaves `hasLevelHandler == false`.
        @Test func delayedCleanupCannotTakeTheLevelMeterFromTheReplacement() async throws {
            try await withVoiceHost(ids: [0: "a", 1: "b"]) { h in
                await h.model.startVoice(session("a"))
                try #require(h.voices.launches.count > 0)
                let superseded = h.voices.launches[0].controller
                #expect(ConversationController.levelMeterOwner === superseded)
                #expect(AudioCaptureService.shared.hasLevelHandler)

                await h.model.startVoice(session("b"))
                await h.model.pendingVoiceTeardown?.value
                try #require(h.voices.launches.count > 1)
                let replacement = h.voices.launches[1].controller
                #expect(ConversationController.levelMeterOwner === replacement)
                #expect(AudioCaptureService.shared.hasLevelHandler)

                await superseded.teardown()
                #expect(ConversationController.levelMeterOwner === replacement)
                #expect(AudioCaptureService.shared.hasLevelHandler)

                h.model.endVoice()
                await h.model.pendingVoiceTeardown?.value
                #expect(ConversationController.levelMeterOwner == nil)
                #expect(!AudioCaptureService.shared.hasLevelHandler)
            }
        }
    }
}

/// Server request ids the voice conversation reported settled.
private final class SettleLog: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [String] = []
    var values: [String] { lock.withLock { ids } }
    func append(_ id: String) { lock.withLock { ids.append(id) } }
}

/// The connection phase a scripted close saw, read from the test.
private final class PhaseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var phase: HermesConnection.Phase?
    var value: HermesConnection.Phase? { lock.withLock { phase } }
    func set(_ phase: HermesConnection.Phase) { lock.withLock { self.phase = phase } }
}

@MainActor
func withVoiceHost(
    ids: [Int: String] = [:], gates: [Int: CallGate] = [:],
    failOpen: Bool = false, includeRecent: Bool = false,
    configure: (AppModel) -> Void = { _ in },
    _ body: @MainActor (SharedMeterTests.VoiceHostTests.Harness) async throws -> Void
) async throws {
    let host = SharedMeterTests.VoiceHostTests()
    let harness = try await host.connected(
        ids: ids, gates: gates, failOpen: failOpen, includeRecent: includeRecent, configure: configure)
    do {
        try await body(harness)
    } catch {
        for gate in gates.values { await gate.release() }
        await host.finish(harness)
        throw error
    }
    await host.finish(harness)
}
