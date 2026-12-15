import Foundation

/// Frame types on a gadget's relay channel (SDK docs/protocol.md, "Relay over Bluetooth").
public enum RelayFrameType: UInt8, CaseIterable, Sendable {
    case open = 0x01, opened, closed, text, binary, micOpus, ping, pong
}

/// One relay frame: `[u8 type][u24 length, big-endian][payload]`.
public struct RelayFrame: Equatable, Sendable {
    /// The longest payload a frame may carry.
    public static let maxPayload = 65_536

    public var type: RelayFrameType
    public var payload: Data

    public init(_ type: RelayFrameType, _ payload: Data = Data()) {
        self.type = type
        self.payload = payload
    }

    /// The frame's bytes, or nil when the payload is over `maxPayload`.
    public func encoded() -> Data? {
        guard payload.count <= Self.maxPayload else { return nil }
        let n = payload.count
        var bytes = Data(capacity: 4 + n)
        bytes.append(contentsOf: [type.rawValue, UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)])
        bytes.append(payload)
        return bytes
    }
}

public enum RelayDecodeError: Error, Equatable, Sendable {
    case unknownType(UInt8)
    case tooLong(Int)
}

/// Splits the channel's byte stream into frames, whatever the chunking. A bad
/// header breaks the stream: `error` is set, and nothing more decodes until `reset()`.
public struct RelayFrameDecoder: Sendable {
    private var buffer = Data()
    public private(set) var error: RelayDecodeError?

    public init() {}

    public mutating func reset() {
        buffer.removeAll()
        error = nil
    }

    /// Returns the frames these bytes complete. On a bad header it returns the
    /// frames before it and sets `error`.
    public mutating func feed(_ bytes: Data) -> [RelayFrame] {
        guard error == nil else { return [] }
        buffer.append(bytes)
        var frames: [RelayFrame] = []
        var at = buffer.startIndex
        while buffer.endIndex - at >= 4 {
            guard let type = RelayFrameType(rawValue: buffer[at]) else {
                return fail(.unknownType(buffer[at]), keeping: frames)
            }
            let n = Int(buffer[at + 1]) << 16 | Int(buffer[at + 2]) << 8 | Int(buffer[at + 3])
            guard n <= RelayFrame.maxPayload else { return fail(.tooLong(n), keeping: frames) }
            guard buffer.endIndex - at - 4 >= n else { break }
            frames.append(RelayFrame(type, Data(buffer[(at + 4)..<(at + 4 + n)])))
            at += 4 + n
        }
        buffer.removeSubrange(buffer.startIndex..<at)
        return frames
    }

    private mutating func fail(_ error: RelayDecodeError, keeping frames: [RelayFrame]) -> [RelayFrame] {
        self.error = error
        buffer.removeAll()
        return frames
    }
}
