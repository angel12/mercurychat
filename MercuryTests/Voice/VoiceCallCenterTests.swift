import Foundation
import Testing

@MainActor
@Suite("Voice call center")
struct VoiceCallCenterTests {
    func make(timeout: @escaping @Sendable (Duration) async -> Void = testActivationTimeout)
        -> (VoiceCallCenter, FakeVoiceCallSystem, RecordingCallDelegate)
    {
        let system = FakeVoiceCallSystem()
        let center = VoiceCallCenter(system: system, sleep: timeout)
        let delegate = RecordingCallDelegate()
        center.delegate = delegate
        return (center, system, delegate)
    }

    @Test func activationOpensTheGate() async {
        let (center, system, _) = make()
        center.startCall(displayName: "Plan")
        let wait = Task { await center.waitForAudio() }
        #expect(await eventually(within: 5) { center.waitingForAudio })
        center.systemDidActivateAudio()
        #expect(await wait.value == .activated)
        #expect(await eventually { system.starts.map(\.name) == ["Plan"] })
    }

    @Test func timeoutOpensTheGate() async {
        let (center, _, _) = make(timeout: { _ in })
        center.startCall(displayName: "Plan")
        #expect(await center.waitForAudio() == .timedOut)
    }

    @Test func noSystemIsUnavailable() async {
        let center = VoiceCallCenter(system: nil)
        center.startCall(displayName: "Plan")
        #expect(await center.waitForAudio() == .unavailable)
        #expect(center.currentCall == nil)
    }

    @Test func systemEndNotifiesOnceAndAppEndDoesNotLoop() async throws {
        let (center, system, delegate) = make()
        center.startCall(displayName: "Plan")
        let call = try #require(center.currentCall)
        center.systemDidEnd(call)
        #expect(delegate.ended == 1)
        center.endCall()  // the host's endVoice echo
        #expect(center.pendingEnd == nil)
        #expect(system.ends.isEmpty)
    }

    @Test func appEndRequestsOneEndAndIgnoresItsEcho() async throws {
        let (center, system, delegate) = make()
        center.startCall(displayName: "Plan")
        let call = try #require(center.currentCall)
        try #require(await eventually { system.starts.count == 1 })
        center.endCall()
        #expect(await eventually { system.ends == [call] })
        center.systemDidEnd(call)  // CallKit performs our own end action
        #expect(delegate.ended == 0)
    }

    @Test func switchStartsTheNewCallOnlyAfterTheOldEnds() async throws {
        let (center, system, _) = make()
        let gate = CallHooksGate()
        system.endGate = { await gate.wait() }
        defer { gate.open() }
        center.startCall(displayName: "One")
        #expect(await eventually { system.starts.count == 1 })
        let first = try #require(center.currentCall)
        center.startCall(displayName: "Two")
        #expect(await eventually { system.ends == [first] })
        try #require(await eventually { gate.entered })
        #expect(system.starts.map(\.name) == ["One"])  // still waiting on the end
        gate.open()
        #expect(await eventually { system.starts.map(\.name) == ["One", "Two"] })
        #expect(system.endsCompleted == [first])
    }

    @Test func skippedReplacementCannotBypassTheFirstEnd() async throws {
        let (center, system, _) = make()
        let gate = CallHooksGate()
        system.endGate = { await gate.wait() }
        defer { gate.open() }
        center.startCall(displayName: "One")
        try #require(await eventually { system.starts.count == 1 })
        let first = try #require(center.currentCall)
        center.startCall(displayName: "Two")
        try #require(await eventually { gate.entered })
        center.startCall(displayName: "Three")
        gate.open()
        try #require(await eventually { system.starts.count == 2 })
        #expect(system.starts.map(\.name) == ["One", "Three"])
        #expect(system.ends == [first])
        #expect(system.endsCompleted == [first])
    }

    @Test func failedStartSendsNoLaterSystemRequests() async throws {
        let (center, system, _) = make()
        system.startError = CocoaError(.userCancelled)
        center.startCall(displayName: "Plan")
        #expect(await center.waitForAudio() == .failed)
        #expect(center.syncMute(true) == nil)
        center.endCall()
        #expect(center.pendingEnd == nil)
        #expect(system.mutes.isEmpty)
        #expect(system.ends.isEmpty)
    }

    @Test func endReleasesAWaitingBegin() async {
        let (center, _, _) = make()
        center.startCall(displayName: "Plan")
        let wait = Task { await center.waitForAudio() }
        #expect(await eventually(within: 5) { center.waitingForAudio })
        center.endCall()
        #expect(await wait.value == .unavailable)
    }

    @Test func muteSyncBothWaysWithoutEcho() async throws {
        let (center, system, delegate) = make()
        center.startCall(displayName: "Plan")
        let call = try #require(center.currentCall)
        center.syncMute(true)
        #expect(await eventually { system.mutes.count == 1 })
        center.systemDidSetMuted(call, muted: true)  // echo of our request
        #expect(delegate.muted.isEmpty)
        center.systemDidSetMuted(call, muted: false)  // the user, on the lock screen
        #expect(delegate.muted == [false])
        #expect(center.syncMute(false) == nil)  // the controller reporting that change
        #expect(system.mutes.count == 1)
    }

    @Test func staleCallEventsAreIgnored() async {
        let (center, _, delegate) = make()
        center.startCall(displayName: "Plan")
        center.systemDidEnd(UUID())
        center.systemDidSetMuted(UUID(), muted: true)
        #expect(delegate.ended == 0)
        #expect(delegate.muted.isEmpty)
    }

    @Test func deactivateThenActivateSuspendsAndResumes() async {
        let (center, _, delegate) = make()
        center.startCall(displayName: "Plan")
        center.systemDidActivateAudio()
        #expect(await center.waitForAudio() == .activated)
        center.systemDidDeactivateAudio()
        center.systemDidActivateAudio()
        #expect(delegate.suspended == 1)
        #expect(delegate.resumed == 1)
    }

    @Test func reportFailedEndsTheCallAsFailed() throws {
        let (center, system, _) = make()
        center.startCall(displayName: "Plan")
        let call = try #require(center.currentCall)
        center.reportFailed()
        #expect(system.reportedEnded.map(\.call) == [call])
        #expect(system.reportedEnded.first?.failed == true)
        #expect(center.currentCall == nil)
    }

    @Test func resetEndsTheConversation() {
        let (center, _, delegate) = make()
        center.startCall(displayName: "Plan")
        center.systemDidReset()
        #expect(delegate.ended == 1)
    }
}
