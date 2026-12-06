import Foundation
import Testing
@testable import AgentMonitorCore

@Suite struct ProjectInstructionsTests {
    @Test("a project without .sylvr gives no instructions")
    func noSylvrGivesNil() throws {
        let base = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(base) }
        #expect(ProjectInstructionsLoader.instructions(for: Project(directory: base), userBlocklist: nil) == nil)
    }

    @Test("the instructions of a project carry the digest of their composed text")
    func instructionsCarryDigest() throws {
        let base = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(base) }
        let project = Project(directory: base)
        try FileManager.default.createDirectory(atPath: project.path + "/.sylvr", withIntermediateDirectories: true)
        try "Antworte knapp.".write(toFile: project.path + "/.sylvr/instructions.md", atomically: true, encoding: .utf8)

        let instructions = try #require(ProjectInstructionsLoader.instructions(for: project, userBlocklist: nil))
        #expect(instructions.text == "Antworte knapp.\n")
        #expect(instructions.digest == ProjectTrust.digest(composed: instructions.text, skills: []))
    }
}
