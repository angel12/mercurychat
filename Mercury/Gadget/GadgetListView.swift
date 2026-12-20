#if os(iOS)
    import GadgetCore
    import SwiftUI

    struct GadgetListView: View {
        @Environment(GadgetManager.self) private var gadgets
        @Environment(\.dismiss) private var dismiss
        @Environment(\.openURL) private var openURL
        @State private var addShown = false

        var body: some View {
            NavigationStack {
                List {
                    radioSection
                    Section {
                        ForEach(gadgets.gadgets) { entry in
                            NavigationLink(value: entry.id) { GadgetRow(entry: entry) }
                        }
                        .onDelete { offsets in offsets.map { gadgets.gadgets[$0].id }.forEach(gadgets.forget) }
                        Button("Add Gadget", systemImage: "plus") { addShown = true }
                            .disabled(gadgets.centralState != .poweredOn)
                    } footer: {
                        Text("Hermes Gadgets with Bluetooth, such as the LilyGO T-Deck Plus.")
                    }
                }
                .navigationTitle("Gadgets")
                .navigationDestination(for: UUID.self) { GadgetDetailView(id: $0) }
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
                .sheet(isPresented: $addShown) { GadgetSetupView() }
                // First use asks for Bluetooth permission here, not at launch.
                .onAppear { gadgets.activateBluetooth() }
            }
        }

        @ViewBuilder private var radioSection: some View {
            switch gadgets.centralState {
            case .poweredOn, .unknown:
                EmptyView()
            case .poweredOff:
                Section { Label("Bluetooth is off. Turn it on in Control Center.", systemImage: "exclamationmark.triangle") }
            case .unauthorized:
                Section {
                    Label("Mercury Chat isn't allowed to use Bluetooth.", systemImage: "hand.raised")
                    Button("Open Settings") { openURL(URL(string: "app-settings:")!) }
                }
            case .unsupported:
                Section { Label("This device doesn't support Bluetooth LE.", systemImage: "xmark.octagon") }
            }
        }
    }

    struct GadgetRow: View {
        let entry: GadgetManager.Entry

        var body: some View {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.known.name).font(.body)
                Text(detailText).font(.caption).foregroundStyle(.secondary)
            }
        }

        var detailText: String {
            switch entry.connection {
            case .connected: entry.status.map { GadgetText.phase($0) } ?? "Connected"
            case .connecting: "Connecting…"
            case .disconnected: "Not connected"
            case .needsRepair: "Pair again"
            case .failed(let message): message
            }
        }
    }

    enum GadgetText {
        static func phase(_ s: GadgetStatus) -> String {
            switch s.phase {
            case .online: s.paired ? "Online with Hermes" : "Waiting for Hermes approval"
            case .handshake: s.pairingCode != nil ? "Waiting for Hermes approval" : "Signing in to Hermes"
            case .connecting: "Connecting to Hermes"
            case .noNetwork: "No Wi-Fi"
            case .boot: "Starting"
            }
        }

        /// For a gadget that won't take Wi-Fi changes from a phone.
        static let wifiOnGadget =
            "This gadget joins Wi-Fi only from its own settings: on the gadget, open Settings › Wi-Fi setup and follow the screen. Or use its USB console: `wifi add \"name\" \"password\"`, then `wifi join \"name\"`."

        static func error(_ error: Error) -> String {
            if let console = error as? ConsoleError {
                switch console {
                case .authenticationRequired:
                    return "The gadget didn't accept this iPhone. Open Phone app pairing on the gadget and try again."
                case .timeout: return "The gadget didn't answer."
                case .notConnected, .disconnected: return "The gadget isn't connected."
                case .device(let message): return message
                case .localOnly: return "The gadget takes that only from its own settings or its USB console, not from a phone."
                case .lineTooLong: return "That line is longer than 256 bytes."
                case .containsNewline: return "Send one line at a time."
                case .unexpectedReply(let reply): return "Unexpected reply: \(reply)"
                }
            }
            if let input = error as? GadgetInputError {
                switch input {
                case .invalidServer: return "Enter a ws:// or wss:// address, such as ws://192.168.1.20:8765/gadget."
                case .emptySSID: return "Enter the network name."
                case .outOfRange(let key): return "That \(key) is out of range."
                case .notAChoice: return "That isn't one of the choices."
                }
            }
            return error.localizedDescription
        }
    }
#endif
