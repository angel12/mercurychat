import Foundation
import MercuryKit
import Observation
import os

/// Where a tapped notification should go. `serverKey` nil means "the connected server"
/// (an older plugin without `device_id`, or no local pairing matched).
struct PushTapRoute: Equatable, Sendable {
    var serverKey: String?
    var profile: String
    var sessionID: String?
}

enum ProfilePushStatus: Equatable {
    case off, pairing, paired
    case error(String)
}

/// Mercury Push for the app: MercuryKit's `PushPairing` plus the user's
/// per-server choices. Platform-neutral; the iOS glue feeds it APNs events.
@MainActor
@Observable
final class PushCoordinator {
    static let keychainService = "com.mercury.push"
    private static let logger = Logger(subsystem: "Mercury", category: "Push")

    /// The APNs environment this build's device tokens belong to. It follows the build's signing,
    /// not Debug vs Release: a Release build installed from Xcode is signed with
    /// `aps-environment = development` and gets sandbox tokens, which APNs production rejects
    /// (BadDeviceToken), and the relay then drops the device.
    static var currentEnvironment: PushEnvironment {
        let bundle = Bundle.main
        let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision")
            ?? bundle.bundleURL.appending(path: "Contents/embedded.provisionprofile")
        return environment(provisioningProfile: try? Data(contentsOf: url))
    }

    /// Reads the `aps-environment` entitlement from an embedded provisioning profile. No profile
    /// (App Store and TestFlight installs) or an unreadable one means production.
    nonisolated static func environment(provisioningProfile data: Data?) -> PushEnvironment {
        guard let data,
            let start = data.range(of: Data("<?xml".utf8)),
            let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
            let plist = try? PropertyListSerialization.propertyList(
                from: data[start.lowerBound..<end.upperBound], format: nil) as? [String: Any],
            let entitlements = plist["Entitlements"] as? [String: Any]
        else { return .production }
        let value = entitlements["aps-environment"] ?? entitlements["com.apple.developer.aps-environment"]
        return value as? String == "development" ? .sandbox : .production
    }

    private let pairing: PushPairing
    private let system: any PushSystem
    private let settingsStore: PushSettingsStore
    private let tokenTimeout: Duration
    /// Nil where notifications have no previews (macOS and visionOS).
    private let previewKeys: PushPreviewKeyStore?

    private(set) var settings: [String: ServerPushSettings]
    private(set) var authorization: PushAuthorization = .notDetermined
    private(set) var hasToken = false
    private(set) var enableError: String?
    private(set) var tokenError: String?
    /// The connected server's profiles.
    private(set) var profileStatus: [String: ProfilePushStatus] = [:]
    /// Profiles whose pairing was confirmed with the server on this connection.
    private var confirmedThisConnection: Set<String> = []
    /// The connected server's paired profiles whose plugin supports session scopes
    /// (mercury-push 0.2.0+), learned from the device the server reports.
    private(set) var scopeSupportedProfiles: Set<String> = []
    /// The connected server's paired profiles whose plugin can encrypt previews (mercury-push 0.3.0+).
    private(set) var previewSupportedProfiles: Set<String> = []
    /// The connected server's paired profiles whose plugin can update Live Activities (mercury-push 0.4.0+).
    private(set) var liveActivityProfiles: Set<String> = []
    /// Whether the connected server can limit notifications to this device's sessions.
    var supportsSessionScope: Bool { !scopeSupportedProfiles.isEmpty }
    /// Bumped by `resetConnection()`; work started under an older value must not write status.
    private var generation = 0
    /// The most recent queued mutating operation; the next one waits for it (FIFO).
    private var tail: Task<Void, Never>?
    @ObservationIgnored var onOperationEnqueued: (@MainActor () -> Void)?
    /// Called when a relay re-registration dropped every pairing, so the app re-syncs.
    var onReregistered: (@MainActor () -> Void)?

