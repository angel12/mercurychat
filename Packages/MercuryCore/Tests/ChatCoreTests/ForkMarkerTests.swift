import Foundation
import MercuryKit
import Testing

@testable import ChatCore

private func rows(_ ids: ClosedRange<Int>) -> [TranscriptMessage] {
    ids.compactMap { id in
        TranscriptMessage(json: [
            "id": .number(Double(id)), "role": .string(id % 2 == 1 ? "user" : "assistant"),
            "content": .string("row \(id)"),
        ])
    }
}

private func event(_ type: String, _ payload: String = "{}") -> GatewayEvent {
    GatewayEvent(
        type: type, sessionID: "ab12cd34",
        payload: try! JSONDecoder().decode(JSONValue.self, from: Data(payload.utf8)))
}

/// The "Branched from …" divider: before the first item past the fork
/// boundary, anchored after the item before it so appends never move it.
@MainActor
@Suite("fork marker")
struct ForkMarkerTests {
    private func store(_ ids: ClosedRange<Int>) -> TranscriptStore {
        let store = TranscriptStore()
        store.hydrate(rows(ids))
        return store
    }

    @Test func aZeroBoundaryIsAtTheTopOnlyWithNoOlderPage() {
        let items = store(1...4).items
        #expect(ForkMarker.placement(in: items, boundary: 0, hasOlderHistory: false) == .top)
        #expect(ForkMarker.placement(in: items, boundary: 0, hasOlderHistory: true) == nil)
    }

    @Test func itDrawsBeforeTheFirstItemPastTheBoundary() {
        let items = store(1...4).items
        #expect(ForkMarker.placement(in: items, boundary: 2, hasOlderHistory: false) == .after(items[1].id))
        #expect(ForkMarker.placement(in: items, boundary: 2, hasOlderHistory: true) == .after(items[1].id))
    }

    @Test func aBoundaryInUnloadedHistoryHidesIt() {
        let items = store(5...8).items
        #expect(ForkMarker.placement(in: items, boundary: 2, hasOlderHistory: true) == nil)
        #expect(ForkMarker.placement(in: items, boundary: 2, hasOlderHistory: false) == .top)
    }

    @Test func withEveryLoadedItemAtOrBelowItGoesLast() {
        let items = store(1...4).items
        #expect(ForkMarker.placement(in: items, boundary: 4, hasOlderHistory: false) == .after(items[3].id))
        #expect(ForkMarker.placement(in: items, boundary: 9, hasOlderHistory: true) == .after(items[3].id))
        #expect(ForkMarker.placement(in: [], boundary: 3, hasOlderHistory: false) == nil)
    }

    @Test func theStoreKeepsItsPlacementAcrossAppendsAndPaging() {
        let store = store(3...6)
        let point = ForkPoint(sessionID: "c", parentID: "p", parentTitle: "Parent", afterRowID: 2)
        store.setHasOlderHistory(true)
        store.setForkPoint(point)
        #expect(store.forkMarkerPlacement == nil)  // boundary not loaded yet

        store.prependOlder(rows(1...2))
        store.setHasOlderHistory(false)
        let anchor = store.items[1].id  // row 2
        #expect(store.forkMarkerPlacement == .after(anchor))

        _ = store.appendUserMessage("new message")
        #expect(store.forkMarkerPlacement == .after(anchor))

        store.setForkPoint(nil)
        #expect(store.forkMarkerPlacement == nil)
    }

    @Test func aBranchWithOnlyCopiedRowsKeepsTheMarkerBeforeNewMessages() {
        let store = store(1...4)
        store.setForkPoint(ForkPoint(sessionID: "c", parentID: "p", parentTitle: "Parent", afterRowID: 4))
        let anchor = store.items[3].id
        _ = store.appendUserMessage("first new message")
        #expect(store.forkMarkerPlacement == .after(anchor))
        #expect(ForkMarker.rowID(sessionID: "c") == "fork-c")
    }

    // The transcript is a UICollectionView-backed List: no mid-list insert,
    // move or removal while a turn streams. The placement holds until the
    // turn ends, then applies once.
    @Test func aRunningTurnHoldsTheFirstAppearanceUntilItEnds() {
        let store = store(1...4)
        store.setRunning(true)
        store.setForkPoint(ForkPoint(sessionID: "c", parentID: "p", parentTitle: "Parent", afterRowID: 2))
        #expect(store.forkPoint?.afterRowID == 2)
        #expect(store.forkMarkerPlacement == nil)

        _ = store.appendUserMessage("during the turn")
        #expect(store.forkMarkerPlacement == nil)

        store.setRunning(false)
        #expect(store.forkMarkerPlacement == .after(store.items[1].id))
    }

