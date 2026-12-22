import Foundation
import GadgetCore
import Testing

@MainActor
final class SocketLog {
    private(set) var made: [FakeRelaySocket] = []

    func make() -> any RelaySocket {
        let s = FakeRelaySocket()
        made.append(s)
        return s
    }
}

@MainActor
@Suite("gadget relay")
struct GadgetRelayTests {
    let central = FakeCentral()
    let store: GadgetStore
    let sockets = SocketLog()
    let id = UUID()
    let other = UUID()
    var awake: [Bool] { awakeLog.values }
    let awakeLog = AwakeLog()
    let manager: GadgetManager

    init() throws {
        store = GadgetStore(defaults: try #require(UserDefaults(suiteName: "GadgetRelayTests-\(UUID())")))
        store.save([
            KnownGadget(peripheralID: id, deviceID: "hg-1", name: "Desk"),
            KnownGadget(peripheralID: other, deviceID: "hg-2", name: "Kitchen"),
        ])
        let sockets = sockets
        let awakeLog = awakeLog
        manager = GadgetManager(
            central: central, store: store, sleep: { _ in }, relaySocket: { sockets.make() },
            opusDecoder: { FakeOpus() }, relayTickInterval: nil, keepAwake: { awakeLog.values.append($0) })
    }

    var link: FakeLink { central.fakeLink(id) }
    let server = "ws://10.0.0.2:8765/gadget"  // GadgetFixtures.status's default

    private func openJSON(_ url: String) -> Data { Data(#"{"url":"\#(url)","subprotocol":"hermes-gadget.v1"}"#.utf8) }

    /// The gadget asks, the channel opens and the gadget sends `open`.
    private func startRelay(url: String? = nil) async {
        link.onRelayWanted?(0x0081, true)
        await settle()
        link.relayChannel.deliver(.open, openJSON(url ?? server))
        await settle()
    }

    @Test func savedGadgetsStayConnected() {
        #expect(central.fakeLink(id).staysConnected)
        #expect(central.fakeLink(other).staysConnected)
    }

    @Test func aPairedGadgetStaysConnected() async throws {
        let found = DiscoveredGadget(id: UUID(), name: "New", rssi: -50)
        central.fakeLink(found.id).queue("status", GadgetFixtures.status(deviceID: "hg-3"))
        _ = try await manager.pair(found)
        #expect(central.fakeLink(found.id).staysConnected)
    }

    @Test func relayWantedOpensTheChannelAndConnects() async throws {
        link.queue("status", GadgetFixtures.status())
        await startRelay()
        #expect(link.relayPSMs == [0x0081])
        let socket = try #require(sockets.made.last)
        #expect(socket.opened?.url.absoluteString == server)
        socket.onOpen?()
        #expect(link.relayChannel.frames.map(\.type) == [.opened])
        #expect(manager.entry(id)?.relayState == .open)
    }

    @Test func aServerReadOnThisConnectionIsReused() async throws {
        link.queue("status", GadgetFixtures.status())
        try await manager.refreshStatus(id)
        await startRelay()
        #expect(link.sent.filter { $0 == "status" }.count == 1)
        #expect(sockets.made.count == 1)
    }

    @Test func aChangedServerIsReadAgainOnce() async throws {
        link.queue("status", GadgetFixtures.status(server: "ws://old:8765/gadget"))
        try await manager.refreshStatus(id)
        link.queue("status", GadgetFixtures.status(server: "ws://new:8765/gadget"))
        await startRelay(url: "ws://new:8765/gadget")
        #expect(link.sent.filter { $0 == "status" }.count == 2)
        #expect(sockets.made.count == 1)
    }

    @Test func anotherServerIsRefused() async throws {
        link.queue("status", GadgetFixtures.status())
        await startRelay(url: "ws://evil:8765/gadget")
        #expect(sockets.made.isEmpty)
        let close = try #require(link.relayChannel.frames.last)
        #expect(close.type == .closed)
        #expect(manager.entry(id)?.relayError == "url: not this gadget's Hermes address")
    }

    @Test func oneRelayAtATime() async {
        link.queue("status", GadgetFixtures.status())
        await startRelay()
        central.fakeLink(other).onRelayWanted?(0x0081, true)
        await settle()
        #expect(central.fakeLink(other).relayPSMs.isEmpty)
    }

    @Test func wantedAgainWhileOpenIsIgnored() async {
        link.queue("status", GadgetFixtures.status())
        await startRelay()
        link.onRelayWanted?(0x0081, true)
        await settle()
        #expect(link.relayPSMs.count == 1)
    }

    @Test func failedOpenImmediatelyYieldsToWaitingGadget() async throws {
        let ids = [id, other].sorted { $0.uuidString < $1.uuidString }
        let failing = central.fakeLink(ids[0])
        let waiting = central.fakeLink(ids[1])
        failing.relayOpenError = .timeout
        failing.onRelayWanted?(0x0081, true)
        waiting.onRelayWanted?(0x0082, true)
        try #require(await eventually { waiting.relayPSMs == [0x0082] })
        #expect(failing.relayPSMs == [0x0081])

        waiting.onDisconnect?(nil)
        manager.tickRelays(now: .now)
        await settle()
        #expect(failing.relayPSMs.count == 1)
        failing.relayOpenError = nil
        manager.tickRelays(now: .now + .seconds(6))
        #expect(await eventually { failing.relayPSMs.count == 2 })
    }

    @Test func aFailedOpenCanBeRetried() async {
        link.relayOpenError = .timeout
        link.onRelayWanted?(0x0081, true)
        await settle()
        link.relayOpenError = nil
        link.onRelayWanted?(0x0081, true)
        await settle()
        #expect(link.relayPSMs.count == 2)
    }

    @Test func relayWantedDuringPairIsServedAfterPair() async throws {
        let found = DiscoveredGadget(id: UUID(), name: "New", rssi: -50)
        let newLink = central.fakeLink(found.id)
        newLink.queue("status", GadgetFixtures.status(deviceID: "hg-3"))
        newLink.onConnect = { newLink.onRelayWanted?(0x0081, true) }
        _ = try await manager.pair(found)
        await settle()
        #expect(newLink.relayPSMs == [0x0081])
    }

    @Test func aWithdrawnFlagStopsTheRetries() async {
        link.relayOpenError = .timeout
        link.onRelayWanted?(0x0081, true)
        await settle()
        link.onRelayWanted?(0x0081, false)
        link.relayOpenError = nil
        manager.tickRelays(now: .now + .seconds(6))
        await settle()
        #expect(link.relayPSMs.count == 1)
    }

    @Test func aFlagLoweredAsTheChannelOpensKeepsTheChannel() async {
        link.queue("status", GadgetFixtures.status())
        let l = link
        l.onOpenRelay = { l.onRelayWanted?(0x0081, false) }
        l.onRelayWanted?(0x0081, true)
        await settle()
        #expect(l.relayChannel.closed == false)
        l.relayChannel.deliver(.open, openJSON(server))
        await settle()
        #expect(sockets.made.count == 1)
    }

    @Test func aFailedOpenIsRetriedFromTheTicker() async {
        link.relayOpenError = .timeout
        link.onRelayWanted?(0x0081, true)
        await settle()
        link.relayOpenError = nil
        manager.tickRelays(now: .now)
        await settle()
        #expect(link.relayPSMs.count == 1)
        manager.tickRelays(now: .now + .seconds(6))
        await settle()
        #expect(link.relayPSMs.count == 2)
    }

    @Test func theNextGadgetGetsTheRelayWhenTheFirstEnds() async {
        link.queue("status", GadgetFixtures.status())
        await startRelay()
        central.fakeLink(other).onRelayWanted?(0x0081, true)
        await settle()
        #expect(central.fakeLink(other).relayPSMs.isEmpty)
        link.onDisconnect?(nil)
        await settle()
        #expect(central.fakeLink(other).relayPSMs == [0x0081])
    }

    @Test func forgettingAPendingGadgetDropsItsRequest() async {
        link.queue("status", GadgetFixtures.status())
        await startRelay()
        central.fakeLink(other).onRelayWanted?(0x0081, true)
        await settle()
        manager.forget(other)
        link.onDisconnect?(nil)
        await settle()
        #expect(central.fakeLink(other).relayPSMs.isEmpty)
    }

    @Test func aLinkDropEndsTheRelay() async {
        link.queue("status", GadgetFixtures.status())
        await startRelay()
        link.onDisconnect?(nil)
        #expect(link.relayChannel.closed)
        #expect(manager.entry(id)?.relayState == .idle)
        link.relayChannel = FakeRelayChannel()
        link.onRelayWanted?(0x0081, true)
        await settle()
        #expect(link.relayPSMs.count == 2)
    }

    @Test func forgetEndsTheRelayAndTheStandingConnection() async {
        link.queue("status", GadgetFixtures.status())
        await startRelay()
        let channel = link.relayChannel
        manager.forget(id)
        #expect(channel.closed)
        #expect(!central.fakeLink(id).staysConnected)
    }

    @Test func theRelayIsOffWithoutASocketFactory() async throws {
        // Its own central: `manager` above observes this suite's links too.
        let solo = FakeCentral()
        let soloStore = GadgetStore(defaults: try #require(UserDefaults(suiteName: "GadgetRelayTests-solo-\(UUID())")))
        soloStore.save([KnownGadget(peripheralID: id, deviceID: "hg-1", name: "Desk")])
        let off = GadgetManager(central: solo, store: soloStore, sleep: { _ in })
        solo.fakeLink(id).onRelayWanted?(0x0081, true)
        await settle()
        #expect(solo.fakeLink(id).relayPSMs.isEmpty)
        withExtendedLifetime(off) {}
    }

    @Test func keepAwakeFollowsTheRelay() async throws {
        link.queue("status", GadgetFixtures.status())
        await startRelay()
        try #require(sockets.made.last).onOpen?()
        manager.tickRelays(now: .now)
        #expect(awake.last == true)
        link.relayChannel.deliver(.closed, Data(#"{"reason":"peer","detail":"done"}"#.utf8))
        manager.tickRelays(now: .now)
        #expect(awake.last == false)
    }

    /// About to be suspended: a suspended app never answers the gadget, and L2CAP data
    /// doesn't wake it, so the channel is closed while it still can be.
    @Test func runningOutOfBackgroundTimeClosesTheChannel() async throws {
        link.queue("status", GadgetFixtures.status())
        await startRelay()
        try #require(sockets.made.last).onOpen?()
        manager.backgroundTimeRanOut()
        #expect(link.relayChannel.frames.last?.type == .closed)
        #expect(link.relayChannel.closed)
        #expect(manager.entry(id)?.relayState == .idle)
        #expect(awake.last == false)
    }

    @Test func theLinkSettingIsChecked() async throws {
        await #expect(throws: GadgetInputError.notAChoice("link")) { try await manager.apply("link", "bogus", on: id) }
        link.queue("set link phone", .ok("link"))
        try await manager.apply("link", "phone", on: id)
        #expect(link.sent.last == "set link phone")
    }

    @Test func relaySummaryReadsBothSides() {
        let idle = RelayStatus(link: "auto", active: false, sinceMs: 0, lastError: "", encodeMaxUs: nil)
        #expect(GadgetManager.relaySummary(idle, phone: .idle) == "Not in use: Wi-Fi reaches Hermes")
        #expect(GadgetManager.relaySummary(idle, phone: .connecting) == "Connecting through this iPhone…")
        #expect(GadgetManager.relaySummary(idle, phone: .open) == "Carrying Hermes through this iPhone")
        let active = RelayStatus(link: "auto", active: true, sinceMs: 5_000, lastError: "", encodeMaxUs: 900)
        #expect(GadgetManager.relaySummary(active, phone: .idle) == "Carrying Hermes through a phone")
        let phoneOnly = RelayStatus(link: "phone", active: false, sinceMs: 0, lastError: "", encodeMaxUs: nil)
        #expect(GadgetManager.relaySummary(phoneOnly, phone: .idle) == "Waiting for a phone")
    }
}

@MainActor
final class AwakeLog {
    var values: [Bool] = []
}
