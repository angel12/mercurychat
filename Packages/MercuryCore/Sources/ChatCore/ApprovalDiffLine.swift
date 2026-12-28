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
        // By scalar: a line that starts with a combining mark joins it to its
        // sign as one Character, which would then match neither.
        kind = switch line.unicodeScalars.first {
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
        case .added: "Added: \(content)"
        case .removed: "Removed: \(content)"
        case .hunk, .context: text
        }
    }

    private var content: String { String(text.unicodeScalars.dropFirst()) }
}