    @Test func aRunningTurnHoldsReanchorsAndRemoval() {
        let store = store(3...6)
        store.setForkPoint(ForkPoint(sessionID: "c", parentID: "p", parentTitle: "Parent", afterRowID: 4))
        let first = store.items[1].id  // row 4
        #expect(store.forkMarkerPlacement == .after(first))

        store.setRunning(true)
        store.prependOlder(rows(1...2))
        store.setHasOlderHistory(true)
        store.setForkPoint(ForkPoint(sessionID: "c", parentID: "p", parentTitle: "Parent", afterRowID: 0))
        #expect(store.forkMarkerPlacement == .after(first))  // re-anchor held
        store.setForkPoint(nil)
        #expect(store.forkMarkerPlacement == .after(first))  // removal held

        store.setRunning(false)
        #expect(store.forkMarkerPlacement == nil)
    }

    // The anchor can be a rowless item (here a queued echo). When a
    // cancellation retires that echo, the marker re-anchors instead of
    // naming an item that's gone.
    @Test func retiringACancelledEchoReanchorsTheMarker() {
        let store = store(1...2)
        store.setForkPoint(ForkPoint(sessionID: "c", parentID: "p", parentTitle: "Parent", afterRowID: 2))
        let echo = store.appendUserMessage("later", state: .sending)
        store.bindEcho(echo, admissionID: "a2")
        store.apply(event("session.info", #"{"queue_held": true, "pending": [{"admission_id": "a2", "sequence": 2, "status": "queued", "text": "later", "controls": ["steer", "replace"]}]}"#))
        // Another device's turn runs and lands after the waiting echo.
        store.apply(event("message.start", #"{"turn_id": "t-other"}"#))
        store.apply(event("message.delta", #"{"text": "Elsewhere"}"#))
        store.apply(event(
            "message.complete",
            #"{"text": "Elsewhere", "persisted_turn": {"row_ids": [3, 4], "complete": true, "user_row_id": 3, "final_assistant_row_id": 4}}"#))
        store.setRunning(false)
        #expect(store.forkMarkerPlacement == .after(echo))

        store.apply(event("message.complete", #"{"admission_id": "a2", "outcome": "cancelled", "status": "complete"}"#))

        #expect(!store.items.contains { $0.id == echo })
        #expect(store.forkMarkerPlacement == .after(store.items[1].id))  // row 2
    }

    @Test func anIdleStoreAppliesThePlacementImmediately() {
        let store = store(1...4)
        store.setRunning(false)
        store.setForkPoint(ForkPoint(sessionID: "c", parentID: "p", parentTitle: "Parent", afterRowID: 2))
        #expect(store.forkMarkerPlacement == .after(store.items[1].id))
        store.setForkPoint(nil)
        #expect(store.forkMarkerPlacement == nil)
    }

    @Test func forkPointComesFromTheListedRows() throws {
        func row(_ fields: [String: JSONValue]) -> SessionSummary { SessionSummary(json: .object(fields))! }
        let parent = row(["id": "p", "title": "Parent chat"])
        let child = row(["id": "c", "_branched_from": "p", "fork_after_row_id": 12])
        let orphan = row(["id": "o", "_branched_from": "gone", "fork_after_row_id": 3])
        let reset = row(["id": "r", "_reset_from": "p", "fork_after_row_id": 3])
        let plain = row(["id": "x", "title": "Plain"])
        let rows = [parent, child, orphan, reset, plain]

        let point = try #require(SessionBranchTree.forkPoint(for: "c", in: rows))
        #expect(point == ForkPoint(sessionID: "c", parentID: "p", parentTitle: "Parent chat", afterRowID: 12))
        #expect(SessionBranchTree.forkPoint(for: "o", in: rows)?.parentTitle == "parent chat")
        #expect(SessionBranchTree.forkPoint(for: "o", in: rows)?.parentID == "gone")
        #expect(SessionBranchTree.forkPoint(for: "r", in: rows) == nil)
        #expect(SessionBranchTree.forkPoint(for: "x", in: rows) == nil)
        #expect(SessionBranchTree.forkPoint(for: "missing", in: rows) == nil)
    }
}
