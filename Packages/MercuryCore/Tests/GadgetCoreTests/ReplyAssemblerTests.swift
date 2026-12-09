import Foundation
import Testing

@testable import GadgetCore

@Suite("reply assembler")
struct ReplyAssemblerTests {
    @Test func joinsChunksUntilNul() {
        var a = ReplyAssembler()
        #expect(a.feed(Data("@sta".utf8)).isEmpty)
        #expect(a.feed(Data("tus {}".utf8) + Data([0])) == ["@status {}"])
    }

    @Test func splitsTwoRepliesInOneChunk() {
        var a = ReplyAssembler()
        #expect(a.feed(Data("@ok a".utf8) + Data([0]) + Data("@ok b".utf8) + Data([0])) == ["@ok a", "@ok b"])
    }

    @Test func keepsMultibyteUTF8SplitAcrossChunks() {
        var a = ReplyAssembler()
        let bytes = Array("@ok café".utf8)
        #expect(a.feed(Data(bytes[..<7])).isEmpty)  // splits inside "é"
        #expect(a.feed(Data(bytes[7...]) + Data([0])) == ["@ok café"])
    }

    @Test func resetDropsPartialReply() {
        var a = ReplyAssembler()
        _ = a.feed(Data("@ok stale".utf8))
        a.reset()
        #expect(a.feed(Data("@ok new".utf8) + Data([0])) == ["@ok new"])
    }
}
