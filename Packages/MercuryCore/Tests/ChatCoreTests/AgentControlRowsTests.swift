import Foundation
import MercuryKit
import Testing

@testable import ChatCore

@Suite("agent control rows")
struct AgentControlRowsTests {
    private func subagent(
        _ id: String, status: String = "running", goal: String? = nil, model: String? = nil,
        startedAt: Double? = nil, toolCount: Int? = nil, lastTool: String? = nil
    ) -> JSONValue {
        [
            "subagent_id": .string(id), "status": .string(status),
            "goal": goal.map(JSONValue.string) ?? .null, "model": model.map(JSONValue.string) ?? .null,
            "started_at": startedAt.map(JSONValue.number) ?? .null,
            "tool_count": toolCount.map { JSONValue.number(Double($0)) } ?? .null,
            "last_tool": lastTool.map(JSONValue.string) ?? .null,
        ]
    }

    private func delegation(
        _ id: String, status: String = "failed", goal: String = "", error: String? = nil,
        completedAt: Double? = nil
    ) -> JSONValue {
        [
            "delegation_id": .string(id), "task_index": 0, "status": .string(status), "goal": .string(goal),
            "error": error.map(JSONValue.string) ?? .null,
            "dispatched_at": .number(100), "completed_at": completedAt.map(JSONValue.number) ?? .null,
        ]
    }

    private func roster(subagents: [JSONValue] = [], delegations: [JSONValue] = []) -> SubagentRoster {
        SubagentRoster(result: ["subagents": .array(subagents), "delegations": .array(delegations)])
    }

