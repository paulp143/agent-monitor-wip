import Darwin
import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("AppSettingsFile")
struct AppSettingsFileTests {
    private func path(_ root: URL) -> String {
        root.path(percentEncoded: false) + "/" + AppSettingsFile.fileName
    }

    @Test("a missing file is missing")
    func missingFileIsMissing() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        #expect(AppSettingsFile.load(root: root) == .missing)
    }

    @Test("a saved path is read back")
    func saveThenLoadRoundTrips() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        try AppSettingsFile.save(AppSettings(claudePath: "/bin/sh"), root: root)
        #expect(AppSettingsFile.load(root: root) == .loaded(AppSettings(claudePath: "/bin/sh")))
    }

    @Test("a nil path round-trips as an empty setting")
    func savingNilRoundTrips() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        try AppSettingsFile.save(AppSettings(), root: root)
        #expect(AppSettingsFile.load(root: root) == .loaded(AppSettings()))
    }

    @Test("the saved file is 0600")
    func savedFileHasMode0600() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        try AppSettingsFile.save(AppSettings(claudePath: "/bin/sh"), root: root)
        #expect(try StorageTestSupport.permissions(of: path(root)) == 0o600)
    }

    @Test("a symlink in place of the file is unreadable")
    func symlinkIsUnreadable() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        let target = root.appending(path: "elsewhere.json")
        try AppSettingsFile.save(AppSettings(claudePath: "/bin/sh"), root: root)
        try FileManager.default.moveItem(atPath: path(root), toPath: target.path(percentEncoded: false))
        try FileManager.default.createSymbolicLink(atPath: path(root), withDestinationPath: target.path(percentEncoded: false))
        #expect(AppSettingsFile.load(root: root) == .unreadable)
    }

    @Test("a corrupt file is unreadable, and a save replaces it")
    func corruptFileIsUnreadableAndSaveOverwrites() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        try "{".write(toFile: path(root), atomically: true, encoding: .utf8)
        #expect(AppSettingsFile.load(root: root) == .unreadable)
        try AppSettingsFile.save(AppSettings(claudePath: "/bin/sh"), root: root)
        #expect(AppSettingsFile.load(root: root) == .loaded(AppSettings(claudePath: "/bin/sh")))
    }

    @Test("another format version is unreadable")
    func otherFormatVersionIsUnreadable() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        try #"{"formatVersion":2}"#.write(toFile: path(root), atomically: true, encoding: .utf8)
        #expect(AppSettingsFile.load(root: root) == .unreadable)
    }

    @Test("a launch argument wins over the saved path; an empty one does not")
    func launchArgumentWinsOverSetting() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        try AppSettingsFile.save(AppSettings(claudePath: "/bin/sh"), root: root)
        #expect(AppSettingsFile.claudePath(root: root, launchArgument: "/bin/zsh") == "/bin/zsh")
        #expect(AppSettingsFile.claudePath(root: root, launchArgument: nil) == "/bin/sh")
        #expect(AppSettingsFile.claudePath(root: root, launchArgument: "") == "/bin/sh")
    }

    @Test("an unreadable file means the automatic search")
    func unreadableFileMeansAutomatic() throws {
        let root = try StorageTestSupport.makeScratchFolder()
        defer { StorageTestSupport.remove(root) }
        try "{".write(toFile: path(root), atomically: true, encoding: .utf8)
        #expect(AppSettingsFile.claudePath(root: root, launchArgument: nil) == nil)
    }
}
