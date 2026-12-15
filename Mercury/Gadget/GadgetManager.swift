import Foundation
import GadgetCore
import Observation

/// Hermes Gadgets this phone talks to over Bluetooth: scanning, pairing, the
/// console, and (Task 6) provisioning. Platform-free: the radio is behind
/// `GadgetCentral`, so this compiles and tests on macOS.
@MainActor
@Observable
final class GadgetManager {
    enum Connection: Equatable {
        case disconnected, connecting, connected
        /// The gadget no longer accepts this phone's bond: forget it in iOS
        /// Settings › Bluetooth and pair again.
        case needsRepair
        case failed(String)
    }

    struct Entry: Identifiable, Equatable {
        var known: KnownGadget
        var connection: Connection = .disconnected
        var status: GadgetStatus?
        var id: UUID { known.peripheralID }
    }

    private(set) var centralState: CentralState
    private(set) var discovered: [DiscoveredGadget] = []
    private(set) var gadgets: [Entry]

    private let central: any GadgetCentral
    private let store: GadgetStore
    let sleep: @Sendable (Duration) async throws -> Void

    init(
        central: any GadgetCentral, store: GadgetStore,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.central = central
        self.store = store
        self.sleep = sleep
        centralState = central.state
        gadgets = store.load().map { Entry(known: $0) }
        central.onStateChange = { [weak self] in self?.centralState = $0 }
        central.onDiscover = { [weak self] found in self?.noteDiscovered(found) }
        // Bluetooth comes up at launch only for someone who already has a
        // gadget; everyone else is asked when they open Gadgets.
        if !gadgets.isEmpty { central.activate() }
        for entry in gadgets { observe(central.link(for: entry.id)) }
    }

    /// Brings up Bluetooth (and, the first time on iOS, asks for permission)
    /// so `centralState` reflects the radio. Called when Gadgets opens.
    func activateBluetooth() { central.activate() }

    func entry(_ id: UUID) -> Entry? { gadgets.first { $0.id == id } }

    // MARK: Scanning

    func startScanning() {
        discovered = []
        central.startScan()
    }

    func stopScanning() { central.stopScan() }

    private func noteDiscovered(_ found: DiscoveredGadget) {
        if let i = discovered.firstIndex(where: { $0.id == found.id }) {
            discovered[i] = found
        } else {
            discovered.append(found)
        }
    }

    // MARK: Pairing and connection

    /// Connects to a gadget found by scanning. The first console write triggers
    /// iOS's passkey sheet; on success the gadget is remembered.
    func pair(_ found: DiscoveredGadget) async throws -> UUID {
        stopScanning()
        let link = central.link(for: found.id)
        observe(link)
        try await link.connect()
        let status: GadgetStatus
        do {
            status = try await link.send(.status).decode(GadgetStatus.self, tag: "status")
        } catch {
            link.disconnect()
            throw error
        }
        let known = KnownGadget(
            peripheralID: found.id, deviceID: status.deviceID, name: status.name.isEmpty ? found.name : status.name)
        // A re-paired gadget comes back under a new peripheral id: replace it,
        // dropping the old peripheral's link too.
        for old in gadgets where old.known.deviceID == status.deviceID && old.id != found.id {
            central.link(for: old.id).disconnect()
        }
        gadgets.removeAll { $0.known.deviceID == status.deviceID || $0.id == found.id }
        gadgets.append(Entry(known: known, connection: .connected, status: status))
        persist()
        return found.id
    }

    func connect(_ id: UUID) async {
        guard let before = entry(id)?.connection else { return }
        // Say why at once: CoreBluetooth ignores a connect while the radio is
        // down, which would otherwise look like a gadget out of range.
        if let problem = Self.radioProblem(centralState) {
            update(id) { if $0.connection != .needsRepair { $0.connection = .failed(problem) } }
            return
        }
        update(id) { $0.connection = .connecting }
        let link = central.link(for: id)
        do {
            try await link.connect()
            update(id) { $0.connection = .connected }
            try await refreshStatus(id)
        } catch let error as ConsoleError {
            mark(id, error)
            update(id) {
                // A failed attempt says nothing new about the bond: keep the repair prompt.
                if before == .needsRepair, error != .authenticationRequired, $0.connection != .connected {
                    $0.connection = .needsRepair
                } else if $0.connection == .connecting {
                    $0.connection = error == .timeout ? .failed("Not in range") : .disconnected
                }
            }
        } catch {
            // Links throw only ConsoleError, so this is a status reply that
            // didn't decode: the link itself is up, so leave it connected.
            update(id) { if $0.connection == .connecting { $0.connection = .failed(error.localizedDescription) } }
        }
    }

