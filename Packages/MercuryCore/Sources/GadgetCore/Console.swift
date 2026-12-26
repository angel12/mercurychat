import Foundation

/// One reply from the gadget's console (the USB console's `@` replies).
public enum ConsoleReply: Equatable, Sendable {
    case ok(String)
    case error(String)
    /// `@status {…}`, `@value {…}`, `@wifi {…}`, `@phone {…}`, …: tag and raw body.
    case tagged(tag: String, body: String)
    /// Anything not starting with `@`.
    case text(String)

    public init(parsing line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("@") else {
            self = .text(trimmed)
            return
        }
        let afterAt = trimmed.dropFirst()
        let tag: Substring
        let body: String
        if let space = afterAt.firstIndex(of: " ") {
            tag = afterAt[..<space]
            body = afterAt[afterAt.index(after: space)...].trimmingCharacters(in: .whitespaces)
        } else {
            tag = afterAt
            body = ""
        }
        switch tag {
        case "ok": self = .ok(body)
        case "error": self = .error(body)
        default: self = .tagged(tag: String(tag), body: body)
        }
    }

    /// The firmware's answer when it couldn't take the line within 3 s.
    public var isBusy: Bool { self == .error("device busy") }

    /// Firmware that keeps a command to its own controls and USB console
    /// refuses it over Bluetooth with `@error … requires USB` or
    /// `@error … requires the watch or USB`.
    public var isLocalOnlyRefusal: Bool {
        guard case .error(let message) = self else { return false }
        return message.hasSuffix("requires USB") || message.hasSuffix("requires the watch or USB")
    }

    public func requireOK() throws {
        switch self {
        case .ok: return
        case .error(let message) where isLocalOnlyRefusal: throw ConsoleError.localOnly(message)
        case .error(let message): throw ConsoleError.device(message)
        default: throw ConsoleError.unexpectedReply(self)
        }
    }
}

public enum ConsoleError: Error, Equatable, Sendable {
    case lineTooLong
    /// A line break (CR or LF) or a NUL byte: the console takes one line.
    case containsNewline
    case timeout
    case notConnected
    /// The link isn't encrypted with a bond the gadget accepts: pair again.
    case authenticationRequired
    case disconnected
    case device(String)
    /// The gadget takes this command only from its own controls or its USB
    /// console, not from a phone: the firmware's message.
    case localOnly(String)
    case unexpectedReply(ConsoleReply)
}

/// One console line, checked against the firmware's limits.
public struct ConsoleCommand: Equatable, Sendable {
    public static let maxBytes = 256
    public let line: String

    public init(raw line: String) throws {
        // Byte level: "\r\n" is one Character, so Character checks miss it.
        // NUL counts as a line break too: it ends the firmware's C string and
        // the BLE reply framing, so whatever follows it would be cut or misread.
        if line.utf8.contains(where: { $0 == 0x0A || $0 == 0x0D || $0 == 0x00 }) {
            throw ConsoleError.containsNewline
        }
        let count = line.utf8.count
        guard count > 0, count <= Self.maxBytes else { throw ConsoleError.lineTooLong }
        self.line = line
    }

    private init(trusted line: String) { self.line = line }

    public static let status = ConsoleCommand(trusted: "status")
    public static let phone = ConsoleCommand(trusted: "phone")
    public static let wifiList = ConsoleCommand(trusted: "wifi list")

    public static func get(_ key: String) throws -> ConsoleCommand { try .init(raw: "get \(key)") }

    /// A line that only reads, so running it twice changes nothing. The
    /// firmware still runs a line it timed out on as busy, so only these are
    /// safe to resend after `@error device busy`.
    public var isReadOnly: Bool {
        line == "status" || line == "phone" || line == "wifi list" || line.hasPrefix("get ")
    }

    /// `set` takes the rest of the line as the value, unquoted.
    public static func set(_ key: String, _ value: String) throws -> ConsoleCommand {
        try .init(raw: "set \(key) \(value)")
    }

    public static func wifiAdd(ssid: String, password: String?) throws -> ConsoleCommand {
        var line = "wifi add \(quote(ssid))"
        if let password, !password.isEmpty { line += " \(quote(password))" }
        return try .init(raw: line)
    }

    public static func wifiJoin(ssid: String) throws -> ConsoleCommand { try .init(raw: "wifi join \(quote(ssid))") }
    public static func wifiForget(ssid: String) throws -> ConsoleCommand { try .init(raw: "wifi forget \(quote(ssid))") }

    /// The firmware's `quote_arg` (hg/console_args.hpp): double quotes, with
    /// backslash before `\` and `"`.
    public static func quote(_ value: String) -> String {
        var out = "\""
        for c in value.unicodeScalars {
            if c == "\\" || c == "\"" { out.append("\\") }
            out.unicodeScalars.append(c)
        }
        return out + "\""
    }
}
