import Foundation
import MercuryKit

extension SessionSummary {
    /// A session the backend's cron scheduler started. Every cron run gets
    /// the id `cron_<jobId>_<timestamp>` (hermes `cron/scheduler.py`), the
    /// same prefix the backend itself uses to find a job's sessions.
    var isScheduled: Bool { storedID.hasPrefix("cron_") }
}

/// "Hide scheduled sessions" (Settings › General): keeps cron runs out of
/// the sidebar's recent and workspace session lists.
enum ScheduledSessionFilter {
    static let preferenceKey = "hideScheduledSessions"

    static func isHiding(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: preferenceKey)
    }

    /// The sessions to show, in order, at most `limit` of them.
    static func visible(
        _ sessions: [SessionSummary], hidingScheduled: Bool, limit: Int = .max
    ) -> [SessionSummary] {
        let kept = hidingScheduled ? sessions.filter { !$0.isScheduled } : sessions
        return Array(kept.prefix(limit))
    }

    /// The session sources the server should leave out of a list page.
    /// Excluding them in the request (not after) keeps cron runs from taking
    /// slots in the page and pushing human sessions out of view, and catches
    /// runs whose id lost the `cron_` prefix (a compressed run continues
    /// under a fresh id but keeps `source = cron`).
    static func excludedSources(hidingScheduled: Bool) -> [String] {
        hidingScheduled ? ["cron"] : []
    }
}
