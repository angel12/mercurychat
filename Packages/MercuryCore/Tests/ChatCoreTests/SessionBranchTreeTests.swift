import Foundation
import MercuryKit
import Testing

@testable import ChatCore

/// Desktop session-branch-tree.ts (`forkParentId`, the flattener) and
/// `branchDisplayTitle`, with the spec's ruling that a parent keeps its own
/// recency position.
@Suite("session branch tree")
struct SessionBranchTreeTests {
    private func row(_ id: String, _ fields: [String: JSONValue] = [:]) -> SessionSummary {
        var object = fields
        object["id"] = .string(id)
        return SessionSummary(json: .object(object))!
    }

    @Test func forkParentFollowsDesktopsRules() {
        #expect(SessionBranchTree.forkParentCandidate(row("a", ["_branched_from": "p", "parent_session_id": "q"])) == "p")
        #expect(SessionBranchTree.forkParentCandidate(row("a", ["parent_session_id": "q"])) == "q")
        #expect(SessionBranchTree.forkParentCandidate(row("a", ["parent_session_id": "q", "source": "subagent"])) == nil)
        #expect(SessionBranchTree.forkParentCandidate(row("a", ["parent_session_id": "q", "is_internal_child": true])) == nil)
        #expect(SessionBranchTree.forkParentCandidate(row("a", ["_branched_from": "p", "_reset_from": "r"])) == nil)
        #expect(SessionBranchTree.forkParentCandidate(row("a")) == nil)
    }

    @Test func aRowNestsOnlyUnderAListedParentOutsideItsLineage() {
        let parent = row("p")
        let branch = row("b", ["_branched_from": "p"])
        let orphan = row("o", ["_branched_from": "gone"])
        // A compression continuation's parent is its own lineage, not a fork.
        let tip = row("t", ["parent_session_id": "p", "_lineage_ids": ["p", "t"], "_lineage_root_id": "p"])
        let byID = Dictionary(uniqueKeysWithValues: [parent, branch, orphan, tip].map { ($0.storedID, $0) })
        #expect(SessionBranchTree.forkParentID(branch, rowsByID: byID) == "p")
        #expect(SessionBranchTree.forkParentID(orphan, rowsByID: byID) == nil)
        #expect(SessionBranchTree.forkParentID(tip, rowsByID: byID) == nil)
    }

    @Test func aParentResolvesByItsLineageRoot() {
        // The parent was compressed: the list shows its tip, whose lineage
        // root is the id the branch recorded.
        let tip = row("tip", ["_lineage_root_id": "root", "_lineage_ids": ["root", "tip"]])
        let branch = row("b", ["_branched_from": "root"])
        let byID = Dictionary(uniqueKeysWithValues: [tip, branch].map { ($0.storedID, $0) })
        #expect(SessionBranchTree.forkParentID(branch, rowsByID: byID) == "tip")
    }

    @Test func childrenSortByRecencyUnderTheirParent() {
        let p = row("p", ["updated_at": 100.0])
        let x = row("x", ["updated_at": 90.0])
        let c1 = row("c1", ["_branched_from": "p", "updated_at": 50.0])
        let c2 = row("c2", ["_branched_from": "p", "updated_at": 80.0])
        let g = row("g", ["_branched_from": "c2", "updated_at": 10.0])
        let rows = SessionBranchTree.nestedRows([p, x, c1, c2, g])
        #expect(rows.map(\.summary.storedID) == ["p", "c2", "g", "c1", "x"])
        #expect(rows.map(\.isNested) == [false, true, true, true, false])
    }

    @Test func aParentKeepsItsOwnPosition() {
        // The child is the freshest row; Desktop would lift the parent to
        // the top, the spec keeps the parent where its own recency puts it.
        let c = row("c", ["_branched_from": "p", "updated_at": 200.0])
        let x = row("x", ["updated_at": 150.0])
        let p = row("p", ["updated_at": 100.0])
        let rows = SessionBranchTree.nestedRows([c, x, p])
        #expect(rows.map(\.summary.storedID) == ["x", "p", "c"])
        #expect(rows.map(\.isNested) == [false, false, true])
    }

    @Test func aCycleFallsBackToTopLevel() {
        let a = row("a", ["_branched_from": "b"])
        let b = row("b", ["_branched_from": "a"])
        let rows = SessionBranchTree.nestedRows([a, b])
        #expect(rows.map(\.id) == ["a", "b"])
        #expect(rows.map(\.isNested) == [false, false])
    }

    @Test func onlyCycleMembersLoseTheirParents() {
        let a = row("a", ["_branched_from": "b"])
        let b = row("b", ["_branched_from": "c"])
        let c = row("c", ["_branched_from": "a"])
        let child = row("child", ["_branched_from": "b"])
        let rows = SessionBranchTree.nestedRows([child, c, row("root"), b, a])
        #expect(rows.map(\.id) == ["c", "root", "b", "child", "a"])
        #expect(rows.map(\.isNested) == [false, false, false, true, false])
    }

    @Test func displayTitleFollowsBranchDisplayTitle() {
        let first = "Try the other approach"
        func title(_ fields: [String: JSONValue], parent: String? = "Fix login") -> String {
            SessionBranchTree.displayTitle(row("b", fields), parentTitle: parent)
        }
        #expect(title(["title": "Mine", "title_source": "user", "first_branch_message": .string(first)]) == "Mine")
        #expect(title(["title": "Fix login #2", "title_source": "derived", "first_branch_message": .string(first)]) == first)
        #expect(title(["title": "", "first_branch_message": .string(first)]) == first)
        #expect(title(["title": "Fix login #2", "first_branch_message": .string(first)]) == first)
        #expect(title(["title": "Fix login #2", "title_source": "llm", "first_branch_message": .string(first)]) == first)
        #expect(title(["title": "Bug #2", "title_source": "llm", "first_branch_message": .string(first)]) == "Bug #2")
        #expect(title(["title": "Fix login #2", "first_branch_message": .string(first)], parent: nil) == "Fix login #2")
        #expect(title(["title": "Fix login #2", "title_source": "derived"]) == "Fix login #2")
        #expect(title(["title": ""]) == "Untitled session")
    }

    @Test func nestedRowsCarryDisplayTitles() {
        let p = row("p", ["title": "Fix login", "updated_at": 100.0])
        let b = row("b", ["title": "Fix login #2", "_branched_from": "p", "first_branch_message": "Other way", "updated_at": 90.0])
        let rows = SessionBranchTree.nestedRows([p, b])
        #expect(rows.map(\.displayTitle) == ["Fix login", "Other way"])
    }
}
