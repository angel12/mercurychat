import Foundation
import MercuryKit

/// One row of the session's Subagents list: a live child, or a recently
/// failed background delegation.
public struct SubagentRow: Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var statusText: String
    public var detail: String
    public var startedAt: Date?
    public var isLive: Bool
    public var error: String?
    public var isSelectable: Bool { isLive }
}

public enum SubagentRows {
    /// Live children (oldest start first, unknown start last), then failed
    /// delegations (newest completion first).
    public static func rows(_ roster: SubagentRoster) -> [SubagentRow] {
        let live = roster.subagents.sorted { a, b in
            switch (a.startedAt, b.startedAt) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            default: return false
            }
        }
        let failed = roster.failedDelegations.sorted {
            ($0.completedAt ?? .distantPast) > ($1.completedAt ?? .distantPast)
        }
        return live.map { agent in
            SubagentRow(
                id: agent.id, title: title(agent.goal), statusText: statusText(agent.status.rawValue),
                detail: detail(model: agent.model, toolCount: agent.toolCount, lastTool: agent.lastTool),
                startedAt: agent.startedAt, isLive: !agent.status.isTerminal, error: nil)
        } + failed.map { task in
            SubagentRow(
                id: "delegation:" + task.id, title: title(task.goal), statusText: statusText(task.status),
                detail: "", startedAt: task.dispatchedAt, isLive: false, error: task.error)
        }
    }

    public static func summary(_ roster: SubagentRoster) -> String {
        let running = roster.subagents.filter { !$0.status.isTerminal }.count
        return running == 0 ? "None running" : "\(running) running"
    }

    static func title(_ goal: String?) -> String {
        guard let goal, !goal.isEmpty else { return "Subagent" }
        return goal
    }

    static func statusText(_ raw: String) -> String {
        switch raw {
        case "running": return "Running"
        case "queued": return "Queued"
        case "completed": return "Completed"
        case "failed", "error": return "Failed"
        case "timeout": return "Timed out"
        case "interrupted": return "Stopped"
        default:
            let spaced = raw.replacingOccurrences(of: "_", with: " ")
            return spaced.prefix(1).uppercased() + spaced.dropFirst()
        }
    }

    static func detail(model: String?, toolCount: Int?, lastTool: String?) -> String {
        var parts: [String] = []
        if let model { parts.append(model) }
        if let toolCount { parts.append(toolCount == 1 ? "1 tool" : "\(toolCount) tools") }
        if let lastTool { parts.append(lastTool) }
        return parts.joined(separator: " · ")
    }
}

/// One row of the session's Checkpoints list.
public struct CheckpointRow: Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var shortHash: String
    public var timestamp: Date?
}

public enum CheckpointRows {
    public static func rows(_ list: CheckpointList) -> [CheckpointRow] {
        list.checkpoints.map {
            CheckpointRow(
                id: $0.hash, title: $0.label.isEmpty ? "Checkpoint" : $0.label,
                shortHash: $0.shortHash, timestamp: $0.timestamp)
        }
    }
}

/// The subagent detail page's output tail across polls.
public enum SubagentTailState {
    /// A good tail is never replaced by an unavailable one: once a child
    /// ends, the server refuses its tail, and the last output should stay.
    public static func merge(old: SubagentTail?, new: SubagentTail) -> SubagentTail {
        if new.available { return new }
        if let old, old.available { return old }
        return new
    }

    /// The Output section's footer. After `merge`, an unavailable tail means
    /// no output was ever seen.
    public static func footer(tail: SubagentTail?, finished: Bool) -> String? {
        if tail?.available == true {
            return tail?.truncated == true ? "Showing the last 16 KB." : nil
        }
        if finished { return "No output was captured." }
        return tail == nil ? nil : "Waiting for output…"
    }
}

/// Copy for a checkpoint restore's outcome.
public enum CheckpointRestoreCopy {
    public static func summary(_ restore: CheckpointRestore) -> String {
        guard let files = restore.restoredFiles else { return "Restored the folder to this checkpoint." }
        switch files.count {
        case 0: return "No files needed restoring."
        case 1: return "Restored 1 file."
        default: return "Restored \(files.count) files."
        }
    }

    /// A whole-folder restore is a plain checkout, so the user's own edits
    /// were not kept.
    public static func note(_ restore: CheckpointRestore) -> String? {
        restore.restoredFiles == nil ? "Edits you made yourself may have been undone too." : nil
    }

    /// `session_busy` from a restore may come after the files were restored
    /// (the server refused only the chat rewind).
    public static let busyDuringRestore =
        "The chat got busy during the restore. Files may already be restored. Check the checkpoint list before you try again."
}

/// Copy after Stop on a subagent.
public enum SubagentStopCopy {
    /// `found` false is ambiguous: after a cached-agent rebuild the server
    /// still lists a running child it can no longer reach. `roster` is a
    /// fresh list taken after the stop (nil when it failed to load).
    public static func result(found: Bool, subagentID: String, roster: SubagentRoster?) -> String {
        if found { return "Stopped." }
        guard let roster else { return "Couldn’t verify whether the subagent stopped." }
        if let child = roster.subagents.first(where: { $0.id == subagentID }), !child.status.isTerminal {
            return "Couldn't stop it from this chat right now."
        }
        return "It had already finished."
    }
}
