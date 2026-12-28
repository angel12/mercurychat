import ChatCore
import MercuryKit
import SwiftUI

/// The wording of what an approval card says about itself. Follows Hermes
/// Desktop's, so the same request reads the same on both.
enum ApprovalContextCopy {
    struct Fact: Equatable {
        let label: String
        let value: String
    }

    static let unavailable =
        "Unavailable right now. This command won’t run, and Hermes won’t run it anywhere else instead."

    /// Where a command runs. Nil on the agent's own machine, the usual case,
    /// and when the backend didn't say.
    static func runsOn(_ backend: String?) -> String? {
        switch backend {
        case nil, "local": nil
        // Not necessarily the device Mercury is on, so never "this computer".
        case "device": "Runs on your computer, outside the agent’s sandbox"
        case "ssh": "Runs on the agent’s SSH host"
        case "docker": "Runs in the agent’s Docker container"
        case "modal", "managed_modal", "daytona", "vercel_sandbox": "Runs in the agent’s cloud sandbox"
        case .some(let name): "Runs in the agent’s \(name) environment"
        }
    }

    static func facts(_ boundary: ApprovalBoundary) -> [Fact] {
        var files =
            switch boundary.mountScope {
            case .host: "That entire host"
            case .device: "Your whole computer"
            case .unknown: "Not reported"
            case .listed:
                switch boundary.mountPaths {
                case nil: "Not reported"
                case []?: "No folders mounted"
                case let paths?: paths.joined(separator: ", ")
                }
            }
        if boundary.hostAccess { files += " · host access enabled" }
        let network =
            switch boundary.networkPolicy {
            case .unrestricted: "No sandbox limit"
            case .on: "On"
            case .off: "Off"
            case .unknown: "Not reported"
            }
        return [Fact(label: "Files", value: files), Fact(label: "Network", value: network)]
    }

    static func facts(_ effect: ApprovalEffect) -> [Fact] {
        let reaches =
            switch effect.action {
            case .send: "Sends to"
            case .draft: "Draft for"
            case .delete: "Deletes in"
            }
        var facts = [
            Fact(
                label: reaches,
                value: effect.recipients.isEmpty
                    ? "Recipients not read by Hermes" : effect.recipients.joined(separator: ", ")),
            Fact(label: "Acts as", value: effect.account ?? "The signed-in account (not known yet)"),
        ]
        if !effect.unreadable.isEmpty {
            facts.append(Fact(label: "Not read by Hermes", value: effect.unreadable.joined(separator: ", ")))
        }
        return facts
    }

    static func consequence(_ effect: ApprovalEffect) -> String {
        let undo =
            switch effect.reversible {
            case true?: "Can be undone."
            case false?: "Can’t be undone."
            case nil: "Hermes can’t tell whether this can be undone."
            }
        return effect.action == .draft ? "Saved as a draft. Nothing is sent. \(undo)" : undo
    }

    /// `why` with the saved rules it quotes in backticks set as code.
    static func why(_ text: String) -> AttributedString {
        text.split(separator: "`", omittingEmptySubsequences: false).enumerated()
            .reduce(into: AttributedString()) { result, part in
                var run = AttributedString(String(part.element))
                if part.offset % 2 == 1 { run.inlinePresentationIntent = .code }
                result += run
            }
    }
}

/// Where the command runs and what it can reach there.
struct ApprovalBoundaryView: View {
    let request: ApprovalRequest

    var body: some View {
        if let runsOn = ApprovalContextCopy.runsOn(request.runsOn) {
            let isDevice = request.runsOn == "device"
            VStack(alignment: .leading, spacing: 4) {
                Label(runsOn, systemImage: isDevice ? "desktopcomputer" : "server.rack")
                    .font(.callout.weight(isDevice ? .semibold : .regular))
                if let boundary = request.boundary {
                    if boundary.availability == .unavailable {
                        Label(ApprovalContextCopy.unavailable, systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                    ApprovalFactsView(facts: ApprovalContextCopy.facts(boundary))
                }
            }
        }
    }
}

/// What a connector call will do: whom it reaches, as whom, and whether it
/// can be undone.
struct ApprovalEffectView: View {
    let effect: ApprovalEffect

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ApprovalFactsView(facts: ApprovalContextCopy.facts(effect))
            Text(ApprovalContextCopy.consequence(effect))
                .font(.caption)
                .foregroundStyle(effect.reversible == false ? .primary : .secondary)
        }
    }
}

