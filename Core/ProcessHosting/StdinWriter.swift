import Darwin
import Dispatch
import Foundation
import Synchronization

/// Writes to the child's stdin pipe in order.
///
/// All writes and the close run one after another on a serial queue. A blocking `write(2)` (child does
/// not read, pipe full) therefore only holds this queue, never the cooperative thread pool. It ends with
/// `EPIPE` at the latest when the child dies; only then is the descriptor closed.
final class StdinWriter: Sendable {
    private let queue: DispatchQueue
    /// Only read and changed on `queue`; the mutex makes that provable to the compiler.
    private let fd: Mutex<Int32?>
    /// Set as soon as `close()` is called so that later `write` calls fail immediately.
    private let closeRequested = Atomic<Bool>(false)

    init(fileDescriptor: Int32, label: String) {
        self.queue = DispatchQueue(label: label)
        self.fd = Mutex(fileDescriptor)
    }

    /// Writes all bytes. Once enqueued, the write completes even if the task is cancelled,
    /// because a half-written line would corrupt the protocol.
    func write(_ data: Data) async throws(ProcessIOError) {
        guard !closeRequested.load(ordering: .acquiring) else { throw .stdinClosed }
        let result: Result<Void, ProcessIOError> = await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: writeAll(data))
            }
        }
        try result.get()
    }

    /// Closes stdin after all previously enqueued writes are done. Does not wait.
    func close() {
        closeRequested.store(true, ordering: .releasing)
        queue.async { [self] in
            fd.withLock { fd in
                if let open = fd {
                    Darwin.close(open)
                    fd = nil
                }
            }
        }
    }

    /// Like `close()`, but waits until the descriptor is actually closed.
    func closeAndWait() async {
        close()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { continuation.resume() }
        }
    }

    private func writeAll(_ data: Data) -> Result<Void, ProcessIOError> {
        fd.withLock { fd in
            guard let open = fd else { return .failure(.stdinClosed) }
            return data.withUnsafeBytes { raw -> Result<Void, ProcessIOError> in
                var offset = 0
                while offset < raw.count {
                    let written = Darwin.write(open, raw.baseAddress! + offset, raw.count - offset)
                    if written >= 0 {
                        offset += written
                    } else if errno == EINTR {
                        continue
                    } else {
                        return .failure(.writeFailed(errno: errno))
                    }
                }
                return .success(())
            }
        }
    }
}
