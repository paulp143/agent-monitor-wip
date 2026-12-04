import Foundation

/// One line from a child's stdout or stderr.
///
/// The bytes come from the pipe unchanged, without the trailing `\n` and without a `\r` directly before it.
/// Invalid UTF-8 is kept in `bytes`; `text` replaces it with U+FFFD.
public struct ProcessLine: Sendable, Hashable {
    /// Raw bytes of the line without the line terminator.
    public let bytes: Data
    /// `true` if the line exceeded the limit and only holds the first `maxLineBytes` bytes.
    /// The rest up to the next line terminator is discarded.
    public let isTruncated: Bool

    public init(bytes: Data, isTruncated: Bool = false) {
        self.bytes = bytes
        self.isTruncated = isTruncated
    }

    /// The line as text; invalid UTF-8 sequences are replaced with U+FFFD.
    public var text: String { String(decoding: bytes, as: UTF8.self) }
}

/// Splits a byte stream into lines, separated by `\n` (0x0A) only.
///
/// Deliberately not `AsyncLineSequence`: it also splits on `\r` and U+2028/U+2029,
/// which may appear unescaped inside JSON strings.
struct LineSplitter: Sendable {
    let maxLineBytes: Int
    private var buffer: [UInt8] = []
    /// After a truncated line, bytes are dropped until the next `\n`.
    private var discarding = false

    init(maxLineBytes: Int) {
        precondition(maxLineBytes > 0, "maxLineBytes must be positive")
        self.maxLineBytes = maxLineBytes
    }

    /// Takes new bytes and returns every line they complete.
    mutating func append(_ chunk: some Collection<UInt8>) -> [ProcessLine] {
        var lines: [ProcessLine] = []
        var rest = chunk[...]
        while let newline = rest.firstIndex(of: 0x0A) {
            appendSegment(rest[..<newline], into: &lines)
            if discarding {
                discarding = false
            } else {
                lines.append(Self.makeLine(buffer, truncated: false, stripCarriageReturn: true))
            }
            // Keep the buffer for normal lines, but release it after a very long one.
            if buffer.capacity > 1 << 20 { buffer = [] } else { buffer.removeAll(keepingCapacity: true) }
            rest = rest[rest.index(after: newline)...]
        }
        appendSegment(rest, into: &lines)
        return lines
    }

    /// Returns an incomplete last line (the stream ended without `\n`).
    mutating func finish() -> ProcessLine? {
        defer {
            buffer.removeAll()
            discarding = false
        }
        guard !discarding, !buffer.isEmpty else { return nil }
        return Self.makeLine(buffer, truncated: false, stripCarriageReturn: false)
    }

    private mutating func appendSegment(_ segment: some Collection<UInt8>, into lines: inout [ProcessLine]) {
        guard !discarding, !segment.isEmpty else { return }
        buffer.append(contentsOf: segment)
        if buffer.count > maxLineBytes {
            lines.append(Self.makeLine(buffer[..<maxLineBytes], truncated: true, stripCarriageReturn: false))
            buffer.removeAll(keepingCapacity: false)
            discarding = true
        }
    }

    private static func makeLine(_ bytes: some Collection<UInt8>, truncated: Bool, stripCarriageReturn: Bool) -> ProcessLine {
        var data = Data(bytes)
        if stripCarriageReturn, data.last == 0x0D {
            data.removeLast()
        }
        return ProcessLine(bytes: data, isTruncated: truncated)
    }
}
