import Foundation
import MercuryKit

/// One row of a session list with branches nested under their parent.
public struct SessionListRow: Equatable, Sendable, Identifiable {
    public var summary: SessionSummary
    /// Drawn indented one level (any depth of branch).
    public var isNested: Bool
    /// `SessionBranchTree.displayTitle`.
    public var displayTitle: String
    public var id: String { summary.storedID }
}

/// Branch nesting and titles for the session lists (Desktop
/// session-branch-tree.ts and `branchDisplayTitle`).
public enum SessionBranchTree {
    /// Desktop `forkParentId`, before the list lookup: no parent for
    /// subagent or internal rows, none after a reset, else `_branched_from`,
    /// else `parent_session_id`.
    public static func forkParentCandidate(_ row: SessionSummary) -> String? {
        if row.source == "subagent" || row.isInternalChild { return nil }
        if row.resetFrom != nil { return nil }
        return row.branchedFrom ?? row.parentSessionID
    }

    /// The listed row `row` nests under, by id or by lineage root, never one
    /// of `row`'s own lineage (a compression continuation is not a branch).
    public static func forkParentID(
        _ row: SessionSummary, rowsByID: [String: SessionSummary]
    ) -> String? {
        guard let candidate = forkParentCandidate(row) else { return nil }
        let parent =
            rowsByID[candidate]
            ?? rowsByID.values.first { $0.lineageRootID == candidate && $0.storedID != row.storedID }
        guard let parent else { return nil }
        var ownLineage = Set(row.lineageIDs)
        ownLineage.insert(row.storedID)
        if let root = row.lineageRootID { ownLineage.insert(root) }
        guard !ownLineage.contains(candidate), !ownLineage.contains(parent.storedID) else { return nil }
        return parent.storedID
    }

    /// `sessions` with each branch right after its parent (depth-first),
    /// children newest first. Top-level rows keep their input order, so a
    /// parent keeps its own recency position. Rows in a parent cycle fall
    /// back to top level.
    public static func nestedRows(_ sessions: [SessionSummary]) -> [SessionListRow] {
        var rowsByID: [String: SessionSummary] = [:]
        for session in sessions where rowsByID[session.storedID] == nil {
            rowsByID[session.storedID] = session
        }
        var parentOf: [String: String] = [:]
        for (id, session) in rowsByID {
            parentOf[id] = forkParentID(session, rowsByID: rowsByID)
        }
        // Follow each parent chain once. Only detach the loop itself, so a
        // branch leading into a cycle stays under its original parent.
        var visited = Set<String>()
        for start in rowsByID.keys where !visited.contains(start) {
            var path = Set<String>()
            var id = start
            while let parent = parentOf[id], visited.insert(id).inserted {
                path.insert(id)
                id = parent
            }
            if path.contains(id) {
                while let parent = parentOf.removeValue(forKey: id) {
                    id = parent
                }
            }
        }
        var children: [String: [(offset: Int, row: SessionSummary)]] = [:]
        for (offset, session) in sessions.enumerated() {
            guard let parent = parentOf[session.storedID] else { continue }
            children[parent, default: []].append((offset, session))
        }
        for key in children.keys {
            children[key]?.sort { a, b in
                let dateA = a.row.updatedAt ?? .distantPast
                let dateB = b.row.updatedAt ?? .distantPast
                return dateA != dateB ? dateA > dateB : a.offset < b.offset
            }
        }
        var rows: [SessionListRow] = []
        var emitted = Set<String>()
        func emit(_ session: SessionSummary, nested: Bool, parentTitle: String?) {
            guard emitted.insert(session.storedID).inserted else { return }
            rows.append(
                SessionListRow(
                    summary: session, isNested: nested,
                    displayTitle: displayTitle(session, parentTitle: parentTitle)))
            for child in children[session.storedID] ?? [] {
                emit(child.row, nested: true, parentTitle: session.title)
            }
        }
        for session in sessions where parentOf[session.storedID] == nil {
            emit(session, nested: false, parentTitle: nil)
        }
        return rows
    }

    /// Desktop `branchDisplayTitle`: a user title wins; a derived, empty or
    /// auto (`<parent> #N`) title on a branch shows its first new message;
    /// else the stored title.
    public static func displayTitle(_ row: SessionSummary, parentTitle: String?) -> String {
        let title = row.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if row.titleSource == "user", !title.isEmpty { return title }
        if let first = row.firstBranchMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
            !first.isEmpty,
            title.isEmpty || row.titleSource == "derived"
                || isAutoBranchTitle(title, parentTitle: parentTitle)
        {
            return first
        }
        return title.isEmpty ? "Untitled session" : title
    }

    /// The server's branch name: the parent's title plus ` #N`.
    static func isAutoBranchTitle(_ title: String, parentTitle: String?) -> Bool {
        guard let parent = parentTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
            !parent.isEmpty,
            let suffix = title.range(of: #" #\d+$"#, options: .regularExpression)
        else { return false }
        return title[..<suffix.lowerBound] == parent
    }

    /// The fork point of `storedID`'s row: its `fork_after_row_id` and fork
    /// parent, titled from the parent's listed row or "parent chat". Nil for
    /// a row that isn't a branch or isn't listed.
    public static func forkPoint(for storedID: String, in rows: [SessionSummary]) -> ForkPoint? {
        guard let row = rows.first(where: { $0.storedID == storedID }),
            let after = row.forkAfterRowID, after >= 0,
            let candidate = forkParentCandidate(row)
        else { return nil }
        let parent =
            rows.first { $0.storedID == candidate }
            ?? rows.first { $0.lineageRootID == candidate && $0.storedID != storedID }
        let title = parent?.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return ForkPoint(
            sessionID: storedID, parentID: parent?.storedID ?? candidate,
            parentTitle: title.isEmpty ? "parent chat" : title, afterRowID: after)
    }
}
