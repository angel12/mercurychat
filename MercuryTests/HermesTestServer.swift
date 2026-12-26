import CryptoKit
import Foundation
import MercuryKit
import Network
import Testing

/// One JSON-RPC request captured off the scripted WebSocket.
struct TestRPCRequest: Sendable {
    var method: String
    var params: JSONValue
}

/// A scripted answer to one WS JSON-RPC request.
indirect enum TestRPCReply: Sendable {
    case result(JSONValue)
    case error(code: Int, message: String, data: JSONValue? = nil)
    /// Send the reply only once the gate opens. The hold happens off the
    /// socket's queue, so later requests on the same WebSocket are still
    /// answered while this one waits.
    case held(TestRPCReply, TestReplyGate)
}

/// Holds one scripted reply until the test opens it. `reached` is signalled
/// when the held request arrives, so a test can act while it is in flight.
final class TestReplyGate: @unchecked Sendable {
    let reached = TestLatch()
    private let opened = DispatchSemaphore(value: 0)

    func open() { opened.signal() }
    fileprivate func waitUntilOpen() { waitForRelease(opened) }
}

/// The request/response pair for the scripted REST surface.
struct TestHTTPRequest: Sendable {
    var method: String
    var path: String
    /// Header names lowercased.
    var headers: [String: String]
    var body: Data
    /// The raw query string, without the `?` ("" when there is none).
    var query: String = ""
}

struct TestHTTPResponse: Sendable {
    var status: Int
    var body: String
    var afterClientEOF: (@Sendable () -> Void)?
    /// Extra response headers (e.g. a login's `Set-Cookie`).
    var headers: [String: String]

    init(_ status: Int, _ body: String = "{}", headers: [String: String] = [:]) {
        self.status = status
        self.body = body
        self.headers = headers
    }
}

