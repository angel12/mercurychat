import Foundation
import Testing

@testable import GadgetCore

@Suite("Opus packet")
struct OpusPacketTests {
    private func toc(config: UInt8, code: UInt8) -> UInt8 { config << 3 | code }

    @Test func silk40msIs640Samples() {
        // libopus at the gadget's settings emits config 10 (SILK wideband, 40 ms), one frame.
        #expect(OpusPacket.sampleCount(Data([toc(config: 10, code: 0), 0x00]), sampleRate: 16_000) == 640)
    }

    @Test func twoCelt20msFramesAre640Samples() {
        // ...and config 23 (CELT wideband, 20 ms) with code 1: two frames.
        #expect(OpusPacket.sampleCount(Data([toc(config: 23, code: 1), 0x00]), sampleRate: 16_000) == 640)
    }

    @Test func celt2point5ms() {
        #expect(OpusPacket.sampleCount(Data([toc(config: 16, code: 0)]), sampleRate: 16_000) == 40)
    }

    @Test func code3CountsFrames() {
        // config 1: SILK 20 ms; code 3 with 3 frames = 60 ms.
        #expect(OpusPacket.sampleCount(Data([toc(config: 1, code: 3), 0x03]), sampleRate: 16_000) == 960)
    }

    @Test func rejectsMalformedPackets() {
        #expect(OpusPacket.sampleCount(Data(), sampleRate: 16_000) == nil)
        #expect(OpusPacket.sampleCount(Data([toc(config: 1, code: 3)]), sampleRate: 16_000) == nil)  // no count byte
        #expect(OpusPacket.sampleCount(Data([toc(config: 1, code: 3), 0x00]), sampleRate: 16_000) == nil)  // zero frames
        // config 3: SILK 60 ms; 3 frames = 180 ms, over the 120 ms limit.
        #expect(OpusPacket.sampleCount(Data([toc(config: 3, code: 3), 0x03]), sampleRate: 16_000) == nil)
    }

    @Test func hybridFramesWithDifferentLengths() {
        let packet = Data([toc(config: 13, code: 2), 1, 0xAA, 0xBB, 0xCC])
        #expect(OpusPacket.sampleCount(packet, sampleRate: 16_000) == 640)
    }

    @Test func readsFrameCountRelativeToSliceStart() {
        let packet = Data([0xEE, toc(config: 1, code: 3), 0x83]).dropFirst()
        #expect(packet.startIndex != 0)
        #expect(OpusPacket.sampleCount(packet, sampleRate: 16_000) == 960)
    }

    @Test func worksOnASlice() {
        let packet = Data([0xEE, toc(config: 10, code: 0), 0x00]).dropFirst()
        #expect(OpusPacket.sampleCount(packet, sampleRate: 16_000) == 640)
    }
}
