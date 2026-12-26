import Foundation
import Testing

@testable import GadgetCore

@MainActor
final class Harness {
    let channel = FakeRelayChannel()
    let opus = FakeOpus()
    var sockets: [FakeRelaySocket] = []
    var allowedURL = "ws://hermes.local:8765/gadget"
    var checks: [String] = []
    var clock = ContinuousClock.now
    var ended = 0
    var states: [RelaySession.State] = []
    var session: RelaySession!

    init(verify: (@MainActor (String) async -> Bool)? = nil) {
        session = RelaySession(
            channel: channel,
            verifyURL: { [unowned self] url in
                checks.append(url)
                if let verify { return await verify(url) }
                return url == allowedURL
            },
            makeSocket: { [unowned self] in
                let s = FakeRelaySocket()
                sockets.append(s)
                return s
            },
            makeDecoder: { [unowned self] in opus },
            now: { [unowned self] in clock })
        session.onEnded = { [unowned self] in ended += 1 }
        session.onStateChange = { [unowned self] in states.append($0) }
    }

    var socket: FakeRelaySocket? { sockets.last }

    func beginOpen(url: String) -> RelayWork {
        RelayWork {
            channel.deliver(.open, Data(#"{"url":"\#(url)","subprotocol":"hermes-gadget.v1"}"#.utf8))
        }
    }

    @discardableResult
    func open() async throws -> FakeRelaySocket {
        let count = sockets.count
        let work = beginOpen(url: allowedURL)
        try await waitForRelay { work.finished }
        try #require(sockets.count == count + 1)
        let socket = try #require(sockets.last)
        try #require(socket.opened != nil)
        return socket
    }

    @discardableResult
    func openFully() async throws -> FakeRelaySocket {
        let socket = try await open()
        let opened = try #require(socket.onOpen)
        opened()
        try #require(session.state == .open)
        return socket
    }

    func frames(_ type: RelayFrameType) -> [Data] { channel.frames.filter { $0.type == type }.map(\.payload) }

    func closes() -> [RelayClose] { frames(.closed).compactMap { try? JSONDecoder().decode(RelayClose.self, from: $0) } }
}

@MainActor
private func waitForRelay(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(2))
    }
    try #require(condition())
}

@MainActor
private final class URLCheck {
    private var continuation: CheckedContinuation<Bool, Never>?
    private var released = false
    var entered: Bool { continuation != nil }

    func verify() async -> Bool {
        guard !released else { return true }
        return await withCheckedContinuation { continuation = $0 }
    }

    func finish() {
        released = true
        continuation?.resume(returning: true)
        continuation = nil
    }
}

@MainActor
@Suite("relay session")
struct RelaySessionTests {
    @Test func checksTheURLThenOpensTheSocketThenSaysOpened() async throws {
        let h = Harness()
        try await h.open()
        #expect(h.checks == [h.allowedURL])
        let socket = try #require(h.socket)
        #expect(socket.opened?.url.absoluteString == h.allowedURL)
        #expect(socket.opened?.subprotocol == "hermes-gadget.v1")
        #expect(h.session.state == .connecting)
        #expect(h.channel.frames.isEmpty)  // no `opened` before the WebSocket is open
        socket.onOpen?()
        #expect(h.channel.frames.map(\.type) == [.opened])
        #expect(h.session.state == .open)
        #expect(h.states == [.checking, .connecting, .open])
    }

    @Test func channelFailureDuringOpenedCannotReviveTheSession() async throws {
        let h = Harness()
        let socket = try await h.open()
        let opened = try #require(socket.onOpen)
        h.channel.closeDuringWrite = true
        opened()
        #expect(h.channel.frames.map(\.type) == [.opened])
        #expect(h.states == [.checking, .connecting, .idle])
        #expect(h.session.state == .idle)
        #expect(h.session.openedAt == nil)
        #expect(socket.closed)
        #expect(h.ended == 1)
    }

