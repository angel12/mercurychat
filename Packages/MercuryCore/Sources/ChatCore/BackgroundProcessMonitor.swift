import Foundation
import MercuryKit

/// Keeps a `SessionStatusStore`'s process list fresh. Refreshes are
/// coalesced (one in flight; triggers during it cause exactly one rerun),
/// and a slow poll — Hermes Desktop's safety net for processes that exit
/// without an event — runs only while something is running AND the chat is
/// on screen in the foreground.
@MainActor
public final class BackgroundProcessMonitor {
    public typealias Fetch = @MainActor () async throws -> [BackgroundProcessEntry]

    private let store: SessionStatusStore
    private let interval: Duration
    private let now: () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void

    private var fetch: Fetch?
    private var generation = 0
    private(set) var inFlight: Task<Void, Never>?
    private var dirty = false
    private(set) var pollTask: Task<Void, Never>?
    private var active = false
    /// The backend has no `process.list` (-32601): stay quiet for this session.
    public private(set) var isUnsupported = false

    public var isPolling: Bool { pollTask != nil }

    public init(
        store: SessionStatusStore, interval: Duration = .seconds(5),
        now: @escaping () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.store = store
        self.interval = interval
        self.now = now
        self.sleep = sleep
    }

    /// A (new) session is open: forget the old one's state and fetch now.
    public func attach(_ fetch: @escaping Fetch) {
        detach()
        self.fetch = fetch
        refresh()
    }

    /// No session: cancel everything and clear the store. A reply still in
    /// flight is dropped by the generation check.
    public func detach() {
        generation += 1
        inFlight?.cancel()
        inFlight = nil
        dirty = false
        pollTask?.cancel()
        pollTask = nil
        fetch = nil
        isUnsupported = false
        store.reset()
    }

    public func refresh() {
        guard fetch != nil, !isUnsupported else { return }
        if inFlight != nil {
            dirty = true
            return
        }
        let current = generation
        inFlight = Task { [weak self] in await self?.run(current) }
    }

    public func setActive(_ active: Bool) {
        guard active != self.active else { return }
        self.active = active
        if active { refresh() }
        updatePolling()
    }

    private func run(_ current: Int) async {
        repeat {
            dirty = false
            guard let fetch, current == generation else { return }
            do {
                let list = try await fetch()
                guard current == generation else { return }
                store.apply(processes: list, at: now())
            } catch HermesError.rpcError(let code, _, _) where code == -32601 {
                guard current == generation else { return }
                isUnsupported = true
                store.apply(processes: [], at: now())
            } catch {
                // Keep the last good list; the next trigger retries.
            }
        } while dirty && current == generation && !isUnsupported
        guard current == generation else { return }
        inFlight = nil
        updatePolling()
    }

    private func updatePolling() {
        let wanted = active && fetch != nil && !isUnsupported && store.needsPolling
        if wanted, pollTask == nil {
            let current = generation
            let interval = interval
            let sleep = sleep
            pollTask = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await sleep(interval) } catch { return }
                    guard let self, current == self.generation, !Task.isCancelled else { return }
                    self.refresh()
                }
            }
        } else if !wanted {
            pollTask?.cancel()
            pollTask = nil
        }
    }
}
