import Foundation

public enum CentralState: Sendable, Equatable {
    case unknown, poweredOff, unauthorized, unsupported, poweredOn
}

/// A gadget seen while scanning for the console service.
public struct DiscoveredGadget: Sendable, Equatable, Identifiable {
    public let id: UUID  // the peripheral identifier iOS assigns
    public var name: String
    public var rssi: Int

    public init(id: UUID, name: String, rssi: Int) {
        self.id = id
        self.name = name
        self.rssi = rssi
    }
}

/// The Bluetooth central, abstracted so GadgetManager can be tested without radios.
@MainActor
public protocol GadgetCentral: AnyObject {
    var state: CentralState { get }
    var onStateChange: ((CentralState) -> Void)? { get set }
    var onDiscover: ((DiscoveredGadget) -> Void)? { get set }
    /// Brings up the radio. On iOS the first activation asks for Bluetooth
    /// permission, so it waits until the user has a gadget or opens Gadgets.
    /// `startScan` and `link(for:)` activate too. Repeat calls do nothing.
    func activate()
    func startScan()
    func stopScan()
    /// The same object for the same id on every call.
    func link(for id: UUID) -> any GadgetLinking
}

/// One gadget's console link.
@MainActor
public protocol GadgetLinking: AnyObject {
    var id: UUID { get }
    var isConnected: Bool { get }
    var onDisconnect: ((ConsoleError?) -> Void)? { get set }
    func connect() async throws
    func disconnect()
    /// Sends one line and waits for its reply. Calls are serialized: the
    /// firmware takes one line at a time. Throws `ConsoleError`.
    func send(_ command: ConsoleCommand) async throws -> ConsoleReply
    /// Keep a standing connection: reconnect whenever the gadget is in range, with
    /// no timeout, even while Mercury is suspended. Set for every saved gadget, so
    /// the gadget can count on a connected phone for its relay.
    var staysConnected: Bool { get set }
    /// The gadget's relay characteristic changed or was read. Carries the channel's PSM and
    /// whether "relay wanted" is up. The device lowers it once the channel opens or it gives up.
    var onRelayWanted: ((UInt16, Bool) -> Void)? { get set }
    /// Opens the gadget's L2CAP relay channel. Throws `ConsoleError`.
    func openRelayChannel(psm: UInt16) async throws -> any RelayChannel
}
