import Foundation

/// Where a CLI was found.
public struct ExecutableLocation: Sendable, Hashable {
    /// Where the path comes from.
    public enum Source: Sendable, Hashable {
        /// Path configured by the user.
        case configured
        /// Found in one of the search directories.
        case searchDirectory
        /// Found via `command -v` in a login shell.
        case loginShell
    }

    /// Absolute path as found. Symlinks are deliberately not resolved so that CLI updates take effect.
    public let path: String
    public let source: Source

    public init(path: String, source: Source) {
        self.path = path
        self.source = source
    }
}

/// Error while locating a CLI.
public enum ExecutableLocatorError: Error, Sendable, Hashable {
    /// The name is not a plain program name (allowed: `A-Z a-z 0-9 . _ -`).
    case invalidName(String)
    /// The configured path is not absolute or not an executable file. No fallback search happens.
    case configuredPathNotExecutable(String)
    /// Not found anywhere.
    case notFound(String)
}

/// Locates a CLI (e.g. `claude`, `agy`) without relying on the app's PATH.
///
/// Order: 1. configured path, 2. `searchDirectories`, 3. login shell (`command -v`).
public struct ExecutableLocator: Sendable {
    public var searchDirectories: [String]
    /// `nil` disables the login-shell fallback.
    public var loginShell: LoginShellLookup?

    public init(searchDirectories: [String], loginShell: LoginShellLookup?) {
        self.searchDirectories = searchDirectories
        self.loginShell = loginShell
    }

    /// Default for the app: `ProcessEnvironment.defaultSearchPath`, then the user's login shell.
    public static func standard(environment: [String: String] = ProcessInfo.processInfo.environment) -> ExecutableLocator {
        let home = environment["HOME"] ?? NSHomeDirectory()
        return ExecutableLocator(
            searchDirectories: ProcessEnvironment.defaultSearchPath(home: home),
            loginShell: LoginShellLookup(
                shellPath: environment["SHELL"] ?? "/bin/zsh",
                environment: ProcessEnvironment.make(base: environment, searchPath: ProcessEnvironment.defaultSearchPath(home: home))
            )
        )
    }

    public func locate(_ name: String, configuredPath: String? = nil) async throws(ExecutableLocatorError) -> ExecutableLocation {
        guard Self.isValidName(name) else { throw .invalidName(name) }
        if let configuredPath, !configuredPath.isEmpty {
            guard configuredPath.hasPrefix("/"), PosixSpawn.isExecutableFile(configuredPath) else {
                throw .configuredPathNotExecutable(configuredPath)
            }
            return ExecutableLocation(path: configuredPath, source: .configured)
        }
        for directory in searchDirectories where directory.hasPrefix("/") {
            let candidate = (directory as NSString).appendingPathComponent(name)
            if PosixSpawn.isExecutableFile(candidate) {
                return ExecutableLocation(path: candidate, source: .searchDirectory)
            }
        }
        if let loginShell, let path = await loginShell.commandPath(for: name) {
            return ExecutableLocation(path: path, source: .loginShell)
        }
        throw .notFound(name)
    }

    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && name.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "._-".unicodeScalars.contains(scalar))
        }
    }
}

/// Asks the user's login shell for the path of a program (`<shell> -l -c 'command -v -- "$1"'`).
///
/// Runs with stdin closed and a hard time limit, because shell profiles can hang or prompt.
public struct LoginShellLookup: Sendable {
    /// Shells that understand `-l -c script name arg` POSIX-style. Others (e.g. fish) are replaced by `/bin/zsh`.
    public static let supportedShells: Set<String> = ["zsh", "bash", "sh", "ksh", "dash"]

    public var shellPath: String
    public var timeout: Duration
    public var environment: [String: String]
    public var workingDirectory: String

    public init(shellPath: String, timeout: Duration = .seconds(5), environment: [String: String], workingDirectory: String = "/") {
        self.shellPath = shellPath
        self.timeout = timeout
        self.environment = environment
        self.workingDirectory = workingDirectory
    }

    /// Absolute path from `command -v` if it is an executable file; otherwise `nil` (also on timeout).
    public func commandPath(for name: String) async -> String? {
        guard ExecutableLocator.isValidName(name) else { return nil }
        let shellName = (shellPath as NSString).lastPathComponent
        let shell = Self.supportedShells.contains(shellName) ? shellPath : "/bin/zsh"
        let configuration = ProcessLaunchConfiguration(
            executablePath: shell,
            arguments: ["-l", "-c", "command -v -- \"$1\"", "agent-monitor-whip-lookup", name],
            workingDirectory: workingDirectory,
            environment: environment,
            maxLineBytes: 64 * 1024,
            outputDrainTimeout: .milliseconds(500)
        )
        guard let process = try? ChildProcess.launch(configuration) else { return nil }
        await process.closeStdin()
        let collector = Task {
            var last: String?
            for await line in process.stdoutLines {
                let text = line.text.trimmingCharacters(in: .whitespaces)
                if text.hasPrefix("/") { last = text }
            }
            return last
        }
        guard let exit = await process.waitForExit(timeout: timeout) else {
            await process.stop(StopPolicy(stdinGrace: .zero, interruptGrace: .milliseconds(200), terminateGrace: .milliseconds(200)))
            collector.cancel()
            return nil
        }
        let path = await collector.value
        guard exit.termination == .exited(code: 0), let path, PosixSpawn.isExecutableFile(path) else { return nil }
        return path
    }
}
