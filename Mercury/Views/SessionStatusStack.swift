import ChatCore
import MercuryKit
import SwiftUI

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// The status card above the composer: background processes (and, later,
/// subagents, todos and goal) grouped by kind, with the queue as the last
/// group — Hermes Desktop's composer status stack
/// (`apps/desktop/src/app/chat/composer/status-stack/`). Hidden when empty.
/// Compact width shows only a summary pill that opens a sheet.
struct SessionStatusStack: View {
    @Bindable var controller: ChatController
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var expanded: Bool?
    @State private var sheetShown = false
    @State private var detail: BackgroundProcessEntry?
    /// Process ids pushed inside the compact sheet's own stack (a second
    /// sheet can't present from a view already presenting one).
    @State private var sheetPath: [String] = []

    private var status: SessionStatusStore { controller.status }
    private var hasQueue: Bool { QueuePanel.isShown(controller.store) }
    private var isCompact: Bool {
        #if os(macOS)
            false
        #else
            sizeClass == .compact
        #endif
    }
    /// Starts expanded while something runs and there are ≤ 3 rows, collapsed
    /// otherwise (not persisted).
    private var isExpanded: Bool {
        expanded ?? (status.needsPolling && status.processes.count <= 3)
    }

    var body: some View {
        // The sheets hang off a container that is always there, so a list
        // that empties while one is open doesn't dismiss it (the detail shows
        // "Process gone"). Not a `Group`: its modifiers go to its children,
        // and with the card gone there would be none to hold the sheets.
        VStack(spacing: 0) {
            Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
            if !status.groups.isEmpty || hasQueue { card }
        }
        .sheet(isPresented: $sheetShown, onDismiss: { sheetPath = [] }) {
            NavigationStack(path: $sheetPath) {
                ScrollView { groupList.padding() }
                    .navigationDestination(for: String.self) { id in
                        ProcessDetailView(controller: controller, processID: id, embedded: true)
                    }
                    .navigationTitle("Background Tasks")
                    #if !os(macOS)
                        .navigationBarTitleDisplayMode(.inline)
                    #endif
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { sheetShown = false }
                        }
                    }
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(item: $detail) { process in
            ProcessDetailView(controller: controller, processID: process.id)
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isCompact {
                if let summary = status.summary { pill(summary) }
                if hasQueue { QueuePanel(controller: controller) }
            } else {
                if let summary = status.summary { header(summary) }
                if isExpanded { groupList }
                if hasQueue { QueuePanel(controller: controller) }
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 10)
        .padding(.bottom, 4)
    }

    private func header(_ summary: String) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) { expanded = !isExpanded }
        } label: {
            HStack {
                Label(summary, systemImage: "gearshape.2")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Image(systemName: "chevron.down")
                    .rotationEffect(.degrees(isExpanded ? 0 : -90))
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(isExpanded ? "Collapse" : "Expand")
    }

    private func pill(_ summary: String) -> some View {
        Button { sheetShown = true } label: {
            Label(summary, systemImage: "gearshape.2")
                .font(.caption.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder private var groupList: some View {
        ForEach(status.groups) { group in
            switch group.kind {
            case .background:
                ForEach(status.processes) { process in
                    ProcessRow(
                        process: process, status: status,
                        open: { if sheetShown { sheetPath.append(process.id) } else { detail = process } },
                        stop: { Task { await controller.stopProcess(process) } })
                }
            case .goal, .todo, .subagent:
                EmptyView()
            }
        }
    }
}

/// One background process: status glyph, command, live uptime, Stop.
private struct ProcessRow: View {
    let process: BackgroundProcessEntry
    let status: SessionStatusStore
    let open: () -> Void
    let stop: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: open) {
                HStack(spacing: 8) {
                    ProcessGlyph(process: process)
                    Text(process.command)
                        .font(.callout.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    ProcessUptime(process: process, status: status)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if process.status == .running {
                Button(role: .destructive, action: stop) {
                    Label("Stop", systemImage: "stop.circle").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .font(.title3)
                .help("Stop this process")
            }
        }
        .frame(minHeight: 32)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityDescription)
        .accessibilityActions {
            if process.status == .running { Button("Stop", action: stop) }
        }
    }

    /// "<command>, running for 3 minutes, 12 seconds" / "<command>, stopped" …
    private var accessibilityDescription: String {
        let state: String
        switch process.status {
        case .running:
            let seconds = Int(status.uptime(of: process, now: .now))
            let spoken = Duration.seconds(seconds)
                .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
            state = "running for \(spoken)"
        case .exited where process.wasStopped: state = "stopped"
        case .exited where (process.exitCode ?? 0) == 0: state = "finished"
        case .exited: state = "failed, exit \(process.exitCode ?? 0)"
        case .unknown: state = "unknown status"
        }
        return "\(process.command), \(state)"
    }
}

struct ProcessGlyph: View {
    let process: BackgroundProcessEntry

    var body: some View {
        glyph.accessibilityLabel(label)
    }

    private var label: String {
        switch process.status {
        case .running: "Running"
        case .exited where process.wasStopped: "Stopped"
        case .exited where (process.exitCode ?? 0) == 0: "Finished"
        case .exited: "Failed, exit \(process.exitCode ?? 0)"
        case .unknown: "Unknown status"
        }
    }

    @ViewBuilder private var glyph: some View {
        switch process.status {
        case .running:
            ProgressView().controlSize(.small)
        case .exited where process.wasStopped:
            // Stopped on purpose (by us or another client), not a failure.
            Image(systemName: "stop.circle").foregroundStyle(.secondary)
        case .exited where (process.exitCode ?? 0) == 0:
            Image(systemName: "checkmark.circle").foregroundStyle(.green)
        case .exited:
            Image(systemName: "xmark.octagon").foregroundStyle(.red)
        case .unknown:
            Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
        }
    }
}

/// "3m 12s" — ticking once a second only while the process runs.
struct ProcessUptime: View {
    let process: BackgroundProcessEntry
    let status: SessionStatusStore

    var body: some View {
        Group {
            if process.status == .running {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(Self.format(status.uptime(of: process, now: context.date)))
                }
            } else {
                Text(Self.finishedLabel(process, status: status))
            }
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
    }

    /// "stopped" for a user-stopped process, else the exit code when there is
    /// one, else why it ended, else how long it ran. Session-authority rows
    /// often carry no exit code.
    static func finishedLabel(_ process: BackgroundProcessEntry, status: SessionStatusStore) -> String {
        if process.wasStopped { return "stopped" }
        if let code = process.exitCode { return "exit \(code)" }
        if let reason = process.completionReason, !reason.isEmpty { return reason }
        return format(status.uptime(of: process, now: .now))
    }

    static func format(_ seconds: TimeInterval) -> String {
        Duration.seconds(Int(seconds)).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))
    }
}

/// Full command, cwd, status and the output tail, pinned to the bottom.
/// Looks the process up by id so a refresh updates the open sheet.
struct ProcessDetailView: View {
    @Bindable var controller: ChatController
    let processID: String
    /// Pushed inside an existing NavigationStack (the compact sheet): no
    /// nested stack and no Done button.
    var embedded = false
    @Environment(\.dismiss) private var dismiss

    private var process: BackgroundProcessEntry? {
        controller.status.processes.first { $0.id == processID }
    }

    var body: some View {
        if embedded {
            content
        } else {
            NavigationStack {
                content
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { dismiss() }
                        }
                    }
            }
            #if os(macOS)
                .frame(minWidth: 520, minHeight: 420)
            #endif
        }
    }

    private var content: some View {
        Group {
            if let process {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        ProcessGlyph(process: process)
                        ProcessUptime(process: process, status: controller.status)
                    }
                    Text(process.command).font(.callout.monospaced()).textSelection(.enabled)
                    if let cwd = process.cwd {
                        Label(cwd, systemImage: "folder").font(.caption).foregroundStyle(.secondary)
                    }
                    ScrollView {
                        Text(process.outputTail.isEmpty ? "No output yet." : process.outputTail)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    // Pinned to the end without animated scrollTo
                    // (transcript-scroll gotcha).
                    .defaultScrollAnchor(.bottom)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                }
                .padding()
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Copy Output") { Clipboard.copy(process.outputTail) }
                            .disabled(process.outputTail.isEmpty)
                    }
                    if process.status == .running {
                        ToolbarItem(placement: .destructiveAction) {
                            Button("Stop", role: .destructive) {
                                Task { await controller.stopProcess(process) }
                            }
                        }
                    }
                }
            } else {
                ContentUnavailableView("Process gone", systemImage: "gearshape.2")
            }
        }
        .navigationTitle("Background Task")
        #if !os(macOS)
            .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

enum Clipboard {
    static func copy(_ text: String) {
        #if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        #else
            UIPasteboard.general.string = text
        #endif
    }
}
