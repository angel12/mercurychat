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
        @State private var busy = false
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
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
                .onAppear { gadgets.startScanning() }
                .onDisappear { gadgets.stopScanning() }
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

        private var wifiStep: some View {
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
                TextField("ws://192.168.1.20:8765/gadget", text: $server)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                Button("Connect to Hermes") {
                    run { try await finish(gadgets.setServer(server, on: id!), next: nil) }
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
                }
                .task {
                    guard let id else { return }
                    do { step = .result(try await gadgets.waitForApproval(id)) }
                    catch is CancellationError {}
                    catch {
                        // Leave the spinner for the failure screen and its retry buttons.
                        let phase = gadgets.entry(id)?.status?.phase ?? .handshake
                        step = .result(.failed(phase: phase, reason: GadgetText.error(error)))
                    }
                }
            case .networkUp:
                // `finish` moves on to the server step, so this shows only briefly.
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
                gadgets.startScanning()
                throw error
            }
            id = newID
            let status = gadgets.entry(newID)?.status
            server = status?.server ?? ""
            if let status, status.phase == .online && status.paired { step = .result(.online) }
            else if status?.network == true { step = .server }
            else { step = .wifi }
        }

        /// A failed Wi-Fi join shows the result screen; success (on Wi-Fi, or
        /// already with Hermes) moves on to `next`.
        private func finish(_ outcome: ProvisionOutcome, next: Step?) {
            if case .failed = outcome { step = .result(outcome); return }
            if outcome == .online { step = .result(.online); return }
            step = next ?? .result(outcome)
        }

        private func run(_ work: @escaping @MainActor () async throws -> Void) {
            error = nil
            busy = true
            Task {
                defer { busy = false }
                do { try await work() } catch { self.error = GadgetText.error(error) }
            }
        }
    }
#endif
