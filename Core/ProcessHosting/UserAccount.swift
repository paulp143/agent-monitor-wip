import Darwin
import Foundation

/// The user account the app runs as, from the user database (`getpwuid`).
///
/// Home directory and login shell come from here and not from the environment: a GUI app's environment can be
/// changed with `launchctl setenv`, the account's entry cannot (see `ExecutableLocator.standard`).
public struct UserAccount: Sendable, Hashable {
    /// Home directory of the account (`pw_dir`), absolute.
    public var homeDirectory: String
    /// Login shell of the account (`pw_shell`); `nil` if the entry has none.
    public var loginShell: String?

    public init(homeDirectory: String, loginShell: String?) {
        self.homeDirectory = homeDirectory
        self.loginShell = loginShell
    }

    /// The account of the current real user; `nil` if the user database has no entry or no home directory.
    public static func current() -> UserAccount? {
        guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else { return nil }
        let home = String(cString: directory)
        guard !home.isEmpty else { return nil }
        let shell = entry.pointee.pw_shell.map { String(cString: $0) }
        return UserAccount(homeDirectory: home, loginShell: shell?.isEmpty == false ? shell : nil)
    }
}
