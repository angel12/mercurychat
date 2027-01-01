import ChatCore
import Foundation
import MercuryKit
import Testing

/// Drafts outlive the app: a second `AppModel` on the same folder stands for
/// the next launch.
@MainActor
@Suite(.serialized)
struct SavedDraftTests {
    private static let tokens = KeychainTokenStore(service: "com.mercury.tokens.tests")
    private let root = FileManager.default.temporaryDirectory.appending(path: "drafts-\(UUID().uuidString)")

    private func server(holding gate: TestReplyGate? = nil) async throws -> (HermesTestServer, ServerEndpoint) {
        let server = try await HermesTestServer.start(
            rpcHold: { method, _ in method == "prompt.submit" ? gate : nil },
            rpcReply: { method, params in
                switch method {
                case "session.create": .result(["session_id": "run-new", "stored_session_id": "stored-new"])
                case "session.resume":
                    .result([
                        "session_id": .string("run-\(params["session_id"]?.stringValue ?? "")"),
                        "resumed": params["session_id"] ?? .null,
                    ])
                default: .result([:])
                }
            }
        ) { request in
            request.path == "/api/status"
                ? TestHTTPResponse(200, #"{"auth_required": false}"#) : TestHTTPResponse(200, #"{"messages": []}"#)
        }
        return (server, try ServerEndpoint.parse("http://127.0.0.1:\(server.port)").endpoint)
    }

    private func launch(_ endpoint: ServerEndpoint) async throws -> AppModel {
        let model = AppModel(tokenStore: Self.tokens, draftStore: DraftStore(root: root))
        model.draftSaveDelay = .milliseconds(20)
        try await connect(model, endpoint)
        return model
    }

    private func connect(_ model: AppModel, _ endpoint: ServerEndpoint) async throws {
        await model.connect(endpoint: endpoint, credentials: nil)
        try #require(await eventually { if case .ready = model.phase { true } else { false } })
    }

    private func session(_ id: String) throws -> SessionSummary {
        try #require(SessionSummary(json: .object(["session_id": .string(id)])))
    }

    private func chat(_ model: AppModel, _ id: String) async throws -> ChatController {
        let chat = try #require(model.openChat(profile: nil))
        await chat.begin(.resume(try session(id)))
        try #require(chat.runtimeID != nil)
        return chat
    }

    private func newChat(_ model: AppModel, cwd: String? = nil) async throws -> ChatController {
        let chat = try #require(model.openChat(profile: nil))
        await chat.begin(.create(cwd: cwd, title: nil))
        return chat
    }

    /// The records on disk. Not through a second store: loading deletes a
    /// folder the first is still filling.
    private func saved() -> [DraftStore.Record] {
        let found = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }
        return (found ?? []).filter { $0.lastPathComponent == "draft.json" }
            .compactMap { try? JSONDecoder().decode(DraftStore.Record.self, from: Data(contentsOf: $0)) }
            .sorted { $0.order < $1.order }
    }

    /// Whether the drafts on disk come to be `texts`.
    private func saves(_ texts: [String]) async -> Bool {
        await eventually { saved().map(\.text) == texts }
    }

    @Test func draftsAreThereAfterTheAppQuits() async throws {
        let (server, endpoint) = try await server()
        defer { server.stop(); try? FileManager.default.removeItem(at: root) }
        let quote = try #require(ReplyTarget(author: .user, text: "the question", messageID: "m", rowID: 7))
        let first = try await launch(endpoint)
        let open = try await chat(first, "stored-a")
        open.composerText = "half a thought"
        open.replyTarget = quote
        open.attachments.items = [
            PendingAttachment(id: "../n", filename: "n.png", data: Data([1, 2]), thumbnail: Data([3])),
            PendingAttachment(id: "clip", filename: "c.mp3", data: Data([4]), kind: .audio),
        ]
        let closed = try await newChat(first, cwd: "/work")
        closed.composerText = "first words"
        await first.closeChat(closed)?.value
        first.appWillTerminate()

        let next = try await launch(endpoint)
        defer { first.disconnect(); next.disconnect() }
        #expect(try await chat(next, "stored-b").draft == nil)
        let restored = try await chat(next, "stored-a")
        #expect(restored.composerText == "half a thought" && restored.replyTarget == quote)
        #expect(restored.attachments.items.map(\.data) == [Data([1, 2]), Data([4])])
        #expect(restored.attachments.items.map(\.filename) == ["n.png", "c.mp3"])
        #expect(restored.attachments.items.map(\.kind) == [.image, .audio])
        #expect(restored.attachments.items.first?.thumbnail == Data([3]))
        #expect(await eventually { restored.attachments.items.last?.localURL != nil })
        let clip = try #require(restored.attachments.items.last?.localURL)
        #expect(try Data(contentsOf: clip) == Data([4]))
        #expect(try await newChat(next).composerText.isEmpty)
        #expect(try await newChat(next, cwd: "/work").composerText == "first words")
    }

