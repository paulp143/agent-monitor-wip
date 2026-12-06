import Darwin
import Dispatch
import Foundation

/// One call's result: the exit code of `Sylvr ctl` and the envelope line to print (with its newline).
public struct ControlReply: Sendable, Hashable {
    public let exitCode: Int32
    public let line: Data

    public init(exitCode: Int32, line: Data) {
        self.exitCode = exitCode
        self.line = line
    }
}

/// Sends one request to the running app. Client-side failures become a failure envelope, so the output always holds
/// exactly one line (D17, `Sylvr ctl`).
public enum ControlClient {
    /// Blocking socket IO runs on a dispatch queue, bridged to async with a continuation.
    public static func call(_ request: ControlRequest, socketURL: URL, timeout: Duration = .seconds(40)) async -> ControlReply {
        let path = socketURL.path(percentEncoded: false)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: blockingCall(request, path: path, timeout: timeout))
            }
        }
    }

    private static func blockingCall(_ request: ControlRequest, path: String, timeout: Duration) -> ControlReply {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let fd: Int32
        do {
            fd = try ControlSocket.connect(to: path, deadline: deadline)
        } catch {
            return failure(error)
        }
        defer { close(fd) }
        do {
            try ControlSocket.writeAll(fd, ControlCoding.encodeRequest(request), deadline: deadline)
            let line = try ControlSocket.readLine(fd, limit: ControlProtocol.maxResponseBytes, deadline: deadline)
            return envelope(line)
        } catch {
            return failure(error)
        }
    }

    /// The server's line, verbatim, with its exit code. A line that is not an envelope is a protocol error.
    private static func envelope(_ line: Data) -> ControlReply {
        do {
            let code = try ControlCoding.errorCode(inResponse: line)
            return ControlReply(exitCode: code?.exitCode ?? 0, line: line + Data([0x0A]))
        } catch {
            return failure(error)
        }
    }

    /// Maps a client-side socket failure to one failure envelope and its exit code.
    private static func failure(_ error: any Error) -> ControlReply {
        let mapped: ControlError
        switch error as? ControlSocketError {
        case .pathTooLong, .notFound, .refused:
            mapped = ControlError(.appNotRunning, "Sylvr is not running. Start the app and try again.")
        case .timedOut:
            mapped = ControlError(.timeout, "Sylvr did not answer in time.")
        case .tooLarge, .notASocket, .foreignOwner, .closed, .pathOccupied, .systemCallFailed, nil:
            mapped = ControlError(.protocolError, "The control channel did not answer correctly.")
        }
        return ControlReply(exitCode: mapped.code.exitCode, line: ControlCoding.encodeResponse(.failure(mapped)))
    }
}
