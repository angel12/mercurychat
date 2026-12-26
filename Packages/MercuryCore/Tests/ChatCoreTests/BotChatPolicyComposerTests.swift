import MercuryKit
import Testing

@testable import ChatCore

/// Canonical Bot Chat routes session resets to compression in the composer.
@Suite("BotChatPolicy composer")
struct BotChatPolicyComposerTests {
    @Test func compactCommandsAreIntercepted() {
        #expect(BotChatPolicy.isCompactCommand("/new"))
        #expect(BotChatPolicy.isCompactCommand("/reset"))
        #expect(BotChatPolicy.isCompactCommand("/compact"))
        #expect(BotChatPolicy.isCompactCommand("  /new fresh start  "))
        #expect(BotChatPolicy.isCompactCommand("/NEW"))
    }

    @Test func everythingElsePassesThrough() {
        #expect(!BotChatPolicy.isCompactCommand("/newer things"))
        #expect(!BotChatPolicy.isCompactCommand("tell me about /new"))
        #expect(!BotChatPolicy.isCompactCommand("hello"))
        #expect(!BotChatPolicy.isCompactCommand(""))
    }
}