    /// Why no gadget can connect right now, or nil if the radio is usable
    /// (or not known yet).
    static func radioProblem(_ state: CentralState) -> String? {
        switch state {
        case .poweredOff: "Bluetooth is off"
        case .unauthorized: "Bluetooth isn't allowed"
        case .unsupported: "Bluetooth LE isn't supported"
        case .poweredOn, .unknown: nil
        }
    }

    func forget(_ id: UUID) {
        central.link(for: id).disconnect()
        gadgets.removeAll { $0.id == id }
        persist()
    }

    // MARK: Console

    /// Sends one line, retrying once when the gadget says it's busy. The
    /// firmware may still run a line it called busy (it timed out waiting, not
    /// refused it), so by default only read-only lines are resent; a write
    /// returns the busy reply. Pass `retryOnBusy: false` to never resend (the console).
    func send(_ command: ConsoleCommand, to id: UUID, retryOnBusy: Bool? = nil) async throws -> ConsoleReply {
        let link = central.link(for: id)
        do {
            let reply = try await link.send(command)
            guard reply.isBusy, retryOnBusy ?? command.isReadOnly else { return reply }
            return try await link.send(command)
        } catch let error as ConsoleError {
            mark(id, error)
            throw error
        }
    }

    @discardableResult
    func refreshStatus(_ id: UUID) async throws -> GadgetStatus {
        let status = try await send(.status, to: id).decode(GadgetStatus.self, tag: "status")
        let renamed = !status.name.isEmpty && entry(id)?.known.name != status.name
        update(id) {
            $0.status = status
            $0.connection = .connected
            if renamed { $0.known.name = status.name }
        }
        // Polled every 2 s while provisioning: save only what changed.
        if renamed { persist() }
        return status
    }

    // MARK: Helpers

    private func observe(_ link: any GadgetLinking) {
        let id = link.id
        link.onDisconnect = { [weak self] error in
            guard let self else { return }
            if error == .authenticationRequired { self.mark(id, .authenticationRequired) }
            else { self.update(id) { if $0.connection != .needsRepair { $0.connection = .disconnected } } }
        }
    }

    private func mark(_ id: UUID, _ error: ConsoleError) {
        switch error {
        case .authenticationRequired: update(id) { $0.connection = .needsRepair }
        // A drop after an authentication failure must not hide the repair prompt.
        case .disconnected, .notConnected:
            update(id) { if $0.connection != .needsRepair { $0.connection = .disconnected } }
        default: break  // a failed command leaves the link as it was
        }
    }

    private func update(_ id: UUID, _ change: (inout Entry) -> Void) {
        guard let i = gadgets.firstIndex(where: { $0.id == id }) else { return }
        change(&gadgets[i])
    }

    private func persist() { store.save(gadgets.map(\.known)) }
}

// MARK: - Provisioning

enum ProvisionOutcome: Equatable {
    case online
    /// Hermes saw the gadget but hasn't approved it: run
    /// `hermes pairing approve gadget <code>` on the Hermes computer.
    case needsHermesApproval(code: String)
    /// The gadget joined Wi-Fi but isn't with Hermes yet: a fresh gadget's
    /// default server is usually unreachable, so set the address next.
    case networkUp
    case failed(phase: GadgetStatus.Phase, reason: String?)
}

enum GadgetInputError: Error, Equatable {
    case invalidServer
    case emptySSID
    case outOfRange(String)
}

extension GadgetManager {
    static let pollInterval: Duration = .seconds(2)
    static let provisionTimeout: Duration = .seconds(45)
    static let approvalTimeout: Duration = .seconds(300)

    /// Inclusive integer ranges the firmware clamps to; checked here so the
    /// user sees why instead of a silently clamped value.
    static let ranges: [String: ClosedRange<Int>] = [
        "volume": 0...100, "brightness": 5...100, "screen_timeout": 0...3600,
    ]

