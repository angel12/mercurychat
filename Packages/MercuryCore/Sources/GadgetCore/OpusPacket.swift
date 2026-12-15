import Foundation

/// Facts about an Opus packet from its header (RFC 6716 §3.1), without decoding it.
public enum OpusPacket {
    /// Samples per channel the packet holds at `sampleRate`, or nil when the header is malformed.
    public static func sampleCount(_ packet: Data, sampleRate: Int) -> Int? {
        guard let toc = packet.first else { return nil }
        let config = Int(toc >> 3)
        // One frame's length in units of 2.5 ms, so every size stays an integer.
        let units: Int
        switch config {
        case 0...11: units = [4, 8, 16, 24][config % 4]  // SILK: 10, 20, 40, 60 ms
        case 12...15: units = [4, 8][config % 2]  // hybrid: 10, 20 ms
        default: units = [1, 2, 4, 8][config % 4]  // CELT: 2.5, 5, 10, 20 ms
        }
        let frames: Int
        switch toc & 0x03 {
        case 0: frames = 1
        case 1, 2: frames = 2
        default:
            guard packet.count >= 2 else { return nil }
            frames = Int(packet[packet.startIndex + 1] & 0x3F)
        }
        guard frames > 0, units * frames <= 48 else { return nil }  // at most 120 ms
        return units * frames * sampleRate / 400
    }
}
