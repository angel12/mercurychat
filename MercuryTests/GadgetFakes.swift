import Foundation
import GadgetCore

@MainActor
final class FakeLink: GadgetLinking {
    let id: UUID
    var isConnected = false
    var onDisconnect: ((ConsoleError?) -> Void)?
    var staysConnected = false
    var onRelayWanted: ((UInt16, Bool) -> Void)?
    /// Runs inside `connect()`, as the real link's discovery reads the relay characteristic.
    var onConnect: (() -> Void)?
    /// Runs inside `openRelayChannel`, before it returns.
    var onOpenRelay: (() -> Void)?
    var relayChannel = FakeRelayChannel()
    var relayOpenError: ConsoleError?
    private(set) var relayPSMs: [UInt16] = []
    var sendGate: CallGate?
    var connectError: ConsoleError?
    /// Replies queued per command line, consumed in order. A line with no
    /// queued reply times out, as an unanswered line would.
    var replies: [String: [Result<ConsoleReply, ConsoleError>]] = [:]
    private(set) var sent: [String] = []

    init(id: UUID = UUID()) { self.id = id }

    func queue(_ line: String, _ reply: ConsoleReply) { replies[line, default: []].append(.success(reply)) }
    func queue(_ line: String, error: ConsoleError) { replies[line, default: []].append(.failure(error)) }

    func connect() async throws {
        if let connectError { throw connectError }
        isConnected = true
        onConnect?()
    }

    func disconnect() { isConnected = false }

    func openRelayChannel(psm: UInt16) async throws -> any RelayChannel {
        relayPSMs.append(psm)
        onOpenRelay?()
        if let relayOpenError { throw relayOpenError }
        return relayChannel
    }

    func send(_ command: ConsoleCommand) async throws -> ConsoleReply {
        sent.append(command.line)
        if let sendGate { await sendGate.arrive() }
        guard var queue = replies[command.line], !queue.isEmpty else { throw ConsoleError.timeout }
        let next = queue.removeFirst()
        replies[command.line] = queue
        return try next.get()
    }
}

@MainActor
final class FakeCentral: GadgetCentral {
    var state: CentralState = .poweredOn
    var onStateChange: ((CentralState) -> Void)?
    var onDiscover: ((DiscoveredGadget) -> Void)?
    private(set) var scanning = false
    /// Whether the radio was brought up (on iOS that asks for Bluetooth permission).
    private(set) var activated = false
    var links: [UUID: FakeLink] = [:]

    func activate() { activated = true }
    func startScan() {
        activated = true
        scanning = true
    }
    func stopScan() { scanning = false }

    func link(for id: UUID) -> any GadgetLinking {
        if let l = links[id] { return l }
        let l = FakeLink(id: id)
        links[id] = l
        return l
    }

    func fakeLink(_ id: UUID) -> FakeLink { link(for: id) as! FakeLink }
}

enum GadgetFixtures {
    static func status(
        deviceID: String = "hg-1", name: String = "Desk", phase: String = "online", paired: Bool = true,
        server: String = "ws://10.0.0.2:8765/gadget", pairingCode: String? = nil, unpairedReason: String? = nil, network: Bool = true,
        error: String? = nil
    ) -> ConsoleReply {
        var json = """
            {"device_id":"\(deviceID)","name":"\(name)","board":"lilygo-tdeck-plus","firmware":"0.9.1",\
            "phase":"\(phase)","screen":"idle","paired":\(paired),"server":"\(server)","network":\(network)
            """
        if let pairingCode { json += #","pairing_code":"\#(pairingCode)""# }
        if let unpairedReason { json += #","unpaired_reason":"\#(unpairedReason)""# }
        if let error { json += #","error":"\#(error)""# }
        return .tagged(tag: "status", body: json + "}")
    }
}

@MainActor
final class FakeRelayChannel: RelayChannel {
    var onBytes: ((Data) -> Void)?
    var onClosed: (() -> Void)?
    /// False makes `write` refuse, as a full send buffer would.
    var accepts = true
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

/// Lets the session's URL-check task run.
func settle() async {
    for _ in 0..<10 { await Task.yield() }
}
