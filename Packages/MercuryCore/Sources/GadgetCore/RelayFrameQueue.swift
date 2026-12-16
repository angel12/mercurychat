import Foundation

/// Relay frames waiting to go out on a byte stream, kept whole.
///
/// Bytes leave from the head frame only. Once the head has started going out
/// (some of its bytes were written) it is "started": nothing jumps ahead of it
/// and nothing drops it, so the stream stays frame-aligned.
///
/// Urgent frames (pings and pongs) go ahead of every frame that hasn't started,
/// in the order they were pushed, so they never wait behind bulk data.
public struct RelayFrameQueue: Sendable {
    /// Bytes queued (unsent bytes over all frames) before a non-urgent push is refused.
    public let capacity: Int
    private var frames: [(bytes: Data, urgent: Bool)] = []
    /// Bytes of the head frame already written.
    private var offset = 0
    /// Unsent bytes over all queued frames.
    public private(set) var byteCount = 0

    public init(capacity: Int) {
        self.capacity = capacity
    }

    public var isEmpty: Bool { frames.isEmpty }
    /// Frames queued, the started one included.
    public var count: Int { frames.count }
    /// The head frame has partly gone out.
    public var headStarted: Bool { offset > 0 }

    /// Queues one whole encoded frame. A non-urgent frame is refused (false) when it
    /// would take the queue over `capacity`; an urgent one is always taken, so a pong
    /// can always get out.
    @discardableResult
    public mutating func push(_ frame: Data, urgent: Bool) -> Bool {
        guard !frame.isEmpty else { return true }
        if !urgent, byteCount + frame.count > capacity { return false }
        let bytes = Data(frame)  // index from 0
        if urgent {
            var at = headStarted ? 1 : 0
            while at < frames.count, frames[at].urgent { at += 1 }
            frames.insert((bytes, true), at: at)
        } else {
            frames.append((bytes, false))
        }
        byteCount += bytes.count
        return true
    }

    /// Drops every frame that hasn't started going out. A started head frame stays, to finish.
    public mutating func discardUnstarted() {
        if headStarted {
            frames.removeSubrange(1...)
            byteCount = frames[0].bytes.count - offset
        } else {
            removeAll()
        }
    }

    public mutating func removeAll() {
        frames.removeAll()
        offset = 0
        byteCount = 0
    }

    /// The head frame's unsent bytes, or nil when the queue is empty.
    public var next: Data? {
        guard let head = frames.first else { return nil }
        return head.bytes.subdata(in: offset..<head.bytes.count)
    }

    /// Calls `body` with the head frame's unsent bytes (non-empty) and returns its result,
    /// without copying. Nil when the queue is empty.
    public func withNextBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R? {
        guard let head = frames.first else { return nil }
        return try head.bytes.withUnsafeBytes { try body(UnsafeRawBufferPointer(rebasing: $0[offset...])) }
    }

    /// `n` bytes of the head frame went out (at most what `next` holds).
    public mutating func advance(_ n: Int) {
        guard n > 0, let head = frames.first else { return }
        let n = min(n, head.bytes.count - offset)
        offset += n
        byteCount -= n
        if offset == head.bytes.count {
            frames.removeFirst()
            offset = 0
        }
    }
}
