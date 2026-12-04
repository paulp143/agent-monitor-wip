import Darwin
import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("UserAccount")
struct UserAccountTests {
    @Test("account overrides replace HOME and SHELL from the base environment")
    func accountOverridesReplaceHomeAndShell() {
        let base = ["HOME": "/redirected/home", "SHELL": "/redirected/shell", "LANG": "en_US.UTF-8"]
        let account = UserAccount(homeDirectory: "/Users/account", loginShell: "/bin/zsh")
        let environment = ProcessEnvironment.make(
            base: base,
            searchPath: ["/usr/bin"],
            overrides: ProcessEnvironment.accountOverrides(account)
        )
        #expect(environment["HOME"] == "/Users/account")
        #expect(environment["SHELL"] == "/bin/zsh")
        #expect(environment["LANG"] == "en_US.UTF-8")
    }

    @Test("without a login shell in the account, SHELL is the fallback shell")
    func accountOverridesWithoutShell() {
        let overrides = ProcessEnvironment.accountOverrides(UserAccount(homeDirectory: "/Users/account", loginShell: nil))
        #expect(overrides == ["HOME": "/Users/account", "SHELL": LoginShellLookup.fallbackShell])
    }

    @Test("without a login shell in the account, an unvalidated SHELL from the base environment is replaced by the fallback")
    func missingAccountShellReplacesBaseShell() {
        let base = ["HOME": "/redirected/home", "SHELL": "/opt/fake-shell/unlisted", "LANG": "en_US.UTF-8"]
        let account = UserAccount(homeDirectory: "/Users/account", loginShell: nil)
        let environment = ProcessEnvironment.make(
            base: base,
            searchPath: ["/usr/bin"],
            overrides: ProcessEnvironment.accountOverrides(account)
        )
        #expect(environment["HOME"] == "/Users/account")
        #expect(environment["SHELL"] == LoginShellLookup.fallbackShell)
        #expect(environment["LANG"] == "en_US.UTF-8")
    }

    @Test("SHELL is the validated shell: an unlisted account shell gives the fallback, a listed one is kept")
    func accountShellIsValidatedAgainstAllowedShells() throws {
        let directory = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(directory) }
        let listed = directory + "/bin/bash"
        let shellsFile = directory + "/shells"
        try [listed].joined(separator: "\n").appending("\n").write(toFile: shellsFile, atomically: true, encoding: .utf8)
        let unlisted = UserAccount(homeDirectory: directory, loginShell: directory + "/evil/zsh")
        let keptShell = UserAccount(homeDirectory: directory, loginShell: listed)
        #expect(ProcessEnvironment.accountOverrides(unlisted, allowedShellsFile: shellsFile)["SHELL"] == "/bin/zsh")
        #expect(ProcessEnvironment.accountOverrides(keptShell, allowedShellsFile: shellsFile)["SHELL"] == listed)
    }

    @Test("the current account has an absolute home directory")
    func currentAccountIsAbsolute() throws {
        let account = try #require(UserAccount.current())
        #expect(account.homeDirectory.hasPrefix("/"))
    }
}
