import Foundation

/// The prompt-cache countdown (Desktop `usage-tick.ts:168-193`,
/// `agent/prompt_cache_clock.py:897-904`): whole minutes, `<1m` in the last
/// one, re-rendered only when the label changes.
public enum PromptCacheClock {
    public enum Phase: Equatable {
        case live(until: Date)
        /// Past the deadline, or `0` on the wire (the epoch).
        case cold
    }

    /// Nil while the window is unknown (no deadline): show nothing.
    public static func phase(until deadline: Date?, now: Date) -> Phase? {
        guard let deadline else { return nil }
        return now < deadline ? .live(until: deadline) : .cold
    }

    /// `4m`, `1h 5m`, `1h`, or `<1m` in the last minute.
    public static func timeLeft(until deadline: Date, now: Date) -> String {
        let remaining = Int(deadline.timeIntervalSince(now).rounded(.down))
        if remaining < 60 { return "<1m" }
        let minutes = (remaining / 60) % 60
        let hours = remaining / 3600
        if hours > 0 { return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h" }
        return "\(minutes)m"
    }

    /// How far past a minute boundary a wake lands. `timeLeft` floors, so
    /// at the boundary instant itself (exactly `60k` left) the label still
    /// reads `km`; it changes the instant after. `TimelineView` renders an
    /// entry at exactly its date, so a wake ON the boundary would show the
    /// old label for the whole following minute.
    static let wakeLead: TimeInterval = 0.001

    /// The first instant after `now` to render at so the pill shows the
    /// label's next change (Desktop `promptCacheNextChangeMs`, nudged past
    /// the boundary by `wakeLead`): as each whole minute left runs out, the
    /// last at the deadline itself, where the pill turns cold. Nil at or past
    /// the deadline.
    public static func nextChange(until deadline: Date, from now: Date) -> Date? {
        let left = deadline.timeIntervalSince(now)
        guard left > 0 else { return nil }
        let minutes = Int(left.rounded(.down)) / 60
        guard minutes > 0 else { return deadline }
        return deadline.addingTimeInterval(-60 * Double(minutes) + wakeLead)
    }

    /// Every `nextChange` from `now` to the deadline. A
    /// `TimelineView(.explicit(...))` over these wakes once per visible
    /// change and never per second; each wake renders the label that holds
    /// until the next.
    public static func changeDates(until deadline: Date, from now: Date) -> [Date] {
        var dates: [Date] = []
        var cursor = now
        // `wakeLead > 0` makes each wake strictly later; the guard keeps a
        // future edit from turning this into an endless loop.
        while let next = nextChange(until: deadline, from: cursor), next > cursor {
            dates.append(next)
            cursor = next
        }
        return dates
    }

    /// VoiceOver label and tap detail. `time` formats the deadline's clock time.
    public static func detail(_ phase: Phase, time: (Date) -> String) -> String {
        switch phase {
        case .live(let until): "Prompt cache live until \(time(until))"
        case .cold: "Cache cold: the next message re-reads the whole prompt"
        }
    }
}
