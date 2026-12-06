import Darwin
import Foundation
import Testing
@testable import AgentMonitorCore

@Suite struct RulePathResolverTests {
    /// A project root `amw-<UUID>/project` and an outside folder `amw-<UUID>/outside`, both canonical (D10).
    private func makeRoot() throws -> (base: URL, root: String, outside: String) {
        let base = try StorageTestSupport.makeScratchFolder()
        let project = base.appending(path: "project", directoryHint: .isDirectory)
        let outside = base.appending(path: "outside", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        return (base, Project(directory: project).path, Project(directory: outside).path)
    }

    @Test func aSymlinkToOutsideIsOutside() throws {
        let (base, root, outside) = try makeRoot()
        defer { StorageTestSupport.remove(base) }
        FileManager.default.createFile(atPath: outside + "/secret.txt", contents: Data())
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: outside)
        #expect(RealpathResolver().relativePath(root + "/link/secret.txt", root: root) == nil)
        #expect(RealpathResolver().relativePath(root + "/link/new.txt", root: root) == nil)
    }

    @Test func aNewFileUnderAnExistingFolderIsInside() throws {
        let (base, root, _) = try makeRoot()
        defer { StorageTestSupport.remove(base) }
        try FileManager.default.createDirectory(atPath: root + "/src", withIntermediateDirectories: true)
        #expect(RealpathResolver().relativePath(root + "/src/new.swift", root: root) == "src/new.swift")
        #expect(RealpathResolver().relativePath(root + "/new/deeper/file.txt", root: root) == "new/deeper/file.txt")
    }

    @Test func aDotDotInTheMissingTailIsRefused() throws {
        let (base, root, _) = try makeRoot()
        defer { StorageTestSupport.remove(base) }
        #expect(RealpathResolver().relativePath(root + "/missing/../../outside.txt", root: root) == nil)
        #expect(RealpathResolver().relativePath(root + "/missing/./x.txt", root: root) == nil)
    }

    @Test func aDanglingSymlinkInTheTailAsks() throws {
        let (base, root, outside) = try makeRoot()
        defer { StorageTestSupport.remove(base) }
        try FileManager.default.createSymbolicLink(atPath: root + "/dangling", withDestinationPath: outside + "/not-yet.txt")
        #expect(RealpathResolver().relativePath(root + "/dangling", root: root) == nil)
        #expect(RealpathResolver().relativePath(root + "/dangling/x.txt", root: root) == nil)
    }

    @Test func aRelativePathAsks() throws {
        let (base, root, _) = try makeRoot()
        defer { StorageTestSupport.remove(base) }
        #expect(RealpathResolver().relativePath("src/main.swift", root: root) == nil)
        #expect(RealpathResolver().relativePath("", root: root) == nil)
    }
}
