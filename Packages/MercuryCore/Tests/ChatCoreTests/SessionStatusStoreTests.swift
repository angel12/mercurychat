import ChatCore
import Foundation
import MercuryKit
import Testing

@Suite("Session status store")
@MainActor
struct SessionStatusStoreTests {
    private func proc(_ id: String, _ status: BackgroundProcessEntry.Status, uptime: Int = 0)
        -> BackgroundProcessEntry
    {
        BackgroundProcessEntry(id: id, command: id, uptimeSeconds: uptime, status: status)
    }

    @Test func goalGroupComesFirstAndClears() {
        let store = SessionStatusStore()
        store.apply(processes: [proc("a", .running)], at: .now)
        let goal = GoalSnapshot(title: "Ship", status: .active, turnsUsed: 2, maxTurns: 250)
        store.apply(control: SessionControlState(goal: goal, revision: "r1"))
        #expect(store.goal == goal)
        #expect(store.groups.map(\.kind) == [.goal, .background])

        store.apply(control: SessionControlState(goal: nil, revision: ""))
        #expect(store.goal == nil)
        #expect(store.groups.map(\.kind) == [.background])
    }

    @Test func sameControlRevisionIsANoOp() {
        let store = SessionStatusStore()
        let first = GoalSnapshot(title: "Ship", status: .active)
        store.apply(control: SessionControlState(goal: first, revision: "r1"))
        store.apply(control: SessionControlState(goal: GoalSnapshot(title: "Other", status: .paused), revision: "r1"))
        #expect(store.goal == first)
        store.reset()
        #expect(store.goal == nil)
        #expect(store.groups.isEmpty)
    }

    @Test func emptyStoreHasNoGroupsOrSummary() {
        let store = SessionStatusStore()
        #expect(store.groups.isEmpty)
        #expect(store.summary == nil)
        #expect(store.needsPolling == false)
    }

    @Test func runningProcessesSortFirstThenNewest() {
        let store = SessionStatusStore()
        store.apply(
            processes: [proc("old-done", .exited, uptime: 900), proc("run", .running, uptime: 50),
                        proc("new-done", .exited, uptime: 10)],
            at: Date(timeIntervalSince1970: 0))
        #expect(store.processes.map(\.id) == ["run", "new-done", "old-done"])
        #expect(store.groups.map(\.kind) == [.background])
    }

    @Test func summaryCountsAndRunning() {
        let store = SessionStatusStore()
        store.apply(processes: [proc("a", .running)], at: .now)
        #expect(store.summary == "1 background task")
        store.apply(processes: [proc("a", .running), proc("b", .exited)], at: .now)
        #expect(store.summary == "2 background tasks (1 running)")
        store.apply(processes: [proc("a", .running), proc("b", .running)], at: .now)
        #expect(store.summary == "2 background tasks")
        store.apply(processes: [proc("a", .exited)], at: .now)
        #expect(store.summary == "1 finished background task")
        store.apply(processes: [proc("a", .exited), proc("b", .exited)], at: .now)
        #expect(store.summary == "2 finished background tasks")
    }

    @Test func wasStoppedCoversKilledAndLegacySignals() {
        func entry(_ status: BackgroundProcessEntry.Status, code: Int?, reason: String?)
            -> BackgroundProcessEntry
        {
            BackgroundProcessEntry(
                id: "x", command: "x", uptimeSeconds: 0, status: status, exitCode: code,
                completionReason: reason)
        }
        #expect(entry(.exited, code: nil, reason: "killed").wasStopped)
        #expect(entry(.exited, code: -15, reason: nil).wasStopped)
        #expect(entry(.exited, code: -9, reason: nil).wasStopped)
        #expect(!entry(.exited, code: 1, reason: nil).wasStopped)
        #expect(!entry(.exited, code: -15, reason: "exited").wasStopped)
        #expect(!entry(.running, code: nil, reason: "killed").wasStopped)
    }

    @Test func pollingFollowsRunningRows() {
        let store = SessionStatusStore()
        store.apply(processes: [proc("a", .running)], at: .now)
        #expect(store.needsPolling)
        store.apply(processes: [proc("a", .exited), proc("b", .unknown("x"))], at: .now)
        #expect(store.needsPolling == false)
    }

    @Test func uptimeAdvancesOnlyWhileRunning() {
        let store = SessionStatusStore()
        let t0 = Date(timeIntervalSince1970: 1000)
        store.apply(processes: [proc("r", .running, uptime: 60), proc("d", .exited, uptime: 5)], at: t0)
        let later = t0.addingTimeInterval(30)
        #expect(store.uptime(of: store.processes[0], now: later) == 90)
        #expect(store.uptime(of: store.processes[1], now: later) == 5)
    }

    @Test func resetClearsEverything() {
        let store = SessionStatusStore()
        store.apply(processes: [proc("a", .running)], at: .now)
        store.reset()
        #expect(store.processes.isEmpty)
        #expect(store.groups.isEmpty)
    }
}
