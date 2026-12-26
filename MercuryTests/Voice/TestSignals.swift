import Foundation
import Testing

/// Sticky signal with independently cancellable waiters. Only the actor removes
/// continuations, so release, timeout and cancellation may safely race.
actor Signal {
    private var isSet = false
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    var waiting: Bool { !waiters.isEmpty }

    func signal() {
        isSet = true
        let pending = waiters
        waiters = [:]
        for continuation in pending.values { continuation.resume(returning: true) }
    }

    @discardableResult
    func wait(sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
        if isSet { return true }
        let id = UUID()
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            if let waiter = waiters.removeValue(forKey: id) {
                Issue.record("Timed out waiting for test signal", sourceLocation: sourceLocation)
                waiter.resume(returning: false)
            }
        }
        defer { deadline.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiters[id] = $0 }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func cancel(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume(returning: false)
    }
}

struct CallGate: Sendable {
    let entered = Signal()
    let released = Signal()

    func arrive(sourceLocation: SourceLocation = #_sourceLocation) async {
        await entered.signal()
        await released.wait(sourceLocation: sourceLocation)
    }

    func waitUntilEntered(sourceLocation: SourceLocation = #_sourceLocation) async {
        if !(await entered.wait(sourceLocation: sourceLocation)) { await release() }
    }

    func release() async { await released.signal() }
}

@Test func cancellingASignalWaitLeavesTheSignalUsable() async {
    let signal = Signal()
    let waiter = Task { await signal.wait() }
    waiter.cancel()
    #expect(await waiter.value == false)
    #expect(await signal.waiting == false)
    await signal.signal()
    #expect(await signal.wait())
}
