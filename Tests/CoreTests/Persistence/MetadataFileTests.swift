import Darwin
import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("MetadataFile")
struct MetadataFileTests {
    private func makeMetadata(_ project: Project) -> SessionMetadata {
        SessionMetadata(
            project: project,
            agentKind: .claude,
            status: .needsYou(.permission),
            createdAt: Date(timeIntervalSince1970: 1_796_379_330)
        )
    }

    @Test("write then read round-trips")
    func roundTrip() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let directory = try SessionDirectory.open(root: root)
        var metadata = makeMetadata(Project(directory: root))
        metadata.cliSessionId = "cli-1"
        metadata.pendingCliSessionId = "pending-1"

        try MetadataFile.write(metadata, in: directory)

        #expect(try MetadataFile.read(metadata.id, in: directory) == metadata)
    }

    @Test("the file has mode 0600 and no .tmp remains")
    func modeAndNoTmp() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let directory = try SessionDirectory.open(root: root)
        let metadata = makeMetadata(Project(directory: root))

        try MetadataFile.write(metadata, in: directory)

        let path = directory.metadataURL(for: metadata.id).path(percentEncoded: false)
        #expect(try StorageTestSupport.permissions(of: path) == 0o600)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.sessionsURL.path(percentEncoded: false))
        #expect(!names.contains { $0.hasSuffix(".tmp") })
    }

    @Test("a leftover tmp does not block write")
    func leftoverTmpDoesNotBlock() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let directory = try SessionDirectory.open(root: root)
        let metadata = makeMetadata(Project(directory: root))
        let leftover = directory.sessionsURL.appending(path: "\(metadata.id).json.\(UUID().uuidString).tmp")
        FileManager.default.createFile(atPath: leftover.path(percentEncoded: false), contents: Data("junk".utf8))

        try MetadataFile.write(metadata, in: directory)

        #expect(try MetadataFile.read(metadata.id, in: directory) == metadata)
    }

    @Test("a symlinked metadata file is refused on read")
    func symlinkRefusedOnRead() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let directory = try SessionDirectory.open(root: root)
        let metadata = makeMetadata(Project(directory: root))
        try MetadataFile.write(metadata, in: directory)
        let real = root.appending(path: "real.json")
        try FileManager.default.moveItem(at: directory.metadataURL(for: metadata.id), to: real)
        try FileManager.default.createSymbolicLink(at: directory.metadataURL(for: metadata.id), withDestinationURL: real)

        #expect(throws: StorageError.self) {
            _ = try MetadataFile.read(metadata.id, in: directory)
        }
    }

    @Test("pendingCliSessionId round-trips and an absent key decodes as nil")
    func pendingIdField() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        var metadata = makeMetadata(Project(directory: root))
        metadata.pendingCliSessionId = "pending-7"
        let encoded = try PersistenceCoding.makeEncoder().encode(metadata)
        let decoded = try PersistenceCoding.makeDecoder().decode(SessionMetadata.self, from: encoded)
        #expect(decoded.pendingCliSessionId == "pending-7")

        // A file written before the field existed has no key at all.
        let plain = makeMetadata(Project(directory: root))
        var object = try JSONSerialization.jsonObject(with: PersistenceCoding.makeEncoder().encode(plain)) as? [String: Any]
        #expect(object?["pendingCliSessionId"] == nil)
        object?["formatVersion"] = 1
        let legacy = try JSONSerialization.data(withJSONObject: object ?? [:])
        #expect(try PersistenceCoding.makeDecoder().decode(SessionMetadata.self, from: legacy).pendingCliSessionId == nil)
    }

    @Test("model round-trips and an absent key decodes nil")
    func modelField() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        var metadata = makeMetadata(Project(directory: root))
        metadata.model = "sonnet"
        let encoded = try PersistenceCoding.makeEncoder().encode(metadata)
        let decoded = try PersistenceCoding.makeDecoder().decode(SessionMetadata.self, from: encoded)
        #expect(decoded.model == "sonnet")

        // A file written before the field existed has no key at all.
        let plain = makeMetadata(Project(directory: root))
        var object = try JSONSerialization.jsonObject(with: PersistenceCoding.makeEncoder().encode(plain)) as? [String: Any]
        #expect(object?["model"] == nil)
        object?["formatVersion"] = 1
        let legacy = try JSONSerialization.data(withJSONObject: object ?? [:])
        #expect(try PersistenceCoding.makeDecoder().decode(SessionMetadata.self, from: legacy).model == nil)
    }
}