    func joinWifi(ssid: String, password: String?, on id: UUID) async throws -> ProvisionOutcome {
        guard !ssid.trimmingCharacters(in: .whitespaces).isEmpty else { throw GadgetInputError.emptySSID }
        try await send(.wifiAdd(ssid: ssid, password: password), to: id).requireOK()
        try await send(.wifiJoin(ssid: ssid), to: id).requireOK()
        return try await waitForHermes(id, timeout: Self.provisionTimeout, settleFirst: true, untilNetwork: true)
    }

    func setServer(_ url: String, on id: UUID) async throws -> ProvisionOutcome {
        try Self.validateServer(url)
        try await send(.set("server", url), to: id).requireOK()
        return try await waitForHermes(id, timeout: Self.provisionTimeout, settleFirst: true)
    }

    /// Polls `status` until the gadget is online and paired with Hermes, Hermes
    /// shows an approval code, or `timeout` passes. A timed-out or busy poll is
    /// a missed poll, not a failure: the gadget is slow while it joins or
    /// reconnects. `settleFirst` waits one interval before the first poll so a
    /// gadget that was already online can't report its old state as the result.
    /// `untilNetwork` also stops with `.networkUp` once the gadget has Wi-Fi.
    func waitForHermes(
        _ id: UUID, timeout: Duration, settleFirst: Bool = false, untilNetwork: Bool = false
    ) async throws -> ProvisionOutcome {
        let polls = Int((timeout / Self.pollInterval).rounded(.up))
        var last: GadgetStatus?
        for poll in 0..<polls {
            if poll > 0 || settleFirst { try await sleep(Self.pollInterval) }
            let status: GadgetStatus
            do {
                status = try await refreshStatus(id)
            } catch let error as ConsoleError where Self.isTransient(error) {
                continue
            }
            last = status
            if status.phase == .online && status.paired { return .online }
            if let code = status.pairingCode { return .needsHermesApproval(code: code) }
            if untilNetwork && status.network { return .networkUp }
        }
        return Self.failure(last)
    }

    /// Waits for Hermes approval of a gadget that shows a pairing code: polls
    /// until it is online and paired. Fails if the code disappears without
    /// that (two polls in a row) or on `timeout`. Transient poll errors count
    /// as missed polls, as in `waitForHermes`.
    func waitForApproval(_ id: UUID, timeout: Duration = GadgetManager.approvalTimeout) async throws -> ProvisionOutcome {
        let polls = Int((timeout / Self.pollInterval).rounded(.up))
        var last: GadgetStatus?
        var codeGone = 0
        for _ in 0..<polls {
            try await sleep(Self.pollInterval)
            let status: GadgetStatus
            do {
                status = try await refreshStatus(id)
            } catch let error as ConsoleError where Self.isTransient(error) {
                continue
            }
            last = status
            if status.phase == .online && status.paired { return .online }
            codeGone = status.pairingCode == nil ? codeGone + 1 : 0
            if codeGone >= 2 { break }
        }
        return Self.failure(last)
    }

    /// Hermes's reason if it gave one, else the firmware's own error.
    private static func failure(_ last: GadgetStatus?) -> ProvisionOutcome {
        .failed(phase: last?.phase ?? .boot, reason: last?.unpairedReason ?? last?.error)
    }

    private static func isTransient(_ error: ConsoleError) -> Bool {
        switch error {
        case .timeout, .unexpectedReply: true
        case .device(let message): ConsoleReply.error(message).isBusy
        default: false
        }
    }

    func apply(_ key: String, _ value: String, on id: UUID) async throws {
        if let range = Self.ranges[key] {
            guard let n = Int(value), range.contains(n) else { throw GadgetInputError.outOfRange(key) }
        }
        try await send(.set(key, value), to: id).requireOK()
    }

    func setting(_ key: String, on id: UUID) async throws -> String {
        try await send(.get(key), to: id).decode(SettingValue.self, tag: "value").value
    }

    func wifiNetworks(on id: UUID) async throws -> WifiList {
        try await send(.wifiList, to: id).decode(WifiList.self, tag: "wifi")
    }

    func forgetWifi(_ ssid: String, on id: UUID) async throws {
        try await send(.wifiForget(ssid: ssid), to: id).requireOK()
    }

    /// The gadget takes only `ws://` or `wss://` addresses with a host.
    static func validateServer(_ url: String) throws {
        guard let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased(),
              scheme == "ws" || scheme == "wss", let host = parsed.host(), !host.isEmpty
        else { throw GadgetInputError.invalidServer }
    }
}
