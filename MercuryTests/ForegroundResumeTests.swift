import Foundation
import MercuryKit
import Testing

/// Keeping the gateway socket across short trips to the background, and
/// hiding the redial when the OS took it anyway.
@MainActor
@Suite("Foreground resume")
struct ForegroundResumeTests {

    @MainActor
    final class FakeBackgroundTasks: BackgroundTaskRunning {
        private(set) var attempts = 0
        private(set) var begun: [Int] = []
        private(set) var ended: [Int] = []
        private(set) var expirations: [@MainActor () -> Void] = []
        var grants = true

        var live: [Int] { begun.filter { !ended.contains($0) } }

        func begin(name: String, expiration: @escaping @MainActor () -> Void) -> Int? {
            attempts += 1
            guard grants else { return nil }
            let token = begun.count + 1
            begun.append(token)
            expirations.append(expiration)
            return token
        }

        func end(_ token: Int) { ended.append(token) }
    }

    @MainActor
    struct Harness {
        let model: AppModel
        let server: HermesTestServer
        let tasks: FakeBackgroundTasks
        func cleanup() {
            model.disconnect()
            server.stop()
        }
    }

    private func connected(grace: Duration = .seconds(60)) async throws -> Harness {
        let server = try await HermesTestServer.start { request in
            switch (request.method, request.path) {
            case ("GET", "/api/status"):
                return TestHTTPResponse(200, #"{"auth_required": false}"#)
            default:
                return TestHTTPResponse(200)
            }
        }
        let endpoint = try ServerEndpoint.parse("http://127.0.0.1:\(server.port)").endpoint
        let model = AppModel(tokenStore: KeychainTokenStore(service: "com.mercury.tokens.tests"))
        let tasks = FakeBackgroundTasks()
        model.backgroundTasks = tasks
        model.foregroundBannerGrace = grace
        await model.connect(endpoint: endpoint, credentials: nil)
        let harness = Harness(model: model, server: server, tasks: tasks)
        do {
            try #require(await eventually { if case .ready = model.phase { true } else { false } })
            return harness
        } catch {
            harness.cleanup()
            throw error
        }
    }

    // MARK: 1 — background run time

    @Test func backgroundAsksForRunTimeAndForegroundReturnsIt() async throws {
        let h = try await connected(); defer { h.cleanup() }
        h.model.appEnteredBackground()
        #expect(h.tasks.live == [1])
        // A second background report (another scene) doesn't stack a task.
        h.model.appEnteredBackground()
        #expect(h.tasks.attempts == 1)
        #expect(h.tasks.begun == [1])
        h.model.appBecameActive()
        #expect(h.tasks.live.isEmpty)
    }

    @Test func expirationEndsTheTask() async throws {
        let h = try await connected(); defer { h.cleanup() }
        h.model.appEnteredBackground()
        try #require(h.tasks.begun == [1])
        try #require(h.tasks.expirations.count == 1)
        let expire = try #require(h.tasks.expirations.first)
        expire()
        #expect(h.tasks.ended == [1])
        // Nothing left to end on return.
        h.model.appBecameActive()
        #expect(h.tasks.ended == [1])
    }

    @Test func noRunTimeWithoutAConnection() {
        let model = AppModel(tokenStore: KeychainTokenStore(service: "com.mercury.tokens.tests"))
        let tasks = FakeBackgroundTasks()
        model.backgroundTasks = tasks
        model.appEnteredBackground()
        #expect(tasks.attempts == 0)
        #expect(tasks.begun.isEmpty)
    }

    @Test func refusedRunTimeIsHarmless() async throws {
        let h = try await connected(); defer { h.cleanup() }
        h.tasks.grants = false
        h.model.appEnteredBackground()
        try #require(h.tasks.attempts == 1)
        #expect(h.tasks.begun.isEmpty)
        h.model.appBecameActive()
        #expect(h.tasks.ended.isEmpty)
    }

    // MARK: 3 — probe on return

    @Test func returningFromBackgroundProbesTheSocket() async throws {
        let h = try await connected(); defer { h.cleanup() }
        h.model.appEnteredBackground()
        h.model.appBecameActive()
        #expect(await eventually { h.server.rpcRequests.contains { $0.method == "gateway.ping" } })
    }

    @Test func plainActivationDoesNotProbe() async throws {
        let h = try await connected(); defer { h.cleanup() }
        // Inactive → active (Control Center, a sheet) never left the screen.
        h.model.appBecameActive()
        try await Task.sleep(for: .milliseconds(300))
        #expect(!h.server.rpcRequests.contains { $0.method == "gateway.ping" })
    }

    // MARK: 2 — reconnect banner grace

    @Test func returningHoldsTheReconnectBannerUntilReady() async throws {
        let h = try await connected(); defer { h.cleanup() }
        #expect(!h.model.holdsReconnectBanner)
        h.model.appEnteredBackground()
        h.model.appBecameActive()
        #expect(h.model.holdsReconnectBanner)
        await h.model.handleUpdateForTesting(.phase(.connecting(attempt: 1)))
        #expect(h.model.holdsReconnectBanner)
        await h.model.handleUpdateForTesting(.phase(.ready(isReconnect: true)))
        #expect(!h.model.holdsReconnectBanner)
    }

    @Test func bannerHoldLapsesAfterTheGrace() async throws {
        let h = try await connected(grace: .milliseconds(50)); defer { h.cleanup() }
        h.model.appEnteredBackground()
        h.model.appBecameActive()
        #expect(h.model.holdsReconnectBanner)
        #expect(await eventually { !h.model.holdsReconnectBanner })
    }

    @Test func plainActivationDoesNotHoldTheBanner() async throws {
        let h = try await connected(); defer { h.cleanup() }
        h.model.appBecameActive()
        #expect(!h.model.holdsReconnectBanner)
    }
}
