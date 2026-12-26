import Foundation

/// The phone's end of a gadget's relay channel, as a byte pipe.
@MainActor
public protocol RelayChannel: AnyObject {
    /// Bytes from the gadget, in order.
    var onBytes: ((Data) -> Void)? { get set }
    /// The channel ended on its own (the gadget or the Bluetooth link dropped it).
    /// Not called after `close()`.
    var onClosed: (() -> Void)? { get set }
    /// Queues one whole encoded relay frame for the gadget. Frames go out whole and in
    /// order, except that an urgent frame (ping, pong) goes ahead of every queued frame
    /// that hasn't started going out (never inside one partly written); urgent frames
    /// keep their order among themselves.
    ///
    /// False when the channel is gone or its buffer is full. Urgent frames can use
    /// a limited extra reserve. Refusal of any frame ends the channel.
    @discardableResult func write(_ frame: Data, urgent: Bool) -> Bool
    /// Drops every queued frame that hasn't started going out. A frame partly written
    /// finishes, so the byte stream stays frame-aligned. Used when a session ends: the
    /// next session must not get the last one's frames.
    func discardQueued()
    func close()
}

/// One WebSocket to Hermes. Single use: the session makes a new one for each session.
@MainActor
public protocol RelaySocket: AnyObject {
    var onOpen: (() -> Void)? { get set }
    var onText: ((String) -> Void)? { get set }
    var onBinary: ((Data) -> Void)? { get set }
    /// The socket failed or closed, with a short reason. At most once, never after `close()`.
    var onClose: ((String) -> Void)? { get set }
    func open(url: URL, subprotocol: String)
    func send(text: String)
    func send(binary: Data)
    func close()
}

/// Decodes one Opus packet to PCM16 samples, or nil when it doesn't decode.
/// Stateful (Opus packets depend on the ones before), so one per session.
@MainActor
public protocol OpusDecoding: AnyObject {
    func decode(_ packet: Data) -> [Int16]?
}

/// The `open` frame's payload.
public struct RelayOpen: Codable, Equatable, Sendable {
    public var url: String
    public var subprotocol: String
}

/// The `closed` frame's payload.
public struct RelayClose: Codable, Equatable, Sendable {
    public var reason: String
    public var detail: String

    public init(reason: String, detail: String) {
        self.reason = reason
        self.detail = detail
    }
}

/// One gadget's relay channel. The channel carries one session at a time, and many in turn:
///
///     idle --open--> checking --URL ok--> connecting --WebSocket open--> open
///       ^                |                     |                          |
///       +------------ closed / failure / a new open ----------------------+
///
/// SDK docs/protocol.md, "Relay over Bluetooth", is the contract.
@MainActor
public final class RelaySession {
    public enum State: Equatable, Sendable {
        /// The channel is open and no session is running. The gadget ignores anything sent now.
        case idle
        /// Got `open`; checking the URL is the gadget's own Hermes address.
        case checking
        /// Opening the WebSocket.
        case connecting
        /// Passing frames.
        case open
    }

    public static let pingInterval: Duration = .seconds(10)
    public static let maxMissedPongs = 3
    public static let maxDecodeFailures = 10
    /// The protocol's binary header on audio frames: channel, stream id, u16 LE sequence.
    static let audioHeader = 4

