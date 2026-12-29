import Foundation
import MercuryKit
@testable import MercuryVoiceEngine
import Testing

/// AppModel's voice prompt notifications and push ownership (sub-project 3).
extension SharedMeterTests {
    @MainActor
    @Suite("Voice notification host")
    struct VoiceNotificationHostTests {

        private func raiseApproval(_ controller: ConversationController) {
            controller.handle(event: GatewayEvent(
                type: GatewayEvent.Kind.approvalRequest, sessionID: "rt-v0",
                payload: Fixtures.approvalPayload(command: "ls", requestID: "req-1")))
        }

        @Test func backgroundPromptPostsAndActionApproves() async throws {
            try await withVoiceHost { h in
                let notes = FakeVoiceNotificationCenter()
                h.model.voicePromptNotifier = VoicePromptNotifier(
                    center: notes, isAppActive: { false }, sleep: { _ in })
                await h.model.startVoice(.new(cwd: nil, profile: nil, request: UUID()))
                let controller = try #require(h.model.voiceConversation?.controller)
                raiseApproval(controller)
                #expect(await eventually { notes.added.count == 1 })
                let key = try #require(controller.frontPrompt?.key)
                h.model.handleVoiceNotification(promptKey: key, action: .approveOnce)
                let service = h.voices.launches[0].service
                await controller.awaitPromptResponse()
                #expect(service.promptResponses == [.approvalRespond(sessionID: "rt-v0", choice: "once")])
                h.model.endVoice()
            }
        }

        /// Allowing several jobs means picking them, so the action opens Voice.
        @Test func approveActionOnSeveralJobsDoesNotAnswer() async throws {
            try await withVoiceHost { h in
                await h.model.startVoice(.new(cwd: nil, profile: nil, request: UUID()))
                let controller = try #require(h.model.voiceConversation?.controller)
                controller.handle(event: GatewayEvent(
                    type: GatewayEvent.Kind.approvalRequest, sessionID: "rt-v0",
                    payload: [
                        "request_id": "req-1", "kind": "schedule", "choices": ["once", "deny"],
                        "jobs": [["index": 1, "name": "A"], ["index": 2, "name": "B"]],
                    ]))
                let key = try #require(controller.frontPrompt?.key)
                h.model.handleVoiceNotification(promptKey: key, action: .approveOnce)
                #expect(!controller.promptResponseInFlight)
                h.model.handleVoiceNotification(promptKey: key, action: .deny)
                await controller.awaitPromptResponse()
                #expect(h.voices.launches[0].service.promptResponses == [.approvalRespond(sessionID: "rt-v0", choice: "deny")])
                h.model.endVoice()
            }
        }

        /// The notification doesn't show the price, so it can't allow it.
        @Test func aPaidVideoIsNotAllowedFromItsNotification() async throws {
            try await withVoiceHost { h in
                let notes = FakeVoiceNotificationCenter()
                h.model.voicePromptNotifier = VoicePromptNotifier(
                    center: notes, isAppActive: { false }, sleep: { _ in })
                await h.model.startVoice(.new(cwd: nil, profile: nil, request: UUID()))
                let controller = try #require(h.model.voiceConversation?.controller)
                controller.handle(event: GatewayEvent(
                    type: GatewayEvent.Kind.approvalRequest, sessionID: "rt-v0",
                    payload: [
                        "request_id": "req-1", "kind": "spend", "command": "veo3.1",
                        "description": "$2.58 for Veo 3.1", "choices": ["once", "deny"],
                    ]))
                #expect(await eventually { notes.added.count == 1 })
                #expect(notes.added.first?.categoryID == nil)
                let key = try #require(controller.frontPrompt?.key)
                h.model.handleVoiceNotification(promptKey: key, action: .approveOnce)
                #expect(!controller.promptResponseInFlight && controller.approval != nil)
                h.model.endVoice()
            }
        }

