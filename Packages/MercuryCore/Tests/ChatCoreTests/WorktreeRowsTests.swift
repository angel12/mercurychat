import Foundation
import MercuryKit
import Testing

@testable import ChatCore

@Suite("worktree rows")
struct WorktreeRowsTests {
    private func worktree(
        _ path: String, branch: String? = nil, subagent: String? = nil, goal: String? = nil
    ) throws -> SessionWorktree {
        try #require(SessionWorktree(json: [
            "path": .string(path), "branch": branch.map(JSONValue.string) ?? .null, "repo": "/srv/repo",
            "subagent_id": subagent.map(JSONValue.string) ?? .null, "goal": goal.map(JSONValue.string) ?? .null,
        ]))
    }

    @Test func rowsGroupByPathAndListTheirLanes() throws {
        let rows = try WorktreeRows.rows([
            worktree("/srv/repo-feature", branch: "feature"),
            worktree("/srv/repo", branch: nil),
            worktree("/srv/repo-feature", branch: "feature", subagent: "sa1", goal: "Fix the tests"),
            worktree("/srv/repo-feature", branch: "feature", subagent: "sa2"),
            worktree("/srv/repo-feature", branch: "feature", subagent: "sa3", goal: "Fix the tests"),
        ])
        try #require(rows.map(\.path) == ["/srv/repo-feature", "/srv/repo"])
        #expect(rows[0].folder == "repo-feature")
        #expect(rows[0].branch == "feature")
        #expect(rows[0].lanes == "Main chat, Fix the tests, Subagent")
        #expect(rows[1].folder == "repo")
        #expect(rows[1].branch == "detached")
        #expect(rows[1].lanes == "Main chat")
    }

    @Test func noWorktreesMeansNoRows() {
        #expect(WorktreeRows.rows([]).isEmpty)
    }
}