/// A fake Hermes server speaking scripted HTTP *and* WebSocket on ONE port —
/// AppModel probes and dials a single endpoint, so its tests must too. A
/// non-upgrade request is answered by the script and closed; an upgrade
/// request gets the RFC 6455 handshake plus an immediate `gateway.ready`
/// event, which is all GatewayClient needs to reach `.ready`. (Hand-rolled
/// like the package's TestServers: NWListener's own WebSocket options fail
/// with EINVAL on this macOS.)
final class HermesTestServer: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private let handler: @Sendable (TestHTTPRequest) -> TestHTTPResponse
    /// Scripted WS JSON-RPC surface: return a result value to answer a
    /// request, nil for `{}`. Every inbound request is captured in
    /// `rpcRequests` either way.
    private let rpcHandler: (@Sendable (String, JSONValue) -> JSONValue?)?
    /// Scripted JSON-RPC errors: return `(code, message)` to answer a request
    /// with an error instead of a result.
    private let rpcErrorHandler: (@Sendable (String, JSONValue) -> (Int, String)?)?
    /// Scripted whole replies, checked first: return any `TestRPCReply`
    /// (an error with `data`, say) to answer the request with it.
    private let rpcReplyHandler: (@Sendable (String, JSONValue) -> TestRPCReply?)?
    /// Scripted holds: return a gate to delay that request's reply.
    private let rpcHoldHandler: (@Sendable (String, JSONValue) -> TestReplyGate?)?
    private var connections: [Connection] = []
    private var capturedRPCs: [TestRPCRequest] = []
    private var readyEpoch: String?
    private var readyAuthority = false
    private(set) var port: UInt16 = 0

    /// `replay_epoch` carried by the `gateway.ready` sent on each upgrade
    /// (nil = the historical empty payload). Changing it models a gateway
    /// restart for the NEXT socket.
    var replayEpoch: String? {
        get { lock.withLock { readyEpoch } }
        set { lock.withLock { readyEpoch = newValue } }
    }

    /// `gateway.ready` says `session_authority: true` on the next upgrade:
    /// the socket is a v0.23 gateway listener's (canonical wire).
    var sessionAuthority: Bool {
        get { lock.withLock { readyAuthority } }
        set { lock.withLock { readyAuthority = newValue } }
    }

    fileprivate var readyPayload: String {
        var fields: [String: JSONValue] = [:]
        if let epoch = replayEpoch { fields["replay_epoch"] = .string(epoch) }
        if sessionAuthority { fields["session_authority"] = .bool(true) }
        return JSONValue.object(fields).encodedString()
    }

    /// The JSON-RPC requests received over the WebSocket, in arrival order.
    var rpcRequests: [TestRPCRequest] {
        lock.withLock { capturedRPCs }
    }

    static func start(
        rpc: (@Sendable (String, JSONValue) -> JSONValue?)? = nil,
        rpcError: (@Sendable (String, JSONValue) -> (Int, String)?)? = nil,
        rpcHold: (@Sendable (String, JSONValue) -> TestReplyGate?)? = nil,
        rpcReply: (@Sendable (String, JSONValue) -> TestRPCReply?)? = nil,
        replayEpoch: String? = nil,
        handler: @escaping @Sendable (TestHTTPRequest) -> TestHTTPResponse
    ) async throws -> HermesTestServer {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let server = HermesTestServer(
            listener: listener, rpcHandler: rpc, rpcErrorHandler: rpcError,
            rpcReplyHandler: rpcReply, rpcHoldHandler: rpcHold, handler: handler)
        server.replayEpoch = replayEpoch
        do {
            try await server.waitUntilReady()
            return server
        } catch {
            server.stop()
            throw error
        }
    }

    private init(
        listener: NWListener,
        rpcHandler: (@Sendable (String, JSONValue) -> JSONValue?)?,
        rpcErrorHandler: (@Sendable (String, JSONValue) -> (Int, String)?)?,
        rpcReplyHandler: (@Sendable (String, JSONValue) -> TestRPCReply?)?,
        rpcHoldHandler: (@Sendable (String, JSONValue) -> TestReplyGate?)?,
        handler: @escaping @Sendable (TestHTTPRequest) -> TestHTTPResponse
    ) {
        self.listener = listener
        self.rpcHandler = rpcHandler
        self.rpcErrorHandler = rpcErrorHandler
        self.rpcReplyHandler = rpcReplyHandler
        self.rpcHoldHandler = rpcHoldHandler
        self.handler = handler
        // Installed BEFORE start(): a started NWListener without a
        // newConnectionHandler fails with EINVAL.
        listener.newConnectionHandler = { [weak self] nwConnection in
            guard let self else { return }
            let connection = Connection(
                nwConnection, handler: self.handler,
                readyPayload: { [weak self] in self?.readyPayload ?? "{}" }
            ) { [weak self] method, params in
                guard let self else { return .result(.object([:])) }
                self.lock.withLock {
                    self.capturedRPCs.append(TestRPCRequest(method: method, params: params))
                }
                let reply: TestRPCReply
                if let scripted = self.rpcReplyHandler?(method, params) {
                    reply = scripted
                } else if let (code, message) = self.rpcErrorHandler?(method, params) {
                    reply = .error(code: code, message: message)
                } else {
                    reply = .result(self.rpcHandler?(method, params) ?? .object([:]))
                }
                if let gate = self.rpcHoldHandler?(method, params) {
                    return .held(reply, gate)
                }
                return reply
            }
            self.lock.withLock { self.connections.append(connection) }
            connection.begin()
        }
    }

    private func waitUntilReady() async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            let box = ResumeOnce(continuation)
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let self, let port = self.listener.port?.rawValue, port != 0 {
                        self.lock.withLock { self.port = port }
                        box.resume(.success(()))
                    } else {
                        box.resume(.failure(URLError(.cannotConnectToHost)))
                    }
                case .waiting(.posix(.ENETDOWN)):
                    // Bound recovery if the runner is still bringing up loopback.
                    DispatchQueue.global().asyncAfter(deadline: .now() + 10) { [weak box] in
                        box?.resume(.failure(URLError(.timedOut)))
                    }
                case .failed(let error), .waiting(let error):
                    box.resume(.failure(error))
                case .cancelled:
                    box.resume(.failure(CancellationError()))
                default:
                    break
                }
            }
            listener.start(queue: DispatchQueue(label: "test.hermes-server"))
        }
    }

    func stop() {
        dropSockets()
        listener.cancel()
    }

    /// Drop every open socket but keep listening, so the client's supervisor
    /// redials this same server — a network blip, not a shutdown.
    func dropSockets() {
        lock.withLock {
            for connection in connections { connection.cancel() }
            connections = []
        }
    }

    /// Send one server→client frame — an `event`, or a server request — on
    /// every open WebSocket. It rides the socket's queue, so it lands after
    /// any frame already sent.
    func push(_ frame: JSONValue) {
        guard let data = try? JSONEncoder().encode(frame),
            let text = String(data: data, encoding: .utf8)
        else { return }
        let open = lock.withLock { connections }
        for connection in open { connection.push(text) }
    }

    /// Push one gateway event (`{type, session_id, payload}`).
    func pushEvent(_ type: String, sessionID: String?, payload: JSONValue = [:]) {
        var params: [String: JSONValue] = ["type": .string(type), "payload": payload]
        if let sessionID { params["session_id"] = .string(sessionID) }
        push(["jsonrpc": "2.0", "method": "event", "params": .object(params)])
    }

    /// One accepted socket with its own buffer — HTTP requests arrive on
    /// fresh connections (responses are `Connection: close`), while an
    /// upgraded WebSocket stays open.
    private final class Connection: @unchecked Sendable {
        private let nwConnection: NWConnection
        private let handler: @Sendable (TestHTTPRequest) -> TestHTTPResponse
        private let readyPayload: @Sendable () -> String
        /// Captures each WS JSON-RPC request and yields its scripted reply.
        private let rpcSink: @Sendable (String, JSONValue) -> TestRPCReply
        private var buffer = Data()
        private var upgraded = false
        /// Set once a non-upgrade request has been answered. The reply is
        /// `Connection: close`, so nothing more is read — otherwise a later
        /// receive (the client's half-close, say) re-parses the request
        /// still in the buffer and runs the handler twice.
        private var answered = false

        init(
            _ nwConnection: NWConnection,
            handler: @escaping @Sendable (TestHTTPRequest) -> TestHTTPResponse,
            readyPayload: @escaping @Sendable () -> String,
            rpcSink: @escaping @Sendable (String, JSONValue) -> TestRPCReply
        ) {
            self.nwConnection = nwConnection
            self.handler = handler
            self.readyPayload = readyPayload
            self.rpcSink = rpcSink
        }

        private let queue = DispatchQueue(label: "test.hermes-connection")

        func begin() {
            nwConnection.start(queue: queue)
            receiveNext()
        }

        /// A server-initiated frame; dropped unless this is an upgraded
        /// WebSocket (plain HTTP sockets share the list).
        func push(_ text: String) {
            queue.async { [self] in
                if upgraded { sendText(text) }
            }
        }

        func cancel() {
            nwConnection.cancel()
        }

        private func receiveNext() {
            nwConnection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
                [weak self] data, _, isComplete, error in
                guard let self, error == nil, !self.answered else { return }
                if let data { self.buffer.append(data) }
                if !self.upgraded {
                    self.tryHandleHTTP(isComplete: isComplete)
                } else {
                    self.drainRPCFrames()
                }
                if !isComplete && !self.answered { self.receiveNext() }
            }
        }

        private func tryHandleHTTP(isComplete: Bool) {
            guard let headEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if isComplete { nwConnection.cancel() }
                return
            }
            guard let head = String(data: buffer[..<headEnd.lowerBound], encoding: .utf8)
            else {
                nwConnection.cancel()
                return
            }
            // Parse before the upgrade check: an upgrade request is scripted
            // like any other, so a test can refuse it.
            let lines = head.components(separatedBy: "\r\n")
            let requestParts = (lines.first ?? "").components(separatedBy: " ")
            guard requestParts.count >= 2 else {
                nwConnection.cancel()
                return
            }
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].lowercased()] =
                    line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            let contentLength = headers["content-length"].flatMap(Int.init) ?? 0
            let body = buffer[headEnd.upperBound...]
            guard body.count >= contentLength else { return }

            // Strip any query string — the scripts match bare paths; the
            // query rides along separately for scripts that need it.
            let target = requestParts[1].split(separator: "?", maxSplits: 1)
            let response = handler(
                TestHTTPRequest(
                    method: requestParts[0],
                    path: String(target.first ?? ""),
                    headers: headers,
                    body: Data(body.prefix(contentLength)),
                    query: target.count > 1 ? String(target[1]) : ""))

            if head.lowercased().contains("upgrade: websocket") {
                // Only an explicit 401 refuses the upgrade: GatewayClient
                // maps that onto the "(4401)" credential rejection, which is
                // what stops a redial storm and demands re-auth. Every other
                // status upgrades, so scripts that answer unlisted paths with
                // a catch-all 404 keep working unchanged.
                if response.status != 401 {
                    upgraded = true
                    buffer.removeSubrange(..<headEnd.upperBound)
                    nwConnection.send(
                        content: Self.handshakeResponse(head: head),
                        isComplete: true, completion: .idempotent)
                    let payload = readyPayload()
                    sendText(
                        #"{"jsonrpc": "2.0", "method": "event", "params": {"type": "gateway.ready", "payload": "#
                            + payload + "}}")
                    // Frames pipelined behind the upgrade head are already
                    // in the buffer — drain them now, not on the next read.
                    drainRPCFrames()
                    return
                }
            }

            answered = true
            buffer.removeAll()
            if let observed = response.afterClientEOF {
                if !isComplete {
                    nwConnection.receive(minimumIncompleteLength: 1, maximumLength: 1) {
                        [weak self] data, _, complete, error in
                        guard complete, error == nil, data?.isEmpty != false else {
                            self?.cancel()
                            return
                        }
                        observed()
                        self?.sendResponse(response)
                    }
                    return
                }
                observed()
            }
            sendResponse(response)
        }

        private func sendResponse(_ response: TestHTTPResponse) {
            let reason = response.status == 200 ? "OK" : "Error"
            let text =
                "HTTP/1.1 \(response.status) \(reason)\r\n"
                + "Content-Type: application/json\r\n"
                + response.headers.map { "\($0.key): \($0.value)\r\n" }.joined()
                + "Content-Length: \(response.body.utf8.count)\r\n"
                + "Connection: close\r\n\r\n\(response.body)"
            nwConnection.send(
                content: Data(text.utf8), isComplete: true,
                completion: .contentProcessed { [weak self] _ in
                    self?.nwConnection.cancel()
                })
        }

        private static func handshakeResponse(head: String) -> Data {
            let key =
                head.components(separatedBy: "\r\n")
                .first { $0.lowercased().hasPrefix("sec-websocket-key:") }?
                .split(separator: ":", maxSplits: 1).last?
                .trimmingCharacters(in: .whitespaces) ?? ""
            let accept = Data(
                Insecure.SHA1.hash(
                    data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
            ).base64EncodedString()
            return Data(
                ("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n"
                    + "Connection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n").utf8)
        }

        /// Decode complete (masked) client frames off the buffer and answer
        /// each JSON-RPC request with its scripted result. Same frame
        /// grammar as the package's TestServers.
        private func drainRPCFrames() {
            while buffer.count >= 2 {
                let opcode = buffer[buffer.startIndex] & 0x0F
                let second = buffer[buffer.index(after: buffer.startIndex)]
                let masked = second & 0x80 != 0
                var length = Int(second & 0x7F)
                var offset = 2
                let bytes = Array(buffer)
                if length == 126 {
                    guard bytes.count >= 4 else { return }
                    length = Int(bytes[2]) << 8 | Int(bytes[3])
                    offset = 4
                } else if length == 127 {
                    guard bytes.count >= 10 else { return }
                    length = bytes[2..<10].reduce(0) { $0 << 8 | Int($1) }
                    offset = 10
                }
                let maskLength = masked ? 4 : 0
                guard bytes.count >= offset + maskLength + length else { return }
                var payload = Array(bytes[(offset + maskLength)..<(offset + maskLength + length)])
                if masked {
                    let key = Array(bytes[offset..<(offset + 4)])
                    for index in payload.indices { payload[index] ^= key[index % 4] }
                }
                buffer.removeFirst(offset + maskLength + length)
                if opcode == 0x1 { handleRPCText(Data(payload)) }
            }
        }

        private func handleRPCText(_ payload: Data) {
            guard let frame = try? JSONDecoder().decode(JSONValue.self, from: payload),
                let method = frame["method"]?.stringValue,
                let id = frame["id"]?.intValue
            else { return }
            var reply = rpcSink(method, frame["params"] ?? .null)
            var gate: TestReplyGate?
            if case .held(let inner, let hold) = reply {
                reply = inner
                gate = hold
            }
            var response: [String: JSONValue] = ["jsonrpc": "2.0", "id": .number(Double(id))]
            switch reply {
            case .result(let result):
                response["result"] = result
            case .error(let code, let message, let data):
                var error: [String: JSONValue] = ["code": .number(Double(code)), "message": .string(message)]
                if let data { error["data"] = data }
                response["error"] = .object(error)
            case .held:
                Issue.record("A test RPC reply cannot have two holds")
                response["error"] = ["code": -32603, "message": "Nested test holds"]
                gate = nil
            }
            guard let data = try? JSONEncoder().encode(JSONValue.object(response)),
                let text = String(data: data, encoding: .utf8)
            else { return }
            guard let gate else {
                sendText(text)
                return
            }
            gate.reached.signal()
            DispatchQueue.global().async { [self] in
                gate.waitUntilOpen()
                sendText(text)
            }
        }

        private func sendText(_ text: String) {
            nwConnection.send(content: HermesTestServer.textFrame(text), isComplete: true, completion: .idempotent)
        }
    }

    static func textFrame(_ text: String) -> Data {
        let payload = Data(text.utf8)
        var frame = Data([0x81])
        switch payload.count {
        case 0..<126:
            frame.append(UInt8(payload.count))
        case 126...65535:
            frame.append(126)
            withUnsafeBytes(of: UInt16(payload.count).bigEndian) { frame.append(contentsOf: $0) }
        default:
            frame.append(127)
            withUnsafeBytes(of: UInt64(payload.count).bigEndian) { frame.append(contentsOf: $0) }
        }
        frame.append(payload)
        return frame
    }
}

