import ChatCore
import Foundation
import MercuryKit

@MainActor final class FakeAgentActivityClock: AgentActivityClock {
    private(set) var now = Date(timeIntervalSince1970: 1_800_000_000)
    private var pending: (date: Date, body: @MainActor () -> Void)?

    func wake(at date: Date?, _ body: @escaping @MainActor () -> Void) { pending = date.map { ($0, body) } }

    /// Runs every wake that falls due on the way.
    func advance(_ seconds: TimeInterval) {
        let end = now.addingTimeInterval(seconds)
        while let next = pending, next.date <= end {
            pending = nil
            now = max(now, next.date)
            next.body()
        }
        now = end
    }
}

@MainActor final class FakeAgentActivitySystem: AgentLiveActivitySystem {
    struct Start: Equatable {
        var id: String, link: UUID, title: String?, content: AgentActivityContent, staleDate: Date, pushes: Bool
    }
    struct End: Equatable { var id: String, content: AgentActivityContent?, dismissal: Date? }

    var isEnabled = true
    var startError: AgentActivityStartError?
    var existing: [AgentActivitySnapshot] = []
    var onToken: ((String, String) -> Void)?
    var onGone: ((String, AgentActivityGone) -> Void)?
    private(set) var starts: [Start] = []
    private(set) var updates: [(id: String, content: AgentActivityContent, staleDate: Date)] = []
    private(set) var ends: [End] = []
    private(set) var watched: [String] = []

    func start(
        link: UUID, title: String?, content: AgentActivityContent, staleDate: Date, pushes: Bool
    ) throws(AgentActivityStartError) -> String {
        if let startError { throw startError }
        let id = "a\(starts.count)"
        starts.append(.init(id: id, link: link, title: title, content: content, staleDate: staleDate, pushes: pushes))
        existing.append(.init(id: id, phase: .active, content: content, staleDate: staleDate))
        return id
    }

    func update(_ id: String, content: AgentActivityContent, staleDate: Date) async {
        updates.append((id, content, staleDate))
        guard let index = existing.firstIndex(where: { $0.id == id }) else { return }
        existing[index].content = content
        existing[index].staleDate = staleDate
    }

    func end(_ id: String, content: AgentActivityContent?, dismissal: Date?) async {
        ends.append(.init(id: id, content: content, dismissal: dismissal))
        if dismissal == nil {
            existing.removeAll { $0.id == id }
        } else if let index = existing.firstIndex(where: { $0.id == id }) {
            existing[index].phase = .over
        }
    }

    func watch(_ id: String) { watched.append(id) }

    func set(_ phase: AgentActivitySnapshot.Phase, _ id: String) {
        if let index = existing.firstIndex(where: { $0.id == id }) { existing[index].phase = phase }
    }

    /// What is on the Lock Screen and still claims that a turn runs.
    var running: [String] { existing.filter { $0.phase != .over }.map(\.id) }
}

@MainActor final class FakeAgentActivityPushes: AgentActivityPushes {
    var result = AgentActivityRegistration.registered
    /// Held registrations wait for `release`.
    var holds = false
    private var held: [CheckedContinuation<Void, Never>] = []
    private(set) var registered: [PushLiveActivity] = []
    private(set) var unregistered: [String] = []

    func register(_ activity: PushLiveActivity, profile: String) async -> AgentActivityRegistration {
        registered.append(activity)
        if holds { await withCheckedContinuation { held.append($0) } }
        return result
    }
    func unregister(_ activityID: String, profile: String) async { unregistered.append(activityID) }
    func release() {
        holds = false
        for continuation in held { continuation.resume() }
        held = []
    }
}

/// A coordinator on fakes, and the chats it is told about.
@MainActor final class AgentActivityHarness {
    typealias Coordinator = AgentLiveActivityCoordinator
    static let server = "https://a.example:443"

    let clock: FakeAgentActivityClock
    let system: FakeAgentActivitySystem
    let pushes = FakeAgentActivityPushes()
    let defaults: UserDefaults
    let coordinator: Coordinator
    var snapshot = Coordinator.Snapshot(server: AgentActivityHarness.server, isConnected: true)

    init(pushing: Bool = false, after earlier: AgentActivityHarness? = nil, launch: String? = server) {
        clock = earlier?.clock ?? FakeAgentActivityClock()
        system = earlier?.system ?? FakeAgentActivitySystem()
        defaults = earlier?.defaults ?? UserDefaults(suiteName: "agent-activity-\(UUID().uuidString)")!
        coordinator = Coordinator(system: system, clock: clock, defaults: defaults)
        snapshot.pushes = pushes
        if pushing { snapshot.pushProfiles = ["default"] }
        coordinator.appLaunched(server: launch)
    }

    func apply() { coordinator.apply(snapshot) }

    @discardableResult
    func open(_ session: String = "s1", profile: String = "default", title: String? = nil) -> Int {
        snapshot.chats.append(
            .init(
                id: UUID(), profile: profile, sessionID: session, title: title, isReady: true, state: nil,
                outcome: nil, sends: 0, inVoice: false))
        apply()
        return snapshot.chats.count - 1
    }

    /// The user sends a message in the chat, and its turn begins.
    func send(_ chat: Int = 0) {
        snapshot.chats[chat].sends += 1
        change(.working, chat)
    }

    func change(_ state: PushLiveActivity.State?, _ chat: Int = 0) {
        snapshot.chats[chat].state = state
        if state != nil { snapshot.chats[chat].outcome = nil }
        apply()
    }

    func finish(_ outcome: TranscriptStore.TurnOutcome? = .finished, _ chat: Int = 0) {
        snapshot.chats[chat].outcome = outcome
        change(nil, chat)
    }

    /// Opens a chat, sends, and waits until its activity shows.
    func start() async {
        open()
        send()
        clock.advance(Coordinator.minimumTurn)
        await settled()
    }

    func leave() {
        coordinator.appLeavingForeground()
        coordinator.appEnteredBackground()
    }

    func settled() async { await coordinator.settled() }
}
