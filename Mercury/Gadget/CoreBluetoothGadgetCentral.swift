#if os(iOS)
    import CoreBluetooth
    import Foundation
    import GadgetCore

    /// CBUUID is immutable but not Sendable; nonisolated(unsafe) is safe here.
    enum GadgetUUID {
        nonisolated(unsafe) static let service = CBUUID(string: "dc530001-7a2a-400f-b8f6-e87185576192")
        nonisolated(unsafe) static let command = CBUUID(string: "dc530002-7a2a-400f-b8f6-e87185576192")
        nonisolated(unsafe) static let reply = CBUUID(string: "dc530003-7a2a-400f-b8f6-e87185576192")
        nonisolated(unsafe) static let relay = CBUUID(string: "dc530004-7a2a-400f-b8f6-e87185576192")
        /// iOS relaunches Mercury for this central's gadget events (spec: Background).
        static let restoreID = "com.spencermcguire.mercurychat.gadget"
    }

    /// The gadget console over CoreBluetooth. Every delegate callback arrives on
    /// the main queue, so the nonisolated delegate methods hop with assumeIsolated.
    @MainActor
    final class CoreBluetoothGadgetCentral: NSObject, GadgetCentral {
        private(set) var state: CentralState = .unknown
        var onStateChange: ((CentralState) -> Void)?
        var onDiscover: ((DiscoveredGadget) -> Void)?
        /// Made on first need: creating a CBCentralManager asks for Bluetooth
        /// permission, which users without a gadget should never see.
        private var cbManager: CBCentralManager?
        private var links: [UUID: CoreBluetoothGadgetLink] = [:]
        private var wantsScan = false

        override init() {
            super.init()
            // Already allowed: bringing the radio up asks nothing, so do it now
            // and the state is known by the time Gadgets opens.
            if CBManager.authorization == .allowedAlways { activate() }
        }

        func activate() {
            guard cbManager == nil else { return }
            // No "Turn On Bluetooth" alert: the Gadgets list shows its own banner.
            cbManager = CBCentralManager(
                delegate: self, queue: .main,
                options: [
                    CBCentralManagerOptionShowPowerAlertKey: false,
                    CBCentralManagerOptionRestoreIdentifierKey: GadgetUUID.restoreID,
                ])
        }

        private var manager: CBCentralManager {
            activate()
            return cbManager!
        }

        func startScan() {
            wantsScan = true
            if manager.state == .poweredOn { manager.scanForPeripherals(withServices: [GadgetUUID.service]) }
        }

        func stopScan() {
            wantsScan = false
            if let cbManager, cbManager.isScanning { cbManager.stopScan() }
        }

        /// Activates the radio: a link exists only for a gadget being paired or
        /// already saved, and either way Bluetooth is wanted.
        func link(for id: UUID) -> any GadgetLinking {
            if let link = links[id] { return link }
            let peripheral = manager.retrievePeripherals(withIdentifiers: [id]).first
            let link = CoreBluetoothGadgetLink(id: id, peripheral: peripheral, manager: manager)
            links[id] = link
            return link
        }

        fileprivate func update(_ cb: CBManagerState) {
            let mapped: CentralState = switch cb {
            case .poweredOn: .poweredOn
            case .poweredOff, .resetting: .poweredOff
            case .unauthorized: .unauthorized
            case .unsupported: .unsupported
            default: .unknown
            }
            state = mapped
            onStateChange?(mapped)
            if mapped == .poweredOn {
                // Links made before the radio was ready (cold launch) or holding a
                // stale peripheral (power cycle) pick up the live CBPeripheral.
                let ids = Array(links.keys)
                if !ids.isEmpty {
                    for p in manager.retrievePeripherals(withIdentifiers: ids) { links[p.identifier]?.adopt(p) }
                }
                for link in links.values { link.radioReady() }
            } else if mapped != .unknown {
                for link in links.values { link.didDisconnect(.disconnected) }
            }
            if mapped == .poweredOn, wantsScan { manager.scanForPeripherals(withServices: [GadgetUUID.service]) }
        }
    }

    extension CoreBluetoothGadgetCentral: CBCentralManagerDelegate {
        nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
            let s = central.state
            MainActor.assumeIsolated { update(s) }
        }

        nonisolated func centralManager(
            _ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
            advertisementData: [String: Any], rssi RSSI: NSNumber
        ) {
            let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? "Gadget"
            let found = DiscoveredGadget(id: peripheral.identifier, name: name, rssi: RSSI.intValue)
            nonisolated(unsafe) let peripheral = peripheral
            MainActor.assumeIsolated {
                if let link = links[found.id] { link.adopt(peripheral) }
                else { links[found.id] = CoreBluetoothGadgetLink(id: found.id, peripheral: peripheral, manager: manager) }
                onDiscover?(found)
            }
        }

        nonisolated func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
            nonisolated(unsafe) let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
            nonisolated(unsafe) let central = central
            MainActor.assumeIsolated {
                for p in restored {
                    if let link = links[p.identifier] { link.adopt(p) }
                    else { links[p.identifier] = CoreBluetoothGadgetLink(id: p.identifier, peripheral: p, manager: central) }
                }
            }
        }

        nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
            let id = peripheral.identifier
            MainActor.assumeIsolated { links[id]?.didConnect() }
        }

        nonisolated func centralManager(
            _ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?
        ) {
            let id = peripheral.identifier
            let mapped = CoreBluetoothGadgetLink.map(error)
            MainActor.assumeIsolated { links[id]?.didDisconnect(mapped) }
        }

        nonisolated func centralManager(
            _ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?
        ) {
            let id = peripheral.identifier
            let mapped = CoreBluetoothGadgetLink.map(error)
            RelayLog.note("BLE disconnected, code \((error as NSError?)?.code ?? 0)")
            MainActor.assumeIsolated { links[id]?.didDisconnect(mapped) }
        }
    }

    @MainActor
    final class CoreBluetoothGadgetLink: NSObject, GadgetLinking {
        let id: UUID
        var onDisconnect: ((ConsoleError?) -> Void)?
        /// A standing connect: iOS completes it whenever the gadget is in range, even with Mercury suspended.
        var staysConnected = false {
            didSet {
                guard staysConnected, !oldValue, let peripheral, manager.state == .poweredOn,
                      peripheral.state == .disconnected else { return }
                manager.connect(peripheral)
            }
        }
        var onRelayWanted: ((UInt16, Bool) -> Void)?

        func openRelayChannel(psm: UInt16) async throws -> any RelayChannel {
            guard relayOpenWaiter == nil, let peripheral, peripheral.state == .connected else {
                throw ConsoleError.notConnected
            }
            return try await withCheckedThrowingContinuation { (c: CheckedContinuation<any RelayChannel, Error>) in
                relayOpenWaiter = c
                let token = UUID()
                relayOpenToken = token
                peripheral.openL2CAPChannel(CBL2CAPPSM(psm))
                Task { [weak self] in
                    try? await Task.sleep(for: Self.relayOpenTimeout)
                    guard let self, self.relayOpenToken == token, let w = self.relayOpenWaiter else { return }
                    self.relayOpenWaiter = nil
                    w.resume(throwing: ConsoleError.timeout)
                }
            }
        }
        /// Connected and subscribed to replies, not merely linked.
        var isConnected: Bool { peripheral?.state == .connected && command != nil && isReady }

        private var peripheral: CBPeripheral?
        private unowned let manager: CBCentralManager
        private var command: CBCharacteristic?
        private var relayCharacteristic: CBCharacteristic?
        private var relayOpenWaiter: CheckedContinuation<any RelayChannel, Error>?
        private var relayOpenToken = UUID()
        static let relayOpenTimeout: Duration = .seconds(10)
        /// How long to wait before re-arming the standing connect after the phone itself failed the link.
        static let failedLayoutRetryDelay: Duration = .seconds(30)
        /// Why the phone cancelled the connection itself; CoreBluetooth reports that cancel with no error.
        private var pendingFailure: ConsoleError?
        private var assembler = ReplyAssembler()
        // One command is in flight. Its reply can precede the write acknowledgement
        // or land before perform resumes to install the reply continuation.
        private var expectingReply = false
        private var earlyReply: ConsoleReply?

        private var connectWaiters: [CheckedContinuation<Void, Error>] = []
        private var writeWaiter: CheckedContinuation<Void, Error>?
        private var replyWaiter: CheckedContinuation<ConsoleReply, Error>?
        private var connectToken = UUID()
        private var writeToken = UUID()
        private var replyToken = UUID()
        /// Set once notifications are on (`ready()`), cleared on disconnect.
        private var isReady = false
        /// After a timed-out write or reply, a late or partial reply may still
        /// arrive. The next line waits until then and starts clean, so one lost
        /// reply costs one line instead of shifting every reply after it.
        private var quietUntil: ContinuousClock.Instant?
        private var tail: Task<Void, Never>?

        static let replyTimeout: Duration = .seconds(5)
        static let connectTimeout: Duration = .seconds(15)
        /// Long enough for the iOS pairing passkey sheet.
        static let writeTimeout: Duration = .seconds(60)
        static let quietWindow: Duration = .seconds(3)

        init(id: UUID, peripheral: CBPeripheral?, manager: CBCentralManager) {
            self.id = id
            self.peripheral = peripheral
            self.manager = manager
            super.init()
            peripheral?.delegate = self
        }

        func adopt(_ p: CBPeripheral) {
            peripheral = p
            p.delegate = self
        }

        /// The radio is up: resume a restored connection, or put the standing connect back.
        func radioReady() {
            guard let peripheral else { return }
            if peripheral.state == .connected, !isReady { didConnect() }
            else if staysConnected, peripheral.state == .disconnected { manager.connect(peripheral) }
        }

        // MARK: GadgetLinking

        func connect() async throws {
            if isConnected { return }
            // CoreBluetooth ignores a connect while the radio is down (no
            // callback), which would sit until the connect timeout.
            guard manager.state == .poweredOn else { throw ConsoleError.notConnected }
            if peripheral == nil, let p = manager.retrievePeripherals(withIdentifiers: [id]).first { adopt(p) }
            guard let peripheral else { throw ConsoleError.notConnected }
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                connectWaiters.append(c)
                // A connect already in progress: join it.
                guard connectWaiters.count == 1 else { return }
                manager.connect(peripheral)
                let token = UUID()
                connectToken = token
                Task { [weak self] in
                    try? await Task.sleep(for: Self.connectTimeout)
                    guard let self, self.connectToken == token, !self.connectWaiters.isEmpty else { return }
                    if !self.staysConnected { self.manager.cancelPeripheralConnection(peripheral) }
                    self.resumeConnect(throwing: ConsoleError.timeout)
                }
            }
        }

        private func resumeConnect(throwing error: ConsoleError?) {
            let waiters = connectWaiters
            connectWaiters = []
            for w in waiters {
                if let error { w.resume(throwing: error) } else { w.resume() }
            }
        }

        func disconnect() {
            if let peripheral { manager.cancelPeripheralConnection(peripheral) }
        }

        func send(_ command: ConsoleCommand) async throws -> ConsoleReply {
            let previous = tail
            let work = Task { @MainActor [weak self] () throws -> ConsoleReply in
                await previous?.value
                guard let self else { throw ConsoleError.disconnected }
                return try await self.perform(command)
            }
            tail = Task { _ = try? await work.value }
            return try await work.value
        }

        private func perform(_ line: ConsoleCommand) async throws -> ConsoleReply {
            if let quietUntil {
                self.quietUntil = nil
                if quietUntil > .now { try? await Task.sleep(until: quietUntil) }
                assembler.reset()
            }
            guard connectWaiters.isEmpty, let peripheral, let command, peripheral.state == .connected
            else { throw ConsoleError.notConnected }
            expectingReply = true
            defer {
                expectingReply = false
                earlyReply = nil
                assembler.reset()
            }
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                writeWaiter = c
                let token = UUID()
                writeToken = token
                peripheral.writeValue(Data(line.line.utf8), for: command, type: .withResponse)
                Task { [weak self] in
                    try? await Task.sleep(for: Self.writeTimeout)
                    guard let self, self.writeToken == token, let w = self.writeWaiter else { return }
                    self.writeWaiter = nil
                    self.quietUntil = .now + Self.quietWindow
                    w.resume(throwing: ConsoleError.timeout)
                }
            }
            if let earlyReply { return earlyReply }
            // The link may have dropped between the write and now.
            guard peripheral.state == .connected else { throw ConsoleError.disconnected }
            return try await withCheckedThrowingContinuation { (c: CheckedContinuation<ConsoleReply, Error>) in
                replyWaiter = c
                let token = UUID()
                replyToken = token
                Task { [weak self] in
                    try? await Task.sleep(for: Self.replyTimeout)
                    guard let self, self.replyToken == token, let w = self.replyWaiter else { return }
                    self.replyWaiter = nil
                    self.quietUntil = .now + Self.quietWindow
                    w.resume(throwing: ConsoleError.timeout)
                }
            }
        }

        // MARK: Events from the central

        func didConnect() {
            assembler.reset()
            quietUntil = nil
            isReady = false
            peripheral?.discoverServices([GadgetUUID.service])
        }

        func didDisconnect(_ error: ConsoleError?) {
            command = nil
            isReady = false
            expectingReply = false
            earlyReply = nil
            assembler.reset()
            quietUntil = nil
            let cause = error ?? pendingFailure
            let phoneFailed = error == nil && pendingFailure != nil
            pendingFailure = nil
            let failure = cause ?? .disconnected
            resumeConnect(throwing: failure)
            writeWaiter?.resume(throwing: failure); writeWaiter = nil
            replyWaiter?.resume(throwing: failure); replyWaiter = nil
            onDisconnect?(cause)
            relayCharacteristic = nil
            relayOpenWaiter?.resume(throwing: failure)
            relayOpenWaiter = nil
            // Put the standing connect back, unless the gadget refused our bond (the user must re-pair)
            // or the radio is down (`radioReady` restores it).
            if staysConnected, cause != .authenticationRequired, let peripheral, manager.state == .poweredOn {
                if phoneFailed {
                    // The phone rejected the gadget's layout: retrying at once would loop.
                    Task { [weak self] in
                        try? await Task.sleep(for: Self.failedLayoutRetryDelay)
                        guard let self, self.staysConnected, self.manager.state == .poweredOn,
                              peripheral.state == .disconnected else { return }
                        self.manager.connect(peripheral)
                    }
                } else {
                    manager.connect(peripheral)
                }
            }
        }

        private func ready() {
            isReady = true
            resumeConnect(throwing: nil)
        }

        private func fail(_ error: ConsoleError) {
            resumeConnect(throwing: error)
            pendingFailure = error
            disconnect()
        }

        /// Pairing problems surface as ATT authentication/encryption errors, or
        /// as CBError.peerRemovedPairingInformation when the gadget forgot us.
        nonisolated static func map(_ error: Error?) -> ConsoleError? {
            guard let error else { return nil }
            if let att = error as? CBATTError,
               att.code == .insufficientAuthentication || att.code == .insufficientEncryption {
                return .authenticationRequired
            }
            if let cb = error as? CBError, cb.code == .peerRemovedPairingInformation || cb.code == .encryptionTimedOut {
                return .authenticationRequired
            }
            return .disconnected
        }
    }

    extension CoreBluetoothGadgetLink: CBPeripheralDelegate {
        nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
            nonisolated(unsafe) let peripheral = peripheral
            nonisolated(unsafe) let service = peripheral.services?.first { $0.uuid == GadgetUUID.service }
            MainActor.assumeIsolated {
                guard let service else { return fail(.disconnected) }
                peripheral.discoverCharacteristics([GadgetUUID.command, GadgetUUID.reply, GadgetUUID.relay], for: service)
            }
        }

        nonisolated func peripheral(
            _ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?
        ) {
            nonisolated(unsafe) let peripheral = peripheral
            nonisolated(unsafe) let chars = service.characteristics ?? []
            MainActor.assumeIsolated {
                guard let cmd = chars.first(where: { $0.uuid == GadgetUUID.command }),
                      let reply = chars.first(where: { $0.uuid == GadgetUUID.reply })
                else { return fail(.disconnected) }
                command = cmd
                peripheral.setNotifyValue(true, for: reply)
                // Optional: firmware without the relay has no such characteristic.
                if let relay = chars.first(where: { $0.uuid == GadgetUUID.relay }) {
                    relayCharacteristic = relay
                    peripheral.setNotifyValue(true, for: relay)
                    peripheral.readValue(for: relay)  // the flag may already be up
                }
            }
        }

        nonisolated func peripheral(
            _ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?
        ) {
            let mapped = Self.map(error)
            let isReply = characteristic.uuid == GadgetUUID.reply
            MainActor.assumeIsolated {
                guard isReply else { return }
                if let mapped { fail(mapped) } else { ready() }
            }
        }

        nonisolated func peripheral(
            _ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?
        ) {
            let mapped = Self.map(error)
            MainActor.assumeIsolated {
                guard let w = writeWaiter else { return }
                writeWaiter = nil
                if let mapped { w.resume(throwing: mapped) } else { w.resume() }
            }
        }

        nonisolated func peripheral(
            _ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?
        ) {
            if characteristic.uuid == GadgetUUID.relay {
                guard error == nil, let value = characteristic.value, value.count >= 3 else { return }
                let base = value.startIndex
                let psm = UInt16(value[base]) | UInt16(value[base + 1]) << 8
                let wanted = value[base + 2] & 1 == 1
                MainActor.assumeIsolated { onRelayWanted?(psm, wanted) }
                return
            }
            guard error == nil, characteristic.uuid == GadgetUUID.reply, let value = characteristic.value else { return }
            MainActor.assumeIsolated {
                guard expectingReply, let text = assembler.feed(value).first else { return }
                expectingReply = false
                let reply = ConsoleReply(parsing: text)
                if let w = replyWaiter {
                    replyWaiter = nil
                    w.resume(returning: reply)
                } else {
                    earlyReply = reply
                }
            }
        }

        nonisolated func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
            nonisolated(unsafe) let peripheral = peripheral
            let ours = invalidatedServices.contains { $0.uuid == GadgetUUID.service }
            MainActor.assumeIsolated {
                guard ours else { return }
                command = nil
                relayCharacteristic = nil
                isReady = false
                peripheral.discoverServices([GadgetUUID.service])
            }
        }

        nonisolated func peripheral(_ peripheral: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: Error?) {
            nonisolated(unsafe) let channel = channel
            let mapped = Self.map(error)
            MainActor.assumeIsolated {
                guard let w = relayOpenWaiter else {
                    // Opened after a timeout: nobody wants it.
                    channel?.inputStream.close()
                    channel?.outputStream.close()
                    return
                }
                relayOpenWaiter = nil
                if let channel, mapped == nil { w.resume(returning: L2CAPRelayChannel(channel)) }
                else { w.resume(throwing: mapped ?? ConsoleError.disconnected) }
            }
        }
    }

    /// A gadget's relay channel: the L2CAP channel's two streams, on the main run loop.
    @MainActor
    final class L2CAPRelayChannel: NSObject, RelayChannel, StreamDelegate {
        /// Bytes queued for the gadget before `write` refuses a non-urgent frame: Hermes
        /// is sending faster than Bluetooth carries (hardware measured ~6 KB/s downlink).
        static let maxQueued = 512 * 1024

        /// Nothing is read until someone listens: the gadget's first frame must not be lost.
        var onBytes: ((Data) -> Void)? {
            // Next turn, so the listener is fully wired before buffered bytes arrive.
            didSet { if onBytes != nil { DispatchQueue.main.async { [weak self] in self?.readAll() } } }
        }
        var onClosed: (() -> Void)?
        /// Holding the channel keeps it open.
        private var channel: CBL2CAPChannel?
        /// Frames for the gadget, kept whole; pings and pongs go first.
        private var queue = RelayFrameQueue(capacity: L2CAPRelayChannel.maxQueued)
        private var done = false
        private var streams: [Stream] {
            guard let channel else { return [] }
            return [channel.inputStream, channel.outputStream].compactMap { $0 as Stream? }
        }

        init(_ channel: CBL2CAPChannel) {
            self.channel = channel
            super.init()
            RelayLog.note("L2CAP channel open psm \(channel.psm)")
            for stream in streams {
                stream.delegate = self
                stream.schedule(in: .main, forMode: .default)
                stream.open()
            }
        }

        func write(_ frame: Data, urgent: Bool) -> Bool {
            guard !done, queue.push(frame, urgent: urgent) else { return false }
            pump()
            return !done
        }

        func discardQueued() {
            queue.discardUnstarted()
        }

        func close() {
            guard !done else { return }
            RelayLog.note("L2CAP channel closed by Mercury")
            done = true
            shutDown()
        }

        private func pump() {
            guard let out = channel?.outputStream else { return }
            while !done, !queue.isEmpty, out.hasSpaceAvailable {
                let n = queue.withNextBytes { out.write($0.bindMemory(to: UInt8.self).baseAddress!, maxLength: $0.count) } ?? 0
                if n < 0 { return ended("write failed") }
                if n == 0 { return }
                queue.advance(n)
            }
        }

        private func readAll() {
            guard onBytes != nil, let input = channel?.inputStream else { return }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while !done, input.hasBytesAvailable {
                let n = input.read(&buffer, maxLength: buffer.count)
                if n < 0 { return ended("read failed") }
                if n == 0 { return }
                onBytes?(Data(buffer[0..<n]))
            }
        }

        private func ended(_ why: String) {
            guard !done else { return }
            let errs = streams.compactMap { ($0.streamError as NSError?)?.code }
            RelayLog.note("L2CAP channel ended (\(why)), errors \(errs)")
            done = true
            shutDown()
            onClosed?()
        }

        private func shutDown() {
            for stream in streams {
                stream.delegate = nil
                stream.close()
                stream.remove(from: .main, forMode: .default)
            }
            queue.removeAll()
            channel = nil  // releases the radio channel
        }

        nonisolated func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
            let event = eventCode
            let side = aStream is InputStream ? "input" : "output"
            MainActor.assumeIsolated {
                switch event {
                case .hasBytesAvailable: readAll()
                case .hasSpaceAvailable: pump()
                case .endEncountered: ended("\(side) end")
                case .errorOccurred: ended("\(side) error")
                default: break
                }
            }
        }
    }
#endif