    init(pairing: PushPairing, system: any PushSystem, settingsStore: PushSettingsStore,
         previewKeys: PushPreviewKeyStore? = nil, tokenTimeout: Duration = .seconds(15)) {
        self.pairing = pairing
        self.previewKeys = previewKeys
        self.system = system
        self.settingsStore = settingsStore
        self.tokenTimeout = tokenTimeout
        self.settings = settingsStore.load()
    }

    static func live(system: any PushSystem) -> PushCoordinator {
        PushCoordinator(
            pairing: PushPairing(
                store: PushPairingStore(service: keychainService),
                bundleID: Bundle.main.bundleIdentifier ?? "com.spencermcguire.mercurychat",
                environment: currentEnvironment),
            system: system, settingsStore: PushSettingsStore(defaults: .standard),
            previewKeys: livePreviewKeys)
    }

    private static var livePreviewKeys: PushPreviewKeyStore? {
        #if os(iOS)
            PushPreviewKeys.store()
        #else
            nil
        #endif
    }

    func settings(for serverKey: String) -> ServerPushSettings {
        settings[serverKey] ?? ServerPushSettings()
    }

    /// Runs `operation` after every previously queued operation has finished.
    private func serialized(_ operation: @escaping @MainActor () async -> Void) async {
        let previous = tail
        let task = Task { @MainActor in
            await previous?.value
            await operation()
        }
        tail = task
        onOperationEnqueued?()
        await task.value
    }

    private func update(_ serverKey: String, _ body: (inout ServerPushSettings) -> Void) {
        var value = settings(for: serverKey)
        body(&value)
        settings[serverKey] = value
        settingsStore.save(settings)
    }

    // MARK: APNs events

    /// On launch: re-register only when already authorized (never prompts) and some
    /// server has push on — otherwise the token would reach the relay for nothing.
    /// `enable` registers on demand.
    func applicationDidLaunch() async {
        authorization = await system.authorizationStatus()
        if authorization == .authorized, settings.values.contains(where: \.enabled) {
            system.registerForRemoteNotifications()
        }
    }

    /// Reads the current permission without prompting (the settings sheet calls this on appear).
    func refreshAuthorization() async {
        authorization = await system.authorizationStatus()
    }

    func didRegister(deviceToken: Data) async {
        let before = await pairing.pairings().count
        do {
            try await pairing.updateDeviceToken(PushPairing.hexToken(deviceToken))
        } catch {
            tokenError = Self.message(for: error)
            return
        }
        tokenError = nil
        hasToken = true
        if before > 0, await pairing.pairings().isEmpty { onReregistered?() }
    }

    func didFailToRegister(_ error: Error) {
        tokenError = "Couldn't register with Apple: \(error.localizedDescription)"
    }

    func openSystemSettings() {
        system.openSystemSettings()
    }

    // MARK: User actions (connected server)

    // Each public wrapper captures `generation` when the operation is queued, so one
    // queued for a server the user has since left writes no status when it runs.

    func enable(server: HermesRESTClient, profiles: [String]) async {
        let gen = generation
        await serialized { await self.performEnable(server: server, profiles: profiles, gen: gen) }
    }

    private func performEnable(server: HermesRESTClient, profiles: [String], gen: Int) async {
        setEnableError(nil, gen)
        let granted: Bool
        switch await system.authorizationStatus() {
        case .authorized: granted = true
        case .denied: granted = false
        case .notDetermined: granted = await system.requestAuthorization()
        }
        authorization = granted ? .authorized : .denied
        guard granted else {
            setEnableError(Self.deniedMessage, gen)
            return
        }
        if !hasToken {
            tokenError = nil
            system.registerForRemoteNotifications()
            let deadline = ContinuousClock.now.advanced(by: tokenTimeout)
            while !hasToken, tokenError == nil, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard hasToken else {
                setEnableError(tokenError ?? "Couldn't register with Apple. Try again.", gen)
                return
            }
        }
        update(server.endpoint.key) { $0.enabled = true }
        await performSync(server: server, profiles: profiles, gen: gen)
    }

