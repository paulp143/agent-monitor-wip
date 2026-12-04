import Foundation
import Testing
@testable import AgentMonitorCore

/// Swift Testing runs these tests in parallel. Every test that creates files uses its own directory with a UUID.
@Suite("Project")
struct ProjectTests {
    /// A root that is guaranteed not to exist: only lexical normalization applies here (D10).
    private let missingRoot = "/nonexistent-amw-\(UUID().uuidString)"

    /// Creates a unique directory below `parent`. The caller removes it again with `defer`.
    private func makeUniqueDirectory(in parent: String) throws -> URL {
        let url = URL(filePath: parent, directoryHint: .isDirectory)
            .appending(path: "amw-project-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    @Test("Display name is the folder name")
    func displayNameIsLastPathComponent() {
        let project = Project(directory: URL(filePath: "\(missingRoot)/projects/agent-monitor-whip"))
        #expect(project.displayName == "agent-monitor-whip")
    }

    @Test("A trailing slash does not change the identity")
    func trailingSlashIsNormalized() {
        let withoutSlash = Project(directory: URL(filePath: "\(missingRoot)/demo"))
        let withSlash = Project(directory: URL(filePath: "\(missingRoot)/demo/"))
        #expect(withoutSlash == withSlash)
        #expect(withoutSlash.id == "\(missingRoot)/demo")
        #expect(withSlash.displayName == "demo")
    }

    @Test("Dot segments of a missing path are resolved lexically")
    func dotSegmentsAreResolved() {
        let project = Project(directory: URL(filePath: "\(missingRoot)/demo/sub/../"))
        #expect(project.path == "\(missingRoot)/demo")
    }

    @Test("The root directory keeps its slash")
    func rootDirectoryKeepsSlash() {
        let project = Project(directory: URL(filePath: "/"))
        #expect(project.path == "/")
    }

    @Test("A symlink yields the same project as its target (D10)")
    func symlinkResolvesToTarget() throws {
        let base = try makeUniqueDirectory(in: NSTemporaryDirectory())
        defer { try? FileManager.default.removeItem(at: base) }
        let target = base.appending(path: "target", directoryHint: .isDirectory)
        let link = base.appending(path: "link", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let viaLink = Project(directory: link)
        let direct = Project(directory: target)
        #expect(viaLink == direct)
        #expect(viaLink.path.hasSuffix("/target"))
        #expect(viaLink.displayName == "target")
    }

    @Test("/tmp/x and /private/tmp/x are the same project when the folder exists (D10)")
    func tmpAndPrivateTmpAreEqual() throws {
        let dir = try makeUniqueDirectory(in: "/tmp")
        defer { try? FileManager.default.removeItem(at: dir) }
        let name = dir.lastPathComponent

        let viaTmp = Project(directory: URL(filePath: "/tmp/\(name)"))
        let viaPrivate = Project(directory: URL(filePath: "/private/tmp/\(name)/"))
        #expect(viaTmp == viaPrivate)
        #expect(viaTmp.path == "/private/tmp/\(name)")
    }

    @Test("Codable stores the path as a single string")
    func codableRoundTripAsSingleString() throws {
        let project = Project(directory: URL(filePath: "\(missingRoot)/demo"))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(project)
        #expect(String(decoding: data, as: UTF8.self) == "\"\(missingRoot)/demo\"")
        #expect(try JSONDecoder().decode(Project.self, from: data) == project)
    }

    @Test("Decoding keeps the stored path verbatim, without normalizing again (D10)")
    func decodingKeepsStoredPathVerbatim() throws {
        // /tmp exists and is a symlink; init(directory:) would yield /private/tmp.
        let project = try JSONDecoder().decode(Project.self, from: Data(#""/tmp""#.utf8))
        #expect(project.path == "/tmp")
        #expect(project != Project(directory: URL(filePath: "/tmp")))
    }

    @Test("Decoding rejects stored paths that init(directory:) could never produce",
          arguments: ["/a/", "/a//b", "/a/./b", "/a/../b", "/a/.", "/a/.."])
    func decodingRejectsNonNormalizedPath(stored: String) throws {
        let data = try JSONEncoder().encode(stored)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(Project.self, from: data)
        }
    }

    @Test("Decoding keeps normalized paths unchanged, including the root",
          arguments: ["/tmp", "/", "/a/.hidden", "/a/..b", "/a/b.", "/a/b.."])
    func decodingKeepsNormalizedPath(stored: String) throws {
        let data = try JSONEncoder().encode(stored)
        #expect(try JSONDecoder().decode(Project.self, from: data).path == stored)
    }

    @Test("Decoding rejects relative and empty paths")
    func decodingRejectsNonAbsolutePath() {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(Project.self, from: Data(#""relative/dir""#.utf8))
        }
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(Project.self, from: Data(#""""#.utf8))
        }
    }

    @Test("A non-file URL is a programmer error (precondition)")
    func nonFileURLTraps() async {
        await #expect(processExitsWith: .failure) {
            _ = Project(directory: URL(string: "https://example.com/demo")!)
        }
    }
}
