import ChatCore
import Testing

@Suite("Authority commands")
struct AuthorityCommandsTests {
    @Test func undoTakesACount() {
        #expect(AuthorityCommands.undoCount("") == 1)
        #expect(AuthorityCommands.undoCount("3") == 3)
        for bad in ["0", "-1", "all", "1 2", "1.5", "99999999999999999999"] {
            #expect(AuthorityCommands.undoCount(bad) == nil)
        }
    }

    @Test func queueSubcommandsAreNotMessages() {
        for own in ["", "list", "Clear", "rm 2", "move 1 3", "edit 2 new text"] {
            #expect(AuthorityCommands.managesQueue(own), "\(own)")
        }
        for message in ["list the files", "clear the cache", "rm the build folder", "edit the readme", "hello"] {
            #expect(!AuthorityCommands.managesQueue(message), "\(message)")
        }
    }
}
