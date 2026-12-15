import Foundation

/// Joins the Reply characteristic's notifications into console replies. The
/// gadget splits each reply to fit the link's MTU and ends it with one 0x00.
public struct ReplyAssembler: Sendable {
    /// Far above any real reply (`@status` and `@wifi` are well under 1 KiB).
    /// A reply that grows past this is dropped up to its closing NUL, so a
    /// gadget that never ends one can't grow the buffer without bound.
    public static let maxBytes = 16 * 1024

    private var buffer = Data()
    private var overflowed = false

    public init() {}

    /// Feeds one notification and returns each reply it completes, in order.
    public mutating func feed(_ chunk: Data) -> [String] {
        var replies: [String] = []
        for byte in chunk {
            if byte == 0 {
                if !overflowed { replies.append(String(decoding: buffer, as: UTF8.self)) }
                buffer.removeAll(keepingCapacity: !overflowed)
                overflowed = false
            } else if !overflowed {
                if buffer.count >= Self.maxBytes {
                    overflowed = true
                    buffer.removeAll()
                } else {
                    buffer.append(byte)
                }
            }
        }
        return replies
    }

    /// Drops a partial reply, e.g. after a reconnect.
    public mutating func reset() {
        buffer.removeAll()
        overflowed = false
    }
}
