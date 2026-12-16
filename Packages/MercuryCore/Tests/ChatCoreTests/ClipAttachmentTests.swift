import Foundation
import MercuryKit
import Testing

@testable import ChatCore

private func json(_ text: String) -> JSONValue {
    try! JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

/// Serialized: two tests read or set `MediaClipCache.directoryOverride`.
@Suite("Clip attachments", .serialized)
struct ClipAttachmentTests {
    /// The row a v1.0.4 owner stored for a text-mode audio send (probed live).
    @Test func ownerNoteBecomesAnAudioChipWithItsServerPath() {
        let path = "/h/cache/documents/native-inputs/56d4/clip_pg.wav"
        let text =
            "[The user sent an audio file attachment: 'clip_pg.wav'. It is saved at: \(path). "
            + "Its content is not inlined here. If the user's request involves what the audio "
            + "contains, transcribe or process it yourself — for example by passing the path to a "
            + "transcription or media tool — instead of asking the user to describe it. Only ask "
            + "what to do with it if their intent is genuinely unclear.]\n\nsummarize this"
        let parsed = AttachmentMarkers.parse(text: text, rawContent: nil)
        #expect(parsed.text == "summarize this")
        #expect(parsed.attachments.count == 1)
        let clip = parsed.attachments[0]
        #expect(clip.kind == .audio)
        #expect(clip.serverPath == path)
        #expect(clip.filename == "clip_pg.wav")
        #expect(clip.isPlayable)
    }

    @Test func nativeHintsBecomeChipsAndTheDefaultCaptionIsHidden() {
        let text =
            "What's in this attachment?\n\n[Audio attached at: /h/a.m4a | 8m00s]\n"
            + "[Video attached at: /h/b.mov | 0m12s]"
        let parsed = AttachmentMarkers.parse(text: text, rawContent: nil)
        #expect(parsed.text == "")
        #expect(parsed.attachments.map(\.kind) == [.audio, .video])
        #expect(parsed.attachments.map(\.serverPath) == ["/h/a.m4a", "/h/b.mov"])
        #expect(parsed.attachments.map(\.id) == ["hydrated-0", "hydrated-1"])
    }

    @Test func cliNotesAndFrameGroupLinesAreConsumed() {
        let text = """
            look at both
            [The user attached a video at: /h/v.mp4]
            [The user attached an audio file at: /h/s.mp3]
            [Video frames from /h/v.mp4 | 2 fps; soundtrack]
            [screenshot]
            [screenshot detail=low]
            [audio omitted: not kept in saved history]
            """
        let parsed = AttachmentMarkers.parse(text: text, rawContent: nil)
        #expect(parsed.text == "look at both")
        #expect(parsed.attachments.map(\.kind) == [.video, .audio])
    }

    @Test func clipsAndFileRefsShareOneRow() {
        let text = "[Audio attached at: /h/a.wav]\n\nhere\n@file:/h/notes.txt"
        let parsed = AttachmentMarkers.parse(text: text, rawContent: nil)
        #expect(parsed.text == "here")
        #expect(parsed.attachments.map(\.kind) == [.audio, .file])
        #expect(parsed.attachments.map(\.id) == ["hydrated-0", "hydrated-1"])
    }

    @Test func textWithoutClipsIsUntouched() {
        let text = "I attached at: noon the [Video frames from] notes"
        let parsed = AttachmentMarkers.parse(text: text, rawContent: nil)
        #expect(parsed.text == text)
        #expect(parsed.attachments.isEmpty)
    }

    @Test func videoFramesInStructuredContentAreNotImages() {
        let raw = json(
            """
            [{"type": "text", "text": "what happens?\\n\\n[Video attached at: /h/v.mp4 | 0m05s]"},
             {"type": "text", "text": "[Video frames from /h/v.mp4 | 1 fps]"},
             {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64,AA"}},
             {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64,AA"}}]
            """)
        let parsed = AttachmentMarkers.parse(text: "", rawContent: raw)
        #expect(parsed.text == "what happens?")
        #expect(parsed.attachments.map(\.kind) == [.video])
    }

    @Test func storedCopyKeepsTheNameInItsOwnFolder() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipcache-\(UUID().uuidString)")
        MediaClipCache.directoryOverride = root
        defer {
            MediaClipCache.directoryOverride = nil
            try? FileManager.default.removeItem(at: root)
        }
        let first = try #require(MediaClipCache.storeLocalCopy(Data("a".utf8), filename: "memo.m4a"))
        let second = try #require(MediaClipCache.storeLocalCopy(Data("b".utf8), filename: "memo.m4a"))
        #expect(first.lastPathComponent == "memo.m4a")
        #expect(first != second)
        #expect(try Data(contentsOf: first) == Data("a".utf8))
        #expect(first.path.hasPrefix(root.path))
    }

    @Test func downloadKeyDependsOnServerAndPathAndKeepsTheExtension() {
        let a = MediaClipCache.downloadURL(forServerPath: "/h/clip.MOV", server: "http://a:1")
        let b = MediaClipCache.downloadURL(forServerPath: "/h/clip.MOV", server: "http://b:1")
        #expect(a.lastPathComponent != b.lastPathComponent)
        #expect(a.pathExtension == "mov")
        let again = MediaClipCache.downloadURL(forServerPath: "/h/clip.MOV", server: "http://a:1")
        #expect(a.lastPathComponent == again.lastPathComponent)
    }

    @Test func safeNameStripsSeparatorsAndLeadingDots() {
        #expect(MediaClipCache.safeName("../../etc/x.wav") == "x.wav")
        #expect(MediaClipCache.safeName(".hidden.mp3") == "hidden.mp3")
        #expect(MediaClipCache.safeName("...") == "clip")
    }
}
