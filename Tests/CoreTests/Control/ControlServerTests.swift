import Darwin
import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("ControlServer", .timeLimit(.minutes(1)))
struct ControlServerTests {
    /// Answers every request with an empty session list.
    struct StubHandler: ControlHandler {
        func handle(_ request: ControlRequest, from peer: ControlPeer) async -> ControlResponse {
            .ok(.sessions([]))
        }
    }

    /// Sleeps before it answers, to hold connections open.
    struct SleepingHandler: ControlHandler {
        let delay: Duration
        func handle(_ request: ControlRequest, from peer: ControlPeer) async -> ControlResponse {
            try? await Task.sleep(for: delay)
            return .ok(.sessions([]))
        }
    }

    private func deadline(in milliseconds: Int) -> ContinuousClock.Instant {
        ContinuousClock.now.advanced(by: .milliseconds(milliseconds))
    }

    /// A directory on a short root, so the socket path fits `sun_path`. The caller removes the root.
    private func makeDirectory() throws -> (root: URL, directory: SessionDirectory) {
        let root = try ControlTestSupport.makeShortRoot()
        return (root, try SessionDirectory.open(root: root))
    }

    private func socketPath(_ root: URL) -> String {
        ControlPaths.socketURL(dataRoot: root).path(percentEncoded: false)
    }

    /// Connects and writes one request line; returns the descriptor for reading the reply.
    private func send(_ text: String, to path: String) throws -> Int32 {
        let fd = try ControlSocket.connect(to: path, deadline: deadline(in: 2000))
        try ControlSocket.writeAll(fd, Data((text + "\n").utf8), deadline: deadline(in: 2000))
        return fd
    }

    private let listRequest = "{\"v\":1,\"command\":\"list\"}"