    /// Nothing but typing: no close, no quit.
    @Test func changesAreSavedAsTheyHappen() async throws {
        let (server, endpoint) = try await server()
        defer { server.stop(); try? FileManager.default.removeItem(at: root) }
        let model = try await launch(endpoint)
        defer { model.disconnect() }
        let chat = try await chat(model, "stored-a")
        for text in ["one", "one two"] {
            chat.composerText = text
            #expect(await saves([text]))
        }
        // The session it's in counts too.
        #expect(saved().first?.key.storedIDs == ["stored-a"])
        chat.sendComposer()
        #expect(await saves([]))
        chat.composerText = "three"
        #expect(await saves(["three"]))
        // Nothing closes this chat: no window shows it.
        await model.deleteSession(try session("stored-a"))
        #expect(await saves([]))
    }

    @Test(arguments: [false, true])
    func leavingAServerKeepsAVoiceMessageBeingRecorded(byConnectingAgain: Bool) async throws {
        let (server, endpoint) = try await server()
        defer { server.stop(); try? FileManager.default.removeItem(at: root) }
        let model = try await launch(endpoint)
        let chat = try await chat(model, "stored-a")
        let clock = VoiceMessageRecorderTests.Clock()
        chat.voiceMessage = VoiceMessageRecorder(
            capture: VoiceMessageRecorderTests.Microphone(),
            microphone: VoiceMessageRecorderTests.Permission(answer: .granted),
            now: { clock.date += 3; return clock.date })
        await chat.recordVoiceMessage()
        if byConnectingAgain {
            await model.connect(endpoint: endpoint, credentials: nil)
        } else {
            await model.leaveServer()
            #expect(!model.isConnected)
        }
        defer { model.disconnect() }
        #expect(await eventually { saved().first?.files.map(\.filename) == [VoiceMessageRecorder.filename] })
    }

    @Test func eachServerKeepsItsDraftsUntilItIsForgotten() async throws {
        let (server, endpoint) = try await server()
        let (other, otherEndpoint) = try await self.server()
        defer { server.stop(); other.stop(); try? FileManager.default.removeItem(at: root) }
        let model = try await launch(endpoint)
        defer { model.disconnect() }
        try await newChat(model).composerText = "mine"
        #expect(!model.hasWorkAtRisk)
        try await connect(model, otherEndpoint)
        #expect(try await newChat(model).composerText.isEmpty)
        try await connect(model, endpoint)
        #expect(try await newChat(model).composerText == "mine")

        model.forgetServer(.init(urlString: endpoint.key))
        #expect(!model.isConnected)
        try await connect(model, endpoint)
        #expect(try await newChat(model).composerText.isEmpty)
    }

