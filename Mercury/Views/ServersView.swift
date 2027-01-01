import MercuryKit
import SwiftUI

/// Every saved server in one list, each with its latest chats. Opening one on
/// another server switches the app to it.
struct ServersView: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowNavigation.self) private var navigation
    @State private var list = ServerList()
    @State private var addingServer = false
    @State private var removing: ServerList.Row?
    @State private var renaming: ServerList.Row?
    @State private var newName = ""

    var body: some View {
        List {
            ForEach(list.rows) { row in
                Section {
                    content(row)
                } header: {
                    header(row)
                }
            }
            Section {
                Button { addingServer = true } label: { Label("Add a Server…", systemImage: "plus") }
            }
        }
        .navigationTitle("All Servers")
        .task(id: model.savedEndpoints.map(\.key)) { await list.refresh(model) }
        .refreshable { await list.refresh(model) }
        .confirmationDialog(
            "Adding a server disconnects from \(model.endpoint.map(model.serverName) ?? "this one"). It stays in this list.",
            isPresented: $addingServer, titleVisibility: .visible
        ) {
            Button("Disconnect and Add") { Task { await model.leaveServer() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            if model.hasWorkAtRisk {
                Text("You have a chat or voice conversation in progress. Disconnecting interrupts it and discards messages that haven't gone out.")
            }
        }
        .alert(
            "Remove \(removing.map(name) ?? "this server")?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { row in
            Button("Remove", role: .destructive) { model.removeServer(serverKey: row.id) }
            Button("Cancel", role: .cancel) {}
        } message: { row in
            Text(removalMessage(row))
        }
        .alert(
            "Rename Server",
            isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }),
            presenting: renaming
        ) { row in
            TextField(row.endpoint.displayName, text: $newName)
            Button("Save") { model.renameServer(serverKey: row.id, to: newName) }
            Button("Cancel", role: .cancel) {}
        } message: { row in
            Text("Choose a name for \(row.endpoint.displayName). Leave it empty to show the address.")
        }
    }

    private func removalMessage(_ row: ServerList.Row) -> String {
        var parts = ["This deletes its sign-in and unsent drafts from this device. Its chats stay on the server."]
        if isConnected(row) {
            parts.append("You're connected to it, so Mercury disconnects.")
            if model.hasWorkAtRisk {
                parts.append("That interrupts the chat or voice conversation in progress and discards messages that haven't gone out.")
            }
        }
        if model.push.settings(for: row.id).enabled {
            parts.append("It can keep sending notifications here: to stop them, turn them off for this server first.")
        }
        return parts.joined(separator: " ")
    }

    private func name(_ row: ServerList.Row) -> String { model.serverName(row.endpoint) }

    private func isConnected(_ row: ServerList.Row) -> Bool { row.id == model.endpoint?.key }

    private func header(_ row: ServerList.Row) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(name(row))
                if name(row) != row.endpoint.displayName {
                    Text(row.endpoint.displayName).font(.caption2)
                }
            }
            .textCase(nil)
            .lineLimit(1)
            Spacer()
            if isConnected(row) {
                Text("Connected").textCase(nil).foregroundStyle(.tint)
            } else if case .ready = row.status {
                Button("Switch") { switchTo(row) }
                    .textCase(nil)
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Switch to \(name(row))")
            }
            if model.isSaved(serverKey: row.id) {
                Menu {
                    Button("Rename…", systemImage: "pencil") {
                        newName = model.savedServer(row.id)?.name ?? ""
                        renaming = row
                    }
                    Button("Remove Server…", systemImage: "trash", role: .destructive) { removing = row }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .frame(width: 40, height: 32, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Options for \(name(row))")
            }
        }
    }

    @ViewBuilder private func content(_ row: ServerList.Row) -> some View {
        switch row.status {
        case .loading:
            ProgressView().controlSize(.small)
        case .ready(let chats):
            if chats.isEmpty { Text("No chats yet").foregroundStyle(.secondary) }
            // An imported profile's chats keep the ids of the one they came from.
            ForEach(chats, id: \.profileAndID) { chat in
                Button { Task { await model.open(chat, on: row.id, in: navigation) } } label: {
                    chatRow(chat)
                }
                .buttonStyle(.plain)
            }
        case .signInNeeded:
            if isConnected(row) {
                Text("This server didn't accept the saved sign-in.").foregroundStyle(.secondary)
                retry
            } else {
                Button("Sign In…") { switchTo(row) }
            }
        case .unencrypted:
            // Connecting shows the plaintext warning and asks.
            Button("Connect…") { switchTo(row) }
            Text("This server's connection isn't encrypted, so its chats aren't loaded here.")
                .font(.caption).foregroundStyle(.secondary)
        case .unreachable(let reason):
            Label("Can't reach this server", systemImage: "wifi.exclamationmark")
                .foregroundStyle(.secondary)
            Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(3)
            retry
        }
    }

    private var retry: some View {
        Button("Try Again") { Task { await list.refresh(model) } }
    }

    private func chatRow(_ chat: SessionSummary) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(chat.title.flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled").lineLimit(1)
            HStack(spacing: 6) {
                if let profile = chat.profile { Text(profile) }
                if let updated = chat.updatedAt {
                    Text(updated, format: .relative(presentation: .named))
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func switchTo(_ row: ServerList.Row) {
        Task { await model.switchTo(serverKey: row.id, in: navigation) }
    }
}

private extension SessionSummary {
    var profileAndID: [String?] { [profile, storedID] }
}
