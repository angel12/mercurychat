import Foundation
import GadgetCore
import Testing

@MainActor
@Suite("gadget provisioning")
struct GadgetProvisioningTests {
    let central = FakeCentral()
    let manager: GadgetManager
    let id = UUID()

    init() async throws {
        let store = GadgetStore(defaults: try #require(UserDefaults(suiteName: "GadgetProvisioningTests-\(UUID())")))
        manager = GadgetManager(central: central, store: store, sleep: { _ in })
        central.fakeLink(id).queue("status", GadgetFixtures.status(phase: "no_network", paired: false))
        _ = try await manager.pair(DiscoveredGadget(id: id, name: "Desk", rssi: -50))
    }

    var link: FakeLink { central.fakeLink(id) }

    @Test func joinWifiAddsJoinsAndWaitsForOnline() async throws {
        link.queue(#"wifi add "Home Net" "pa ss""#, .ok("wifi add"))
        link.queue(#"wifi join "Home Net""#, .ok("wifi join"))
        link.queue("status", GadgetFixtures.status(phase: "no_network", paired: true, network: false))
        link.queue("status", GadgetFixtures.status(phase: "online", paired: true))
        let outcome = try await manager.joinWifi(ssid: "Home Net", password: "pa ss", on: id)
        #expect(outcome == .online)
        #expect(link.sent.dropFirst().prefix(2) == [#"wifi add "Home Net" "pa ss""#, #"wifi join "Home Net""#][...])
    }

    @Test func joinWifiOnFreshGadgetReturnsNetworkUp() async throws {
        // A fresh gadget's default server is usually unreachable: Wi-Fi is up,
        // Hermes isn't, and the server step comes next.
        link.queue(#"wifi add "Home""#, .ok("wifi add"))
        link.queue(#"wifi join "Home""#, .ok("wifi join"))
        link.queue("status", GadgetFixtures.status(phase: "connecting", paired: false, network: true))
        #expect(try await manager.joinWifi(ssid: "Home", password: nil, on: id) == .networkUp)
        #expect(link.sent.filter { $0 == "status" }.count == 1 + 1)  // pair's status + one poll after the settle
    }

    @Test func setServerDoesNotStopAtNetworkUp() async throws {
        link.queue("set server wss://h.ts.net/gadget", .ok("server"))
        link.queue("status", GadgetFixtures.status(phase: "connecting", paired: false, network: true))
        link.queue("status", GadgetFixtures.status(phase: "online", paired: true))
        #expect(try await manager.setServer("wss://h.ts.net/gadget", on: id) == .online)
    }

    @Test func wifiRefusedAsLocalOnlyIsNoted() async throws {
        link.queue(#"wifi add "Home""#, .error("Wi-Fi configuration requires USB"))
        await #expect(throws: ConsoleError.localOnly("Wi-Fi configuration requires USB")) {
            try await manager.joinWifi(ssid: "Home", password: nil, on: id)
        }
        #expect(manager.entry(id)?.localOnly == ["wifi"])
        #expect(!link.sent.contains(#"wifi join "Home""#))
    }

    @Test func serverAndLinkRefusedAsLocalOnlyAreNoted() async throws {
        link.queue("set server ws://10.0.0.2:8765/gadget", .error("gateway configuration requires USB"))
        link.queue("set link phone", .error("gateway configuration requires USB"))
        await #expect(throws: ConsoleError.localOnly("gateway configuration requires USB")) {
            _ = try await manager.setServer("ws://10.0.0.2:8765/gadget", on: id)
        }
        await #expect(throws: ConsoleError.localOnly("gateway configuration requires USB")) {
            try await manager.apply("link", "phone", on: id)
        }
        #expect(manager.entry(id)?.localOnly == ["server", "link"])
    }

    @Test func otherRefusalsAreNotLocalOnly() async throws {
        link.queue("set link phone", .error("unknown key"))
        await #expect(throws: ConsoleError.device("unknown key")) { try await manager.apply("link", "phone", on: id) }
        #expect(manager.entry(id)?.localOnly.isEmpty == true)
    }

    @Test func failureCarriesFirmwareError() async throws {
        link.queue(#"wifi add "Home""#, .ok("wifi add"))
        link.queue(#"wifi join "Home""#, .ok("wifi join"))
        for _ in 0..<23 {
            link.queue("status", GadgetFixtures.status(phase: "no_network", paired: false, network: false, error: "radio fault"))
        }
        #expect(try await manager.joinWifi(ssid: "Home", password: nil, on: id) == .failed(phase: .noNetwork, reason: "radio fault"))
    }

    @Test func hermesReasonPrecedesFirmwareError() async throws {
        for _ in 0..<2 {
            link.queue("status", GadgetFixtures.status(
                phase: "handshake", paired: false, unpairedReason: "approval denied", error: "radio fault"))
        }
        #expect(try await manager.waitForApproval(id) == .failed(phase: .handshake, reason: "approval denied"))
    }

    @Test func joinWifiReportsApprovalCode() async throws {
        link.queue(#"wifi add "Home""#, .ok("wifi add"))
        link.queue(#"wifi join "Home""#, .ok("wifi join"))
        link.queue("status", GadgetFixtures.status(phase: "handshake", paired: false, pairingCode: "ABCD2345"))
        #expect(try await manager.joinWifi(ssid: "Home", password: nil, on: id) == .needsHermesApproval(code: "ABCD2345"))
    }

    @Test func joinWifiTimesOutWithLastPhase() async throws {
        link.queue(#"wifi add "Home""#, .ok("wifi add"))
        link.queue(#"wifi join "Home""#, .ok("wifi join"))
        for _ in 0..<23 { link.queue("status", GadgetFixtures.status(phase: "no_network", paired: false, network: false)) }
        let outcome = try await manager.joinWifi(ssid: "Home", password: nil, on: id)
        #expect(outcome == .failed(phase: .noNetwork, reason: nil))
        #expect(link.sent.filter { $0 == "status" }.count == 1 + 23)  // pair's status + 45 s / 2 s, rounded up
    }

    @Test(arguments: [false, true])
    func deadlineEndsAnOutstandingStatusRead(approval: Bool) async throws {
        try await checkOutstandingRead(cancel: false, approval: approval)
    }

    @Test func cancellationDoesNotWaitForBluetooth() async throws {
        try await checkOutstandingRead(cancel: true, approval: false)
    }

    private func checkOutstandingRead(cancel: Bool, approval: Bool) async throws {
        let gate = CallGate()
        let before = link.completedSends
        link.sendGate = gate
        link.queue("status", GadgetFixtures.status())
        // Approval settles before polling. Allow the full two-second settle
        // plus scheduling time before the real provisioning deadline.
        let timeout: Duration = cancel ? .seconds(45) : .seconds(5)
        let earliestDeadline = ContinuousClock.now + timeout
        var completedAt: ContinuousClock.Instant?
        let wait = Task {
            defer { completedAt = .now }
            return try await (approval
                ? manager.waitForApproval(id, timeout: timeout)
                : manager.waitForHermes(id, timeout: timeout))
        }
        let entered = await gate.entered.wait()
        let pendingAtEntry = completedAt == nil
        if cancel { wait.cancel() }
        // Release even if a regression makes the caller wait for Bluetooth.
        let returned = await eventually(within: cancel ? 3 : 8) { completedAt != nil }
        let stillBlocked = link.completedSends == before
        await gate.release()
        try #require(entered && pendingAtEntry)
        try #require(await eventually(within: 3) { self.link.completedSends == before + 1 })
        try #require(returned && stillBlocked)
        if cancel {
            await #expect(throws: CancellationError.self) { try await wait.value }
        } else {
            let finished = try #require(completedAt)
            #expect(finished >= earliestDeadline)
            #expect(try await wait.value == .failed(phase: .boot, reason: nil))
        }
        #expect(manager.entry(id)?.status?.phase == .noNetwork)
    }

    @Test func approvalWaitAdvancesToOnline() async throws {
        for _ in 0..<3 { link.queue("status", GadgetFixtures.status(phase: "handshake", paired: false, pairingCode: "ABCD2345")) }
        link.queue("status", GadgetFixtures.status(phase: "online", paired: true))
        #expect(try await manager.waitForApproval(id) == .online)
        #expect(link.sent.filter { $0 == "status" }.count == 1 + 4)  // pair's status + 4 polls
    }

    @Test func approvalWaitTimesOut() async throws {
        for _ in 0..<3 { link.queue("status", GadgetFixtures.status(phase: "handshake", paired: false, pairingCode: "ABCD2345")) }
        let outcome = try await manager.waitForApproval(id, timeout: .seconds(6))
        #expect(outcome == .failed(phase: .handshake, reason: nil))
    }

    @Test func waitSurvivesTransientTimeoutAndBusy() async throws {
        link.queue("set server wss://h.ts.net/gadget", .ok("server"))
        link.queue("status", error: .timeout)
        link.queue("status", .error("device busy"))
        link.queue("status", .error("device busy"))  // the retry inside send is busy too
        link.queue("status", GadgetFixtures.status(phase: "online", paired: true))
        #expect(try await manager.setServer("wss://h.ts.net/gadget", on: id) == .online)
    }

    @Test func authenticationFailureDuringWaitStillThrows() async {
        link.queue("set server wss://h.ts.net/gadget", .ok("server"))
        link.queue("status", error: .authenticationRequired)
        await #expect(throws: ConsoleError.authenticationRequired) {
            _ = try await manager.setServer("wss://h.ts.net/gadget", on: id)
        }
        #expect(manager.entry(id)?.connection == .needsRepair)
    }

    @Test func settlesBeforeFirstPollAfterAChange() async throws {
        enum Event: Equatable { case send(String), sleep(Duration) }
        @MainActor final class Log {
            var events: [Event] = []
            func record(_ event: Event) { events.append(event) }
        }
        let log = Log()
        let store = GadgetStore(defaults: try #require(UserDefaults(suiteName: "GadgetProvisioningTests-\(UUID())")))
        let m = GadgetManager(central: central, store: store, sleep: { await log.record(.sleep($0)) })
        let link = central.fakeLink(id)
        link.queue("status", GadgetFixtures.status(phase: "online", paired: true))
        _ = try await m.pair(DiscoveredGadget(id: id, name: "Desk", rssi: -50))
        link.queue("set server wss://h.ts.net/gadget", .ok("server"))
        link.queue("status", GadgetFixtures.status(phase: "online", paired: true))
        link.onSend = { log.record(.send($0)) }
        _ = try await m.setServer("wss://h.ts.net/gadget", on: id)
        #expect(log.events == [.send("set server wss://h.ts.net/gadget"), .sleep(.seconds(2)), .send("status")])
    }

    @Test func joinWifiSurfacesDeviceError() async {
        link.queue(#"wifi add "Home""#, .error("5 networks saved; forget one first"))
        await #expect(throws: ConsoleError.device("5 networks saved; forget one first")) {
            _ = try await manager.joinWifi(ssid: "Home", password: nil, on: id)
        }
    }

    @Test func emptySSIDIsRejectedLocally() async {
        await #expect(throws: GadgetInputError.emptySSID) { _ = try await manager.joinWifi(ssid: "  ", password: nil, on: id) }
        #expect(link.sent == ["status"])
    }

    @Test(arguments: ["ws://10.0.0.2:8765/gadget", "wss://host.tail1234.ts.net/gadget"])
    func validServers(_ url: String) throws { try GadgetManager.validateServer(url) }

    @Test(arguments: ["http://10.0.0.2:8765/gadget", "https://x/gadget", "ws://", "10.0.0.2:8765", "ws://a b/"])
    func invalidServers(_ url: String) {
        #expect(throws: GadgetInputError.invalidServer) { try GadgetManager.validateServer(url) }
    }

    @Test func setServerSetsAndWaits() async throws {
        link.queue("set server wss://h.ts.net/gadget", .ok("server"))
        link.queue("status", GadgetFixtures.status(phase: "online", paired: true))
        #expect(try await manager.setServer("wss://h.ts.net/gadget", on: id) == .online)
    }

    @Test func applyChecksRangesAndSets() async throws {
        await #expect(throws: GadgetInputError.outOfRange("volume")) { try await manager.apply("volume", "101", on: id) }
        await #expect(throws: GadgetInputError.outOfRange("brightness")) { try await manager.apply("brightness", "4", on: id) }
        link.queue("set volume 80", .ok("volume"))
        try await manager.apply("volume", "80", on: id)
        link.queue("set language xx", .error("language must be one of: en es de"))
        await #expect(throws: ConsoleError.device("language must be one of: en es de")) {
            try await manager.apply("language", "xx", on: id)
        }
    }

    @Test func readsSettingAndWifi() async throws {
        link.queue("get volume", .tagged(tag: "value", body: #"{"key":"volume","value":"60"}"#))
        #expect(try await manager.setting("volume", on: id) == "60")
        link.queue("wifi list", .tagged(tag: "wifi", body: #"{"networks":[{"ssid":"Home","tested":true,"open":false}],"max":5}"#))
        #expect(try await manager.wifiNetworks(on: id).networks.map(\.ssid) == ["Home"])
        link.queue(#"wifi forget "Home""#, .ok("wifi forget"))
        try await manager.forgetWifi("Home", on: id)
    }
}
