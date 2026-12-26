import Foundation

@testable import GadgetCore

@MainActor
final class FakeRelayChannel: RelayChannel {
    var onBytes: ((Data) -> Void)?
    var onClosed: (() -> Void)?
    /// False makes `write` refuse, as a full send buffer would.
    var accepts = true
    var closeDuringWrite = false
    private(set) var closed = false
    private(set) var frames: [RelayFrame] = []
    /// Every write (with its urgent flag) and discard, in order.
    private(set) var log: [Event] = []
    private var decoder = RelayFrameDecoder()

    enum Event: Equatable {
        case write(RelayFrameType, urgent: Bool)
        case discard
    }

    func write(_ frame: Data, urgent: Bool) -> Bool {
        guard accepts, !closed else { return false }
        let decoded = decoder.feed(frame)
        frames += decoded
        log += decoded.map { .write($0.type, urgent: urgent) }
        if closeDuringWrite {
            closed = true
            onClosed?()
        }
        return true
    }

    func discardQueued() { log.append(.discard) }

    func close() { closed = true }

    /// The gadget sends a frame.
    func deliver(_ type: RelayFrameType, _ payload: Data = Data()) { onBytes?(RelayFrame(type, payload).encoded()!) }
}

@MainActor
final class FakeRelaySocket: RelaySocket {
    var onOpen: (() -> Void)?
    var onText: ((String) -> Void)?
    var onBinary: ((Data) -> Void)?
    var onClose: ((String) -> Void)?
    private(set) var opened: (url: URL, subprotocol: String)?
    private(set) var texts: [String] = []
    private(set) var binaries: [Data] = []
    private(set) var closed = false

    func open(url: URL, subprotocol: String) { opened = (url, subprotocol) }
    func send(text: String) { texts.append(text) }
    func send(binary: Data) { binaries.append(binary) }
    func close() { closed = true }
}

@MainActor
final class FakeOpus: OpusDecoding {
    var result: [Int16]? = [0]
    private(set) var packets: [Data] = []

    func decode(_ packet: Data) -> [Int16]? {
        packets.append(packet)
        return result
    }
}

/// Tasks spawned by the synchronous callback inherit the marker. Once the
/// callback returns, only that work can keep it alive, including on silent exits.
@MainActor
final class RelayWork {
    final class Marker: Sendable {}
    @TaskLocal static var current: Marker?
    private weak var marker: Marker?
    var finished: Bool { marker == nil }

    init(_ start: () -> Void) {
        let token = Marker()
        marker = token
        Self.$current.withValue(token, operation: start)
    }
}
