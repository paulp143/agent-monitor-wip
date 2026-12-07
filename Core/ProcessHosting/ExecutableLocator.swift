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
    /// `true` if the path was found in a login shell that is not the account's shell (the requested shell is
    /// not listed in /etc/shells, so `/bin/zsh` ran instead). Only set for `.loginShell`. Shown to the user.
    public let usedFallbackShell: Bool

    public init(path: String, source: Source, usedFallbackShell: Bool = false) {
        self.path = path
        self.source = source
        self.usedFallbackShell = usedFallbackShell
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

    /// Default for the app: `ProcessEnvironment.defaultSearchPath` of the account's home, then the account's login shell.
    ///
    /// Home and shell come from the user database (`account`, default `UserAccount.current()`), not from the
    /// environment: a GUI app's environment can be changed via `launchctl setenv`, the account cannot be changed
    /// without the user's password (`chsh`). The environment's `HOME` is only a fallback when there is no account.
    /// The login shell is only used if it is listed in /etc/shells (see `LoginShellLookup`). This is defense in
    /// depth, not protection against a local attacker: code that can run as the user can also edit `~/.zprofile`,
    /// which `-l` reads.
    public static func standard(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        account: UserAccount? = UserAccount.current()
    ) -> ExecutableLocator {
        let home = account?.homeDirectory ?? environment["HOME"] ?? NSHomeDirectory()
        let searchPath = ProcessEnvironment.defaultSearchPath(home: home)
        let overrides = account.map { ProcessEnvironment.accountOverrides($0) } ?? [:]
        return ExecutableLocator(
            searchDirectories: searchPath,
            loginShell: LoginShellLookup(
                shellPath: account?.loginShell ?? LoginShellLookup.fallbackShell,
                environment: ProcessEnvironment.make(base: environment, searchPath: searchPath, overrides: overrides)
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
            return ExecutableLocation(path: path, source: .loginShell, usedFallbackShell: loginShell.effectiveShell.isFallback)
        }
        throw .notFound(name)
    }

    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && name.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "._-".unicodeScalars.contains(scalar))
        }
    }
}

/// The shell that `LoginShellLookup` runs, and whether it is the fallback instead of the requested shell.
public struct ResolvedShell: Sendable, Hashable {
    /// Absolute path of the shell that is run.
    public let path: String
    /// `true` if `fallbackShell` runs because the requested shell is unsupported or not listed in the allowed shells.
    public let isFallback: Bool

    public init(path: String, isFallback: Bool) {
        self.path = path
        self.isFallback = isFallback
    }
}

/// Asks the user's login shell for the path of a program (`<shell> -l -c 'command -v -- "$1"'`).
///
/// Runs with stdin closed and a hard time limit, because shell profiles can hang or prompt.
public struct LoginShellLookup: Sendable {
    /// Shells that understand `-l -c script name arg` POSIX-style. Others (e.g. fish) are replaced by `fallbackShell`.
    public static let supportedShells: Set<String> = ["zsh", "bash", "sh", "ksh", "dash"]
    /// Used when the requested shell is unsupported or not listed in the allowed-shells file.
    public static let fallbackShell = "/bin/zsh"

    public var shellPath: String
    public var timeout: Duration
    public var environment: [String: String]
    public var workingDirectory: String
    /// File listing the permitted login shells, one absolute path per line (`/etc/shells`). Injectable for tests.
    public var allowedShellsFile: String

    public init(
        shellPath: String,
        timeout: Duration = .seconds(5),
        environment: [String: String],
        workingDirectory: String = "/",
        allowedShellsFile: String = "/etc/shells"
    ) {
        self.shellPath = shellPath
        self.timeout = timeout
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.allowedShellsFile = allowedShellsFile
    }

    /// The account's login shell from the user database, or `nil` if it cannot be read.
    public static func accountLoginShell() -> String? {
        guard let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell else { return nil }
        let path = String(cString: shell)
        return path.isEmpty ? nil : path
    }

    /// The shell that is actually run: `shellPath` only if it is absolute, has a supported name and is listed in
    /// `allowedShellsFile`; otherwise `fallbackShell`. A shell path planted elsewhere is never executed
    /// (defense in depth; see `standard(environment:)`).
    static func resolvedShell(_ shellPath: String, allowedShellsFile: String) -> String {
        resolveShell(shellPath, allowedShellsFile: allowedShellsFile).path
    }

    /// The shell that is run for `shellPath`, with the fallback flag (see `resolvedShell`).
    public var effectiveShell: ResolvedShell {
        Self.resolveShell(shellPath, allowedShellsFile: allowedShellsFile)
    }

    static func resolveShell(_ shellPath: String, allowedShellsFile: String) -> ResolvedShell {
        let fallback = ResolvedShell(path: fallbackShell, isFallback: true)
        let name = (shellPath as NSString).lastPathComponent
        guard shellPath.hasPrefix("/"), supportedShells.contains(name),
              let contents = try? String(contentsOfFile: allowedShellsFile, encoding: .utf8) else {
            return fallback
        }
        let listed = contents.split(whereSeparator: \.isNewline).contains { line in
            let entry = line.trimmingCharacters(in: .whitespaces)
            return !entry.hasPrefix("#") && entry == shellPath
        }
        return listed ? ResolvedShell(path: shellPath, isFallback: false) : fallback
    }

    /// Absolute path from `command -v` if it is an executable file; otherwise `nil` (also on timeout).
    /// An invalid name returns `nil` without starting any process.
    public func commandPath(for name: String) async -> String? {
        guard ExecutableLocator.isValidName(name) else { return nil }
        let shell = Self.resolvedShell(shellPath, allowedShellsFile: allowedShellsFile)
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

/// Why a path typed in the settings cannot be used (S1).
public enum ConfiguredPathProblem: Error, Sendable, Hashable {
    case empty, notAbsolute, notExecutable
}

extension ExecutableLocator {
    /// Trims whitespace and newlines, then checks the path: absolute, an executable regular file. Returns the
    /// trimmed path. Symlinks are not resolved and the path is not standardized, as in `locate`.
    public static func validateConfiguredPath(_ raw: String) -> Result<String, ConfiguredPathProblem> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.empty) }
        guard trimmed.hasPrefix("/") else { return .failure(.notAbsolute) }
        guard PosixSpawn.isExecutableFile(trimmed) else { return .failure(.notExecutable) }
        return .success(trimmed)
    }
}
