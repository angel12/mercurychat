import Foundation
import MercuryKit

/// Per-server Mercury Push choices. Not secret: pairing credentials live in
/// MercuryKit's Keychain store, not here.
struct ServerPushSettings: Codable, Equatable, Sendable {
    var enabled = false
    /// Profiles the user switched off (every other profile the server lists is on).
    var disabledProfiles: Set<String> = []
    /// Profile to device ID. MercuryKit drops its local record even if DELETE fails.
    var pendingRevocations: [String: String] = [:]
    var preferences = PushPreferences()
    /// Which sessions notify this device: every session, only ones it started or messaged, or those
    /// plus the others while the user is away from their computer.
    var sessionScope = PushSessionScope.all
    /// Commands and replies in notifications, encrypted for this device, with buttons to answer.
    var showsPreviews = true
    /// Running turns as Live Activities. Works without notifications too, while the app runs.
    var showsLiveActivities = true
    /// Chat titles in them. Off by default: they show on the Lock Screen.
    var liveActivityTitles = false
}

// In an extension so the memberwise initializer survives.
extension ServerPushSettings {
    // Settings saved before `sessionScope` existed must still decode (a failed decode loads as
    // empty, switching push off everywhere), so each field falls back to its default.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            enabled: try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false,
            disabledProfiles: try container.decodeIfPresent(Set<String>.self, forKey: .disabledProfiles) ?? [],
            pendingRevocations: try container.decodeIfPresent([String: String].self, forKey: .pendingRevocations) ?? [:],
            preferences: try container.decodeIfPresent(PushPreferences.self, forKey: .preferences)
                ?? PushPreferences(),
            sessionScope: try container.decodeIfPresent(PushSessionScope.self, forKey: .sessionScope) ?? .all,
            showsPreviews: try container.decodeIfPresent(Bool.self, forKey: .showsPreviews) ?? true,
            showsLiveActivities: try container.decodeIfPresent(Bool.self, forKey: .showsLiveActivities) ?? true,
            liveActivityTitles: try container.decodeIfPresent(Bool.self, forKey: .liveActivityTitles) ?? false)
    }
}

/// `UserDefaults["pushSettings"]`: JSON `[ServerEndpoint.key: ServerPushSettings]`.
@MainActor
final class PushSettingsStore {
    static let defaultsKey = "pushSettings"
    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func load() -> [String: ServerPushSettings] {
        guard let data = defaults.data(forKey: Self.defaultsKey),
            let decoded = try? JSONDecoder().decode([String: ServerPushSettings].self, from: data)
        else { return [:] }
        return decoded
    }

    func save(_ all: [String: ServerPushSettings]) {
        if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}
