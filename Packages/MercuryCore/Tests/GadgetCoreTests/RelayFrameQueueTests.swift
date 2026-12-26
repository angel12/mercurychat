import Foundation
import Testing

@testable import GadgetCore

@Suite("relay frame queue")
struct RelayFrameQueueTests {
    /// Takes up to `max` bytes from the head frame, as a stream write would.
    static func take(_ q: inout RelayFrameQueue, max: Int) -> Data {
        guard let next = q.next else { return Data() }
        let out = next.prefix(max)
        q.advance(out.count)
        return Data(out)
    }

    static func drain(_ q: inout RelayFrameQueue) -> Data {
        var out = Data()
        while !q.isEmpty { out += take(&q, max: 3) }
        return out
    }

    @Test func framesGoOutInOrder() {
        var q = RelayFrameQueue(capacity: 100)
        q.push(Data([1, 1]), urgent: false)
        q.push(Data([2, 2, 2, 2]), urgent: false)
        #expect(q.byteCount == 6)
        #expect(Self.drain(&q) == Data([1, 1, 2, 2, 2, 2]))
        #expect(q.byteCount == 0)
    }

    @Test func urgentFramesGoFirstInTheirOwnOrder() {
        var q = RelayFrameQueue(capacity: 100)
        q.push(Data([1]), urgent: false)
        q.push(Data([2]), urgent: false)
        q.push(Data([7]), urgent: true)
        q.push(Data([8]), urgent: true)
        #expect(Self.drain(&q) == Data([7, 8, 1, 2]))
    }

    @Test func anUrgentFrameNeverSplitsAStartedFrame() {
        var q = RelayFrameQueue(capacity: 100)
        q.push(Data([1, 1, 1, 1, 1]), urgent: false)
        q.push(Data([2]), urgent: false)
        #expect(Self.take(&q, max: 2) == Data([1, 1]))
        #expect(q.headStarted)
        q.push(Data([7, 7]), urgent: true)
        q.push(Data([8]), urgent: true)
        #expect(Self.drain(&q) == Data([1, 1, 1, 7, 7, 8, 2]))
    }

    @Test func anUrgentFrameWaitsForAStartedUrgentFrame() {
        var q = RelayFrameQueue(capacity: 100)
        q.push(Data([1]), urgent: false)
        q.push(Data([7, 7, 7]), urgent: true)
        #expect(Self.take(&q, max: 1) == Data([7]))
        q.push(Data([8]), urgent: true)
        #expect(Self.drain(&q) == Data([7, 7, 8, 1]))
    }

    @Test func discardDropsUnstartedFrames() {
        var q = RelayFrameQueue(capacity: 100)
        q.push(Data([1, 1]), urgent: false)
        q.push(Data([7]), urgent: true)
        q.discardUnstarted()
        #expect(q.isEmpty)
        #expect(q.byteCount == 0)
    }

    @Test func discardKeepsTheStartedFrame() {
        var q = RelayFrameQueue(capacity: 100)
        q.push(Data([1, 1, 1, 1]), urgent: false)
        q.push(Data([2, 2]), urgent: false)
        q.push(Data([7]), urgent: true)  // goes first, but not started
        _ = Self.take(&q, max: 1)  // the 7 goes out whole
        _ = Self.take(&q, max: 1)  // the first byte of [1, 1, 1, 1]
        q.discardUnstarted()
        #expect(q.count == 1)
        #expect(q.byteCount == 3)
        q.push(Data([9]), urgent: false)
        #expect(Self.drain(&q) == Data([1, 1, 1, 9]))
    }

    @Test func theCapRefusesBulkButNotUrgentFrames() {
        var q = RelayFrameQueue(capacity: 4)
        let first = q.push(Data([1, 1, 1]), urgent: false)
        let overCap = q.push(Data([2, 2]), urgent: false)
        let urgent = q.push(Data([7, 7]), urgent: true)
        #expect(first && !overCap && urgent)
        #expect(q.byteCount == 5)
        let stillFull = q.push(Data([3]), urgent: false)
        #expect(!stillFull)
        _ = Self.take(&q, max: 2)  // the urgent frame went out
        let room = q.push(Data([3]), urgent: false)
        #expect(room)
        #expect(Self.drain(&q) == Data([1, 1, 1, 3]))
    }

    @Test func blockedUrgentTrafficExhaustsTheReserveWithoutSplittingTheHead() {
        var q = RelayFrameQueue(capacity: 4)
        q.push(Data([1, 2, 3, 4]), urgent: false)
        q.advance(1)
        let pong = Data(repeating: 5, count: 8)
        for _ in 0..<(RelayFrameQueue.urgentReserve / pong.count) {
            let accepted = q.push(pong, urgent: true)
            #expect(accepted)
        }
        let refused = q.push(pong, urgent: true)
        #expect(!refused)
        #expect(q.byteCount == 3 + RelayFrameQueue.urgentReserve)
        #expect(q.withNextBytes { Array($0) } == [2, 3, 4])
        q.discardUnstarted()
        #expect(q.byteCount == 3)
        #expect(Self.drain(&q) == Data([2, 3, 4]))
    }

    @Test func slicesQueueFromTheirOwnStart() {
        var q = RelayFrameQueue(capacity: 100)
        let big = Data([0, 0, 5, 6])
        q.push(big.dropFirst(2), urgent: false)
        #expect(q.withNextBytes { Array($0) } == [5, 6])
        #expect(Self.take(&q, max: 1) == Data([5]))
        #expect(q.withNextBytes { Array($0) } == [6])
        #expect(Self.drain(&q) == Data([6]))
        #expect(q.withNextBytes { Array($0) } == nil)
    }
}