    @Test func refusesAnotherURL() async throws {
        let h = Harness()
        let work = h.beginOpen(url: "ws://elsewhere:8765/gadget")
        try await waitForRelay { work.finished }
        #expect(h.sockets.isEmpty)
        #expect(h.closes() == [RelayClose(reason: "url", detail: "not this gadget's Hermes address")])
        #expect(h.session.state == .idle)
        #expect(h.session.lastError == "url: not this gadget's Hermes address")
    }

    @Test func refusesABadOpen() {
        let h = Harness()
        h.channel.deliver(.open, Data("nope".utf8))
        #expect(h.checks.isEmpty && h.sockets.isEmpty)
        #expect(h.closes().map(\.reason) == ["decode"])
    }

    @Test func passesFramesBothWaysOnlyOnceOpen() async throws {
        let h = Harness()
        let socket = try await h.open()
        h.channel.deliver(.text, Data("early".utf8))  // the socket isn't open yet: dropped
        socket.onOpen?()
        h.channel.deliver(.text, Data("hello".utf8))
        h.channel.deliver(.binary, Data([1, 2, 3]))
        #expect(socket.texts == ["hello"])
        #expect(socket.binaries == [Data([1, 2, 3])])
        socket.onText?("reply")
        socket.onBinary?(Data([9]))
        #expect(h.frames(.text) == [Data("reply".utf8)])
        #expect(h.frames(.binary) == [Data([9])])
    }

    @Test func decodesMicOpusKeepingTheHeader() async throws {
        let h = Harness()
        try await h.openFully()
        h.opus.result = [1, -2, 0x1234]
        h.channel.deliver(.micOpus, Data([0x01, 0x07, 0x2A, 0x00, 0xAA, 0xBB]))
        #expect(h.opus.packets == [Data([0xAA, 0xBB])])
        let socket = try #require(h.socket)
        #expect(socket.binaries == [Data([0x01, 0x07, 0x2A, 0x00, 0x01, 0x00, 0xFE, 0xFF, 0x34, 0x12])])
    }

    @Test func dropsUndecodableFramesThenClosesAfterElevenInARow() async throws {
        let h = Harness()
        let socket = try await h.openFully()
        let bad = Data([0x01, 0x00, 0x00, 0x00, 0xFF])
        h.opus.result = nil
        for _ in 0..<10 { h.channel.deliver(.micOpus, bad) }
        #expect(h.session.state == .open)
        #expect(socket.binaries.isEmpty)
        #expect(h.session.droppedMicFrames == 10)
        h.opus.result = [5]  // one good frame resets the run
        h.channel.deliver(.micOpus, bad)
        h.opus.result = nil
        for _ in 0..<10 { h.channel.deliver(.micOpus, bad) }
        #expect(h.session.state == .open)
        h.channel.deliver(.micOpus, bad)  // the 11th in a row
        #expect(h.closes().last == RelayClose(reason: "decode", detail: "Opus packets don't decode"))
        #expect(h.session.state == .idle)
        #expect(socket.closed)
    }

    @Test func answersPings() async throws {
        let h = Harness()
        try await h.openFully()
        h.channel.deliver(.ping, Data([1, 2, 3, 4]))
        #expect(h.frames(.pong) == [Data([1, 2, 3, 4])])
    }

    @Test func pingsEveryTenSecondsAndTimesOut() async throws {
        let h = Harness()
        try await h.openFully()
        let t0 = h.clock
        h.session.tick(now: t0 + .seconds(9))
        #expect(h.frames(.ping).isEmpty)
        h.session.tick(now: t0 + .seconds(10))
        h.session.tick(now: t0 + .seconds(20))
        h.session.tick(now: t0 + .seconds(30))
        #expect(h.frames(.ping) == [Data([0, 0, 0, 0]), Data([1, 0, 0, 0]), Data([2, 0, 0, 0])])
        h.session.tick(now: t0 + .seconds(40))  // the 4th falls due with 3 unanswered
        #expect(h.closes() == [RelayClose(reason: "timeout", detail: "no pong")])
        #expect(h.session.state == .idle)
    }

