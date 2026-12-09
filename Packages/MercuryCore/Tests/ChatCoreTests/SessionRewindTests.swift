import ChatCore
import MercuryKit
import Testing

@Suite("Session rewind notices")
struct SessionRewindTests {
    @Test func aRewindThatRemovedRowsCounts() {
        let event = GatewayEvent(
            type: "session.updated", sessionID: "s1",
            payload: ["operation": "rewind", "rewound_count": 2, "revision": 5])
        #expect(SessionRewind.removedRows(in: event) == 2)
    }

    @Test func otherUpdatesAndEmptyRewindsDoNot() {
        let rename = GatewayEvent(
            type: "session.updated", sessionID: "s1", payload: ["operation": "title", "title": "New"])
        let empty = GatewayEvent(
            type: "session.updated", sessionID: "s1", payload: ["operation": "rewind", "rewound_count": 0])
        let otherType = GatewayEvent(
            type: "session.info", sessionID: "s1", payload: ["operation": "rewind", "rewound_count": 2])
        #expect(SessionRewind.removedRows(in: rename) == nil)
        #expect(SessionRewind.removedRows(in: empty) == nil)
        #expect(SessionRewind.removedRows(in: otherType) == nil)
    }

    /// An older server's receipt without the count still means rows went.
    @Test func aRewindWithoutACountStillCounts() {
        let event = GatewayEvent(type: "session.updated", sessionID: "s1", payload: ["operation": "rewind"])
        #expect(SessionRewind.removedRows(in: event) == 1)
    }
}
