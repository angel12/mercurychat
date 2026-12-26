import Foundation
import Darwin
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

    /// Keep the read side open independently of Network.framework's
    /// connection state after FIN. Run blocking socket calls off the executor.
    private static func exchange(_ request: Data, port: UInt16) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(with: Result { try sendAndHalfClose(request, port: port) })
            }
        }
    }

    private static func sendAndHalfClose(_ request: Data, port: UInt16) throws -> Data {
        func socketError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw socketError() }
        defer { close(fd) }

        var enabled: Int32 = 1
        var seconds: Int32 = 10
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(fd, IPPROTO_TCP, TCP_CONNECTIONTIMEOUT, &seconds, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
        else { throw socketError() }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw socketError() }
        try request.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let n = send(fd, bytes.baseAddress?.advanced(by: sent), bytes.count - sent, 0)
                guard n > 0 else { throw socketError() }
                sent += n
            }
        }
        guard shutdown(fd, SHUT_WR) == 0 else { throw socketError() }

        var reply = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = recv(fd, &buffer, buffer.count, 0)
            guard n >= 0 else { throw socketError() }
            if n == 0 { return reply }
            reply.append(contentsOf: buffer.prefix(n))
        }
    }
}
