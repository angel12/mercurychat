import Foundation
import GadgetCore
import Testing

@MainActor
@Suite("Opus packet decoder")
struct OpusPacketDecoderTests {
    let packets = OpusFixture.packetsHex.map { hex in
        let chars = Array(hex)
        return Data(stride(from: 0, to: chars.count, by: 2).map { UInt8(String(chars[$0...$0 + 1]), radix: 16)! })
    }

    @Test func everyPacketDecodesToItsDuration() throws {
        let decoder = try #require(OpusPacketDecoder())
        var samples: [Int16] = []
        for packet in packets {
            let pcm = try #require(decoder.decode(packet))
            #expect(pcm.count == 640)  // the first is padded: Core Audio returns 600 for it
            samples += pcm
        }
        #expect(samples.count == 16_000)
        // The tone survives: RMS near 8000/√2 ≈ 5657, and about 880 zero crossings a second.
        let rms = (samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count)).squareRoot()
        #expect(rms > 4_500 && rms < 6_500, "rms \(rms)")
        let tail = samples[640...]  // past the padded start
        let crossings = zip(tail, tail.dropFirst()).filter { ($0 < 0) != ($1 < 0) }.count
        #expect(crossings > 780 && crossings < 900, "crossings \(crossings)")
    }

    /// A code-2 packet (config 10: SILK 40 ms) whose first-frame length runs past the end. It
    /// passes the TOC duration check and reaches Core Audio, which rejects malformed framing.
    /// (Bodies behind a valid code-0 header decode as noise: Opus has no checksum.)
    private let garbage = Data([0x52, 200] + (0..<10).map { UInt8($0) })

    @Test func rejectsEmptyMalformedAndGarbagePackets() throws {
        let decoder = try #require(OpusPacketDecoder())
        #expect(decoder.decode(Data()) == nil)
        #expect(decoder.decode(Data([0xFF])) == nil)  // code 3 with no frame-count byte
        #expect(decoder.decode(garbage) == nil)
    }

    @Test func recoversAfterGarbage() throws {
        let decoder = try #require(OpusPacketDecoder())
        _ = decoder.decode(garbage)
        for packet in packets[0..<5] { #expect(decoder.decode(packet)?.count == 640) }
    }
}
