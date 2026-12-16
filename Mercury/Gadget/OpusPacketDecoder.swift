import AVFoundation
import Foundation
import GadgetCore

/// Decodes the gadget's mic Opus packets (mono, 16 kHz) to PCM16 with Core Audio's
/// Opus decoder. One per relay session: Opus packets depend on the ones before.
@MainActor
final class OpusPacketDecoder: OpusDecoding {
    static let sampleRate = 16_000
    /// RFC 6716's largest packet.
    static let maxPacket = 1_275

    private let input: AVAudioFormat
    private let output: AVAudioFormat
    private let converter: AVAudioConverter

    init?() {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(Self.sampleRate), mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: 640, mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        guard let input = AVAudioFormat(streamDescription: &asbd),
              let output = AVAudioFormat(
                commonFormat: .pcmFormatInt16, sampleRate: Double(Self.sampleRate), channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: input, to: output)
        else { return nil }
        self.input = input
        self.output = output
        self.converter = converter
    }

    func decode(_ packet: Data) -> [Int16]? {
        guard !packet.isEmpty, packet.count <= Self.maxPacket,
              let expected = OpusPacket.sampleCount(packet, sampleRate: Self.sampleRate),
              let pcm = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(expected))
        else { return nil }
        let compressed = AVAudioCompressedBuffer(format: input, packetCapacity: 1, maximumPacketSize: Self.maxPacket)
        packet.withUnsafeBytes { compressed.data.copyMemory(from: $0.baseAddress!, byteCount: packet.count) }
        compressed.byteLength = UInt32(packet.count)
        compressed.packetCount = 1
        compressed.packetDescriptions?[0] = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
        let feed = OneShot(compressed)
        var error: NSError?
        let status = converter.convert(to: pcm, error: &error) { _, state in feed.next(state) }
        let n = Int(pcm.frameLength)
        // Core Audio reports corrupt input as zero samples, not as an error.
        guard status != .error, n > 0, let samples = pcm.int16ChannelData?[0] else {
            converter.reset()
            return nil
        }
        // The decoder's start-up delay makes the first packet short: pad its front
        // with silence so every frame Hermes gets keeps its length.
        var out = [Int16](repeating: 0, count: max(expected - n, 0))
        out.append(contentsOf: UnsafeBufferPointer(start: samples, count: min(n, expected)))
        return out
    }
}

/// Hands the converter one packet, then reports no more data for now.
private final class OneShot: @unchecked Sendable {
    private var buffer: AVAudioCompressedBuffer?

    init(_ buffer: AVAudioCompressedBuffer) { self.buffer = buffer }

    func next(_ state: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        guard let buffer else {
            state.pointee = .noDataNow
            return nil
        }
        self.buffer = nil
        state.pointee = .haveData
        return buffer
    }
}
