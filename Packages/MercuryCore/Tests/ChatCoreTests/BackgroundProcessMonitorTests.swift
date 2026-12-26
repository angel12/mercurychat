import Foundation
import MercuryKit
import Testing

@testable import ChatCore

@Suite("Background process monitor", .timeLimit(.minutes(1)))
@MainActor
struct BackgroundProcessMonitorTests {
    @MainActor final class Fake {
        var next: [BackgroundProcessEntry] = []
        var error: Error?
        var calls = 0
        var failures = 0
        var held = false
        var returned = 0

        func fetch() async throws -> [BackgroundProcessEntry] {
            calls += 1
            let result = next
            // Model a transport that returns an already captured reply even on cancellation.
            if held {
                do { try await waitFor { !self.held } }
                catch is CancellationError {}
            }
            if let error {
                failures += 1
                throw error
            }
            returned += 1
            return result
        }
    }

    private let running = BackgroundProcessEntry(id: "p", command: "sleep", status: .running)
    private let exited = BackgroundProcessEntry(id: "p", command: "sleep", status: .exited, exitCode: 0)

    @Test func attachFetchesOnce() async throws {
        let store = SessionStatusStore()
        let fake = Fake()
        fake.next = [exited]
        let monitor = BackgroundProcessMonitor(store: store)
        monitor.attach { try await fake.fetch() }
        let task = try #require(monitor.inFlight)
        await task.value
        #expect(fake.calls == 1)
        #expect(store.processes == [exited])
    }

    @Test func triggersDuringAFlightCoalesceIntoOneRerun() async throws {
        let store = SessionStatusStore()
        let fake = Fake()
        fake.held = true
        fake.next = [running]
        let monitor = BackgroundProcessMonitor(store: store)
        defer { monitor.detach() }
        monitor.attach { try await fake.fetch() }
        let task = try #require(monitor.inFlight)
        try await waitFor { fake.calls == 1 }
        fake.next = [exited]
        monitor.refresh()
        monitor.refresh()
        monitor.refresh()
        fake.held = false
        await task.value
        #expect(fake.calls == 2)
        #expect(store.processes == [exited])
    }

    @Test func pollsOnlyWhileActiveAndRunning() async throws {
        let store = SessionStatusStore()
        let fake = Fake()
        fake.next = [running]
        let monitor = BackgroundProcessMonitor(store: store, interval: .milliseconds(5))
        defer { monitor.detach() }
        monitor.attach { try await fake.fetch() }
        await monitor.inFlight?.value
        #expect(store.processes == [running])
        #expect(!monitor.isPolling)
        monitor.setActive(true)
        let poll = try #require(monitor.pollTask)
        try await waitFor { fake.calls >= 3 }
        fake.next = [exited]
        try await waitFor { store.processes == [exited] && !monitor.isPolling }
        try #require(poll.isCancelled)
        await poll.value
        #expect(monitor.inFlight == nil)
    }

    @Test func goingInactiveStopsThePoll() async throws {
        let store = SessionStatusStore()
        let fake = Fake()
        fake.next = [running]
        let monitor = BackgroundProcessMonitor(store: store, interval: .milliseconds(5))
        defer { monitor.detach() }
        monitor.attach { try await fake.fetch() }
        await monitor.inFlight?.value
        monitor.setActive(true)
        let poll = try #require(monitor.pollTask)
        try await waitFor { fake.calls >= 3 && monitor.inFlight == nil }
        let calls = fake.calls
        monitor.setActive(false)
        try #require(poll.isCancelled)
        await poll.value
        await monitor.inFlight?.value
        #expect(!monitor.isPolling)
        #expect(fake.calls == calls)
    }

    @Test func failuresKeepTheLastList() async throws {
        let store = SessionStatusStore()
        let fake = Fake()
        fake.next = [running]
        let monitor = BackgroundProcessMonitor(store: store)
        monitor.attach { try await fake.fetch() }
        await monitor.inFlight?.value
        try #require(store.processes == [running])
        fake.error = HermesError.notConnected
        monitor.refresh()
        await monitor.inFlight?.value
        #expect(fake.calls == 2)
        #expect(fake.failures == 1)
        #expect(store.processes == [running])
    }

    @Test func unknownMethodDisablesTheMonitor() async throws {
        let store = SessionStatusStore()
        let fake = Fake()
        fake.error = HermesError.rpcError(code: -32601, message: "unknown method: process.list")
        let monitor = BackgroundProcessMonitor(store: store)
        monitor.attach { try await fake.fetch() }
        monitor.setActive(true)
        await monitor.inFlight?.value
        try #require(monitor.isUnsupported)
        monitor.refresh()
        await monitor.inFlight?.value
        #expect(fake.calls == 1)
    }

    @Test func detachDropsALateReply() async throws {
        let store = SessionStatusStore()
        let fake = Fake()
        fake.next = [running]
        fake.held = true
        let monitor = BackgroundProcessMonitor(store: store)
        defer { monitor.detach() }
        monitor.attach { try await fake.fetch() }
        let task = try #require(monitor.inFlight)
        try await waitFor { fake.calls == 1 }
        monitor.detach()
        fake.held = false
        await task.value
        #expect(fake.returned == 1)
        #expect(store.processes.isEmpty)
    }
}

@MainActor private func waitFor(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition() {
        try #require(ContinuousClock.now < deadline)
        try await Task.sleep(for: .milliseconds(2))
    }
}
