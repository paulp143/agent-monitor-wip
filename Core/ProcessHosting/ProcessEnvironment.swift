import Foundation

/// Builds the environment for agent processes from an allowlist.
///
/// A GUI app does not inherit the shell's PATH. PATH is therefore never copied
/// but always built from `searchPath`.
public enum ProcessEnvironment {
    /// Variables copied from the app's environment (PATH excluded), only when they are set.
    /// Proxy variables and `NODE_EXTRA_CA_CERTS` are included so agents work behind a corporate proxy
    /// (user decision 2026-12-04); proxy URLs may carry credentials and only go to agents the app starts.
    /// Note: they only reach the agents if the app itself has them, e.g. when it was started from a shell or they were set via `launchctl setenv`.
    /// An app started from Finder or the Dock gets launchd's environment, which usually has no proxy variables.
    public static let defaultAllowedKeys: Set<String> = [
        "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR",
        "LANG", "LC_ALL", "LC_CTYPE", "SSH_AUTH_SOCK",
        "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "ALL_PROXY",
        "https_proxy", "http_proxy", "no_proxy", "all_proxy",
        "NODE_EXTRA_CA_CERTS",
    ]

    /// Common CLI install locations, in lookup order.
    public static func defaultSearchPath(home: String) -> [String] {
        [
            home + "/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ]
    }

    /// `HOME` and, if the account has one, `SHELL` from the user database. Meant as `overrides` of `make`, so
    /// the values win over the base environment and cannot be redirected with `launchctl setenv`.
    /// `SHELL` is the shell that `LoginShellLookup` actually runs (`effectiveShell`): the account's shell only if
    /// it is listed in `allowedShellsFile`, otherwise the fallback shell. Without an account shell, `SHELL` is the
    /// fallback shell too, so an unvalidated `SHELL` from the base environment never reaches the child.
    public static func accountOverrides(_ account: UserAccount, allowedShellsFile: String = "/etc/shells") -> [String: String] {
        let shell = account.loginShell.map { LoginShellLookup.resolvedShell($0, allowedShellsFile: allowedShellsFile) }
        return [
            "HOME": account.homeDirectory,
            "SHELL": shell ?? LoginShellLookup.fallbackShell,
        ]
    }

    /// Builds the child's environment.
    /// - Parameters:
    ///   - base: Source of copied values, normally the app's environment.
    ///   - allowedKeys: Only these keys are copied from `base`. `PATH` is always ignored.
    ///   - searchPath: Directories for PATH; duplicates and empty entries are dropped.
    ///   - overrides: Applied last and wins, including over PATH.
    public static func make(
        base: [String: String] = ProcessInfo.processInfo.environment,
        allowedKeys: Set<String> = defaultAllowedKeys,
        searchPath: [String],
        overrides: [String: String] = [:]
    ) -> [String: String] {
        var result = base.filter { allowedKeys.contains($0.key) && $0.key != "PATH" }
        var seen = Set<String>()
        let path = searchPath.filter { !$0.isEmpty && seen.insert($0).inserted }
        result["PATH"] = path.joined(separator: ":")
        result.merge(overrides) { _, override in override }
        return result
    }
}
