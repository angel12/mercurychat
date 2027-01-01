import ChatCore
import Foundation
import MercuryVoiceEngine
import Testing

/// Recording a voice message into a composer, with a scripted microphone.
@Suite("Voice messages", .timeLimit(.minutes(1)))
@MainActor
struct VoiceMessageRecorderTests {
    final class Microphone: VoiceMessageCapturing {
        var level: Float = 0
        var saves = true
        var failsToStart = false
        private(set) var file: URL?
        private(set) var ended: (@MainActor () -> Void)?
        private(set) var stops = 0
        /// Holds `stop` until cleared.
        var closes = true

        func start(_ file: URL, limit: TimeInterval, ended: @escaping @MainActor () -> Void) throws {
            if failsToStart { throw SystemVoiceMessageCapture.CannotRecord() }
            self.file = file
            self.ended = ended
            try Data("sound".utf8).write(to: file)
        }

        func stop() async -> Bool {
            stops += 1
            while !closes { await Task.yield() }
            return saves
        }
    }

    struct Permission: MicrophoneAuthorizing {
        var answer: MicrophoneAuthorization
        func request() async -> MicrophoneAuthorization { answer }
    }

    final class Clock { var date = Date(timeIntervalSince1970: 0) }

    @MainActor final class Composer {
        let microphone = Microphone()
        let clock = Clock()
        let attachments = ComposerAttachments()
        let recorder: VoiceMessageRecorder
        var words: Result<String, any Error> = .success(" Water the plants. ")
        var heard: [Data] = []
        var text: [String] = []
        /// Holds transcription until released or cancelled.
        var hold = false

        init(_ permission: MicrophoneAuthorization = .granted, turn: VoiceMessageRecorder.Turn = .init()) {
            recorder = VoiceMessageRecorder(
                capture: microphone, microphone: Permission(answer: permission), turn: turn,
                now: { [clock] in clock.date })
        }

        func start() async {
            await recorder.start(
                for: .init(
                    attachments: attachments,
                    transcribe: { [unowned self] data in
                        heard.append(data)
                        // A shared sign-in refresh doesn't notice cancellation either.
                        while hold { await Task.yield() }
                        return try words.get()
                    },
                    addText: { [unowned self] in text.append($0) }))
        }

        func record() async {
            await start()
            clock.date += 3
        }

        var idle: Bool { recorder.phase == .idle }
    }

    struct Refused: LocalizedError { var errorDescription: String? { "no provider" } }

    @Test func aRecordingIsAttachedAndItsWordsGoInTheComposer() async throws {
        let composer = Composer()
        await composer.record()
        #expect(composer.recorder.phase == .recording(since: Date(timeIntervalSince1970: 0)))
        #expect(composer.attachments.isBusyPreparing)  // holds Send
        await composer.recorder.stop()
        #expect(await eventually { composer.idle })
        let clip = try #require(composer.attachments.items.first)
        #expect(clip.kind == .audio && clip.data == Data("sound".utf8) && clip.localURL != nil)
        #expect(composer.heard == [clip.data] && composer.text == ["Water the plants."])
        #expect(!composer.attachments.isBusyPreparing && composer.attachments.error == nil)
        let file = try #require(composer.microphone.file)
        #expect(!FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path))
    }

    @Test func aRecordingWithoutTextCanStillBeSent() async {
        for words: Result<String, any Error> in [.failure(Refused()), .success(" ")] {
            let composer = Composer()
            composer.words = words
            await composer.record()
            await composer.recorder.stop()
            #expect(await eventually { composer.idle })
            #expect(composer.attachments.items.count == 1 && composer.text.isEmpty)
            #expect(composer.attachments.error?.contains("You can still send it") == true)
        }
    }

    @Test func skippingKeepsTheRecordingWithoutItsText() async {
        let composer = Composer()
        composer.hold = true
        await composer.record()
        await composer.recorder.stop()
        #expect(composer.recorder.phase == .transcribing)
        composer.recorder.skipText()
        #expect(composer.idle)  // at once: Send works
        await composer.start()
        composer.hold = false
        for _ in 0..<20 { await Task.yield() }
        // The skipped request's answer touches neither the text nor the next recording.
        guard case .recording = composer.recorder.phase else { Issue.record("stopped recording"); return }
        #expect(composer.attachments.items.count == 1 && composer.text.isEmpty && composer.attachments.error == nil)
        composer.recorder.cancel()
        #expect(await eventually { composer.idle })
    }