/// What follows the command: what a connector call will do, and why Hermes
/// asked. Below the command so the thing to approve comes first.
struct ApprovalContextDetails: View {
    let request: ApprovalRequest

    var body: some View {
        if let effect = request.effect {
            ApprovalEffectView(effect: effect)
        }
        if let why = request.why {
            Text(ApprovalContextCopy.why(why))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct ApprovalFactsView: View {
    let facts: [ApprovalContextCopy.Fact]

    var body: some View {
        ForEach(facts, id: \.label) { fact in
            Text("\(Text(fact.label).foregroundStyle(.secondary))  \(fact.value)")
                .font(.caption)
                .textSelection(.enabled)
        }
    }
}

/// The change a file write would make.
struct ApprovalFileDiffView: View {
    let change: ApprovalFileDiff

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(change.path)
                .font(.callout.monospaced())
                .textSelection(.enabled)
            ApprovalReviewBox(text: change.diff, noun: "change") {
                let lines = ApprovalDiffLine.lines(of: change.diff)
                // Lazy: a diff can be 40,000 characters. Lines wrap, so none
                // of one is hidden off to the side.
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(lines.indices, id: \.self) { index in
                        let line = lines[index]
                        Text(line.text.isEmpty ? " " : line.text)
                            .font(.caption.monospaced())
                            .foregroundStyle(line.kind == .hunk ? .secondary : .primary)
                            .padding(.horizontal, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(tint(line.kind))
                            .accessibilityLabel(line.accessibilityText)
                    }
                }
                .textSelection(.enabled)
                .padding(.vertical, 8)
            }
            if change.isPartial {
                Label(
                    "This change is too long to show in full: its middle is left out.",
                    systemImage: "exclamationmark.triangle")
                    .font(.caption)
            }
        }
    }

    private func tint(_ kind: ApprovalDiffLine.Kind) -> Color {
        switch kind {
        case .added: .green.opacity(0.18)
        case .removed: .red.opacity(0.18)
        case .hunk, .context: .clear
        }
    }
}

/// Text the user approves. All of it is always reachable before a choice is
/// made (#103): a short one renders in full; a long one scrolls inside a
/// bounded box (the card is pinned above the composer, so it can't grow
/// unbounded), says how long it is, and can expand to a taller box.
struct ApprovalReviewBox<Content: View>: View {
    let preview: ApprovalCommandPreview
    /// What the text is, in the length note and the expand button.
    let noun: String
    @ViewBuilder let content: Content
    @State private var showsAll = false
    /// About six rows of callout monospaced text, tracking Dynamic Type.
    @ScaledMetric(relativeTo: .callout) private var scaledHeight: CGFloat = 130

    init(text: String, noun: String, @ViewBuilder content: () -> Content) {
        preview = ApprovalCommandPreview(command: text)
        self.noun = noun
        self.content = content()
    }

    /// Capped so the choices stay on screen at accessibility text sizes.
    private var collapsedHeight: CGFloat { min(scaledHeight, 200) }

    var body: some View {
        if preview.needsExpansion {
            ScrollView(.vertical) { content }
                .scrollIndicators(.visible)
                // Fixed, not max, heights: the transcript List above is also
                // flexible, and a max-only frame loses most of the space to
                // it, so expanding barely grew the box on iPhone.
                .frame(height: showsAll ? max(320, collapsedHeight) : collapsedHeight)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            ViewThatFits(in: .horizontal) {
                HStack {
                    lengthNote
                    Spacer()
                    toggle
                }
                VStack(alignment: .leading, spacing: 4) {
                    lengthNote
                    toggle
                }
            }
        } else {
            content
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }

    private var lengthNote: some View {
        Text(preview.lineCount == 1
            ? "Long \(noun) — scroll to review all of it"
            : "\(preview.lineCount) lines — scroll to review all of them")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private var toggle: some View {
        Button(showsAll ? "Show Less" : "Show Full \(noun.capitalized)") {
            showsAll.toggle()
        }
        .font(.caption)
        .buttonStyle(.borderless)
    }
}
