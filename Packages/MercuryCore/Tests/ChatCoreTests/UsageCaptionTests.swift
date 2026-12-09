import Foundation
import MercuryKit
import Testing

@testable import ChatCore

/// The model-picker caption (Desktop provider-limit.ts): a limit first,
/// then a pool count, then the tightest window.
@Suite("usage caption")
struct UsageCaptionTests {
    private static let now = ISO8601DateFormatter().date(from: "2026-12-08T12:00:00Z")!
    private static let utc = TimeZone(identifier: "UTC")!
    private static let us = Locale(identifier: "en_US")

    private func caption(_ provider: JSONValue) -> UsageCaption? {
        let options = ModelOptions(result: ["providers": [provider]])
        let row = options.providers[0]
        return UsageCaption.make(
            usage: row.usage, limit: row.limit, now: Self.now, locale: Self.us, timeZone: Self.utc)
    }

    /// ICU puts a narrow no-break space before AM/PM.
    private func plain(_ text: String?) -> String? {
        text?.replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    private func window(_ used: Double, _ resets: JSONValue = .null) -> JSONValue {
        ["label": "5h", "used_percent": .number(used), "resets_at": resets, "scope": "account"]
    }

    @Test func nothingReportedMeansNoCaption() {
        #expect(caption(["slug": "local", "models": ["m"]]) == nil)
        #expect(caption(["slug": "c", "models": ["m"], "usage": ["windows": []]]) == nil)
    }

    @Test func aSingleWindowShowsWhatIsLeftAndTheReset() {
        let c = caption(["slug": "c", "models": ["m"], "usage": ["windows": [window(62, "2026-12-08T16:30:00+00:00")]]])
        #expect(plain(c?.text) == "38% left · resets 4:30 PM")
        #expect(c?.tone == .secondary)
    }

    @Test func noResetDropsThatPart() {
        let c = caption(["slug": "c", "models": ["m"], "usage": ["windows": [window(62)]]])
        #expect(c?.text == "38% left")
    }

    @Test func theTightestActiveWindowWins() {
        let c = caption([
            "slug": "c", "models": ["m"],
            "usage": ["windows": [
                window(40, "2026-12-08T16:30:00+00:00"),
                window(95, "2026-12-08T09:00:00+00:00"),  // already rolled over
                window(91, "2026-12-09T03:00:00+00:00"),
            ]],
        ])
        #expect(plain(c?.text) == "9% left · resets Dec 9")
        #expect(c?.tone == .warning)
    }

    @Test func tenPercentLeftIsAmber() {
        #expect(caption(["slug": "c", "models": ["m"], "usage": ["windows": [window(90)]]])?.tone == .warning)
        #expect(caption(["slug": "c", "models": ["m"], "usage": ["windows": [window(89)]]])?.tone == .secondary)
    }

    @Test func anAccountLimitWinsAndShowsItsReset() {
        let usage: JSONValue = ["windows": [window(20)]]
        let today = caption(["slug": "c", "models": ["m"], "usage": usage,
                             "limit": ["scope": "account", "resets_at": "2026-12-08T16:30:00+00:00"]])
        #expect(plain(today?.text) == "Limited until 4:30 PM")
        #expect(today?.tone == .warning)
        let later = caption(["slug": "c", "models": ["m"], "limit": ["scope": "account", "resets_at": "2026-12-09T16:30:00+00:00"]])
        #expect(later?.text == "Limited until Dec 9")
        let open = caption(["slug": "c", "models": ["m"], "limit": ["scope": "account"]])
        #expect(open?.text == "Limited")
        let past = caption(["slug": "c", "models": ["m"], "usage": usage,
                            "limit": ["scope": "account", "resets_at": "2026-12-08T09:00:00+00:00"]])
        #expect(past?.text == "80% left")
        let models = caption(["slug": "c", "models": ["m"], "usage": usage,
                              "limit": ["scope": "models", "models": ["m": "2026-12-08T16:30:00+00:00"]]])
        #expect(models?.text == "80% left")
    }

    @Test func aPoolCountsLimitedAccounts() {
        let pool = caption([
            "slug": "c", "models": ["m"],
            "usage": ["windows": [window(20)], "accounts": [
                ["id": "a", "label": "A", "state": "limited", "windows": []],
                ["id": "b", "label": "B", "state": "ready", "windows": []],
                ["id": "d", "label": "D", "state": "mystery", "windows": []],
            ]],
        ])
        #expect(pool?.text == "1 of 3 limited")
        #expect(pool?.tone == .secondary)
        let allOut = caption([
            "slug": "c", "models": ["m"],
            "usage": ["windows": [], "accounts": [
                ["id": "a", "label": "A", "state": "limited", "windows": []],
                ["id": "b", "label": "B", "state": "limited", "windows": []],
            ]],
        ])
        #expect(allOut?.text == "2 of 2 limited")
        #expect(allOut?.tone == .warning)
    }
}
