import Testing
@testable import ChatCore

@Suite("ApprovalDiffLine")
struct ApprovalDiffLineTests {
    @Test func headerLookalikesAreStillChanges() {
        let lines = ApprovalDiffLine.lines(of: "@@ -1,3 +1,3 @@\n--- ask first\n+++ never ask\n same\n")
        #expect(lines.map(\.kind) == [.hunk, .removed, .added, .context, .context])
        #expect(lines[1].text == "--- ask first")
        #expect(lines[1].accessibilityText == "Removed: -- ask first")
    }
}
