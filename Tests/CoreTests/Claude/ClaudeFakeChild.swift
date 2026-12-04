import Foundation
import Synchronization
import Testing
@testable import AgentMonitorCore

/// Fake children for the session tests. Each is a `/bin/sh` script started through `ProcessTestSupport.launch`:
/// `ProcessTestSupport.childMarker` is `$0` and the files are `$1` and `$2`. The real `claude` is never started.
enum ClaudeFakeChild {
    /// Starts `/bin/sh -c script <childMarker> <files...>`.
    static func launch(_ script: String, files: [String]) throws -> ChildProcess {
        try ProcessTestSupport.launch(ProcessLaunchConfiguration(
            executablePath: "/bin/sh",
            arguments: ["-c", script, ProcessTestSupport.childMarker] + files,
            workingDirectory: "/",
            environment: ProcessTestSupport.environment
        ))
    }

    /// Writes each element as one line (with `\n`) to `name` in `directory`; an empty list gives an empty file.
    static func writeLines(_ lines: [String], named name: String, in directory: String) throws -> String {
        let path = directory + "/" + name
        try lines.map { $0 + "\n" }.joined().write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    /// The stdout lines of a recording slice, as JSON text, in order.
    static func outTexts(_ records: some Collection<FixtureRecord>) throws -> [String] {
        try records.filter { $0.dir == "out" }.map { String(decoding: try $0.line.serialized(), as: UTF8.self) }
    }

    /// The text of every `stderr` event, in order.
    static func stderrTexts(_ events: [AgentEvent]) -> [String] {
        events.compactMap { event -> String? in
            if case .stderr(let line) = event { return line.text }
            return nil
        }
    }

    /// The stderr lines that are JSON objects with the given `type`, parsed.
    static func stderrObjects(_ events: [AgentEvent], type: String) throws -> [JSONValue] {
        try stderrTexts(events).map { try JSONValue(parsing: Data($0.utf8)) }.filter { $0["type"]?.stringValue == type }
    }
}

/// Holds the events of one subscription. A class, so that the collecting task can capture it.
private final class EventStore: Sendable {
    let events = Mutex<[AgentEvent]>([])
}

/// Records the events of one subscription in a background task. Tests read the snapshot, or wait for a condition.
final class EventCollector: Sendable {
    private let store: EventStore
    private let task: Task<Void, Never>

    init(_ stream: AsyncStream<AgentEvent>) {
        let store = EventStore()
        self.store = store
        self.task = Task {
            for await event in stream {
                store.events.withLock { $0.append(event) }
            }
        }
    }

    var snapshot: [AgentEvent] {
        store.events.withLock { $0 }
    }

    /// Waits until the stream has finished (after `processExited`).
    func finished() async {
        await task.value
    }

    /// Polls until `condition` holds for the events received so far; fails after 10 seconds.
    func waitUntil(_ condition: ([AgentEvent]) -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(snapshot) {
            guard ContinuousClock.now < deadline else { throw ProcessTestSupport.Timeout() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
