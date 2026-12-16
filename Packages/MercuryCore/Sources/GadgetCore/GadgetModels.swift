import Foundation

/// The subset of `@status` Mercury reads. Unknown fields are ignored.
public struct GadgetStatus: Decodable, Equatable, Sendable {
    public enum Phase: String, Decodable, Sendable {
        case boot, noNetwork = "no_network", connecting, handshake, online
    }

    public var deviceID: String
    public var name: String
    public var board: String
    public var firmware: String
    public var phase: Phase
    public var screen: String
    public var paired: Bool
    public var server: String
    public var network: Bool
    public var pairingCode: String?
    public var unpairedReason: String?
    public var phone: PhoneState?
    /// The firmware's fatal error (`fatal_` in app.cpp), when it has one.
    public var error: String?
    public var relay: RelayStatus?

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id", name, board, firmware, phase, screen, paired, server, network
        case pairingCode = "pairing_code", unpairedReason = "unpaired_reason", phone, error, relay
    }
}

public struct PhoneState: Decodable, Equatable, Sendable {
    public var paired: Int
    public var connected: Bool
    public var pairing: Bool

    public init(paired: Int, connected: Bool, pairing: Bool) {
        self.paired = paired
        self.connected = connected
        self.pairing = pairing
    }
}

/// `status.relay`, on firmware with the phone relay (SDK docs/protocol.md, "Choosing the link").
public struct RelayStatus: Decodable, Equatable, Sendable {
    /// The mode in effect: `auto`, `wifi` or `phone` (`wifi` when the relay didn't start).
    public var link: String
    /// The phone is carrying an open session.
    public var active: Bool
    public var sinceMs: Int
    /// The last session's end, `reason: detail`, or empty.
    public var lastError: String
    public var encodeMaxUs: Int?

    public init(link: String, active: Bool, sinceMs: Int, lastError: String, encodeMaxUs: Int?) {
        self.link = link
        self.active = active
        self.sinceMs = sinceMs
        self.lastError = lastError
        self.encodeMaxUs = encodeMaxUs
    }

    enum CodingKeys: String, CodingKey {
        case link, active, sinceMs = "since_ms", lastError = "last_error", encodeMaxUs = "encode_max_us"
    }
}

public struct WifiList: Decodable, Equatable, Sendable {
    public struct Network: Decodable, Equatable, Sendable, Identifiable {
        public var ssid: String
        public var tested: Bool
        public var open: Bool
        public var id: String { ssid }
    }

    public var networks: [Network]
    public var max: Int
    public var current: String?
}

public struct SettingValue: Decodable, Equatable, Sendable {
    public var key: String
    public var value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }
}

extension ConsoleReply {
    /// Decodes the JSON body of `@<tag> {…}`. An `@error` throws `.device`.
    public func decode<T: Decodable>(_ type: T.Type, tag expected: String) throws -> T {
        switch self {
        case .tagged(let tag, let body) where tag == expected:
            return try JSONDecoder().decode(T.self, from: Data(body.utf8))
        case .error(let message):
            throw ConsoleError.device(message)
        default:
            throw ConsoleError.unexpectedReply(self)
        }
    }
}
