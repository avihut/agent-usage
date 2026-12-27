import Darwin
import Foundation
import Synchronization

/// What a file's lines add up to so far: takes one line at a time, so a file
/// that only grew goes on where it stopped.
protocol LineFold: Sendable {
    mutating func feed(_ line: Data, decoder: JSONDecoder)
    /// About how many bytes it holds in memory.
    var weight: Int { get }
}

/// A line-by-line file read so far, and how to tell that what was read still
/// stands (docs/MEASUREMENT.md "Reading only what was appended").
///
/// A whole read is the same thing begun with nothing: there is one way to
/// read a file, not two.
struct LiveFile<Fold: LineFold>: Sendable {
    typealias Read = @Sendable (FileHandle, Int) throws -> Data?

    /// How a chunk is read. Pooled per read, as in `ByteSource`.
    static var plainRead: Read {
        { handle, count in try autoreleasepool { try handle.read(upToCount: count) } }
    }

    private let empty: Fold
    /// Every line that ended in a newline.
    private var fold: Fold
    /// What stood after the last newline: half a line, or one whose newline
    /// is still to come. Counted, and read again next time.
    private var openLine: Data?
    private var identity: Identity?
    /// The byte after the last newline, where reading goes on.
    private var lineEnd = 0
    /// Where the last read ended.
    private var readEnd = 0
    /// The bytes just before `lineEnd`.
    private var tail = Data()
    /// The file's time while it held exactly what was read; nil when it had
    /// grown again before the read was over.
    private var modified: timespec?
    private(set) var written = Date.distantPast
    /// What the last `update` read from the disk.
    private(set) var bytesRead = 0

    init(empty: Fold) {
        self.empty = empty
        fold = empty
    }

    /// Everything read, the last line included when it has no newline yet.
    var current: Fold {
        guard let openLine else { return fold }
        var ended = fold
        ended.feed(openLine, decoder: JSONDecoder())
        return ended
    }

    var weight: Int { fold.weight + (openLine?.count ?? 0) + tail.count }

    /// Reads what the file holds beyond what was read, or all of it when what
    /// was read no longer stands. False when it can't be read: this state is
    /// then worth nothing.
    mutating func update(
        from url: URL, maxLineBytes: Int = LineReader.defaultMaxLineBytes,
        stopsWhenCancelled: Bool = false, read: @escaping Read = plainRead
    ) -> Bool {
        bytesRead = 0
        // Asked of the open file: nothing can take its place after that.
        guard let handle = try? FileHandle(forReadingFrom: url), let found = Status(handle)
        else { return false }
        let goesOn = identity == found.identity
        if goesOn, found.size == readEnd, let modified, modified == found.modified { return true }
        // As long as before but written since is no growth: read it all.
        if !(goesOn && found.size > readEnd && stillEnds(in: handle, read: read)) {
            let checked = bytesRead
            self = LiveFile(empty: empty)
            bytesRead = checked
        }
        guard (try? handle.seek(toOffset: UInt64(lineEnd))) != nil else { return false }

        let lines = LineReader(
            goingOnAt: lineEnd, after: tail, maxLineBytes: maxLineBytes,
            read: { try read(handle, $0) })
        lines.stopsWhenCancelled = stopsWhenCancelled
        let decoder = JSONDecoder()
        openLine = nil
        for line in lines {
            if lines.isInOpenLine { openLine = line } else { fold.feed(line, decoder: decoder) }
        }
        bytesRead += lines.end - lineEnd
        // Less than the file said it holds: cut short, by whoever.
        guard lines.failure == nil, lines.end >= found.size, let left = Status(handle)
        else { return false }
        identity = found.identity
        lineEnd = lines.lineEnd
        readEnd = lines.end
        tail = lines.tail
        modified = left.size == readEnd ? left.modified : nil
        written = left.written
        return true
    }

