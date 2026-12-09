import ChatCore
import SwiftUI

/// One transcript row: user bubble, assistant bubble (markdown + collapsible
/// thinking), tool activity, or system notice.
struct TranscriptItemView: View {
    let item: TranscriptItem
    /// Called with the message id when the user taps retry on a failed send.
    var onRetryUser: ((String) -> Void)? = nil
    /// "Branch in new chat" on assistant replies. A plain value (the tap
    /// goes through `\.branchAction`), so unchanged bubbles still diff out
    /// on every streamed token.
    var branch: BranchMenuState = .hidden

    var body: some View {
        switch item {
        case .user(let message):
            UserBubble(message: message, onRetry: onRetryUser)
        case .assistant(let message):
            // Bubbles sealed empty at a tool boundary render as nothing.
            if message.text.isEmpty, message.reasoning.isEmpty,
                message.error == nil, !message.isStreaming
            {
                EmptyView()
            } else {
                AssistantBubble(message: message, branch: branch)
            }
        case .tool(let tool):
            ToolRow(tool: tool)
        case .notice(let notice):
            NoticeRow(notice: notice)
        }
    }
}

/// "Branch in new chat" from a reply, through the given persisted row id.
/// Set once per chat by `ChatContentView`; Equatable by the chat it belongs
/// to, so re-setting it on each body pass doesn't invalidate the bubbles.
struct BranchAction: Equatable {
    let chatID: UUID
    let perform: @MainActor (Int) -> Void

    @MainActor func callAsFunction(_ rowID: Int) { perform(rowID) }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.chatID == rhs.chatID }
}

private struct BranchActionKey: EnvironmentKey {
    static let defaultValue: BranchAction? = nil
}

extension EnvironmentValues {
    var branchAction: BranchAction? {
        get { self[BranchActionKey.self] }
        set { self[BranchActionKey.self] = newValue }
    }
}

private struct UserBubble: View {
    let message: UserMessage
    var onRetry: ((String) -> Void)? = nil

