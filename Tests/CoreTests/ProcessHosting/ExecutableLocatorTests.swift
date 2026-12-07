import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("ExecutableLocator", .timeLimit(.minutes(1)))
struct ExecutableLocatorTests {
    typealias Support = ProcessTestSupport

    private func makeExecutable(_ directory: String, _ name: String, script: String = "#!/bin/sh\nexit 0\n") throws -> String {
        let path = (directory as NSString).appendingPathComponent(name)
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    /// Allowed-shells file (like `/etc/shells`) in `directory` that lists exactly `shells`.
    private func makeShellsFile(_ directory: String, _ shells: [String]) throws -> String {
        let path = directory + "/shells"
        try (["# test shells"] + shells).joined(separator: "\n").appending("\n").write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    @Test("Configured path wins")
    func configuredPathWins() async throws {
        let directory = try Support.makeTemporaryDirectory()
        defer { Support.removeDirectory(directory) }
        let configured = try makeExecutable(directory, "claude")
        let locator = ExecutableLocator(searchDirectories: ["/usr/bin"], loginShell: nil)
        let location = try await locator.locate("claude", configuredPath: configured)
        #expect(location == ExecutableLocation(path: configured, source: .configured))
    }

    @Test("Invalid configured path is an error, no silent fallback")
    func invalidConfiguredPathFails() async throws {
        let locator = ExecutableLocator(searchDirectories: ["/bin"], loginShell: nil)
        await #expect(throws: ExecutableLocatorError.configuredPathNotExecutable("/etc/hosts")) {
            try await locator.locate("sh", configuredPath: "/etc/hosts")
        }
        await #expect(throws: ExecutableLocatorError.configuredPathNotExecutable("bin/sh")) {
            try await locator.locate("sh", configuredPath: "bin/sh")
        }
        // Swift truncates at NUL when bridging to C; "/bin/sh\0x" must not resolve to /bin/sh.
        await #expect(throws: ExecutableLocatorError.configuredPathNotExecutable("/bin/sh\0x")) {
            try await locator.locate("sh", configuredPath: "/bin/sh\0x")
        }
    }

    @Test("Searches directories in order, non-executable files do not count")
    func searchesDirectoriesInOrder() async throws {
        let first = try Support.makeTemporaryDirectory()
        let second = try Support.makeTemporaryDirectory()
        defer {
            Support.removeDirectory(first)
            Support.removeDirectory(second)
        }
        try "not a program".write(toFile: first + "/agy", atomically: true, encoding: .utf8)
        let expected = try makeExecutable(second, "agy")
        let locator = ExecutableLocator(searchDirectories: [first, "relative", second], loginShell: nil)
        #expect(try await locator.locate("agy") == ExecutableLocation(path: expected, source: .searchDirectory))
    }

    @Test("Login-shell fallback runs `<shell> -l -c 'command -v -- \"$1\"'` and returns the found path")
    func loginShellFallback() async throws {
        let directory = try Support.makeTemporaryDirectory()
        defer { Support.removeDirectory(directory) }
        let bin = directory + "/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: false)
        let name = "amw-fake-\(UUID().uuidString.prefix(8))"
        let expected = try makeExecutable(bin, name)
        // Fake login shell named `sh` (a supported shell name). It records its arguments and runs the script
        // without `-l`, so no profile file of the machine or the user is read: hermetic on CI.
        let shell = try makeExecutable(directory, "sh", script: """
            #!/bin/sh
            printf '%s\\n' "$@" > "\(directory)/args.txt"
            [ "$1" = "-l" ] && [ "$2" = "-c" ] || exit 64
            shift 2
            exec /bin/sh -c "$@"
            """)
        let lookup = LoginShellLookup(
            shellPath: shell, environment: ["HOME": directory, "PATH": bin + ":/usr/bin:/bin"], workingDirectory: directory,
            allowedShellsFile: try makeShellsFile(directory, [shell]))
        let locator = ExecutableLocator(searchDirectories: [], loginShell: lookup)
        #expect(try await locator.locate(name) == ExecutableLocation(path: expected, source: .loginShell))
        let arguments = try String(contentsOfFile: directory + "/args.txt", encoding: .utf8)
        #expect(arguments == ["-l", "-c", "command -v -- \"$1\"", "agent-monitor-whip-lookup", name].map { $0 + "\n" }.joined())
    }

    @Test("Hanging login shell: time limit applies, result is notFound")
    func loginShellTimeout() async throws {
        let directory = try Support.makeTemporaryDirectory()
        defer { Support.removeDirectory(directory) }
        let shell = try makeExecutable(directory, "sh", script: "#!/bin/sh\ntrap '' INT\nsleep 30\n")
        let timeout = Duration.milliseconds(300)
        let lookup = LoginShellLookup(
            shellPath: shell, timeout: timeout, environment: Support.environment, workingDirectory: directory,
            allowedShellsFile: try makeShellsFile(directory, [shell]))
        let locator = ExecutableLocator(searchDirectories: [], loginShell: lookup)
        let start = ContinuousClock.now
        await #expect(throws: ExecutableLocatorError.notFound("claude")) {
            try await locator.locate("claude")
        }
        // The shell would run for 30 s if the timeout were ignored. The call does not return at the timeout itself:
        // the stop chain (INT and TERM graces, output drain) follows it, and on a loaded runner that took several
        // seconds. So the bound is the configured timeout plus a margin that does not depend on machine speed.
        #expect(ContinuousClock.now - start < timeout + .seconds(10))
    }

    @Test("Only a listed shell with a supported name is run, anything else falls back to /bin/zsh")
    func resolvesOnlyListedSupportedShells() throws {
        let directory = try Support.makeTemporaryDirectory()
        defer { Support.removeDirectory(directory) }
        let listed = directory + "/bin/zsh"
        let shells = try makeShellsFile(directory, [listed, directory + "/bin/fish"])
        #expect(LoginShellLookup.resolvedShell(listed, allowedShellsFile: shells) == listed)
        #expect(LoginShellLookup.resolvedShell(directory + "/other/zsh", allowedShellsFile: shells) == "/bin/zsh")
        #expect(LoginShellLookup.resolvedShell(directory + "/bin/fish", allowedShellsFile: shells) == "/bin/zsh")
        #expect(LoginShellLookup.resolvedShell("zsh", allowedShellsFile: shells) == "/bin/zsh")
        #expect(LoginShellLookup.resolvedShell(listed, allowedShellsFile: directory + "/missing") == "/bin/zsh")
    }

    @Test("The account's login shell comes from the user database")
    func accountLoginShellIsAbsolute() {
        let shell = LoginShellLookup.accountLoginShell()
        #expect(shell?.hasPrefix("/") ?? true)
    }

    @Test("commandPath rejects an invalid name without starting any process")
    func commandPathRejectsInvalidNameWithoutSpawning() async throws {
        let directory = try Support.makeTemporaryDirectory()
        defer { Support.removeDirectory(directory) }
        // A listed fake shell that would leave a marker file if it were ever started.
        let shell = try makeExecutable(directory, "sh", script: "#!/bin/sh\ntouch \"\(directory)/started\"\nexit 0\n")
        let lookup = LoginShellLookup(
            shellPath: shell, environment: Support.environment, workingDirectory: directory,
            allowedShellsFile: try makeShellsFile(directory, [shell]))
        #expect(await lookup.commandPath(for: "$(id)") == nil)
        #expect(!FileManager.default.fileExists(atPath: directory + "/started"))
    }

    @Test("Rejects invalid names", arguments: ["", "..", "a/b", "x;rm", "a b", "$(id)"])
    func rejectsInvalidNames(name: String) async {
        let locator = ExecutableLocator(searchDirectories: ["/bin"], loginShell: nil)
        await #expect(throws: ExecutableLocatorError.invalidName(name)) {
            try await locator.locate(name)
        }
    }
}

