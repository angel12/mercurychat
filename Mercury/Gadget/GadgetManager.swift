import Foundation
import GadgetCore
import Observation

/// Scans, pairs and provisions gadgets through the platform-independent `GadgetCentral`.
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
        /// The phone's side of this gadget's relay.
        var relayState: RelaySession.State = .idle
        /// How the phone's last relay session ended.
        var relayError: String?
        /// What this gadget refused from the phone as local-only (its own
        /// controls or USB console): `"wifi"`, `"server"` or `"link"`. Learned
        /// from the refusal, since older firmware takes all three.
        var localOnly: Set<String> = []
        var id: UUID { known.peripheralID }
    }

    private(set) var centralState: CentralState
    private(set) var discovered: [DiscoveredGadget] = []
    private(set) var gadgets: [Entry]

    private let central: any GadgetCentral
    private let store: GadgetStore
    let sleep: @Sendable (Duration) async throws -> Void
    private let makeRelaySocket: (@MainActor () -> any RelaySocket)?
    private let makeOpusDecoder: @MainActor () -> (any OpusDecoding)?
    private let relayTickInterval: Duration?
    private let keepAwake: @MainActor (Bool) -> Void
    /// The open relay channel per gadget. At most one gadget is relayed at a time.
    private var relays: [UUID: RelaySession] = [:]
    private var openingRelay: (id: UUID, token: UUID)?
    private var pairingAttempts: [UUID: UUID] = [:]
    private var relayChecks: [UUID: UUID] = [:]
    private var relayTicker: Task<Void, Never>?
    /// A failed gadget moves behind requests that are already waiting.
    private struct RelayRequest {
        let psm: UInt16
        var eligibleAt: ContinuousClock.Instant = .now
    }
    private var pendingRelays: [UUID: RelayRequest] = [:]

    init(
        central: any GadgetCentral, store: GadgetStore,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        relaySocket: (@MainActor () -> any RelaySocket)? = nil,
        opusDecoder: @escaping @MainActor () -> (any OpusDecoding)? = { nil },
        relayTickInterval: Duration? = .seconds(1),
        keepAwake: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        self.central = central
        self.store = store
        self.sleep = sleep
        makeRelaySocket = relaySocket
        makeOpusDecoder = opusDecoder
        self.relayTickInterval = relayTickInterval
        self.keepAwake = keepAwake
        centralState = central.state
        gadgets = store.load().map { Entry(known: $0) }
        central.onStateChange = { [weak self] in self?.centralState = $0 }
        central.onDiscover = { [weak self] found in self?.noteDiscovered(found) }
        // Bluetooth comes up at launch only for someone who already has a
        // gadget; everyone else is asked when they open Gadgets.
        if !gadgets.isEmpty { central.activate() }
        for entry in gadgets {
            let link = central.link(for: entry.id)
            observe(link)
            link.staysConnected = true
        }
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
        try Task.checkCancellation()
        stopScanning()
        let attempt = UUID()
        pairingAttempts[found.id] = attempt
        defer { if pairingAttempts[found.id] == attempt { pairingAttempts[found.id] = nil } }
        let link = central.link(for: found.id)
        observe(link)
        let status: GadgetStatus
        do {
            try await link.connect()
            guard !Task.isCancelled, pairingAttempts[found.id] == attempt else { throw CancellationError() }
            status = try await link.send(.status).decode(GadgetStatus.self, tag: "status")
            guard !Task.isCancelled, pairingAttempts[found.id] == attempt else { throw CancellationError() }
        } catch {
            guard pairingAttempts[found.id] == attempt else { throw CancellationError() }
            if entry(found.id) == nil {
                withdrawRelay(found.id)
                link.disconnect()
            }
            throw error
        }
        let known = KnownGadget(
            peripheralID: found.id, deviceID: status.deviceID, name: status.name.isEmpty ? found.name : status.name)
        // A re-paired gadget comes back under a new peripheral id: replace it,
        // dropping the old peripheral's link too.
        for old in gadgets where old.known.deviceID == status.deviceID && old.id != found.id {
            pairingAttempts[old.id] = nil
            let oldLink = central.link(for: old.id)
            oldLink.staysConnected = false
            withdrawRelay(old.id)
            relays[old.id]?.closeChannel()
            oldLink.disconnect()
        }
        gadgets.removeAll { $0.known.deviceID == status.deviceID || $0.id == found.id }
        gadgets.append(Entry(known: known, connection: .connected, status: status))
        link.staysConnected = true
        persist()
        serveRelayRequests()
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
        pairingAttempts[id] = nil
        let link = central.link(for: id)
        link.staysConnected = false
        withdrawRelay(id)
        relays[id]?.closeChannel()
        link.disconnect()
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
        // Even a busy or timed-out write can change the server after a status read.
        if !command.isReadOnly { relayChecks[id] = nil }
        do {
            let reply = try await link.send(command)
            guard reply.isBusy, retryOnBusy ?? command.isReadOnly else { return reply }
            try Task.checkCancellation()
            return try await link.send(command)
        } catch let error as ConsoleError {
            if command == .status && error != .authenticationRequired { try Task.checkCancellation() }
            mark(id, error)
            throw error
        }
    }

    @discardableResult
    func refreshStatus(_ id: UUID) async throws -> GadgetStatus {
        let status = try await readStatus(id)
        recordStatus(status, for: id)
        return status
    }

    private func readStatus(_ id: UUID) async throws -> GadgetStatus {
        try await send(.status, to: id).decode(GadgetStatus.self, tag: "status")
    }

    private func recordStatus(_ status: GadgetStatus, for id: UUID) {
        let renamed = !status.name.isEmpty && entry(id)?.known.name != status.name
        update(id) {
            $0.status = status
            $0.connection = .connected
            if renamed { $0.known.name = status.name }
        }
        // Polled every 2 s while provisioning: save only what changed.
        if renamed { persist() }
    }

    // MARK: Relay

    static let relayRetryDelay: Duration = .seconds(5)

    /// The gadget raised "relay wanted". Its flag stays up until the channel opens, so the
    /// request is kept until served; a fresh signal ignores the retry backoff.
    /// A request raised while a gadget is still pairing is kept, and served once it is saved.
    /// `wanted == false` is the device withdrawing it (channel open, or it gave up).
    private func relayWanted(_ id: UUID, psm: UInt16, wanted: Bool) {
        guard makeRelaySocket != nil else { return }
        guard wanted else { pendingRelays[id] = nil; return }
        pendingRelays[id] = RelayRequest(psm: psm)
        startRelayTicker()
        serveRelayRequests()
    }

    /// A disconnect invalidates the open even if the same gadget reconnects before it returns.
    private func withdrawRelay(_ id: UUID) {
        relayChecks[id] = nil
        pendingRelays[id] = nil
        if openingRelay?.id == id {
            openingRelay = nil
            serveRelayRequests()
        }
    }

    /// Opens the channel of one pending gadget, unless a channel is open or opening.
    /// An open-but-idle channel is never taken from its gadget.
    private func serveRelayRequests(now: ContinuousClock.Instant = .now) {
        guard makeRelaySocket != nil, relays.isEmpty, openingRelay == nil else { return }
        let eligible = pendingRelays.filter { $0.value.eligibleAt <= now && entry($0.key) != nil }
        guard let (id, request) = eligible.min(by: { $0.value.eligibleAt < $1.value.eligibleAt }) else { return }
        let token = UUID()
        openingRelay = (id, token)
        Task {
            guard openingRelay?.token == token else { return }
            defer {
                if openingRelay?.token == token {
                    openingRelay = nil
                    serveRelayRequests()
                }
            }
            guard let channel = try? await central.link(for: id).openRelayChannel(psm: request.psm) else {
                // A fresh signal during the open gets its own attempt.
                if openingRelay?.token == token, pendingRelays[id]?.eligibleAt == request.eligibleAt {
                    pendingRelays[id]?.eligibleAt = .now + Self.relayRetryDelay
                }
                return
            }
            // Forgotten, dropped or raced while opening.
            guard openingRelay?.token == token, entry(id) != nil, relays.isEmpty else { return channel.close() }
            pendingRelays[id] = nil  // the device clears its flag once the channel opens
            startRelay(id, channel)
        }
    }

    private func startRelay(_ id: UUID, _ channel: any RelayChannel) {
        guard let makeRelaySocket else { return channel.close() }
        let session = RelaySession(
            channel: channel,
            verifyURL: { [weak self] url in await self?.verifyRelayURL(url, for: id) ?? false },
            makeSocket: makeRelaySocket, makeDecoder: makeOpusDecoder)
        session.onStateChange = { [weak self, weak session] state in
            self?.update(id) {
                $0.relayState = state
                $0.relayError = session?.lastError
            }
            self?.noteRelayActivity()
        }
        session.onEnded = { [weak self, weak session] in
            RelayLog.note("relay session ended", detail: session?.lastError)
            guard let self else { return }
            if let session, self.relays[id] === session { self.relays[id] = nil }
            self.update(id) {
                $0.relayState = .idle
                $0.relayError = session?.lastError ?? $0.relayError
            }
            self.noteRelayActivity()
            self.serveRelayRequests()
        }
        relays[id] = session
        startRelayTicker()
    }

    /// The relay goes only to the gadget's own Hermes address (spec: Relay destination).
    func verifyRelayURL(_ url: String, for id: UUID) async -> Bool {
        // A console or USB write can change the destination without a disconnect.
        // Neither a previous status nor a failed refresh authorizes a new session.
        let check = UUID()
        relayChecks[id] = check
        defer { if relayChecks[id] == check { relayChecks[id] = nil } }
        guard let status = try? await readStatus(id), relayChecks[id] == check else { return false }
        return entry(id)?.known.deviceID == status.deviceID && status.server == url
    }

    /// Pings and timeouts for open relay sessions; also renews background time.
    func tickRelays(now: ContinuousClock.Instant) {
        for session in relays.values { session.tick(now: now) }
        noteRelayActivity()
        serveRelayRequests(now: now)
    }

    /// Mercury's background time is up and iOS is about to suspend it. A suspended app
    /// never answers the gadget, and L2CAP data doesn't wake it (only GATT events do), so
    /// the channel would sit open but dead. Closing it now lets the gadget raise its relay
    /// flag again, which wakes Mercury, the next time it needs Hermes.
    func backgroundTimeRanOut() {
        for session in relays.values { session.closeChannel(detail: "phone app suspended") }
    }

    private func noteRelayActivity() {
        keepAwake(relays.values.contains { $0.state != .idle })
    }

    private func startRelayTicker() {
        guard relayTicker == nil, let interval = relayTickInterval else { return }
        relayTicker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self else { return }
                if self.relays.isEmpty && self.pendingRelays.isEmpty {
                    self.relayTicker = nil
                    return
                }
                self.tickRelays(now: .now)
            }
        }
    }

    // MARK: Helpers

    private func observe(_ link: any GadgetLinking) {
        let id = link.id
        link.onDisconnect = { [weak self] error in
            guard let self else { return }
            self.withdrawRelay(id)
            self.relays[id]?.closeChannel(detail: "Bluetooth link dropped")
            if error == .authenticationRequired { self.mark(id, .authenticationRequired) }
            else { self.update(id) { if $0.connection != .needsRepair { $0.connection = .disconnected } } }
        }
        link.onRelayWanted = { [weak self] psm, wanted in self?.relayWanted(id, psm: psm, wanted: wanted) }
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

    static func current(_ status: GadgetStatus) -> ProvisionOutcome? {
        if status.phase == .online && status.paired { return .online }
        if let code = status.pairingCode { return .needsHermesApproval(code: code) }
        return status.network ? .networkUp : nil
    }
}

