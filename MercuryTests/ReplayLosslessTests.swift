import ChatCore
import Foundation
import MercuryKit
import Testing

/// Issue #93: a reconnect replay is applied *instead of* a full re-hydrate,
/// so it must be provably every event after the watermark. Chat checked only
/// `truncated` and an optional epoch mismatch, and accepted an evicted ring
/// (empty, `truncated: false`, `latest_seq` below the watermark), holes,
/// frames for another session, malformed batches and a missing epoch. And
/// once it did fall back, the stale watermark survived the same-runtime
/// resume, so the renumbered events after it were silently dropped.
@Suite("Replay lossless gate", .timeLimit(.minutes(1)))
@MainActor
struct ReplayLosslessTests {
    final class Script: @unchecked Sendable {
        let replay: JSONValue
        /// `replay_epoch` of each `session.resume` answer in turn (the last
        /// repeats); empty = a legacy resume without one.
        let resumeEpochs: [String]
        private let lock = NSLock()
        private var resumes = 0
        init(replay: JSONValue, resumeEpochs: [String] = []) {
            self.replay = replay
            self.resumeEpochs = resumeEpochs
        }

        func respond(method: String) -> JSONValue? {
            let info: JSONValue = ["desktop_contract": 8]
            switch method {
            case "session.create":
                return ["session_id": "rt-probe", "info": info]
            case "session.resume":
                let nth = lock.withLock {
                    resumes += 1
                    return resumes
                }
                var result: [String: JSONValue] = [
                    "session_id": "rt-1", "stored_session_id": "stored-1", "info": info]
                if let epoch = resumeEpochs.isEmpty
                    ? nil : resumeEpochs[min(nth, resumeEpochs.count) - 1]
                {
                    result["replay_epoch"] = .string(epoch)
                }
                return .object(result)
            case "session.events.since":
                return replay
            default:
                return .object([:])
            }
        }
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func bump() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    /// One replayed frame as the gateway sends it inside `events`.
    nonisolated private static func frame(
        _ seq: Int, _ type: String = GatewayEvent.Kind.sessionInfo,
        _ payload: JSONValue = ["running": false], session: String = "rt-1",
        sessionEpoch: String? = nil
    ) -> JSONValue {
        var frame: [String: JSONValue] = [
            "type": .string(type), "session_id": .string(session), "seq": .number(Double(seq)),
            "payload": payload]
        if let sessionEpoch { frame["replay_epoch"] = .string(sessionEpoch) }
        return .object(frame)
    }

    /// `sessionEpoch` makes it a canonical authority's window: its
    /// `replay_epoch` (and `epoch`) is the session's own numbering.
    nonisolated private static func batch(
        _ events: [JSONValue], latest: Int, epoch: String? = "e1", count: Int? = nil,
        sessionEpoch: String? = nil, snapshotRequired: Bool? = nil
    ) -> JSONValue {
        var result: [String: JSONValue] = [
            "events": .array(events), "latest_seq": .number(Double(latest)),
            "truncated": false, "count": .number(Double(count ?? events.count)),
        ]
        if let epoch { result["epoch"] = .string(epoch) }
        if let sessionEpoch {
            result["replay_epoch"] = .string(sessionEpoch)
            result["last_sequence"] = .number(Double(latest))
        }
        if let snapshotRequired { result["snapshot_required"] = .bool(snapshotRequired) }
        return .object(result)
    }

    /// An unsafe replay answer, and whether `gateway.ready` taught the
    /// controller an epoch before the drop.
    struct UnsafeCase: CustomTestStringConvertible, Sendable {
        var name: String
        var replay: JSONValue
        var knownEpoch: String? = "e1"
        /// Resumes in all: the initial one, the replay's rebind (skipped when
        /// there is no epoch to replay under), and the full-path fallback.
        var resumes: Int { knownEpoch == nil ? 2 : 3 }
        var testDescription: String { name }
    }

