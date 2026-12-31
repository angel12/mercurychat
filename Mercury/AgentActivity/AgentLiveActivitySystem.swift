import Foundation

/// The platform's Live Activity service for running turns (ActivityKit on
/// iOS, a fake in tests). It touches only activities of its own type, never
/// the voice conversation's.
@MainActor protocol AgentLiveActivitySystem: AnyObject {
    /// The user allows Live Activities for this app.
    var isEnabled: Bool { get }
    /// Every activity of this type the system still has, from any process.
    var existing: [AgentActivitySnapshot] { get }
    /// Starts an activity, watches it and returns its id. With `pushes`, it
    /// also asks for a push token.
    func start(
        link: UUID, title: String?, content: AgentActivityContent, staleDate: Date, pushes: Bool
    ) throws(AgentActivityStartError) -> String
    func update(_ id: String, content: AgentActivityContent, staleDate: Date) async
    /// Ends the activity. It stays on the Lock Screen until `dismissal`; nil
    /// takes it away at once.
    func end(_ id: String, content: AgentActivityContent?, dismissal: Date?) async
    /// Reports the token and state of an activity an earlier process started.
    func watch(_ id: String)
    /// A push token for an activity, first or replaced, as lowercase hex.
    var onToken: ((_ id: String, _ token: String) -> Void)? { get set }
    /// A push ended the activity, or it left the screen.
    var onGone: ((_ id: String, _ reason: AgentActivityGone) -> Void)? { get set }
}

enum AgentActivityGone: Sendable { case ended, dismissed }

struct AgentActivitySnapshot: Equatable, Sendable {
    enum Phase: Sendable { case active, stale, over }
    var id: String
    var phase: Phase
    var content: AgentActivityContent
    var staleDate: Date?
}

enum AgentActivityStartError: Error, Equatable {
    /// The app isn't in front. It can start one when it is again.
    case notInFront
    /// Too many activities, Live Activities off, or another refusal.
    case refused(String)
}

/// The coordinator's time: a fake in tests.
@MainActor protocol AgentActivityClock: AnyObject {
    var now: Date { get }
    /// Runs `body` at `date`, in place of any earlier call. Nil cancels.
    func wake(at date: Date?, _ body: @escaping @MainActor () -> Void)
}

@MainActor final class SystemAgentActivityClock: AgentActivityClock {
    private var task: Task<Void, Never>?
    var now: Date { Date() }

    func wake(at date: Date?, _ body: @escaping @MainActor () -> Void) {
        task?.cancel()
        task = nil
        guard let date else { return }
        let delay = max(0.05, date.timeIntervalSinceNow)
        task = Task {
            try? await Task.sleep(for: .seconds(delay))
            if !Task.isCancelled { body() }
        }
    }
}
