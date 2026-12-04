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

    @Test("without a login shell in the account, SHELL is not overridden")
    func accountOverridesWithoutShell() {
        let overrides = ProcessEnvironment.accountOverrides(UserAccount(homeDirectory: "/Users/account", loginShell: nil))
        #expect(overrides == ["HOME": "/Users/account"])
    }

    @Test("the current account has an absolute home directory")
    func currentAccountIsAbsolute() throws {
        let account = try #require(UserAccount.current())
        #expect(account.homeDirectory.hasPrefix("/"))
    }
}
