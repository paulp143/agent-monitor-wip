import Darwin
import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("ControlSocket", .timeLimit(.minutes(1)))
struct ControlSocketTests {
    private func deadline(in milliseconds: Int) -> ContinuousClock.Instant {
        ContinuousClock.now.advanced(by: .milliseconds(milliseconds))
    }

    /// A connected pair of Unix sockets in this process: both ends are ours, so the peer is our own uid and pid.
    private func socketPair() throws -> (Int32, Int32) {
        var fds: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        return (fds[0], fds[1])
    }

    private func writeRaw(_ fd: Int32, _ text: String) {
        let bytes = Array(text.utf8)
        _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }

    @Test("a path over 103 bytes is refused before any file is touched")
    func longPathRefused() throws {
        let root = try ControlTestSupport.makeShortRoot()
        defer { ControlTestSupport.remove(root) }
        let long = root.path(percentEncoded: false) + "/" + String(repeating: "x", count: 100) + ".sock"
        #expect(throws: ControlSocketError.self) {
            _ = try ControlSocket.bindListening(at: long)
        }
        #expect(!FileManager.default.fileExists(atPath: long))
    }

    @Test("a stale socket is replaced")
    func staleSocketReplaced() throws {
        let root = try ControlTestSupport.makeShortRoot()
        defer { ControlTestSupport.remove(root) }
        let path = root.path(percentEncoded: false) + "/control.sock"
        let first = try ControlSocket.bindListening(at: path)
        close(first.fd)  // closed without unlink: the file stays behind, as after a crash

        let second = try ControlSocket.bindListening(at: path)
        defer { close(second.fd) }
        var info = stat()
        #expect(lstat(path, &info) == 0)
        #expect(info.st_mode & S_IFMT == S_IFSOCK)
    }

    @Test("a regular file at the path is refused and kept")
    func regularFileKept() throws {
        let root = try ControlTestSupport.makeShortRoot()
        defer { ControlTestSupport.remove(root) }
        let path = root.path(percentEncoded: false) + "/control.sock"
        try Data("keep".utf8).write(to: URL(filePath: path))

        #expect(throws: ControlSocketError.pathOccupied) {
            _ = try ControlSocket.bindListening(at: path)
        }
        #expect(try Data(contentsOf: URL(filePath: path)) == Data("keep".utf8))
    }

    @Test("a symlink at the path is refused and its target kept")
    func symlinkKept() throws {
        let root = try ControlTestSupport.makeShortRoot()
        defer { ControlTestSupport.remove(root) }
        let target = root.path(percentEncoded: false) + "/target"
        let path = root.path(percentEncoded: false) + "/control.sock"
        try Data("keep".utf8).write(to: URL(filePath: target))
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)

        #expect(throws: ControlSocketError.pathOccupied) {
            _ = try ControlSocket.bindListening(at: path)
        }
        #expect(try Data(contentsOf: URL(filePath: target)) == Data("keep".utf8))
    }

    @Test("a foreign uid is not admitted, our own is")
    func foreignUIDNotAdmitted() {
        #expect(ControlAccess.admits(ControlPeer(uid: getuid(), pid: nil)))
        #expect(!ControlAccess.admits(ControlPeer(uid: getuid() &+ 1, pid: nil)))
    }

    @Test("the client refuses a non-socket and a foreign owner")
    func clientRefusesNonSocketAndForeignOwner() {
        #expect(throws: ControlSocketError.notASocket) {
            try ControlSocket.checkSocketFile(mode: S_IFREG | 0o600, owner: getuid())
        }
        #expect(throws: ControlSocketError.foreignOwner) {
            try ControlSocket.checkSocketFile(mode: S_IFSOCK | 0o600, owner: getuid() &+ 1)
        }
        #expect(throws: Never.self) {
            try ControlSocket.checkSocketFile(mode: S_IFSOCK | 0o600, owner: getuid())
        }
    }

    @Test("peer reports own uid and pid over a real pair")
    func peerOverRealPair() throws {
        let (left, right) = try socketPair()
        defer { close(left); close(right) }
        let peer = try #require(ControlSocket.peer(of: left))
        #expect(peer.uid == getuid())
        #expect(peer.pid == getpid())
    }

    @Test("readLine returns the line without its newline")
    func readLineReturnsLine() throws {
        let (left, right) = try socketPair()
        defer { close(left); close(right) }
        writeRaw(right, "{\"v\":1}\n")
        let line = try ControlSocket.readLine(left, limit: 1024, deadline: deadline(in: 2000))
        #expect(line == Data("{\"v\":1}".utf8))
    }

    @Test("readLine stops at the limit")
    func readLineStopsAtLimit() throws {
        let (left, right) = try socketPair()
        defer { close(left); close(right) }
        writeRaw(right, String(repeating: "x", count: 100) + "\n")
        #expect(throws: ControlSocketError.tooLarge) {
            _ = try ControlSocket.readLine(left, limit: 10, deadline: deadline(in: 2000))
        }
    }

    @Test("readLine times out without a line")
    func readLineTimesOut() throws {
        let (left, right) = try socketPair()
        defer { close(left); close(right) }
        #expect(throws: ControlSocketError.timedOut) {
            _ = try ControlSocket.readLine(left, limit: 1024, deadline: deadline(in: 100))
        }
    }
}
