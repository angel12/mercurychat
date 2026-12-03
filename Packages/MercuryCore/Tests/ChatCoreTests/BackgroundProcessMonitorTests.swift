import ChatCore
import Foundation
import MercuryKit
import Testing

@Suite("Background process monitor", .timeLimit(.minutes(1)))
@MainActor
struct BackgroundProcessMonitorTests {
    /// A scripted fetch: returns `next` and counts calls; `gate` can hold a
    /// call open to test coalescing.
    @MainActor final class Fake {
        var next: [BackgroundProcessEntry] = []
        var error: Error?
        var calls = 0
        var gate: CheckedContinuation<Void, Never>?
        var holdNext = false

        func fetch() async throws -> [BackgroundProcessEntry] {
            calls += 1
            if holdNext {
                holdNext = false
                await withCheckedContinuation { gate = $0 }
            }
            if let error { throw error }
            return next
        }
        func release() { gate?.resume(); gate = nil }
    }

    private let running = BackgroundProcessEntry(id: "p", command: "sleep", status: .running)
    private let exited = BackgroundProcessEntry(id: "p", command: "sleep", status: .exited, exitCode: 0)

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    @Test func attachFetchesOnce() async {
        let store = SessionStatusStore()
        let fake = Fake()
        fake.next = [exited]
        let monitor = BackgroundProcessMonitor(store: store, sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        monitor.attach { try await fake.fetch() }
        await settle()
        #expect(fake.calls == 1)
        #expect(store.processes == [exited])
    }

    @Test func triggersDuringAFlightCoalesceIntoOneRerun() async {
        let store = SessionStatusStore()
        let fake = Fake()
        fake.holdNext = true
        let monitor = BackgroundProcessMonitor(store: store, sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        monitor.attach { try await fake.fetch() }
        await settle()
        monitor.refresh()
        monitor.refresh()
        monitor.refresh()
        fake.release()
        await settle()
        #expect(fake.calls == 2)
    }

    @Test func pollsOnlyWhileActiveAndRunning() async {
        let store = SessionStatusStore()
        let fake = Fake()
        fake.next = [running]
        let monitor = BackgroundProcessMonitor(store: store, sleep: { _ in await Task.yield() })
        monitor.attach { try await fake.fetch() }
        await settle()
        #expect(monitor.isPolling == false)  // not active yet
        monitor.setActive(true)
        await settle()
        #expect(monitor.isPolling)
        #expect(fake.calls > 2)
        fake.next = [exited]
        await settle()
        #expect(monitor.isPolling == false)
        let calls = fake.calls
        await settle()
        #expect(fake.calls == calls)
    }

    @Test func goingInactiveStopsThePoll() async {
        let store = SessionStatusStore()
        let fake = Fake()
        fake.next = [running]
        let monitor = BackgroundProcessMonitor(store: store, sleep: { _ in await Task.yield() })
        monitor.attach { try await fake.fetch() }
        monitor.setActive(true)
        await settle()
        monitor.setActive(false)
        await settle()
        #expect(monitor.isPolling == false)
        let calls = fake.calls
        await settle()
        #expect(fake.calls == calls)
    }

    @Test func failuresKeepTheLastList() async {
        let store = SessionStatusStore()
        let fake = Fake()
        fake.next = [running]
        let monitor = BackgroundProcessMonitor(store: store, sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        monitor.attach { try await fake.fetch() }
        await settle()
        fake.error = HermesError.notConnected
        monitor.refresh()
        await settle()
        #expect(store.processes == [running])
    }

    @Test func unknownMethodDisablesTheMonitor() async {
        let store = SessionStatusStore()
        let fake = Fake()
        fake.error = HermesError.rpcError(code: -32601, message: "unknown method: process.list")
        let monitor = BackgroundProcessMonitor(store: store, sleep: { _ in await Task.yield() })
        monitor.attach { try await fake.fetch() }
        monitor.setActive(true)
        await settle()
        #expect(monitor.isUnsupported)
        monitor.refresh()
        await settle()
        #expect(fake.calls == 1)
    }

    @Test func detachDropsALateReply() async {
        let store = SessionStatusStore()
        let fake = Fake()
        fake.next = [running]
        fake.holdNext = true
        let monitor = BackgroundProcessMonitor(store: store, sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        monitor.attach { try await fake.fetch() }
        await settle()
        monitor.detach()
        fake.release()
        await settle()
        #expect(store.processes.isEmpty)
    }
}
