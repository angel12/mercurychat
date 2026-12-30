import Foundation
import MercuryKit
import Testing

@Suite("Push coordinator", .timeLimit(.minutes(1)))
@MainActor
struct PushCoordinatorTests {
    @MainActor
    struct Harness {
        let server: HermesTestServer
        let backend: FakePushBackend
        let system: FakePushSystem
        let coordinator: PushCoordinator
        let rest: HermesRESTClient
        let previewKeychain: InMemoryPushKeychain
        let previewKeys: PushPreviewKeyStore

        func pairedDevice(_ profile: String) throws -> String {
            try #require(coordinator.profileStatus[profile] == .paired)
            let ids = backend.deviceIDs(profile: profile)
            try #require(ids.count == 1)
            return try #require(ids.first)
        }

        func observeEnqueue() -> TestLatch {
            let queued = TestLatch()
            coordinator.onOperationEnqueued = { queued.signal() }
            return queued
        }
    }

    static func harness(
        // The token always comes, but a busy machine can take seconds over it.
        tokenTimeout: Duration = .seconds(30),
        defaultPairReply: RequestHold? = nil,
        defaults: UserDefaults = UserDefaults(suiteName: "push-\(UUID().uuidString)")!
    ) async throws -> Harness {
        let backend = FakePushBackend()
        let server = try await HermesTestServer.start { request in
            let response = backend.handle(request) ?? TestHTTPResponse(200)
            if request.method == "POST", request.path == "/api/plugins/mercury_push/devices",
               request.query == "profile=default" {
                defaultPairReply?.wait()
            }
            return response
        }
        let keychain = InMemoryPushKeychain()
        let pairing = PushPairing(
            relay: PushRelayClient(baseURL: URL(string: "http://127.0.0.1:\(server.port)")!),
            store: PushPairingStore(service: "com.mercury.push.tests", calls: keychain.calls, read: keychain.read),
            bundleID: "com.spencermcguire.mercurychat", environment: .sandbox)
        let previewKeychain = InMemoryPushKeychain()
        let previewKeys = PushPreviewKeyStore(
            service: "previews.tests", accessGroup: nil, calls: previewKeychain.calls, read: previewKeychain.read)
        let system = FakePushSystem()
        let coordinator = PushCoordinator(
            pairing: pairing, system: system,
            settingsStore: PushSettingsStore(defaults: defaults), previewKeys: previewKeys,
            tokenTimeout: tokenTimeout)
        system.onRegister = { [weak coordinator] in
            Task { await coordinator?.didRegister(deviceToken: Data(repeating: 0xab, count: 32)) }
        }
        let rest = HermesRESTClient(
            endpoint: try ServerEndpoint.parse("http://127.0.0.1:\(server.port)").endpoint, token: "tok")
        return Harness(server: server, backend: backend, system: system, coordinator: coordinator, rest: rest,
            previewKeychain: previewKeychain, previewKeys: previewKeys)
    }

