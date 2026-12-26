import ChatCore
import MercuryKit
import SwiftUI

private extension EnvironmentValues {
    @Entry var queuedPromptEdit: Binding<QueuedPrompt?> = .constant(nil)
}

/// Keep the edit alive when the last prompt starts and its panel disappears.
struct QueueEditPresenter: ViewModifier {
    let controller: ChatController
    @State private var editing: QueuedPrompt?

    func body(content: Content) -> some View {
        content
            .environment(\.queuedPromptEdit, $editing)
            .sheet(item: $editing) { row in
                QueueEditSheet(controller: controller, row: row)
            }
    }
}

/// The chat's shared queue on a session authority (hermes v0.23 gateway
/// listener), above the composer: every prompt waiting for the running turn,
/// whichever app or bot queued it. Row actions are the ones the owner offers
/// for that row (`QueuedPrompt.controls`), as Desktop's queue panel does
/// (`apps/desktop/src/app/chat/composer/queue-panel.tsx`): Steer now, Edit
/// and Remove. Shown only while something waits.
struct QueuePanel: View {
    @Bindable var controller: ChatController
    @Environment(\.queuedPromptEdit) private var editing

    static func visibleRows(_ queue: [QueuedPrompt]) -> [QueuedPrompt] {
        queue.filter { $0.status == .queued || $0.status == .unknown }
    }

    private var rows: [QueuedPrompt] { Self.visibleRows(controller.store.visibleQueue) }

    /// The panel has something to show: rows waiting, or a held queue.
    static func isShown(_ store: TranscriptStore) -> Bool {
        store.queueHeld || !visibleRows(store.visibleQueue).isEmpty
    }

    var body: some View {
        if Self.isShown(controller.store) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    if controller.store.queueHeld {
                        Label("Paused · \(rows.count) queued", systemImage: "pause.circle")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Resume") { Task { await controller.resumeQueue() } }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    } else {
                        Label(
                            rows.count == 1 ? "1 queued" : "\(rows.count) queued",
                            systemImage: "tray.full"
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    }
                }
                ForEach(rows) { row in
                    QueueRow(
                        row: row,
                        isMine: controller.store.echoID(forAdmission: row.admissionID) != nil,
                        canSteer: row.controls.contains(.steer) && controller.store.running,
                        steer: { Task { await controller.steerQueued(row) } },
                        edit: { editing.wrappedValue = row },
                        remove: { Task { await controller.removeQueued(row) } })
                }
            }
        }
    }
}

private struct QueueRow: View {
    let row: QueuedPrompt
    let isMine: Bool
    let canSteer: Bool
    let steer: () -> Void
    let edit: () -> Void
    let remove: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.text.isEmpty ? "(attachment)" : row.text)
                    .font(.callout)
                    .lineLimit(2)
                if row.status == .unknown {
                    Text("Lost when the server restarted")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if !isMine {
                    Text("Queued by another app")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if row.status == .queued {
                if canSteer {
                    Button(action: steer) {
                        Image(systemName: "arrow.uturn.right.circle")
                    }
                    .help("Send now, into the running turn")
                    .accessibilityLabel("Steer now")
                }
                if row.controls.contains(.replace) {
                    Button(action: edit) {
                        Image(systemName: "pencil.circle")
                    }
                    .help("Edit")
                    .accessibilityLabel("Edit queued prompt")
                }
            }
            Button(role: .destructive, action: remove) {
                Image(systemName: "xmark.circle")
            }
            .help("Remove from the queue")
            .accessibilityLabel("Remove from the queue")
        }
        .font(.title3)
        .buttonStyle(.borderless)
        .frame(minHeight: 44)
    }
}

/// Edit a queued prompt in place. The owner may already have started it;
/// then the edit is refused and the text stays here so nothing typed is lost.
private struct QueueEditSheet: View {
    @Bindable var controller: ChatController
    let row: QueuedPrompt
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var error: String?
    @State private var saving = false

