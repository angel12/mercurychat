#if os(iOS)
    import GadgetCore
    import SwiftUI

    /// Add a gadget: scan → pair → Wi-Fi → Hermes address → reach Hermes.
    struct GadgetSetupView: View {
        @Environment(GadgetManager.self) private var gadgets
        @Environment(\.dismiss) private var dismiss

        enum Step: Equatable { case scan, wifi, server, result(ProvisionOutcome) }
        @State private var step: Step = .scan
        @State private var id: UUID?
        @State private var operation: Task<Void, Never>?
        private var busy: Bool { operation != nil }
        @State private var error: String?
        @State private var ssid = ""
        @State private var password = ""
        @State private var server = ""

        var body: some View {
            NavigationStack {
                Form {
                    switch step {
                    case .scan: scanStep
                    case .wifi: wifiStep
                    case .server: serverStep
                    case .result(let outcome): resultStep(outcome)
                    }
                    if let error { Section { Text(error).foregroundStyle(.red) } }
                }
                .disabled(busy)
                .overlay { if busy { ProgressView() } }
                .navigationTitle("Add Gadget")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { stopSetup(); dismiss() } } }
                .onAppear { gadgets.startScanning() }
                .onDisappear { stopSetup() }
            }
        }

        private var scanStep: some View {
            Group {
                Section {
                    Text("On the gadget, open Settings › Phone app. It shows a six-digit code for two minutes; iOS asks for it when you pick the gadget below.")
                }
                Section("Nearby") {
                    if gadgets.discovered.isEmpty { HStack { ProgressView(); Text("Looking for gadgets…") } }
                    ForEach(gadgets.discovered) { found in
                        Button(found.name) { run { try await pair(found) } }
                    }
                }
            }
        }

        private var localOnly: Set<String> { id.flatMap { gadgets.entry($0)?.localOnly } ?? [] }

        @ViewBuilder private var wifiStep: some View {
            if localOnly.contains("wifi") {
                Section("Wi-Fi (2.4 GHz)") { Text(GadgetText.wifiOnGadget) }
                Section {
                    Button("Check again") {
                        run {
                            let status = try await gadgets.refreshStatus(id!)
                            try Task.checkCancellation()
                            if let outcome = ProvisionOutcome.current(status) { finish(outcome, next: .server) }
                            else { error = "The gadget isn't on Wi-Fi yet." }
                        }
                    }
                    Button("Skip: it already has Wi-Fi") { step = .server }
                }
            } else {
                wifiForm
            }
        }

        private var wifiForm: some View {
            Group {
                Section("Wi-Fi (2.4 GHz)") {
                    TextField("Network name", text: $ssid).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Password (empty for an open network)", text: $password)
                }
                Section {
                    Button("Join") {
                        run { try await finish(gadgets.joinWifi(ssid: ssid, password: password, on: id!), next: .server) }
                    }
                    Button("Skip: it already has Wi-Fi") { step = .server }
                } footer: {
                    Text("To use this iPhone's Personal Hotspot, turn on Maximize Compatibility (Settings › Personal Hotspot) so it uses 2.4 GHz. Its name is your iPhone's name in Settings › General › About.")
                }
            }
        }

        private var serverStep: some View {
            Section {
                if localOnly.contains("server") {
                    Text("This gadget takes its Hermes address only over USB. Connect it to a computer, open its console (`hermes-gadget console`), and run:")
                    Text("set server \(server.isEmpty ? "<address>" : server)").font(.body.monospaced()).textSelection(.enabled)
                    Button("Check again") {
                        run { finish(try await gadgets.waitForHermes(id!, timeout: GadgetManager.provisionTimeout), next: nil) }
                    }
                } else {
                    TextField("ws://192.168.1.20:8765/gadget", text: $server)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    Button("Connect to Hermes") {
                        run { try await finish(gadgets.setServer(server, on: id!), next: nil) }
                    }
                }
            } header: {
                Text("Hermes address")
            } footer: {
                Text("Run `hermes gadget info` on the Hermes computer for this address.")
            }
        }

        @ViewBuilder private func resultStep(_ outcome: ProvisionOutcome) -> some View {
            switch outcome {
            case .online:
                Section { Label("Your gadget is online with Hermes.", systemImage: "checkmark.circle.fill") }
                Section { Button("Done") { dismiss() } }
            case .needsHermesApproval(let code):
                Section("Approve on the Hermes computer") {
                    Text("hermes pairing approve gadget \(code)").font(.body.monospaced()).textSelection(.enabled)
                    HStack { ProgressView(); Text("Waiting for approval…") }
                    Button("Change Wi-Fi") { step = .wifi }
                    Button("Change Hermes address") { step = .server }
                }
                .onChange(of: id.flatMap { gadgets.entry($0)?.status?.pairingCode }) { _, latest in
                    if let latest { step = .result(.needsHermesApproval(code: latest)) }
                }
                .task {
                    guard let id else { return }
                    do {
                        let outcome = try await gadgets.waitForApproval(id)
                        try Task.checkCancellation()
                        step = .result(outcome)
                    } catch is CancellationError {
                    } catch {
                        guard !Task.isCancelled else { return }
                        // Leave the spinner for the failure screen and its retry buttons.
                        let phase = gadgets.entry(id)?.status?.phase ?? .handshake
                        step = .result(.failed(phase: phase, reason: GadgetText.error(error)))
                    }
                }
            case .networkUp:
                Section { Label("The gadget is on Wi-Fi.", systemImage: "wifi") }
            case .failed(let phase, let reason):
                Section {
                    Label("The gadget didn't reach Hermes (\(String(describing: phase))\(reason.map { ": \($0)" } ?? "")).", systemImage: "exclamationmark.triangle")
                    Button("Change Wi-Fi") { step = .wifi }
                    Button("Change Hermes address") { step = .server }
                }
            }
        }

        private func pair(_ found: DiscoveredGadget) async throws {
            let newID: UUID
            do { newID = try await gadgets.pair(found) } catch {
                if !Task.isCancelled { gadgets.startScanning() }
                throw error
            }
            try Task.checkCancellation()
            id = newID
            let status = gadgets.entry(newID)?.status
            server = status?.server ?? ""
            if let outcome = status.flatMap(ProvisionOutcome.current) { finish(outcome, next: .server) }
            else { step = .wifi }
        }

        /// Only `.networkUp` (on Wi-Fi, not yet with Hermes) moves on to
        /// `next`; online, an approval code or a failure shows its result.
        private func finish(_ outcome: ProvisionOutcome, next: Step?) {
            guard !Task.isCancelled else { return }
            if outcome == .networkUp, let next { step = next } else { step = .result(outcome) }
        }

        private func stopSetup() {
            operation?.cancel()
            operation = nil
            gadgets.stopScanning()
        }

        private func run(_ work: @escaping @MainActor () async throws -> Void) {
            guard !busy else { return }
            error = nil
            operation = Task {
                guard !Task.isCancelled else { return }
                do { try await work() } catch {
                    if !Task.isCancelled { self.error = GadgetText.error(error) }
                }
                if !Task.isCancelled { operation = nil }
            }
        }
    }
#endif
