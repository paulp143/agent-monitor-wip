import Darwin
import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("SessionDirectory")
struct SessionDirectoryTests {
    @Test("open creates folders with mode 0700")
    func createsFoldersWithMode0700() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let storage = root.appending(path: "storage", directoryHint: .isDirectory)

        let directory = try SessionDirectory.open(root: storage)

        #expect(try StorageTestSupport.permissions(of: storage.path(percentEncoded: false)) == 0o700)
        #expect(try StorageTestSupport.permissions(of: directory.sessionsURL.path(percentEncoded: false)) == 0o700)
    }

    @Test("a symlinked sessions folder is refused")
    func refusesSymlinkedSessions() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let elsewhere = root.appending(path: "elsewhere", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let storage = root.appending(path: "storage", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: storage.appending(path: "sessions", directoryHint: .isDirectory), withDestinationURL: elsewhere
        )

        #expect(throws: StorageError.self) {
            _ = try SessionDirectory.open(root: storage)
        }
    }

    @Test("a 0755 sessions folder is tightened to 0700")
    func tightensSessionsMode() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let sessions = root.appending(path: "sessions", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sessions.path(percentEncoded: false))

        _ = try SessionDirectory.open(root: root)

        #expect(try StorageTestSupport.permissions(of: sessions.path(percentEncoded: false)) == 0o700)
    }

    @Test("a 0755 root is tightened to 0700 like sessions")
    func tightensRootMode() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path(percentEncoded: false))

        _ = try SessionDirectory.open(root: root)

        #expect(try StorageTestSupport.permissions(of: root.path(percentEncoded: false)) == 0o700)
    }

    @Test("a symlinked root is refused")
    func refusesSymlinkedRoot() throws {
        let scratch = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(scratch) }
        let target = scratch.appending(path: "target", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let link = scratch.appending(path: "link", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        #expect(throws: StorageError.self) {
            _ = try SessionDirectory.open(root: link)
        }
    }

    @Test("a second open throws alreadyInUse")
    func secondOpenIsLocked() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let first = try SessionDirectory.open(root: root)

        #expect(throws: StorageError.alreadyInUse) {
            _ = try SessionDirectory.open(root: root)
        }
        withExtendedLifetime(first) {}
    }

    @Test("the lock is released when the directory object ends")
    func lockEndsWithObject() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        do {
            _ = try SessionDirectory.open(root: root)
        }
        _ = try SessionDirectory.open(root: root)
    }

    @Test("non-UUID and .tmp names are ignored")
    func listsOnlyUUIDNames() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let directory = try SessionDirectory.open(root: root)
        let id = SessionID()
        let names = [
            "\(id).jsonl", "\(id).json",
            "\(id).json.\(UUID().uuidString).tmp",
            "not-a-uuid.jsonl", "notes.txt",
            "\(id.description.uppercased()).jsonl",
        ]
        for name in names {
            FileManager.default.createFile(atPath: directory.sessionsURL.appending(path: name).path(percentEncoded: false), contents: Data())
        }

        #expect(try directory.sessionIDs() == [id])
    }

    @Test("log and metadata URLs are named from the session id")
    func urlsUseIdOnly() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let directory = try SessionDirectory.open(root: root)
        let id = SessionID()

        #expect(directory.logURL(for: id).lastPathComponent == "\(id).jsonl")
        #expect(directory.metadataURL(for: id).lastPathComponent == "\(id).json")
        #expect(directory.logURL(for: id).deletingLastPathComponent() == directory.sessionsURL)
    }

    @Test("removeFiles deletes metadata, log and this id's tmp files only")
    func removeFilesDeletesOwnFiles() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let directory = try SessionDirectory.open(root: root)
        let id = SessionID()
        let other = SessionID()
        let folder = directory.sessionsURL.path(percentEncoded: false)
        let names = [
            "\(id).json", "\(id).jsonl", "\(id).json.\(UUID().uuidString).tmp",
            "\(other).json", "\(other).jsonl", "\(other).json.\(UUID().uuidString).tmp",
        ]
        for name in names {
            FileManager.default.createFile(atPath: folder + "/" + name, contents: Data())
        }

        let errors = try directory.removeFiles(for: id)

        #expect(errors.isEmpty)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: folder).sorted()
        #expect(remaining == names.filter { $0.hasPrefix("\(other)") }.sorted())
    }

    @Test("removeFiles with a missing log succeeds")
    func removeFilesWithoutLog() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let directory = try SessionDirectory.open(root: root)
        let id = SessionID()
        FileManager.default.createFile(atPath: directory.metadataURL(for: id).path(percentEncoded: false), contents: Data())

        let errors = try directory.removeFiles(for: id)

        #expect(errors.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: directory.metadataURL(for: id).path(percentEncoded: false)))
    }

    @Test("sweep removes tmp files and orphan logs older than one hour, keeps younger files, keeps a log whose metadata is unreadable, leaves foreign names")
    func sweepRemovesOnlyOldLeftovers() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let directory = try SessionDirectory.open(root: root)
        let now = Date()
        let old = now.addingTimeInterval(-7200)
        let young = now.addingTimeInterval(-600)
        let folder = directory.sessionsURL.path(percentEncoded: false)
        let oldTmp = "\(SessionID().description).json.\(UUID().uuidString).tmp"
        let youngTmp = "\(SessionID().description).json.\(UUID().uuidString).tmp"
        let orphan = SessionID().description
        let youngOrphan = SessionID().description
        let broken = SessionID().description
        let foreign = [
            "notes.tmp", "not-a-uuid.jsonl", "\(SessionID().description).json.tmp",
        ]
        let files: [(name: String, date: Date)] = [
            (oldTmp, old), (youngTmp, young),
            ("\(orphan).jsonl", old), ("\(youngOrphan).jsonl", young),
            ("\(broken).jsonl", old), ("\(broken).json", old),
        ] + foreign.map { ($0, old) }
        for file in files {
            let path = folder + "/" + file.name
            FileManager.default.createFile(atPath: path, contents: Data("{ not json".utf8))
            try FileManager.default.setAttributes([.modificationDate: file.date], ofItemAtPath: path)
        }

        let removed = try directory.sweepLeftovers(now: now)

        #expect(removed == 2)
        let remaining = Set(try FileManager.default.contentsOfDirectory(atPath: folder))
        #expect(remaining == Set([youngTmp, "\(youngOrphan).jsonl", "\(broken).jsonl", "\(broken).json"] + foreign))
    }

    @Test("removeFiles unlinks a symlinked metadata file itself and leaves its target intact")
    func removeFilesDoesNotFollowSymlink() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let directory = try SessionDirectory.open(root: root)
        let id = SessionID()
        let target = root.appending(path: "target.json")
        FileManager.default.createFile(atPath: target.path(percentEncoded: false), contents: Data("keep".utf8))
        try FileManager.default.createSymbolicLink(
            atPath: directory.metadataURL(for: id).path(percentEncoded: false), withDestinationPath: target.path(percentEncoded: false)
        )

        _ = try directory.removeFiles(for: id)

        var info = stat()
        #expect(lstat(directory.metadataURL(for: id).path(percentEncoded: false), &info) != 0)
        #expect(try Data(contentsOf: target) == Data("keep".utf8))
    }

    @Test("rootURL is the opened root")
    func rootURLIsOpenedRoot() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let directory = try SessionDirectory.open(root: root)
        #expect(directory.rootURL.path(percentEncoded: false) == root.path(percentEncoded: false))
    }
}
