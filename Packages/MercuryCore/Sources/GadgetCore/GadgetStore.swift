import Foundation

public struct KnownGadget: Codable, Equatable, Sendable, Identifiable {
    public var peripheralID: UUID
    public var deviceID: String
    public var name: String
    public var id: UUID { peripheralID }

    public init(peripheralID: UUID, deviceID: String, name: String) {
        self.peripheralID = peripheralID
        self.deviceID = deviceID
        self.name = name
    }
}

/// Gadgets this phone has paired. The bond itself lives in iOS; nothing secret here.
@MainActor
public final class GadgetStore {
    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults = .standard, key: String = "knownGadgets") {
        self.defaults = defaults
        self.key = key
    }

    public func load() -> [KnownGadget] {
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([KnownGadget].self, from: data)) ?? []
    }

    public func save(_ gadgets: [KnownGadget]) {
        if let data = try? JSONEncoder().encode(gadgets) { defaults.set(data, forKey: key) }
    }
}
