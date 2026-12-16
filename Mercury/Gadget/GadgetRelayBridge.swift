import Foundation
import GadgetCore
import os

#if os(iOS)
    import UIKit
#endif

/// One WebSocket to Hermes for one relay session. Single use: `RelaySession`
/// makes a new one for each session.
@MainActor
final class URLSessionRelaySocket: NSObject, RelaySocket {
    var onOpen: (() -> Void)?
    var onText: ((String) -> Void)?
    var onBinary: ((Data) -> Void)?
    var onClose: ((String) -> Void)?

    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var finished = false

    private enum Incoming: Sendable {
        case text(String), binary(Data), other, failed(String)
    }

    func open(url: URL, subprotocol: String) {
        guard session == nil, !finished else { return }
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
        let task = session.webSocketTask(with: url, protocols: [subprotocol])
        // A relay frame holds at most 64 KiB, so a bigger message fails the socket here.
        task.maximumMessageSize = RelayFrame.maxPayload
        self.session = session
        self.task = task
        task.resume()
        receive()
    }

    func send(text: String) { send(.string(text)) }
    func send(binary: Data) { send(.data(binary)) }

    /// Closes without calling `onClose`.
    func close() {
        guard !finished else { return }
        finished = true
        task?.cancel(with: .normalClosure, reason: nil)
        session?.invalidateAndCancel()  // a URLSession holds its delegate until invalidated
        task = nil
        session = nil
    }

    private func finish(_ why: String) {
        guard !finished else { return }
        close()
        onClose?(why)
    }

    private func send(_ message: URLSessionWebSocketTask.Message) {
        guard !finished, let task else { return }
        task.send(message) { [weak self] error in
            guard let error else { return }
            let why = error.localizedDescription
            Task { @MainActor in self?.finish(why) }
        }
    }

    private func receive() {
        task?.receive { [weak self] result in
            let event: Incoming
            switch result {
            case .success(.string(let text)): event = .text(text)
            case .success(.data(let data)): event = .binary(data)
            case .success: event = .other
            case .failure(let error): event = .failed(error.localizedDescription)
            }
            Task { @MainActor in self?.handle(event) }
        }
    }

    private func handle(_ event: Incoming) {
        guard !finished else { return }
        switch event {
        case .text(let text): onText?(text)
        case .binary(let data): onBinary?(data)
        case .other: break
        case .failed(let why): return finish(why)
        }
        if !finished { receive() }
    }
}

extension URLSessionRelaySocket: URLSessionWebSocketDelegate {
    nonisolated func urlSession(
        _ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?
    ) {
        Task { @MainActor [weak self] in
            guard let self, !self.finished else { return }
            self.onOpen?()
        }
    }

    nonisolated func urlSession(
        _ session: URLSession, webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?
    ) {
        let code = closeCode.rawValue
        Task { @MainActor [weak self] in self?.finish("Hermes closed the connection (\(code))") }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let why = error?.localizedDescription ?? "connection ended"
        Task { @MainActor [weak self] in self?.finish(why) }
    }
}

/// Relay events in the unified log (subsystem com.spencermcguire.mercurychat, category gadget-relay).
enum RelayLog {
    static let logger = Logger(subsystem: "com.spencermcguire.mercurychat", category: "gadget-relay")

    static func note(_ message: String) {
        logger.notice("\(message, privacy: .public)")
    }
}

#if os(iOS)
    /// Keeps Mercury running while a relay session is active, so a Hermes reply
    /// that arrives in a quiet gap of Bluetooth traffic still gets through. iOS
    /// grants a limited time (~30 s) and doesn't refill it by starting another task:
    /// one begun with seconds left gets Mercury killed. When the time runs out the
    /// relay is closed (`onExpire`) and Mercury is suspended. Only GATT events wake a
    /// `bluetooth-central` app, not L2CAP data, so the gadget sends a GATT notify every
    /// few seconds while a channel is open, which keeps Mercury running while locked.
    @MainActor
    final class RelayBackgroundTime {
        private var task: UIBackgroundTaskIdentifier = .invalid
        /// Below this much time left, no new task is begun: iOS doesn't refill the time
        /// by starting another, and a task begun with seconds left gets Mercury killed.
        static let minimumGrant: TimeInterval = 10
        /// The time ran out and Mercury is about to be suspended.
        var onExpire: (() -> Void)?

        func setActive(_ active: Bool) {
            if active {
                guard task == .invalid else { return }
                let app = UIApplication.shared
                guard app.applicationState == .active || app.backgroundTimeRemaining > Self.minimumGrant else { return }
                task = UIApplication.shared.beginBackgroundTask(withName: "Gadget relay") { [weak self] in
                    RelayLog.note("background time expired, remaining \(UIApplication.shared.backgroundTimeRemaining)")
                    MainActor.assumeIsolated {
                        self?.onExpire?()
                        self?.end()
                    }
                }
                let r = UIApplication.shared.backgroundTimeRemaining
                RelayLog.note("background task \(task.rawValue) begun, remaining \(r > 1e6 ? "inf" : String(Int(r)))")
            } else {
                end()
            }
        }

        private func end() {
            guard task != .invalid else { return }
            RelayLog.note("background task \(task.rawValue) ended")
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
    }
#endif