    @Test func aRecordingRemovedFromTheTrayAddsNoText() async {
        let composer = Composer()
        composer.hold = true
        await composer.record()
        await composer.recorder.stop()
        composer.attachments.items = []
        composer.recorder.trayChanged()
        #expect(composer.idle)
        composer.hold = false
        for _ in 0..<20 { await Task.yield() }
        #expect(composer.text.isEmpty)
    }

    /// A command's files can come back to the tray during a recording, and a
    /// photo can land just as it ends.
    @Test func aRecordingGetsItsOwnWordsAndRoomInAFullTray() async {
        let composer = Composer()
        await composer.record()
        composer.microphone.closes = false
        let stopping = Task { await composer.recorder.stop() }
        composer.attachments.putBack(
            (0..<ComposerAttachments.maxAttachments).map {
                PendingAttachment(filename: "\($0).txt", data: Data([UInt8($0)]), kind: .file)
            })
        composer.microphone.closes = true
        await stopping.value
        #expect(await eventually { composer.idle })
        #expect(composer.attachments.items.count == ComposerAttachments.maxAttachments + 1)
        #expect(composer.heard == [Data("sound".utf8)])
    }

    @Test func nothingIsKeptOfADiscardedShortOrFailedRecording() async throws {
        let discarded = Composer(), short = Composer(), unsaved = Composer()
        await discarded.record()
        discarded.recorder.cancel()
        await short.start()
        await short.recorder.stop()
        unsaved.microphone.saves = false
        await unsaved.record()
        await unsaved.recorder.stop()
        for composer in [discarded, short, unsaved] {
            #expect(await eventually { composer.idle })
            #expect(composer.attachments.items.isEmpty && !composer.attachments.isBusyPreparing)
            #expect(composer.heard.isEmpty && composer.microphone.stops == 1)
            let file = try #require(composer.microphone.file)
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }
        #expect(discarded.attachments.error == nil && short.attachments.error != nil && unsaved.attachments.error != nil)
    }

    @Test func aRefusedOrMissingMicrophoneSaysSo() async {
        let refused = Composer(.denied), missing = Composer()
        missing.microphone.failsToStart = true
        for composer in [refused, missing] {
            await composer.start()
            #expect(composer.idle && composer.attachments.error != nil && !composer.attachments.isBusyPreparing)
        }
        #expect(refused.microphone.file == nil)
    }

    @Test func aFullTrayDoesNotRecord() async {
        let composer = Composer()
        composer.attachments.reserveSlots(ComposerAttachments.maxAttachments)
        await composer.start()
        #expect(composer.idle && composer.microphone.file == nil && composer.attachments.error != nil)
    }

    /// A phone call or the time limit ends it like Done does.
    @Test func recordingThatEndsByItselfIsKept() async {
        let composer = Composer()
        await composer.record()
        composer.microphone.ended?()
        #expect(await eventually { composer.idle && composer.text == ["Water the plants."] })
        #expect(composer.attachments.items.count == 1)
    }

    @Test func aChatThatClosesKeepsTheRecordingInItsTray() async {
        let composer = Composer()
        await composer.record()
        composer.recorder.chatClosed()
        #expect(composer.attachments.isBusyPreparing)  // so its draft is kept
        #expect(await eventually { composer.idle })
        #expect(composer.attachments.items.count == 1 && composer.heard.isEmpty && composer.text.isEmpty)
    }

    @Test func startingInAnotherChatEndsTheFirstRecording() async {
        let turn = VoiceMessageRecorder.Turn()
        let first = Composer(turn: turn), second = Composer(turn: turn)
        await first.record()
        await second.record()
        #expect(first.microphone.stops == 1 && first.attachments.items.count == 1)
        // One still closing has the microphone until it's done.
        first.recorder.skipText()
        second.microphone.closes = false
        second.recorder.cancel()
        let starting = Task { await first.start() }
        for _ in 0..<20 { await Task.yield() }
        #expect(first.recorder.phase == .starting)
        second.microphone.closes = true
        await starting.value
        guard case .recording = first.recorder.phase else { Issue.record("didn't record"); return }
        first.clock.date += 3
        await turn.end()
        #expect(!turn.isTaken && first.attachments.items.count == 2)
    }
}
