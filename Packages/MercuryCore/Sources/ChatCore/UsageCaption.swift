import Foundation
import MercuryKit

/// The plan-usage caption under a provider in the model picker (Desktop
/// provider-limit.ts). An account-wide limit with a future (or unknown)
/// reset wins; then a credential pool's limited count; then the tightest
/// window that hasn't rolled over. Amber at 10% left or less.
public struct UsageCaption: Equatable, Sendable {
    public enum Tone: Equatable, Sendable { case secondary, warning }

    public var text: String
    public var tone: Tone

    public static func make(
        usage: ProviderUsage?, limit: ProviderLimit?, now: Date = Date(),
        locale: Locale = .current, timeZone: TimeZone = .current
    ) -> UsageCaption? {
        if let limit, limit.isAccountWide {
            if let resets = limit.resetsAt {
                if resets > now {
                    let when = moment(resets, now: now, locale: locale, timeZone: timeZone)
                    return UsageCaption(text: "Limited until \(when)", tone: .warning)
                }
            } else {
                return UsageCaption(text: "Limited", tone: .warning)
            }
        }
        if let accounts = usage?.accounts, !accounts.isEmpty {
            let limited = accounts.filter { $0.state == .limited }.count
            return UsageCaption(
                text: "\(limited) of \(accounts.count) limited",
                tone: limited == accounts.count ? .warning : .secondary)
        }
        guard let window = usage?.tightestWindow(activeAt: now) else { return nil }
        let left = window.remainingPercent
        var text = "\(left)% left"
        if let resets = window.resetsAt {
            text += " · resets " + moment(resets, now: now, locale: locale, timeZone: timeZone)
        }
        return UsageCaption(text: text, tone: left <= 10 ? .warning : .secondary)
    }

    /// "4:30 PM" today, else "Dec 9".
    static func moment(_ date: Date, now: Date, locale: Locale, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.locale = locale
        if calendar.isDate(date, inSameDayAs: now) {
            return date.formatted(
                Date.FormatStyle(
                    date: .omitted, time: .shortened, locale: locale, calendar: calendar,
                    timeZone: timeZone))
        }
        return date.formatted(
            Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone)
                .month(.abbreviated).day())
    }
}
