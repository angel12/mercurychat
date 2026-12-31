import Foundation
import MercuryKit
@testable import MercuryVoiceEngine
import Testing

/// AppModel answers the voice intents (sub-project 5).
extension SharedMeterTests {
    @MainActor
    @Suite("Voice intent host")
    struct VoiceIntentHostTests {

        private func withIntentHost(
            _ body: @MainActor (VoiceHostTests.Harness, FakeVoiceCallSystem) async throws -> Void
        ) async throws {
            let calls = FakeVoiceCallSystem()
            try await withVoiceHost(includeRecent: true, configure: {
                $0.voiceCallCenter = VoiceCallCenter(system: calls, sleep: { _ in })
            }) { try await body($0, calls) }
        }

        private func startedVoice(_ h: VoiceHostTests.Harness, calls: FakeVoiceCallSystem) async throws {
            try await h.model.intentStartVoice(.new(profile: nil))
            await h.model.voiceLaunch?.value
            try #require(h.model.voiceConversation != nil)
            // The engine is built once the begin finished.
            #expect(await eventually { calls.starts.count == 1 })
        }

        @Test func startIntentStartsANewConversation() async throws {
            try await withIntentHost { h, calls in
                try await startedVoice(h, calls: calls)
                guard case .new(nil, nil, _) = h.model.voiceConversation?.target else {
                    Issue.record("expected a new-conversation target")
                    return
                }
                h.model.endVoice()
            }
        }

        @Test func startIntentWhileDisconnectedTimesOut() async {
            let model = AppModel(tokenStore: KeychainTokenStore(service: "com.mercury.tokens.tests"))
            model.voiceIntentConnectTimeout = .milliseconds(50)
            await #expect(throws: VoiceIntentError.notConnected) {
                try await model.intentStartVoice(.new(profile: nil))
            }
            #expect(model.voiceConversation == nil)
        }

        @Test func muteIntentReachesTheCallAndIsIdempotent() async throws {
            try await withIntentHost { h, calls in
                try await startedVoice(h, calls: calls)
                #expect(try await h.model.intentSetMute(true) == true)
                #expect(await eventually { calls.mutes.map(\.muted) == [true] })
                #expect(try await h.model.intentSetMute(true) == true)
                #expect(try await h.model.intentSetMute(nil) == false)
                #expect(await eventually { calls.mutes.map(\.muted) == [true, false] })
                try await Task.sleep(for: .milliseconds(100))
                #expect(calls.mutes.count == 2)
                h.model.endVoice()
            }
        }

        @Test func muteAndEndWithoutConversationFail() async throws {
            let model = AppModel(tokenStore: KeychainTokenStore(service: "com.mercury.tokens.tests"))
            await #expect(throws: VoiceIntentError.noConversation) {
                _ = try await model.intentSetMute(nil)
            }
            #expect(throws: VoiceIntentError.noConversation) { try model.intentEndVoice() }
            #expect(model.voiceConversation == nil)
        }

        @Test func endIntentEndsTheConversationAndReportsActivity() async throws {
            try await withIntentHost { h, calls in
                var activity: [Bool] = []
                h.model.onVoiceActiveChanged = { activity.append($0) }
                try await startedVoice(h, calls: calls)
                #expect(h.model.voiceConversation != nil)
                try h.model.intentEndVoice()
                #expect(h.model.voiceConversation == nil)
                #expect(activity == [true, false])
                #expect(await eventually { calls.ends.count == 1 })
            }
        }

        @Test func sessionChoicesComeFromRecents() async throws {
            try await withIntentHost { h, _ in
                await h.model.refreshProjects()
                #expect(await eventually { !h.model.recentSessions.isEmpty })
                let choices = h.model.voiceSessionChoices()
                #expect(choices.map(\.storedID) == ["s-1"])
                #expect(choices.first?.title == "Untitled session")
                #expect(choices.first?.profile == h.model.selectedProfile)
            }
        }

        @Test func startIntentWaitsForTheUnlock() async throws {
            try await withIntentHost { h, calls in
                let lock = makeAppLock()
                h.model.appLock = lock
                try await h.model.intentStartVoice(.new(profile: nil))
                #expect(h.model.voiceLaunch == nil && h.model.voiceConversation == nil)
                await lock.unlock()
                #expect(await eventually { h.model.voiceConversation != nil && calls.starts.count == 1 })
                h.model.endVoice()
            }
        }

        @Test func aRunningConversationOutlivesTheLock() async throws {
            try await withIntentHost { h, calls in
                try await startedVoice(h, calls: calls)
                let host = h.model.voiceConversation
                let window = WindowNavigation()
                h.model.register(window)
                let lock = makeAppLock()
                h.model.appLock = lock
                #expect(h.model.voiceConversation === host && calls.ends.isEmpty)
                #expect(try await h.model.intentSetMute(true) == true)
                // A tap on its notification shows it once unlocked.
                let shown = h.model.liveWindows.first
                shown?.route = nil
                h.model.handleVoiceNotification(promptKey: "approval-1", action: .open)
                #expect(shown?.route == nil)
                await lock.unlock()
                #expect(shown?.route == .voice)
                #expect(h.model.voiceConversation === host)
                try h.model.intentEndVoice()
            }
        }

        @Test func sessionTitlesAreNotListedWhileLocked() async throws {
            try await withIntentHost { h, _ in
                await h.model.refreshProjects()
                #expect(await eventually { !h.model.recentSessions.isEmpty })
                h.model.appLock = makeAppLock()
                #expect(h.model.voiceSessionChoices().isEmpty)
            }
        }

        @Test func targetsMapFromRequests() {
            #expect(
                AppModel.voiceTarget(for: .session(storedID: "a", title: "T", profile: "p"))
                    == .session(storedID: "a", title: "T", profile: "p"))
            guard case .new(nil, "p", _) = AppModel.voiceTarget(for: .new(profile: "p")) else {
                Issue.record("expected new target")
                return
            }
        }
    }
}
