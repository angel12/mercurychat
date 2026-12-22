import Foundation
import GadgetCore
import Network
import Testing

/// A local WebSocket server: accepts one subprotocol, echoes each message, and closes on "bye".
final class EchoServer: @unchecked Sendable {
    private let listener: NWListener

    init(subprotocol: String) throws {
        let ws = NWProtocolWebSocket.Options()
        ws.setClientRequestHandler(.main) { offered, _ in
            offered.contains(subprotocol)
                ? NWProtocolWebSocket.Response(status: .accept, subprotocol: subprotocol)
                : NWProtocolWebSocket.Response(status: .reject, subprotocol: nil)
        }
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        listener = try NWListener(using: params, on: .any)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .main)
            Self.echo(connection)
        }
    }

    /// Starts listening on loopback and returns the URL to connect to.
    func start() async throws -> URL {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<URL, Error>) in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    c.resume(returning: URL(string: "ws://127.0.0.1:\(listener.port!.rawValue)/gadget")!)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    c.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: .main)
        }
    }

    func stop() { listener.cancel() }

    private static func echo(_ connection: NWConnection) {
        connection.receiveMessage { data, context, _, error in
            guard error == nil, let data,
                  let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            else { return }
            if meta.opcode == .text, String(decoding: data, as: UTF8.self) == "bye" {
                let close = NWProtocolWebSocket.Metadata(opcode: .close)
                close.closeCode = .protocolCode(.normalClosure)
                connection.send(
                    content: nil, contentContext: .init(identifier: "close", metadata: [close]), isComplete: true,
                    completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            let reply = NWProtocolWebSocket.Metadata(opcode: meta.opcode)
            connection.send(
                content: data, contentContext: .init(identifier: "echo", metadata: [reply]), isComplete: true,
                completion: .idempotent)
            echo(connection)
        }
    }
}

@MainActor
final class EventLog {
    private(set) var items: [String] = []

    func add(_ item: String) { items.append(item) }

    /// 30 s like `eventually`: the whole target shares the main actor, and
    /// `EchoServer` runs on the main queue too, so on a loaded CI runner an
    /// event can wait well past 5 s behind other suites. A hit returns at once.
    func wait(for prefix: String, timeout: Duration = .seconds(30)) async throws {
        let deadline = ContinuousClock.now + timeout
        while !items.contains(where: { $0.hasPrefix(prefix) }) {
            guard ContinuousClock.now < deadline else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

@MainActor
@Suite("relay socket", .serialized)
struct URLSessionRelaySocketTests {
    private func wire(_ socket: URLSessionRelaySocket, _ log: EventLog) {
        socket.onOpen = { log.add("open") }
        socket.onText = { log.add("text \($0)") }
        socket.onBinary = { log.add("binary \($0.count)") }
        socket.onClose = { log.add("close \($0)") }
    }

    @Test func opensWithTheSubprotocolAndPassesMessages() async throws {
        let server = try EchoServer(subprotocol: "hermes-gadget.v1")
        let url = try await server.start()
        defer { server.stop() }
        let socket = URLSessionRelaySocket()
        let log = EventLog()
        wire(socket, log)
        socket.open(url: url, subprotocol: "hermes-gadget.v1")
        try await log.wait(for: "open")
        socket.send(text: "hello")
        try await log.wait(for: "text hello")
        socket.send(binary: Data(count: 1_000))
        try await log.wait(for: "binary 1000")
        socket.close()
        try await Task.sleep(for: .milliseconds(200))
        #expect(!log.items.contains { $0.hasPrefix("close") })  // close() is silent
    }

    @Test func aServerCloseIsReportedOnce() async throws {
        let server = try EchoServer(subprotocol: "hermes-gadget.v1")
        let url = try await server.start()
        defer { server.stop() }
        let socket = URLSessionRelaySocket()
        let log = EventLog()
        wire(socket, log)
        socket.open(url: url, subprotocol: "hermes-gadget.v1")
        try await log.wait(for: "open")
        socket.send(text: "bye")
        try await log.wait(for: "close")
        try await Task.sleep(for: .milliseconds(300))
        #expect(log.items.filter { $0.hasPrefix("close") }.count == 1)
    }

    /// Refused by `HermesTestServer`, which closes once its answer is sent.
    /// Network.framework's WebSocket server leaves a refused socket open, and
    /// closing it before the answer goes out leaves URLSession waiting forever.
    @Test func aRefusedUpgradeNeverOpens() async throws {
        let server = try await HermesTestServer.start { _ in TestHTTPResponse(401) }
        defer { server.stop() }
        let socket = URLSessionRelaySocket()
        let log = EventLog()
        wire(socket, log)
        socket.open(
            url: URL(string: "ws://127.0.0.1:\(server.port)/gadget")!, subprotocol: "hermes-gadget.v1")
        try await log.wait(for: "close")
        #expect(!log.items.contains("open"))
    }
}