    static let deniedMessage = "Notifications are turned off for Mercury Chat in Settings."

    private func setEnableError(_ message: String?, _ gen: Int) {
        if gen == generation { enableError = message }
    }

    func disable(server: HermesRESTClient, profiles: [String]) async {
        let gen = generation
        await serialized {
            // Persist the switch and outstanding devices together. A relaunch
            // between saves would otherwise skip a disabled server entirely.
            let key = server.endpoint.key
            let records = await self.pairing.pairings().filter { $0.server == key }
            self.update(key) { choice in
                choice.enabled = false
                for record in records { choice.pendingRevocations[record.profile] = record.deviceID }
            }
            await self.performSync(server: server, profiles: profiles, gen: gen)
        }
    }

    /// Journal every device before the first DELETE. A local-only unpair removes
    /// the Keychain record, so subsequent attempts must address that device directly.
    private func revokeDevices(
        server: HermesRESTClient, records: [PushPairingRecord], profiles: [String], gen: Int
    ) async {
        let key = server.endpoint.key
        let choice = settings(for: key)
        var pending = choice.pendingRevocations
        for record in records where !choice.enabled || choice.disabledProfiles.contains(record.profile)
            || (!profiles.isEmpty && !profiles.contains(record.profile)) {
            pending[record.profile] = record.deviceID
        }
        guard !pending.isEmpty else { return }
        update(key) { $0.pendingRevocations = pending }
        for (profile, deviceID) in pending {
            if gen == generation {
                confirmedThisConnection.remove(profile)
                scopeSupportedProfiles.remove(profile)
                previewSupportedProfiles.remove(profile)
                liveActivityProfiles.remove(profile)
            }
            do {
                if records.contains(where: { $0.profile == profile && $0.deviceID == deviceID }) {
                    let result = try await pairing.unpair(server: server, profile: profile)
                    if result == .unpairedLocallyOnly { continue }
                    if result == .wasNotPaired {
                        try await server.unpairPushDevice(profile: profile, deviceID: deviceID)
                    }
                } else {
                    try await server.unpairPushDevice(profile: profile, deviceID: deviceID)
                }
            } catch PushDevicesError.deviceNotFound, PushDevicesError.profileNotFound {
                // A previous DELETE may have succeeded before its response was lost.
            } catch {
                continue
            }
            update(key) { $0.pendingRevocations[profile] = nil }
            setStatus(profile, .off, gen)
        }
    }

    func setProfile(_ profile: String, enabled: Bool, server: HermesRESTClient, profiles: [String]) async {
        let gen = generation
        await serialized {
            self.update(server.endpoint.key) {
                if enabled { $0.disabledProfiles.remove(profile) } else { $0.disabledProfiles.insert(profile) }
            }
            await self.performSync(server: server, profiles: profiles, gen: gen)
        }
    }

    func setPreferences(_ preferences: PushPreferences, server: HermesRESTClient) async {
        await patchPairings(server: server, updateSettings: { $0.preferences = preferences }) { profile, deviceID in
            _ = try await server.updatePushPreferences(
                profile: profile, deviceID: deviceID, preferences)
        }
    }

    func setSessionScope(_ scope: PushSessionScope, server: HermesRESTClient) async {
        await patchPairings(server: server, updateSettings: { $0.sessionScope = scope }) { profile, deviceID in
            _ = try await server.updatePushSessionScope(profile: profile, deviceID: deviceID, scope)
        }
    }

    /// Previews on or off for every paired profile on this server.
    func setShowsPreviews(_ on: Bool, server: HermesRESTClient, profiles: [String]) async {
        let gen = generation
        await serialized {
            self.update(server.endpoint.key) { $0.showsPreviews = on }
            if !on {
                // Now, not once the server agrees: without its key this device shows no preview.
                for record in await self.pairing.pairings() where record.server == server.endpoint.key {
                    try? self.previewKeys?.set(nil, forDeviceID: record.deviceID)
                }
            }
            // Each device is read again, so its key follows the new choice.
            if gen == self.generation { self.confirmedThisConnection.removeAll() }
            await self.performSync(server: server, profiles: profiles, gen: gen)
        }
    }