    @Test("a request is answered with one line and the connection closes")
    func oneLineThenClose() throws {
        let (root, directory) = try makeDirectory()
        defer { ControlTestSupport.remove(root) }
        let server = try ControlServer.start(directory: directory, handler: StubHandler())
        defer { server.stop() }

        let fd = try send(listRequest, to: socketPath(root))
        defer { close(fd) }
        let line = try ControlSocket.readLine(fd, limit: ControlProtocol.maxResponseBytes, deadline: deadline(in: 2000))
        #expect(String(decoding: line, as: UTF8.self) == "{\"ok\":true,\"result\":{\"sessions\":[]},\"v\":1}")
        #expect(throws: ControlSocketError.closed) {
            _ = try ControlSocket.readLine(fd, limit: 1024, deadline: deadline(in: 2000))
        }
    }

    @Test("the socket file is 0600 in a 0700 root")
    func socketModes() throws {
        let (root, directory) = try makeDirectory()
        defer { ControlTestSupport.remove(root) }
        let server = try ControlServer.start(directory: directory, handler: StubHandler())
        defer { server.stop() }

        #expect(try StorageTestSupport.permissions(of: socketPath(root)) == 0o600)
        #expect(try StorageTestSupport.permissions(of: root.path(percentEncoded: false)) == 0o700)
        var info = stat()
        #expect(lstat(socketPath(root), &info) == 0)
        #expect(info.st_mode & mode_t(S_IFMT) == mode_t(S_IFSOCK))
    }

    @Test("a ninth connection gets serverBusy")
    func ninthConnectionBusy() throws {
        let (root, directory) = try makeDirectory()
        defer { ControlTestSupport.remove(root) }
        var limits = ControlServer.Limits()
        limits.handlerTimeout = .seconds(10)
        let server = try ControlServer.start(directory: directory, handler: SleepingHandler(delay: .seconds(2)), limits: limits)
        defer { server.stop() }

        var held: [Int32] = []
        defer { held.forEach { close($0) } }
        for _ in 0..<8 {
            held.append(try send(listRequest, to: socketPath(root)))
        }
        // Give the accept source time to count the eight connections before the ninth arrives.
        Thread.sleep(forTimeInterval: 0.2)
        let ninth = try send(listRequest, to: socketPath(root))
        defer { close(ninth) }
        let line = try ControlSocket.readLine(ninth, limit: 1024 * 1024, deadline: deadline(in: 2000))
        #expect(try ControlCoding.errorCode(inResponse: line + Data("\n".utf8)) == .serverBusy)
    }

    @Test("stop removes the socket")
    func stopRemovesSocket() throws {
        let (root, directory) = try makeDirectory()
        defer { ControlTestSupport.remove(root) }
        let server = try ControlServer.start(directory: directory, handler: StubHandler())

        server.stop()

        var info = stat()
        #expect(lstat(socketPath(root), &info) != 0)
    }

    @Test("stop leaves a replaced file in place")
    func stopKeepsReplacedFile() throws {
        let (root, directory) = try makeDirectory()
        defer { ControlTestSupport.remove(root) }
        let server = try ControlServer.start(directory: directory, handler: StubHandler())
        try FileManager.default.removeItem(atPath: socketPath(root))
        try Data("other".utf8).write(to: URL(filePath: socketPath(root)))

        server.stop()

        #expect(try Data(contentsOf: URL(filePath: socketPath(root))) == Data("other".utf8))
    }

    // MARK: - Reading, decoding and timeouts (Task 10)

    @Test("a request over 512 KiB is refused with badRequest and never reaches the handler")
    func oversizedRequestRefused() throws {
        let (root, directory) = try makeDirectory()
        defer { ControlTestSupport.remove(root) }
        let server = try ControlServer.start(directory: directory, handler: StubHandler())
        defer { server.stop() }

        let padding = String(repeating: "a", count: ControlProtocol.maxRequestBytes)
        let fd = try send("{\"v\":1,\"command\":\"send\",\"session\":\"x\",\"text\":\"\(padding)\"}", to: socketPath(root))
        defer { close(fd) }
        let line = try ControlSocket.readLine(fd, limit: 1024 * 1024, deadline: deadline(in: 5000))
        #expect(try ControlCoding.errorCode(inResponse: line + Data("\n".utf8)) == .badRequest)
    }

    @Test("a silent client is closed after the read timeout")
    func silentClientClosed() throws {
        let (root, directory) = try makeDirectory()
        defer { ControlTestSupport.remove(root) }
        var limits = ControlServer.Limits()
        limits.readTimeout = .milliseconds(200)
        let server = try ControlServer.start(directory: directory, handler: StubHandler(), limits: limits)
        defer { server.stop() }

        let fd = try ControlSocket.connect(to: socketPath(root), deadline: deadline(in: 2000))
        defer { close(fd) }
        #expect(throws: ControlSocketError.closed) {
            _ = try ControlSocket.readLine(fd, limit: 1024, deadline: deadline(in: 3000))
        }
    }

    @Test("a slow handler gives timeout")
    func slowHandlerTimeout() throws {
        let (root, directory) = try makeDirectory()
        defer { ControlTestSupport.remove(root) }
        var limits = ControlServer.Limits()
        limits.handlerTimeout = .milliseconds(200)
        let server = try ControlServer.start(directory: directory, handler: SleepingHandler(delay: .seconds(2)), limits: limits)
        defer { server.stop() }

        let fd = try send(listRequest, to: socketPath(root))
        defer { close(fd) }
        let line = try ControlSocket.readLine(fd, limit: 1024 * 1024, deadline: deadline(in: 3000))
        #expect(try ControlCoding.errorCode(inResponse: line + Data("\n".utf8)) == .timeout)
    }

    @Test("a bad request does not reach the handler")
    func badRequestNotHandled() throws {
        let (root, directory) = try makeDirectory()
        defer { ControlTestSupport.remove(root) }
        let server = try ControlServer.start(directory: directory, handler: StubHandler())
        defer { server.stop() }

        let fd = try send("{\"v\":1,\"command\":\"respond\"}", to: socketPath(root))
        defer { close(fd) }
        let line = try ControlSocket.readLine(fd, limit: 1024, deadline: deadline(in: 2000))
        #expect(try ControlCoding.errorCode(inResponse: line + Data("\n".utf8)) == .unknownCommand)
    }
}
