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

    /// Every instant after `now` at which `timeLeft` changes: as each whole
    /// minute left runs out, the last at the deadline itself (where the pill
    /// turns cold). A `TimelineView(.explicit(...))` over these wakes once
    /// per visible change and never per second.
    public static func changeDates(until deadline: Date, from now: Date) -> [Date] {
        let left = deadline.timeIntervalSince(now)
        guard left > 0 else { return [] }
        let steps = Int((left / 60).rounded(.down))
        return (0...steps).reversed()
            .map { deadline.addingTimeInterval(-60 * Double($0)) }
            .filter { $0 > now }
    }

    /// VoiceOver label and tap detail. `time` formats the deadline's clock time.
    public static func detail(_ phase: Phase, time: (Date) -> String) -> String {
        switch phase {
        case .live(let until): "Prompt cache live until \(time(until))"
        case .cold: "Cache cold: the next message re-reads the whole prompt"
        }
    }
}
