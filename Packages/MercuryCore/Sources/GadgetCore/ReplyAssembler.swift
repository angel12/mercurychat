import Foundation

/// Joins the Reply characteristic's notifications into console replies. The
/// gadget splits each reply to fit the link's MTU and ends it with one 0x00.
public struct ReplyAssembler: Sendable {
    private var buffer = Data()

    public init() {}

    /// Feeds one notification and returns each reply it completes, in order.
    public mutating func feed(_ chunk: Data) -> [String] {
        var replies: [String] = []
        for byte in chunk {
            if byte == 0 {
                replies.append(String(decoding: buffer, as: UTF8.self))
                buffer.removeAll(keepingCapacity: true)
            } else {
                buffer.append(byte)
            }
        }
        return replies
    }

    /// Drops a partial reply, e.g. after a reconnect.
    public mutating func reset() { buffer.removeAll() }
}
