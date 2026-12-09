import Foundation
import MercuryKit
import Testing

@testable import ChatCore

private func json(_ text: String) -> JSONValue {
    try! JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

private func event(_ type: String, _ payload: String = "{}") -> GatewayEvent {
    GatewayEvent(type: type, sessionID: "ab12cd34", payload: json(payload))
}

@MainActor
@Suite("Prompt-cache deadline")
struct CacheDeadlineTests {
    private let warm = Date(timeIntervalSince1970: 1_765_200_421)

    @Test func nestedFramesSetItAndACompleteFrameWithoutOneClearsIt() {
        let store = TranscriptStore()
        store.apply(event(
            "session.usage",
            #"{"usage":{"calls":1,"input":5,"output":1,"cache_warm_until":1765200421.0},"api_calls":1,"prompt_cache_warm_until":1765200421.0}"#))
        #expect(store.cacheWarmUntil == warm)
        store.apply(event("session.usage", #"{"usage":{"calls":2,"input":6,"output":2}}"#))
        #expect(store.cacheWarmUntil == nil)
    }

    @Test func aFlatColdFrameTouchesOnlyTheDeadline() {
        let store = TranscriptStore()
        store.apply(event(
            "session.usage", #"{"usage":{"calls":1,"input":50,"output":10,"total":60,"cache_warm_until":1765200421.0}}"#))
        let usage = store.sessionUsage
        store.apply(event("session.usage", #"{"prompt_cache_warm_until":0.0}"#))
        #expect(store.sessionUsage == usage)
        #expect(store.cacheWarmUntil == Date(timeIntervalSince1970: 0))
        // A partial frame without the field keeps it.
        store.apply(event("session.usage", #"{"compression_count":2}"#))
        #expect(store.cacheWarmUntil == Date(timeIntervalSince1970: 0))
    }

    @Test func messageCompleteUsageFollowsTheMergeRule() {
        let store = TranscriptStore()
        store.apply(event("message.start"))
        store.apply(event(
            "message.complete",
            #"{"text":"ok","status":"complete","usage":{"calls":3,"input":1,"output":1,"cache_warm_until":1765200421.0}}"#))
        #expect(store.cacheWarmUntil == warm)
        #expect(store.sessionUsage?.calls == 3)
    }

    @Test func aSnapshotSeedsItAndStatsRefreshIt() throws {
        let store = TranscriptStore()
        store.applyUsageTick(try #require(UsageTick(usage: json(#"{"calls":4,"cache_warm_until":1765200421.0}"#))))
        #expect(store.cacheWarmUntil == warm)
        store.applyUsageTick(try #require(UsageTick(payload: json(
            #"{"api_calls":4,"prompt_cache_warm_until":1765200900.0}"#))))
        #expect(store.cacheWarmUntil == Date(timeIntervalSince1970: 1_765_200_900))
        #expect(store.sessionUsage?.calls == 4)
    }

    @Test func countdownLabels() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(PromptCacheClock.timeLeft(until: now.addingTimeInterval(30), now: now) == "<1m")
        #expect(PromptCacheClock.timeLeft(until: now.addingTimeInterval(59.9), now: now) == "<1m")
        #expect(PromptCacheClock.timeLeft(until: now.addingTimeInterval(60), now: now) == "1m")
        #expect(PromptCacheClock.timeLeft(until: now.addingTimeInterval(299), now: now) == "4m")
        #expect(PromptCacheClock.timeLeft(until: now.addingTimeInterval(3600), now: now) == "1h")
        #expect(PromptCacheClock.timeLeft(until: now.addingTimeInterval(3900), now: now) == "1h 5m")
    }

    @Test func phases() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(PromptCacheClock.phase(until: nil, now: now) == nil)
        #expect(PromptCacheClock.phase(until: Date(timeIntervalSince1970: 0), now: now) == .cold)
        #expect(PromptCacheClock.phase(until: now, now: now) == .cold)
        let later = now.addingTimeInterval(10)
        #expect(PromptCacheClock.phase(until: later, now: now) == .live(until: later))
    }

    @Test func oneWakePerChange() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(PromptCacheClock.changeDates(until: now.addingTimeInterval(150), from: now) == [
            now.addingTimeInterval(30), now.addingTimeInterval(90), now.addingTimeInterval(150),
        ])
        #expect(PromptCacheClock.changeDates(until: now.addingTimeInterval(-1), from: now).isEmpty)
    }

    @Test func detailCopy() {
        let at = Date(timeIntervalSince1970: 1_000_000)
        #expect(PromptCacheClock.detail(.live(until: at), time: { _ in "3:42 PM" })
            == "Prompt cache live until 3:42 PM")
        #expect(PromptCacheClock.detail(.cold, time: { _ in "" })
            == "Cache cold: the next message re-reads the whole prompt")
    }
}