    private func patchPairings(
        server: HermesRESTClient, updateSettings: @escaping (inout ServerPushSettings) -> Void,
        patch: @escaping @MainActor (String, String) async throws -> Void
    ) async {
        let gen = generation
        await serialized {
            let key = server.endpoint.key
            self.update(key, updateSettings)
            for record in await self.pairing.pairings() where record.server == key {
                do {
                    try await patch(record.profile, record.deviceID)
                } catch {
                    // A confirmed pairing would otherwise bypass the next sync.
                    guard gen == self.generation else { continue }
                    self.confirmedThisConnection.remove(record.profile)
                    self.setStatus(record.profile, .error(Self.message(for: error)), gen)
                }
            }
        }
    }

    /// This device started `sessionID` or sent a message in it: make it the session's owner, so a
    /// device set to "only this device's sessions" is notified about it. Sent whatever this
    /// device's own scope is (using a session here takes it over from another device). Best
    /// effort: only when the plugin supports it, and a failure is logged, never shown.
    /// Not queued behind pairing work, so a send is never held up.
    func claim(server: HermesRESTClient, profile: String, sessionID: String) async {
        guard settings(for: server.endpoint.key).enabled, scopeSupportedProfiles.contains(profile) else { return }
        do {
            try await pairing.claimSession(server: server, profile: profile, sessionID: sessionID)
        } catch {
            Self.logger.info("Push session claim failed: \(Self.message(for: error), privacy: .public)")
        }
    }

    /// Sends a test notification through the first paired profile. Returns an error message, or nil.
    func sendTest(server: HermesRESTClient) async -> String? {
        guard let record = await pairing.pairings().first(where: { $0.server == server.endpoint.key }) else {
            return "No profile on this server is paired yet."
        }
        do {
            _ = try await server.sendTestPush(profile: record.profile, deviceID: record.deviceID)
            return nil
        } catch {
            return Self.message(for: error)
        }
    }

    /// Bring the connected server's pairings in line with the user's choices.
    func sync(server: HermesRESTClient, profiles: [String], reconnected: Bool = false) async {
        let gen = generation
        await serialized {
            if reconnected, gen == self.generation { self.confirmedThisConnection.removeAll() }
            await self.performSync(server: server, profiles: profiles, gen: gen)
        }
    }

    private func performSync(server: HermesRESTClient, profiles: [String], gen: Int) async {
        let key = server.endpoint.key
        let before = await pairing.pairings().filter { $0.server == key }
        await revokeDevices(server: server, records: before, profiles: profiles, gen: gen)
        let choice = settings(for: key)
        let records = await pairing.pairings().filter { $0.server == key }
        for profile in profiles {
            if choice.pendingRevocations[profile] != nil {
                setStatus(profile, .error("Removal pending. Notifications may still arrive."), gen)
                continue
            }
            guard choice.enabled, !choice.disabledProfiles.contains(profile) else {
                setStatus(profile, .off, gen)
                continue
            }
            do {
                if records.contains(where: { $0.profile == profile }) {
                    if confirmedThisConnection.contains(profile) {
                        setStatus(profile, .paired, gen)
                        continue
                    }
                    switch try await pairing.syncPairing(server: server, profile: profile) {
                    case .paired(let device):
                        noteLiveActivities(device, profile: profile, gen: gen)
                        // A failed PATCH must not prevent the other setting from converging.
                        var scopeError: Error?
                        do {
                            try await reconcileScope(device, profile: profile, server: server, scope: choice.sessionScope, gen: gen)
                        } catch {
                            scopeError = error
                        }
                        if device.preferences != choice.preferences {
                            _ = try await server.updatePushPreferences(
                                profile: profile, deviceID: device.deviceID, choice.preferences)
                        }
                        try await reconcilePreviews(device, profile: profile, server: server, on: choice.showsPreviews, gen: gen)
                        if let scopeError { throw scopeError }
                        setStatus(profile, .paired, gen)
                        confirm(profile, gen)
                    case .notPaired:
                        try await pairProfile(profile, server: server, choice: choice, gen: gen)
                    }
                } else {
                    try await pairProfile(profile, server: server, choice: choice, gen: gen)
                }
            } catch {
                setStatus(profile, .error(Self.message(for: error)), gen)
            }
        }
        // Keys of devices that were unpaired or replaced. Best effort: a leftover key opens nothing new.
        let paired = await pairing.pairings().map(\.deviceID)
        try? previewKeys?.removeAll(except: paired)
    }

