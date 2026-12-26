import ChatCore
import MercuryKit
import SwiftUI

/// Live children of this session (hermes `subagent.list`), polled only while
/// the page is on screen: `.task` cancels when it leaves.
struct SubagentsView: View {
    let controller: ChatController

    @State private var rows: [SubagentRow] = []
    @State private var failures = 0
    @State private var error: String?
    @State private var loaded = false
    @State private var pollGeneration = 0

    var body: some View {
        List {
            if failures >= 3 {
                Section {
                    if let error { Text(error).foregroundStyle(.red) }
                    Button("Retry") {
                        failures = 0
                        pollGeneration += 1
                    }
                }
            }
            ForEach(rows) { row in
                if row.isSelectable {
                    NavigationLink {
                        SubagentDetailView(controller: controller, subagentID: row.id)
                    } label: { rowLabel(row) }
                } else {
                    rowLabel(row)
                }
            }
        }
        .overlay {
            if loaded, rows.isEmpty, failures < 3 {
                ContentUnavailableView("No subagents running", systemImage: "person.2")
            }
        }
        .navigationTitle("Subagents")
        #if !os(macOS)
            .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: pollGeneration) {
            while !Task.isCancelled {
                await refresh()
                if failures >= 3 { break }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func rowLabel(_ row: SubagentRow) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(row.title).lineLimit(2)
            statusLine(row)
                .font(.caption)
                .foregroundStyle(.secondary)
            if !row.detail.isEmpty {
                Text(row.detail).font(.caption).foregroundStyle(.secondary)
            }
            if let error = row.error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func statusLine(_ row: SubagentRow) -> Text {
        if row.isLive, let startedAt = row.startedAt {
            return Text("\(row.statusText) · \(Text(startedAt, style: .relative))")
        }
        return Text(row.statusText)
    }

    private func refresh() async {
        do {
            let roster = try await controller.loadSubagents()
            guard !Task.isCancelled else { return }
            rows = SubagentRows.rows(roster)
            failures = 0
            error = nil
            loaded = true
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            failures += 1
            self.error = error.localizedDescription
            loaded = true
        }
    }
}

/// One subagent: live output tail, steering and stop.
struct SubagentDetailView: View {
    let controller: ChatController
    let subagentID: String

    @State private var snapshot: SubagentSnapshot?
    @State private var finished = false
    @State private var tail: SubagentTail?
    @State private var steerText = ""
    @State private var feedback: String?
    /// Steer results, kept apart from `feedback` so they clear once the
    /// child finishes ("reads it after its current step" no longer holds).
    @State private var steerFeedback: String?
    @State private var pollError: String?
    @State private var confirmStop = false
    @State private var busy = false

    private var headerRow: SubagentRow? {
        snapshot.flatMap { SubagentRows.rows(SubagentRoster(subagents: [$0])).first }
    }

    /// The last snapshot is kept after the child leaves the roster, so its
    /// status would still read Running.
    private var statusText: String? {
        guard let headerRow else { return nil }
        return finished && headerRow.isLive ? "Finished" : headerRow.statusText
    }

    var body: some View {
        Form {
            if let snapshot {
                Section {
                    Text(snapshot.goal ?? "Subagent")
                    if let statusText {
                        LabeledContent("Status", value: statusText)
                    }
                    if let model = snapshot.model {
                        LabeledContent("Model", value: model)
                    }
                    if let startedAt = snapshot.startedAt {
                        LabeledContent("Started") { Text(startedAt, style: .relative) }
                    }
                }
            }

            Section {
                outputView
            } header: {
                Text("Output")
            } footer: {
                if let footer = SubagentTailState.footer(tail: tail, finished: finished) {
                    Text(footer)
                }
            }

            if finished {
                Section { Text("This subagent has finished.") }
            } else {
                if snapshot?.acceptsSteer == true {
                    Section {
                        TextField("Steer this subagent", text: $steerText, axis: .vertical)
                        Button("Steer") { steer() }
                            .disabled(busy || steerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                Section {
                    Button("Stop subagent", role: .destructive) { confirmStop = true }
                        .disabled(busy)
                }
            }

            if let feedback = steerFeedback ?? feedback {
                Section { Text(feedback).foregroundStyle(.secondary) }
            }
            if let pollError {
                Section { Text(pollError).font(.caption).foregroundStyle(.red) }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Subagent")
        #if !os(macOS)
            .navigationBarTitleDisplayMode(.inline)
        #endif
        .confirmationDialog("Stop this subagent?", isPresented: $confirmStop, titleVisibility: .visible) {
            Button("Stop", role: .destructive) { stop() }
        } message: {
            Text("It stops immediately and its work so far is kept.")
        }
        .task {
            // The refresh that sees the child finish also makes the last
            // tail fetch; after that there is nothing left to poll.
            while !Task.isCancelled {
                await refresh()
                if finished { break }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private var outputView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text(tail?.text ?? "")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Color.clear.frame(height: 1).id("bottom")
                }
            }
            .frame(minHeight: 200, maxHeight: 360)
            .onChange(of: tail?.text) {
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }

    private func refresh() async {
        // Roster first: a child that is gone is finished even when the
        // server refuses its tail (not_found).
        do {
            let roster = try await controller.loadSubagents()
            guard !Task.isCancelled else { return }
            apply(roster)
            pollError = nil
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            pollError = error.localizedDescription
        }
        do {
            let newTail = try await controller.loadSubagentTail(subagentID)
            guard !Task.isCancelled else { return }
            tail = SubagentTailState.merge(old: tail, new: newTail)
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            // A finished child's tail is refused; that is not an error to show.
            if !finished { pollError = error.localizedDescription }
        }
    }

    /// Keeps the last snapshot as a header once the child leaves the roster.
    private func apply(_ roster: SubagentRoster) {
        let current = roster.subagents.first { $0.id == subagentID }
        if let current { snapshot = current }
        let nowFinished = current.map(\.status.isTerminal) ?? true
        if nowFinished, !finished { steerFeedback = nil }
        finished = nowFinished
    }

    private func steer() {
        let text = steerText
        busy = true
        Task {
            defer { busy = false }
            do {
                switch try await controller.steerSubagent(subagentID, text: text) {
                case .queued:
                    steerFeedback = "Steer sent. The subagent reads it after its current step."
                    if steerText == text { steerText = "" }
                case .rejected:
                    steerFeedback = "The subagent isn't taking steering right now."
                }
            } catch {
                steerFeedback = error.localizedDescription
            }
        }
    }

    private func stop() {
        busy = true
        Task {
            defer { busy = false }
            do {
                let found = try await controller.stopSubagent(subagentID)
                var roster: SubagentRoster?
                if !found {
                    // Not found can mean this chat lost its handle on a child
                    // that still runs; the roster tells the two apart.
                    roster = try? await controller.loadSubagents()
                    if let roster { apply(roster) }
                }
                steerFeedback = nil
                feedback = SubagentStopCopy.result(found: found, subagentID: subagentID, roster: roster)
            } catch {
                steerFeedback = nil
                feedback = error.localizedDescription
            }
        }
    }
}

/// Hermes checkpoints (`rollback.list`) for this chat's working folder.
struct CheckpointsView: View {
    let controller: ChatController

    @State private var list: CheckpointList?
    @State private var error: String?

    var body: some View {
        List {
            if let error {
                Section {
                    Text(error).foregroundStyle(.red)
                    Button("Retry") { Task { await load() } }
                }
            }
            if let list, list.enabled {
                let rows = CheckpointRows.rows(list)
                if !rows.isEmpty {
                    Section {
                        ForEach(rows) { row in
                            NavigationLink {
                                CheckpointDiffView(
                                    controller: controller, checkpoint: row,
                                    onRestored: { Task { await load() } })
                            } label: { rowLabel(row) }
                        }
                    } footer: {
                        Text("Checkpoints cover this chat's working folder, including changes from other chats in it.")
                    }
                }
            }
        }
        .overlay {
            if list == nil, error == nil {
                ProgressView()
            } else if let list, !list.enabled {
                ContentUnavailableView(
                    "Checkpoints are off", systemImage: "clock.arrow.circlepath",
                    description: Text("Turn them on with checkpoints.enabled in Hermes's config.yaml."))
            } else if let list, list.checkpoints.isEmpty {
                ContentUnavailableView(
                    "No checkpoints yet", systemImage: "clock.arrow.circlepath",
                    description: Text("Hermes takes one before it changes files."))
            }
        }
        .navigationTitle("Checkpoints")
        #if !os(macOS)
            .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { await load() }
        .refreshable { await load() }
    }

    private func rowLabel(_ row: CheckpointRow) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(row.title).lineLimit(2)
            checkpointMeta(row)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func load() async {
        do {
            let loaded = try await controller.loadCheckpoints()
            guard !Task.isCancelled else { return }
            list = loaded
            error = nil
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }
}

private func checkpointMeta(_ row: CheckpointRow) -> Text {
    let hash = Text(row.shortHash).font(.caption.monospaced())
    if let timestamp = row.timestamp {
        return Text("\(hash) · \(Text(timestamp, style: .relative)) ago")
    }
    return hash
}

/// One checkpoint: what changed since it, and a confirmed restore.
struct CheckpointDiffView: View {
    let controller: ChatController
    let checkpoint: CheckpointRow
    let onRestored: () -> Void

    @State private var diff: CheckpointDiff?
    @State private var error: String?
    @State private var confirmRestore = false
    @State private var busy = false
    @State private var restore: CheckpointRestore?
    @State private var restoreError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(checkpoint.title).font(.headline)
                    checkpointMeta(checkpoint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let error {
                    Text(error).font(.caption).foregroundStyle(.red)
                    Button("Retry") { Task { await loadDiff() } }
                }
                if let diff {
                    if diff.isEmpty {
                        Text("No changes since this checkpoint.").foregroundStyle(.secondary)
                    } else {
                        if !diff.stat.isEmpty {
                            Text(diff.stat).font(.caption.monospaced()).textSelection(.enabled)
                        }
                        DiffLinesView(text: diff.diff)
                        if diff.mayBeTruncated {
                            Text("The server shortens long diffs; this one may be cut off.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } else if error == nil {
                    ProgressView()
                }

                restoreControls
                restoreResult
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("Checkpoint")
        #if !os(macOS)
            .navigationBarTitleDisplayMode(.inline)
        #endif
        .confirmationDialog(
            "Restore files to this checkpoint?", isPresented: $confirmRestore, titleVisibility: .visible
        ) {
            Button("Restore", role: .destructive) { performRestore() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Changes Hermes made after it are undone, and this chat's latest turn may be removed. Files you edited yourself are usually kept.")
        }
        .task { await loadDiff() }
    }

    private func loadDiff() async {
        do {
            let loaded = try await controller.loadCheckpointDiff(checkpoint.id)
            guard !Task.isCancelled else { return }
            diff = loaded
            error = nil
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    private var restoreControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button("Restore…", role: .destructive) { confirmRestore = true }
                .disabled(busy || controller.store.running || controller.restoreInFlight)
            if controller.store.running {
                Text("Stop the current turn to restore.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if controller.restoreInFlight, !busy {
                Text("Another restore is still running.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let restoreError {
                Text(restoreError).font(.caption).foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder private var restoreResult: some View {
        if let restore {
            VStack(alignment: .leading, spacing: 4) {
                Text(CheckpointRestoreCopy.summary(restore)).font(.subheadline.bold())
                if let note = CheckpointRestoreCopy.note(restore) {
                    Text(note)
                }
                if !restore.skippedUserEdits.isEmpty {
                    Text("Kept your edits to: \(restore.skippedUserEdits.joined(separator: ", "))")
                }
                if !restore.skippedOversize.isEmpty {
                    Text("Skipped large files: \(restore.skippedOversize.joined(separator: ", "))")
                }
                if !restore.failedDeletes.isEmpty {
                    Text("Couldn't delete: \(restore.failedDeletes.joined(separator: ", "))")
                }
                if restore.historyRemoved > 0 {
                    Text(
                        restore.historyRemoved == 1
                            ? "Removed 1 message from this chat."
                            : "Removed \(restore.historyRemoved) messages from this chat.")
                }
            }
            .font(.caption)
        }
    }

    private func performRestore() {
        busy = true
        restoreError = nil
        restore = nil
        Task {
            defer { busy = false }
            // A local refusal sends nothing, so it isn't the ambiguous
            // server busy below. Same actor: nothing runs between this check
            // and the controller's own guard.
            guard !controller.store.running, !controller.restoreInFlight else {
                restoreError = controller.restoreInFlight
                    ? "Another restore is still running." : "Stop the current turn to restore."
                return
            }
            do {
                restore = try await controller.restoreCheckpoint(checkpoint.id)
                onRestored()
                diff = nil
                error = nil
                await loadDiff()
            } catch HermesError.sessionBusy {
                // The server may refuse only the chat rewind, after the files
                // were restored; the list's pre-rollback snapshot shows that.
                restoreError = CheckpointRestoreCopy.busyDuringRestore
                onRestored()
                await loadDiff()
            } catch {
                restoreError = error.localizedDescription
            }
        }
    }
}

/// A unified diff, one line per row, tinted by add/remove.
private struct DiffLinesView: View {
    let text: String

    var body: some View {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line.isEmpty ? " " : line)
                    .font(.caption2.monospaced())
                    .foregroundStyle(line.hasPrefix("@@") ? .secondary : .primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(tint(line))
            }
        }
        .textSelection(.enabled)
    }

    private func tint(_ line: String) -> Color {
        if line.hasPrefix("+"), !line.hasPrefix("+++") { return .green.opacity(0.12) }
        if line.hasPrefix("-"), !line.hasPrefix("---") { return .red.opacity(0.12) }
        return .clear
    }
}
