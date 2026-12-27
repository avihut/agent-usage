import Foundation

/// The lines of a newline-delimited file, plain or zstd-compressed, read a
/// bounded chunk at a time — neither the file nor its decompressed form is
/// ever held whole. Lines come out exactly as `Data.split(separator: 0x0A)`
/// would give them: empty lines dropped, a last unterminated line kept.
///
/// A failed stream ends the iteration early and records `failure`; a caller
/// that must not count half a file checks it once the loop ends (the partial
/// last line of a failed stream is never yielded).
final class LineReader: Sequence, IteratorProtocol {
    /// A longer line is skipped without being buffered: ~5× the longest line
    /// seen in a real agent session file (13.6 MB), and it bounds memory.
    static let defaultMaxLineBytes = 64 << 20
    private static let plainChunkSize = 1 << 20

    private let maxLineBytes: Int
    /// The next bytes of a plain file, at most as many as asked; none or nil
    /// at its end.
    private var read: ((Int) throws -> Data?)?
    private var decoder: ZstdDecoder?
    private(set) var failure: ZstdError?
    /// When set, a cancelled task's read ends at the next chunk with an
    /// `.unreadable("cancelled")` failure. Off for scans: a scan must never
    /// count a file it stopped reading.
    var stopsWhenCancelled = false

    private var chunk: [UInt8] = []
    private var cursor = 0
    /// A line spanning chunks. Peaks near 3× a long line (doubling growth,
    /// then the copy into Data) — bounded by the cap; building it as Data
    /// instead measured WORSE over a whole scan (280 MB vs 150 MB peak).
    private var pending: [UInt8] = []
    private var skippingLongLine = false
    private var finished = false

    // Where a plain file's next read can go on (`LiveFile`), counted in the
    // lines' own bytes.

    /// How many bytes before the last newline `tail` holds.
    static let tailBytes = 4096
    /// The byte after the last newline passed.
    private(set) var lineEnd = 0
    /// The byte after the last one read.
    private(set) var end = 0
    /// The bytes just before `lineEnd`; whole once the lines are over.
    private(set) var tail = Data()
    /// The line just given had no newline yet.
    private(set) var isInOpenLine = false
    /// The bytes just before the current chunk.
    private var before = Data()

    /// Nil when the file can't be opened. `compressed` selects the zstd
    /// path; nothing is sniffed from the content.
    init?(
        url: URL, compressed: Bool, limits: ZstdLimits = .standard,
        maxLineBytes: Int = defaultMaxLineBytes
    ) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        self.maxLineBytes = maxLineBytes
        if compressed {
            decoder = ZstdDecoder(source: ByteSource(handle: handle), limits: limits)
        } else {
            // Pooled per read, as in `ByteSource`.
            read = { count in try autoreleasepool { try handle.read(upToCount: count) } }
        }
    }

    /// A plain file from the byte after a newline on. `tail` is what stands
    /// before it, and `read` gives what stands after it.
    init(
        goingOnAt offset: Int, after tail: Data, maxLineBytes: Int,
        read: @escaping (Int) throws -> Data?
    ) {
        self.maxLineBytes = maxLineBytes
        self.read = read
        self.tail = tail
        before = tail
        lineEnd = offset
        end = offset
    }

    /// In-memory input (tests).
    init(
        data: Data, compressed: Bool, limits: ZstdLimits = .standard,
        maxLineBytes: Int = defaultMaxLineBytes
    ) {
        self.maxLineBytes = maxLineBytes
        if compressed {
            decoder = ZstdDecoder(source: ByteSource(data: data), limits: limits)
        } else {
            chunk = [UInt8](data)
            end = data.count
            finished = true
        }
    }

    func next() -> Data? {
        while true {
            if cursor < chunk.count {
                if let newline = newlineIndex() {
                    defer { cursor = newline + 1 }
                    lineEnd = end - chunk.count + newline + 1
                    if skippingLongLine {
                        skippingLongLine = false
                        continue
                    }
                    if pending.isEmpty {
                        guard newline > cursor, newline - cursor <= maxLineBytes else { continue }
                        return Data(chunk[cursor..<newline])
                    }
                    guard pending.count + (newline - cursor) <= maxLineBytes else {
                        pending = []
                        continue
                    }
                    pending.append(contentsOf: chunk[cursor..<newline])
                    defer { pending = [] }
                    return Data(pending)
                }
                // No newline in what's left: carry it into the next chunk.
                if !skippingLongLine {
                    if pending.count + (chunk.count - cursor) > maxLineBytes {
                        skippingLongLine = true
                        pending = []
                    } else {
                        pending.append(contentsOf: chunk[cursor...])
                    }
                }
                cursor = chunk.count
            }
            if finished {
                guard failure == nil, !skippingLongLine, !pending.isEmpty else { return nil }
                defer { pending = [] }
                isInOpenLine = true
                return Data(pending)
            }
            refill()
        }
    }

    /// The next newline at or after `cursor` in the current chunk — only the
    /// bytes not yet searched, so a long line stays linear.
    private func newlineIndex() -> Int? {
        chunk.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress, cursor < buffer.count,
                  let hit = memchr(base + cursor, 0x0A, buffer.count - cursor)
            else { return nil }
            return base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
        }
    }

    /// Keeps the bytes before the last newline, and before the next chunk.
    private func keepTail() {
        let cut = lineEnd - (end - chunk.count)
        func last(_ upTo: Int) -> Data {
            Data((before + chunk[Swift.max(0, upTo - Self.tailBytes)..<upTo]).suffix(Self.tailBytes))
        }
        if cut > 0 { tail = last(cut) }
        before = last(chunk.count)
    }

    private func refill() {
        if read != nil { keepTail() }
        chunk = []
        cursor = 0
        do throws(ZstdError) {
            if stopsWhenCancelled, Task.isCancelled { throw .unreadable("cancelled") }
            if decoder != nil {
                // Mutated in place: a local copy would share the decoder's
                // window and copy it on every block.
                if let bytes = try decoder?.next() { chunk = bytes } else { finished = true }
            } else if let read {
                let data: Data?
                do {
                    data = try read(Self.plainChunkSize)
                } catch {
                    throw .unreadable("read failed")
                }
                if let data, !data.isEmpty { chunk = [UInt8](data) } else { finished = true }
            } else {
                finished = true
            }
            end += chunk.count
        } catch {
            failure = error
            finished = true
            pending = []
        }
    }
}