enum GadgetInputError: Error, Equatable {
    case invalidServer
    case emptySSID
    case outOfRange(String)
    case notAChoice(String)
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

    /// Settings that take one of a few words; checked here for the same reason.
    static let choices: [String: Set<String>] = ["link": ["auto", "wifi", "phone"]]

    func joinWifi(ssid: String, password: String?, on id: UUID) async throws -> ProvisionOutcome {
        guard !ssid.trimmingCharacters(in: .whitespaces).isEmpty else { throw GadgetInputError.emptySSID }
        try await localOnly("wifi", on: id) {
            try await send(.wifiAdd(ssid: ssid, password: password), to: id).requireOK()
            try Task.checkCancellation()
            try await send(.wifiJoin(ssid: ssid), to: id).requireOK()
        }
        return try await waitForHermes(id, timeout: Self.provisionTimeout, settleFirst: true, untilNetwork: true)
    }

    func setServer(_ url: String, on id: UUID) async throws -> ProvisionOutcome {
        try Self.validateServer(url)
        try await localOnly("server", on: id) { try await send(.set("server", url), to: id).requireOK() }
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
        try await pollStatus(id, timeout: timeout, settleFirst: settleFirst) { status in
            let outcome = ProvisionOutcome.current(status)
            return outcome == .networkUp && !untilNetwork ? nil : outcome
        }
    }

