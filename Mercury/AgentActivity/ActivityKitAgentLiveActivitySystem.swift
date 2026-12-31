#if os(iOS)
    import ActivityKit
    import Foundation
    import MercuryKit

    /// ActivityKit behind `AgentLiveActivitySystem`.
    @MainActor
    final class ActivityKitAgentLiveActivitySystem: AgentLiveActivitySystem {
        var onToken: ((_ id: String, _ token: String) -> Void)?
        var onGone: ((_ id: String, _ reason: AgentActivityGone) -> Void)?
        private var watchers: [String: [Task<Void, Never>]] = [:]

        var isEnabled: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

        var existing: [AgentActivitySnapshot] {
            Activity<AgentActivityAttributes>.activities.map { activity in
                let phase: AgentActivitySnapshot.Phase =
                    switch activity.activityState {
                    case .ended, .dismissed: .over
                    case .stale: .stale
                    default: .active
                    }
                return AgentActivitySnapshot(
                    id: activity.id, phase: phase, content: activity.content.state,
                    staleDate: activity.content.staleDate)
            }
        }

        func start(
            link: UUID, title: String?, content: AgentActivityContent, staleDate: Date, pushes: Bool
        ) throws(AgentActivityStartError) -> String {
            let request = { (pushType: PushType?) in
                try Activity.request(
                    attributes: AgentActivityAttributes(link: link, title: title),
                    content: Self.content(content, staleDate: staleDate), pushType: pushType
                ).id
            }
            do {
                let id: String
                do { id = try request(pushes ? .token : nil) } catch where pushes && !Self.isFinal(error) {
                    id = try request(nil)  // no push token to be had: the app updates it
                }
                watch(id)
                return id
            } catch {
                if case ActivityAuthorizationError.visibility = error { throw .notInFront }
                throw .refused(error.localizedDescription)
            }
        }

        func update(_ id: String, content: AgentActivityContent, staleDate: Date) async {
            guard let activity = Self.activity(id) else { return }
            await activity.update(Self.content(content, staleDate: staleDate))
        }

        func end(_ id: String, content: AgentActivityContent?, dismissal: Date?) async {
            guard let activity = Self.activity(id) else { return }
            await activity.end(
                content.map { Self.content($0, staleDate: nil) },
                dismissalPolicy: dismissal.map { .after($0) } ?? .immediate)
        }

        func watch(_ id: String) {
            guard watchers[id] == nil else { return }
            // Off the main actor, because neither `Activity` nor its streams are `Sendable`.
            let tokens = Task.detached { [weak self] in
                guard let activity = Self.activity(id) else { return }
                for await token in activity.pushTokenUpdates {
                    await self?.tokenChanged(id, PushPairing.hexToken(token))
                }
            }
            let states = Task.detached { [weak self] in
                guard let activity = Self.activity(id) else { return }
                for await state in activity.activityStateUpdates {
                    switch state {
                    case .ended: await self?.gone(id, .ended)
                    case .dismissed: await self?.gone(id, .dismissed)
                    default: break
                    }
                }
            }
            watchers[id] = [tokens, states]
        }

        private func tokenChanged(_ id: String, _ token: String) { onToken?(id, token) }

        private func gone(_ id: String, _ reason: AgentActivityGone) {
            onGone?(id, reason)
            guard reason == .dismissed else { return }
            watchers.removeValue(forKey: id)?.forEach { $0.cancel() }
        }

        private nonisolated static func content(
            _ state: AgentActivityContent, staleDate: Date?
        ) -> ActivityContent<AgentActivityContent> {
            ActivityContent(state: state, staleDate: staleDate, relevanceScore: state.state.relevance)
        }

        /// Asking again without pushes can't help.
        private static func isFinal(_ error: any Error) -> Bool {
            switch error as? ActivityAuthorizationError {
            case .denied, .visibility, .globalMaximumExceeded, .targetMaximumExceeded, .unsupported: true
            default: false
            }
        }

        /// See `ActivityKitVoiceLiveActivitySystem.activity`.
        private nonisolated static func activity(_ id: String) -> Activity<AgentActivityAttributes>? {
            Activity<AgentActivityAttributes>.activities.first { $0.id == id }
        }
    }
#endif
