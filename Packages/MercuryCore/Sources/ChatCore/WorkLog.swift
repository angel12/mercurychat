import Foundation
import MercuryKit

/// A settled turn's work folded into one "Worked for 1m 12s" row (Desktop
/// `components/assistant-ui/thread/turn-work-fold.tsx`).
public struct WorkFold: Sendable, Equatable, Identifiable {
    /// The turn's key: its prompt item's id, or its first item's when the
    /// prompt isn't on screen.
    public var id: String
    /// The first folded item: the summary row is drawn in its place.
    public var firstItemID: String
    /// Every folded item, the first included.
    public var itemIDs: Set<String>
    /// Seconds from the prompt to the turn's end; nil when no timing is known.
    public var duration: TimeInterval?

    public init(id: String, firstItemID: String, itemIDs: Set<String>, duration: TimeInterval?) {
        self.id = id
        self.firstItemID = firstItemID
        self.itemIDs = itemIDs
        self.duration = duration
    }

    public var title: String {
        duration.map { "Worked for \(WorkLog.formatDuration($0))" } ?? "Worked"
    }
}

/// The work-fold rule, applied to a transcript.
///
/// - A turn runs from a user item to the next one (the first turn may start
///   without one). A steer or correction echo starts a new segment.
/// - Work is every assistant and tool item up to the turn's last *work*
///   item: a drawn tool row, or a reasoning-only bubble. A bubble with text
///   after that point is the answer and stays visible, its thinking included.
/// - A turn with no drawn tool call doesn't fold. Todo tools aren't work.
/// - User items, notices and error bubbles never fold.
/// - While `running`, the turn holding the newest assistant or tool item and
///   every later turn stay open.
public enum WorkLog {
    /// "Expand work logs" (Settings): folds start expanded.
    public static let expandPreferenceKey = "expandWorkLogs"

    /// `45s`, `9m 54s`, `1h 2m` (Desktop `formatWorkDuration`).
    public static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 { return "\(total)s" }
        if total < 3600 {
            let s = total % 60
            return s > 0 ? "\(total / 60)m \(s)s" : "\(total / 60)m"
        }
        let m = (total % 3600) / 60
        return m > 0 ? "\(total / 3600)h \(m)m" : "\(total / 3600)h"
    }

    /// `starts`: a turn's measured start by turn key (`turn_started_at`).
    /// `ends`: a live turn's measured end by turn key. Without them a turn
    /// runs from its earliest to its latest item timestamp (a reloaded chat).
    public static func folds(
        in items: [TranscriptItem], running: Bool,
        starts: [String: Date] = [:], ends: [String: Date] = [:]
    ) -> [WorkFold] {
        let turns = segments(of: items)
        let liveFrom: Int? =
            running
            ? items.lastIndex(where: isActivity).flatMap { last in
                turns.first { $0.contains(last) }?.lowerBound
            }
            : nil
        var folds: [WorkFold] = []
        for turn in turns {
            if let liveFrom, turn.lowerBound >= liveFrom { break }
            if let fold = fold(items, turn, starts: starts, ends: ends) { folds.append(fold) }
        }
        return folds
    }

    /// The key of the turn holding the newest assistant or tool item: the
    /// one running or just settled.
    static func turnKey(in items: [TranscriptItem]) -> String? {
        guard let last = items.lastIndex(where: isActivity) else { return nil }
        return segments(of: items).first { $0.contains(last) }.map { items[$0.lowerBound].id }
    }

    static func segments(of items: [TranscriptItem]) -> [Range<Int>] {
        guard !items.isEmpty else { return [] }
        var bounds = [0]
        for (index, item) in items.enumerated() where index > 0 {
            if case .user = item { bounds.append(index) }
        }
        bounds.append(items.count)
        return zip(bounds, bounds.dropFirst()).map { $0..<$1 }
    }

    private static func fold(
        _ items: [TranscriptItem], _ turn: Range<Int>,
        starts: [String: Date], ends: [String: Date]
    ) -> WorkFold? {
        guard turn.contains(where: { isCountedTool(items[$0]) }),
            let boundary = turn.last(where: { isWork(items[$0]) })
        else { return nil }
        let folded = (turn.lowerBound...boundary).filter { isFoldable(items[$0]) }
        guard let first = folded.first else { return nil }
        let key = items[turn.lowerBound].id
        let stamps = turn.compactMap { timestamp(items[$0]) }
        let start = starts[key] ?? stamps.min()
        let end = ends[key] ?? stamps.max()
        var duration: TimeInterval?
        if let start, let end, end > start { duration = end.timeIntervalSince(start) }
        return WorkFold(
            id: key, firstItemID: items[first].id,
            itemIDs: Set(folded.map { items[$0].id }), duration: duration)
    }

    private static func isActivity(_ item: TranscriptItem) -> Bool {
        switch item {
        case .assistant, .tool: true
        case .user, .notice: false
        }
    }

    private static func isCountedTool(_ item: TranscriptItem) -> Bool {
        if case .tool(let tool) = item { return !TodoState.isTodoTool(tool.name) }
        return false
    }

    private static func isWork(_ item: TranscriptItem) -> Bool {
        switch item {
        case .tool(let tool):
            return !TodoState.isTodoTool(tool.name)
        case .assistant(let message):
            return message.error == nil && message.text.isEmpty && !message.reasoning.isEmpty
        case .user, .notice:
            return false
        }
    }

    private static func isFoldable(_ item: TranscriptItem) -> Bool {
        switch item {
        case .assistant(let message): message.error == nil
        case .tool(let tool): !TodoState.isTodoTool(tool.name)
        case .user, .notice: false
        }
    }

    private static func timestamp(_ item: TranscriptItem) -> Date? {
        switch item {
        case .user(let message): message.timestamp
        case .assistant(let message): message.timestamp
        case .tool(let tool): tool.timestamp
        case .notice: nil
        }
    }
}