    var body: some View {
        HStack {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 4) {
                if !message.attachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(message.attachments) { attachment in
                                if let previewData = attachment.previewData {
                                    AttachmentThumbnail(data: previewData)
                                        .frame(width: 120, height: 120)
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10)
                                                .strokeBorder(.quaternary))
                                } else {
                                    // No preview bytes — hydrated rows, and
                                    // live file/PDF echoes, which never carry a
                                    // thumbnail. A compact chip, icon per kind.
                                    Label(
                                        attachment.filename,
                                        systemImage: chipIcon(attachment.kind))
                                        .font(.caption)
                                        .lineLimit(1)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 5)
                                        .background(.quaternary, in: Capsule())
                                }
                            }
                        }
                    }
                    // Only thumbnails need a fixed height. A hydrated row is
                    // all chips (no preview bytes) and sizes itself — pinning
                    // 124 there leaves a tall empty band above the caption.
                    .frame(
                        height: message.attachments.contains { $0.previewData != nil }
                            ? 124 : nil)
                }
                if !message.text.isEmpty {
                    Text(message.text)
                        .textSelection(.enabled)
                        .foregroundStyle(message.refusalNotice == nil ? .primary : .secondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(
                            message.refusalNotice == nil
                                ? AnyShapeStyle(.tint.opacity(0.15)) : AnyShapeStyle(.quaternary),
                            in: RoundedRectangle(cornerRadius: 16))
                        .opacity(message.sendState == .sending ? 0.55 : 1)
                }
                if let refusal = message.refusalNotice {
                    Label(refusal, systemImage: "nosign")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                switch message.sendState {
                case .queued:
                    Label("Queued — runs after the current turn", systemImage: "clock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .failed:
                    Button {
                        onRetry?(message.id)
                    } label: {
                        Label("Not delivered — tap to retry", systemImage: "arrow.clockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.red)
                case .unconfirmed:
                    // No retry: the chat's gateway may already have queued it.
                    Label("Maybe queued — check the chat before sending again",
                          systemImage: "questionmark.circle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                case .sending, .sent:
                    EmptyView()
                }
            }
        }
        .padding(.horizontal)
    }

    /// SF Symbol for a byte-less attachment chip, matched to the composer
    /// tray's icons so a file looks the same before and after sending.
    private func chipIcon(_ kind: MessageAttachment.Kind) -> String {
        switch kind {
        case .image: "photo"
        case .pdf: "doc.richtext"
        case .file: "doc"
        }
    }
}

private struct AssistantBubble: View {
    let message: AssistantMessage
    var branch: BranchMenuState = .hidden
    @Environment(\.branchAction) private var branchAction
    @State private var showThinking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !message.reasoning.isEmpty {
                thinkingSection
            }
            if !message.text.isEmpty {
                MarkdownText(message.text)
            }
            if message.isStreaming && message.text.isEmpty && message.reasoning.isEmpty {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Thinking…").font(.callout).foregroundStyle(.secondary)
                }
            }
            if let error = message.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
        .contextMenu { menu }
    }

    @ViewBuilder
    private var menu: some View {
        // A context menu takes the long-press from the selectable text on
        // iOS, so it offers Copy itself.
        Button {
            copyToPasteboard(message.text)
        } label: {
            Label("Copy", systemImage: "doc.on.doc")
        }
        .disabled(message.text.isEmpty)
        if branch != .hidden, let branchAction {
            Button {
                if case .enabled(let rowID) = branch { branchAction(rowID) }
            } label: {
                Label("Branch in new chat", systemImage: "arrow.triangle.branch")
            }
            .disabled(branch.disabledReason != nil)
            if let reason = branch.disabledReason {
                Text(reason)
            }
        }
    }

    private func copyToPasteboard(_ string: String) {
        #if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(string, forType: .string)
        #else
            UIPasteboard.general.string = string
        #endif
    }

    private var thinkingSection: some View {
        DisclosureGroup(isExpanded: $showThinking) {
            Text(message.reasoning)
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
        } label: {
            Label(
                message.isStreaming && message.text.isEmpty ? "Thinking…" : "Thought process",
                systemImage: "brain")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

private struct ToolRow: View {
    let tool: ToolActivity
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    if tool.isRunning {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "checkmark.circle")
                            .foregroundStyle(.green)
                            .font(.callout)
                    }
                    if let label = tool.subagentLabel {
                        Text(label)
                            .font(.caption.bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.purple.opacity(0.15), in: Capsule())
                    }
                    Text(tool.name).font(.callout.bold())
                    Text(collapsedDetail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    if let duration = tool.durationSeconds {
                        Text(String(format: "%.1fs", duration))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)

            if expanded {
                expandedDetail
            }
        }
        .padding(10)
        .background(.quinary, in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal)
    }

    private var collapsedDetail: String {
        if tool.isRunning { return tool.context ?? "" }
        return tool.summary ?? tool.context ?? ""
    }

    @ViewBuilder
    private var expandedDetail: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let args = tool.argsText, !args.isEmpty {
                detailBlock("Arguments", args)
            }
            if let diff = tool.inlineDiff, !diff.isEmpty {
                DiffView(diff: diff)
            } else if let result = tool.resultText, !result.isEmpty {
                detailBlock("Result", String(result.prefix(4000)))
            } else if !hasArgs {
                // Never expand to nothing: say why there is nothing yet.
                Text(tool.isRunning ? "Running…" : "No details recorded for this call.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var hasArgs: Bool {
        !(tool.argsText ?? "").isEmpty
    }

    private func detailBlock(_ title: String, _ content: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.bold()).foregroundStyle(.secondary)
            ScrollView(.horizontal) {
                Text(content)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 260)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// +/- colored unified diff.
private struct DiffView: View {
    let diff: String

    var body: some View {
        ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(diff.split(separator: "\n", omittingEmptySubsequences: false)
                    .prefix(400).enumerated()), id: \.offset) { _, line in
                    Text(String(line.isEmpty ? " " : line))
                        .font(.caption.monospaced())
                        .foregroundStyle(lineColor(line))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(lineBackground(line))
                }
            }
            .textSelection(.enabled)
        }
        .frame(maxHeight: 320)
    }

    private func lineColor(_ line: Substring) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return .green }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return .red }
        if line.hasPrefix("@@") { return .blue }
        return .primary
    }

    private func lineBackground(_ line: Substring) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return .green.opacity(0.08) }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return .red.opacity(0.08) }
        return .clear
    }
}

private struct NoticeRow: View {
    let notice: SystemNotice

    var body: some View {
        if notice.level == .output {
            // Slash command output is drawn for a terminal (boxes, aligned
            // columns): keep it monospaced and let wide lines scroll.
            ScrollView(.horizontal, showsIndicators: false) {
                Text(notice.text)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(10)
            }
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
        } else {
            Label(notice.text, systemImage: symbol)
                .font(.callout)
                .foregroundStyle(notice.level == .error ? .red : .secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal)
        }
    }

    private var symbol: String {
        switch notice.level {
        case .error: "exclamationmark.triangle"
        case .review: "sparkles"
        case .info, .output: "info.circle"
        }
    }
}

/// A settled turn's folded work: "Worked for 1m 12s" with a chevron.
/// Toggling never animates (the caller disables animations): a row-height
/// animation inside the transcript List strands its scroll position.
struct WorkLogRow: View {
    let fold: WorkFold
    let expanded: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.caption2)
                Text(fold.title)
                Spacer()
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal)
        .accessibilityLabel("\(fold.title), \(expanded ? "expanded" : "collapsed")")
        .accessibilityHint(expanded ? "Hides this turn's work" : "Shows this turn's work")
    }
}
