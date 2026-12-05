import AgentMonitorCore
import Foundation

/// Where the app keeps its data and which `claude` it starts (D6, Q8).
struct AppEnvironment {
    /// `~/Library/Application Support/agent-monitor-whip/` (D6), or the `--data-root` of a Debug run.
    let dataRoot: URL
    /// The `claude` executable to start instead of the one on the search path. Only a Debug run (`--claude-path`).
    let claudePath: String?

    /// The environment of this launch. `--data-root` and `--claude-path` are read in Debug builds only (Q8).
    static func current(arguments: [String] = CommandLine.arguments) -> AppEnvironment {
        #if DEBUG
        let dataRoot = value(after: "--data-root", in: arguments).map {
            URL(filePath: $0, directoryHint: .isDirectory).standardizedFileURL
        }
        let claudePath = value(after: "--claude-path", in: arguments).map {
            URL(filePath: $0).standardizedFileURL.path(percentEncoded: false)
        }
        #else
        let dataRoot: URL? = nil
        let claudePath: String? = nil
        #endif
        return AppEnvironment(dataRoot: dataRoot ?? defaultDataRoot(), claudePath: claudePath)
    }

    private static func defaultDataRoot() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/agent-monitor-whip", directoryHint: .isDirectory)
    }

    /// The argument that follows `flag`, if any.
    private static func value(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }
}
