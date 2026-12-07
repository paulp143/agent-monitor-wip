import Foundation

/// A command line that is not valid. The message goes to stderr, with the usage text.
public struct ControlUsageError: Error, Sendable, Hashable {
    public let message: String

    public init(message: String) {
        self.message = message
    }
}

/// The `Sylvr ctl` command line (D17): parsing and the run of one call. The app's entry point only exits with the
/// result of `run`.
public enum ControlCommandLine {
    public static let usage = """
        Usage: Sylvr ctl [--data-root <path>] <command>
          --data-root is only available in Debug builds.

        Commands:
          list
          start <project-dir> [--name <name>] [--model opus|sonnet|haiku]
          read  <session-id> [--tail <1...1000>] [--all]
          send  <session-id> (<text> | -)     "-" reads the text from stdin
          help

        Every command prints one JSON line on stdout and exits with 0 on success.
        Exit codes: 1 internal or timeout, 2 invalid request, 3 app not running,
        4 unknown session, 5 session busy or not resumable, 6 refused by policy.
        """

    /// The request to send, or nil for help. `dataRoot` is set only with `--data-root` in a Debug build.
    public struct ParsedCommand: Sendable, Hashable {
        public let request: ControlRequest?
        public let dataRoot: String?

        public init(request: ControlRequest?, dataRoot: String?) {
            self.request = request
            self.dataRoot = dataRoot
        }
    }

    /// Parses the arguments after `ctl`. A relative project path is resolved against `workingDirectory`. For `send`
    /// with `-` the text comes from `readStdin`, which returns at most `maxTextBytes + 1` bytes.
    public static func parse(_ args: [String], workingDirectory: String, allowDataRootFlag: Bool,
                             readStdin: @Sendable () -> Data) throws(ControlUsageError) -> ParsedCommand {
        var rest = args[...]
        var dataRoot: String?
        if rest.first == "--data-root" {
            guard allowDataRootFlag else {
                throw ControlUsageError(message: "--data-root is only available in Debug builds.")
            }
            rest = rest.dropFirst()
            guard let value = rest.first, !value.hasPrefix("--") else {
                throw ControlUsageError(message: "--data-root needs a path.")
            }
            dataRoot = value
            rest = rest.dropFirst()
        }
        guard let command = rest.first else {
            return ParsedCommand(request: nil, dataRoot: dataRoot)
        }
        let options = Array(rest.dropFirst())
        let request: ControlRequest?
        switch command {
        case "help", "--help", "-h":
            request = nil
        case "list":
            _ = try split(options, values: [], switches: [], expectedPositionals: 0)
            request = .list
        case "start":
            request = try startRequest(options, workingDirectory: workingDirectory)
        case "read":
            request = try readRequest(options)
        case "send":
            request = try sendRequest(options, readStdin: readStdin)
        default:
            throw ControlUsageError(message: "Unknown command \"\(command)\".")
        }
        return ParsedCommand(request: request, dataRoot: dataRoot)
    }

    // MARK: - Commands

    private static func startRequest(_ options: [String], workingDirectory: String) throws(ControlUsageError) -> ControlRequest {
        let parts = try split(options, values: ["--name", "--model"], switches: [], expectedPositionals: 1)
        let model = try parts.values["--model"].map { raw throws(ControlUsageError) -> ClaudeModel in
            guard let model = ClaudeModel(rawValue: raw) else {
                throw ControlUsageError(message: "--model must be opus, sonnet or haiku.")
            }
            return model
        }
        let project = absolutePath(parts.positional[0], workingDirectory: workingDirectory)
        return .start(ControlStart(project: project, name: parts.values["--name"], model: model))
    }

    private static func readRequest(_ options: [String]) throws(ControlUsageError) -> ControlRequest {
        let parts = try split(options, values: ["--tail"], switches: ["--all"], expectedPositionals: 1)
        let session = try sessionID(parts.positional[0])
        var tail = ControlProtocol.defaultTail
        if let raw = parts.values["--tail"] {
            guard let number = Int(raw), ControlProtocol.tailRange.contains(number) else {
                throw ControlUsageError(message: "--tail must be a whole number from 1 to 1000.")
            }
            tail = number
        }
        return .read(ControlRead(session: session, tail: tail, includeAll: parts.switches.contains("--all")))
    }