/// Continuation guard: listener state handlers can fire more than once.
private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(_ result: Result<T, Error>) {
        let taken = lock.withLock {
            let taken = continuation
            continuation = nil
            return taken
        }
        taken?.resume(with: result)
    }
}

// MARK: Shared polling helpers

/// Poll until `condition` holds. Socket callbacks land on background queues
/// and the update pump hops back to the MainActor, so state a test is waiting
/// on becomes true a few hops after the call that caused it.
///
/// The deadline only bounds how long a broken test takes to fail: a passing
/// wait returns as soon as its condition holds. Swift Testing starts the
/// whole target at once, and nearly every suite shares the one MainActor, so
/// on a 3-core CI runner an ordinary wait can sit 10 s or more behind other
/// tests' work. Keep it well past that and inside the suites' 1-minute
/// `timeLimit`, and don't pass a shorter one for a wait that must succeed.
@MainActor
func eventually(
    within seconds: TimeInterval = 30, _ condition: @MainActor () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        do { try await Task.sleep(for: .milliseconds(10)) } catch { return false }
    }
    return condition()
}

/// Snapshot the UserDefaults keys a ready-time save writes.
@MainActor
func snapshotDefaults() -> [(String, Any?)] {
    ["lastServer", "savedServers"].map { ($0, UserDefaults.standard.object(forKey: $0)) }
}

