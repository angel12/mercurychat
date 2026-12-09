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
/// - A turn runs from one boundary to the next (the first turn may start
///   without one). A boundary is a shown user item, a notice for a turn the
///   backend started itself (`SystemNotice.opensTurn`), or the first item of
///   a prompt that was sent mid-turn and ran later (`TurnBoundaries`).
/// - Work is every assistant and tool item up to the turn's last *work*
///   item: a drawn tool row, or a reasoning-only bubble. A bubble with text
///   after that point is the answer and stays visible, its thinking included.
/// - A turn with no drawn tool call doesn't fold. Todo tools aren't work.
/// - User items, notices and error bubbles never fold.
/// - While `running`, the last turn stays open.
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
        starts: [String: Date] = [:], ends: [String: Date] = [:],
        boundaries: TurnBoundaries = TurnBoundaries()
    ) -> [WorkFold] {
        var turns = segments(of: items, boundaries)
        // The last turn is the live one: it stays open, even before its
        // first reply lands.
        if running, !turns.isEmpty { turns.removeLast() }
        return turns.compactMap { fold(items, $0, starts: starts, ends: ends) }
    }

    /// The key of the last turn: the one running, or the one just settled.
    /// `withActivity`: nil unless that turn holds an assistant or tool item
    /// (a run that produced nothing measures nothing).
    static func turnKey(
        in items: [TranscriptItem], boundaries: TurnBoundaries = TurnBoundaries(),
        withActivity: Bool = false
    ) -> String? {
        guard let last = segments(of: items, boundaries).last else { return nil }
        if withActivity, !last.range.contains(where: { isActivity(items[$0]) }) { return nil }
        return last.key
    }

    /// Prefix of a lead segment's key when its first item's id is taken.
    static let leadKeyPrefix = "lead:"

    struct Segment: Equatable {
        var range: Range<Int>
        var key: String
    }

    static func segments(of items: [TranscriptItem], _ boundaries: TurnBoundaries) -> [Segment] {
        guard !items.isEmpty else { return [] }
        // An anchored prompt is a boundary at its anchor only.
        let anchored = Set(boundaries.anchors.values)
        // The first item always leads a segment. When it is an anchored echo
        // (sent while an earlier, unloaded turn ran), its own key belongs to
        // the anchor's segment: the lead gets a key no item id can take.
        let first = items[0].id
        let leadKey =
            boundaries.anchors[first]
            ?? (anchored.contains(first) ? leadKeyPrefix + first : first)
        var starts: [(index: Int, key: String)] = [(0, leadKey)]
        for (index, item) in items.enumerated() where index > 0 {
            if let key = boundaries.anchors[item.id] {
                starts.append((index, key))
            } else if !anchored.contains(item.id), opensTurn(item, boundaries) {
                starts.append((index, item.id))
            }
        }
        return starts.indices.map { position in
            let end = position + 1 < starts.count ? starts[position + 1].index : items.count
            return Segment(range: starts[position].index..<end, key: starts[position].key)
        }
    }

    private static func opensTurn(_ item: TranscriptItem, _ boundaries: TurnBoundaries) -> Bool {
        switch item {
        case .user(let message): !boundaries.deferred.contains(message.id)
        case .notice(let notice): notice.opensTurn
        case .assistant, .tool: false
        }
    }

    private static func fold(
        _ items: [TranscriptItem], _ segment: Segment,
        starts: [String: Date], ends: [String: Date]
    ) -> WorkFold? {
        let turn = segment.range
        guard turn.contains(where: { isCountedTool(items[$0]) }),
            let boundary = turn.last(where: { isWork(items[$0]) })
        else { return nil }
        let folded = (turn.lowerBound...boundary).filter { isFoldable(items[$0]) }
        guard let first = folded.first else { return nil }
        let key = segment.key
        // A prompt sent mid-turn sits inside the turn it interrupted: its
        // send time is not that turn's.
        let stamps = turn.compactMap { index -> Date? in
            if index != turn.lowerBound, case .user = items[index] { return nil }
            return timestamp(items[index])
        }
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

/// Where turns begin besides a shown user item, kept by the store from live
/// events (a reloaded transcript is in order and needs none).
public struct TurnBoundaries: Sendable, Equatable {
    /// Prompts sent while a turn ran (or still waiting in the queue): drawn
    /// where they were sent, which is inside the running turn, so their own
    /// position is no boundary.
    public var deferred: Set<String>
    /// The first item of a deferred prompt's turn, once it ran → the
    /// prompt's id (its turn key).
    public var anchors: [String: String]

    public init(deferred: Set<String> = [], anchors: [String: String] = [:]) {
        self.deferred = deferred
        self.anchors = anchors
    }
}

/// Which folds the reader opened or closed, for the life of one chat view.
/// A fold the reader never touched follows the "Expand work logs" setting.
public struct WorkLogExpansion: Sendable, Equatable {
    private var overrides: [String: Bool] = [:]

    public init() {}

    public func isExpanded(_ foldID: String, expandAll: Bool) -> Bool {
        overrides[foldID] ?? expandAll
    }

    public mutating func toggle(_ foldID: String, expandAll: Bool) {
        overrides[foldID] = !isExpanded(foldID, expandAll: expandAll)
    }
}
