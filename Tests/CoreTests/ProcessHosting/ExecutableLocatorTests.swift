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
        let lookup = LoginShellLookup(shellPath: shell, environment: ["HOME": directory, "PATH": bin + ":/usr/bin:/bin"], workingDirectory: directory)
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
        let lookup = LoginShellLookup(shellPath: shell, timeout: .milliseconds(300), environment: Support.environment, workingDirectory: directory)
        let locator = ExecutableLocator(searchDirectories: [], loginShell: lookup)
        let start = ContinuousClock.now
        await #expect(throws: ExecutableLocatorError.notFound("claude")) {
            try await locator.locate("claude")
        }
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test("Rejects invalid names", arguments: ["", "..", "a/b", "x;rm", "a b", "$(id)"])
    func rejectsInvalidNames(name: String) async {
        let locator = ExecutableLocator(searchDirectories: ["/bin"], loginShell: nil)
        await #expect(throws: ExecutableLocatorError.invalidName(name)) {
            try await locator.locate(name)
        }
    }
}