    @Test func aDraftThatCannotBeSavedIsAtRisk() async throws {
        let (server, endpoint) = try await server()
        defer { server.stop(); try? FileManager.default.removeItem(at: root) }
        let model = try await launch(endpoint)
        defer { model.disconnect() }
        let chat = try await newChat(model)
        try Data().write(to: root)
        chat.composerText = "stuck"
        #expect(await eventually { model.hasWorkAtRisk })
        try FileManager.default.removeItem(at: root)
        chat.composerText = "stuck no more"
        #expect(await eventually { !model.hasWorkAtRisk })
        #expect(saved().map(\.text) == ["stuck no more"])
        chat.attachments.reserveSlots(1)
        #expect(model.hasWorkAtRisk)
        chat.attachments.endPreparation()

        // An older version left by a failed save goes with the draft.
        let id = try #require(saved().first?.id.uuidString)
        let folder = try #require(
            FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first).appending(path: id)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        chat.composerText = "never written"
        #expect(await eventually { model.hasWorkAtRisk })
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        chat.composerText = ""
        #expect(await saves([]))
    }

    /// The app may stop before a new chat's first message arrives, and then
    /// only the next new chat can show what was typed after it.
    @Test func aDraftUnderAFirstMessageStillGoingOutIsNotStranded() async throws {
        let gate = TestReplyGate()
        let (server, endpoint) = try await server(holding: gate)
        defer { gate.open(); server.stop(); try? FileManager.default.removeItem(at: root) }
        let model = try await launch(endpoint)
        defer { model.disconnect() }
        let chat = try await newChat(model)
        chat.composerText = "first"
        chat.sendComposer()
        try #require(await gate.reached.wait())
        chat.composerText = "second"
        #expect(await saves(["second"]))
        #expect(saved().first?.key.newChat != nil)
        gate.open()
        #expect(await eventually { saved().first.map { $0.key.newChat == nil } ?? false })
    }

    // MARK: On disk

    private func record(_ id: UUID, _ text: String, files: [PendingAttachment] = []) -> DraftStore.Record {
        .init(
            id: id, order: 0, key: .init(storedIDs: ["s"]), text: text,
            files: files.map { .init(id: $0.id, filename: $0.filename, kind: $0.kind) })
    }

    private func save(_ store: DraftStore, _ record: DraftStore.Record, _ files: [PendingAttachment] = []) async -> Bool {
        await withCheckedContinuation { done in
            store.save([(record, files)], server: "s") { done.resume(returning: $0) }
        }
    }

    private func contents() throws -> [String: Date] {
        let found = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var dates: [String: Date] = [:]
        for case let url as URL in found where !url.hasDirectoryPath {
            dates[url.lastPathComponent] =
                try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        }
        return dates
    }

    @Test func typingLeavesTheFilesAloneAndRemovedOnesAreDeleted() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DraftStore(root: root)
        let id = UUID()
        let file = PendingAttachment(id: "f", filename: "f.txt", data: Data([1]), kind: .file)
        #expect(await save(store, record(id, "a", files: [file]), [file]))
        let before = try contents()
        #expect(before.count == 2)
        #expect(try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #expect(await save(store, record(id, "ab", files: [file]), [file]))
        let after = try contents()
        #expect(after.filter { $0.key != "draft.json" } == before.filter { $0.key != "draft.json" })
        #expect(after["draft.json"] != before["draft.json"])

        // Bytes read back stay valid once their file is gone.
        let next = DraftStore(root: root)
        let restored = try #require(await next.load(server: "s").first?.files.first)
        #expect(await save(next, record(id, "ab")))
        #expect(try contents().keys.sorted() == ["draft.json"])
        #expect(restored.data == Data([1]))
    }

    @Test func aDraftThatCannotBeReadIsLeftAndAnUnfinishedOneIsNot() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let unreadable = UUID(), unfinished = UUID()
        let store = DraftStore(root: root)
        #expect(await save(store, record(unreadable, "a")))
        let server = try #require(
            FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first)
        let json = server.appending(path: "\(unreadable.uuidString)/draft.json")
        try Data("?".utf8).write(to: json)
        // So is one with a file that can't be read.
        let locked = UUID()
        let file = PendingAttachment(id: "f", filename: "f.txt", data: Data([1]), kind: .file)
        #expect(await save(DraftStore(root: root), record(locked, "c", files: [file]), [file]))
        let lockedFolder = server.appending(path: locked.uuidString)
        for name in try FileManager.default.contentsOfDirectory(atPath: lockedFolder.path) where name != "draft.json" {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0], ofItemAtPath: lockedFolder.appending(path: name).path)
        }
        let folder = server.appending(path: unfinished.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let next = DraftStore(root: root)
        #expect(await next.load(server: "s").isEmpty)
        #expect(await save(next, record(UUID(), "b")))
        #expect(FileManager.default.fileExists(atPath: json.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: lockedFolder.path).count == 2)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }
}
