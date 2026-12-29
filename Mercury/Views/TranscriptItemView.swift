import ChatCore
import MercuryKit
import SwiftUI

/// One transcript row: user bubble, assistant bubble (markdown + collapsible
/// thinking), tool activity, or system notice.
struct TranscriptItemView: View {
    let item: TranscriptItem
    /// Called with the message id when the user taps retry on a failed send.
    var onRetryUser: ((String) -> Void)? = nil
    var onDiscardUser: ((String) -> Void)? = nil
    /// "Branch in new chat" on assistant replies. A plain value (the tap
    /// goes through `\.branchAction`), so unchanged bubbles still diff out
    /// on every streamed token.
    var branch: BranchMenuState = .hidden

    var body: some View {
        switch item {
        case .user(let message):
            UserBubble(message: message, onRetry: onRetryUser, onDiscard: onDiscardUser)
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

/// "Branched from Parent title": the divider where a branch's copied
/// history ends. The parent title opens the parent chat through
/// `\.openForkParent`, so the row holds only values and diffs out while a
/// reply streams.
struct ForkMarkerRow: View {
    let parentTitle: String
    let parentID: String
    @Environment(\.openForkParent) private var openForkParent

    var body: some View {
        HStack(spacing: 8) {
            rule
            HStack(spacing: 4) {
                Image(systemName: "arrow.triangle.branch")
                    .accessibilityHidden(true)
                Text("Branched from")
                Button {
                    openForkParent?(parentID)
                } label: {
                    Text(parentTitle).italic().lineLimit(1)
                }
                .buttonStyle(.borderless)
                .disabled(openForkParent == nil)
                .accessibilityHint("Opens the parent chat")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .layoutPriority(1)
            rule
        }
        .padding(.horizontal)
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }

    private var rule: some View {
        Rectangle()
            .fill(Color.secondary.opacity(0.3))
            .frame(height: 1)
            .accessibilityHidden(true)
    }
}

/// A chat's callbacks stay equivalent across body updates so streaming
/// tokens don't invalidate unchanged bubbles.
struct ChatAction<Input>: Equatable {
    let chatID: UUID
    let perform: @MainActor (Input) -> Void

    @MainActor func callAsFunction(_ input: Input) { perform(input) }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.chatID == rhs.chatID }
}

/// Opens the parent chat by its stored ID.
typealias OpenForkParentAction = ChatAction<String>

private struct OpenForkParentKey: EnvironmentKey {
    static let defaultValue: OpenForkParentAction? = nil
}

extension EnvironmentValues {
    var openForkParent: OpenForkParentAction? {
        get { self[OpenForkParentKey.self] }
        set { self[OpenForkParentKey.self] = newValue }
    }
}

/// Branches from a persisted reply row ID.
typealias BranchAction = ChatAction<Int>

private struct BranchActionKey: EnvironmentKey {
    static let defaultValue: BranchAction? = nil
}

extension EnvironmentValues {
    var branchAction: BranchAction? {
        get { self[BranchActionKey.self] }
        set { self[BranchActionKey.self] = newValue }
    }
}

/// Replies to a message, by its transcript id.
typealias ReplyAction = ChatAction<String>

private struct ReplyActionKey: EnvironmentKey {
    static let defaultValue: ReplyAction? = nil
}

extension EnvironmentValues {
    var replyAction: ReplyAction? {
        get { self[ReplyActionKey.self] }
        set { self[ReplyActionKey.self] = newValue }
    }
}

/// The quoted line above a reply, in its bubble and in the composer.
struct ReplyQuote: View {
    let target: ReplyTarget
    var lineLimit = 2

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "arrowshape.turn.up.left")
            Text(target.excerpt)
                .lineLimit(lineLimit)
                .multilineTextAlignment(.leading)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            target.author == .user
                ? "Reply to your message: \(target.excerpt)" : "Reply to the agent: \(target.excerpt)")
    }
}

/// Reply and Copy. A context menu takes the long-press (right-click on macOS)
/// from the selectable text, so it offers Copy itself.
private struct MessageMenuItems: View {
    let id: String
    let text: String
    /// Nil for a message that can't be replied to.
    let reply: ReplyAction?

    var body: some View {
        if let reply {
            Button {
                reply(id)
            } label: {
                Label("Reply", systemImage: "arrowshape.turn.up.left")
            }
        }
        Button {
            Clipboard.copy(text)
        } label: {
            Label("Copy", systemImage: "doc.on.doc")
        }
        .disabled(text.isEmpty)
    }
}

private struct UserBubble: View {
    let message: UserMessage
    var onRetry: ((String) -> Void)? = nil
    var onDiscard: ((String) -> Void)? = nil
    @Environment(\.playClip) private var playClip
    @Environment(\.replyAction) private var replyAction

    var body: some View {
        HStack {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 4) {
                if let reply = message.replyTo {
                    ReplyQuote(target: reply)
                }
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
                                } else if attachment.isPlayable, let playClip {
                                    // A clip: the chip opens the player.
                                    Button {
                                        playClip(attachment)
                                    } label: {
                                        chip(attachment, trailing: "play.fill")
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Play \(attachment.filename)")
                                } else {
                                    // No preview bytes — hydrated rows, and
                                    // live file/PDF echoes, which never carry a
                                    // thumbnail. A compact chip, icon per kind.
                                    chip(attachment)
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
            .contextMenu {
                MessageMenuItems(
                    id: message.id, text: message.text,
                    reply: TranscriptItem.user(message).replyTarget == nil ? nil : replyAction)
                if message.sendState == .failed, let onDiscard {
                    Button(role: .destructive) {
                        onDiscard(message.id)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
        }
        .padding(.horizontal)
    }

    /// A byte-less attachment chip: kind icon, name, and an optional
    /// trailing symbol (the play badge on a clip).
    private func chip(_ attachment: MessageAttachment, trailing: String? = nil) -> some View {
        HStack(spacing: 5) {
            Label(attachment.filename, systemImage: attachment.kind.chipIcon)
                .lineLimit(1)
            if let trailing {
                Image(systemName: trailing)
                    .imageScale(.small)
                    .foregroundStyle(.tint)
            }
        }
        .font(.caption)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.quaternary, in: Capsule())
        .contentShape(Capsule())
    }
}

private struct AssistantBubble: View {
    let message: AssistantMessage
    var branch: BranchMenuState = .hidden
    @Environment(\.branchAction) private var branchAction
    @Environment(\.replyAction) private var replyAction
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
        MessageMenuItems(
            id: message.id, text: message.text,
            reply: TranscriptItem.assistant(message).replyTarget == nil ? nil : replyAction)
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
                        Image(systemName: "stop.circle")
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Finished")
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
