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

    /// Flags that start an arbitrary program, which a wildcard rule would otherwise allow (S7 draft, version 2).
    @Test func draftBlocksFlagsThatStartPrograms() {
        let commands = [
            "rg --pre cat x", "rg --pre=cat x", "git grep -O vim needle", "git grep -Ovim needle",
            "git difftool -x diff a b", "git difftool --extcmd=diff a b", "tar -I zstd -xf a.tar", "tar -Izstd -xf a.tar",
            "npm exec cowsay hi", "pnpm dlx create-x", "bunx cowsay hi",
        ]
        for command in commands {
            #expect(Blocklist.draft.match(bash(command), relativePath: nil) != nil, "\(command)")
        }
        #expect(Blocklist.draft.match(bash("git grep needle"), relativePath: nil) == nil)
    }

    /// APFS is case-insensitive, so `RM` and `/BIN/RM` run rm and must block like `rm`.
    @Test func matchingIgnoresCase() {
        #expect(Blocklist.draft.match(bash("nice RM x"), relativePath: nil) != nil)
        #expect(Blocklist.draft.match(bash("/BIN/RM x"), relativePath: nil) != nil)
    }

    @Test func gitWithOptionBeforePushMatchesGitStarPush() {
        #expect(Blocklist.draft.match(bash("git -C x push"), relativePath: nil) != nil)
        #expect(Blocklist.draft.match(bash("git status"), relativePath: nil) == nil)
    }

    /// Every call to the control CLI asks, whatever the rules say (D17, R15). The executable is matched by basename.
    @Test func theSylvrExecutableIsBlocklistedByBasename() {
        #expect(Blocklist.draft.match(bash("/Applications/Sylvr.app/Contents/MacOS/Sylvr ctl list"), relativePath: nil) != nil)
        #expect(Blocklist.draft.match(bash("sylvr ctl send abc hi"), relativePath: nil) != nil)
        #expect(Blocklist.draft.match(bash("ls -la"), relativePath: nil) == nil)
    }

    @Test func draftVersionIsThree() {
        #expect(Blocklist.currentDraftVersion == 3)
        #expect(Blocklist.draft.draftVersion == 3)
    }

    // MARK: - Sensitive file names in Bash words (B1b)

    @Test("Bash words naming sensitive files match the Read name entries")
    func bashWordsNamingSensitiveFilesMatchTheReadEntries() {
        #expect(Blocklist.draft.match(bash("cat .env"), relativePath: nil)
            == BlocklistEntry(toolName: "Read", pattern: "**/.env*"))
        for command in ["cat config/.env.local", "cat ~/.ssh/id_rsa", "openssl x509 -in cert.PEM",
                        "tool --key=id_ed25519", "grep -r X 'secrets/.env'"] {
            #expect(Blocklist.draft.match(bash(command), relativePath: nil) != nil, "\(command)")
        }
    }

    @Test("Bash words without sensitive names are not matched by the path entries")
    func bashWordsWithoutSensitiveNamesAreNotMatchedByPathEntries() {
        #expect(Blocklist.draft.match(bash("cat README.md"), relativePath: nil) == nil)
        #expect(Blocklist.draft.match(bash("ls src"), relativePath: nil) == nil)
    }

    @Test("an added Read name entry applies to Bash words")
    func anAddedReadNameEntryAppliesToBashWords() {
        let list = Blocklist.draft.adding([BlocklistEntry(toolName: "Read", pattern: "**/*.key")])
        #expect(list.match(bash("cat server.key"), relativePath: nil) != nil)
    }

    @Test("a Read entry with a directory pattern does not apply to Bash words")
    func aReadEntryWithADirectoryPatternDoesNotApplyToBashWords() {
        let list = Blocklist.draft.adding([BlocklistEntry(toolName: "Read", pattern: "secrets/**")])
        #expect(list.match(bash("cat secrets/a"), relativePath: nil) == nil)
    }
}
