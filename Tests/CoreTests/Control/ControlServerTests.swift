import Darwin
import Foundation
import Synchronization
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

    /// Counts the handlers that have been entered and holds them until released, so a test knows exactly how many
    /// connections are in flight.
    final class GateState: Sendable {
        let entered = Mutex(0)
        let released = Mutex(false)
    }

    struct GatedHandler: ControlHandler {
        let gate: GateState
        func handle(_ request: ControlRequest, from peer: ControlPeer) async -> ControlResponse {
            gate.entered.withLock { $0 += 1 }
            while !gate.released.withLock({ $0 }) {
                try? await Task.sleep(for: .milliseconds(10))
            }
            return .ok(.sessions([]))
        }
    }

    @Test("a ninth connection gets serverBusy while eight are in flight")
    func ninthConnectionBusy() async throws {
        let (root, directory) = try makeDirectory()
        defer { ControlTestSupport.remove(root) }
        let gate = GateState()
        var limits = ControlServer.Limits()
        limits.handlerTimeout = .seconds(10)
        let server = try ControlServer.start(directory: directory, handler: GatedHandler(gate: gate), limits: limits)
        defer { server.stop() }

        var held: [Int32] = []
        defer {
            gate.released.withLock { $0 = true }
            held.forEach { close($0) }
        }
        for _ in 0..<8 {
            held.append(try send(listRequest, to: socketPath(root)))
        }
        var attempts = 0
        while gate.entered.withLock({ $0 }) < 8, attempts < 500 {
            attempts += 1
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(gate.entered.withLock { $0 } == 8)

        let ninth = try send(listRequest, to: socketPath(root))
        defer { close(ninth) }
        let line = try ControlSocket.readLine(ninth, limit: 1024 * 1024, deadline: deadline(in: 2000))
        #expect(try ControlCoding.errorCode(inResponse: line + Data("\n".utf8)) == .serverBusy)
    }

    @Test("finished connections give their slots back: twenty sequential requests fit into two slots")
    func slotsAreReleased() throws {
        let (root, directory) = try makeDirectory()
        defer { ControlTestSupport.remove(root) }
        var limits = ControlServer.Limits()
        limits.maxConnections = 2
        let server = try ControlServer.start(directory: directory, handler: StubHandler(), limits: limits)
        defer { server.stop() }

        for index in 0..<20 {
            let fd = try send(listRequest, to: socketPath(root))
            defer { close(fd) }
            let line = try ControlSocket.readLine(fd, limit: 1024 * 1024, deadline: deadline(in: 2000))
            #expect(try ControlCoding.errorCode(inResponse: line + Data("\n".utf8)) == nil, "request \(index) was not served")
        }
    }

    @Test("a connection from another uid is closed without a reply")
    func foreignUIDClosedWithoutReply() throws {
        let (root, directory) = try makeDirectory()
        defer { ControlTestSupport.remove(root) }
        var limits = ControlServer.Limits()
        limits.admittedUID = getuid() &+ 1
        let server = try ControlServer.start(directory: directory, handler: StubHandler(), limits: limits)
        defer { server.stop() }

        let fd = try ControlSocket.connect(to: socketPath(root), deadline: deadline(in: 2000))
        defer { close(fd) }
        // The server may close before the request is written; that failure is part of the expected outcome.
        _ = try? ControlSocket.writeAll(fd, Data((listRequest + "\n").utf8), deadline: deadline(in: 2000))
        do {
            let line = try ControlSocket.readLine(fd, limit: 1024 * 1024, deadline: deadline(in: 2000))
            Issue.record("the server answered a foreign uid: \(String(decoding: line, as: UTF8.self))")
        } catch {
            // Closed or reset, with no reply: the expected outcome.
        }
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
        // Five seconds for the large write and read: this test checks the size rule, not the speed of the machine.
        var limits = ControlServer.Limits()
        limits.readTimeout = .seconds(5)
        let server = try ControlServer.start(directory: directory, handler: StubHandler(), limits: limits)
        defer { server.stop() }

        let padding = String(repeating: "a", count: ControlProtocol.maxRequestBytes)
        let fd = try ControlSocket.connect(to: socketPath(root), deadline: deadline(in: 5000))
        defer { close(fd) }
        _ = try? ControlSocket.writeAll(
            fd, Data("{\"v\":1,\"command\":\"send\",\"session\":\"x\",\"text\":\"\(padding)\"}\n".utf8),
            deadline: deadline(in: 5000))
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