    private func setStatus(_ profile: String, _ status: ProfilePushStatus, _ gen: Int) {
        if gen == generation { profileStatus[profile] = status }
    }

    private func confirm(_ profile: String, _ gen: Int) {
        if gen == generation { confirmedThisConnection.insert(profile) }
    }

    private func pairProfile(
        _ profile: String, server: HermesRESTClient, choice: ServerPushSettings, gen: Int
    ) async throws {
        setStatus(profile, .pairing, gen)
        // A plugin from before `.ownedOrAway` refuses the whole pairing over it. Pair as `.owned`,
        // so its sessions notify in any case; `reconcileScope` then asks for the user's choice.
        _ = try await pairing.pair(
            server: server, profile: profile, deviceName: system.deviceName, preferences: choice.preferences,
            sessionScope: choice.sessionScope == .ownedOrAway ? .owned : choice.sessionScope)
        // `pair` can't tell whether this plugin supports session scopes (an older one ignores the
        // scope); one read of the device can. If either step fails the device may not have the
        // scope the settings show: that shows as an error, and the next sync retries.
        guard case .paired(let device) = try await pairing.syncPairing(server: server, profile: profile)
        else { throw PushDevicesError.deviceNotFound }
        noteLiveActivities(device, profile: profile, gen: gen)
        try await reconcileScope(device, profile: profile, server: server, scope: choice.sessionScope, gen: gen)
        try await reconcilePreviews(device, profile: profile, server: server, on: choice.showsPreviews, gen: gen)
        setStatus(profile, .paired, gen)
        confirm(profile, gen)
    }

    /// Records whether `device`'s plugin supports session scopes and, when it does, puts the
    /// device's scope back to the user's choice if it drifted (another client changed it).
    private func reconcileScope(
        _ device: PushDevice, profile: String, server: HermesRESTClient, scope: PushSessionScope, gen: Int
    ) async throws {
        guard let current = device.sessionScope else {
            if gen == generation { scopeSupportedProfiles.remove(profile) }
            // This plugin sends every session, whatever it was asked for.
            if scope != .all { throw PushDevicesError.featureUnsupported }
            return
        }
        if gen == generation { scopeSupportedProfiles.insert(profile) }
        if current != scope {
            _ = try await server.updatePushSessionScope(profile: profile, deviceID: device.deviceID, scope)
        }
    }

    /// Gives the plugin this device's preview key, or takes it back, when that differs from the user's
    /// choice. Without a usable Keychain, notifications stay generic; that isn't a pairing error.
    private func reconcilePreviews(
        _ device: PushDevice, profile: String, server: HermesRESTClient, on: Bool, gen: Int
    ) async throws {
        guard let previewKeys, device.previews != .unsupported else {
            if gen == generation { previewSupportedProfiles.remove(profile) }
            return
        }
        if gen == generation { previewSupportedProfiles.insert(profile) }
        guard on else {
            if device.previews != .off {
                _ = try await server.updatePushPreviewKey(profile: profile, deviceID: device.deviceID, nil)
            }
            try? previewKeys.set(nil, forDeviceID: device.deviceID)
            return
        }
        let key: PushPreviewKey
        do {
            let saved = try previewKeys.key(forDeviceID: device.deviceID)
            if let saved, device.previews == .on(keyID: saved.id) { return }
            key = saved ?? PushPreviewKey()
            // Saved first: a notification can arrive as soon as the plugin has the key.
            if saved == nil { try previewKeys.set(key, forDeviceID: device.deviceID) }
        } catch {
            Self.logger.error("Push preview key unavailable: \(error.localizedDescription, privacy: .public)")
            return
        }
        _ = try await server.updatePushPreviewKey(profile: profile, deviceID: device.deviceID, key)
    }

