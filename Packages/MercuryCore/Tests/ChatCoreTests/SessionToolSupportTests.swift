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
}
