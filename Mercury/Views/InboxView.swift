import MercuryKit
import SwiftUI

/// Results of scheduled (cron) jobs filed into the active profile's Inbox.
/// Pushed from the sidebar's Sessions tab; rows open the stored run session
/// through the same route a session row uses.
struct InboxView: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowNavigation.self) private var navigation

    var body: some View {
        let generation = model.inboxGeneration
        let items = model.inbox?.items ?? []
        List {
            ForEach(items) { item in
                Button { open(item, generation: generation) } label: { row(item) }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .leading) { readToggle(item, generation: generation) }
                    .contextMenu { readToggle(item, generation: generation) }
            }
        }
        .overlay {
            if items.isEmpty {
                ContentUnavailableView(
                    "No scheduled results", systemImage: "tray",
                    description: Text("Results from scheduled jobs show up here."))
            }
        }
        .navigationTitle("Inbox")
        .refreshable { await model.refreshInbox() }
    }

    private func row(_ item: InboxItem) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(.tint)
                .frame(width: 8, height: 8)
                .opacity(item.unread ? 1 : 0)
                .padding(.top, 6)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(item.jobName).font(.headline).lineLimit(1)
                    if item.running {
                        Text("Running")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.tint.opacity(0.15), in: Capsule())
                    }
                    Spacer(minLength: 0)
                    Text(item.deliveredAt, format: .relative(presentation: .named))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !item.preview.isEmpty {
                    Text(item.preview)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .contentShape(Rectangle())
        .accessibilityValue(item.unread ? "Unread" : "")
    }

    private func readToggle(_ item: InboxItem, generation: Int) -> some View {
        Button {
            Task { await model.setInboxRead(item, read: item.unread, generation: generation) }
        } label: {
            Label(
                item.unread ? "Mark as Read" : "Mark as Unread",
                systemImage: item.unread ? "envelope.open" : "envelope.badge")
        }
    }

    /// Cron-run sessions are excluded from the sessions list, so build the
    /// summary from the id, as a push-tap route does.
    private func open(_ item: InboxItem, generation: Int) {
        guard generation == model.inboxGeneration else { return }
        guard
            let session = SessionSummary(
                json: .object([
                    "session_id": .string(item.sessionID),
                    "title": .string(item.jobName),
                    "profile": model.selectedProfile.map { .string($0) } ?? .null,
                ]))
        else { return }
        navigation.route = .session(session)
        if item.unread { Task { await model.setInboxRead(item, read: true, generation: generation) } }
    }
}
