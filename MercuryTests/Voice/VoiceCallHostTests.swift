import Foundation
import MercuryKit
@testable import MercuryVoiceEngine
import Testing

/// AppModel runs each voice conversation as a system call (sub-project 3).
extension SharedMeterTests {
    @MainActor
    @Suite("Voice call host")
    struct VoiceCallHostTests {

        @Test func startingVoiceStartsACallAndWaitsForAudio() async throws {
            try await withVoiceHost { h in
                let system = FakeVoiceCallSystem()
                h.model.voiceCallCenter = VoiceCallCenter(system: system, sleep: testActivationTimeout)
                let start = h.start(.new(cwd: nil, profile: nil, request: UUID()))
                #expect(await eventually { system.starts.count == 1 })
                #expect(system.starts.first?.name == "Voice conversation")
                #expect(await eventually(within: 5) { h.model.voiceCallCenter.waitingForAudio })
                try #require(h.voices.launches.count == 1)
                #expect(h.voices.launches[0].recorder.startCalls == 0)
                h.model.voiceCallCenter.systemDidActivateAudio()
                await start.value
                #expect(await eventually { h.voices.launches[0].recorder.startCalls > 0 })
                h.model.endVoice()
            }
        }

        @Test func endingVoiceEndsTheCall() async throws {
            try await withVoiceHost { h in
                let system = FakeVoiceCallSystem()
                h.model.voiceCallCenter = VoiceCallCenter(system: system, sleep: { _ in })
                await h.model.startVoice(.new(cwd: nil, profile: nil, request: UUID()))
                let call = try #require(system.starts.first?.call)
                h.model.endVoice()
                #expect(await eventually { system.ends == [call] })
            }
        }

        @Test func systemEndEndsTheConversation() async throws {
            try await withVoiceHost { h in
                let system = FakeVoiceCallSystem()
                h.model.voiceCallCenter = VoiceCallCenter(system: system, sleep: { _ in })
                await h.model.startVoice(.new(cwd: nil, profile: nil, request: UUID()))
                let call = try #require(system.starts.first?.call)
                h.model.voiceCallCenter.systemDidEnd(call)
                #expect(h.model.voiceConversation == nil)
                #expect(h.model.voiceCallCenter.pendingEnd == nil)
                #expect(system.ends.isEmpty)
            }
        }

        @Test func muteSyncsBothWays() async throws {
            try await withVoiceHost { h in
                let system = FakeVoiceCallSystem()
                h.model.voiceCallCenter = VoiceCallCenter(system: system, sleep: { _ in })
                await h.model.startVoice(.new(cwd: nil, profile: nil, request: UUID()))
                let controller = try #require(h.model.voiceConversation?.controller)
                let call = try #require(system.starts.first?.call)
                controller.toggleMute()
                #expect(await eventually { system.mutes.map(\.muted) == [true] })
                h.model.voiceCallCenter.systemDidSetMuted(call, muted: true)  // echo
                h.model.voiceCallCenter.systemDidSetMuted(call, muted: false)  // lock screen
                #expect(await eventually { !controller.voiceState.muted })
                try await Task.sleep(for: .milliseconds(100))
                #expect(system.mutes.count == 1)
                h.model.endVoice()
            }
        }

        @Test func timedOutCallShowsFallbackNotice() async throws {
            try await withVoiceHost { h in
                h.model.voiceCallCenter = VoiceCallCenter(
                    system: FakeVoiceCallSystem(), sleep: { _ in })
                await h.model.startVoice(.new(cwd: nil, profile: nil, request: UUID()))
                #expect(
                    h.model.voiceConversation?.controller.notice
                        == ConversationController.callUnavailableNotice)
                h.model.endVoice()
            }
        }

        @Test func setupErrorReportsTheCallFailed() async throws {
            try await withVoiceHost(failOpen: true) { h in
                let system = FakeVoiceCallSystem()
                h.model.voiceCallCenter = VoiceCallCenter(system: system, sleep: { _ in })
                await h.model.startVoice(.new(cwd: nil, profile: nil, request: UUID()))
                #expect(await eventually { system.reportedEnded.first?.failed == true })
                h.model.endVoice()
            }
        }
    }
}