        @Test func staleActionDoesNotAnswer() async throws {
            try await withVoiceHost { h in
                await h.model.startVoice(.new(cwd: nil, profile: nil, request: UUID()))
                let controller = try #require(h.model.voiceConversation?.controller)
                raiseApproval(controller)
                h.model.handleVoiceNotification(promptKey: "approval-999", action: .deny)
                #expect(controller.approval != nil)
                #expect(!controller.promptResponseInFlight)
                #expect(h.voices.launches[0].service.promptResponses.isEmpty)
                h.model.endVoice()
            }
        }

        @Test func endingVoiceWithdrawsNotifications() async throws {
            try await withVoiceHost { h in
                let notes = FakeVoiceNotificationCenter()
                h.model.voicePromptNotifier = VoicePromptNotifier(
                    center: notes, isAppActive: { false }, sleep: { _ in })
                await h.model.startVoice(.new(cwd: nil, profile: nil, request: UUID()))
                let controller = try #require(h.model.voiceConversation?.controller)
                raiseApproval(controller)
                #expect(await eventually { notes.added.count == 1 })
                let key = try #require(controller.frontPrompt?.key)
                h.model.endVoice()
                #expect(await eventually {
                    notes.removed.contains(VoicePromptNotifier.identifier(key))
                })
            }
        }

        @Test func foregroundPushForLiveVoiceSessionIsSuppressed() async throws {
            try await withVoiceHost { h in
                await h.model.startVoice(.new(cwd: nil, profile: nil, request: UUID()))
                let stored = try #require(h.model.voiceConversation?.controller.storedSessionID)
                let route = PushTapRoute(serverKey: nil, profile: "default", sessionID: stored)
                #expect(h.model.hasWorkAtRisk)
                let otherProfile = PushTapRoute(serverKey: nil, profile: "other", sessionID: stored)
                #expect(h.model.shouldPresentPush(otherProfile, appActive: true))
                #expect(h.model.shouldPresentPush(route, appActive: true) == false)
                #expect(h.model.shouldPresentPush(route, appActive: false) == true)
                // Another server's session with the same id is not this conversation.
                let elsewhere = PushTapRoute(serverKey: "http://other:1", profile: "default", sessionID: stored)
                #expect(h.model.shouldPresentPush(elsewhere, appActive: true) == true)
                h.model.endVoice()
            }
        }

        @Test func launchSweepsStaleVoiceNotifications() async throws {
            try await withVoiceHost { h in
                let notes = FakeVoiceNotificationCenter()
                notes.deliveredNotes = [
                    DeliveredNotification(id: "voice-prompt.approval-1", push: nil),
                    DeliveredNotification(id: "push-1", push: nil),
                ]
                h.model.voicePromptNotifier = VoicePromptNotifier(
                    center: notes, isAppActive: { true }, sleep: { _ in })
                await h.model.autoConnectOnLaunch(lastServer: nil)
                #expect(await eventually { notes.removed == ["voice-prompt.approval-1"] })
                #expect(notes.deliveredNotes.map(\.id) == ["push-1"])
            }
        }

        @Test func returningFromBackgroundLandsOnLiveVoice() async throws {
            try await withVoiceHost { h in
                let navigation = WindowNavigation()
                h.model.register(navigation)
                await h.model.startVoice(.new(cwd: nil, profile: nil, request: UUID()))
                navigation.route = nil
                // Inactive → active (Control Center, the island) keeps the screen.
                h.model.appBecameActive()
                #expect(navigation.route == nil)
                h.model.appEnteredBackground()
                h.model.appBecameActive()
                #expect(navigation.route == .voice)
                // Consumed: a later plain activation doesn't move again.
                navigation.route = nil
                h.model.appBecameActive()
                #expect(navigation.route == nil)
                h.model.endVoice()
            }
        }

        @Test func returningFromBackgroundWithoutVoiceKeepsRoute() async throws {
            try await withVoiceHost { h in
                let navigation = WindowNavigation()
                h.model.register(navigation)
                h.model.appEnteredBackground()
                h.model.appBecameActive()
                #expect(navigation.route == nil)
            }
        }
    }
}
