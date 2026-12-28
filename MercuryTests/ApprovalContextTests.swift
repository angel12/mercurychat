import Foundation
import MercuryKit
import Testing

@Suite("Approval context")
struct ApprovalContextTests {
    private func boundary(_ scope: ApprovalBoundary.MountScope, _ paths: [String]? = nil, hostAccess: Bool = false) -> ApprovalBoundary {
        ApprovalBoundary(
            host: .toolHost, availability: .configured, mountScope: scope, mountSource: .configured,
            mountPaths: paths, hostAccess: hostAccess, networkPolicy: .off, networkSource: .configured)
    }

    @Test func theAgentsOwnMachineSaysNothing() {
        #expect(ApprovalContextCopy.runsOn(nil) == nil)
        #expect(ApprovalContextCopy.runsOn("local") == nil)
        #expect(ApprovalContextCopy.runsOn("device")?.contains("your computer") == true)
        #expect(ApprovalContextCopy.runsOn("podman") == "Runs in the agent’s podman environment")
    }

    @Test func anUnreadPathListIsNotAnEmptyOne() {
        func files(_ boundary: ApprovalBoundary) -> String? { ApprovalContextCopy.facts(boundary).first?.value }
        #expect(files(boundary(.listed)) == "Not reported")
        #expect(files(boundary(.listed, [])) == "No folders mounted")
        #expect(files(boundary(.listed, ["/a", "/b"], hostAccess: true)) == "/a, /b · host access enabled")
    }

    @Test func unknownRecipientsAndUndoAreSaid() {
        let effect = ApprovalEffect(action: .send, unreadable: ["attachments"])
        #expect(ApprovalContextCopy.facts(effect).map(\.value)
            == ["Recipients not read by Hermes", "The signed-in account (not known yet)", "attachments"])
        #expect(ApprovalContextCopy.consequence(effect) == "Hermes can’t tell whether this can be undone.")
    }

    @Test func savedRulesAreSetAsCode() {
        let why = ApprovalContextCopy.why("Rule `rm *` does not match.")
        #expect(String(why.characters) == "Rule rm * does not match.")
        #expect(why.runs.filter { $0.inlinePresentationIntent == .code }.map { String(why[$0.range].characters) } == ["rm *"])
    }

    @Test func aFileChangeReplacesItsShortenedCommand() throws {
        let card = try #require(ApprovalRequest(
            payload: ["command": "write AGENTS.md", "file_diff": ["path": "AGENTS.md", "diff": "+a"]], sessionID: "s"))
        #expect(card.fileDiff != nil)
        #expect(card.displayedCommand == nil)
    }
}
