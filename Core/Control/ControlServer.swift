import Darwin
import Dispatch
import Foundation
import Synchronization

/// Answers one control request. The app's implementation is `SessionControlService` (D17).
public protocol ControlHandler: Sendable {
    func handle(_ request: ControlRequest, from peer: ControlPeer) async -> ControlResponse
}

/// The listening side of the control channel. It is bound only while the app holds the lock (`SessionDirectory`), so
/// a socket file found at start is a leftover and may be replaced. One request per connection, one reply, then close.
public final class ControlServer: Sendable {
    public struct Limits: Sendable {
        public var maxConnections = 8
        /// A request line must arrive within this time. Short, so that idle connections cannot hold the slots (L1).
        public var readTimeout: Duration = .seconds(2)
        public var handlerTimeout: Duration = .seconds(30)
        public var writeTimeout: Duration = .seconds(10)
        /// The uid a peer must have to be admitted. The app's own uid in every real run; tests set another one.
        var admittedUID: uid_t = getuid()

        public init() {}
    }

    public let socketURL: URL
    private let path: String
    private let listenFD: Int32
    private let identity: (device: dev_t, inode: ino_t)
    private let source: any DispatchSourceRead
    private let handler: any ControlHandler
    private let limits: Limits
    private let connections = Mutex(0)
    /// Refusal replies that are still being written. Bounded, so a flood of refused connections cannot pile up threads.
    private let refusalReplies = Mutex(0)
    private let acceptQueue = DispatchQueue(label: "agent-control.accept")
    private let workQueue = DispatchQueue(label: "agent-control.connections", attributes: .concurrent)

