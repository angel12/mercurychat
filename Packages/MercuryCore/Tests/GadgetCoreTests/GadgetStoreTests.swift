import Foundation
import Testing

@testable import GadgetCore

@MainActor
@Suite("gadget store")
struct GadgetStoreTests {
    @Test func roundTripsAndStartsEmpty() throws {
        let defaults = try #require(UserDefaults(suiteName: "GadgetStoreTests-\(UUID())"))
        let store = GadgetStore(defaults: defaults)
        #expect(store.load().isEmpty)
        let g = KnownGadget(peripheralID: UUID(), deviceID: "hg-1", name: "Desk")
        store.save([g])
        #expect(GadgetStore(defaults: defaults).load() == [g])
    }

    @Test func corruptDataLoadsEmpty() throws {
        let defaults = try #require(UserDefaults(suiteName: "GadgetStoreTests-\(UUID())"))
        let gadget = KnownGadget(peripheralID: UUID(), deviceID: "hg-1", name: "Desk")
        defaults.set(try JSONEncoder().encode([gadget]), forKey: "knownGadgets")
        #expect(GadgetStore(defaults: defaults).load() == [gadget])
        defaults.set(Data("nope".utf8), forKey: "knownGadgets")
        #expect(GadgetStore(defaults: defaults).load().isEmpty)
    }
}
