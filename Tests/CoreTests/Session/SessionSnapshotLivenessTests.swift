import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("SessionSnapshot.hasLiveProcess")
struct SessionSnapshotLivenessTests {
    private func snapshot(_ status: SessionStatus, hasLiveProcess: Bool) -> SessionSnapshot {
        let metadata = SessionMetadata(
            project: Project(directory: URL(filePath: "/Users/example/app", directoryHint: .isDirectory)),
            agentKind: .claude, cliSessionId: "cli-1", status: status,
            createdAt: Date(timeIntervalSince1970: 0)
        )
        return SessionSnapshot(
            metadata: metadata, status: status, pendingRequests: [], usedFallbackShell: false,
            hasLiveProcess: hasLiveProcess
        )
    }

    @Test("the stored flag is reported for every status, including needsYou(error) of a live process")
    func storedFlagIsReported() {
        let statuses: [SessionStatus] = [
            .starting, .running, .stopping, .idle, .stopped,
            .needsYou(.turnEnded), .needsYou(.permission), .needsYou(.question), .needsYou(.crashed), .needsYou(.error),
        ]
        for status in statuses {
            #expect(snapshot(status, hasLiveProcess: true).hasLiveProcess, "\(status)")
            #expect(!snapshot(status, hasLiveProcess: false).hasLiveProcess, "\(status)")
        }
    }
}