    @Test func enablePairsEveryProfile() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        await h.coordinator.enable(server: h.rest, profiles: ["default", "coder"])
        #expect(h.coordinator.enableError == nil)
        #expect(h.system.requestCalls == 1)
        #expect(h.coordinator.settings(for: h.rest.endpoint.key).enabled)
        #expect(h.coordinator.profileStatus == ["default": .paired, "coder": .paired])
        #expect(h.backend.deviceIDs(profile: "default").count == 1)
        #expect(h.backend.deviceIDs(profile: "coder").count == 1)
    }

    @Test func deniedPermissionLeavesSwitchOff() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        h.system.grant = false
        await h.coordinator.enable(server: h.rest, profiles: ["default"])
        #expect(h.coordinator.authorization == .denied)
        #expect(h.coordinator.enableError == "Notifications are turned off for Mercury Chat in Settings.")
        #expect(!h.coordinator.settings(for: h.rest.endpoint.key).enabled)
        #expect(h.backend.log.isEmpty)
    }

    @Test func tokenTimeoutFailsWithoutHanging() async throws {
        let h = try await Self.harness(tokenTimeout: .milliseconds(300)); defer { h.server.stop() }
        h.system.onRegister = nil  // APNs never answers
        await h.coordinator.enable(server: h.rest, profiles: ["default"])
        #expect(h.coordinator.enableError == "Couldn't register with Apple. Try again.")
        #expect(!h.coordinator.settings(for: h.rest.endpoint.key).enabled)
        // A second attempt still works once a token arrives. Deliver it before retrying so the
        // relay registration isn't racing the deliberately short 300 ms wait (slow CI runners).
        await h.coordinator.didRegister(deviceToken: Data(repeating: 0xab, count: 32))
        #expect(h.coordinator.hasToken)
        await h.coordinator.enable(server: h.rest, profiles: ["default"])
        #expect(h.coordinator.enableError == nil)
    }

    @Test func switchingAProfileOffUnpairsIt() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        await h.coordinator.enable(server: h.rest, profiles: ["default", "coder"])
        await h.coordinator.setProfile("coder", enabled: false, server: h.rest, profiles: ["default", "coder"])
        #expect(h.coordinator.profileStatus["coder"] == .off)
        #expect(h.backend.deviceIDs(profile: "coder").isEmpty)
        #expect(h.coordinator.settings(for: h.rest.endpoint.key).disabledProfiles == ["coder"])
        await h.coordinator.setProfile("coder", enabled: true, server: h.rest, profiles: ["default", "coder"])
        #expect(h.coordinator.profileStatus["coder"] == .paired)
    }

    @Test func syncUnpairsProfilesTheServerNoLongerLists() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        await h.coordinator.enable(server: h.rest, profiles: ["default", "gone"])
        let gone = try h.pairedDevice("gone")
        let kept = try h.pairedDevice("default")
        let before = h.backend.log.count
        await h.coordinator.sync(server: h.rest, profiles: ["default"])
        #expect(Array(h.backend.log.dropFirst(before)) == ["DELETE /api/plugins/mercury_push/devices/\(gone)?profile=gone"])
        #expect(h.backend.deviceIDs(profile: "default") == [kept])
        #expect(h.backend.deviceIDs(profile: "gone").isEmpty)
    }

    @Test func syncHealsADeviceTheServerDeactivated() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        await h.coordinator.enable(server: h.rest, profiles: ["default"])
        let old = try #require(h.backend.deviceIDs(profile: "default").first)
        h.backend.deactivate(old)
        h.coordinator.resetConnection()  // next connection
        await h.coordinator.sync(server: h.rest, profiles: ["default"])
        #expect(h.coordinator.profileStatus["default"] == .paired)
        #expect(h.backend.deviceIDs(profile: "default").contains { $0 != old })
    }

    @Test func syncPairingRunsOncePerConnection() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        await h.coordinator.enable(server: h.rest, profiles: ["default"])
        await h.coordinator.sync(server: h.rest, profiles: ["default"])
        await h.coordinator.sync(server: h.rest, profiles: ["default"])
        // One read right after pairing (it learns whether the plugin supports session scopes),
        // then none for the rest of the connection.
        #expect(h.backend.log.filter { $0.hasPrefix("GET /api/plugins/mercury_push/devices") }.count == 1)
        h.coordinator.resetConnection()
        await h.coordinator.sync(server: h.rest, profiles: ["default"])
        #expect(h.backend.log.filter { $0.hasPrefix("GET /api/plugins/mercury_push/devices") }.count == 2)
    }

    @Test func disableUnpairsEverything() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        await h.coordinator.enable(server: h.rest, profiles: ["default", "coder"])
        let primary = try h.pairedDevice("default")
        let coder = try h.pairedDevice("coder")
        let before = h.backend.log.count
        await h.coordinator.disable(server: h.rest, profiles: ["default", "coder"])
        #expect(h.backend.log.dropFirst(before).sorted() == [
            "DELETE /api/plugins/mercury_push/devices/\(primary)?profile=default",
            "DELETE /api/plugins/mercury_push/devices/\(coder)?profile=coder"
        ].sorted())
        #expect(!h.coordinator.settings(for: h.rest.endpoint.key).enabled)
        #expect(h.backend.deviceIDs(profile: "default").isEmpty && h.backend.deviceIDs(profile: "coder").isEmpty)
        #expect(h.coordinator.profileStatus == ["default": .off, "coder": .off])
    }

    @Test func failedDisableRetriesAfterRestartWithoutProfiles() async throws {
        let defaults = try #require(UserDefaults(suiteName: "push-\(UUID())"))
        let h = try await Self.harness(defaults: defaults); defer { h.server.stop() }
        let key = h.rest.endpoint.key
        await h.coordinator.enable(server: h.rest, profiles: ["default"])
        let device = try #require(h.backend.deviceIDs(profile: "default").first)
        h.backend.pluginOverride = (503, "{}")
        await h.coordinator.disable(server: h.rest, profiles: ["default"])
        #expect(!h.coordinator.settings(for: key).enabled)
        #expect(h.coordinator.settings(for: key).pendingRevocations == ["default": device])
        #expect(h.backend.deviceIDs(profile: "default") == [device])

        // Fresh coordinator and empty Keychain, talking to the original server.
        let next = try await Self.harness(defaults: defaults); defer { next.server.stop() }
        await next.coordinator.sync(server: next.rest, profiles: [])
        #expect(next.backend.log.isEmpty)
        h.backend.pluginOverride = nil
        await next.coordinator.sync(server: h.rest, profiles: [])
        #expect(h.backend.deviceIDs(profile: "default").isEmpty)
        #expect(next.coordinator.settings(for: key).pendingRevocations.isEmpty)
        #expect(PushSettingsStore(defaults: defaults).load()[key]?.pendingRevocations.isEmpty == true)
    }

    @Test func deletedProfileClearsPendingRemovalOnRetry() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        await h.coordinator.enable(server: h.rest, profiles: ["coder"])
        let device = try h.pairedDevice("coder")
        let deletion = "DELETE /api/plugins/mercury_push/devices/\(device)?profile=coder"
        let before = h.backend.log.count
        h.backend.pluginOverride = (404, #"{"error":"profile_not_found"}"#)
        await h.coordinator.disable(server: h.rest, profiles: ["coder"])
        try #require(h.coordinator.settings(for: h.rest.endpoint.key).pendingRevocations == ["coder": device])
        try #require(Array(h.backend.log.dropFirst(before)) == [deletion])
        let retry = h.backend.log.count
        await h.coordinator.sync(server: h.rest, profiles: [])
        #expect(Array(h.backend.log.dropFirst(retry)) == [deletion])
        #expect(h.coordinator.settings(for: h.rest.endpoint.key).pendingRevocations.isEmpty)
    }

    @Test func failedProfileRemovalFinishesBeforeRePairing() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        let names = ["default", "coder"]
        await h.coordinator.enable(server: h.rest, profiles: names)
        let original = h.backend.deviceIDs(profile: "coder")
        let unaffected = h.backend.deviceIDs(profile: "default")
        h.backend.pluginOverride = (503, "{}")
        await h.coordinator.setProfile("coder", enabled: false, server: h.rest, profiles: names)
        #expect(h.coordinator.settings(for: h.rest.endpoint.key).pendingRevocations["coder"] != nil)
        h.backend.pluginOverride = nil
        await h.coordinator.setProfile("coder", enabled: true, server: h.rest, profiles: names)
        #expect(h.coordinator.settings(for: h.rest.endpoint.key).pendingRevocations.isEmpty)
        #expect(h.backend.deviceIDs(profile: "coder") != original)
        #expect(h.backend.deviceIDs(profile: "default") == unaffected)
        #expect(h.coordinator.profileStatus["coder"] == .paired)
    }

    @Test func syncRepairsOnlyFailedPreferenceUpdates() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        h.backend.supportsPreviews = false  // a preview key is a PATCH too
        let profiles = ["default", "coder"]
        await h.coordinator.enable(server: h.rest, profiles: profiles)
        await h.coordinator.setSessionScope(.owned, server: h.rest)
        let coder = try #require(h.backend.deviceIDs(profile: "coder").first)
        h.backend.setScope("all", of: coder)
        let choice = PushPreferences(responseReady: false, cron: false)
        h.backend.failPreferencesFor = "coder"
        await h.coordinator.setPreferences(choice, server: h.rest)
        await h.coordinator.sync(server: h.rest, profiles: profiles)
        #expect(h.backend.scope(of: coder) == "owned")
        if case .error = h.coordinator.profileStatus["coder"] {} else {
            Issue.record("Sync must keep a failed preference update visible")
        }

        h.backend.failPreferencesFor = nil
        await h.coordinator.sync(server: h.rest, profiles: profiles)
        let devices = try await h.rest.pushDevices(profile: "coder")
        #expect(devices.first?.preferences == choice)
        #expect(h.coordinator.profileStatus["coder"] == .paired)
        h.coordinator.resetConnection()
        await h.coordinator.sync(server: h.rest, profiles: profiles)
        let patches = h.backend.log.filter { $0.hasPrefix("PATCH") }
        #expect(patches.filter { $0.hasSuffix("profile=default") }.count == 2)
    }

    @Test func newConnectionRestoresDriftedPreferencesOnOlderPlugins() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        h.backend.supportsSessionScope = false
        await h.coordinator.enable(server: h.rest, profiles: ["default"])
        let id = try #require(h.backend.deviceIDs(profile: "default").first)
        _ = try await h.rest.updatePushPreferences(
            profile: "default", deviceID: id, PushPreferences(approval: false))
        await h.coordinator.sync(server: h.rest, profiles: ["default"], reconnected: true)
        let devices = try await h.rest.pushDevices(profile: "default")
        #expect(devices.first?.preferences == PushPreferences())
    }

    @Test func preferencesArePatchedForEveryPairedProfile() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        h.backend.supportsPreviews = false  // a preview key is a PATCH too
        await h.coordinator.enable(server: h.rest, profiles: ["default", "coder"])
        await h.coordinator.setPreferences(PushPreferences(cron: false), server: h.rest)
        #expect(h.backend.log.filter { $0.hasPrefix("PATCH") }.count == 2)
        #expect(h.coordinator.settings(for: h.rest.endpoint.key).preferences == PushPreferences(cron: false))
    }

    @Test func reregistrationIsReported() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        await h.coordinator.enable(server: h.rest, profiles: ["default"])
        let device = try h.pairedDevice("default")
        try #require(h.backend.tokens == [String(repeating: "ab", count: 32)])
        var reported = false
        h.coordinator.onReregistered = { reported = true }
        let before = h.backend.log.count
        await h.coordinator.didRegister(deviceToken: Data(repeating: 0xcd, count: 32))
        let updates = Array(h.backend.log.dropFirst(before))
        try #require(updates.count == 1)
        let update = try #require(updates.first)
        #expect(update.hasPrefix("PUT /v1/installations/"))
        #expect(h.backend.tokens == [String(repeating: "cd", count: 32)])
        #expect(h.backend.deviceIDs(profile: "default") == [device])
        #expect(!reported)
        h.backend.dropInstallations()  // relay forgot us: the next PUT answers 401
        let retry = h.backend.log.count
        await h.coordinator.didRegister(deviceToken: Data(repeating: 0xab, count: 32))
        #expect(h.backend.tokens == [String(repeating: "ab", count: 32)])
        #expect(Array(h.backend.log.dropFirst(retry)) == [update, "POST /v1/installations"])
        #expect(reported)
    }

    @Test(arguments: [
        (409, #"{"error":"plugin_not_enabled","profile":"coder"}"#,
         "Enable Mercury Push for profile coder on the server: hermes -p coder plugins enable mercury_push"),
        (404, #"{"detail":"Not Found"}"#, "Mercury Push isn't installed on this server"),
        (503, #"{"error":"relay_url_invalid"}"#, "The server's Mercury Push relay setting is invalid"),
    ])
    func pairingErrorsBecomeProfileMessages(status: Int, body: String, message: String) async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        h.backend.pluginOverride = (status, body)
        await h.coordinator.enable(server: h.rest, profiles: ["coder"])
        #expect(h.coordinator.profileStatus["coder"] == .error(message))
    }

    @Test func messagesForKitErrors() {
        #expect(PushCoordinator.message(for: PushPairingError.devices(.unauthorized)) == "Sign in to the server again")
        #expect(PushCoordinator.message(for: PushPairingError.storageUnavailable(errSecInteractionNotAllowed))
            == "Unlock your device and try again")
        #expect(PushCoordinator.message(for: PushPairingError.relay(.rateLimited(retryAfter: 5)))
            == "Too many requests. Try again later")
    }

    @Test func tapResolvesServerFromDeviceID() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        await h.coordinator.enable(server: h.rest, profiles: ["coder"])
        let device = try #require(h.backend.deviceIDs(profile: "coder").first)
        let info: [AnyHashable: Any] = ["mercury": [
            "v": 1, "kind": "approval", "event_id": "e", "profile": "coder",
            "session_id": "s1", "device_id": device]]
        let payload = try #require(PushPayload(userInfo: info))
        #expect(await h.coordinator.route(for: payload)
            == PushTapRoute(serverKey: h.rest.endpoint.key, profile: "coder", sessionID: "s1"))
        let old = try #require(PushPayload(userInfo: ["mercury": ["v": 1, "kind": "cron", "event_id": "e", "profile": "coder"]]))
        #expect(await h.coordinator.route(for: old) == PushTapRoute(serverKey: nil, profile: "coder", sessionID: nil))
    }

    @Test func messageMapsBareDevicesError() {
        #expect(PushCoordinator.message(for: PushDevicesError.unauthorized) == "Sign in to the server again")
    }

    @Test(arguments: [0, 20, 100])
    func disableWhileEnableWaitsForTokenWins(delayMS: Int) async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        h.system.onRegister = nil
        let enabling = Task { await h.coordinator.enable(server: h.rest, profiles: ["default"]) }
        try #require(await eventually { h.system.registerCalls == 1 })
        let queued = h.observeEnqueue()
        let disabling = Task { await h.coordinator.disable(server: h.rest, profiles: ["default"]) }
        try #require(await queued.wait())
        try await Task.sleep(for: .milliseconds(delayMS))
        await h.coordinator.didRegister(deviceToken: Data(repeating: 0xab, count: 32))
        await enabling.value
        await disabling.value
        #expect(h.coordinator.enableError == nil)
        #expect(h.backend.log.contains("POST /api/plugins/mercury_push/devices?profile=default"))
        #expect(h.backend.log.contains { $0.hasPrefix("DELETE /api/plugins/mercury_push/devices/") })
        #expect(!h.coordinator.settings(for: h.rest.endpoint.key).enabled)
        #expect(h.backend.deviceIDs(profile: "default").isEmpty)
    }

    @Test(arguments: [0, 20, 100])
    func switchingProfileOffDuringEnableSyncIsRespected(delayMS: Int) async throws {
        let hold = RequestHold()
        let h = try await Self.harness(defaultPairReply: hold); defer { h.server.stop() }
        let profiles = ["default", "coder"]
        let enabling = Task { await h.coordinator.enable(server: h.rest, profiles: profiles) }
        let switching: Task<Void, Never>
        do {
            defer { hold.release() }
            try #require(await hold.reached.wait())
            let queued = h.observeEnqueue()
            switching = Task {
                await h.coordinator.setProfile("coder", enabled: false, server: h.rest, profiles: profiles)
            }
            try #require(await queued.wait())
            try await Task.sleep(for: .milliseconds(delayMS))
            try #require(h.backend.deviceIDs(profile: "coder").isEmpty)
        }
        await enabling.value
        await switching.value
        #expect(h.backend.deviceIDs(profile: "default").count == 1)
        #expect(h.backend.deviceIDs(profile: "coder").isEmpty)
        #expect(h.coordinator.profileStatus["coder"] == .off)
    }

    @Test func tokenErrorEndsTheWaitAndIsSurfaced() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        h.system.onRegister = { [weak coordinator = h.coordinator] in
            Task { coordinator?.didFailToRegister(NSError(domain: "apns", code: 1)) }
        }
        await h.coordinator.enable(server: h.rest, profiles: ["default"])
        #expect(h.coordinator.enableError?.hasPrefix("Couldn't register with Apple:") == true)
    }

    @Test func launchDoesNotRegisterWhenNoServerHasPushOn() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        h.system.status = .authorized
        await h.coordinator.applicationDidLaunch()
        #expect(h.coordinator.authorization == .authorized)
        #expect(h.system.registerCalls == 0)
        #expect(h.backend.log.isEmpty)
    }

    @Test func launchRegistersWhenAServerHasPushOn() async throws {
        let defaults = UserDefaults(suiteName: "push-\(UUID().uuidString)")!
        PushSettingsStore(defaults: defaults).save(["http://example.test:9119": ServerPushSettings(enabled: true)])
        let h = try await Self.harness(defaults: defaults); defer { h.server.stop() }
        h.system.status = .authorized
        await h.coordinator.applicationDidLaunch()
        #expect(h.system.registerCalls == 1)
    }

    @Test func launchNeverRegistersWithoutAuthorization() async throws {
        let defaults = UserDefaults(suiteName: "push-\(UUID().uuidString)")!
        PushSettingsStore(defaults: defaults).save(["http://example.test:9119": ServerPushSettings(enabled: true)])
        let h = try await Self.harness(defaults: defaults); defer { h.server.stop() }
        h.system.status = .notDetermined
        await h.coordinator.applicationDidLaunch()
        #expect(h.system.registerCalls == 0)
        #expect(h.system.requestCalls == 0)
    }

    @Test(arguments: [0, 20, 100])
    func operationsQueuedBeforeAResetWriteNoStatus(delayMS: Int) async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        h.system.onRegister = nil
        let enabling = Task { await h.coordinator.enable(server: h.rest, profiles: ["default"]) }
        try #require(await eventually { h.system.registerCalls == 1 })
        let queued = h.observeEnqueue()
        let syncing = Task { await h.coordinator.sync(server: h.rest, profiles: ["default"]) }
        try #require(await queued.wait())
        h.coordinator.resetConnection()
        try await Task.sleep(for: .milliseconds(delayMS))
        await h.coordinator.didRegister(deviceToken: Data(repeating: 0xab, count: 32))
        await enabling.value
        await syncing.value
        #expect(h.coordinator.profileStatus.isEmpty)
        #expect(h.coordinator.enableError == nil)
        // The user's choice for that server still stands.
        #expect(h.coordinator.settings(for: h.rest.endpoint.key).enabled)
    }

    @Test func syncWithNoProfilesUnpairsNothing() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        await h.coordinator.enable(server: h.rest, profiles: ["default"])
        await h.coordinator.sync(server: h.rest, profiles: [])
        #expect(h.backend.deviceIDs(profile: "default").count == 1)
    }

    @Test func refreshAuthorizationReadsWithoutPrompting() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        h.system.status = .denied
        await h.coordinator.refreshAuthorization()
        #expect(h.coordinator.authorization == .denied)
        #expect(h.system.requestCalls == 0)
        #expect(h.system.registerCalls == 0)
    }

    // MARK: Session scope

    @Test func pairingSendsTheChosenScopeAndLearnsSupport() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        #expect(!h.coordinator.supportsSessionScope)
        await h.coordinator.setSessionScope(.owned, server: h.rest)  // nothing paired yet: just saved
        await h.coordinator.enable(server: h.rest, profiles: ["default"])
        let device = try #require(h.backend.deviceIDs(profile: "default").first)
        #expect(h.backend.scope(of: device) == "owned")
        #expect(h.coordinator.supportsSessionScope)
        #expect(h.coordinator.settings(for: h.rest.endpoint.key).sessionScope == .owned)
    }

    @Test func changingTheScopeUpdatesEveryPairing() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        await h.coordinator.enable(server: h.rest, profiles: ["default", "coder"])
        await h.coordinator.setSessionScope(.owned, server: h.rest)
        for profile in ["default", "coder"] {
            let device = try #require(h.backend.deviceIDs(profile: profile).first)
            #expect(h.backend.scope(of: device) == "owned")
        }
        #expect(h.coordinator.profileStatus == ["default": .paired, "coder": .paired])
    }

    @Test func anOlderPluginReportsNoSupport() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        h.backend.supportsSessionScope = false
        await h.coordinator.enable(server: h.rest, profiles: ["default"])
        #expect(h.coordinator.profileStatus["default"] == .paired)
        #expect(!h.coordinator.supportsSessionScope)
        await h.coordinator.setSessionScope(.owned, server: h.rest)
        #expect(h.coordinator.profileStatus["default"] == .error("Update Mercury Push on the server and restart its gateway to use this"))
        // Still so after a sync: the plugin goes on sending every session.
        await h.coordinator.sync(server: h.rest, profiles: ["default"])
        #expect(h.coordinator.profileStatus["default"] == .error("Update Mercury Push on the server and restart its gateway to use this"))
    }

    @Test func pairingWithTheAwayScopeEndsUpInIt() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        await h.coordinator.setSessionScope(.ownedOrAway, server: h.rest)
        await h.coordinator.enable(server: h.rest, profiles: ["default"])
        #expect(h.backend.scope(of: try h.pairedDevice("default")) == "owned_or_away")
        #expect(h.coordinator.profileStatus["default"] == .paired)
    }

    /// The plugin refuses a pairing that names a scope it doesn't know. The phone must still be
    /// paired, say what is missing, and get the scope once the server is updated.
    @Test func aPluginWithoutTheAwayScopeStillPairs() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        h.backend.supportsAwayScope = false
        await h.coordinator.setSessionScope(.ownedOrAway, server: h.rest)
        await h.coordinator.enable(server: h.rest, profiles: ["default"])
        let device = try #require(h.backend.deviceIDs(profile: "default").first)
        #expect(h.backend.scope(of: device) == "owned")
        #expect(h.coordinator.profileStatus["default"]
            == .error("Update Mercury Push on the server and restart its gateway to use this"))
        h.backend.supportsAwayScope = true
        await h.coordinator.sync(server: h.rest, profiles: ["default"])
        #expect(h.backend.scope(of: device) == "owned_or_away")
        #expect(h.coordinator.profileStatus["default"] == .paired)
    }

    /// Pairing starts as `.owned`; losing the read that follows must not pass for the away scope.
    @Test func aFailedReadAfterPairingIsRetried() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        h.backend.failReads = true
        await h.coordinator.setSessionScope(.ownedOrAway, server: h.rest)
        await h.coordinator.enable(server: h.rest, profiles: ["default"])
        guard case .error = h.coordinator.profileStatus["default"] else {
            Issue.record("expected an error, got \(String(describing: h.coordinator.profileStatus["default"]))")
            return
        }
        h.backend.failReads = false
        await h.coordinator.sync(server: h.rest, profiles: ["default"])
        #expect(h.coordinator.profileStatus["default"] == .paired)
        #expect(h.backend.scope(of: try h.pairedDevice("default")) == "owned_or_away")
    }

    @Test func syncRetriesAFailedScopeChange() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        await h.coordinator.setSessionScope(.owned, server: h.rest)
        await h.coordinator.enable(server: h.rest, profiles: ["default"])
        let device = try #require(h.backend.deviceIDs(profile: "default").first)
        h.backend.pluginOverride = (503, "{}")
        await h.coordinator.setSessionScope(.all, server: h.rest)
        h.backend.pluginOverride = nil
        await h.coordinator.sync(server: h.rest, profiles: ["default"])
        #expect(h.backend.scope(of: device) == "all")
        #expect(h.coordinator.supportsSessionScope)
    }

    @Test func claimUsesThePairingWhenSupported() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        await h.coordinator.enable(server: h.rest, profiles: ["default", "coder"])
        await h.coordinator.claim(server: h.rest, profile: "coder", sessionID: "stored-1")
        #expect(h.backend.claims == ["stored-1": try #require(h.backend.deviceIDs(profile: "coder").first)])
    }

    @Test func claimSendsNothingWhenUnsupportedOrOff() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        // Push off for this server: no request at all.
        await h.coordinator.claim(server: h.rest, profile: "default", sessionID: "stored-1")
        #expect(h.backend.log.isEmpty)
        // An older plugin: paired, but no claim route to call.
        h.backend.supportsSessionScope = false
        await h.coordinator.enable(server: h.rest, profiles: ["default"])
        _ = try h.pairedDevice("default")
        try #require(!h.coordinator.supportsSessionScope)
        let before = h.backend.log.count
        await h.coordinator.claim(server: h.rest, profile: "default", sessionID: "stored-1")
        #expect(h.backend.log.count == before)
        // A profile that isn't paired: nothing either.
        h.backend.supportsSessionScope = true
        await h.coordinator.sync(server: h.rest, profiles: ["default"], reconnected: true)
        try #require(h.coordinator.supportsSessionScope)
        let supported = h.backend.log.count
        await h.coordinator.claim(server: h.rest, profile: "unpaired", sessionID: "stored-1")
        #expect(h.backend.log.count == supported)
    }

    @Test func aFailedClaimStaysQuiet() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        await h.coordinator.enable(server: h.rest, profiles: ["default"])
        let device = try h.pairedDevice("default")
        try #require(h.coordinator.supportsSessionScope)
        let before = h.backend.log.count
        h.backend.pluginOverride = (500, #"{"detail":"boom"}"#)
        await h.coordinator.claim(server: h.rest, profile: "default", sessionID: "stored-1")
        #expect(Array(h.backend.log.dropFirst(before)) == [
            "PUT /api/plugins/mercury_push/devices/\(device)/sessions/stored-1?profile=default"
        ])
        #expect(h.backend.claims.isEmpty)
        #expect(h.coordinator.profileStatus["default"] == .paired)
        #expect(h.coordinator.enableError == nil)
    }

    @Test func testPushTargetsThePairedDevice() async throws {
        let h = try await Self.harness(); defer { h.server.stop() }
        #expect(await h.coordinator.sendTest(server: h.rest) == "No profile on this server is paired yet.")
        #expect(h.backend.log.isEmpty)
        await h.coordinator.enable(server: h.rest, profiles: ["coder"])
        let device = try h.pairedDevice("coder")
        let before = h.backend.log.count
        #expect(await h.coordinator.sendTest(server: h.rest) == nil)
        #expect(Array(h.backend.log.dropFirst(before)) == [
            "POST /api/plugins/mercury_push/devices/\(device)/test?profile=coder"
        ])
    }
}
