import Observation

/// The canonical-only session tools (Phases 3–4).
public enum SessionTool: Hashable, Sendable {
    case branch, accountUsage, worktrees, subagents, checkpoints
}

/// Which session tools this connection offers. Each needs the session
/// authority; a call answering -32601 hides its surface for the rest of the
/// connection (a reconnect is the same connection; a fresh connect retries).
@MainActor
@Observable
public final class SessionToolSupport {
    public private(set) var isAuthority = false
    public private(set) var missing: Set<SessionTool> = []

    public init() {}

    public func connectionReady(isAuthority: Bool, isReconnect: Bool) {
        if !isReconnect, !missing.isEmpty { missing = [] }
        if self.isAuthority != isAuthority { self.isAuthority = isAuthority }
    }

    public func connectionStopped() {
        isAuthority = false
        missing = []
    }

    public func isAvailable(_ tool: SessionTool) -> Bool {
        isAuthority && !missing.contains(tool)
    }

    public func noteMissing(_ tool: SessionTool) {
        missing.insert(tool)
    }
}

/// What a reply's "Branch in new chat" item shows. A plain value, so the
/// transcript row that carries it still diffs out while a turn streams.
public enum BranchMenuState: Equatable, Sendable {
    /// Off the session authority, or the server lacks branching.
    case hidden
    case disabled(String)
    case enabled(rowID: Int)

    public init(isAvailable: Bool, running: Bool, rowID: Int?) {
        if !isAvailable {
            self = .hidden
        } else if running {
            self = .disabled("Stop the current turn to branch")
        } else if let rowID {
            self = .enabled(rowID: rowID)
        } else {
            self = .disabled("Not saved yet")
        }
    }

    /// The reply carries a context menu at all. Hidden (legacy wire,
    /// gated off) keeps the bubble menu-less, so long-press and right-click
    /// still reach the selectable text's own menu. Disabled still shows it:
    /// the menu doesn't come and go as turns start and stop.
    public var showsReplyMenu: Bool { self != .hidden }

    /// Why the item is disabled, or nil when it's enabled or hidden.
    public var disabledReason: String? {
        if case .disabled(let reason) = self { return reason }
        return nil
    }
}