    @Test func liveSubagentsComeFirstOldestStartFirstThenFailedNewestFirst() {
        let rows = SubagentRows.rows(roster(
            subagents: [
                subagent("late", startedAt: 300),
                subagent("unknown-start"),
                subagent("early", startedAt: 100),
            ],
            delegations: [
                delegation("old", completedAt: 500),
                delegation("new", completedAt: 900),
                delegation("undated"),
            ]))
        #expect(rows.map(\.id) == [
            "early", "late", "unknown-start", "delegation:new:0", "delegation:old:0", "delegation:undated:0",
        ])
    }

    @Test func statusCopy() {
        let statuses: [(String, String)] = [
            ("running", "Running"), ("queued", "Queued"), ("completed", "Completed"), ("failed", "Failed"),
            ("error", "Failed"), ("timeout", "Timed out"), ("interrupted", "Stopped"),
            ("paused_somehow", "Paused somehow"),
        ]
        for (raw, copy) in statuses {
            #expect(SubagentRows.statusText(raw) == copy)
        }
        let rows = SubagentRows.rows(roster(delegations: [delegation("d", status: "failed")]))
        #expect(rows.first?.statusText == "Failed")
    }

    @Test func titleFallsBackToSubagent() {
        let rows = SubagentRows.rows(roster(
            subagents: [subagent("a", goal: "Fix the tests"), subagent("b", goal: nil), subagent("c", goal: "")],
            delegations: [delegation("d", goal: "")]))
        #expect(rows.map(\.title) == ["Fix the tests", "Subagent", "Subagent", "Subagent"])
    }

    @Test func detailJoinsWhatTheServerSent() {
        #expect(SubagentRows.detail(model: "gpt", toolCount: 4, lastTool: "terminal") == "gpt · 4 tools · terminal")
        #expect(SubagentRows.detail(model: nil, toolCount: 1, lastTool: nil) == "1 tool")
        #expect(SubagentRows.detail(model: "gpt", toolCount: nil, lastTool: "terminal") == "gpt · terminal")
        #expect(SubagentRows.detail(model: nil, toolCount: nil, lastTool: nil) == "")

        let rows = SubagentRows.rows(roster(subagents: [
            subagent("a", model: "gpt", toolCount: 4, lastTool: "terminal"),
        ]))
        #expect(rows.first?.detail == "gpt · 4 tools · terminal")
    }

    @Test func liveAndSelectableOnlyForNonTerminalSubagents() {
        let rows = SubagentRows.rows(roster(
            subagents: [subagent("running"), subagent("done", status: "completed")],
            delegations: [delegation("d")]))
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        #expect(byID["running"]?.isLive == true)
        #expect(byID["running"]?.isSelectable == true)
        #expect(byID["done"]?.isLive == false)
        #expect(byID["done"]?.isSelectable == false)
        #expect(byID["delegation:d:0"]?.isLive == false)
        #expect(byID["delegation:d:0"]?.isSelectable == false)
    }

    @Test func errorComesFromFailedDelegationsOnly() throws {
        let rows = SubagentRows.rows(roster(
            subagents: [subagent("a")],
            delegations: [delegation("d", error: "boom")]))
        let live = try #require(rows.first { $0.id == "a" })
        #expect(live.isLive)
        #expect(live.error == nil)
        #expect(rows.first { $0.id == "delegation:d:0" }?.error == "boom")
    }

    @Test func summaryCountsLiveSubagents() {
        #expect(SubagentRows.summary(roster(subagents: [subagent("a"), subagent("b")])) == "2 running")
        #expect(SubagentRows.summary(roster(subagents: [subagent("a")])) == "1 running")
        #expect(SubagentRows.summary(roster(
            subagents: [subagent("a", status: "completed")], delegations: [delegation("d")])) == "None running")
        #expect(SubagentRows.summary(roster(delegations: [delegation("d")])) == "None running")
    }

    @Test func checkpointRowsKeepOrderAndFallBackToCheckpointTitle() {
        let list = CheckpointList(result: [
            "enabled": true,
            "checkpoints": [
                ["hash": "abcdef1234567890", "timestamp": "2026-12-08T10:00:00+00:00", "message": "Before refactor"],
                ["hash": "0123456789abcdef", "timestamp": "2026-12-08T09:00:00.500+00:00", "message": ""],
            ],
        ])
        let rows = CheckpointRows.rows(list)
        #expect(rows.map(\.id) == ["abcdef1234567890", "0123456789abcdef"])
        #expect(rows.map(\.title) == ["Before refactor", "Checkpoint"])
        #expect(rows.map(\.shortHash) == ["abcdef12", "01234567"])
        #expect(rows[0].timestamp == list.checkpoints[0].timestamp)
        #expect(rows[1].timestamp == list.checkpoints[1].timestamp)
        #expect(rows[0].timestamp != nil && rows[1].timestamp != nil)
    }

    // MARK: Subagent detail tail

    private let live = SubagentTail(available: true, text: "step 1\nstep 2", truncated: false)
    private let gone = SubagentTail(available: false, text: "", truncated: false)

    @Test func anUnavailableTailNeverReplacesAGoodOne() {
        #expect(SubagentTailState.merge(old: live, new: gone) == live)
        let newer = SubagentTail(available: true, text: "step 3", truncated: true)
        #expect(SubagentTailState.merge(old: live, new: newer) == newer)
        #expect(SubagentTailState.merge(old: nil, new: gone) == gone)
        #expect(SubagentTailState.merge(old: gone, new: gone) == gone)
        #expect(SubagentTailState.merge(old: gone, new: live) == live)
    }

    @Test func tailFooterCopy() {
        #expect(SubagentTailState.footer(tail: nil, finished: false) == nil)
        #expect(SubagentTailState.footer(tail: gone, finished: false) == "Waiting for output…")
        #expect(SubagentTailState.footer(tail: live, finished: false) == nil)
        #expect(SubagentTailState.footer(tail: live, finished: true) == nil)
        let long = SubagentTail(available: true, text: "x", truncated: true)
        #expect(SubagentTailState.footer(tail: long, finished: true) == "Showing the last 16 KB.")
        // Finished with no output ever seen: don't promise any.
        #expect(SubagentTailState.footer(tail: gone, finished: true) == "No output was captured.")
        #expect(SubagentTailState.footer(tail: nil, finished: true) == "No output was captured.")
    }

    @Test func finishedChildKeepsItsLastOutputAndSaysNothingIsComing() {
        // Polls while running, then the child ends and its tail is refused.
        var tail: SubagentTail?
        tail = SubagentTailState.merge(old: tail, new: live)
        tail = SubagentTailState.merge(old: tail, new: gone)
        #expect(tail == live)
        #expect(SubagentTailState.footer(tail: tail, finished: true) == nil)
    }

    // MARK: Stop

    @Test func stopCopyTellsAnUnreachableChildFromAFinishedOne() {
        let running = roster(subagents: [subagent("a")])
        #expect(SubagentStopCopy.result(found: true, subagentID: "a", roster: nil) == "Stopped.")
        #expect(SubagentStopCopy.result(found: false, subagentID: "a", roster: running)
            == "Couldn't stop it from this chat right now.")
        #expect(SubagentStopCopy.result(found: false, subagentID: "a", roster: roster())
            == "It had already finished.")
        #expect(SubagentStopCopy.result(
            found: false, subagentID: "a", roster: roster(subagents: [subagent("a", status: "completed")]))
            == "It had already finished.")
        #expect(SubagentStopCopy.result(found: false, subagentID: "a", roster: nil)
            == "Couldn’t verify whether the subagent stopped.")
    }

    // MARK: Restore copy

    @Test func restoreSummaryCopy() {
        let whole = CheckpointRestore(result: ["success": true, "restored_to": "0123", "reason": "r", "directory": "/w"])
        #expect(whole.restoredFiles == nil)
        #expect(CheckpointRestoreCopy.summary(whole) == "Restored the folder to this checkpoint.")
        #expect(CheckpointRestoreCopy.note(whole) == "Edits you made yourself may have been undone too.")

        let none = CheckpointRestore(restoredFiles: [])
        #expect(CheckpointRestoreCopy.summary(none) == "No files needed restoring.")
        #expect(CheckpointRestoreCopy.note(none) == nil)
        #expect(CheckpointRestoreCopy.summary(CheckpointRestore(restoredFiles: ["a"])) == "Restored 1 file.")
        #expect(CheckpointRestoreCopy.summary(CheckpointRestore(restoredFiles: ["a", "b"])) == "Restored 2 files.")
        #expect(CheckpointRestoreCopy.note(CheckpointRestore(restoredFiles: ["a"])) == nil)
    }

    @MainActor
    @Test func checkpointsAndSubagentsNeedTheAuthorityAndHideIndependently() {
        let tools = SessionToolSupport()
        #expect(!tools.isAvailable(.subagents) && !tools.isAvailable(.checkpoints))

        tools.connectionReady(isAuthority: true, isReconnect: false)
        #expect(tools.isAvailable(.subagents) && tools.isAvailable(.checkpoints))

        tools.noteMissing(.checkpoints)
        #expect(!tools.isAvailable(.checkpoints))
        #expect(tools.isAvailable(.subagents))
    }
}
