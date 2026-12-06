import Darwin
import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("ControlClient", .timeLimit(.minutes(1)))
struct ControlClientTests {
    struct StubHandler: ControlHandler {
        let response: ControlResponse
        func handle(_ request: ControlRequest, from peer: ControlPeer) async -> ControlResponse {
            response
        }
    }

    private func makeDirectory() throws -> (root: URL, directory: SessionDirectory) {
        let root = try ControlTestSupport.makeShortRoot()
        return (root, try SessionDirectory.open(root: root))
    }

    private func socketURL(_ root: URL) -> URL {
        ControlPaths.socketURL(dataRoot: root)
    }

    private func errorCode(_ reply: ControlReply) throws -> ControlErrorCode? {
        try ControlCoding.errorCode(inResponse: reply.line)
    }

    @Test("no socket gives appNotRunning and exit 3")
    func noSocket() async throws {
        let (root, _) = try makeDirectory()
        defer { ControlTestSupport.remove(root) }

        let reply = await ControlClient.call(.list, socketURL: socketURL(root))

        #expect(reply.exitCode == 3)
        #expect(try errorCode(reply) == .appNotRunning)
    }

    @Test("a stale socket gives appNotRunning")
    func staleSocket() async throws {
        let (root, _) = try makeDirectory()
        defer { ControlTestSupport.remove(root) }
        let bound = try ControlSocket.bindListening(at: socketURL(root).path(percentEncoded: false))
        close(bound.fd)  // nobody listens any more; the file stays behind

        let reply = await ControlClient.call(.list, socketURL: socketURL(root))

        #expect(reply.exitCode == 3)
        #expect(try errorCode(reply) == .appNotRunning)
    }

    @Test("a server reply is returned verbatim with its exit code")
    func replyVerbatim() async throws {
        let (root, directory) = try makeDirectory()
        defer { ControlTestSupport.remove(root) }
        let server = try ControlServer.start(directory: directory, handler: StubHandler(response: .ok(.sessions([]))))
        defer { server.stop() }

        let reply = await ControlClient.call(.list, socketURL: socketURL(root))

        #expect(reply.exitCode == 0)
        #expect(String(decoding: reply.line, as: UTF8.self) == "{\"ok\":true,\"result\":{\"sessions\":[]},\"v\":1}\n")
    }

    @Test("a failure reply carries its code and exit code")
    func failureReply() async throws {
        let (root, directory) = try makeDirectory()
        defer { ControlTestSupport.remove(root) }
        let failure = ControlResponse.failure(ControlError(.unknownSession, "No session with this id."))
        let server = try ControlServer.start(directory: directory, handler: StubHandler(response: failure))
        defer { server.stop() }

        let reply = await ControlClient.call(.list, socketURL: socketURL(root))

        #expect(reply.exitCode == 4)
        #expect(reply.line == ControlCoding.encodeResponse(failure))
    }

    @Test("a closed connection without reply is protocolError")
    func closedWithoutReply() async throws {
        let (root, _) = try makeDirectory()
        defer { ControlTestSupport.remove(root) }
        let path = socketURL(root).path(percentEncoded: false)
        let listener = try ControlSocket.bindListening(at: path)
        defer { close(listener.fd) }
        // Accept one connection and close it at once, without a reply.
        // The listener is non-blocking: retry until the client has connected.
        DispatchQueue.global().async {
            for _ in 0..<500 {
                let connection = accept(listener.fd, nil, nil)
                if connection >= 0 {
                    close(connection)
                    return
                }
                usleep(10_000)
            }
        }

        let reply = await ControlClient.call(.list, socketURL: socketURL(root))

        #expect(reply.exitCode == 1)
        #expect(try errorCode(reply) == .protocolError)
    }
}
