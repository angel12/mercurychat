import ChatCore
import Foundation
import MercuryKit
import Testing

@Suite("Agent Live Activity")
@MainActor
struct AgentLiveActivityCoordinatorTests {
    typealias Coordinator = AgentLiveActivityCoordinator
    typealias Harness = AgentActivityHarness

    // MARK: Starting

    @Test func aTurnSentFromHereShowsAfterAFewSeconds() async throws {
        let h = Harness()
        h.open(title: "Payroll")
        h.send()
        let began = h.clock.now
        h.clock.advance(Coordinator.minimumTurn - 0.5)
        #expect(h.system.starts.isEmpty)
        h.clock.advance(0.5)
        let start = try #require(h.system.starts.first)
        #expect(start.content == .init(state: .working, since: Int(began.timeIntervalSince1970)))
        #expect(start.staleDate == h.clock.now.addingTimeInterval(Coordinator.localLease))
        #expect(start.title == nil)  // it would show on the Lock Screen
        #expect(!start.pushes)
    }

    @Test func aQuickTurnShowsNothing() {
        let h = Harness()
        h.open()
        h.send()
        h.clock.advance(2)
        h.finish()
        h.clock.advance(60)
        #expect(h.system.starts.isEmpty)
    }

    @Test func leavingTheAppShowsAQuickTurnAtOnce() {
        let h = Harness()
        h.open()
        h.send()
        h.coordinator.appLeavingForeground()
        #expect(h.system.starts.count == 1)
    }

    @Test func nothingStartsFromTheBackground() {
        let h = Harness()
        h.open()
        h.leave()
        h.send()
        h.clock.advance(60)
        #expect(h.system.starts.isEmpty)
        h.coordinator.appBecameActive()
        #expect(h.system.starts.count == 1)
    }

    @Test func aTurnFromElsewhereShowsNothing() {
        let h = Harness()
        h.open()
        h.change(.working)
        h.clock.advance(60)
        #expect(h.system.starts.isEmpty)
        // Nor one that follows a turn of ours.
        h.finish()
        h.send()
        h.finish()
        h.clock.advance(60)
        h.change(.working)
        h.clock.advance(60)
        #expect(h.system.starts.isEmpty)
    }

    @Test func titlesShowOnlyWhenAskedFor() async throws {
        let h = Harness()
        h.snapshot.showsTitles = true
        h.open(title: "Payroll")
        h.send()
        h.clock.advance(5)
        #expect(h.system.starts.first?.title == "Payroll")
        h.snapshot.showsTitles = false
        h.apply()
        await h.settled()
        #expect(h.system.ends.map(\.id) == ["a0"])
        #expect(h.system.starts.last?.title == nil)
        #expect(h.system.running == ["a1"])
    }

    @Test func aNewChatWaitsForItsStoredID() {
        let h = Harness()
        h.open()
        h.snapshot.chats[0].sessionID = nil
        h.send()
        h.clock.advance(10)
        #expect(h.system.starts.isEmpty)
        h.snapshot.chats[0].sessionID = "s9"
        h.apply()
        #expect(h.system.starts.count == 1)
    }

    @Test func atMostThreeAtOnceAndOnePerSession() async {
        let h = Harness()
        for index in 0..<4 { h.send(h.open("s\(index)")) }
        h.send(h.open("s0"))  // a second window on the first chat
        h.clock.advance(10)
        #expect(h.system.starts.count == 3)
        h.finish(.finished, 1)
        h.clock.advance(Coordinator.endGrace)
        await h.settled()
        h.apply()
        #expect(h.system.starts.count == 4)
        #expect(h.system.running.count == 3)
    }

    @Test func aRefusalIsNotRetriedForThatTurn() {
        let h = Harness()
        h.system.startError = .refused("too many")
        h.open()
        h.send()
        h.clock.advance(10)
        h.system.startError = nil
        h.clock.advance(60)
        h.change(.approval)
        #expect(h.system.starts.isEmpty)
        h.finish()
        h.clock.advance(10)
        h.send()
        h.clock.advance(10)
        #expect(h.system.starts.count == 1)
    }

    @Test func theVoiceConversationKeepsItsOwn() async {
        let h = Harness()
        await h.start()
        h.snapshot.chats[0].inVoice = true
        h.apply()
        await h.settled()
        #expect(h.system.running.isEmpty)
        h.snapshot.chats[0].inVoice = false
        h.apply()
        h.clock.advance(60)
        #expect(h.system.starts.count == 1)
    }