    init(controller: ChatController, row: QueuedPrompt) {
        self.controller = controller
        self.row = row
        _text = State(initialValue: row.text)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Prompt", text: $text, axis: .vertical)
                        .lineLimit(3...12)
                } footer: {
                    Text("Saving puts the edited prompt at the back of the queue.")
                }
                if let error {
                    Section {
                        Text(error).foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(saving)
            .navigationTitle("Edit Queued Prompt")
            #if !os(macOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saving = true
                        Task {
                            error = await controller.editQueued(row, text: text)
                            saving = false
                            if error == nil { dismiss() }
                        }
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        #if os(macOS)
            .frame(minWidth: 420, minHeight: 260)
        #endif
    }
}

/// The agent's todo list above the composer (Desktop's status-stack todo
/// group): one line with the current item and "done/total", tap for the
/// whole nested list. A finished list collapses to a dismissible chip once
/// the turn ends. Stays on one line while the queue panel or a prompt card
/// shares the space.
struct TodoPanel: View {
    @Bindable var controller: ChatController
    let forceCollapsed: Bool
    @State private var expanded = false
    @State private var dismissedRevision: Int?

    var body: some View {
        if let todos = controller.store.todos, !todos.items.isEmpty,
            dismissedRevision != todos.revision
        {
            let summary = TodoSummary(todos)
            Group {
                if summary.allSettled && !controller.store.running {
                    doneChip(summary, revision: todos.revision)
                } else {
                    panel(todos, summary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 4)
        }
    }

    private func panel(_ todos: TodoState, _ summary: TodoSummary) -> some View {
        let open = expanded && !forceCollapsed
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "checklist")
                    Text(summary.current?.content ?? "Todo list")
                        .lineLimit(1)
                    Spacer()
                    Text("\(summary.done)/\(summary.total)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .font(.callout)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(forceCollapsed)
            .accessibilityLabel("Todo list, \(summary.done) of \(summary.total) done")
            .accessibilityValue(summary.current?.content ?? "")
            .accessibilityHint(open ? "Collapses the list" : "Shows the whole list")
            if open {
                // Hermes allows 256 items of up to 4000 characters: cap the
                // list so it can't squeeze the transcript or push the
                // composer off screen. A short list keeps its natural height;
                // one taller than the cap scrolls (ViewThatFits, so no
                // measured @State).
                ViewThatFits(in: .vertical) {
                    outline(todos)
                    ScrollView { outline(todos) }
                }
                .frame(maxHeight: Self.maxListHeight)
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }

    static let maxListHeight: CGFloat = 220
    static let rowLineLimit = 2

    private func outline(_ todos: TodoState) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(TodoOutline.rows(todos.items)) { row in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: symbol(row.item.status))
                        .foregroundStyle(row.item.status == .completed ? .green : .secondary)
                    Text(row.item.content)
                        .lineLimit(Self.rowLineLimit)
                        .truncationMode(.tail)
                        .strikethrough(row.item.status == .cancelled)
                        .foregroundStyle(row.item.status.isSettled ? .secondary : .primary)
                }
                .font(.callout)
                .padding(.leading, CGFloat(row.depth) * 16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func doneChip(_ summary: TodoSummary, revision: Int) -> some View {
        HStack(spacing: 8) {
            Label(
                summary.done == summary.total
                    ? "All \(summary.total) done"
                    : "\(summary.done) done, \(summary.total - summary.done) cancelled",
                systemImage: summary.done == summary.total ? "checkmark.circle.fill" : "checklist"
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            Button {
                dismissedRevision = revision
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss todo list")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.4), in: Capsule())
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func symbol(_ status: TodoStatus) -> String {
        switch status {
        case .pending: "circle"
        case .inProgress: "arrow.right.circle"
        case .completed: "checkmark.circle.fill"
        case .cancelled: "xmark.circle"
        case .unknown: "questionmark.circle"
        }
    }
}
