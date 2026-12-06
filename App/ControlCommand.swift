import AgentMonitorCore
import Foundation
import Synchronization

/// Agent control CLI (`Sylvr ctl …`, D17): runs before any UI or lock and exits with the result. No effect otherwise.
/// It talks to the running app over the control socket; it never opens the session store itself.
enum ControlCommand {
    static let argument = "ctl"

    /// Runs the command and terminates the process if the argument is present; otherwise returns immediately.
    static func runIfRequested(arguments: [String] = CommandLine.arguments) {
        guard arguments.count >= 2, arguments[1] == argument else { return }
        let result = Mutex<ControlCLIOutput?>(nil)
        let done = DispatchSemaphore(value: 0)
        let rest = Array(arguments.dropFirst(2))
        Task.detached {
            let output = await run(rest, arguments: arguments)
            result.withLock { $0 = output }
            done.signal()
        }
        done.wait()
        guard let output = result.withLock({ $0 }) else {
            FileHandle.standardError.write(Data("Sylvr ctl failed: no result.\n".utf8))
            exit(1)
        }
        FileHandle.standardOutput.write(output.stdout)
        FileHandle.standardError.write(output.stderr)
        exit(output.exitCode)
    }

    nonisolated private static func run(_ rest: [String], arguments: [String]) async -> ControlCLIOutput {
        await ControlCLI.run(
            arguments: rest,
            defaultDataRoot: AppEnvironment.current(arguments: arguments).dataRoot,
            allowDataRootFlag: allowsDataRootFlag,
            workingDirectory: FileManager.default.currentDirectoryPath,
            readStdin: { FileHandle.standardInput.readData(ofLength: ControlProtocol.maxTextBytes + 1) }
        )
    }

    /// `--data-root` is a Debug-only flag (Q8), like in `AppEnvironment`.
    private static var allowsDataRootFlag: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }
}
