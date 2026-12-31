import Foundation
import MercuryKit

/// "When to run", as the routine editor shows it: a preset the scheduler's
/// own strings map onto, or Custom with the text as stored. Hermes Desktop
/// uses the same presets and strings (`routine-schedule.ts`).
public struct RoutineSchedule: Equatable, Sendable {
    public enum Frequency: String, CaseIterable, Sendable {
        case once, hourly, daily, weekdays, weekly, monthly, custom
    }

    public var frequency: Frequency
    /// The clock time, and for `.once` the day too. Only its wall-clock parts
    /// in `calendar` count: the server reads them in its own time zone.
    public var moment: Date
    /// 0 (Sunday) to 6, as cron counts.
    public var weekday: Int
    /// 1 to 31.
    public var monthday: Int
    /// A cron expression, or words such as "every 2h" or "every monday 9am".
    public var custom: String
    private let calendar: Calendar

    /// A new routine: every day at 9:00, or once tomorrow at 9:00.
    public init(now: Date = Date(), calendar: Calendar = .current) {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        self.calendar = gregorian
        let tomorrow = gregorian.date(byAdding: .day, value: 1, to: now) ?? now
        moment = gregorian.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) ?? tomorrow
        frequency = .daily
        weekday = 1
        monthday = 1
        custom = ""
    }

    /// The editor's starting point for a stored schedule.
    public init(
        _ stored: CronSchedule?, text: String?, now: Date = Date(), calendar: Calendar = .current
    ) {
        self.init(now: now, calendar: calendar)
        switch stored {
        case .cron(let expression):
            if !applyPreset(expression) {
                frequency = .custom
                custom = expression
            }
        case .interval(let minutes):
            frequency = minutes == 60 ? .hourly : .custom
            custom = Self.intervalText(minutes)
        case .once(let instant):
            if let date = Self.wallClock(instant, in: self.calendar) {
                frequency = .once
                moment = date
            } else {
                frequency = .custom
                custom = instant
            }
        case nil:
            frequency = .custom
            custom = text ?? ""
        }
    }

    /// The string the scheduler stores, or nil while Custom is empty.
    public var expression: String? {
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: moment)
        let clock = "\(parts.minute ?? 0) \(parts.hour ?? 0)"
        switch frequency {
        case .once:
            return String(
                format: "%04d-%02d-%02dT%02d:%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0,
                parts.hour ?? 0, parts.minute ?? 0)
        case .hourly: return "0 * * * *"
        case .daily: return "\(clock) * * *"
        case .weekdays: return "\(clock) * * 1-5"
        case .weekly: return "\(clock) * * \(weekday)"
        case .monthly: return "\(clock) \(monthday) * *"
        case .custom:
            let text = custom.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
    }

    /// The schedule in words: "Every day at 9:00 AM".
    public func summary(locale: Locale = .current) -> String {
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        let time = moment.formatted(style.hour().minute())
        switch frequency {
        case .once: return "Once, \(moment.formatted(style.month().day().year())) at \(time)"
        case .hourly: return "Every hour"
        case .daily: return "Every day at \(time)"
        case .weekdays: return "Weekdays at \(time)"
        case .weekly: return "Every \(Self.weekdayName(weekday, locale: locale)) at \(time)"
        case .monthly: return "Monthly on day \(monthday) at \(time)"
        case .custom: return Self.customSummary(custom)
        }
    }

    public static func weekdayName(_ day: Int, locale: Locale = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        return calendar.standaloneWeekdaySymbols[((day % 7) + 7) % 7]
    }

    private mutating func applyPreset(_ expression: String) -> Bool {
        let parts = expression.split(whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count == 5, parts[3] == "*" else { return false }
        if parts == ["0", "*", "*", "*", "*"] {
            frequency = .hourly
            return true
        }
        guard let minute = Self.number(parts[0], in: 0...59), let hour = Self.number(parts[1], in: 0...23),
            let date = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: moment)
        else { return false }
        switch (parts[2], parts[4]) {
        case ("*", "*"): frequency = .daily
        case ("*", "1-5"): frequency = .weekdays
        case ("*", let day):
            guard let day = Self.number(day, in: 0...7) else { return false }
            frequency = .weekly
            weekday = day % 7
        case (let day, "*"):
            guard let day = Self.number(day, in: 1...31) else { return false }
            frequency = .monthly
            monthday = day
        default: return false
        }
        moment = date
        return true
    }

    private static func number(_ text: String, in range: ClosedRange<Int>) -> Int? {
        guard text.allSatisfy(\.isASCII), text.allSatisfy(\.isNumber), let value = Int(text) else {
            return nil
        }
        return range.contains(value) ? value : nil
    }

    /// Words for the common schedules no preset can show; the rest stay as
    /// stored.
    private static func customSummary(_ text: String) -> String {
        let parts = text.split(whereSeparator: \.isWhitespace).map(String.init)
        if parts.count == 5, parts[1...].allSatisfy({ $0 == "*" }), let minute = number(parts[0], in: 0...59) {
            return "Every hour at \(minute) minutes past"
        }
        if parts.count == 2, parts[0] == "every", let unit = parts[1].last,
            let name = ["m": "minute", "h": "hour", "d": "day"][unit], let count = Int(parts[1].dropLast())
        {
            return count == 1 ? "Every \(name)" : "Every \(count) \(name)s"
        }
        return text
    }

    private static func intervalText(_ minutes: Int) -> String {
        if minutes % 1440 == 0 { return "every \(minutes / 1440)d" }
        return minutes % 60 == 0 ? "every \(minutes / 60)h" : "every \(minutes)m"
    }

    /// The date and time an ISO string names, ignoring its offset: the
    /// server's clock is what the user picked.
    private static func wallClock(_ iso: String, in calendar: Calendar) -> Date? {
        let digits = iso.prefix(16).split(whereSeparator: { "-T: ".contains($0) }).map { Int($0) }
        guard digits.count == 5, let year = digits[0], let month = digits[1], let day = digits[2],
            let hour = digits[3], let minute = digits[4]
        else { return nil }
        return calendar.date(
            from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))
    }
}