@MainActor
func restoreDefaults(_ prior: [(String, Any?)]) {
    for (key, value) in prior {
        if let value {
            UserDefaults.standard.set(value, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}

/// A held reply must never become a passing test just because its deadline elapsed.
func waitForRelease(_ semaphore: DispatchSemaphore, sourceLocation: SourceLocation = #_sourceLocation) {
    if semaphore.wait(timeout: .now() + 10) == .timedOut {
        Issue.record("Server hold was not released within 10 seconds", sourceLocation: sourceLocation)
    }
}

/// Holds one scripted HTTP answer until the test releases it.
final class RequestHold: @unchecked Sendable {
    let reached = TestLatch()
    private let released = DispatchSemaphore(value: 0)
    func release() { released.signal() }
    func wait() {
        reached.signal()
        waitForRelease(released)
    }
}

/// A one-shot cross-thread flag. The scripted server runs its handler on its
/// own queue, so a test that needs to act *while* a request is in flight has
/// to learn that it landed from off the MainActor.
final class TestLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var signalled = false

    func signal() {
        lock.lock()
        signalled = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return signalled
    }

    /// The flag is sticky, so a late wait can't miss it; the deadline only
    /// bounds a request that never arrives. The 10 s hold is shorter than the 30 s polling deadline.
    func wait(within seconds: TimeInterval = 10) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if isSet { return true }
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return false }
        }
        return isSet
    }
}