extension ExecutableLocatorTests {
    @Test("standard locator searches the account home's .local/bin, not the environment's HOME")
    func standardLocatorUsesAccountHome() async throws {
        let home = try Support.makeTemporaryDirectory()
        defer { Support.removeDirectory(home) }
        let bin = home + "/.local/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        let name = "amw-fake-\(UUID().uuidString.prefix(8))"
        let expected = try makeExecutable(bin, name)
        let locator = ExecutableLocator.standard(
            environment: ["HOME": "/redirected/home"],
            account: UserAccount(homeDirectory: home, loginShell: nil)
        )
        #expect(try await locator.locate(name) == ExecutableLocation(path: expected, source: .searchDirectory))
    }
}

extension ExecutableLocatorTests {
    @Test("a location found through the fallback login shell reports usedFallbackShell")
    func locationReportsFallbackShell() async throws {
        let directory = try Support.makeTemporaryDirectory()
        defer { Support.removeDirectory(directory) }
        let bin = directory + "/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: false)
        let name = "amw-fake-\(UUID().uuidString.prefix(8))"
        let expected = try makeExecutable(bin, name)
        // The requested shell is not listed, so /bin/zsh runs. ZDOTDIR is empty, so no user profile is read.
        let lookup = LoginShellLookup(
            shellPath: directory + "/other/zsh",
            environment: ["HOME": directory, "ZDOTDIR": directory, "PATH": bin + ":/usr/bin:/bin"],
            workingDirectory: directory,
            allowedShellsFile: try makeShellsFile(directory, [])
        )
        let locator = ExecutableLocator(searchDirectories: [], loginShell: lookup)
        #expect(try await locator.locate(name) == ExecutableLocation(path: expected, source: .loginShell, usedFallbackShell: true))
    }

