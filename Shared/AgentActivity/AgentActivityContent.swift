import Foundation

/// What a running turn's Live Activity shows. It is also the `content-state`
/// of the pushes that update it, which the relay and Apple can read: it must
/// never hold text from the chat. The keys and values are mercury-push's
/// (`mercury_push/live.py`).
struct AgentActivityContent: Codable, Hashable, Sendable {
    enum State: String, Codable, Hashable, Sendable {
        case working, approval, answer, finished, failed, stopped
    }

    var state: State
    /// When the turn began, in seconds since 1970. A number, because
    /// ActivityKit decodes a pushed `Date` from another reference date.
    var since: Int

    init(state: State, since: Int) {
        self.state = state
        self.since = since
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // A state from a newer plugin: a push that doesn't decode is lost.
        let name = try container.decode(String.self, forKey: .state)
        self.init(state: State(rawValue: name) ?? .working, since: try container.decode(Int.self, forKey: .since))
    }

    var startedAt: Date { Date(timeIntervalSince1970: TimeInterval(since)) }
}

extension AgentActivityContent.State {
    var isFinal: Bool {
        switch self {
        case .working, .approval, .answer: false
        case .finished, .failed, .stopped: true
        }
    }

    /// Hermes can't go on without the user.
    var needsAttention: Bool { self == .approval || self == .answer }

    /// Which of several activities the Dynamic Island shows. The relay sends the same.
    var relevance: Double { needsAttention ? 100 : 50 }

    var label: String {
        switch self {
        case .working: "Working"
        case .approval: "Needs approval"
        case .answer: "Needs an answer"
        case .finished: "Finished"
        case .failed: "Failed"
        case .stopped: "Stopped"
        }
    }

    var systemImage: String {
        switch self {
        case .working: "ellipsis"
        case .approval: "hand.raised.fill"
        case .answer: "questionmark.bubble.fill"
        case .finished: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .stopped: "stop.circle.fill"
        }
    }
}

/// The link an activity opens the app with. It names the activity only: the
/// app looks up the chat, so no session or server is in the activity.
enum AgentActivityLink {
    static let scheme = "mercurychat"

    static func url(_ link: UUID) -> URL { URL(string: "\(scheme)://activity/\(link.uuidString)")! }

    static func link(in url: URL) -> UUID? {
        guard url.scheme == scheme, url.host() == "activity" else { return nil }
        return UUID(uuidString: url.lastPathComponent)
    }
}
