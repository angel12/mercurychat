import Foundation

/// One line of the diff on an approval card. Hermes sends these diffs without
/// `---`/`+++` file headers, so unlike elsewhere a line that starts that way
/// is a change (removing `-- check` reads `--- check`) and must be marked.
public struct ApprovalDiffLine: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case added, removed, hunk, context }

    public let kind: Kind
    public let text: String

    public init(_ line: some StringProtocol) {
        text = String(line)
        kind = switch line.first {
        case "+": .added
        case "-": .removed
        case "@": .hunk
        default: .context
        }
    }

    public static func lines(of diff: String) -> [ApprovalDiffLine] {
        diff.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { ApprovalDiffLine($0) }
    }

    /// Spoken by VoiceOver, which doesn't read the tint and may skip the sign.
    public var accessibilityText: String {
        switch kind {
        case .added: "Added: \(text.dropFirst())"
        case .removed: "Removed: \(text.dropFirst())"
        case .hunk, .context: text
        }
    }
}
