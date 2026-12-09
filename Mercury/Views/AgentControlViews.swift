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
    @State private var pollError: String?
    @State private var confirmStop = false
    @State private var busy = false

    private var headerRow: SubagentRow? {
        snapshot.flatMap { SubagentRows.rows(SubagentRoster(subagents: [$0])).first }
    }

    var body: some View {
        Form {
            if let snapshot {
                Section {
                    Text(snapshot.goal ?? "Subagent")
                    if let headerRow {
                        LabeledContent("Status", value: headerRow.statusText)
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
                if let tail {
                    if !tail.available {
                        Text("Waiting for output…")
                    } else if tail.truncated {
                        Text("Showing the last 16 KB.")
                    }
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

            if let feedback {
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
        .confirmationDialog("Stop this subagent?", isPresented: $confirmStop) {
            Button("Stop", role: .destructive) { stop() }
        } message: {
            Text("It stops immediately and its work so far is kept.")
        }
        .task {
            while !Task.isCancelled {
                await refresh()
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
            let current = roster.subagents.first { $0.id == subagentID }
            snapshot = current
            finished = current == nil || current!.status.isTerminal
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
            tail = newTail
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            // A finished child's tail is refused; that is not an error to show.
            if !finished { pollError = error.localizedDescription }
        }
    }

    private func steer() {
        let text = steerText
        busy = true
        Task {
            defer { busy = false }
            do {
                switch try await controller.steerSubagent(subagentID, text: text) {
                case .queued:
                    feedback = "Steer sent — the subagent reads it after its current step."
                    steerText = ""
                case .rejected:
                    feedback = "The subagent isn't taking steering right now."
                }
            } catch {
                feedback = error.localizedDescription
            }
        }
    }

    private func stop() {
        busy = true
        Task {
            defer { busy = false }
            do {
                feedback = try await controller.stopSubagent(subagentID) ? "Stopped." : "It had already finished."
            } catch {
                feedback = error.localizedDescription
            }
        }
    }
}
