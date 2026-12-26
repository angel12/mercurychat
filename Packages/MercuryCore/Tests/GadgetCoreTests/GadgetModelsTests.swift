import Testing

@testable import GadgetCore

@Suite("gadget models")
struct GadgetModelsTests {
    static let status = """
        {"device_id":"hg-1a2b","name":"Desk","board":"lilygo-tdeck-plus","firmware":"0.9.1",\
        "phase":"handshake","screen":"pairing","paired":false,"profile":"","server":"ws://192.168.1.20:8765/gadget",\
        "network":true,"display_sleeping":false,"language":"en","pairing_code":"ABCD2345",\
        "phone":{"paired":1,"connected":true,"pairing":false}}
        """

    @Test func decodesStatus() throws {
        let s = try ConsoleReply.tagged(tag: "status", body: Self.status).decode(GadgetStatus.self, tag: "status")
        #expect(s.deviceID == "hg-1a2b")
        #expect(s.phase == .handshake)
        #expect(!s.paired)
        #expect(s.server == "ws://192.168.1.20:8765/gadget")
        #expect(s.pairingCode == "ABCD2345")
        #expect(s.unpairedReason == nil)
        #expect(s.phone == PhoneState(paired: 1, connected: true, pairing: false))
    }

    @Test func decodesNoNetworkWithoutOptionals() throws {
        let body = """
            {"device_id":"d","name":"","board":"b","firmware":"f","phase":"no_network","screen":"idle",\
            "paired":true,"server":"","network":false}
            """
        let s = try ConsoleReply.tagged(tag: "status", body: body).decode(GadgetStatus.self, tag: "status")
        #expect(s.phase == .noNetwork)
        #expect(s.phone == nil && s.pairingCode == nil && s.error == nil)
    }

    @Test func decodesFirmwareError() throws {
        let body = """
            {"device_id":"d","name":"","board":"b","firmware":"f","phase":"boot","screen":"error",\
            "paired":false,"server":"","network":false,"error":"display init failed"}
            """
        let s = try ConsoleReply.tagged(tag: "status", body: body).decode(GadgetStatus.self, tag: "status")
        #expect(s.error == "display init failed")
    }

    @Test func decodesWifiAndValue() throws {
        let wifi = try ConsoleReply.tagged(
            tag: "wifi", body: #"{"networks":[{"ssid":"Home","tested":true,"open":false}],"max":5,"current":"Home"}"#
        ).decode(WifiList.self, tag: "wifi")
        #expect(wifi.networks.map(\.ssid) == ["Home"] && wifi.max == 5 && wifi.current == "Home")
        let v = try ConsoleReply.tagged(tag: "value", body: #"{"key":"volume","value":"80"}"#)
            .decode(SettingValue.self, tag: "value")
        #expect(v == SettingValue(key: "volume", value: "80"))
    }

    @Test func wrongTagOrErrorThrows() {
        let wrong = ConsoleReply.tagged(tag: "wifi", body: #"{"key":"volume","value":"80"}"#)
        #expect(throws: ConsoleError.unexpectedReply(wrong)) {
            try wrong.decode(SettingValue.self, tag: "value")
        }
        #expect(throws: ConsoleError.device("unknown key")) {
            try ConsoleReply.error("unknown key").decode(SettingValue.self, tag: "value")
        }
        #expect(throws: ConsoleError.unexpectedReply(.ok("x"))) {
            try ConsoleReply.ok("x").decode(SettingValue.self, tag: "value")
        }
    }

    @Test func decodesTheRelayObject() throws {
        let line = #"@status {"device_id":"hg-0000000000000000","name":"Watch","board":"esp32s3-touch-amoled-2.06","firmware":"0.7.0","phase":"online","screen":"ready","paired":true,"profile":"default","server":"ws://192.168.1.10:8765/gadget","network":true,"display_sleeping":false,"language":"en","language_auto":false,"power":{"available":true,"battery_present":true,"battery_mv":4197,"battery_percent":78,"charging":true,"external_power":true},"phone":{"paired":1,"connected":false,"pairing":false},"relay":{"link":"auto","active":false,"since_ms":0,"last_error":"","encode_max_us":0}}"#
        let status = try ConsoleReply(parsing: line).decode(GadgetStatus.self, tag: "status")
        #expect(status.relay == RelayStatus(link: "auto", active: false, sinceMs: 0, lastError: "", encodeMaxUs: 0))
        #expect(status.server == "ws://192.168.1.10:8765/gadget")
    }

    @Test func relayIsAbsentOnOlderFirmware() throws {
        let line = #"@status {"device_id":"hg-1","name":"Desk","board":"lilygo-tdeck-plus","firmware":"0.9.1","phase":"online","screen":"idle","paired":true,"server":"ws://10.0.0.2:8765/gadget","network":true}"#
        #expect(try ConsoleReply(parsing: line).decode(GadgetStatus.self, tag: "status").relay == nil)
    }
}
