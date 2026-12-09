import Observation

/// The canonical-only session tools (Phase 3).
public enum SessionTool: Hashable, Sendable {
    case branch, accountUsage, worktrees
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