    /// Whether the bytes before the last newline are the ones that were read.
    /// A file rewritten in place, or with a line taken out further up, has
    /// others there: everything after the change has moved.
    private mutating func stillEnds(in handle: FileHandle, read: Read) -> Bool {
        guard (try? handle.seek(toOffset: UInt64(lineEnd - tail.count))) != nil else { return false }
        var found = Data()
        while found.count < tail.count {
            guard let more = try? read(handle, tail.count - found.count), !more.isEmpty
            else { return false }
            bytesRead += more.count
            found.append(more)
        }
        return found == tail
    }

    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    private struct Status {
        let identity: Identity
        let size: Int
        let modified: timespec
        var written: Date {
            Date(timeIntervalSince1970: Double(modified.tv_sec) + Double(modified.tv_nsec) / 1e9)
        }

        init?(_ handle: FileHandle) {
            var info = stat()
            guard fstat(handle.fileDescriptor, &info) == 0 else { return nil }
            identity = Identity(device: info.st_dev, inode: info.st_ino)
            size = Int(info.st_size)
            modified = info.st_mtimespec
        }
    }
}

private func == (one: timespec, other: timespec) -> Bool {
    one.tv_sec == other.tv_sec && one.tv_nsec == other.tv_nsec
}

/// The files an engine follows while they grow, held in its memory between
/// scans and nowhere else. A face and usage-cli have none and read whole.
final class LiveFiles<Fold: LineFold>: Sendable {
    /// A file not written for this long is let go. When it grows after all,
    /// it is read whole once.
    static var span: TimeInterval { 3600 }
    /// What all of them together may weigh. The rest is read whole.
    static var defaultBudget: Int { 64 << 20 }

    private struct State {
        var files: [String: LiveFile<Fold>] = [:]
        var bytesRead = 0
    }

    private let state = Mutex(State())
    private let budget: Int
    private let read: LiveFile<Fold>.Read

    init(budget: Int = defaultBudget, read: @escaping LiveFile<Fold>.Read = LiveFile<Fold>.plainRead) {
        self.budget = budget
        self.read = read
    }

    /// Whose state is held right now, and what was read since the start.
    var paths: Set<String> { state.withLock { Set($0.files.keys) } }
    var bytesRead: Int { state.withLock { $0.bytesRead } }

    /// One scan's turn. It takes the files out, so that nothing is copied
    /// when they go on, and `end` puts back what is worth holding. A turn
    /// that isn't ended costs a whole read of each, never a wrong number.
    struct Turn {
        private let owner: LiveFiles?
        private let since: Date
        private var files: [String: LiveFile<Fold>]
        private var bytesRead = 0

        init(_ owner: LiveFiles?, now: Date) {
            self.owner = owner
            since = now.addingTimeInterval(-LiveFiles.span)
            files = owner?.state.withLock { state in
                defer { state.files = [:] }
                return state.files
            } ?? [:]
        }

        /// The file as it stands now, nil when it can't be read.
        mutating func fold(
            of url: URL, empty: Fold, maxLineBytes: Int = LineReader.defaultMaxLineBytes
        ) -> Fold? {
            var file = files.removeValue(forKey: url.path) ?? LiveFile(empty: empty)
            let isRead = file.update(
                from: url, maxLineBytes: maxLineBytes, read: owner?.read ?? LiveFile<Fold>.plainRead)
            bytesRead += file.bytesRead
            guard isRead else { return nil }
            if owner != nil, file.written >= since { files[url.path] = file }
            return file.current
        }

        /// `isLive` tells the files the scan still counts from the ones that
        /// are gone.
        func end(isLive: (String) -> Bool) {
            guard let owner else { return }
            var room = owner.budget
            var kept: [String: LiveFile<Fold>] = [:]
            let recent = files.filter { $0.value.written >= since && isLive($0.key) }
            for (path, file) in recent.sorted(by: { $0.value.written > $1.value.written })
            where file.weight <= room {
                room -= file.weight
                kept[path] = file
            }
            owner.state.withLock { [kept, bytesRead] state in
                state.files = kept
                state.bytesRead += bytesRead
            }
        }
    }
}