    /// Two consecutive status replies without a code mean approval ended.
    func waitForApproval(_ id: UUID, timeout: Duration = GadgetManager.approvalTimeout) async throws -> ProvisionOutcome {
        var codeGone = 0
        return try await pollStatus(id, timeout: timeout, settleFirst: true) { status in
            codeGone = status.pairingCode == nil ? codeGone + 1 : 0
            return codeGone >= 2 ? Self.failure(status) : nil
        }
    }

    private func pollStatus(
        _ id: UUID, timeout: Duration, settleFirst: Bool, evaluate: (GadgetStatus) -> ProvisionOutcome?
    ) async throws -> ProvisionOutcome {
        try Task.checkCancellation()
        guard timeout > .zero else { return Self.failure(nil) }
        let deadline = ContinuousClock.now + timeout
        let polls = Int((timeout / Self.pollInterval).rounded(.up))
        var last: GadgetStatus?
        for poll in 0..<polls {
            if poll > 0 || settleFirst {
                let remaining = deadline - .now
                guard remaining > .zero else { break }
                try await sleep(min(Self.pollInterval, remaining))
            }
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { break }
            do {
                guard let status = try await pollReply(id, until: deadline) else { break }
                recordStatus(status, for: id)
                last = status
                if status.phase == .online && status.paired { return .online }
                if let outcome = evaluate(status) { return outcome }
            } catch let error as ConsoleError where Self.isTransient(error) {
                continue
            }
        }
        return Self.failure(last)
    }

