import ChatCore
import MercuryKit
import Testing

@Suite("Session history changes")
struct SessionHistoryChangeTests {
    private func updated(_ payload: JSONValue) -> GatewayEvent {
        GatewayEvent(type: "session.updated", sessionID: "s1", payload: payload)
    }

    @Test func aRewindThatRemovedRowsCounts() {
        let change = SessionHistoryChange(event: updated(["operation": "rewind", "rewound_count": 2, "revision": 5]))
        #expect(change == .rewound(rows: 2))
        #expect(change?.notice == nil)
    }

    /// An older server's receipt without the count still means rows went.
    @Test func aRewindWithoutACountStillCounts() {
        #expect(SessionHistoryChange(event: updated(["operation": "rewind"])) == .rewound(rows: 1))
    }

    @Test func aResetStartsTheChatOverWithANotice() {
        let change = SessionHistoryChange(event: updated([
            "operation": "reset", "target_session_id": "t2", "previous_target_session_id": "t1",
        ]))
        #expect(change == .reset)
        #expect(change?.notice == "This chat was reset in another window or app. Earlier messages are no longer shown.")
    }

    @Test func aCompactionCountsWithoutANotice() {
        let change = SessionHistoryChange(event: updated(["operation": "compress", "message_count": 78]))
        #expect(change == .compressed)
        #expect(change?.notice == nil)
    }

    @Test func otherUpdatesAndNoOpsDoNot() {
        #expect(SessionHistoryChange(event: updated(["operation": "title", "title": "New"])) == nil)
        #expect(SessionHistoryChange(event: updated(["operation": "rewind", "rewound_count": 0])) == nil)
        #expect(SessionHistoryChange(event: updated(["operation": "compress", "status": "noop"])) == nil)
        #expect(SessionHistoryChange(event: updated(["operation": "branch"])) == nil)
        let otherType = GatewayEvent(
            type: "session.info", sessionID: "s1", payload: ["operation": "rewind", "rewound_count": 2])
        #expect(SessionHistoryChange(event: otherType) == nil)
    }
}
