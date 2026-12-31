import Foundation
import MercuryKit

/// What the user chose on a notification.
enum PushAnswer: Equatable, Sendable {
    case approve, deny
    case reply(String)
}

/// Why an answer given on a notification didn't take effect, in words to show.
struct PushAnswerFailure: Error, Equatable {
    var title: String
    var message: String
}

/// Answers from a notification without opening the app. It uses its own connection: iOS may have
/// launched the app in the background just for this, with no window and nothing connected, and an
/// open chat's connection must not be disturbed.
extension AppModel {
    /// iOS allows about 30 seconds for a notification action.
    static let pushAnswerTimeout: Duration = .seconds(22)

    /// Nil once Hermes has the answer. `shown` is what the notification said.
    func answerPush(
        _ answer: PushAnswer, payload: PushPayload, shown: PushPreviewPresentation,
        timeout: Duration = AppModel.pushAnswerTimeout
    ) async -> PushAnswerFailure? {
        let work = Task { () -> PushAnswerFailure? in
            do {
                try await self.deliver(answer, payload: payload, shown: shown)
                return nil
            } catch let failure as PushAnswerFailure {
                return failure
            } catch HermesError.rpcError {
                return Self.failure(answer, "Hermes couldn't open this session. Open Mercury to answer.")
            } catch {
                return Self.failure(answer, "Couldn't reach Hermes. Open Mercury to try again.")
            }
        }
        let limit = Task {
            try await Task.sleep(for: timeout)
            work.cancel()
        }
        defer { limit.cancel() }
        return await work.value
    }

    private static func failure(_ answer: PushAnswer, _ reason: String) -> PushAnswerFailure {
        switch answer {
        case .approve: .init(title: "Not approved", message: reason)
        case .deny: .init(title: "Not denied", message: reason)
        // The typed text is only here now, so it goes back to the user.
        case .reply(let text): .init(title: "Reply not sent", message: "\(reason)\n\n“\(text)”")
        }
    }

    private func deliver(
        _ answer: PushAnswer, payload: PushPayload, shown: PushPreviewPresentation
    ) async throws {
        // Decrypted again rather than read from the notification: the relay could have changed its
        // plain fields, but not what was sealed for this device.
        guard let (preview, record) = await push.preview(for: payload),
            let endpoint = try? ServerEndpoint.parse(record.server).endpoint
        else { throw Self.failure(answer, "This device's pairing has changed. Open Mercury to answer.") }
        guard shown == PushPreviewPresentation(preview, kind: payload.kind) else {
            throw Self.failure(answer, "The notification didn't match what Hermes sent. Open Mercury to answer.")
        }
        // Not every command that is complete could be read there.
        guard answer != .approve || shown.category == .approval else {
            throw Self.failure(answer, "Open Mercury to answer.")
        }
        let profile = record.profile.isEmpty ? nil : record.profile

        switch (answer, preview) {
        case (.approve, .approval(let shown)) where shown.canApprove:
            try await withPushConnection(to: endpoint, for: answer) { connection in
                try await Self.settle(shown, approve: true, profile: profile, on: connection)
            }
        case (.deny, .approval(let shown)) where shown.canDeny:
            try await withPushConnection(to: endpoint, for: answer) { connection in
                try await Self.settle(shown, approve: false, profile: profile, on: connection)
            }
        case (.reply(let text), .message(let shown)):
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, let sessionID = shown.sessionID else {
                throw Self.failure(answer, "There was nothing to send.")
            }
            try await withPushConnection(to: endpoint, for: answer) { connection in
                let handle = try await connection.resumeSession(storedID: sessionID, profile: profile)
                // Best effort and not waited for: iOS gives the answer itself little time.
                Task {
                    await self.push.claimAnswered(
                        server: connection.rest, record: record, sessionID: handle.storedID ?? sessionID)
                }
                do {
                    _ = try await connection.submit(sessionID: handle.runtimeID, text: text)
                } catch let error as HermesError
                    where error.isRefusal && error.rpcReason != HermesError.RefusalReason.sessionOwnerUnconfirmed
                {
                    throw Self.failure(answer, "Hermes didn't take it. Open Mercury to try again.")
                } catch {
                    throw Self.failure(
                        answer, "Mercury couldn't confirm that Hermes got it. Check the chat before sending it again.")
                }
            }
        default:
            throw Self.failure(answer, "Open Mercury to answer.")
        }
    }

    private static func settle(
        _ shown: PushApprovalPreview, approve: Bool, profile: String?, on connection: HermesConnection
    ) async throws {
        let answer: PushAnswer = approve ? .approve : .deny
        guard let sessionID = shown.sessionID else { throw failure(answer, "Open Mercury to answer.") }
        let handle = try await connection.resumeSession(storedID: sessionID, profile: profile)
        guard let request = shown.match(in: handle.openApprovals) else {
            throw failure(answer, "This approval isn't waiting any more.")
        }
        guard !approve || shown.showsEverything(about: request) else {
            throw failure(answer, "There is more to check than the notification showed. Open Mercury to answer.")
        }
        let choice = approve ? "once" : "deny"
        var status = PromptResponseStatus.accepted
        do {
            if let id = request.serverRequestID {
                status = try await connection.answerServerRequest(
                    id: id, result: ServerRequestResult.approval(choice: choice))
            } else {
                status = try await connection.respondApproval(
                    sessionID: request.sessionID, choice: choice, requestID: request.requestID,
                    executionGeneration: request.executionGeneration)
            }
        } catch {
            throw failure(answer, "Mercury couldn't confirm that Hermes got the answer. Open Mercury to check.")
        }
        if status == .expired { throw failure(answer, "This approval isn't waiting any more.") }
    }

    private func withPushConnection(
        to endpoint: ServerEndpoint, for answer: PushAnswer,
        _ body: @MainActor (HermesConnection) async throws -> Void
    ) async throws {
        guard let authenticator = borrowAuthenticator(for: endpoint) else {
            throw Self.failure(answer, "Open Mercury and sign in to the server first.")
        }
        defer { returnAuthenticator(authenticator, for: endpoint) }
        let connection = HermesConnection(
            endpoint: endpoint, authenticator: authenticator, serverRequestPolicy: .chat,
            adoptsSessionAuthority: true, clientIdentity: Self.clientIdentity)
        let updates = await connection.updates()
        await connection.start()
        do {
            try await Self.waitUntilReady(updates, for: answer)
            try await body(connection)
        } catch {
            await connection.stop()
            throw error
        }
        await connection.stop()
    }

    private static func waitUntilReady(
        _ updates: AsyncStream<HermesConnection.Update>, for answer: PushAnswer
    ) async throws {
        for await update in updates {
            switch update {
            case .phase(.ready): return
            case .phase(.authExpired), .phase(.refused):
                throw failure(answer, "Open Mercury and sign in to the server again.")
            case .phase(.unreachable): throw failure(answer, "Couldn't reach Hermes. Open Mercury to try again.")
            default: continue
            }
        }
        // The stream ended: out of time.
        throw failure(answer, "Couldn't reach Hermes. Open Mercury to try again.")
    }
}

extension HermesError {
    fileprivate var isRefusal: Bool {
        if case .rpcError = self { true } else { false }
    }
}