    // MARK: Updating and ending

    @Test func itShowsWhatHermesWaitsFor() async {
        let h = Harness()
        await h.start()
        for state in [PushLiveActivity.State.approval, .working, .answer] { h.change(state) }
        await h.settled()
        #expect(h.system.updates.map(\.content.state) == [.approval, .working, .answer])
        #expect(Set(h.system.updates.map(\.content.since)).count == 1)
    }

    @Test func itsLeaseIsRenewedWhileConnectedAndRunsOutOtherwise() async throws {
        let h = Harness()
        await h.start()
        h.clock.advance(600)
        await h.settled()
        let renewed = try #require(h.system.updates.last?.staleDate)
        #expect(renewed > h.clock.now)
        h.snapshot.isConnected = false
        h.apply()
        let count = h.system.updates.count
        h.clock.advance(3600)
        await h.settled()
        #expect(h.system.updates.count == count)
        #expect(h.system.existing.first?.staleDate == renewed)
        #expect(h.system.ends.isEmpty)
    }

    @Test func inFrontAnEndingJustGoes() async {
        let h = Harness()
        await h.start()
        h.finish()
        h.clock.advance(Coordinator.endGrace)
        await h.settled()
        #expect(h.system.ends == [.init(id: "a0", content: nil, dismissal: nil)])
    }

    @Test(arguments: [
        (TranscriptStore.TurnOutcome?.some(.finished), AgentActivityContent.State?.some(.finished)),
        (.some(.failed), .some(.failed)), (.some(.stopped), nil), (nil, nil),
    ])
    func awayAnEndingStaysAFewMinutes(
        outcome: TranscriptStore.TurnOutcome?, shown: AgentActivityContent.State?
    ) async throws {
        let h = Harness()
        await h.start()
        h.leave()
        h.finish(outcome)
        h.clock.advance(Coordinator.endGrace)
        await h.settled()
        let end = try #require(h.system.ends.first)
        #expect(end.content?.state == shown)
        #expect(end.dismissal == shown.map { _ in h.clock.now.addingTimeInterval(Coordinator.endingShown) })
        // Coming back takes it away.
        h.coordinator.appBecameActive()
        await h.settled()
        #expect(h.system.existing.isEmpty)
    }

    @Test func aQueuedMessageKeepsTheActivityAndRestartsItsClock() async throws {
        let h = Harness()
        await h.start()
        h.snapshot.chats[0].sends += 1  // queued behind the running turn
        h.apply()
        h.clock.advance(30)
        h.finish()
        h.clock.advance(1)
        h.change(.working)
        h.clock.advance(20)
        await h.settled()
        #expect(h.system.starts.count == 1)
        #expect(h.system.ends.isEmpty)
        #expect(h.system.existing.first?.content.since == Int(h.clock.now.timeIntervalSince1970) - 20)
        h.finish()
        h.clock.advance(5)
        await h.settled()
        #expect(h.system.running.isEmpty)
    }

    @Test func aSwipedAwayActivityStaysAway() async {
        let h = Harness(pushing: true)
        await h.start()
        h.system.onToken?("a0", "aa")
        await h.settled()
        h.system.onGone?("a0", .dismissed)
        h.change(.approval)
        h.clock.advance(60)
        await h.settled()
        #expect(h.system.starts.count == 1)
        #expect(h.pushes.unregistered.count == 1)
        h.finish()
        h.clock.advance(5)
        h.send()
        h.clock.advance(5)
        #expect(h.system.starts.count == 2)
    }

    @Test func turningTheSettingOffEndsIt() async {
        let h = Harness()
        await h.start()
        h.snapshot.isOn = false
        h.apply()
        h.clock.advance(60)
        await h.settled()
        #expect(h.system.running.isEmpty)
        #expect(h.system.starts.count == 1)
    }

    @Test func turningLiveActivitiesOffInSettingsIsHandled() async {
        let h = Harness()
        await h.start()
        h.system.isEnabled = false
        h.coordinator.appBecameActive()
        h.clock.advance(60)
        await h.settled()
        #expect(h.system.running.isEmpty)
        #expect(h.system.starts.count == 1)
    }

    // MARK: Pushes