    nonisolated static let unsafeCases: [UnsafeCase] = [
        // Ring evicted: the counter restarts at 1 and `truncated` reads false
        // because the ring is simply gone. latest_seq 0 < watermark 10.
        UnsafeCase(name: "evicted ring", replay: batch([], latest: 0)),
        UnsafeCase(name: "seq gap", replay: batch([frame(11), frame(13)], latest: 13)),
        UnsafeCase(name: "missing tail", replay: batch([frame(11)], latest: 12)),
        UnsafeCase(
            name: "other session", replay: batch([frame(11, session: "rt-other")], latest: 11)),
        UnsafeCase(
            name: "count mismatch", replay: batch([frame(11)], latest: 11, count: 2)),
        UnsafeCase(name: "mismatched epoch", replay: batch([frame(11)], latest: 11, epoch: "e2")),
        UnsafeCase(name: "missing batch epoch", replay: batch([frame(11)], latest: 11, epoch: nil)),
        UnsafeCase(
            name: "no known epoch", replay: batch([frame(11)], latest: 11), knownEpoch: nil),
    ]

    @MainActor private struct Harness {
        var chat: ChatController
        var server: HermesTestServer
        var historyFetches: Counter
        /// History-handler hits from the initial resume (exactly one).
        var fetchesBeforeDrop = 0
        /// Stamped as `replay_epoch` on delivered frames (canonical server).
        var sessionEpoch: String? = nil
        var cleanup: () -> Void

        var refetchedHistory: Bool { historyFetches.count > fetchesBeforeDrop }

        var resumes: Int { server.rpcRequests.filter { $0.method == "session.resume" }.count }

        func replies() -> [String] {
            chat.store.items.compactMap { item -> String? in
                if case .assistant(let message) = item { return message.text }
                return nil
            }
        }

        func deliverTurn(_ text: String, from seq: Int) {
            func event(_ type: String, _ payload: JSONValue, _ seq: Int) -> GatewayEvent {
                GatewayEvent(
                    type: type, sessionID: "rt-1", payload: payload, seq: seq,
                    replayEpoch: sessionEpoch)
            }
            chat.handle(event: event(GatewayEvent.Kind.messageStart, [:], seq))
            chat.handle(event: event(GatewayEvent.Kind.messageDelta, ["text": .string(text)], seq + 1))
            chat.handle(
                event: event(GatewayEvent.Kind.messageComplete, ["text": .string(text)], seq + 2))
            chat.handle(event: event(GatewayEvent.Kind.sessionInfo, ["running": false], seq + 3))
        }
    }

    /// Resume "stored-1", reach watermark 10, then reconnect against `replay`.
    private func reconnect(
        replay: JSONValue, knownEpoch: String?, sessionEpoch: String? = nil,
        resumeEpochs: [String] = []
    ) async throws -> Harness {
        let harness = try await prepare(
            replay: replay, knownEpoch: knownEpoch, sessionEpoch: sessionEpoch,
            resumeEpochs: resumeEpochs)
        await harness.chat.connectionBecameReady(isReconnect: true)
        return harness
    }

