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
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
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
private final class EventLog {
    var opened = false
    var texts: [String] = []
    var binaries: [Data] = []
    var closes: [String] = []

    init(_ socket: URLSessionRelaySocket) {
        socket.onOpen = { self.opened = true }
        socket.onText = { self.texts.append($0) }
        socket.onBinary = { self.binaries.append($0) }
        socket.onClose = { self.closes.append($0) }
    }
}

@MainActor
@Suite("relay socket", .serialized)
struct URLSessionRelaySocketTests {
    @Test func opensWithTheSubprotocolAndPassesMessages() async throws {
        let server = try EchoServer(subprotocol: "hermes-gadget.v1")
        let url = try await server.start()
        defer { server.stop() }
        let socket = URLSessionRelaySocket()
        let log = EventLog(socket)
        socket.open(url: url, subprotocol: "hermes-gadget.v1")
        try #require(await eventually { log.opened })
        socket.send(text: "hello")
        try #require(await eventually { !log.texts.isEmpty })
        #expect(log.texts == ["hello"])
        let payload = Data((0..<1_000).map { UInt8(truncatingIfNeeded: $0) })
        socket.send(binary: payload)
        try #require(await eventually { !log.binaries.isEmpty })
        #expect(log.binaries == [payload])
        socket.close()
        try await Task.sleep(for: .milliseconds(200))
        #expect(log.closes.isEmpty)  // close() is silent
    }

    @Test func aServerCloseIsReportedOnce() async throws {
        let server = try EchoServer(subprotocol: "hermes-gadget.v1")
        let url = try await server.start()
        defer { server.stop() }
        let socket = URLSessionRelaySocket()
        let log = EventLog(socket)
        socket.open(url: url, subprotocol: "hermes-gadget.v1")
        try #require(await eventually { log.opened })
        socket.send(text: "bye")
        try #require(await eventually { !log.closes.isEmpty })
        try await Task.sleep(for: .milliseconds(300))
        #expect(log.closes.count == 1)
    }

    /// Refused by `HermesTestServer`, which closes once its answer is sent.
    /// Network.framework's WebSocket server leaves a refused socket open, and
    /// closing it before the answer goes out leaves URLSession waiting forever.
    @Test func aRefusedUpgradeNeverOpens() async throws {
        let server = try await HermesTestServer.start { _ in TestHTTPResponse(401) }
        defer { server.stop() }
        let socket = URLSessionRelaySocket()
        let log = EventLog(socket)
        socket.open(
            url: URL(string: "ws://127.0.0.1:\(server.port)/gadget")!, subprotocol: "hermes-gadget.v1")
        try #require(await eventually { !log.closes.isEmpty })
        #expect(!log.opened)
    }
}
