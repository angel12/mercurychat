import Foundation
import MercuryKit
@testable import MercuryVoiceEngine
import Testing

extension SharedMeterTests {
    @MainActor
    @Suite("Voice call hooks")
    struct VoiceCallHooksTests {
        /// The mic must not arm before the call's audio session is active.
        @Test func beginWaitsForAudioReadyBeforeArming() async throws {
            let voices = ConversationRecorder()
            voices.script = { _, service in
                service.enqueueCreate(Fixtures.resumeResult(runtimeID: "rt-a", storedID: "stored-a"))
            }
            let controller = voices.make(connection: makeUndialedConnection(), profile: nil)
            let gate = CallHooksGate()
            controller.audioReady = { await gate.wait() }
            let begin = Task { await controller.begin(mode: .create(cwd: nil, title: nil)) }
            #expect(await eventually { gate.entered })
            #expect(voices.launches[0].recorder.startCalls == 0)
            gate.open()
            await begin.value
            #expect(await eventually { voices.launches[0].recorder.startCalls > 0 })
            await controller.teardown()
        }

        @Test(arguments: [true, false])
        func startupMutePreventsEvenTheFirstRecording(beforeBegin: Bool) async {
            let voices = ConversationRecorder()
            voices.script = { _, service in
                service.enqueueCreate(Fixtures.resumeResult(runtimeID: "rt-a", storedID: "stored-a"))
            }
            let controller = voices.make(connection: makeUndialedConnection(), profile: nil)
            var reported: [Bool] = []
            controller.onMuteChanged = { reported.append($0) }
            if beforeBegin { controller.setMuted(true) }
            let gate = CallHooksGate()
            controller.audioReady = { await gate.wait() }
            let begin = Task { await controller.begin(mode: .create(cwd: nil, title: nil)) }
            #expect(await eventually { gate.entered })
            if !beforeBegin { controller.toggleMute() }
            #expect(controller.voiceState.muted)
            gate.open()
            await begin.value

            #expect(await eventually { controller.voiceState.enabled && !controller.voiceState.paused })
            #expect(controller.voiceState.muted)
            #expect(voices.launches[0].recorder.startCalls == 0)
            #expect(reported == [true])
            #expect(await controller.applyMute(false) == false)
            #expect(await eventually { voices.launches[0].recorder.startCalls == 1 && reported == [true, false] })
            await controller.teardown()
        }

        @Test func setMutedIsIdempotentAndReportsChanges() async throws {
            let voices = ConversationRecorder()
            voices.script = { _, service in
                service.enqueueCreate(Fixtures.resumeResult(runtimeID: "rt-a", storedID: "stored-a"))
            }
            let controller = voices.make(connection: makeUndialedConnection(), profile: nil)
            var reported: [Bool] = []
            controller.onMuteChanged = { reported.append($0) }
            await controller.begin(mode: .create(cwd: nil, title: nil))
            controller.setMuted(true)
            #expect(await eventually { controller.voiceState.muted })
            controller.setMuted(true)
            await controller.muteTask?.value
            #expect(controller.voiceState.muted)
            controller.setMuted(false)
            #expect(await eventually { !controller.voiceState.muted })
            #expect(reported == [true, false])
            await controller.teardown()
        }

        /// Back-to-back calls with no yield between them: the second must see
        /// the first's effect, not the lagging UI state.
        @Test func backToBackSetMutedCallsSettleCorrectly() async throws {
            let voices = ConversationRecorder()
            voices.script = { _, service in
                service.enqueueCreate(Fixtures.resumeResult(runtimeID: "rt-a", storedID: "stored-a"))
            }
            let controller = voices.make(connection: makeUndialedConnection(), profile: nil)
            var reported: [Bool] = []
            controller.onMuteChanged = { reported.append($0) }
            await controller.begin(mode: .create(cwd: nil, title: nil))
            controller.setMuted(true)
            controller.setMuted(true)
            #expect(await eventually { controller.voiceState.muted })
            await controller.muteTask?.value
            #expect(controller.voiceState.muted)
            #expect(reported == [true])
            controller.setMuted(true)
            controller.setMuted(false)
            #expect(await eventually { !controller.voiceState.muted })
            await controller.muteTask?.value
            #expect(!controller.voiceState.muted)
            await controller.teardown()
        }

        @Test func setupErrorIsReported() async {
            let voices = ConversationRecorder()
            // No scripted create answer: ScriptedSessionService throws, so
            // the open fails.
            let controller = voices.make(connection: makeUndialedConnection(), profile: nil)
            var errors: [String] = []
            controller.onSetupError = { errors.append($0) }
            await controller.begin(mode: .create(cwd: nil, title: nil))
            #expect(errors.count == 1)
            await controller.teardown()
        }

        @Test func callUnavailableShowsNotice() {
            let controller = makeController(service: ScriptedSessionService())
            controller.noteCallUnavailable()
            #expect(controller.notice == ConversationController.callUnavailableNotice)
        }
    }
}

/// A one-shot gate a test opens by hand.
@MainActor
final class CallHooksGate {
    private(set) var entered = false
    private var opened = false
    func wait() async {
        entered = true
        #expect(await eventually(within: 10) { self.opened || Task.isCancelled })
    }
    func open() { opened = true }
}
