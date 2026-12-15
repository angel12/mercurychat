import Foundation
import MercuryKit
import Observation

/// The kinds of session status shown above the composer, in display order
/// (Hermes Desktop's `TYPE_ORDER`). `.goal` and `.background` are produced
/// here; todos and subagents have their own panels.
public enum StatusGroupKind: Sendable, CaseIterable {
    case goal, todo, subagent, background
}

public struct StatusGroup: Sendable, Equatable, Identifiable {
    public let kind: StatusGroupKind
    public var id: StatusGroupKind { kind }
}

/// One session's live status (the composer status stack's model). UI-free:
/// the server's list is the truth and is replaced wholesale on each refresh.
@MainActor
@Observable
public final class SessionStatusStore {
    public private(set) var processes: [BackgroundProcessEntry] = []
    /// When `processes` arrived; live uptime counts from here.
    public private(set) var receivedAt = Date.distantPast
    /// The session's goal (`session.control.read` / `session.control.update`),
    /// nil when it has none.
    public private(set) var goal: GoalSnapshot?
    private var controlRevision: String?

    public init() {}

    /// A control snapshot from a read, an action's reply or the update event.
    /// The same revision is a no-op, so a reply and its event repaint once.
    public func apply(control: SessionControlState) {
        guard control.revision.isEmpty || control.revision != controlRevision else { return }
        controlRevision = control.revision
        goal = control.goal
    }

    public func apply(processes: [BackgroundProcessEntry], at date: Date) {
        self.processes = processes.enumerated().sorted { a, b in
            let aRunning = a.element.status == .running
            let bRunning = b.element.status == .running
            if aRunning != bRunning { return aRunning }
            if a.element.uptimeSeconds != b.element.uptimeSeconds {
                return a.element.uptimeSeconds < b.element.uptimeSeconds  // newest start first
            }
            return a.offset < b.offset
        }.map(\.element)
        receivedAt = date
    }

    public func reset() {
        processes = []
        receivedAt = .distantPast
        goal = nil
        controlRevision = nil
    }

    public var groups: [StatusGroup] {
        StatusGroupKind.allCases.compactMap { kind in
            switch kind {
            case .background: processes.isEmpty ? nil : StatusGroup(kind: .background)
            case .goal: goal == nil ? nil : StatusGroup(kind: .goal)
            case .todo, .subagent: nil
            }
        }
    }

    /// One line for the collapsed card, e.g. "2 background tasks (1 running)".
    public var summary: String? {
        guard !processes.isEmpty else { return nil }
        let total = processes.count
        let running = processes.filter { $0.status == .running }.count
        let plural = total == 1 ? "task" : "tasks"
        if running == 0 { return "\(total) finished background \(plural)" }
        let noun = "\(total) background \(plural)"
        return running < total ? "\(noun) (\(running) running)" : noun
    }

    public var needsPolling: Bool {
        processes.contains { $0.status == .running }
    }

    /// Seconds a process has run as of `now`: the server's figure, plus the
    /// time since it arrived while the process is still running.
    public func uptime(of process: BackgroundProcessEntry, now: Date) -> TimeInterval {
        let base = TimeInterval(process.uptimeSeconds)
        guard process.status == .running else { return base }
        return base + max(0, now.timeIntervalSince(receivedAt))
    }
}

extension BackgroundProcessEntry {
    /// Ended on purpose (by us or another client), not a failure: the server
    /// says "killed", or a legacy row carries no reason and exit -15/-9.
    public var wasStopped: Bool {
        status == .exited
            && (completionReason == "killed"
                || (completionReason == nil && (exitCode == -15 || exitCode == -9)))
    }
}
