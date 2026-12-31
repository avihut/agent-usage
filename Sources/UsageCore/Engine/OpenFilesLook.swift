import Foundation

/// What macOS doesn't tell: `AgentActivityWatcher` hears of a write when the
/// file is CLOSED, and some agents keep a session's file open for as long as
/// the session runs (`LocalActivitySource.filesKeptOpen`). Without a notice
/// nothing was scanned, and the pace decayed as if nobody worked, so the
/// limits came late too. So once a minute the engine asks those files when
/// they were last written, and a new write counts like a notice.
///
/// The date alone: every write moves it, and nothing has to be remembered per
/// file. No file is opened. The rule is here, without a clock of its own; the
/// engine owns the timer (`UsageEngine+OpenFiles`).
struct OpenFilesLook: Sendable {
    /// As often as a scan may run at most: more often would gain nothing.
    static let spacing = ActivityScanThrottle.spacing
    /// How many files are asked each time, the newest ones.
    static let limit = 2_000
    /// How often all of them are: any old session can be continued.
    static let relistAfter: TimeInterval = 600

    struct List: Sendable, Equatable {
        let paths: [String]
        let at: Date
    }

    struct Answer: Sendable, Equatable {
        let list: List
        let newestWrite: Date?
    }

    /// Nil: to be listed anew.
    private(set) var list: List?
    /// Writes up to here are counted: by the engine's start, a notice or a look.
    private(set) var countedUntil: Date
    /// How often macOS reported a change, for a notice that comes during a look.
    private var notices = 0

    init(startedAt: Date) { countedUntil = startedAt }

    /// Asks the files. Up to thousands of them: off the main actor.
    func ask(_ files: () -> [URL], limit: Int = OpenFilesLook.limit, clock: () -> Date) -> Answer {
        let began = clock()
        if let list, (0..<Self.relistAfter).contains(began.timeIntervalSince(list.at)) {
            return Answer(list: list, newestWrite: Self.newest(list.paths.compactMap(Self.written), at: clock()))
        }
        let dated = files().compactMap { url in Self.written(url.path).map { (path: url.path, date: $0) } }
        let newest = dated.sorted { $0.date > $1.date }.prefix(limit)
        return Answer(
            list: List(paths: newest.map(\.path), at: began),
            newestWrite: Self.newest(dated.map(\.date), at: clock()))
    }

    /// Takes the answer in and returns the write nobody has counted yet.
    /// `asked` is this look as it was when it asked.
    mutating func land(_ answer: Answer, asked: OpenFilesLook, now: Date) -> Date? {
        list = asked.notices == notices ? answer.list : nil
        // The clock was set back: what is written now still counts.
        countedUntil = min(countedUntil, now)
        return answer.newestWrite.flatMap { $0 > countedUntil ? $0 : nil }
    }

    /// The agent's activity was counted, and a scan that starts now reads
    /// everything written so far. `reported`: by macOS, so files may have come
    /// or gone.
    mutating func noteActivity(at now: Date, reported: Bool) {
        countedUntil = now
        guard reported else { return }
        notices += 1
        list = nil
    }

    /// A date in the future is no write: it would count at every look.
    static func newest(_ dates: [Date], at now: Date) -> Date? {
        dates.filter { $0 <= now }.max()
    }

    static func written(_ path: String) -> Date? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        let time = info.st_mtimespec
        return Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9)
    }
}
