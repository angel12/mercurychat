import Foundation
import MercuryKit

/// One row of the session settings' Worktrees section: a checkout and the
/// lanes (main chat, subagents) that worked in it.
public struct WorktreeRow: Equatable, Sendable, Identifiable {
    public var path: String
    /// The path's last component.
    public var folder: String
    /// The branch, or "detached".
    public var branch: String
    /// "Main chat", subagent goals ("Subagent" without one), joined by ", ".
    public var lanes: String
    public var id: String { path }
}

public enum WorktreeRows {
    /// Grouped by path in order of first appearance; lanes de-duplicated.
    public static func rows(_ worktrees: [SessionWorktree]) -> [WorktreeRow] {
        var order: [String] = []
        var branches: [String: String] = [:]
        var lanes: [String: [String]] = [:]
        for worktree in worktrees {
            if lanes[worktree.path] == nil {
                order.append(worktree.path)
                lanes[worktree.path] = []
            }
            if branches[worktree.path] == nil, let branch = worktree.branch {
                branches[worktree.path] = branch
            }
            let lane = worktree.subagentID == nil ? "Main chat" : (worktree.goal ?? "Subagent")
            if lanes[worktree.path]?.contains(lane) == false { lanes[worktree.path]?.append(lane) }
        }
        return order.map { path in
            WorktreeRow(
                path: path, folder: (path as NSString).lastPathComponent,
                branch: branches[path] ?? "detached",
                lanes: (lanes[path] ?? []).joined(separator: ", "))
        }
    }
}