    /// A Bluetooth write can outlive cancellation. Let the link finish it in
    /// order without making the setup screen wait for its separate timeout.
    private func pollReply(_ id: UUID, until deadline: ContinuousClock.Instant) async throws -> GadgetStatus? {
        let (stream, continuation) = AsyncThrowingStream<GadgetStatus, Error>.makeStream()
        let read = Task {
            do {
                try Task.checkCancellation()
                continuation.yield(try await readStatus(id))
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        let timer = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            continuation.finish()
        }
        defer {
            read.cancel()
            timer.cancel()
        }
        var iterator = stream.makeAsyncIterator()
        let status = try await iterator.next()
        try Task.checkCancellation()
        return ContinuousClock.now < deadline ? status : nil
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
        if let allowed = Self.choices[key], !allowed.contains(value) { throw GadgetInputError.notAChoice(key) }
        try await localOnly(key, on: id) { try await send(.set(key, value), to: id).requireOK() }
    }

    func setting(_ key: String, on id: UUID) async throws -> String {
        try await send(.get(key), to: id).decode(SettingValue.self, tag: "value").value
    }

    func wifiNetworks(on id: UUID) async throws -> WifiList {
        try await send(.wifiList, to: id).decode(WifiList.self, tag: "wifi")
    }

    func forgetWifi(_ ssid: String, on id: UUID) async throws {
        try await localOnly("wifi", on: id) { try await send(.wifiForget(ssid: ssid), to: id).requireOK() }
    }

    /// Joins a network the gadget already knows.
    func joinSavedWifi(_ ssid: String, on id: UUID) async throws {
        try await localOnly("wifi", on: id) { try await send(.wifiJoin(ssid: ssid), to: id).requireOK() }
    }

    /// Runs `work`; if the gadget refuses it as local-only, notes `what` on
    /// the entry so the screens stop offering it, and rethrows.
    private func localOnly(_ what: String, on id: UUID, _ work: () async throws -> Void) async throws {
        do {
            try await work()
        } catch ConsoleError.localOnly(let message) {
            update(id) { $0.localOnly.insert(what) }
            throw ConsoleError.localOnly(message)
        }
    }

    /// One line for Gadget details: the phone's side wins, since it's live; the
    /// gadget's `status.relay` is as of the last status read.
    static func relaySummary(_ relay: RelayStatus, phone: RelaySession.State) -> String {
        switch phone {
        case .open: return "Carrying Hermes through this iPhone"
        case .checking, .connecting: return "Connecting through this iPhone…"
        case .idle:
            if relay.active { return "Carrying Hermes through a phone" }
            return relay.link == "phone" ? "Waiting for a phone" : "Not in use: Wi-Fi reaches Hermes"
        }
    }

    /// The gadget takes only `ws://` or `wss://` addresses with a host.
    static func validateServer(_ url: String) throws {
        guard let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased(),
              scheme == "ws" || scheme == "wss", let host = parsed.host(), !host.isEmpty
        else { throw GadgetInputError.invalidServer }
    }
}
