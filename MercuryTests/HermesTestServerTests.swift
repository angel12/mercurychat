import Foundation
import Network
import Testing

/// The scripted server must answer each HTTP request exactly once. It used
/// to keep receiving after replying, and any later read — the client's
/// half-close, say — re-parsed the request still in the buffer and ran the
/// handler again, so tests counting REST hits saw doubles.
@Suite("HermesTestServer", .timeLimit(.minutes(1)))
struct HermesTestServerTests {
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func increment() { lock.withLock { value += 1 } }
    }

    @Test func aURLSessionGetRunsTheHandlerOnce() async throws {
        let hits = Counter()
        let server = try await HermesTestServer.start { request in
            if request.path == "/api/sessions/s1/messages" { hits.increment() }
            return TestHTTPResponse(200, #"{"messages": []}"#)
        }
        defer { server.stop() }

        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/api/sessions/s1/messages"))
        let (_, response) = try await URLSession(configuration: .ephemeral).data(from: url)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)

        // Leave room for a stray second parse to land before counting.
        try await Task.sleep(for: .milliseconds(300))
        #expect(hits.count == 1)
    }

    /// A client that half-closes after its request makes the server's next
    /// receive report EOF — the read that used to re-run the handler.
    @Test(arguments: ["GET", "POST"])
    func aHalfClosedRequestRunsTheHandlerOnce(method: String) async throws {
        let hits = Counter()
        let eof = TestLatch()
        let server = try await HermesTestServer.start { request in
            hits.increment()
            var response = TestHTTPResponse(200, request.method == method ? "{}" : "wrong method")
            response.afterClientEOF = { eof.signal() }
            return response
        }
        defer { server.stop() }

        let body = method == "POST" ? #"{"a": 1}"# : ""
        let request =
            "\(method) /api/thing HTTP/1.1\r\nHost: 127.0.0.1\r\n"
            + "Content-Length: \(body.utf8.count)\r\n\r\n\(body)"
        let reply = try await Self.exchange(Data(request.utf8), port: server.port)
        #expect(eof.isSet)
        let expected = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
            + "Content-Length: 2\r\nConnection: close\r\n\r\n{}"
        #expect(reply == Data(expected.utf8))
        #expect(hits.count == 1)
    }

    @Test(arguments: [125, 126, 65_535, 65_536])
    func encodesTheCompleteWebSocketPayload(count: Int) throws {
        let frame = HermesTestServer.textFrame(String(repeating: "a", count: count))
        let header: [UInt8]
        switch count {
        case 125: header = [0x81, 125]
        case 126: header = [0x81, 126, 0, 126]
        case 65_535: header = [0x81, 126, 255, 255]
        default: header = [0x81, 127, 0, 0, 0, 0, 0, 1, 0, 0]
        }
        #expect(frame == Data(header) + Data(repeating: 97, count: count))
    }

    /// Sends `request` then FIN, and collects the reply until the server closes.
    /// Loopback can briefly report ENETDOWN while resolving the path on CI.
    /// Allow recovery within the exchange deadline, but fail immediately on
    /// other errors such as exhausted ephemeral ports.
    private static func exchange(_ request: Data, port: UInt16) async throws -> Data {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let connection = NWConnection(
            host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: parameters)
        defer { connection.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            let reply = Reply(continuation)
            connection.stateUpdateHandler = { state in
                switch state {
                case .waiting(.posix(.ENETDOWN)): break
                case .waiting(let error), .failed(let error): reply.finish(throwing: error)
                default: break
                }
            }
            @Sendable func next() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
                    data, _, isComplete, error in
                    if let data { reply.append(data) }
                    if let error {
                        reply.finish(throwing: error)
                    } else if isComplete {
                        reply.finish()
                    } else {
                        next()
                    }
                }
            }
            connection.start(queue: DispatchQueue(label: "test.hermes-client"))
            DispatchQueue.global().asyncAfter(deadline: .now() + 10) { [weak reply] in
                reply?.finish(throwing: URLError(.timedOut))
            }
            connection.send(content: request, contentContext: .finalMessage, isComplete: true,
                completion: .contentProcessed { error in
                    if let error { reply.finish(throwing: error) }
                })
            next()
        }
    }

    /// The bytes read so far, and the continuation resumed exactly once.
    private final class Reply: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private var continuation: CheckedContinuation<Data, Error>?

        init(_ continuation: CheckedContinuation<Data, Error>) {
            self.continuation = continuation
        }

        func append(_ bytes: Data) { lock.withLock { data.append(bytes) } }

        func finish(throwing error: Error? = nil) {
            let (taken, collected) = lock.withLock {
                let taken = continuation
                continuation = nil
                return (taken, data)
            }
            if let error {
                taken?.resume(throwing: error)
            } else {
                taken?.resume(returning: collected)
            }
        }
    }
}
