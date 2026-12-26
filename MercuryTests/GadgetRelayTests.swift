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

    /// Wait through the manager's deferred cleanup, even on failed opens
    /// and requests that should schedule no work.
    private func finishRelayWork(_ start: () -> Void) async throws {
        let work = RelayWork(start)
        try #require(await eventually(within: 5) { work.finished })
    }

    private func startRelay(url: String? = nil, refused: Bool = false) async throws {
        try await finishRelayWork { link.onRelayWanted?(0x0081, true) }
        try #require(link.relayChannel.onBytes != nil)
        try await finishRelayWork { link.relayChannel.deliver(.open, openJSON(url ?? server)) }
        if refused {
            try #require(link.relayChannel.frames.last?.type == .closed)
        } else {
            let socket = try #require(sockets.made.last)
            try #require(socket.opened?.url.absoluteString == (url ?? server))
        }
    }

    private func failOpen() async throws {
        link.relayOpenError = .timeout
        try await finishRelayWork { link.onRelayWanted?(0x0081, true) }
        try #require(link.relayPSMs == [0x0081])
        try #require(link.relayChannel.onBytes == nil)
        link.relayOpenError = nil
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
        try await startRelay()
        #expect(link.relayPSMs == [0x0081])
        let socket = try #require(sockets.made.last)
        #expect(socket.opened?.url.absoluteString == server)
        socket.onOpen?()
        #expect(link.relayChannel.frames.map(\.type) == [.opened])
        #expect(manager.entry(id)?.relayState == .open)
    }

    @Test(arguments: [true, false])
    func anOldServerCannotAuthorizeANewRelay(afterConsoleWrite: Bool) async throws {
        link.queue("status", GadgetFixtures.status())
        try await manager.refreshStatus(id)
        let changed = "ws://new:8765/gadget"
        if afterConsoleWrite {
            let command = try ConsoleCommand(raw: "set server " + changed)
            link.queue(command.line, .ok("server"))
            try await manager.send(command, to: id).requireOK()
            link.queue("status", error: .timeout)
        } else {
            // The gadget was reconfigured locally without a Bluetooth disconnect.
            link.queue("status", GadgetFixtures.status(server: changed))
        }
        try await startRelay(refused: true)
        #expect(link.sent.filter { $0 == "status" }.count == 2)
        #expect(sockets.made.isEmpty)
    }

    @Test func aWriteInvalidatesAnOutstandingVerification() async throws {
        let gate = CallGate()
        link.sendGate = gate
        link.queue("status", GadgetFixtures.status())
        let checking = Task { await manager.verifyRelayURL(server, for: id) }
        let entered = await gate.entered.wait()
        #expect(link.sent == ["status"])
        link.sendGate = nil
        let changed = "ws://new:8765/gadget"
        link.queue("set server " + changed, .ok("server"))
        let result = try? await manager.send(.set("server", changed), to: id)
        await gate.release()
        #expect(entered)
        #expect(result == .ok("server"))
        #expect(await checking.value == false)
    }

    @Test func aChangedServerIsReadAgainOnce() async throws {
        link.queue("status", GadgetFixtures.status(server: "ws://old:8765/gadget"))
        try await manager.refreshStatus(id)
        link.queue("status", GadgetFixtures.status(server: "ws://new:8765/gadget"))
        try await startRelay(url: "ws://new:8765/gadget")
        #expect(link.sent.filter { $0 == "status" }.count == 2)
        #expect(sockets.made.count == 1)
    }

    @Test func anotherServerIsRefused() async throws {
        link.queue("status", GadgetFixtures.status())
        try await startRelay(url: "ws://evil:8765/gadget", refused: true)
        #expect(sockets.made.isEmpty)
        let close = try #require(link.relayChannel.frames.last)
        #expect(close.type == .closed)
        #expect(manager.entry(id)?.relayError == "url: not this gadget's Hermes address")
    }

    @Test(arguments: [false, true])
    func wantedAgainWhileOpenWaitsForChannelEndUnlessWithdrawn(withdraw: Bool) async throws {
        link.queue("status", GadgetFixtures.status())
        try await startRelay()
        let channel = link.relayChannel
        try await finishRelayWork { link.onRelayWanted?(0x0082, true) }
        #expect(link.relayPSMs == [0x0081])
        if withdraw { link.onRelayWanted?(0x0082, false) }
        link.relayChannel = FakeRelayChannel()
        let end = try #require(channel.onClosed)
        try await finishRelayWork { end() }
        #expect(manager.entry(id)?.relayState == .idle)
        #expect(link.relayPSMs == (withdraw ? [0x0081] : [0x0081, 0x0082]))
        #expect((link.relayChannel.onBytes != nil) == !withdraw)
    }

    @Test func failedOpenImmediatelyYieldsToWaitingGadget() async throws {
        let ids = [id, other].sorted { $0.uuidString < $1.uuidString }
        let failing = central.fakeLink(ids[0])
        let waiting = central.fakeLink(ids[1])
        failing.relayOpenError = .timeout
        failing.onRelayWanted?(0x0081, true)
        waiting.onRelayWanted?(0x0082, true)
        try #require(await eventually { waiting.relayChannel.onBytes != nil })
        #expect(waiting.relayPSMs == [0x0082])
        #expect(failing.relayPSMs == [0x0081])

        waiting.onDisconnect?(nil)
        try await finishRelayWork { manager.tickRelays(now: .now) }
        #expect(failing.relayPSMs.count == 1)
        failing.relayOpenError = nil
        manager.tickRelays(now: .now + .seconds(6))
        try #require(await eventually { failing.relayChannel.onBytes != nil })
        #expect(failing.relayPSMs == [0x0081, 0x0081])
    }

    @Test func aFailedOpenCanBeRetried() async throws {
        try await failOpen()
        try await finishRelayWork { link.onRelayWanted?(0x0081, true) }
        #expect(link.relayPSMs == [0x0081, 0x0081])
        #expect(link.relayChannel.onBytes != nil)
    }

    @Test func relayWantedDuringPairIsServedAfterPair() async throws {
        let found = DiscoveredGadget(id: UUID(), name: "New", rssi: -50)
        let newLink = central.fakeLink(found.id)
        newLink.queue("status", GadgetFixtures.status(deviceID: "hg-3"))
        newLink.onConnect = { [weak newLink] in newLink?.onRelayWanted?(0x0081, true) }
        _ = try await manager.pair(found)
        try #require(await eventually { newLink.relayChannel.onBytes != nil })
        #expect(newLink.relayPSMs == [0x0081])
    }

    @Test func aWithdrawnFlagStopsTheRetries() async throws {
        try await failOpen()
        link.onRelayWanted?(0x0081, false)
        try await finishRelayWork { manager.tickRelays(now: .now + .seconds(6)) }
        #expect(link.relayPSMs.count == 1)
    }

    @Test func disconnectDuringOpenClosesLateChannelAndServesNextGadget() async throws {
        let first = link
        let waiting = central.fakeLink(other)
        first.onOpenRelay = { [weak first] in
            waiting.onRelayWanted?(0x0082, true)
            first?.onDisconnect?(nil)
        }
        first.onRelayWanted?(0x0081, true)
        try #require(await eventually { first.relayChannel.closed && waiting.relayChannel.onBytes != nil })
        #expect(first.relayPSMs == [0x0081])
        #expect(first.relayChannel.onBytes == nil)
        #expect(waiting.relayPSMs == [0x0082])
        waiting.queue("status", GadgetFixtures.status(deviceID: "hg-2"))
        waiting.relayChannel.deliver(.open, openJSON(server))
        try #require(await eventually { self.sockets.made.count == 1 })
        try #require(sockets.made.first).onOpen?()
        #expect(manager.entry(other)?.relayState == .open)
    }

    @Test func aFlagLoweredAsTheChannelOpensKeepsTheChannel() async throws {
        link.queue("status", GadgetFixtures.status())
        let l = link
        l.onOpenRelay = { [weak l] in l?.onRelayWanted?(0x0081, false) }
        l.onRelayWanted?(0x0081, true)
        try #require(await eventually { l.relayChannel.onBytes != nil })
        #expect(l.relayChannel.closed == false)
        try await finishRelayWork { l.relayChannel.deliver(.open, openJSON(server)) }
        #expect(sockets.made.count == 1)
    }

    @Test func aFailedOpenIsRetriedFromTheTicker() async throws {
        try await failOpen()
        try await finishRelayWork { manager.tickRelays(now: .now) }
        #expect(link.relayPSMs.count == 1)
        try await finishRelayWork { manager.tickRelays(now: .now + .seconds(6)) }
        #expect(link.relayPSMs == [0x0081, 0x0081])
        #expect(link.relayChannel.onBytes != nil)
    }

    @Test func theNextGadgetGetsTheRelayWhenTheFirstEnds() async throws {
        link.queue("status", GadgetFixtures.status())
        try await startRelay()
        try await finishRelayWork { central.fakeLink(other).onRelayWanted?(0x0081, true) }
        #expect(central.fakeLink(other).relayPSMs.isEmpty)
        let end = try #require(link.relayChannel.onClosed)
        try await finishRelayWork { end() }
        #expect(central.fakeLink(other).relayPSMs == [0x0081])
        #expect(central.fakeLink(other).relayChannel.onBytes != nil)
    }

    @Test func forgettingAPendingGadgetDropsItsRequest() async throws {
        link.queue("status", GadgetFixtures.status())
        try await startRelay()
        try await finishRelayWork { central.fakeLink(other).onRelayWanted?(0x0081, true) }
        manager.forget(other)
        try await finishRelayWork { link.onDisconnect?(nil) }
        #expect(central.fakeLink(other).relayPSMs.isEmpty)
    }

    @Test func aLinkDropEndsTheRelay() async throws {
        link.queue("status", GadgetFixtures.status())
        try await startRelay()
        link.onDisconnect?(nil)
        #expect(link.relayChannel.closed)
        #expect(manager.entry(id)?.relayState == .idle)
        link.relayChannel = FakeRelayChannel()
        try await finishRelayWork { link.onRelayWanted?(0x0081, true) }
        #expect(link.relayPSMs == [0x0081, 0x0081])
        #expect(link.relayChannel.onBytes != nil)
    }

    @Test func forgetEndsTheRelayAndTheStandingConnection() async throws {
        link.queue("status", GadgetFixtures.status())
        try await startRelay()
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
        try await finishRelayWork { solo.fakeLink(id).onRelayWanted?(0x0081, true) }
        #expect(solo.fakeLink(id).relayPSMs.isEmpty)
        withExtendedLifetime(off) {}
    }

    @Test func keepAwakeFollowsTheRelay() async throws {
        link.queue("status", GadgetFixtures.status())
        try await startRelay()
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
        try await startRelay()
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