    private init(path: String, listenFD: Int32, identity: (device: dev_t, inode: ino_t),
                 handler: any ControlHandler, limits: Limits) {
        self.socketURL = URL(filePath: path)
        self.path = path
        self.listenFD = listenFD
        self.identity = identity
        self.handler = handler
        self.limits = limits
        // The cancel handler owns `close`, so the descriptor is closed only after the last accept has finished.
        self.source = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: acceptQueue)
    }

    /// Binds `<directory.rootURL>/control.sock` and starts accepting. Holding `directory` proves the lock.
    public static func start(directory: SessionDirectory, handler: any ControlHandler,
                             limits: Limits = .init()) throws(ControlSocketError) -> ControlServer {
        let path = ControlPaths.socketURL(dataRoot: directory.rootURL).path(percentEncoded: false)
        let bound = try ControlSocket.bindListening(at: path)
        let server = ControlServer(
            path: path, listenFD: bound.fd, identity: (bound.dev, bound.ino), handler: handler, limits: limits
        )
        server.startAccepting()
        return server
    }

    /// Cancels accepting (the cancel handler closes the listening descriptor). Removes the socket file only if it is
    /// still the one this server bound: a file that replaced it stays.
    public func stop() {
        source.cancel()
        var info = stat()
        if lstat(path, &info) == 0, info.st_dev == identity.device, info.st_ino == identity.inode {
            unlink(path)
        }
    }

    private func startAccepting() {
        let fd = listenFD
        source.setEventHandler { [weak self] in self?.acceptPending() }
        source.setCancelHandler { close(fd) }
        source.resume()
    }

    /// Accepts until the listening socket has no more connections (`EAGAIN`).
    private func acceptPending() {
        while true {
            let client = accept(listenFD, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            ControlSocket.configure(client)
            ControlSocket.setNonBlocking(client)
            accepted(client)
        }
    }

    private func accepted(_ client: Int32) {
        // Refused without a reply: another account must learn nothing about the channel.
        guard let peer = ControlSocket.peer(of: client), ControlAccess.admits(peer, ownUID: limits.admittedUID) else {
            close(client)
            return
        }
        let admitted = connections.withLock { count -> Bool in
            guard count < limits.maxConnections else { return false }
            count += 1
            return true
        }
        guard admitted else {
            let replying = refusalReplies.withLock { count -> Bool in
                guard count < limits.maxConnections else { return false }
                count += 1
                return true
            }
            guard replying else {
                close(client)
                return
            }
            workQueue.async { [self] in
                defer { refusalReplies.withLock { $0 -= 1 } }
                // Drained like an oversized request: closing with unread input would reset the connection and lose the reply.
                reply(.failure(ControlError(.serverBusy, "Too many connections.")), to: client, timeout: .seconds(1), keepOpen: true)
                drain(client)
            }
            return
        }
        // The process tree is read now: a caller that writes its request and exits before the handler runs would otherwise
        // look like a call from outside Sylvr (R11).
        let timed = ControlPeer(uid: peer.uid, pid: peer.pid, ancestry: peer.pid.map { ProcessAncestry.chain(from: $0) })
        workQueue.async { [self] in
            serve(client, peer: timed)
            connections.withLock { $0 -= 1 }
        }
    }

    /// Reads one request, answers it and closes. Runs on a worker thread, never on the cooperative pool.
    private func serve(_ client: Int32, peer: ControlPeer) {
        let line: Data
        do {
            line = try ControlSocket.readLine(
                client, limit: ControlProtocol.maxRequestBytes, deadline: Self.deadline(limits.readTimeout))
        } catch {
            switch error {
            case .tooLarge:
                reply(.failure(ControlError(.badRequest, "The request is larger than \(ControlProtocol.maxRequestBytes) bytes.")),
                      to: client)
                drain(client)
            default:
                // A silent or closed client gets no reply.
                close(client)
            }
            return
        }
        let request: ControlRequest
        do {
            request = try ControlCoding.decodeRequest(line)
        } catch {
            reply(.failure(error), to: client)
            return
        }
        reply(answer(request, from: peer), to: client)
    }

    /// Runs the handler on the cooperative pool and waits for it on this worker thread, up to `handlerTimeout`.
    /// A handler that is still running after the timeout keeps running; its result is dropped.
    private func answer(_ request: ControlRequest, from peer: ControlPeer) -> ControlResponse {
        let slot = ResponseSlot()
        let done = DispatchSemaphore(value: 0)
        let handler = self.handler
        Task {
            slot.set(await handler.handle(request, from: peer))
            done.signal()
        }
        guard done.wait(timeout: .now() + Self.seconds(limits.handlerTimeout)) == .success else {
            return .failure(ControlError(.timeout, "The request took too long. It may still be carried out."))
        }
        return slot.get() ?? .failure(ControlError(.internalError, "The handler gave no answer."))
    }

    /// Writes one reply line and closes. A write that does not finish in time just closes.
    private func reply(_ response: ControlResponse, to client: Int32, timeout: Duration? = nil, keepOpen: Bool = false) {
        defer { if !keepOpen { close(client) } }
        let data = ControlCoding.encodeResponse(response)
        try? ControlSocket.writeAll(client, data, deadline: Self.deadline(timeout ?? limits.writeTimeout))
    }

    /// Reads and discards what the client still sends, so the reply is not lost to a reset. Bounded in time and bytes.
    private func drain(_ client: Int32) {
        defer { close(client) }
        var remaining = 4 * ControlProtocol.maxRequestBytes
        var chunk = [UInt8](repeating: 0, count: 4096)
        let deadline = Self.deadline(.seconds(2))
        while remaining > 0, ContinuousClock.now < deadline {
            var descriptor = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, 100) > 0 else { continue }
            let count = chunk.withUnsafeMutableBytes { read(client, $0.baseAddress, $0.count) }
            if count <= 0 { return }
            remaining -= count
        }
    }

    private static func deadline(_ duration: Duration) -> ContinuousClock.Instant {
        ContinuousClock.now.advanced(by: duration)
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}

/// One handler result, handed from the cooperative pool to the connection thread.
private final class ResponseSlot: Sendable {
    private let value = Mutex<ControlResponse?>(nil)

    func set(_ response: ControlResponse) {
        value.withLock { $0 = response }
    }

    func get() -> ControlResponse? {
        value.withLock { $0 }
    }
}
