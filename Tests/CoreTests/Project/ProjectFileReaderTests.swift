import Darwin
import Foundation
import Testing
@testable import AgentMonitorCore

@Suite struct ProjectFileReaderTests {
    /// A project root `amw-<UUID>/project` and an outside folder `amw-<UUID>/outside`, both canonical (D10).
    private func makeRoot() throws -> (base: URL, project: Project, outside: String) {
        let base = try StorageTestSupport.makeScratchFolder()
        let projectURL = base.appending(path: "project", directoryHint: .isDirectory)
        let outsideURL = base.appending(path: "outside", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideURL, withIntermediateDirectories: true)
        return (base, Project(directory: projectURL), Project(directory: outsideURL).path)
    }

    @Test func aRegularFileInsideTheProjectIsRead() throws {
        let (base, project, _) = try makeRoot()
        defer { StorageTestSupport.remove(base) }
        try "Hallo".write(toFile: project.path + "/docs.md", atomically: true, encoding: .utf8)
        #expect(ProjectFileReader.read("docs.md", in: project, limit: 1024) == .success("Hallo"))
    }

    @Test func aSymlinkToOutsideTheProjectIsRefused() throws {
        let (base, project, outside) = try makeRoot()
        defer { StorageTestSupport.remove(base) }
        try "secret".write(toFile: outside + "/secret.md", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            atPath: project.path + "/link.md",
            withDestinationPath: outside + "/secret.md"
        )
        #expect(ProjectFileReader.read("link.md", in: project, limit: 1024) == .failure(.outsideProject))
    }

    @Test func dotDotAndAbsolutePathsAreRefused() throws {
        let (base, project, _) = try makeRoot()
        defer { StorageTestSupport.remove(base) }
        try "x".write(toFile: project.path + "/a.md", atomically: true, encoding: .utf8)
        #expect(ProjectFileReader.read("/etc/hosts", in: project, limit: 1024) == .failure(.invalidPath))
        #expect(ProjectFileReader.read("../outside/secret.md", in: project, limit: 1024) == .failure(.invalidPath))
        #expect(ProjectFileReader.read("docs/../a.md", in: project, limit: 1024) == .failure(.invalidPath))
        #expect(ProjectFileReader.read("", in: project, limit: 1024) == .failure(.invalidPath))
    }

    @Test func aFileOverTheLimitIsRefused() throws {
        let (base, project, _) = try makeRoot()
        defer { StorageTestSupport.remove(base) }
        try String(repeating: "a", count: 11).write(toFile: project.path + "/big.md", atomically: true, encoding: .utf8)
        #expect(ProjectFileReader.read("big.md", in: project, limit: 10) == .failure(.tooLarge))
        #expect(ProjectFileReader.read("big.md", in: project, limit: 11) == .success(String(repeating: "a", count: 11)))
    }

    @Test func nonUTF8IsRefused() throws {
        let (base, project, _) = try makeRoot()
        defer { StorageTestSupport.remove(base) }
        try Data([0xFF, 0xFE, 0x00, 0x41]).write(to: URL(filePath: project.path + "/binary.md"))
        #expect(ProjectFileReader.read("binary.md", in: project, limit: 1024) == .failure(.notUTF8))
    }

    @Test func aMissingFileIsNotFound() throws {
        let (base, project, _) = try makeRoot()
        defer { StorageTestSupport.remove(base) }
        #expect(ProjectFileReader.read("missing.md", in: project, limit: 1024) == .failure(.notFound))
    }

    @Test func aFolderIsNotARegularFile() throws {
        let (base, project, _) = try makeRoot()
        defer { StorageTestSupport.remove(base) }
        try FileManager.default.createDirectory(atPath: project.path + "/folder", withIntermediateDirectories: true)
        #expect(ProjectFileReader.read("folder", in: project, limit: 1024) == .failure(.notRegularFile))
    }

    @Test("a FIFO is refused without blocking", .timeLimit(.minutes(1)))
    func aFIFOIsRefusedWithoutBlocking() throws {
        let (base, project, _) = try makeRoot()
        defer { StorageTestSupport.remove(base) }
        // Without O_NONBLOCK, open(2) on a FIFO without a writer blocks forever.
        #expect(mkfifo(project.path + "/pipe.md", 0o600) == 0)
        #expect(ProjectFileReader.read("pipe.md", in: project, limit: 1024) == .failure(.notRegularFile))
    }
}
