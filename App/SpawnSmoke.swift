import AgentMonitorCore
import Foundation
import Synchronization

/// D11 smoke check: `AgentMonitorWhip --spawn-smoke` spawns `/bin/echo` through `ChildProcess`
/// from inside the signed (hardened runtime) app bundle, prints the result and exits before any UI appears.
/// Used by `scripts/smoke-spawn.sh`; has no effect without the argument.
enum SpawnSmoke {
    static let argument = "--spawn-smoke"

    /// Runs the check and terminates the process if the argument is present; otherwise returns immediately.
    static func runIfRequested(arguments: [String] = CommandLine.arguments) {
        guard arguments.contains(argument) else { return }
        let result = Mutex<String?>(nil)
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            let outcome = await run()
            result.withLock { $0 = outcome }
            done.signal()
        }
        done.wait()
        let outcome = result.withLock { $0 } ?? "spawn-smoke failed: no result"
        print(outcome)
        exit(outcome.hasPrefix("spawn-smoke ok") ? 0 : 1)
    }

    nonisolated private static func run() async -> String {
        do {
            let process = try ChildProcess.launch(ProcessLaunchConfiguration(
                executablePath: "/bin/echo",
                arguments: ["hello from child"],
                workingDirectory: "/",
                environment: ProcessEnvironment.make(searchPath: ["/usr/bin", "/bin"])
            ))
            var lines: [String] = []
            for await line in process.stdoutLines {
                lines.append(line.text)
            }
            guard let exit = await process.waitForExit(timeout: .seconds(5)) else {
                await process.stop()
                return "spawn-smoke failed: timeout"
            }
            guard exit.termination == .exited(code: 0), lines == ["hello from child"] else {
                return "spawn-smoke failed: \(exit.termination) \(lines)"
            }
            return "spawn-smoke ok: \(lines[0])"
        } catch {
            return "spawn-smoke failed: \(error)"
        }
    }
}
