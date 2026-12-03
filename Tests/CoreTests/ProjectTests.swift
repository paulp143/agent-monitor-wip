import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("Project")
struct ProjectTests {
    @Test("Anzeigename ist der Ordnername")
    func displayNameIsLastPathComponent() {
        let project = Project(directory: URL(filePath: "/Users/dev/projects/agent-monitor-wip"))
        #expect(project.displayName == "agent-monitor-wip")
    }

    @Test("Abschließender Schrägstrich ändert die Identität nicht")
    func trailingSlashIsNormalized() {
        let withoutSlash = Project(directory: URL(filePath: "/tmp/demo"))
        let withSlash = Project(directory: URL(filePath: "/tmp/demo/"))
        #expect(withoutSlash == withSlash)
        #expect(withoutSlash.id == "/tmp/demo")
        #expect(withSlash.displayName == "demo")
    }

    @Test("Punkt-Segmente werden aufgelöst")
    func dotSegmentsAreResolved() {
        let project = Project(directory: URL(filePath: "/tmp/demo/sub/../"))
        #expect(project.path == "/tmp/demo")
    }

    @Test("Wurzelverzeichnis bleibt erhalten")
    func rootDirectoryKeepsSlash() {
        let project = Project(directory: URL(filePath: "/"))
        #expect(project.path == "/")
    }
}
