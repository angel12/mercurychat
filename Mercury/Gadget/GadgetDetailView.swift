#if os(iOS)
    import GadgetCore
    import SwiftUI

    struct GadgetDetailView: View {
        let id: UUID
        @Environment(GadgetManager.self) private var gadgets
        @Environment(\.dismiss) private var dismiss
        @State private var settings: [String: String] = [:]
        @State private var wifi: WifiList?
        @State private var error: String?
        @State private var newSSID = ""
        @State private var newPassword = ""

        private static let settingKeys = ["name", "volume", "brightness", "talk_mode", "screen_timeout", "language", "server"]

        var body: some View {
            let entry = gadgets.entry(id)
            Form {
                if let entry { statusSection(entry) }
                if entry?.connection == .connected {
                    settingsSection
                    wifiSection
                    Section { NavigationLink("Console") { GadgetConsoleView(id: id) } }
                }
                if let error { Section { Text(error).foregroundStyle(.red) } }
                Section {
                    Button("Forget Gadget", role: .destructive) { gadgets.forget(id); dismiss() }
                } footer: {
                    Text("Also forget it in Settings › Bluetooth, and run `phone forget` on the gadget, to remove the pairing.")
                }
            }
            .navigationTitle(entry?.known.name ?? "Gadget")
            .task { await load() }
            .refreshable { await load() }
        }

        private func statusSection(_ entry: GadgetManager.Entry) -> some View {
            Section("Status") {
                LabeledContent("Connection", value: GadgetRow(entry: entry).detailText)
                if let s = entry.status {
                    LabeledContent("Board", value: s.board)
                    LabeledContent("Firmware", value: s.firmware)
                    LabeledContent("Hermes", value: s.server.isEmpty ? "Not set" : s.server)
                    if let code = s.pairingCode {
                        LabeledContent("Approve with", value: "hermes pairing approve gadget \(code)").textSelection(.enabled)
                    }
                }
                if entry.connection != .connected { Button("Connect") { Task { await gadgets.connect(id); await load() } } }
            }
        }

        private var settingsSection: some View {
            Section("Settings") {
                TextField("Name", text: binding("name")).onSubmit { save("name") }
                LabeledContent("Volume") {
                    Slider(value: number("volume"), in: 0...100, step: 5, onEditingChanged: { if !$0 { save("volume") } })
                }
                LabeledContent("Brightness") {
                    Slider(value: number("brightness"), in: 5...100, step: 5, onEditingChanged: { if !$0 { save("brightness") } })
                }
                Picker("Talk", selection: binding("talk_mode")) {
                    Text("Hold to talk").tag("hold")
                    Text("Tap to talk").tag("tap")
                }
                .onChange(of: settings["talk_mode"]) { old, _ in if old != nil { save("talk_mode") } }
                Picker("Screen timeout", selection: binding("screen_timeout")) {
                    ForEach(["0", "30", "60", "120", "300"], id: \.self) { Text($0 == "0" ? "Off" : "\($0) s").tag($0) }
                }
                .onChange(of: settings["screen_timeout"]) { old, _ in if old != nil { save("screen_timeout") } }
                Picker("Language", selection: binding("language")) {
                    ForEach(["auto", "en", "es", "de"], id: \.self) { Text($0).tag($0) }
                }
                .onChange(of: settings["language"]) { old, _ in if old != nil { save("language") } }
                TextField("Hermes address", text: binding("server"))
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    .onSubmit {
                        Task {
                            do { _ = try await gadgets.setServer(settings["server"] ?? "", on: id) }
                            catch { self.error = GadgetText.error(error) }
                        }
                    }
            }
        }

        private var wifiSection: some View {
            Section("Wi-Fi") {
                ForEach(wifi?.networks ?? []) { net in
                    HStack {
                        Text(net.ssid)
                        Spacer()
                        if net.ssid == wifi?.current { Image(systemName: "checkmark") }
                    }
                    .swipeActions {
                        Button("Forget", role: .destructive) { act { try await gadgets.forgetWifi(net.ssid, on: id) } }
                        Button("Join") { act { _ = try await gadgets.send(.wifiJoin(ssid: net.ssid), to: id).requireOK() } }
                    }
                }
                TextField("Add network", text: $newSSID).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Password", text: $newPassword)
                Button("Add and join") {
                    act {
                        _ = try await gadgets.joinWifi(ssid: newSSID, password: newPassword, on: id)
                        newSSID = ""
                        newPassword = ""
                    }
                }
                .disabled(newSSID.isEmpty)
            }
        }

        private func binding(_ key: String) -> Binding<String> {
            Binding(get: { settings[key] ?? "" }, set: { settings[key] = $0 })
        }

        private func number(_ key: String) -> Binding<Double> {
            Binding(get: { Double(settings[key] ?? "") ?? 0 }, set: { settings[key] = String(Int($0)) })
        }

        private func save(_ key: String) {
            act { try await gadgets.apply(key, settings[key] ?? "", on: id) }
        }

        private func act(_ work: @escaping @MainActor () async throws -> Void) {
            Task {
                error = nil
                do { try await work(); await loadWifi() } catch { self.error = GadgetText.error(error) }
            }
        }

        private func load() async {
            if gadgets.entry(id)?.connection != .connected { await gadgets.connect(id) }
            guard gadgets.entry(id)?.connection == .connected else { return }
            do {
                try await gadgets.refreshStatus(id)
                var loaded: [String: String] = [:]
                for key in Self.settingKeys { loaded[key] = try await gadgets.setting(key, on: id) }
                settings = loaded
                await loadWifi()
            } catch {
                self.error = GadgetText.error(error)
            }
        }

        private func loadWifi() async { wifi = try? await gadgets.wifiNetworks(on: id) }
    }
#endif