    private static func sendRequest(_ options: [String], readStdin: @Sendable () -> Data) throws(ControlUsageError) -> ControlRequest {
        let parts = try split(options, values: [], switches: [], expectedPositionals: nil)
        guard parts.positional.count >= 2 else {
            throw ControlUsageError(message: "send needs a session id and a message, or \"-\" for stdin.")
        }
        let session = try sessionID(parts.positional[0])
        let text: String
        if parts.positional.count == 2, parts.positional[1] == "-" {
            guard let decoded = String(data: readStdin(), encoding: .utf8) else {
                throw ControlUsageError(message: "The text on stdin is not valid UTF-8.")
            }
            text = decoded
        } else {
            text = parts.positional.dropFirst().joined(separator: " ")
        }
        return .send(ControlSend(session: session, text: text))
    }

    // MARK: - Helpers

    private struct Parts {
        var positional: [String] = []
        var values: [String: String] = [:]
        var switches: Set<String> = []
    }

    /// Splits options into positional words, value flags and switches. An unknown flag or a repeated flag is a usage
    /// error, and so is a wrong number of positional words when `expectedPositionals` is given.
    private static func split(_ options: [String], values valueFlags: Set<String>, switches switchFlags: Set<String>,
                              expectedPositionals: Int?) throws(ControlUsageError) -> Parts {
        var parts = Parts()
        var index = 0
        while index < options.count {
            let word = options[index]
            if word == "--" {
                // Everything after the terminator is a positional word, even when it starts with a dash.
                parts.positional.append(contentsOf: options[(index + 1)...])
                break
            }
            if valueFlags.contains(word) {
                guard index + 1 < options.count, !valueFlags.contains(options[index + 1]) else {
                    throw ControlUsageError(message: "\(word) needs a value.")
                }
                guard parts.values[word] == nil else {
                    throw ControlUsageError(message: "\(word) is given twice.")
                }
                parts.values[word] = options[index + 1]
                index += 2
                continue
            }
            if switchFlags.contains(word) {
                parts.switches.insert(word)
            } else if word.hasPrefix("--") {
                throw ControlUsageError(message: "Unknown option \"\(word)\".")
            } else {
                parts.positional.append(word)
            }
            index += 1
        }
        if let expected = expectedPositionals, parts.positional.count != expected {
            throw ControlUsageError(message: "Expected \(expected) argument(s), got \(parts.positional.count).")
        }
        return parts
    }

    private static func sessionID(_ text: String) throws(ControlUsageError) -> SessionID {
        guard let uuid = UUID(uuidString: text) else {
            throw ControlUsageError(message: "The session id is not a UUID.")
        }
        return SessionID(uuid: uuid)
    }

    /// A relative path is made absolute against the working directory and normalized; an absolute one is kept.
    private static func absolutePath(_ path: String, workingDirectory: String) -> String {
        guard !path.hasPrefix("/") else { return path }
        let base = URL(filePath: workingDirectory, directoryHint: .isDirectory)
        var resolved = URL(filePath: path, relativeTo: base).standardizedFileURL.path(percentEncoded: false)
        // A directory hint would add a trailing slash; the project path has none.
        while resolved.count > 1, resolved.hasSuffix("/") {
            resolved.removeLast()
        }
        return resolved
    }
}

/// The result of one `Sylvr ctl` run. Only the app's entry point writes it out.
public struct ControlCLIOutput: Sendable, Hashable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data

    public init(exitCode: Int32, stdout: Data, stderr: Data) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Runs one `Sylvr ctl` call. Kept apart from `ControlCommandLine` so the whole path runs in tests without the app.
public enum ControlCLI {
    public static func run(arguments: [String], defaultDataRoot: URL, allowDataRootFlag: Bool, workingDirectory: String,
                           readStdin: @escaping @Sendable () -> Data) async -> ControlCLIOutput {
        let parsed: ControlCommandLine.ParsedCommand
        do {
            parsed = try ControlCommandLine.parse(arguments, workingDirectory: workingDirectory,
                                                  allowDataRootFlag: allowDataRootFlag, readStdin: readStdin)
        } catch {
            let envelope = ControlCoding.encodeResponse(.failure(ControlError(.badRequest, error.message)))
            let usageText = Data((ControlCommandLine.usage + "\n" + error.message + "\n").utf8)
            return ControlCLIOutput(exitCode: ControlErrorCode.badRequest.exitCode, stdout: envelope, stderr: usageText)
        }
        guard let request = parsed.request else {
            return ControlCLIOutput(exitCode: 0, stdout: Data((ControlCommandLine.usage + "\n").utf8), stderr: Data())
        }
        let root = parsed.dataRoot.map { URL(filePath: $0, directoryHint: .isDirectory) } ?? defaultDataRoot
        let reply = await ControlClient.call(request, socketURL: ControlPaths.socketURL(dataRoot: root))
        return ControlCLIOutput(exitCode: reply.exitCode, stdout: reply.line, stderr: Data())
    }
}