    @Test func aPongKeepsTheSessionAlive() async throws {
        let h = Harness()
        try await h.openFully()
        let t0 = h.clock
        for s in [10, 20, 30] { h.session.tick(now: t0 + .seconds(s)) }
        h.channel.deliver(.pong, Data([2, 0, 0, 0]))
        h.session.tick(now: t0 + .seconds(40))
        #expect(h.frames(.ping).count == 4)
        #expect(h.closes().isEmpty)
    }

    @Test func doesNotPingBetweenSessions() {
        let h = Harness()
        h.session.tick(now: h.clock + .seconds(60))
        #expect(h.channel.frames.isEmpty)
    }

    @Test func gadgetCloseEndsTheSessionWithoutReply() async throws {
        let h = Harness()
        try await h.openFully()
        h.channel.deliver(.closed, Data(#"{"reason":"peer","detail":"device closed"}"#.utf8))
        #expect(try #require(h.socket).closed)
        #expect(h.session.state == .idle)
        #expect(h.session.lastError == "peer: device closed")
        #expect(h.closes().isEmpty)
        #expect(h.ended == 0)  // the channel stays for the next session
    }

    @Test func socketCloseTellsTheGadget() async throws {
        let h = Harness()
        try await h.openFully()
        try #require(h.socket).onClose?("Hermes closed the connection (1000)")
        #expect(h.closes() == [RelayClose(reason: "ws", detail: "Hermes closed the connection (1000)")])
        #expect(h.session.state == .idle)
    }

    @Test func channelLossEndsEverything() async throws {
        let h = Harness()
        try await h.openFully()
        h.channel.onClosed?()
        #expect(try #require(h.socket).closed)
        #expect(h.ended == 1)
        #expect(h.session.state == .idle)
        #expect(h.session.lastError == "peer: channel closed")
    }

    @Test func aBrokenStreamClosesTheChannel() async throws {
        let h = Harness()
        try await h.openFully()
        h.channel.onBytes?(Data([0x09, 0x00, 0x00, 0x00]))
        #expect(h.closes().last?.reason == "decode")
        #expect(h.channel.closed)
        #expect(h.ended == 1)
    }

    @Test func aNewOpenReplacesTheSession() async throws {
        let h = Harness()
        let first = try await h.openFully()
        try await h.open()
        #expect(h.sockets.count == 2)
        #expect(first.closed)
        #expect(first.onText == nil)  // the old socket can't reach the new session
        #expect(h.checks.count == 2)
    }

    @Test func ignoresAURLCheckThatFinishesAfterTheSessionEnded() async throws {
        let check = URLCheck()
        defer { check.finish() }
        let h = Harness { _ in await check.verify() }
        let work = h.beginOpen(url: h.allowedURL)
        try await waitForRelay { check.entered }
        h.channel.deliver(.closed, Data(#"{"reason":"peer","detail":"gave up"}"#.utf8))
        check.finish()
        try await waitForRelay { work.finished }
        #expect(h.sockets.isEmpty)
        #expect(h.session.state == .idle)
    }

    @Test func onlyTheCurrentURLCheckCanOpenASocket() async throws {
        let first = URLCheck()
        let second = URLCheck()
        defer {
            first.finish()
            second.finish()
        }
        let a = "ws://first.local/gadget"
        let b = "ws://second.local/gadget"
        let h = Harness { url in await (url == a ? first : second).verify() }
        let old = h.beginOpen(url: a)
        try await waitForRelay { first.entered }
        let current = h.beginOpen(url: b)
        try await waitForRelay { second.entered }
        first.finish()
        try await waitForRelay { old.finished }
        #expect(h.checks == [a, b])
        #expect(h.session.state == .checking)
        #expect(h.sockets.isEmpty)
        #expect(!current.finished)
        second.finish()
        try await waitForRelay { current.finished }
        #expect(h.sockets.map { $0.opened?.url.absoluteString } == [b])
        #expect(h.session.state == .connecting)
    }

    @Test func anOversizeMessageEndsTheSession() async throws {
        let h = Harness()
        try await h.openFully()
        try #require(h.socket).onBinary?(Data(count: RelayFrame.maxPayload + 1))
        #expect(h.closes().last == RelayClose(reason: "ws", detail: "message over 64 KiB"))
        #expect(h.session.state == .idle)
    }

    @Test func aFullChannelIsDropped() async throws {
        let h = Harness()
        try await h.openFully()
        h.channel.accepts = false
        try #require(h.socket).onText?("x")
        #expect(h.channel.closed)
        #expect(h.ended == 1)
        #expect(h.session.lastError == "peer: the Bluetooth channel can't keep up")
    }

    @Test(arguments: [true, false])
    func aBlockedPongOrGoodbyeEndsTheChannelOnce(pong: Bool) async throws {
        let h = Harness()
        let socket = try await h.openFully()
        h.channel.accepts = false
        if pong { h.channel.deliver(.ping, Data([1, 2, 3, 4])) }
        else { h.session.closeChannel() }
        #expect(socket.closed)
        #expect(h.closes().isEmpty)
        #expect(h.channel.closed)
        #expect(h.ended == 1)
    }

    @Test func closeChannelSaysGoodbye() async throws {
        let h = Harness()
        try await h.openFully()
        h.session.closeChannel()
        #expect(h.closes() == [RelayClose(reason: "peer", detail: "phone closed the relay")])
        #expect(h.channel.closed)
        #expect(try #require(h.socket).closed)
        #expect(h.ended == 1)
    }

    @Test func aSessionWhoseOpenedCantBeSentStaysClosed() async throws {
        let h = Harness()
        try await h.open()
        h.channel.accepts = false
        let opened = try #require(h.socket?.onOpen)
        opened()
        #expect(h.session.state == .idle)
        #expect(h.ended == 1)
        #expect(!h.states.contains(.open))
    }

    // MARK: Urgent frames and discarding

    @Test func onlyPingsAndPongsAreUrgent() async throws {
        let h = Harness()
        try await h.openFully()
        h.channel.deliver(.ping, Data([1, 2, 3, 4]))
        h.session.tick(now: h.clock + .seconds(10))
        let socket = try #require(h.socket)
        socket.onText?("hi")
        socket.onBinary?(Data([1]))
        socket.onClose?("bye")
        let writes = h.channel.log.filter { $0 != .discard }
        #expect(writes == [
            .write(.opened, urgent: false),
            .write(.pong, urgent: true),
            .write(.ping, urgent: true),
            .write(.text, urgent: false),
            .write(.binary, urgent: false),
            .write(.closed, urgent: false),
        ])
    }

    @Test func theGadgetEndingASessionDiscardsItsQueuedFrames() async throws {
        let h = Harness()
        try await h.openFully()
        let before = h.channel.log.count
        h.channel.deliver(.closed, Data(#"{"reason":"peer","detail":"device closed"}"#.utf8))
        #expect(Array(h.channel.log[before...]) == [.discard])
    }

    @Test func thePhoneClosingDiscardsBeforeSayingClosed() async throws {
        let h = Harness()
        try await h.openFully()
        let before = h.channel.log.count
        try #require(h.socket).onClose?("Hermes closed the connection (1000)")
        #expect(Array(h.channel.log[before...]) == [.discard, .write(.closed, urgent: false)])
    }

    @Test func aNewOpenDiscardsTheOldSessionsFramesFirst() async throws {
        let h = Harness()
        try await h.openFully()
        let before = h.channel.log.count
        try await h.open()
        let opened = try #require(h.socket?.onOpen)
        opened()
        #expect(Array(h.channel.log[before...]) == [.discard, .write(.opened, urgent: false)])
    }
}
