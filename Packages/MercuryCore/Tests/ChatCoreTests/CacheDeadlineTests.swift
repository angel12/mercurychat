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

    @Test func everyUsageWriteBumpsTheRevision() throws {
        let store = TranscriptStore()
        #expect(store.usageRevision == 0)
        store.apply(event("session.usage", #"{"prompt_cache_warm_until":0.0}"#))
        #expect(store.usageRevision == 1)
        store.apply(event("message.start"))
        store.apply(event("message.complete", #"{"text":"ok","status":"complete","usage":{"calls":1}}"#))
        #expect(store.usageRevision == 2)
        store.applyUsageTick(try #require(UsageTick(usage: json(#"{"calls":2}"#))))
        #expect(store.usageRevision == 3)
        // A frame that is not usage at all writes nothing.
        store.apply(event("session.usage", "[]"))
        #expect(store.usageRevision == 3)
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
        let lead = PromptCacheClock.wakeLead
        #expect(PromptCacheClock.changeDates(until: now.addingTimeInterval(150), from: now) == [
            now.addingTimeInterval(30 + lead), now.addingTimeInterval(90 + lead), now.addingTimeInterval(150),
        ])
        #expect(PromptCacheClock.changeDates(until: now.addingTimeInterval(-1), from: now).isEmpty)
    }

    /// The label and the next wake at points across a countdown: each wake
    /// lands just past the boundary where the label text changes, the last
    /// at the deadline itself (the switch to cold).
    @Test func labelAndNextWake() {
        let deadline = Date(timeIntervalSince1970: 2_000_000)
        let lead = PromptCacheClock.wakeLead
        func at(_ left: TimeInterval) -> (String, Date?) {
            let now = deadline.addingTimeInterval(-left)
            return (
                PromptCacheClock.timeLeft(until: deadline, now: now),
                PromptCacheClock.nextChange(until: deadline, from: now)
            )
        }
        #expect(at(30) == ("<1m", deadline))
        #expect(at(59.9) == ("<1m", deadline))
        // Exactly 60 left is the last instant of "1m": "<1m" starts right after.
        #expect(at(60) == ("1m", deadline.addingTimeInterval(-60 + lead)))
        #expect(at(61) == ("1m", deadline.addingTimeInterval(-60 + lead)))
        #expect(at(119) == ("1m", deadline.addingTimeInterval(-60 + lead)))
        #expect(at(150) == ("2m", deadline.addingTimeInterval(-120 + lead)))
        #expect(at(3930) == ("1h 5m", deadline.addingTimeInterval(-3900 + lead)))
        // Past (or at) the deadline: cold, nothing left to wake for.
        let past = deadline.addingTimeInterval(5)
        #expect(PromptCacheClock.phase(until: deadline, now: past) == .cold)
        #expect(PromptCacheClock.nextChange(until: deadline, from: past) == nil)
        #expect(PromptCacheClock.nextChange(until: deadline, from: deadline) == nil)
        #expect(PromptCacheClock.changeDates(until: deadline, from: past).isEmpty)
    }

    /// What the TimelineView relies on: the label rendered AT each wake is
    /// the one that holds until the next wake, and differs from the label
    /// just before it. The live pill reaches `<1m` before turning cold.
    @Test func eachWakeRendersTheLabelThatHoldsUntilTheNext() {
        let deadline = Date(timeIntervalSince1970: 2_000_000)
        // Probes one lead before a wake sit before its boundary (the label
        // changes only past it).
        let probe = 2 * PromptCacheClock.wakeLead
        for left in [30.0, 60, 61, 125.5, 3600, 3930] {
            let now = deadline.addingTimeInterval(-left)
            let wakes = PromptCacheClock.changeDates(until: deadline, from: now)
            #expect(wakes.last == deadline)
            #expect(wakes == wakes.sorted() && Set(wakes).count == wakes.count)
            var labels: [String] = []
            for (index, wake) in wakes.enumerated() where wake < deadline {
                let label = PromptCacheClock.timeLeft(until: deadline, now: wake)
                let next = index + 1 < wakes.count ? wakes[index + 1] : deadline
                // Holds through the interval up to the next wake.
                #expect(PromptCacheClock.timeLeft(until: deadline, now: next.addingTimeInterval(-probe)) == label)
                // And is a change from just before this wake.
                #expect(PromptCacheClock.timeLeft(until: deadline, now: wake.addingTimeInterval(-probe)) != label)
                labels.append(label)
            }
            if left >= 60 { #expect(labels.last == "<1m") }
        }
    }

    @Test func detailCopy() {
        let at = Date(timeIntervalSince1970: 1_000_000)
        #expect(PromptCacheClock.detail(.live(until: at), time: { _ in "3:42 PM" })
            == "Prompt cache live until 3:42 PM")
        #expect(PromptCacheClock.detail(.cold, time: { _ in "" })
            == "Cache cold: the next message re-reads the whole prompt")
    }
}
