import ChatCore
import Foundation
import MercuryKit
import os

/// Running turns as Live Activities: what the coordinator needs to know, and
/// where a tap goes.
extension AppModel {
    func followAgentActivities() {
        agentActivities.observe { [weak self] in self?.agentActivitySnapshot }
    }

    private var agentActivitySnapshot: AgentLiveActivityCoordinator.Snapshot {
        guard let connection, let endpoint else { return .init() }
        let choice = push.settings(for: endpoint.key)
        let defaultProfile = profiles.first(where: \.isDefault)?.name
        let voice = voiceConversation
        let isReady = if case .ready = phase { true } else { false }
        return .init(
            server: endpoint.key, isConnected: isReady,
            isOn: choice.showsLiveActivities, showsTitles: choice.liveActivityTitles,
            chats: openChats.map { chat in
                let profile = chat.branchProfile ?? defaultProfile
                return .init(
                    id: chat.id, profile: profile, sessionID: chat.storedID,
                    title: chat.isCanonicalBotChat ? profile : chat.store.title,
                    isReady: chat.runtimeID != nil && !chat.isLoading,
                    state: chat.store.activityState, outcome: chat.store.lastTurnOutcome,
                    sends: chat.acceptedSends,
                    inVoice: chat.storedID != nil && voice?.controller.storedSessionID == chat.storedID
                        && (voice?.profile ?? defaultProfile) == profile)
            },
            pushes: AgentActivityPluginPushes(push: push, server: connection.rest),
            pushProfiles: choice.enabled ? push.liveActivityProfiles : [])
    }

    /// A Live Activity was tapped: show its chat, unless a window already does.
    func openAgentActivity(_ url: URL) async {
        guard let route = agentActivities.route(for: url), shouldPresentPush(route, appActive: true) else { return }
        await openPushRoute(route)
    }
}

extension TranscriptStore {
    /// What a Live Activity says about the running turn; nil when none runs.
    fileprivate var activityState: PushLiveActivity.State? {
        guard running else { return nil }
        if pendingApproval != nil { return .approval }
        if pendingClarify != nil || pendingSudo != nil || pendingSecret != nil || pendingConnection != nil {
            return .answer
        }
        return .working
    }
}

/// `AgentActivityPushes` through one server's Mercury Push plugin.
@MainActor
final class AgentActivityPluginPushes: AgentActivityPushes {
    private static let log = Logger(subsystem: "com.spencermcguire.mercurychat", category: "agent-activity")
    private let push: PushCoordinator
    private let server: HermesRESTClient

    init(push: PushCoordinator, server: HermesRESTClient) {
        self.push = push
        self.server = server
    }

    func register(_ activity: PushLiveActivity, profile: String) async -> AgentActivityRegistration {
        guard let device = await push.deviceID(server: server.endpoint.key, profile: profile) else { return .failed }
        do {
            try await server.registerPushLiveActivity(profile: profile, deviceID: device, activity)
            return .registered
        } catch PushDevicesError.featureUnsupported {
            return .unsupported
        } catch {
            // The message never has the token in it.
            Self.log.info("Live Activity registration failed: \(PushCoordinator.message(for: error), privacy: .public)")
            return .failed
        }
    }

    func unregister(_ activityID: String, profile: String) async {
        guard let device = await push.deviceID(server: server.endpoint.key, profile: profile) else { return }
        do {
            try await server.removePushLiveActivity(profile: profile, deviceID: device, activityID: activityID)
        } catch {
            Self.log.info("Live Activity removal failed: \(PushCoordinator.message(for: error), privacy: .public)")
        }
    }
}
