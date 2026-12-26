import Testing

@testable import GadgetCore

@Suite("console")
struct ConsoleTests {
    @Test(arguments: [
        ("@ok wifi_ssid", ConsoleReply.ok("wifi_ssid")),
        ("@ok", .ok("")),
        ("@error device busy", .error("device busy")),
        ("@status {\"phase\":\"online\"}", .tagged(tag: "status", body: "{\"phase\":\"online\"}")),
        ("@value {\"key\":\"volume\",\"value\":\"80\"}", .tagged(tag: "value", body: "{\"key\":\"volume\",\"value\":\"80\"}")),
        ("@ok wifi add\n", .ok("wifi add")),
        ("hello", .text("hello")),
    ])
    func parses(_ line: String, _ expected: ConsoleReply) {
        #expect(ConsoleReply(parsing: line) == expected)
    }

    @Test func busyIsDetected() {
        #expect(ConsoleReply.error("device busy").isBusy)
        #expect(!ConsoleReply.error("unknown key").isBusy)
    }

    @Test func requireOK() throws {
        try ConsoleReply.ok("x").requireOK()
        #expect(throws: ConsoleError.device("unknown key")) { try ConsoleReply.error("unknown key").requireOK() }
        #expect(throws: ConsoleError.unexpectedReply(.text("?"))) { try ConsoleReply.text("?").requireOK() }
    }

    @Test func localOnlyRefusals() {
        // The firmware's refusals of phone commands (app.cpp, Bluetooth console).
        for message in [
            "gateway configuration requires USB", "Wi-Fi configuration requires USB", "reset requires USB",
            "Wi-Fi setup requires the watch or USB",
        ] {
            #expect(ConsoleReply.error(message).isLocalOnlyRefusal)
            #expect(throws: ConsoleError.localOnly(message)) { try ConsoleReply.error(message).requireOK() }
        }
        // Retry hints and other errors stay device errors.
        for message in ["phone forget: bond removal unconfirmed; restart and retry over USB", "unknown key", "device busy"] {
            #expect(!ConsoleReply.error(message).isLocalOnlyRefusal)
            #expect(throws: ConsoleError.device(message)) { try ConsoleReply.error(message).requireOK() }
        }
        #expect(!ConsoleReply.ok("requires USB").isLocalOnlyRefusal)
    }

    @Test func quotesLikeTheFirmware() {
        #expect(ConsoleCommand.quote("My Wifi") == "\"My Wifi\"")
        #expect(ConsoleCommand.quote("a\"b\\c") == "\"a\\\"b\\\\c\"")
    }

    @Test func quotesScalarsEvenWhenCombinedWithAnAccent() throws {
        let value = "\"\u{301}\\\u{301}"
        let quoted = "\"\\\"\u{301}\\\\\u{301}\""
        #expect(try ConsoleCommand.wifiJoin(ssid: value).line == "wifi join " + quoted)
        #expect(try ConsoleCommand.wifiForget(ssid: value).line == "wifi forget " + quoted)
        #expect(try ConsoleCommand.wifiAdd(ssid: value, password: value).line == "wifi add " + quoted + " " + quoted)
        #expect(throws: ConsoleError.lineTooLong) {
            try ConsoleCommand.wifiJoin(ssid: String(repeating: value, count: 31))
        }
    }

    @Test func buildsCommands() throws {
        #expect(ConsoleCommand.status.line == "status")
        #expect(try ConsoleCommand.get("volume").line == "get volume")
        #expect(try ConsoleCommand.set("name", "Desk Gadget").line == "set name Desk Gadget")
        #expect(try ConsoleCommand.wifiAdd(ssid: "My Wifi", password: "p w").line == "wifi add \"My Wifi\" \"p w\"")
        #expect(try ConsoleCommand.wifiAdd(ssid: "Open", password: nil).line == "wifi add \"Open\"")
        #expect(try ConsoleCommand.wifiAdd(ssid: "Open", password: "").line == "wifi add \"Open\"")
        #expect(try ConsoleCommand.wifiJoin(ssid: "Home").line == "wifi join \"Home\"")
        #expect(try ConsoleCommand.wifiForget(ssid: "Home").line == "wifi forget \"Home\"")
    }

    @Test func onlyReadsAreReadOnly() throws {
        #expect(ConsoleCommand.status.isReadOnly && ConsoleCommand.wifiList.isReadOnly && ConsoleCommand.phone.isReadOnly)
        #expect(try ConsoleCommand.get("volume").isReadOnly)
        #expect(try !ConsoleCommand.set("volume", "80").isReadOnly)
        #expect(try !ConsoleCommand.wifiJoin(ssid: "Home").isReadOnly)
        #expect(try !ConsoleCommand(raw: "wifi listen").isReadOnly)
        #expect(try !ConsoleCommand(raw: "getaway").isReadOnly)
    }

    @Test func rejectsBadLines() {
        #expect(throws: ConsoleError.containsNewline) { try ConsoleCommand(raw: "status\nfactory-reset") }
        #expect(throws: ConsoleError.containsNewline) { try ConsoleCommand.set("name", "a\rb") }
        #expect(throws: ConsoleError.containsNewline) { try ConsoleCommand(raw: "status\r\nfactory-reset") }
        #expect(throws: ConsoleError.containsNewline) { try ConsoleCommand.set("name", "a\r\nb") }
        // A NUL would end the firmware's C string early: rejected as a line break.
        #expect(throws: ConsoleError.containsNewline) { try ConsoleCommand(raw: "status\u{0}factory-reset") }
        #expect(throws: ConsoleError.containsNewline) { try ConsoleCommand.set("name", "a\u{0}") }
        #expect(throws: ConsoleError.lineTooLong) { try ConsoleCommand(raw: String(repeating: "x", count: 257)) }
        #expect(throws: ConsoleError.lineTooLong) { try ConsoleCommand(raw: "") }
        // 128 two-byte characters = 256 bytes is allowed; one more is not.
        #expect(throws: Never.self) { try ConsoleCommand(raw: String(repeating: "é", count: 128)) }
        #expect(throws: ConsoleError.lineTooLong) { try ConsoleCommand(raw: "x" + String(repeating: "é", count: 128)) }
    }
}
