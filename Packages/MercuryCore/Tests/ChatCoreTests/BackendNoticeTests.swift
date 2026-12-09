import Foundation
import MercuryKit
import Testing

@testable import ChatCore

private func json(_ text: String) -> JSONValue {
    try! JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

private func rows(_ text: String) -> [TranscriptMessage] {
    json(text).arrayValue!.compactMap(TranscriptMessage.init(json:))
}

private func event(_ type: String, _ payload: String = "{}") -> GatewayEvent {
    GatewayEvent(type: type, sessionID: "ab12cd34", payload: json(payload))
}

/// Backend-authored rows and events (Desktop `hydration.ts`
/// NOTICE_DISPLAY_KINDS, `plugin-card.ts`, `status.ts` review summaries):
/// notices, never user bubbles.
@MainActor
@Suite("Backend notices")
struct BackendNoticeTests {
    private static let hello = #"{"id":1,"role":"user","content":"hi","timestamp":1765200000}"#
    private static let cardRow = #"{"id":2,"role":"user","content":"[weather posted a card 9f2c0a1b2c3d4e5f]","display_kind":"plugin_card","display_metadata":{"display_text":"Rain after 3pm","plugin_card":{"plugin_id":"weather","card_id":"c1"}}}"#

    private func notices(_ store: TranscriptStore) -> [SystemNotice] {
        store.items.compactMap { item in
            if case .notice(let notice) = item { return notice }
            return nil
        }
    }

    private func users(_ store: TranscriptStore) -> [UserMessage] {
        store.items.compactMap { item in
            if case .user(let message) = item { return message }
            return nil
        }
    }

    @Test func noticeKindsHydrateAsNotices() {
        let store = TranscriptStore()
        store.hydrate(rows("""
            [\(Self.hello), \(Self.cardRow),
             {"id":3,"role":"user","content":"[model switched]","display_kind":"model_switch","display_metadata":{"display_text":"Switched to m2"}},
             {"id":4,"role":"user","content":"Background process finished","display_kind":"process_complete"},
             {"id":5,"role":"assistant","content":"The turn failed.","display_kind":"failed_turn"}]
            """))
        #expect(store.items.count == 5)
        #expect(users(store).map(\.text) == ["hi"])
        #expect(notices(store).map(\.text) == [
            "weather: Rain after 3pm", "Switched to m2", "Background process finished", "The turn failed.",
        ])
        #expect(notices(store).map(\.level) == [.info, .info, .info, .error])
        #expect(notices(store).first?.pluginCardKey == "weather#c1")
    }

    @Test func contentRefusedKeepsTheUserTextGreyed() {
        let store = TranscriptStore()
        store.hydrate(rows(#"""
            [{"id":1,"role":"user","content":"do the thing","display_kind":"content_refused","display_metadata":{"content_refused":{"notice":"Refused by the safety filter."}}},
             {"id":2,"role":"user","content":"again","display_kind":"content_refused"},
             {"id":3,"role":"user","content":"","display_kind":"content_refused","display_metadata":{"content_refused":{"notice":"Refused."}}}]
            """#))
        #expect(users(store).map(\.text) == ["do the thing", "again"])
        #expect(users(store).map(\.refusalNotice) == [
            "Refused by the safety filter.", TranscriptStore.contentRefusedFallback,
        ])
        #expect(notices(store).map(\.text) == ["Refused."])
    }

    @Test func aLivePluginCardIsDedupedAgainstTheHydratedRow() {
        let store = TranscriptStore()
        store.hydrate(rows("[\(Self.hello), \(Self.cardRow)]"))
        store.apply(event("plugin.card", #"{"plugin_id":"weather","card_id":"c1","text":"Rain after 3pm"}"#))
        #expect(notices(store).count == 1)
        store.apply(event("plugin.card", #"{"plugin_id":"weather","card_id":"c2","text":"Sun tomorrow"}"#))
        store.apply(event("plugin.card", #"{"plugin_id":"weather","card_id":"c2","text":"Sun tomorrow"}"#))
        #expect(notices(store).map(\.text) == ["weather: Rain after 3pm", "weather: Sun tomorrow"])
    }

    @Test func aLiveCardGivesWayToItsPersistedRow() {
        let store = TranscriptStore()
        store.hydrate(rows("[\(Self.hello)]"))
        store.apply(event("plugin.card", #"{"plugin_id":"weather","card_id":"c1","text":"Rain after 3pm"}"#))
        store.hydrate(rows("[\(Self.hello), \(Self.cardRow)]"))
        #expect(notices(store).map(\.id) == ["row-2"])
    }

    @Test func aReviewSummaryStripsItsEmojiAndSurvivesHydrate() {
        let store = TranscriptStore()
        store.hydrate(rows("[\(Self.hello)]"))
        store.apply(event(
            "review.summary", #"{"text":"💾 Self-improvement review: Memory updated · Skill 'x' patched"}"#))
        let review = notices(store).last
        #expect(review?.text == "Self-improvement review: Memory updated · Skill 'x' patched")
        #expect(review?.level == .review)
        store.hydrate(rows("[\(Self.hello), {\"id\":2,\"role\":\"assistant\",\"content\":\"ok\"}]"))
        #expect(notices(store).map(\.level) == [.review])
    }

    @Test func aReviewSummaryKeepsLeadingDigitsAndQuotes() {
        let store = TranscriptStore()
        store.apply(event("review.summary", #"{"text":"3 memories saved"}"#))
        store.apply(event("review.summary", #"{"text":"✨ 3 memories saved"}"#))
        store.apply(event("review.summary", ##"{"text":"#️⃣ 2 skills patched"}"##))
        store.apply(event("review.summary", #"{"text":"💾 2"}"#))
        #expect(notices(store).map(\.text) == ["3 memories saved", "3 memories saved", "2 skills patched", "2"])
        #expect(TranscriptStore.strippingLeadingEmoji("✨ Memory updated") == "Memory updated")
        #expect(TranscriptStore.strippingLeadingEmoji("3️⃣ notes") == "notes")
        #expect(TranscriptStore.strippingLeadingEmoji("#1 skill") == "#1 skill")
        #expect(TranscriptStore.strippingLeadingEmoji("*new* skill") == "*new* skill")
        #expect(TranscriptStore.strippingLeadingEmoji("👍🏽 \"x\" saved") == "\"x\" saved")
        #expect(TranscriptStore.strippingLeadingEmoji("\u{201C}x\u{201D} saved") == "\u{201C}x\u{201D} saved")
    }
}
