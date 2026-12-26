import Foundation
import Testing

@testable import GadgetCore

/// The SDK's docs/relay-vectors.json: one frame of each type, in hex.
struct RelayVectors: Decodable {
    struct Vector: Decodable {
        let name: String
        let type: UInt8
        let payload_hex: String
        let frame_hex: String
    }

    let vectors: [Vector]

    static func load() throws -> RelayVectors {
        guard let url = Bundle.module.url(forResource: "relay-vectors", withExtension: "json", subdirectory: "Fixtures")
        else { throw CocoaError(.fileNoSuchFile) }
        return try JSONDecoder().decode(RelayVectors.self, from: Data(contentsOf: url))
    }
}

extension Data {
    init(hex: String) {
        let chars = Array(hex)
        self.init(stride(from: 0, to: chars.count, by: 2).map { UInt8(String(chars[$0...$0 + 1]), radix: 16)! })
    }

    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

@Suite("relay frames")
struct RelayFrameTests {
    @Test func vectorsCoverEveryType() throws {
        let types = Set(try RelayVectors.load().vectors.map(\.type))
        #expect(types == Set(RelayFrameType.allCases.map(\.rawValue)))
    }

    @Test func encodesTheGoldenVectors() throws {
        for v in try RelayVectors.load().vectors {
            let type = try #require(RelayFrameType(rawValue: v.type))
            #expect(RelayFrame(type, Data(hex: v.payload_hex)).encoded()?.hex == v.frame_hex, "\(v.name)")
        }
    }

    @Test func decodesTheGoldenVectors() throws {
        for v in try RelayVectors.load().vectors {
            var decoder = RelayFrameDecoder()
            let frames = decoder.feed(Data(hex: v.frame_hex))
            #expect(frames == [RelayFrame(try #require(RelayFrameType(rawValue: v.type)), Data(hex: v.payload_hex))], "\(v.name)")
            #expect(decoder.error == nil)
        }
    }

    @Test func decodesOneByteAtATime() throws {
        let vectors = try RelayVectors.load().vectors
        let stream = vectors.reduce(Data()) { $0 + Data(hex: $1.frame_hex) }
        var decoder = RelayFrameDecoder()
        var frames: [RelayFrame] = []
        for byte in stream { frames += decoder.feed(Data([byte])) }
        let expected = try vectors.map { vector in
            RelayFrame(try #require(RelayFrameType(rawValue: vector.type)), Data(hex: vector.payload_hex))
        }
        #expect(frames == expected)
        #expect(decoder.error == nil)
    }

    @Test func waitsForTheWholeFrame() {
        var decoder = RelayFrameDecoder()
        #expect(decoder.feed(Data([0x04, 0x00, 0x00, 0x02])).isEmpty)
        #expect(decoder.feed(Data("hi".utf8)) == [RelayFrame(.text, Data("hi".utf8))])
    }

    @Test func unknownTypeBreaksTheStreamAfterTheFramesBeforeIt() {
        var decoder = RelayFrameDecoder()
        let frames = decoder.feed(Data([0x02, 0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00]))
        #expect(frames == [RelayFrame(.opened)])
        #expect(decoder.error == .unknownType(0x09))
        #expect(decoder.feed(Data([0x02, 0x00, 0x00, 0x00])).isEmpty)  // stays broken
        decoder.reset()
        #expect(decoder.feed(Data([0x02, 0x00, 0x00, 0x00])) == [RelayFrame(.opened)])
    }

    @Test func overlongLengthBreaksTheStream() {
        var decoder = RelayFrameDecoder()
        #expect(decoder.feed(Data([0x05, 0x01, 0x00, 0x01])).isEmpty)
        #expect(decoder.error == .tooLong(65_537))
    }

    @Test func maximumPayloadRoundTrips() throws {
        let payload = Data(repeating: 0xA5, count: RelayFrame.maxPayload)
        let bytes = try #require(RelayFrame(.binary, payload).encoded())
        var decoder = RelayFrameDecoder()
        #expect(decoder.feed(bytes) == [RelayFrame(.binary, payload)])
        #expect(RelayFrame(.binary, payload + Data([0])).encoded() == nil)
    }
}
