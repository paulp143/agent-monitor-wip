import Darwin
import Dispatch
import Synchronization

/// Reads a non-blocking pipe descriptor through a `DispatchSourceRead` and delivers lines as an `AsyncStream`.
///
/// The reader owns the descriptor and closes it only in the cancel handler. `forceClose()` can therefore
/// stop reading at any time without a pending `read(2)` hitting a reused descriptor.
final class LineReader: Sendable {
    let lines: AsyncStream<ProcessLine>
    private let continuation: AsyncStream<ProcessLine>.Continuation
    private let source: any DispatchSourceRead
    private let splitter: Mutex<LineSplitter>

    /// - Parameter group: Entered on init and left once the stream has finished.
    init(fileDescriptor fd: Int32, maxLineBytes: Int, queue: DispatchQueue, group: DispatchGroup) {
        let (stream, continuation) = AsyncStream<ProcessLine>.makeStream(bufferingPolicy: .unbounded)
        self.lines = stream
        self.continuation = continuation
        self.splitter = Mutex(LineSplitter(maxLineBytes: maxLineBytes))
        self.source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        group.enter()
        source.setEventHandler { [self] in
            readAvailable(fd)
        }
        source.setCancelHandler { [self] in
            if let last = splitter.withLock({ $0.finish() }) {
                continuation.yield(last)
            }
            continuation.finish()
            close(fd)
            group.leave()
        }
    }

    func start() {
        source.resume()
    }

    /// Stops reading immediately. Complete lines are already delivered; a pending partial line is delivered too.
    func forceClose() {
        source.cancel()
    }

    private func readAvailable(_ fd: Int32) {
        let chunkSize = 64 * 1024
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: chunkSize) { buffer in
            while !source.isCancelled {
                let count = read(fd, buffer.baseAddress, chunkSize)
                if count > 0 {
                    let lines = splitter.withLock { $0.append(UnsafeBufferPointer(rebasing: buffer[..<count])) }
                    for line in lines {
                        continuation.yield(line)
                    }
                } else if count == 0 {
                    source.cancel()
                    return
                } else if errno == EINTR {
                    continue
                } else if errno == EAGAIN {
                    return
                } else {
                    source.cancel()
                    return
                }
            }
        }
    }
}
