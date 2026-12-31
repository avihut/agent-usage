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
    /// The file, an offset, and how many bytes at most.
    typealias Read = @Sendable (FileHandle, Int, Int) throws -> Data?

    private let empty: Fold
    /// Every line that ended in a newline.
    private var fold: Fold
    /// What stood after the last newline: half a line, or one whose newline
    /// is still to come. Counted, and read again next time.
    private var openLine: Data?
    private var identity: FileStatus.Identity?
    /// The byte after the last newline, where reading goes on.
    private var lineEnd = 0
    /// Where the last read ended.
    private var readEnd = 0
    /// The bytes just before `lineEnd`.
    private var tail = Data()
    /// The file's time while it held exactly what was read; nil when it was
    /// written to while it was read.
    private var modified: timespec?
    private(set) var written = Date.distantPast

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
        stopsWhenCancelled: Bool = false, read: @escaping Read = LineReader.plainRead
    ) -> Bool {
        // Asked of the open file: nothing can take its place after that.
        guard let handle = try? FileHandle(forReadingFrom: url), let found = FileStatus(handle)
        else { return false }
        func goOn() -> Bool {
            let lines = LineReader(
                goingOnAt: lineEnd, after: tail, maxLineBytes: maxLineBytes,
                read: { try read(handle, $0, $1) })
            lines.stopsWhenCancelled = stopsWhenCancelled
            return feed(lines, of: handle, found: found)
        }
        if identity == found.identity {
            if found.size == readEnd, let modified, modified == found.modified { return true }
            // As long as before but written since is no growth. And bytes
            // before the old end that aren't the ones that were read say the
            // file was rewritten in place, or a line taken out further up:
            // everything after it has moved.
            if found.size > readEnd, goOn() { return true }
        }
        self = LiveFile(empty: empty)
        return goOn()
    }

    /// False when the lines ended early or had changed: nothing of this
    /// state may be used then.
    private mutating func feed(_ lines: LineReader, of handle: FileHandle, found: FileStatus) -> Bool {
        let decoder = JSONDecoder()
        openLine = nil
        for line in lines {
            if lines.isInOpenLine { openLine = line } else { fold.feed(line, decoder: decoder) }
        }
        // Less than the file said it holds: cut short, by whoever.
        guard lines.failure == nil, lines.end >= found.size, let left = FileStatus(handle)
        else { return false }
        identity = found.identity
        lineEnd = lines.lineEnd
        readEnd = lines.end
        tail = lines.tail
        // Its time vouches for the bytes only if nothing was written meanwhile.
        modified = left.size == readEnd && left.modified == found.modified ? left.modified : nil
        written = left.written
        return true
    }
}

/// What the system says of an open file.
struct FileStatus: Sendable, Equatable {
    struct Identity: Sendable, Equatable {
        let device: dev_t
        let inode: ino_t
    }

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

    static func == (one: FileStatus, other: FileStatus) -> Bool {
        one.identity == other.identity && one.size == other.size && one.modified == other.modified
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
    /// What all of them together may weigh between scans. The rest is read
    /// whole.
    static var defaultBudget: Int { 64 << 20 }

    private let held = Mutex<[String: LiveFile<Fold>]>([:])
    private let budget: Int
    private let read: LiveFile<Fold>.Read

    init(budget: Int = defaultBudget, read: @escaping LiveFile<Fold>.Read = LineReader.plainRead) {
        self.budget = budget
        self.read = read
    }

    /// Whose state is held right now.
    var paths: Set<String> { held.withLock { Set($0.keys) } }

    /// One scan's turn. It takes the files out, so that nothing is copied
    /// when they go on, and `end` puts back what is worth holding. A turn
    /// that isn't ended costs a whole read of each, never a wrong number.
    struct Turn {
        private let owner: LiveFiles?
        private let since: Date
        private var files: [String: LiveFile<Fold>]

        init(_ owner: LiveFiles?, now: Date) {
            self.owner = owner
            since = now.addingTimeInterval(-LiveFiles.span)
            files = owner?.held.withLock { held in
                defer { held = [:] }
                return held
            } ?? [:]
        }

        /// The file as it stands now, nil when it can't be read.
        mutating func fold(
            of url: URL, empty: Fold, maxLineBytes: Int = LineReader.defaultMaxLineBytes
        ) -> Fold? {
            var file = files.removeValue(forKey: url.path) ?? LiveFile(empty: empty)
            let isRead = file.update(
                from: url, maxLineBytes: maxLineBytes, read: owner?.read ?? LineReader.plainRead)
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
            owner.held.withLock { [kept] held in held = kept }
        }
    }
}
