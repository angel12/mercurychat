import Foundation
import MercuryKit

/// The collapsed todo panel's figures (Desktop status stack: "done/total").
public struct TodoSummary: Equatable {
    /// Completed items (Desktop counts `completed` only).
    public var done: Int
    public var total: Int
    /// The item in progress, else the first one still open.
    public var current: TodoItem?
    /// Every item is completed or cancelled.
    public var allSettled: Bool

    public init(_ state: TodoState) {
        total = state.items.count
        done = state.items.filter { $0.status == .completed }.count
        current = state.items.first { $0.status == .inProgress }
            ?? state.items.first { !$0.status.isSettled }
        allSettled = !state.items.isEmpty && state.items.allSatisfy(\.status.isSettled)
    }
}

public struct TodoRow: Equatable, Identifiable {
    public var item: TodoItem
    public var depth: Int
    public var id: String { item.id }
}

/// Nesting by `parent` (Desktop `todoTree`, `apps/desktop/src/lib/todos.ts:88-132`):
/// parents before children, depth-first; a dangling parent reads as a root,
/// and members of a parent cycle are appended flat so nothing is lost.
public enum TodoOutline {
    public static func rows(_ items: [TodoItem]) -> [TodoRow] {
        let ids = Set(items.map(\.id))
        var children: [String: [TodoItem]] = [:]
        var roots: [TodoItem] = []
        for item in items {
            if let parent = item.parent, ids.contains(parent), parent != item.id {
                children[parent, default: []].append(item)
            } else {
                roots.append(item)
            }
        }
        var out: [TodoRow] = []
        var seen: Set<String> = []
        func walk(_ item: TodoItem, _ depth: Int) {
            guard seen.insert(item.id).inserted else { return }
            out.append(TodoRow(item: item, depth: depth))
            for child in children[item.id] ?? [] { walk(child, depth + 1) }
        }
        for root in roots { walk(root, 0) }
        for item in items where seen.insert(item.id).inserted {
            out.append(TodoRow(item: item, depth: 0))
        }
        return out
    }
}
