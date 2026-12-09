import Testing

@testable import ChatCore

@MainActor
@Suite("session tool gating")
struct SessionToolSupportTests {
    @Test func surfacesNeedTheAuthorityAndHideOnMethodNotFound() {
        let tools = SessionToolSupport()
        #expect(!tools.isAvailable(.branch))

        tools.connectionReady(isAuthority: true, isReconnect: false)
        #expect(tools.isAvailable(.branch) && tools.isAvailable(.worktrees) && tools.isAvailable(.accountUsage))

        tools.noteMissing(.worktrees)
        #expect(!tools.isAvailable(.worktrees) && tools.isAvailable(.branch))

        // A reconnect is the same connection: the surface stays hidden.
        tools.connectionReady(isAuthority: true, isReconnect: true)
        #expect(!tools.isAvailable(.worktrees))

        // A fresh connection tries again.
        tools.connectionReady(isAuthority: true, isReconnect: false)
        #expect(tools.isAvailable(.worktrees))

        tools.connectionReady(isAuthority: false, isReconnect: true)
        #expect(!tools.isAvailable(.branch))

        tools.connectionReady(isAuthority: true, isReconnect: false)
        tools.noteMissing(.branch)
        tools.connectionStopped()
        #expect(!tools.isAuthority && tools.missing.isEmpty)
    }

    @Test func branchMenuStateIsAPlainValue() {
        #expect(BranchMenuState(isAvailable: false, running: true, rowID: 3) == .hidden)
        #expect(
            BranchMenuState(isAvailable: true, running: true, rowID: 3)
                == .disabled("Stop the current turn to branch"))
        #expect(BranchMenuState(isAvailable: true, running: false, rowID: nil) == .disabled("Not saved yet"))
        #expect(BranchMenuState(isAvailable: true, running: false, rowID: 3) == .enabled(rowID: 3))
        #expect(BranchMenuState.enabled(rowID: 3).disabledReason == nil)
        #expect(BranchMenuState.disabled("Not saved yet").disabledReason == "Not saved yet")
    }

    @Test func onlyAHiddenBranchItemDropsTheReplyMenu() {
        #expect(!BranchMenuState.hidden.showsReplyMenu)
        #expect(BranchMenuState.disabled("Stop the current turn to branch").showsReplyMenu)
        #expect(BranchMenuState.disabled("Not saved yet").showsReplyMenu)
        #expect(BranchMenuState.enabled(rowID: 3).showsReplyMenu)
    }
}