    /// Connect, open a chat, resume "stored-1" and reach watermark 10.
    /// `knownEpoch` hands the chat a `gateway.ready` directly; `serverEpoch`
    /// is what the server's own `gateway.ready` carries on each socket —
    /// which, as in the app, lands before any chat exists.
    private func prepare(
        replay: JSONValue, knownEpoch: String?, serverEpoch: String? = nil,
        sessionEpoch: String? = nil, resumeEpochs: [String] = []
    ) async throws -> Harness {
        let script = Script(replay: replay, resumeEpochs: resumeEpochs)
        let historyFetches = Counter()
        let server = try await HermesTestServer.start(
            rpc: { method, _ in script.respond(method: method) },
            replayEpoch: serverEpoch
        ) { request in
            switch (request.method, request.path) {
            case ("GET", "/api/status"):
                return TestHTTPResponse(200, #"{"auth_required": false}"#)
            case ("GET", let path) where path.hasPrefix("/api/sessions/stored-1/messages"):
                historyFetches.bump()
                return TestHTTPResponse(200, #"{"messages": []}"#)
            default:
                return TestHTTPResponse(200, "{}")
            }
        }
        let endpoint = try ServerEndpoint.parse("http://127.0.0.1:\(server.port)").endpoint
        let store = KeychainTokenStore(service: "com.mercury.tokens.tests")
        let model = AppModel(tokenStore: store)
        let cleanup = {
            model.disconnect()
            server.stop()
            try? store.deleteToken(for: endpoint)
        }
        await model.connect(endpoint: endpoint, credentials: nil)
        let ready = await eventually {
            if case .ready = model.phase { return true }
            return false
        }
        guard ready, let chat = model.openChat(profile: nil) else {
            cleanup()
            throw CancellationError()
        }
        if let knownEpoch {
            chat.handle(
                event: GatewayEvent(
                    type: GatewayEvent.Kind.gatewayReady, sessionID: nil,
                    payload: ["replay_epoch": .string(knownEpoch)]))
        }
        let summary = try #require(SessionSummary(json: ["id": "stored-1"]))
        await chat.begin(.resume(summary))
        var harness = Harness(
            chat: chat, server: server, historyFetches: historyFetches,
            sessionEpoch: sessionEpoch, cleanup: cleanup)
        try #require(chat.runtimeID == "rt-1")
        try #require(harness.resumes == 1)
        harness.fetchesBeforeDrop = historyFetches.count
        try #require(harness.fetchesBeforeDrop == 1)
        harness.deliverTurn("before the drop", from: 7)
        try #require(await eventually(within: 2) { harness.replies() == ["before the drop"] })
        return harness
    }

    @Test(arguments: unsafeCases)
    func anUnsafeReplayFallsBackAndKeepsLaterEvents(_ unsafe: UnsafeCase) async throws {
        let harness = try await reconnect(replay: unsafe.replay, knownEpoch: unsafe.knownEpoch)
        defer { harness.cleanup() }

        // Fallback = the full path: another resume after any replay rebind,
        // and an authoritative history re-fetch.
        #expect(harness.resumes == unsafe.resumes, "replay was accepted instead of falling back")
        #expect(harness.refetchedHistory, "no authoritative re-hydrate")

        // The same runtime came back with (possibly) fresh numbering: the old
        // watermark must not swallow its low seqs.
        harness.deliverTurn("after the fallback", from: 1)
        let landed = await eventually(within: 2) {
            harness.replies().contains("after the fallback")
        }
        #expect(landed, "a low-seq event after fallback was dropped: \(harness.replies())")
    }

    /// Control: a provably complete batch is still replayed, not re-hydrated.
    @Test func aLosslessReplayIsApplied() async throws {
        let text: JSONValue = ["text": "while away"]
        let replay = Self.batch(
            [
                Self.frame(11, GatewayEvent.Kind.messageStart, [:]),
                Self.frame(12, GatewayEvent.Kind.messageDelta, text),
                Self.frame(13, GatewayEvent.Kind.messageComplete, text),
                Self.frame(14),
            ], latest: 14)
        let harness = try await reconnect(replay: replay, knownEpoch: "e1")
        defer { harness.cleanup() }

        #expect(harness.resumes == 2)
        #expect(!harness.refetchedHistory)
        let landed = await eventually(within: 2) {
            harness.replies() == ["before the drop", "while away"]
        }
        #expect(landed, "replayed turn missing: \(harness.replies())")
        // The watermark advanced to the replay's tail: a duplicate is dropped.
        harness.deliverTurn("duplicate", from: 11)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(!harness.replies().contains("duplicate"))
    }

    /// The seqs 11…14 of a turn replayed while away, under `epoch`.
    nonisolated private static func awayTurn(epoch: String) -> JSONValue {
        let text: JSONValue = ["text": "while away"]
        return batch(
            [
                frame(11, GatewayEvent.Kind.messageStart, [:]),
                frame(12, GatewayEvent.Kind.messageDelta, text),
                frame(13, GatewayEvent.Kind.messageComplete, text),
                frame(14),
            ], latest: 14, epoch: epoch)
    }

    /// The app's order of events: the socket's `gateway.ready` lands before
    /// any chat exists (AppModel forwards events to open chats only),
    /// so the chat must learn the epoch its seqs are stamped under from the
    /// connection. A real drop then redials the same gateway, same epoch:
    /// the replay proves the gap and no re-hydrate is needed.
    @Test func aChatOpenedAfterConnectReplaysUnderTheSameEpoch() async throws {
        let harness = try await prepare(
            replay: Self.awayTurn(epoch: "e1"), knownEpoch: nil, serverEpoch: "e1")
        defer { harness.cleanup() }

        harness.server.dropSockets()
        // A real drop: the supervisor's jittered backoff, a redial and the
        // replay all run before this can hold — seconds on a loaded runner,
        // so take the standard deadline, not a tight one.
        let landed = await eventually {
            harness.replies() == ["before the drop", "while away"]
        }
        #expect(landed, "the replay was not used: \(harness.replies())")
        try? await Task.sleep(for: .milliseconds(300))
        #expect(harness.resumes == 2, "expected only the replay's rebind")
        #expect(!harness.refetchedHistory, "a same-epoch reconnect re-hydrated")
    }

    /// Same, but the gateway restarted while we were away: the new socket's
    /// epoch differs from the one the watermark was taken under. That voids
    /// the watermark — even though the new gateway answers a replay under
    /// its OWN epoch — and later renumbered events still land.
    @Test func aChatOpenedAfterConnectFallsBackOnANewEpoch() async throws {
        let harness = try await prepare(
            replay: Self.awayTurn(epoch: "e2"), knownEpoch: nil, serverEpoch: "e1")
        defer { harness.cleanup() }

        harness.server.replayEpoch = "e2"
        harness.server.dropSockets()
        // AppModel runs connectionBecameReady before it forwards the new
        // socket's gateway.ready, so the replay may still be attempted (and
        // refused on the batch's epoch) before the watermark is voided —
        // hence "at least" the fallback resume, not an exact count. The
        // re-fetch is only ever the fallback's own (each request is counted
        // once), and it runs inside that resume's loading span, so this can't
        // hold while the replay is still out. A redial plus two resumes and a
        // fetch: the standard deadline, as above.
        let fellBack = await eventually {
            harness.resumes >= 2 && harness.refetchedHistory && !harness.chat.isLoading
        }
        #expect(fellBack, "no full resume after a gateway restart")
        #expect(!harness.replies().contains("while away"), "replayed across a gateway restart")

        harness.deliverTurn("after the restart", from: 1)
        let landed = await eventually(within: 2) {
            harness.replies().contains("after the restart")
        }
        #expect(landed, "a low-seq event after the restart was dropped: \(harness.replies())")
    }

    /// A canonical session authority's turn 11…14, numbered in the session's
    /// own epoch `S1`; `snapshotRequired` is its "cannot replay" answer.
    nonisolated private static func canonicalAwayTurn(snapshotRequired: Bool = false) -> JSONValue {
        let text: JSONValue = ["text": "while away"]
        return batch(
            snapshotRequired
                ? []
                : [
                    frame(11, GatewayEvent.Kind.messageStart, [:], sessionEpoch: "S1"),
                    frame(12, GatewayEvent.Kind.messageDelta, text, sessionEpoch: "S1"),
                    frame(13, GatewayEvent.Kind.messageComplete, text, sessionEpoch: "S1"),
                    frame(14, sessionEpoch: "S1"),
                ],
            latest: 14, epoch: "S1", sessionEpoch: "S1", snapshotRequired: snapshotRequired)
    }

    /// Hermes v1.0 relaying to the gateway's canonical authority: frames
    /// carry the session's own `replay_epoch`, and restarting `hermes serve`
    /// changes the process epoch (`gateway.ready`) while the session's
    /// numbering lives on. The replay is asked and validated under the
    /// session epoch, so no full resume or re-hydrate is needed.
    @Test func aCanonicalSessionReplaysUnderItsOwnEpoch() async throws {
        let harness = try await prepare(
            replay: Self.canonicalAwayTurn(), knownEpoch: nil, serverEpoch: "P1",
            sessionEpoch: "S1", resumeEpochs: ["S1"])
        defer { harness.cleanup() }

        harness.server.replayEpoch = "P2"
        harness.server.dropSockets()
        let landed = await eventually {
            harness.replies() == ["before the drop", "while away"]
        }
        #expect(landed, "the canonical replay was not used: \(harness.replies())")
        try? await Task.sleep(for: .milliseconds(300))
        let asked = harness.server.rpcRequests.filter { $0.method == "session.events.since" }
        #expect(asked.first?.params["replay_epoch"] == "S1")
        #expect(asked.first?.params["last_seen"] == 10)
        #expect(harness.resumes == 2, "expected only the replay's rebind")
        #expect(!harness.refetchedHistory, "a canonical replay re-hydrated")
    }

    /// `snapshot_required`: the authority cannot replay the cursor, so the
    /// chat takes the full resume.
    @Test func aCanonicalSnapshotRequiredFallsBack() async throws {
        let harness = try await reconnect(
            replay: Self.canonicalAwayTurn(snapshotRequired: true), knownEpoch: "P1",
            sessionEpoch: "S1", resumeEpochs: ["S1"])
        defer { harness.cleanup() }

        #expect(harness.resumes == 3, "replay was accepted instead of falling back")
        #expect(harness.refetchedHistory, "no authoritative re-hydrate")
        let asked = harness.server.rpcRequests.filter { $0.method == "session.events.since" }
        #expect(asked.first?.params["replay_epoch"] == "S1")
    }

    /// Rule 6: once the chat has seen a serve restart's new process epoch in
    /// `gateway.ready`, a session numbered by its own epoch keeps its
    /// watermark — the next reconnect still replays under that epoch.
    @Test func aNewProcessEpochKeepsACanonicalWatermark() async throws {
        let harness = try await prepare(
            replay: Self.canonicalAwayTurn(), knownEpoch: "P1", sessionEpoch: "S1",
            resumeEpochs: ["S1"])
        defer { harness.cleanup() }

        harness.chat.handle(
            event: GatewayEvent(
                type: GatewayEvent.Kind.gatewayReady, sessionID: nil,
                payload: ["replay_epoch": "P2"]))
        await harness.chat.connectionBecameReady(isReconnect: true)

        let asked = harness.server.rpcRequests.filter { $0.method == "session.events.since" }
        #expect(asked.first?.params["last_seen"] == 10)
        #expect(asked.first?.params["replay_epoch"] == "S1")
        #expect(harness.resumes == 2, "expected only the replay's rebind")
        #expect(!harness.refetchedHistory, "a new process epoch voided the canonical watermark")
        let landed = await eventually(within: 2) {
            harness.replies() == ["before the drop", "while away"]
        }
        #expect(landed, "the canonical replay was not used: \(harness.replies())")
    }

    /// The rebinding resume reports a new session epoch: the session's
    /// numbering restarted, so the old cursor cannot be replayed.
    @Test func aRebindUnderANewSessionEpochFallsBack() async throws {
        let harness = try await reconnect(
            replay: Self.canonicalAwayTurn(), knownEpoch: "P1", sessionEpoch: "S1",
            resumeEpochs: ["S1", "S2"])
        defer { harness.cleanup() }

        #expect(harness.resumes == 3, "replay was accepted across a session epoch change")
        #expect(harness.refetchedHistory, "no authoritative re-hydrate")
        #expect(!harness.replies().contains("while away"))
    }
}
