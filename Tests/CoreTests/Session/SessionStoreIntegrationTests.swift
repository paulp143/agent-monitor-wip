import Foundation
import Testing
@testable import AgentMonitorCore

/// Wires the store to a real `ClaudeSession` over the permission fake child. The child is `/bin/sh`, never `claude`.
@Suite("SessionStoreIntegration", .reapsChildProcesses, .timeLimit(.minutes(1)))
struct SessionStoreIntegrationTests {
    /// Starts the given session for every request. The session is built by the test.
    private struct FixedLauncher: AgentLauncher {
        let make: @Sendable (LaunchRequest) throws -> ClaudeSession

        func launch(_ request: LaunchRequest) async throws -> LaunchedSession {
            LaunchedSession(handle: try make(request), usedFallbackShell: false)
        }
    }

    @Test("a permission request from the fake child is answered through the store and logged as requestResolved(user)")
    func permissionThroughStore() async throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let files = try ProcessTestSupport.makeTemporaryDirectory()
        defer { ProcessTestSupport.removeDirectory(files) }
        let directory = try SessionDirectory.open(root: root)

        // The recorded stdout up to the control_request; the child echoes stdin to stderr.
        let records = try ClaudeFixture.load("permission_allow")
        let end = try #require(records.firstIndex { $0.dir == "out" && $0.line["type"]?.stringValue == "control_request" })
        let out = try ClaudeFakeChild.writeLines(try ClaudeFakeChild.outTexts(records[...end]), named: "out.ndjson", in: files)
        let requestId = try #require(records[end].line["request_id"]?.stringValue)

        let launcher = FixedLauncher { _ in
            ClaudeSession(
                process: try ClaudeFakeChild.launch("cat \"$1\"; exec cat >&2", files: [out]),
                resumedSessionId: nil
            )
        }
        let store = SessionStore(directory: directory, launcher: launcher, redactor: CredentialRedactor(environment: [:]))
        let updates = StreamCollector(store.updates())

        let id = try await store.create(project: Project(directory: root), name: nil)
        try await updates.waitUntil { Self.contains($0, id, status: .needsYou(.permission)) }

        try await store.respond(to: requestId, in: id, with: .allow)
        await store.stop(id)
        try await updates.waitUntil { Self.contains($0, id, status: .stopped) }

        let logged = try SessionLogReader.read(url: directory.logURL(for: id)).records.map(\.event)
        #expect(logged.contains(.requestResolved(RequestResolution(requestId: requestId, outcome: .allowed, decidedBy: .user))))
    }

    /// True if a snapshot of `id` with `status` was published.
    private static func contains(_ updates: [SessionUpdate], _ id: SessionID, status: SessionStatus) -> Bool {
        updates.contains { update in
            if case .snapshot(let snapshot) = update { return snapshot.id == id && snapshot.status == status }
            return false
        }
    }
}
