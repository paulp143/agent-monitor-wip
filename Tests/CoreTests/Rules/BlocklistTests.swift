import Testing
@testable import AgentMonitorCore

@Suite struct BlocklistTests {
    private func bash(_ command: String) -> PermissionRequest {
        PermissionRequest(id: "req-1", toolName: "Bash", input: .object(["command": .string(command)]))
    }

    @Test func aBashEntryMatchesAtAnyWordStart() {
        #expect(Blocklist.draft.match(bash("nice rm x"), relativePath: nil) != nil)
        #expect(Blocklist.draft.match(bash("time sudo ls"), relativePath: nil) != nil)
        #expect(Blocklist.draft.match(bash("ls -la"), relativePath: nil) == nil)
    }

    @Test func slashBinRmMatchesRm() {
        #expect(Blocklist.draft.match(bash("/bin/rm -rf build"), relativePath: nil) != nil)
    }

    @Test func aQuotedRmMatchesRm() {
        #expect(Blocklist.draft.match(bash("'rm' x"), relativePath: nil) != nil)
        #expect(Blocklist.draft.match(bash("\"rm\" x"), relativePath: nil) != nil)
    }

    @Test func niceSlashBinRmMatchesRm() {
        #expect(Blocklist.draft.match(bash("nice /bin/rm x"), relativePath: nil) != nil)
    }

    @Test func gitWithOptionBeforePushMatchesGitStarPush() {
        #expect(Blocklist.draft.match(bash("git -C x push"), relativePath: nil) != nil)
        #expect(Blocklist.draft.match(bash("git status"), relativePath: nil) == nil)
    }
}