    /// A new connection (or server): statuses and per-connection confirmations start over.
    func resetConnection() {
        generation += 1
        profileStatus = [:]
        confirmedThisConnection = []
        scopeSupportedProfiles = []
        previewSupportedProfiles = []
        liveActivityProfiles = []
        enableError = nil
    }

    // MARK: Live Activities

    private func noteLiveActivities(_ device: PushDevice, profile: String, gen: Int) {
        guard gen == generation else { return }
        if device.supportsLiveActivities {
            liveActivityProfiles.insert(profile)
        } else {
            liveActivityProfiles.remove(profile)
        }
    }

    func setLiveActivities(_ on: Bool, serverKey: String) {
        update(serverKey) { $0.showsLiveActivities = on }
    }

    func setLiveActivityTitles(_ on: Bool, serverKey: String) {
        update(serverKey) { $0.liveActivityTitles = on }
    }

    /// The device id Hermes knows this device by, for one of its profiles.
    func deviceID(server: String, profile: String) async -> String? {
        await pairing.pairings().first { $0.server == server && $0.profile == profile }?.deviceID
    }

    // MARK: Taps

    func route(for payload: PushPayload) async -> PushTapRoute {
        var serverKey: String?
        if let deviceID = payload.deviceID {
            serverKey = await pairing.pairing(forDeviceID: deviceID)?.server
        }
        var sessionID: String?
        if case .session(let id, _) = payload.route { sessionID = id }
        return PushTapRoute(serverKey: serverKey, profile: payload.profile, sessionID: sessionID)
    }

    /// The decrypted preview of a notification and the pairing it came through; nil when this device
    /// can no longer read it.
    func preview(for payload: PushPayload) async -> (PushPreview, PushPairingRecord)? {
        guard let deviceID = payload.deviceID, let record = await pairing.pairing(forDeviceID: deviceID),
            let key = try? previewKeys?.key(forDeviceID: deviceID), let preview = try? payload.preview(using: key)
        else { return nil }
        return (preview, record)
    }

    /// A reply from a notification makes this device the session's owner, as a message in the app does.
    func claimAnswered(server: HermesRESTClient, record: PushPairingRecord, sessionID: String) async {
        do {
            try await server.claimPushSession(
                profile: record.profile, deviceID: record.deviceID, sessionID: sessionID)
        } catch {
            Self.logger.info("Push session claim failed: \(Self.message(for: error), privacy: .public)")
        }
    }

    // MARK: Copy

    static func message(for error: Error) -> String {
        var error = error
        if case .devices(let inner)? = error as? PushPairingError { error = inner }
        switch error as? PushDevicesError {
        case .pluginNotEnabled(let profile)?:
            return "Enable Mercury Push for profile \(profile) on the server: hermes -p \(profile) plugins enable mercury_push"
        case .pluginUnavailable?:
            return "Mercury Push isn't installed on this server"
        case .relayURLInvalid?:
            return "The server's Mercury Push relay setting is invalid"
        case .featureUnsupported?:
            return "Update Mercury Push on the server and restart its gateway to use this"
        case .unauthorized?:
            return "Sign in to the server again"
        default:
            break
        }
        switch error as? PushPairingError {
        case .storageUnavailable?:
            return "Unlock your device and try again"
        case .relay(.rateLimited)?:
            return "Too many requests. Try again later"
        default:
            return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}
