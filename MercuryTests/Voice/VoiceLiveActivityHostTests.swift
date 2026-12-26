import Foundation
import MercuryKit
@testable import MercuryVoiceEngine
import Testing

/// AppModel shows each voice conversation as a Live Activity whose Mute and
/// End (sub-project 5's intents) reach the conversation and its call
/// (sub-project 4).
extension SharedMeterTests {
    @MainActor
    @Suite("Voice Live Activity host")
    struct VoiceLiveActivityHostTests {

        private func withActivityHost(
            _ body: @MainActor (VoiceHostTests.Harness, FakeVoiceCallSystem, FakeLiveActivitySystem) async throws -> Void
        ) async throws {
            let calls = FakeVoiceCallSystem()
            let activities = FakeLiveActivitySystem()
            try await withVoiceHost(configure: {
                $0.voiceCallCenter = VoiceCallCenter(system: calls, sleep: { _ in })
                $0.voiceLiveActivity = VoiceLiveActivityCoordinator(system: activities)
            }) { try await body($0, calls, activities) }
        }

        private func newTarget() -> VoiceConversationHost.Target {
            .new(cwd: nil, profile: nil, request: UUID())
        }

        @Test func startingVoiceStartsOneActivity() async throws {
            try await withActivityHost { h, _, activities in
                await h.model.startVoice(newTarget())
                #expect(activities.starts.count == 1)
                #expect(activities.starts.first?.content.title == "Voice conversation")
                h.model.endVoice()
                await h.model.voiceLiveActivity.settled()
                #expect(activities.ends == ["activity-0"])
            }
        }

        @Test func disconnectEndsTheActivity() async throws {
            try await withActivityHost { h, _, activities in
                await h.model.startVoice(newTarget())
                h.model.disconnect()
                await h.model.voiceLiveActivity.settled()
                #expect(activities.ends == ["activity-0"])
            }
        }

        @Test func targetSwitchReplacesTheActivity() async throws {
            try await withActivityHost { h, _, activities in
                await h.model.startVoice(newTarget())
                await h.model.startVoice(newTarget())
                await h.model.voiceLiveActivity.settled()
                #expect(activities.starts.count == 2)
                #expect(activities.ends == ["activity-0"])
                h.model.endVoice()
            }
        }

        @Test func muteIntentMutesTheConversationTheCallAndTheActivity() async throws {
            try await withActivityHost { h, calls, activities in
                await h.model.startVoice(newTarget())
                let controller = try #require(h.model.voiceConversation?.controller)
                #expect(try await h.model.intentSetMute(true) == true)
                #expect(await eventually { controller.voiceState.muted })
                #expect(await eventually { calls.mutes.map(\.muted) == [true] })
                #expect(await eventually { activities.updates.last?.content.muted == true })
                #expect(try await h.model.intentSetMute(false) == false)
                #expect(await eventually { calls.mutes.map(\.muted) == [true, false] })
                #expect(await eventually { activities.updates.last?.content.muted == false })
                h.model.endVoice()
            }
        }

        @Test func endIntentEndsTheCallAndTheActivity() async throws {
            try await withActivityHost { h, calls, activities in
                await h.model.startVoice(newTarget())
                let call = try #require(calls.starts.first?.call)
                try h.model.intentEndVoice()
                #expect(h.model.voiceConversation == nil)
                #expect(await eventually { calls.ends == [call] })
                await h.model.voiceLiveActivity.settled()
                #expect(activities.ends == ["activity-0"])
            }
        }

        @Test func intentsWithNoConversationSweepStaleActivities() async throws {
            try await withActivityHost { h, calls, activities in
                await #expect(throws: VoiceIntentError.noConversation) {
                    try await h.model.intentSetMute(true)
                }
                #expect(throws: VoiceIntentError.noConversation) {
                    try h.model.intentEndVoice()
                }
                await h.model.voiceLiveActivity.settled()
                #expect(activities.endAllCount == 2)
                #expect(calls.starts.isEmpty)
            }
        }

        @Test func launchSweepsStaleActivities() async throws {
            try await withActivityHost { h, _, activities in
                await h.model.autoConnectOnLaunch(lastServer: nil)
                await h.model.voiceLiveActivity.settled()
                #expect(activities.endAllCount == 1)
            }
        }
    }
}
