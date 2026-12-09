import Foundation

/// Where a branch's transcript was cut from its parent.
public struct ForkPoint: Equatable, Sendable {
    /// The branch (this chat).
    public var sessionID: String
    public var parentID: String
    /// The parent's title, or "parent chat".
    public var parentTitle: String
    /// `fork_after_row_id`: the parent's last copied row (0 = before the first).
    public var afterRowID: Int

    public init(sessionID: String, parentID: String, parentTitle: String, afterRowID: Int) {
        self.sessionID = sessionID
        self.parentID = parentID
        self.parentTitle = parentTitle
        self.afterRowID = afterRowID
    }
}

/// The divider's slot: above the first item, or right after an item.
/// Anchoring after the item that precedes the boundary means live appends
/// never move the row (no mid-list insert while the transcript pins).
public enum ForkMarkerPlacement: Equatable, Sendable {
    case top
    case after(String)
}

public enum ForkMarker {
    /// The marker's stable list identity.
    public static func rowID(sessionID: String) -> String { "fork-" + sessionID }

    /// Before the first item whose row id is past `boundary`.
    /// - A `0` boundary is at the top, but only with no older page left.
    /// - Hidden when older pages remain and no loaded item is at or below
    ///   the boundary (it lies in history that hasn't loaded).
    /// - With every loaded row at or below it, after the last of them, so
    ///   before any new messages.
    public static func placement(
        in items: [TranscriptItem], boundary: Int, hasOlderHistory: Bool
    ) -> ForkMarkerPlacement? {
        if boundary <= 0 { return hasOlderHistory ? nil : .top }
        let anyAtOrBelow = items.contains { $0.rowID.map { $0 <= boundary } ?? false }
        if hasOlderHistory, !anyAtOrBelow { return nil }
        if let first = items.firstIndex(where: { $0.rowID.map { $0 > boundary } ?? false }) {
            return first == 0 ? .top : .after(items[first - 1].id)
        }
        if let last = items.lastIndex(where: { $0.rowID.map { $0 <= boundary } ?? false }) {
            return .after(items[last].id)
        }
        return nil
    }
}