    public private(set) var state: State = .idle {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    /// How the last session ended, `reason: detail`.
    public private(set) var lastError: String?
    public private(set) var openedAt: ContinuousClock.Instant?
    /// Mic frames dropped because their Opus packet didn't decode, over the channel's life.
    public private(set) var droppedMicFrames = 0
    public var onStateChange: ((State) -> Void)?
    /// The channel is gone, closed by either side. Called once; the session is finished.
    public var onEnded: (() -> Void)?

    private let channel: any RelayChannel
    private let verifyURL: @MainActor (String) async -> Bool
    private let makeSocket: @MainActor () -> any RelaySocket
    private let makeDecoder: @MainActor () -> (any OpusDecoding)?
    private let now: @MainActor () -> ContinuousClock.Instant
    private var decoder = RelayFrameDecoder()
    private var socket: (any RelaySocket)?
    private var opus: (any OpusDecoding)?
    /// Bumped whenever a session starts or stops, so a late URL check or socket callback does nothing.
    private var generation = 0
    private var lastPing: ContinuousClock.Instant
    private var missedPongs = 0
    private var pingSeq: UInt32 = 0
    private var decodeFailures = 0
    private var ended = false

    public init(
        channel: any RelayChannel,
        verifyURL: @escaping @MainActor (String) async -> Bool,
        makeSocket: @escaping @MainActor () -> any RelaySocket,
        makeDecoder: @escaping @MainActor () -> (any OpusDecoding)?,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { .now }
    ) {
        self.channel = channel
        self.verifyURL = verifyURL
        self.makeSocket = makeSocket
        self.makeDecoder = makeDecoder
        self.now = now
        lastPing = now()
        channel.onClosed = { [weak self] in self?.channelEnded() }
        channel.onBytes = { [weak self] in self?.receive($0) }
    }

    // MARK: Driving

    /// Call about once a second: sends pings while a session runs, and ends it
    /// when the gadget stops answering.
    public func tick(now t: ContinuousClock.Instant) {
        guard !ended, state != .idle, t - lastPing >= Self.pingInterval else { return }
        if missedPongs >= Self.maxMissedPongs { return close(reason: "timeout", detail: "no pong") }
        lastPing = t
        missedPongs += 1
        let seq = pingSeq
        pingSeq &+= 1
        send(.ping, Data([UInt8(seq & 0xFF), UInt8(seq >> 8 & 0xFF), UInt8(seq >> 16 & 0xFF), UInt8(seq >> 24 & 0xFF)]))
    }

    /// Immediate shutdown, including when background time expires. The goodbye is
    /// best effort. A blocked or partial write may be lost, so EOF is also terminal.
    public func closeChannel(detail: String = "phone closed the relay") {
        close(reason: "peer", detail: detail)
        finish(closingChannel: true)
    }

    // MARK: From the gadget

    private func receive(_ bytes: Data) {
        guard !ended else { return }
        for frame in decoder.feed(bytes) {
            handle(frame)
            if ended { return }
        }
        if decoder.error != nil {
            // The stream can't be resynchronized: end the session and the channel;
            // the gadget raises its flag again and a fresh channel starts clean.
            close(reason: "decode", detail: "bad frame from the gadget")
            finish(closingChannel: true)
        }
    }

    private func handle(_ frame: RelayFrame) {
        switch frame.type {
        case .open:
            start(frame.payload)
        case .closed:
            let close = try? JSONDecoder().decode(RelayClose.self, from: frame.payload)
            end(reason: close?.reason ?? "peer", detail: close?.detail ?? "")
        case .text:
            guard state == .open else { return }
            socket?.send(text: String(decoding: frame.payload, as: UTF8.self))
        case .binary:
            guard state == .open else { return }
            socket?.send(binary: frame.payload)
        case .micOpus:
            guard state == .open else { return }
            forwardMic(frame.payload)
        case .ping:
            send(.pong, frame.payload)
        case .pong:
            missedPongs = 0
        case .opened:
            close(reason: "decode", detail: "unexpected frame from the gadget")
        }
    }

    private func start(_ payload: Data) {
        stop()  // the gadget starting over ends whatever was running
        guard let open = try? JSONDecoder().decode(RelayOpen.self, from: payload),
              let url = URL(string: open.url), let scheme = url.scheme?.lowercased(), scheme == "ws" || scheme == "wss"
        else {
            lastError = "decode: bad open"
            send(.closed, Self.json(RelayClose(reason: "decode", detail: "bad open")))
            return
        }
        let mine = generation
        missedPongs = 0
        decodeFailures = 0
        lastPing = now()
        state = .checking
        Task { [weak self] in
            guard let self else { return }
            let ok = await self.verifyURL(open.url)
            guard self.generation == mine, self.state == .checking else { return }
            guard ok else { return self.close(reason: "url", detail: "not this gadget's Hermes address") }
            self.connect(url, open.subprotocol, mine)
        }
    }

    private func connect(_ url: URL, _ subprotocol: String, _ mine: Int) {
        let socket = makeSocket()
        self.socket = socket
        opus = makeDecoder()
        state = .connecting
        socket.onOpen = { [weak self] in
            guard let self, self.generation == mine, self.state == .connecting else { return }
            // A stream failure can synchronously end the session inside write().
            guard self.send(.opened), self.generation == mine, self.state == .connecting else { return }
            self.openedAt = self.now()
            self.state = .open
        }
        socket.onText = { [weak self] text in
            guard let self, self.generation == mine, self.state == .open else { return }
            self.send(.text, Data(text.utf8))
        }
        socket.onBinary = { [weak self] data in
            guard let self, self.generation == mine, self.state == .open else { return }
            self.send(.binary, data)
        }
        socket.onClose = { [weak self] why in
            guard let self, self.generation == mine else { return }
            self.close(reason: "ws", detail: why)
        }
        socket.open(url: url, subprotocol: subprotocol)
    }

    private func forwardMic(_ payload: Data) {
        guard payload.count > Self.audioHeader, let pcm = opus?.decode(Data(payload.dropFirst(Self.audioHeader))) else {
            droppedMicFrames += 1
            decodeFailures += 1
            if decodeFailures > Self.maxDecodeFailures { close(reason: "decode", detail: "Opus packets don't decode") }
            return
        }
        decodeFailures = 0
        var out = Data(payload.prefix(Self.audioHeader))
        out.reserveCapacity(Self.audioHeader + pcm.count * 2)
        for s in pcm { out.append(contentsOf: [UInt8(truncatingIfNeeded: s), UInt8(truncatingIfNeeded: s >> 8)]) }
        socket?.send(binary: out)
    }

    private func channelEnded() {
        if state != .idle {
            lastError = "peer: channel closed"
            stop()
        }
        finish(closingChannel: false)
    }

    // MARK: Ending

    /// Ends the session and tells the gadget why.
    private func close(reason: String, detail: String) {
        guard state != .idle else { return }
        lastError = "\(reason): \(detail)"
        stop()
        send(.closed, Self.json(RelayClose(reason: reason, detail: detail)))
    }

    /// The gadget ended the session: nothing to send back.
    private func end(reason: String, detail: String) {
        guard state != .idle else { return }
        lastError = detail.isEmpty ? reason : "\(reason): \(detail)"
        stop()
    }

    /// Tears the session down without a word to the gadget, and drops its frames still
    /// queued for the gadget (nothing from one session may reach the next).
    private func stop() {
        generation += 1
        channel.discardQueued()
        if let old = socket {
            old.onOpen = nil
            old.onText = nil
            old.onBinary = nil
            old.onClose = nil
            old.close()
        }
        socket = nil
        opus = nil
        openedAt = nil
        state = .idle
    }

    /// The channel can't take more (its buffer is full or it's gone): drop it, so
    /// the gadget sees the loss at once instead of after its ping timeout.
    private func dropChannel(detail: String) {
        guard !ended else { return }
        lastError = "peer: \(detail)"
        stop()
        finish(closingChannel: true)
    }

    private func finish(closingChannel: Bool) {
        guard !ended else { return }
        ended = true
        stop()
        if closingChannel { channel.close() }
        onEnded?()
    }

    // MARK: Writing

    @discardableResult
    private func send(_ type: RelayFrameType, _ payload: Data = Data()) -> Bool {
        guard !ended else { return false }
        guard let bytes = RelayFrame(type, payload).encoded() else {
            close(reason: "ws", detail: "message over 64 KiB")
            return false
        }
        if channel.write(bytes, urgent: type == .ping || type == .pong) { return true }
        dropChannel(detail: "the Bluetooth channel can't keep up")
        return false
    }

    private static func json<T: Encodable>(_ value: T) -> Data { (try? JSONEncoder().encode(value)) ?? Data() }
}
