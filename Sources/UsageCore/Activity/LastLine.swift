import Foundation

/// The last line of a file that says something, sought from the file's end
/// (docs/HARNESSES.md "Codex"). It gives what reading the file whole and
/// keeping the last hit gives, for the price of what stands behind the hit.
///
/// What a search found stays known: a file that didn't change isn't read
/// again, and one that only grew is searched back to where the last search
/// began. Whether what was read still stands is asked as in `LiveFile`.
struct LastLine<Hit: Sendable>: Sendable {
    /// The file, an offset, and how many bytes at most.
    typealias Read = (FileHandle, Int, Int) throws -> Data?

    enum Outcome {
        case hit(Hit)
        case nothing
        /// Not to be opened or read, or rewritten meanwhile: it vouches for
        /// nothing.
        case unreadable
    }

    private struct Rewritten: Error {}

    /// The last hit in the lines before `lineEnd`.
    private var hit: Hit?
    /// The byte after the last newline.
    private var lineEnd = 0
    /// The bytes just before `lineEnd`.
    private var tail = Data()
    private var status: FileStatus?
    /// Nothing was written while it was searched, so its time vouches for it.
    private var isSettled = false

    private var outcome: Outcome { hit.map(Outcome.hit) ?? .nothing }

    /// `maxLineBytes`: a longer line is passed over, as in `LineReader`.
    mutating func search(
        _ url: URL, maxLineBytes: Int = LineReader.defaultMaxLineBytes, firstChunk: Int = 1 << 16,
        read: @escaping Read = LineReader.plainRead, match: (Data) -> Hit?
    ) -> Outcome {
        // Asked of the open file: nothing can take its place after that.
        guard let handle = try? FileHandle(forReadingFrom: url), let found = FileStatus(handle)
        else { return .unreadable }
        if isSettled, status == found { return outcome }
        do {
            let stands = try hasOnlyGrown(handle, to: found, read: read)
            var lines = LinesFromEnd(
                end: found.size, floor: stands ? lineEnd : 0, chunk: firstChunk,
                maxLineBytes: maxLineBytes,
                read: { try read(handle, $0, $1) })
            var newest: Hit?
            while newest == nil, let line = try lines.next() { newest = match(line) }
            guard let left = FileStatus(handle), left == found || left.size > found.size
            else { return .unreadable }
            // No newline behind it yet: it counts, but it may still grow, so
            // nothing is remembered of it.
            if let newest, lines.isInOpenLine { return .hit(newest) }
            let end = lines.lineEnd ?? (stands ? lineEnd : 0)
            let from = max(0, end - LineReader.tailBytes)
            guard let before = try read(handle, from, end - from) ?? (end == 0 ? Data() : nil),
                  before.count == end - from
            else { return .unreadable }
            hit = newest ?? (stands ? hit : nil)
            lineEnd = end
            tail = before
            status = found
            isSettled = left == found
            return outcome
        } catch {
            return .unreadable
        }
    }

    /// As long as before but written since is no growth, and other bytes
    /// before the old end say that it was rewritten.
    private func hasOnlyGrown(_ handle: FileHandle, to found: FileStatus, read: Read) throws -> Bool {
        guard let status, status.identity == found.identity, found.size > status.size else { return false }
        return try tail.isEmpty || read(handle, lineEnd - tail.count, tail.count) == tail
    }

    /// The lines between two places in a file, the last one first.
    private struct LinesFromEnd {
        let floor: Int
        let maxLineBytes: Int
        let read: (Int, Int) throws -> Data?

        /// The byte after the last newline; nil when there is none above `floor`.
        private(set) var lineEnd: Int?
        /// The line just given has no newline yet.
        private(set) var isInOpenLine = false

        /// Where the part that was read begins.
        private var start: Int
        private var nextChunk: Int
        /// Its first bytes. They are read again with the part before it, so
        /// two versions of a file are never mixed (`LineReader`).
        private var seam = Data()
        private var chunk: [UInt8] = []
        /// How much of `chunk` hasn't been given yet, counted from its start.
        private var left = 0
        /// The later parts of a line that began in an earlier chunk, last
        /// part first, and how long they are together.
        private var parts: [Data] = []
        private var partsLength = 0
        private var isOver = false

        init(
            end: Int, floor: Int, chunk: Int, maxLineBytes: Int, read: @escaping (Int, Int) throws -> Data?
        ) {
            self.floor = floor
            self.maxLineBytes = maxLineBytes
            self.read = read
            start = end
            nextChunk = chunk
        }

        /// Empty lines are dropped, and one longer than the bound.
        mutating func next() throws -> Data? {
            while !isOver {
                let isOpen = lineEnd == nil
                let newline = chunk.withUnsafeBufferPointer { $0[..<left].lastIndex(of: 0x0A) }
                if newline == nil, start > floor {
                    keepPart()
                    try readOn()
                    continue
                }
                let line = take(from: newline.map { $0 + 1 } ?? 0)
                if let newline {
                    if isOpen { lineEnd = start + newline + 1 }
                    left = newline
                } else {
                    isOver = true
                }
                if let line {
                    isInOpenLine = isOpen
                    return line
                }
            }
            return nil
        }

        /// The line that begins at `first` in the chunk, with its later parts.
        private mutating func take(from first: Int) -> Data? {
            defer {
                parts = []
                partsLength = 0
            }
            let length = left - first + partsLength
            guard length > 0, length <= maxLineBytes else { return nil }
            var line = Data(chunk[first..<left])
            for part in parts.reversed() { line.append(part) }
            return line
        }

        private mutating func keepPart() {
            partsLength += left
            if partsLength > maxLineBytes { parts = [] } else { parts.append(Data(chunk[..<left])) }
            left = 0
        }

        private mutating func readOn() throws {
            let from = max(floor, start - nextChunk)
            nextChunk = min(nextChunk * 2, 1 << 20)
            let count = start - from
            guard let data = try read(from, count + seam.count), data.count == count + seam.count,
                  data.suffix(seam.count) == seam
            else { throw Rewritten() }
            chunk = [UInt8](data.prefix(count))
            seam = Data(data.prefix(LineReader.tailBytes))
            left = count
            start = from
        }
    }
}
