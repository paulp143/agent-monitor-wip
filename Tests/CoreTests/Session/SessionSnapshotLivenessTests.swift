import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("SessionSnapshot.hasLiveProcess")
struct SessionSnapshotLivenessTests {
    private func snapshot(_ status: SessionStatus) -> SessionSnapshot {
        let metadata = SessionMetadata(
            project: Project(directory: URL(filePath: "/Users/example/app", directoryHint: .isDirectory)),
            agentKind: .claude, cliSessionId: "cli-1", status: status,
            createdAt: Date(timeIntervalSince1970: 0)
        )
        return SessionSnapshot(metadata: metadata, status: status, pendingRequests: [], usedFallbackShell: false)
    }

    @Test("statuses with a process that runs or is being started or stopped are live")
    func liveStatuses() {
        let statuses: [SessionStatus] = [
            .starting, .running, .stopping, .idle,
            .needsYou(.turnEnded), .needsYou(.permission), .needsYou(.question),
        ]
        for status in statuses {
            #expect(snapshot(status).hasLiveProcess, "\(status)")
        }
    }

    @Test("stopped and crashed sessions have no live process")
    func deadStatuses() {
        #expect(!snapshot(.stopped).hasLiveProcess)
        #expect(!snapshot(.needsYou(.crashed)).hasLiveProcess)
    }
}
