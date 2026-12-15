import Foundation
import GadgetCore
import Testing

@MainActor
@Suite("gadget manager")
struct GadgetManagerTests {
    let central = FakeCentral()
    let store: GadgetStore
    let manager: GadgetManager

    init() throws {
        store = GadgetStore(defaults: try #require(UserDefaults(suiteName: "GadgetManagerTests-\(UUID())")))
        manager = GadgetManager(central: central, store: store, sleep: { _ in })
    }

    @Test func scanningCollectsDiscoveries() {
        manager.startScanning()
        #expect(central.scanning)
        let found = DiscoveredGadget(id: UUID(), name: "Desk", rssi: -50)
        central.onDiscover?(found)
        central.onDiscover?(DiscoveredGadget(id: found.id, name: "Desk", rssi: -40))  // same device again
        #expect(manager.discovered.count == 1 && manager.discovered[0].rssi == -40)
        manager.stopScanning()
        #expect(!central.scanning)
    }

    @Test func pairRegistersAndPersists() async throws {
        let found = DiscoveredGadget(id: UUID(), name: "Desk", rssi: -50)
        central.fakeLink(found.id).queue("status", GadgetFixtures.status())
        let id = try await manager.pair(found)
        #expect(id == found.id)
        #expect(manager.gadgets.count == 1)
        #expect(manager.entry(id)?.connection == .connected)
        #expect(manager.entry(id)?.status?.deviceID == "hg-1")
        #expect(store.load() == [KnownGadget(peripheralID: found.id, deviceID: "hg-1", name: "Desk")])
    }

    @Test func repairingSameDeviceReplacesEntry() async throws {
        let first = DiscoveredGadget(id: UUID(), name: "Desk", rssi: -50)
        central.fakeLink(first.id).queue("status", GadgetFixtures.status())
        _ = try await manager.pair(first)
        // iOS hands out a new peripheral id after the bond is forgotten and re-made.
        let second = DiscoveredGadget(id: UUID(), name: "Desk", rssi: -50)
        central.fakeLink(second.id).queue("status", GadgetFixtures.status(name: "Desk 2"))
        _ = try await manager.pair(second)
        #expect(manager.gadgets.map(\.id) == [second.id])
        #expect(store.load().map(\.name) == ["Desk 2"])
    }

    @Test func pairFailsWithAuthenticationMarksNothing() async {
        let found = DiscoveredGadget(id: UUID(), name: "Desk", rssi: -50)
        central.fakeLink(found.id).queue("status", error: .authenticationRequired)
        await #expect(throws: ConsoleError.authenticationRequired) { _ = try await manager.pair(found) }
        #expect(manager.gadgets.isEmpty)
    }

    @Test func sendRetriesOnceWhenBusy() async throws {
        let id = try await pairedGadget()
        let link = central.fakeLink(id)
        link.queue("get volume", .error("device busy"))
        link.queue("get volume", .tagged(tag: "value", body: #"{"key":"volume","value":"80"}"#))
        let reply = try await manager.send(try .get("volume"), to: id)
        #expect(reply == .tagged(tag: "value", body: #"{"key":"volume","value":"80"}"#))
        #expect(link.sent.filter { $0 == "get volume" }.count == 2)
    }

    @Test func sendGivesUpAfterSecondBusy() async throws {
        let id = try await pairedGadget()
        let link = central.fakeLink(id)
        link.queue("get volume", .error("device busy"))
        link.queue("get volume", .error("device busy"))
        #expect(try await manager.send(try .get("volume"), to: id) == .error("device busy"))
    }

    @Test func sendWithoutBusyRetrySendsOnce() async throws {
        let id = try await pairedGadget()
        let link = central.fakeLink(id)
        // The firmware still runs a line it called busy, so the console must not resend it.
        link.queue("wifi forget \"Home\"", .error("device busy"))
        link.queue("wifi forget \"Home\"", .ok("wifi forget"))
        let reply = try await manager.send(try .wifiForget(ssid: "Home"), to: id, retryOnBusy: false)
        #expect(reply == .error("device busy"))
        #expect(link.sent.filter { $0 == "wifi forget \"Home\"" }.count == 1)
    }

    @Test func authenticationErrorMarksNeedsRepair() async throws {
        let id = try await pairedGadget()
        central.fakeLink(id).queue("status", error: .authenticationRequired)
        await #expect(throws: ConsoleError.authenticationRequired) { try await manager.refreshStatus(id) }
        #expect(manager.entry(id)?.connection == .needsRepair)
    }

    @Test func disconnectUpdatesState() async throws {
        let id = try await pairedGadget()
        central.fakeLink(id).onDisconnect?(.disconnected)
        #expect(manager.entry(id)?.connection == .disconnected)
    }

    @Test func authenticationDisconnectMarksNeedsRepair() async throws {
        let id = try await pairedGadget()
        central.fakeLink(id).onDisconnect?(.authenticationRequired)
        #expect(manager.entry(id)?.connection == .needsRepair)
    }

    @Test func laterDisconnectKeepsNeedsRepair() async throws {
        let id = try await pairedGadget()
        central.fakeLink(id).queue("status", error: .authenticationRequired)
        await #expect(throws: ConsoleError.authenticationRequired) { try await manager.refreshStatus(id) }
        central.fakeLink(id).onDisconnect?(.disconnected)
        central.fakeLink(id).onDisconnect?(nil)
        #expect(manager.entry(id)?.connection == .needsRepair)
    }

    @Test func connectLoadsKnownGadgetAndStatus() async throws {
        let known = KnownGadget(peripheralID: UUID(), deviceID: "hg-9", name: "Shelf")
        store.save([known])
        let m = GadgetManager(central: central, store: store, sleep: { _ in })
        #expect(m.gadgets.map(\.id) == [known.id] && m.entry(known.id)?.connection == .disconnected)
        central.fakeLink(known.id).queue("status", GadgetFixtures.status(deviceID: "hg-9", name: "Shelf"))
        await m.connect(known.id)
        #expect(m.entry(known.id)?.connection == .connected)
        #expect(m.entry(known.id)?.status?.name == "Shelf")
    }

    @Test func connectTimeoutFailsAsNotInRange() async throws {
        let known = KnownGadget(peripheralID: UUID(), deviceID: "hg-9", name: "Shelf")
        store.save([known])
        let m = GadgetManager(central: central, store: store, sleep: { _ in })
        central.fakeLink(known.id).connectError = .timeout
        await m.connect(known.id)
        #expect(m.entry(known.id)?.connection == .failed("Not in range"))
    }

    @Test func failedConnectKeepsNeedsRepair() async throws {
        let id = try await pairedGadget()
        central.fakeLink(id).onDisconnect?(.authenticationRequired)
        central.fakeLink(id).connectError = .disconnected
        await manager.connect(id)
        #expect(manager.entry(id)?.connection == .needsRepair)
    }

    @Test func emptyStoreDoesNotActivateBluetooth() {
        #expect(!central.activated)
    }

    @Test func savedGadgetActivatesBluetoothAtLaunch() throws {
        let known = KnownGadget(peripheralID: UUID(), deviceID: "hg-9", name: "Shelf")
        store.save([known])
        let fresh = FakeCentral()
        _ = GadgetManager(central: fresh, store: store, sleep: { _ in })
        #expect(fresh.activated)
    }

    @Test func activateBluetoothBringsUpTheRadio() {
        manager.activateBluetooth()
        #expect(central.activated)
    }

    @Test func forgetRemovesAndDisconnects() async throws {
        let id = try await pairedGadget()
        manager.forget(id)
        #expect(manager.gadgets.isEmpty && store.load().isEmpty)
        #expect(!central.fakeLink(id).isConnected)
    }

    @Test func centralStateIsMirrored() {
        central.onStateChange?(.unauthorized)
        #expect(manager.centralState == .unauthorized)
    }

    @Test func writeIsNotResentWhenBusy() async throws {
        let id = try await pairedGadget()
        let link = central.fakeLink(id)
        // A busy write may still run on the gadget, so it isn't sent twice.
        link.queue("set volume 80", .error("device busy"))
        link.queue("set volume 80", .ok("volume"))
        #expect(try await manager.send(try .set("volume", "80"), to: id) == .error("device busy"))
        #expect(link.sent.filter { $0 == "set volume 80" }.count == 1)
    }

    @Test func repairingDisconnectsTheOldPeripheral() async throws {
        let first = try await pairedGadget()
        #expect(central.fakeLink(first).isConnected)
        let second = DiscoveredGadget(id: UUID(), name: "Desk", rssi: -50)
        central.fakeLink(second.id).queue("status", GadgetFixtures.status())
        _ = try await manager.pair(second)
        #expect(!central.fakeLink(first).isConnected)
        #expect(central.fakeLink(second.id).isConnected)
    }

    @Test func connectWithBluetoothOffFailsAtOnce() async throws {
        let known = KnownGadget(peripheralID: UUID(), deviceID: "hg-9", name: "Shelf")
        store.save([known])
        let m = GadgetManager(central: central, store: store, sleep: { _ in })
        central.onStateChange?(.poweredOff)
        await m.connect(known.id)
        #expect(m.entry(known.id)?.connection == .failed("Bluetooth is off"))
        #expect(!central.fakeLink(known.id).isConnected)
    }

    @Test func undecodableStatusLeavesTheLinkConnected() async throws {
        let known = KnownGadget(peripheralID: UUID(), deviceID: "hg-9", name: "Shelf")
        store.save([known])
        let m = GadgetManager(central: central, store: store, sleep: { _ in })
        central.fakeLink(known.id).queue("status", .tagged(tag: "status", body: "{}"))
        await m.connect(known.id)
        #expect(m.entry(known.id)?.connection == .connected)
    }

    @Test func renameFromStatusIsSaved() async throws {
        let id = try await pairedGadget()
        central.fakeLink(id).queue("status", GadgetFixtures.status(name: "Kitchen"))
        try await manager.refreshStatus(id)
        #expect(store.load().map(\.name) == ["Kitchen"])
    }

    private func pairedGadget() async throws -> UUID {
        let found = DiscoveredGadget(id: UUID(), name: "Desk", rssi: -50)
        central.fakeLink(found.id).queue("status", GadgetFixtures.status())
        return try await manager.pair(found)
    }
}
