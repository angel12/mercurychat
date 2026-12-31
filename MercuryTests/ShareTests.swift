import ChatCore
import Foundation
import MercuryKit
import Testing
import UniformTypeIdentifiers

/// What the share extension saves, and how the app puts it in a chat.
@MainActor
@Suite("Sharing from other apps", .serialized, .timeLimit(.minutes(1)))
struct ShareTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: "share-\(UUID().uuidString)")
    private var inbox: ShareInbox { ShareInbox(root: root.appending(path: "inbox")) }

    private func cleanUp() { try? FileManager.default.removeItem(at: root) }

    private func names(in inbox: ShareInbox) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: inbox.root.path)) ?? []
    }

    @discardableResult
    private func add(_ text: String = "", files: [String] = [], date: Date = .now) throws -> ShareInbox.Share {
        var unfinished = try inbox.start()
        for file in files {
            let url = try unfinished.destination(for: file)
            try Data(file.utf8).write(to: url)
            unfinished.added(url)
        }
        return try inbox.finish(unfinished, text: text, now: date)
    }

    // MARK: The inbox

    @Test func onlyFinishedSharesAreOfferedOldestFirst() throws {
        defer { cleanUp() }
        let newer = try add("newer", date: Date(timeIntervalSince1970: 200))
        let older = try add("older", files: ["a.txt", "a.txt"], date: Date(timeIntervalSince1970: 100))
        _ = try inbox.start()
        #expect(inbox.pending() == [older, newer])
        #expect(inbox.urls(of: older).map(\.lastPathComponent) == ["a.txt", "a.txt"])
        #expect(Set(inbox.urls(of: older)).count == 2)
        inbox.remove(older.id)
        #expect(inbox.pending() == [newer])
    }

    @Test func onlyOldUnfinishedSharesAreCleanedUp() throws {
        defer { cleanUp() }
        _ = try inbox.start(now: Date(timeIntervalSinceNow: -7200))
        _ = try inbox.start()
        let finished = try add("kept")
        inbox.removeAbandoned()
        #expect(names(in: inbox).filter { $0.hasPrefix("unfinished-") }.count == 1)
        #expect(inbox.pending() == [finished])
    }

    @Test func aFilenameCannotLeaveItsFolder() throws {
        defer { cleanUp() }
        let unfinished = try inbox.start()
        #expect(try unfinished.destination(for: "../../x").lastPathComponent == "..-..-x")
        #expect(try unfinished.destination(for: "..").lastPathComponent == "file")
    }

    // MARK: The extension's import

    private func file(_ name: String, _ data: Data = Data([1, 2, 3])) throws -> URL {
        let folder = root.appending(path: "source-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: name)
        try data.write(to: url)
        return url
    }

    private func fileProvider(_ name: String, type: UTType, _ data: Data = Data([1, 2, 3])) throws -> NSItemProvider {
        let url = try file(name, data)
        let provider = NSItemProvider()
        provider.suggestedName = name
        provider.registerFileRepresentation(
            forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all
        ) { completion in
            completion(url, false, nil)
            return nil
        }
        return provider
    }

    @Test func aPageIsItsTitleAndLinkOnce() async throws {
        defer { cleanUp() }
        let link = NSItemProvider(object: NSURL(string: "https://example.com/a")!)
        let outcome = try await ShareImporter(inbox: inbox).save([link], captions: ["An article"])
        #expect(outcome.share.text == "An article\nhttps://example.com/a")
        #expect(outcome.share.files.isEmpty && outcome.problems.isEmpty)
        #expect(ShareImporter.joined(["https://a.b", " See https://a.b \n", ""]) == "See https://a.b")
        #expect(ShareImporter.joined(["Meeting notes", "Meeting", "Meeting"]) == "Meeting notes\nMeeting")
        #expect(ShareImporter.joined(["Not https://a.b/12", "https://a.b/1"]) == "Not https://a.b/12\nhttps://a.b/1")
    }

    @Test func sharedTextIsTextAndATextFileIsAFile() async throws {
        defer { cleanUp() }
        let text = NSItemProvider(object: "hello" as NSString)
        let note = try fileProvider("notes.txt", type: .plainText, Data("in a file".utf8))
        let outcome = try await ShareImporter(inbox: inbox).save([text, note], captions: [])
        #expect(outcome.share.text == "hello")
        let url = try #require(inbox.urls(of: outcome.share).first)
        #expect(url.lastPathComponent.hasSuffix(".txt"))
        #expect(try Data(contentsOf: url) == Data("in a file".utf8))
    }

    @Test func filesAreCopiedAndWhatDoesNotFitIsReported() async throws {
        defer { cleanUp() }
        let direct = NSItemProvider()
        let url = try file("report.csv", Data([9]))
        direct.registerObject(url as NSURL, visibility: .all)
        let photo = try fileProvider("photo.jpeg", type: .jpeg)
        let big = try fileProvider("big.pdf", type: .pdf, Data(count: 20))
        var importer = ShareImporter(inbox: inbox)
        importer.maxFileBytes = 10
        let outcome = try await importer.save([direct, photo, big], captions: [])
        #expect(try inbox.urls(of: outcome.share).map { try Data(contentsOf: $0) } == [Data([9]), Data([1, 2, 3])])
        #expect(outcome.share.files.first == "0/report.csv")
        #expect(outcome.problems.count == 1)
        guard case .tooLarge = outcome.problems.first else { Issue.record("not too large"); return }
    }

    @Test func aPDFTheComposerWouldRefuseIsRefusedHere() async throws {
        defer { cleanUp() }
        let url = try file("big.pdf", Data())
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(ComposerAttachments.maxPDFBytes + 1))
        try handle.close()
        let provider = NSItemProvider()
        provider.registerObject(url as NSURL, visibility: .all)
        await #expect(throws: ShareImporter.Failure.tooLarge("big.pdf", megabytes: 50)) {
            try await ShareImporter(inbox: inbox).save([provider], captions: [])
        }
    }

    @Test func aSixthFileIsLeftOut() async throws {
        defer { cleanUp() }
        let photos = try (0..<6).map { try fileProvider("\($0).png", type: .png) }
        let outcome = try await ShareImporter(inbox: inbox).save(photos, captions: [])
        #expect(outcome.share.files.count == 5 && outcome.problems == [.tooMany])
    }

    @Test func nothingUsableLeavesNothingBehind() async throws {
        defer { cleanUp() }
        await #expect(throws: ShareImporter.Failure.nothing) {
            try await ShareImporter(inbox: inbox).save([NSItemProvider()], captions: [" "])
        }
        #expect(names(in: inbox).isEmpty)
    }

    // MARK: Into a chat

    private static let tokens = KeychainTokenStore(service: "com.mercury.tokens.tests")

    private func launch(drafts: Bool = true) async throws -> (HermesTestServer, AppModel, WindowNavigation) {
        let server = try await HermesTestServer.start(rpcReply: { method, params in
            switch method {
            case "session.create": .result(["session_id": "run-new", "stored_session_id": "stored-new"])
            case "session.resume":
                .result([
                    "session_id": .string("run-\(params["session_id"]?.stringValue ?? "")"),
                    "resumed": params["session_id"] ?? .null,
                ])
            default: .result([:])
            }
        }) { request in
            request.path == "/api/status"
                ? TestHTTPResponse(200, #"{"auth_required": false}"#) : TestHTTPResponse(200, #"{"messages": []}"#)
        }
        let model = AppModel(
            tokenStore: Self.tokens, draftStore: drafts ? DraftStore(root: root.appending(path: "drafts")) : nil,
            shareInbox: inbox)
        model.draftSaveDelay = .milliseconds(20)
        let navigation = WindowNavigation()
        model.register(navigation)
        await model.connect(
            endpoint: try ServerEndpoint.parse("http://127.0.0.1:\(server.port)").endpoint, credentials: nil)
        try #require(await eventually { if case .ready = model.phase { true } else { false } })
        return (server, model, navigation)
    }

    private func session(_ id: String) throws -> SessionSummary {
        try #require(SessionSummary(json: .object(["session_id": .string(id)])))
    }

    private func chat(_ model: AppModel, _ id: String) async throws -> ChatController {
        let chat = try #require(model.openChat(profile: nil))
        await chat.begin(.resume(try session(id)))
        return chat
    }

    @Test func aShareJoinsTheChatsOwnDraftAndThenLeavesTheInbox() async throws {
        let (server, model, navigation) = try await launch()
        defer { model.disconnect(); server.stop(); cleanUp() }
        let earlier = try await chat(model, "a")
        earlier.composerText = "look at this:"
        await model.closeChat(earlier)?.value
        try add("https://example.com", files: ["data.csv", "data.csv"])

        model.offerShare(in: navigation)
        try #require(navigation.shareOffer != nil)
        let route = AppModel.Route.session(try session("a"))
        model.sendShare(to: route, in: navigation)
        #expect(navigation.route == route && navigation.shareOffer == nil)
        // Until it's there, neither it nor a newer one is offered.
        let newer = try add("newer")
        model.offerShare(in: navigation)
        #expect(navigation.shareOffer == nil)

        let opened = try await chat(model, "a")
        await model.deliverShare(to: opened, in: navigation)
        #expect(opened.composerText == "look at this:\nhttps://example.com")
        #expect(opened.attachments.items.map(\.filename) == ["data.csv", "data.csv"])
        #expect(opened.attachments.items.first?.data == Data("data.csv".utf8))
        #expect(opened.store.items.isEmpty)
        // Gone with the save itself, so quitting now can't repeat it.
        model.appWillTerminate()
        #expect(inbox.pending() == [newer] && navigation.shareOffer == newer)
    }

    @Test func aShareIsOfferedOnlyOnceTheAppIsUnlocked() async throws {
        let (server, model, navigation) = try await launch()
        defer { model.disconnect(); server.stop(); cleanUp() }
        let share = try add("words")
        let lock = makeAppLock()
        model.appLock = lock
        model.shareArrived()
        model.offerShare(in: navigation)
        #expect(navigation.shareOffer == nil && inbox.pending() == [share])
        await lock.unlock()
        model.offerShare(in: navigation)
        #expect(navigation.shareOffer == share)
    }

    @Test func aShareTheUserWalkedAwayFromIsOfferedAgain() async throws {
        let (server, model, navigation) = try await launch()
        defer { model.disconnect(); server.stop(); cleanUp() }
        let share = try add("words")
        model.offerShare(in: navigation)
        model.sendShare(to: .session(try session("a")), in: navigation)
        navigation.route = .session(try session("b"))
        model.routeChanged(in: navigation)
        #expect(navigation.shareOffer == share && navigation.incomingShare == nil)

        let other = try await chat(model, "b")
        await model.deliverShare(to: other, in: navigation)
        #expect(other.composerText.isEmpty)
        #expect(inbox.pending() == [share])
    }

    @Test func filesThatDoNotFitStayInTheInbox() async throws {
        let (server, model, navigation) = try await launch()
        defer { model.disconnect(); server.stop(); cleanUp() }
        let share = try add("words", files: ["1", "2"])
        let open = try await chat(model, "a")
        open.attachments.items = (0..<4).map { PendingAttachment(filename: "\($0)", data: Data([1]), kind: .file) }
        navigation.route = .session(try session("a"))
        model.offerShare(in: navigation)
        model.sendShare(to: .session(try session("a")), in: navigation)
        await model.deliverShare(to: open, in: navigation)
        #expect(open.composerText.isEmpty && open.attachments.items.count == 4)
        #expect(open.attachments.error != nil)
        #expect(inbox.pending() == [share] && navigation.shareOffer == nil)
        model.appEnteredBackground()
        model.offerShare(in: navigation)
        #expect(navigation.shareOffer == share)
    }

    @Test func notNowWaitsForTheNextVisitAndDeleteMovesOn() async throws {
        let (server, model, navigation) = try await launch(drafts: false)
        defer { model.disconnect(); server.stop(); cleanUp() }
        try add("one", date: Date(timeIntervalSince1970: 1))
        let second = try add("two", date: Date(timeIntervalSince1970: 2))
        model.offerShare(in: navigation)
        model.deferShares(in: navigation)
        model.offerShare(in: navigation)
        #expect(navigation.shareOffer == nil)
        model.appEnteredBackground()
        model.offerShare(in: navigation)
        #expect(navigation.shareOffer?.text == "one")
        model.discardShare(in: navigation)
        #expect(navigation.shareOffer == second)
        // One window asks at a time.
        let other = WindowNavigation()
        model.register(other)
        model.offerShare(in: other)
        #expect(other.shareOffer == nil)
    }

    @Test func aShareWaitsUntilItsDraftIsSaved() async throws {
        let (server, model, navigation) = try await launch()
        defer { model.disconnect(); server.stop(); cleanUp() }
        // A file where the drafts folder goes: nothing can be saved.
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data().write(to: root.appending(path: "drafts"))
        let share = try add("words")
        model.offerShare(in: navigation)
        model.sendShare(to: .session(try session("a")), in: navigation)
        let open = try await chat(model, "a")
        await model.deliverShare(to: open, in: navigation)
        #expect(open.composerText == "words")
        model.appWillTerminate()
        #expect(inbox.pending() == [share])
        // Sent or cleared before it was ever saved: still not on disk.
        open.composerText = ""
        model.appWillTerminate()
        #expect(inbox.pending() == [share])
        open.composerText = "words"
        // It's in the composer, so this run doesn't ask about it again.
        model.offerShare(in: navigation)
        #expect(navigation.shareOffer == nil)
        // A later save that works lets it go.
        try FileManager.default.removeItem(at: root.appending(path: "drafts"))
        model.appWillTerminate()
        #expect(inbox.pending().isEmpty)
    }

    @Test func aChatClosedBeforeTheFilesAreReadyTakesNothing() async throws {
        let (server, model, navigation) = try await launch()
        defer { model.disconnect(); server.stop(); cleanUp() }
        let share = try add("words", files: ["1.csv"])
        model.offerShare(in: navigation)
        model.sendShare(to: .session(try session("a")), in: navigation)
        let open = try await chat(model, "a")
        // Reading a pipe waits until its other end has been opened and closed.
        let file = inbox.urls(of: share)[0]
        try FileManager.default.removeItem(at: file)
        try #require(mkfifo(file.path, 0o600) == 0)
        let delivery = Task { await model.deliverShare(to: open, in: navigation) }
        try #require(await eventually { open.attachments.isBusyPreparing })
        model.disconnect()
        try await Task.detached { try FileHandle(forWritingTo: file).close() }.value
        await delivery.value
        #expect(open.composerText.isEmpty && open.attachments.items.isEmpty)
        #expect(inbox.pending() == [share] && model.placedShares.isEmpty)
    }

    @Test func aShareWhoseFilesCannotBeReadStays() async throws {
        let (server, model, navigation) = try await launch()
        defer { model.disconnect(); server.stop(); cleanUp() }
        let share = try add(files: ["gone.csv"])
        try FileManager.default.removeItem(at: inbox.urls(of: share)[0])
        model.offerShare(in: navigation)
        model.sendShare(to: .session(try session("a")), in: navigation)
        let open = try await chat(model, "a")
        await model.deliverShare(to: open, in: navigation)
        #expect(open.attachments.error != nil && !open.attachments.isBusyPreparing)
        #expect(inbox.pending() == [share])
    }
}