    @Test("an unlisted shell resolves to /bin/zsh and is reported as fallback")
    func unlistedShellIsReportedAsFallback() throws {
        let directory = try Support.makeTemporaryDirectory()
        defer { Support.removeDirectory(directory) }
        let listed = directory + "/bin/zsh"
        let shells = try makeShellsFile(directory, [listed])
        let unlisted = LoginShellLookup(
            shellPath: directory + "/other/zsh", environment: Support.environment, workingDirectory: directory,
            allowedShellsFile: shells)
        #expect(unlisted.effectiveShell == ResolvedShell(path: "/bin/zsh", isFallback: true))
        // Even when the requested shell is /bin/zsh itself, an unlisted shell is still a fallback.
        let unlistedZsh = LoginShellLookup(
            shellPath: "/bin/zsh", environment: Support.environment, workingDirectory: directory,
            allowedShellsFile: shells)
        #expect(unlistedZsh.effectiveShell == ResolvedShell(path: "/bin/zsh", isFallback: true))
        let listedLookup = LoginShellLookup(
            shellPath: listed, environment: Support.environment, workingDirectory: directory,
            allowedShellsFile: shells)
        #expect(listedLookup.effectiveShell == ResolvedShell(path: listed, isFallback: false))
    }

    @Test("A configured path typed with surrounding whitespace is trimmed")
    func validateTrims() throws {
        let directory = try Support.makeTemporaryDirectory()
        defer { Support.removeDirectory(directory) }
        let path = try makeExecutable(directory, "claude")
        #expect(ExecutableLocator.validateConfiguredPath("  " + path + "\n") == .success(path))
    }

    @Test("A relative configured path is not absolute")
    func validateRejectsRelative() {
        #expect(ExecutableLocator.validateConfiguredPath("bin/sh") == .failure(.notAbsolute))
    }

    @Test("A directory or a non-executable file is not executable")
    func validateRejectsDirectoryAndNonExecutable() {
        #expect(ExecutableLocator.validateConfiguredPath("/bin") == .failure(.notExecutable))
        #expect(ExecutableLocator.validateConfiguredPath("/etc/hosts") == .failure(.notExecutable))
    }

    @Test("A path with a NUL byte is not executable")
    func validateRejectsNUL() {
        #expect(ExecutableLocator.validateConfiguredPath("/bin/sh\0x") == .failure(.notExecutable))
    }

    @Test("An empty or blank configured path is empty")
    func validateEmptyIsEmpty() {
        #expect(ExecutableLocator.validateConfiguredPath("") == .failure(.empty))
        #expect(ExecutableLocator.validateConfiguredPath("  \n") == .failure(.empty))
    }
}