    @Test func itsTokenGoesToThePluginAndLengthensTheLease() async throws {
        let h = Harness(pushing: true)
        await h.start()
        let start = try #require(h.system.starts.first)
        #expect(start.pushes)
        h.system.onToken?("a0", "aa")
        await h.settled()
        #expect(h.pushes.registered == [PushLiveActivity(
            id: start.link.uuidString, token: "aa", sessionID: "s1", state: .working,
            since: start.content.startedAt)])
        #expect(h.system.existing.first?.staleDate == h.clock.now.addingTimeInterval(Coordinator.pushLease))
        h.apply()
        h.system.onToken?("a0", "bb")  // iOS replaced it
        await h.settled()
        #expect(h.pushes.registered.map(\.token) == ["aa", "bb"])
        h.snapshot.chats[0].sessionID = "s2"  // compaction
        h.apply()
        await h.settled()
        #expect(h.pushes.registered.last?.sessionID == "s2")
    }

    @Test func aFailedRegistrationIsRetriedAndAnOldServerIsNotAskedAgain() async {
        let h = Harness(pushing: true)
        h.pushes.result = .failed
        await h.start()
        h.system.onToken?("a0", "aa")
        await h.settled()
        h.clock.advance(Coordinator.retryInterval - 1)
        #expect(h.pushes.registered.count == 1)
        h.pushes.result = .unsupported
        h.clock.advance(1)
        await h.settled()
        #expect(h.pushes.registered.count == 2)
        h.clock.advance(600)
        h.system.onToken?("a0", "bb")
        await h.settled()
        #expect(h.pushes.registered.count == 2)
        // The app keeps it up to date alone.
        #expect(h.system.running == ["a0"])
        #expect(h.system.existing.first!.staleDate! <= h.clock.now.addingTimeInterval(Coordinator.localLease))
    }

    @Test func anEndingDuringRegistrationTakesItBack() async throws {
        let h = Harness(pushing: true)
        await h.start()
        h.pushes.holds = true
        h.system.onToken?("a0", "aa")
        while h.pushes.registered.isEmpty { await Task.yield() }
        h.finish()
        h.clock.advance(5)
        h.pushes.release()
        await h.settled()
        #expect(h.pushes.unregistered == [try #require(h.system.starts.first).link.uuidString])
        #expect(h.system.running.isEmpty)
    }

    @Test func aClosedChatIsLeftToPushesOrEnded() async {
        let h = Harness(pushing: true)
        await h.start()
        h.system.onToken?("a0", "aa")
        await h.settled()
        h.snapshot.chats = []
        h.apply()
        await h.settled()
        #expect(h.system.running == ["a0"])
        // Opened again, still running: the same activity.
        h.open()
        h.change(.working)
        h.clock.advance(60)
        #expect(h.system.starts.count == 1)
        h.finish()
        h.clock.advance(5)
        await h.settled()
        #expect(h.system.running.isEmpty)

        let local = Harness()
        await local.start()
        local.snapshot.chats = []
        local.apply()
        await local.settled()
        #expect(local.system.running.isEmpty)
    }

    @Test func aPushedEndingGoesOnceTheAppIsBack() async {
        let h = Harness(pushing: true)
        await h.start()
        h.system.onToken?("a0", "aa")
        await h.settled()
        h.leave()
        h.system.set(.over, "a0")
        h.system.onGone?("a0", .ended)
        await h.settled()
        #expect(h.system.ends.isEmpty)  // the phone still shows how it ended
        h.coordinator.appBecameActive()
        await h.settled()
        #expect(h.system.existing.isEmpty)
    }

    @Test func turningNotificationsOffGoesBackToTheShortLease() async {
        let h = Harness(pushing: true)
        await h.start()
        h.system.onToken?("a0", "aa")
        await h.settled()
        h.snapshot.pushProfiles = []
        h.apply()
        await h.settled()
        #expect(h.system.existing.first?.staleDate == h.clock.now.addingTimeInterval(Coordinator.localLease))
    }

    // MARK: Leaving a server

    @Test func leavingTheServerEndsEverythingOnIt() async {
        let h = Harness(pushing: true)
        await h.start()
        h.system.onToken?("a0", "aa")
        await h.settled()
        h.coordinator.left(server: Harness.server)
        h.coordinator.apply(.init())
        await h.settled()
        #expect(h.system.existing.isEmpty)
        #expect(h.pushes.unregistered.count == 1)
        #expect(h.coordinator.route(for: AgentActivityLink.url(h.system.starts[0].link)) == nil)
    }

    // MARK: Relaunch

    private func relaunched(registered: Bool, launch: String? = Harness.server, _ phase: AgentActivitySnapshot.Phase = .active) async -> Harness {
        let first = Harness(pushing: true)
        await first.start()
        if registered { first.system.onToken?("a0", "aa") }
        await first.settled()
        first.system.set(phase, "a0")
        return Harness(pushing: true, after: first, launch: launch)
    }

    @Test func aRelaunchKeepsOnlyWhatPushesStillUpdate() async {
        let kept = await relaunched(registered: true)
        kept.coordinator.appBecameActive()
        kept.coordinator.apply(.init())  // not connected yet
        kept.apply()
        await kept.settled()
        #expect(kept.system.running == ["a0"])
        #expect(kept.system.watched == ["a0"])

        for h in [
            await relaunched(registered: false), await relaunched(registered: true, .stale),
            await relaunched(registered: true, .over), await relaunched(registered: true, launch: nil),
            await relaunched(registered: true, launch: "https://b.example:443"),
        ] {
            await h.settled()
            #expect(h.system.existing.isEmpty)
        }
    }

    @Test func aKeptActivityJoinsItsChatAgain() async {
        let h = await relaunched(registered: true)
        h.open()
        h.snapshot.chats[0].isReady = false
        h.apply()
        h.clock.advance(60)
        await h.settled()
        #expect(h.system.running == ["a0"])  // nothing is known while the chat opens
        h.snapshot.chats[0].isReady = true
        h.change(.approval)
        await h.settled()
        #expect(h.system.existing.first?.content.state == .approval)
        h.finish(nil)  // it ended while nobody looked
        h.clock.advance(5)
        await h.settled()
        #expect(h.system.running.isEmpty)
        #expect(h.pushes.unregistered.count == 1)
    }

    @Test func aKeptActivityEndsWhenAnotherServerIsOpened() async {
        let h = await relaunched(registered: true)
        h.snapshot.server = "https://b.example:443"
        h.apply()
        await h.settled()
        #expect(h.system.existing.isEmpty)
        #expect(h.pushes.unregistered.isEmpty)  // the other server knows nothing of it
    }

    // MARK: Tapping

    @Test func aTapFindsItsChatEvenAfterTheEnd() async throws {
        let h = Harness()
        await h.start()
        let url = AgentActivityLink.url(try #require(h.system.starts.first).link)
        let route = PushTapRoute(serverKey: Harness.server, profile: "default", sessionID: "s1")
        #expect(h.coordinator.route(for: url) == route)
        h.leave()
        h.finish()
        h.clock.advance(5)
        await h.settled()
        #expect(Harness(after: h).coordinator.route(for: url) == route)
        #expect(h.coordinator.route(for: AgentActivityLink.url(UUID())) == nil)
        #expect(h.coordinator.route(for: URL(string: "https://activity/\(url.lastPathComponent)")!) == nil)
    }

    /// The tap that opens the app also makes it sweep, and the link comes after.
    @Test func aTapOnALeftoverStillFindsItsChat() async throws {
        let killed = await relaunched(registered: false)
        await killed.settled()
        #expect(killed.system.existing.isEmpty)
        #expect(killed.coordinator.route(for: AgentActivityLink.url(killed.system.starts[0].link)) != nil)

        let h = Harness(pushing: true)
        await h.start()
        h.system.onToken?("a0", "aa")
        await h.settled()
        h.snapshot.chats = []
        h.apply()
        h.leave()
        h.system.set(.stale, "a0")
        h.coordinator.appBecameActive()
        await h.settled()
        #expect(h.system.existing.isEmpty)
        #expect(h.coordinator.route(for: AgentActivityLink.url(h.system.starts[0].link)) != nil)
    }

    // MARK: Wire

    /// `mercury_push/live.py` writes this.
    @Test func contentDecodesWhatTheRelaySends() throws {
        func decode(_ json: String) throws -> AgentActivityContent {
            try JSONDecoder().decode(AgentActivityContent.self, from: Data(json.utf8))
        }
        for state in ["working", "approval", "answer", "finished", "failed", "stopped"] {
            let content = try decode(#"{"state":"\#(state)","since":1700000000}"#)
            #expect(content.state.rawValue == state)
            #expect(content.startedAt == Date(timeIntervalSince1970: 1_700_000_000))
        }
        #expect(try decode(#"{"state":"later","since":1}"#).state == .working)
    }
}
