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
        @State private var refreshError: String?
        @State private var notice: String?
        @State private var busy = false
        @State private var newSSID = ""
        @State private var newPassword = ""

        private static let settingKeys = ["name", "volume", "brightness", "talk_mode", "screen_timeout", "language", "server", "link"]

        var body: some View {
            let entry = gadgets.entry(id)
            Form {
                if let entry { statusSection(entry) }
                if entry?.connection == .connected {
                    settingsSection
                    wifiSection
                    Section { NavigationLink("Console") { GadgetConsoleView(id: id) } }
                }
                if busy { Section { HStack { ProgressView(); Text("Waiting for the gadget…") } } }
                if let notice { Section { Text(notice) } }
                if let error { Section { Text(error).foregroundStyle(.red) } }
                if let refreshError { Section { Text(refreshError).foregroundStyle(.red) } }
                Section {
                    Button("Forget Gadget", role: .destructive) { gadgets.forget(id); dismiss() }
                } footer: {
                    Text("Also forget it in Settings › Bluetooth, and run `phone forget` on the gadget, to remove the pairing.")
                }
            }
            .disabled(busy)
            .navigationTitle(entry?.known.name ?? "Gadget")
            .task { await load() }
            .refreshable { if !busy { await load() } }
        }

        private func statusSection(_ entry: GadgetManager.Entry) -> some View {
            Section("Status") {
                LabeledContent("Connection", value: GadgetRow(entry: entry).detailText)
                if let s = entry.status {
                    LabeledContent("Board", value: s.board)
                    LabeledContent("Firmware", value: s.firmware)
                    LabeledContent("Hermes", value: s.server.isEmpty ? "Not set" : s.server)
                    if let relay = s.relay {
                        LabeledContent("Phone relay", value: GadgetManager.relaySummary(relay, phone: entry.relayState))
                        let lastError = entry.relayError ?? (relay.lastError.isEmpty ? nil : relay.lastError)
                        if let lastError { LabeledContent("Last relay error", value: lastError) }
                    }
                    if let fault = s.error { LabeledContent("Error", value: fault).foregroundStyle(.red) }
                    if let code = s.pairingCode {
                        LabeledContent("Approve with", value: "hermes pairing approve gadget \(code)").textSelection(.enabled)
                    }
                }
                if entry.connection != .connected { Button("Connect") { Task { await load() } } }
            }
        }

        private var localOnly: Set<String> { gadgets.entry(id)?.localOnly ?? [] }

        private var settingsSection: some View {
            Section {
                TextField("Name", text: binding("name")).onSubmit {
                    // An empty name would erase the key and reset it to the default.
                    guard !(settings["name"] ?? "").trimmingCharacters(in: .whitespaces).isEmpty else { return }
                    save("name")
                }
                LabeledContent("Volume") {
                    Slider(value: number("volume"), in: 0...100, step: 5, onEditingChanged: { if !$0 { save("volume") } })
                }
                LabeledContent("Brightness") {
                    Slider(value: number("brightness"), in: 5...100, step: 5, onEditingChanged: { if !$0 { save("brightness") } })
                }
                // Pickers save from their bindings, so only a user's pick is sent,
                // never a value `load()` just read from the gadget.
                Picker("Talk", selection: binding("talk_mode", saving: true)) {
                    Text("Hold to talk").tag("hold")
                    Text("Tap to talk").tag("tap")
                }
                Picker("Screen timeout", selection: binding("screen_timeout", saving: true)) {
                    ForEach(["0", "30", "60", "120", "300"], id: \.self) { Text($0 == "0" ? "Off" : "\($0) s").tag($0) }
                }
                Picker("Language", selection: binding("language", saving: true)) {
                    ForEach(["auto", "en", "es", "de"], id: \.self) { Text($0).tag($0) }
                }
                if gadgets.entry(id)?.status?.relay != nil {
                    if localOnly.contains("link") {
                        LabeledContent("Reach Hermes", value: Self.linkLabels[settings["link"] ?? ""] ?? settings["link"] ?? "")
                    } else {
                        Picker("Reach Hermes", selection: binding("link", saving: true)) {
                            ForEach(["auto", "wifi", "phone"], id: \.self) { Text(Self.linkLabels[$0]!).tag($0) }
                        }
                    }
                }
                if localOnly.contains("server") {
                    LabeledContent("Hermes address", value: settings["server"] ?? "").textSelection(.enabled)
                } else {
                    TextField("Hermes address", text: binding("server"))
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        .onSubmit { provision { (try await gadgets.setServer(settings["server"] ?? "", on: id), nil) } }
                }
            } header: {
                Text("Settings")
            } footer: {
                if let note = Self.usbNote(localOnly) { Text(note) }
            }
        }

        private static let linkLabels = ["auto": "Wi-Fi, or this iPhone", "wifi": "Wi-Fi only", "phone": "This iPhone only"]

        /// Where to change what this gadget won't take from a phone.
        static func usbNote(_ localOnly: Set<String>) -> String? {
            var commands: [String] = []
            if localOnly.contains("server") { commands.append("`set server <address>`") }
            if localOnly.contains("link") { commands.append("`set link auto`, `wifi` or `phone`") }
            guard !commands.isEmpty else { return nil }
            return "This gadget changes these only over its USB console: \(commands.joined(separator: "; "))."
        }

        private var wifiSection: some View {
            let readOnly = localOnly.contains("wifi")
            return Section {
                ForEach(wifi?.networks ?? []) { net in
                    HStack {
                        Text(net.ssid)
                        Spacer()
                        if net.ssid == wifi?.current { Image(systemName: "checkmark") }
                    }
                    .swipeActions {
                        if !readOnly {
                            Button("Forget", role: .destructive) { act { try await gadgets.forgetWifi(net.ssid, on: id) } }
                            Button("Join") { act { try await gadgets.joinSavedWifi(net.ssid, on: id) } }
                        }
                    }
                }
                if !readOnly {
                    TextField("Add network", text: $newSSID).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Password", text: $newPassword)
                    Button("Add and join") {
                        let ssid = newSSID
                        provision {
                            let outcome = try await gadgets.joinWifi(ssid: ssid, password: newPassword, on: id)
                            newSSID = ""
                            newPassword = ""
                            return (outcome, ssid)
                        }
                    }
                    .disabled(newSSID.isEmpty)
                }
            } header: {
                Text("Wi-Fi")
            } footer: {
                if readOnly { Text(GadgetText.wifiOnGadget) }
            }
        }

        /// `saving` sends the new value to the gadget when the user changes it.
        private func binding(_ key: String, saving: Bool = false) -> Binding<String> {
            Binding(
                get: { settings[key] ?? "" },
                set: {
                    let changed = settings[key] != $0
                    settings[key] = $0
                    if saving, changed { save(key) }
                })
        }

        private func number(_ key: String) -> Binding<Double> {
            Binding(get: { Double(settings[key] ?? "") ?? 0 }, set: { settings[key] = String(Int($0)) })
        }

        private func save(_ key: String) {
            Task {
                error = nil
                do { try await gadgets.apply(key, settings[key] ?? "", on: id) } catch {
                    self.error = GadgetText.error(error)
                    await reread(key)
                }
            }
        }

        /// Shows the gadget's own value again after it refused a change.
        private func reread(_ key: String) async {
            if let value = try? await gadgets.setting(key, on: id) { settings[key] = value }
        }

        /// Runs a Wi-Fi or server change, which can take up to 45 s, with a
        /// progress row, and reports where the gadget ended up. `ssid` names a
        /// network just joined, for the `.networkUp` notice.
        private func provision(_ work: @escaping @MainActor () async throws -> (ProvisionOutcome, String?)) {
            guard !busy else { return }
            busy = true
            Task {
                error = nil
                notice = nil
                defer { busy = false }
                do {
                    let (outcome, ssid) = try await work()
                    switch outcome {
                    case .online: notice = "The gadget is online with Hermes."
                    case .networkUp: notice = ssid.map { "Joined \($0)." } ?? "The gadget is on Wi-Fi."
                    case .needsHermesApproval: notice = "Check Status for the current Hermes approval code."
                    case .failed(let phase, let reason):
                        error = "The gadget didn't reach Hermes (\(String(describing: phase))\(reason.map { ": \($0)" } ?? ""))."
                    }
                    await load()
                } catch {
                    self.error = GadgetText.error(error)
                    await reread("server")
                }
            }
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
            var firstError: Error?
            do { try await gadgets.refreshStatus(id) } catch { firstError = error }
            // Each key on its own: firmware that lacks one (`@error unknown key`)
            // still shows the rest.
            var loaded: [String: String] = [:]
            for key in Self.settingKeys {
                guard gadgets.entry(id)?.connection == .connected else { break }
                do {
                    loaded[key] = try await gadgets.setting(key, on: id)
                } catch ConsoleError.device(_) {
                    continue
                } catch {
                    firstError = firstError ?? error
                }
            }
            settings = loaded
            await loadWifi()
            refreshError = firstError.map(GadgetText.error)
        }

        private func loadWifi() async { wifi = try? await gadgets.wifiNetworks(on: id) }
    }
#endif
