import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("ProtectedLocations")
struct ProtectedLocationsTests {
    /// Creates `amw-<UUID>` as the fake home folder and the given subfolders inside it.
    private func makeHome(folders: [String]) throws -> URL {
        let home = try StorageTestSupport.makeScratchFolder()
        for folder in folders {
            try FileManager.default.createDirectory(
                at: home.appending(path: folder, directoryHint: .isDirectory), withIntermediateDirectories: true
            )
        }
        return home
    }

    private func path(_ url: URL) -> String {
        url.path(percentEncoded: false)
    }

    @Test("Desktop and its subfolders are protected")
    func desktopProtected() throws {
        let home = try makeHome(folders: ["Desktop/sub"])
        defer { StorageTestSupport.remove(home) }
        let homePath = path(home)

        #expect(ProtectedLocations.isProtected(homePath + "/Desktop", home: homePath))
        #expect(ProtectedLocations.isProtected(homePath + "/Desktop/sub", home: homePath))
    }

    @Test("Desktopfoo is not protected")
    func lookalikeNotProtected() throws {
        let home = try makeHome(folders: ["Desktopfoo"])
        defer { StorageTestSupport.remove(home) }
        let homePath = path(home)

        #expect(!ProtectedLocations.isProtected(homePath + "/Desktopfoo", home: homePath))
    }

    @Test("a symlink into Documents is protected")
    func symlinkIntoDocumentsProtected() throws {
        let home = try makeHome(folders: ["Documents/real", "Projects"])
        defer { StorageTestSupport.remove(home) }
        let homePath = path(home)
        let link = home.appending(path: "Projects/link", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: home.appending(path: "Documents/real", directoryHint: .isDirectory)
        )

        #expect(ProtectedLocations.isProtected(path(link), home: homePath))
    }

    @Test("a protected folder reached through the data volume is protected")
    func dataVolumePathProtected() {
        let home = NSHomeDirectory()

        #expect(ProtectedLocations.isProtected("/System/Volumes/Data" + home + "/Desktop", home: home))
        #expect(ProtectedLocations.isProtected("/System/Volumes/Data" + home + "/Documents/sub", home: home))
        #expect(!ProtectedLocations.isProtected("/System/Volumes/Data" + home + "/Desktopfoo", home: home))
    }

    @Test("a folder outside the roots is allowed")
    func outsideRootsAllowed() throws {
        let home = try makeHome(folders: ["Projects/app"])
        defer { StorageTestSupport.remove(home) }
        let homePath = path(home)

        #expect(!ProtectedLocations.isProtected(homePath + "/Projects/app", home: homePath))
    }

    @Test("macOS special path prefixes are protected, because realpath(3) returns them unchanged")
    func specialPrefixesProtected() {
        let home = "/Users/example-home-that-does-not-exist"

        #expect(ProtectedLocations.isProtected("/.nofollow" + home + "/Desktop", home: home))
        #expect(ProtectedLocations.isProtected("/.resolve" + home + "/Documents/sub", home: home))
        #expect(ProtectedLocations.isProtected("/.vol/1234/5678", home: home))
        #expect(!ProtectedLocations.isProtected("/.volatile/app", home: home))
    }

    @Test("the roots are the protected folders of the home folder and /Volumes")
    func rootList() {
        let roots = ProtectedLocations.roots(home: "/Users/example-home-that-does-not-exist")
        #expect(roots.contains { $0.hasSuffix("/Desktop") })
        #expect(roots.contains { $0.hasSuffix("/Documents") })
        #expect(roots.contains { $0.hasSuffix("/Downloads") })
        #expect(roots.contains { $0.hasSuffix("/Library/Mobile Documents") })
        #expect(roots.contains("/Volumes"))
    }
}
