import Foundation

/// One local calendar day of Claude Code activity aggregated from transcripts.
public struct DailyActivity: Codable, Sendable, Equatable, Identifiable {
    public let day: Date
    public var tokens: Int
    public var messages: Int
    /// Prompt submissions from history.jsonl; can be nonzero while `tokens`
    /// is 0 when the day's transcripts were already cleaned up.
    public var prompts: Int
    /// The day's tokens attributed per raw model id; empty on prompt-only
    /// days. Sums to `tokens`.
    public var models: [String: TokenTally]

    public var id: Date { day }

    public init(
        day: Date, tokens: Int, messages: Int, prompts: Int = 0,
        models: [String: TokenTally] = [:]
    ) {
        self.day = day
        self.tokens = tokens
        self.messages = messages
        self.prompts = prompts
        self.models = models
    }
}

/// Everything one transcript scan yields: per-day totals for the heatmap,
/// the recent per-minute timeline for limit-window breakdowns, and the
/// per-session rollups for the sessions browser.
public struct TranscriptScan: Sendable, Equatable {
    public let daily: [DailyActivity]
    /// Sorted by minute; spans at most `TranscriptScanner.timelineRetention`.
    public let timeline: [TokenSlot]
    /// Sessions sorted by last activity, newest first. Empty for providers
    /// that don't reconstruct sessions.
    public let sessions: [SessionSummary]

    public init(
        daily: [DailyActivity], timeline: [TokenSlot],
        sessions: [SessionSummary] = []
    ) {
        self.daily = daily
        self.timeline = timeline
        self.sessions = sessions
    }
}

/// Read-only scanner over Claude Code's machine-local transcripts
/// (`~/.claude/projects/**/*.jsonl`), feeding the activity heatmap and the
/// sessions browser.
///
/// Constraints honored: never writes inside `~/.claude`, never touches
/// credential files, nothing leaves the machine. Its only artifact is an
/// mtime/size-keyed cache in this app's own Application Support directory so
/// unchanged transcript files aren't re-parsed on every scan.
/// A scan served from the previous run's parse cache, and when that run's
/// scan finished — what is published, labelled `cached`, until this run's
/// own scan lands.
public struct CachedScan: Sendable, Equatable {
    public let scan: TranscriptScan
    public let asOf: Date

    public init(scan: TranscriptScan, asOf: Date) {
        self.scan = scan
        self.asOf = asOf
    }
}

public struct TranscriptScanner: Sendable {
    let root: URL
    let cacheURL: URL
    let calendar: Calendar

    public init(root: URL, cacheDirectory: URL, calendar: Calendar = .current) {
        self.root = root
        self.cacheURL = cacheDirectory.appending(path: "activity-cache.json")
        self.calendar = calendar
    }

    /// Per-minute slots — the popover's model curves and per-window
    /// breakdowns — are kept as far back as the percent samples
    /// (`UsageHistory`'s 56 days), so every window the Current span can page
    /// back to draws BOTH its lines, not the percent trace alone. Trimming
    /// to this bound is what keeps minute-granularity slots from growing the
    /// cache without limit. (8 days through v0.90.0 — the panel's own frames
    /// never looked further back than a week; cached entries trimmed under
    /// that bound backfill once via `slotsTrimmed`.)
    public static let timelineRetention: TimeInterval = 56 * 86400

    /// v6 (0.85.0): a streamed call now counts its LARGEST record rather than
    /// its first, and advisor sub-calls count at all — every token and cost
    /// figure persisted under v5 undercounts. Bumping this discards older
    /// caches wholesale — one deliberate full reparse. THE NEXT BUMP must
    /// still read v6 for transcripts that are gone (docs/MEASUREMENT.md
    /// "Kept history"; Codex's scanner does this for its v2).
    private static let cacheVersion = 6

    /// Detail rows are bounded only defensively — the largest transcript on
    /// record yields ~1.4K rows; this cap exists for pathological files.
    static let detailRowCap = 20_000

    struct DayCount: Codable {
        var tokens: Int
        var messages: Int
        var models: [String: TokenTally] = [:]
    }

    /// The per-file half of a session. Persisted in the cache, so every field
    /// is a deliberate materialization decision (spec §10): `firstPrompt` is
    /// the ONE place scrubbed prompt text (≤ `PromptPreview.maxLength`) may
    /// persist — full message text never leaves the parser.
    struct SessionFileSummary: Codable, Equatable {
        var title: String?
        var firstPrompt: String?
        var cwd: String?
        var gitBranch: String?
        var entrypoint: String?
        var version: String?
        var start: Date?
        var end: Date?
        /// Activity runs stitched at parse time with the DEFAULT grace —
        /// cards can't honor a user grace below it; the detail page reparses
        /// the main file and can.
        var stretches: [DateInterval] = []
        var prompts: Int = 0
        var toolCalls: Int = 0
        var compactions: Int = 0

        var isEmpty: Bool {
            self == SessionFileSummary()
        }

        /// Widens the session's reach to include this moment.
        mutating func touch(_ date: Date) {
            if start.map({ date < $0 }) ?? true { start = date }
            if end.map({ date > $0 }) ?? true { end = date }
        }
    }

    struct FileEntry: Codable {
        let mtime: Double
        let size: Int
        let days: [String: DayCount]
        let slots: [TokenSlot]
        let session: SessionFileSummary?
        /// Every call this file contains, encoded by `encodeCalls` — ALWAYS
        /// the complete list, never narrowed by `excluded`, so ownership
        /// stays recomputable from cached entries alone.
        let calls: String
        /// Fingerprint of the exclusion set the aggregates above were built
        /// under; 0 when the file owned everything it holds. Compared against
        /// a freshly computed fingerprint to decide whether ownership moved
        /// since this entry was written.
        let excluded: UInt64
        /// The cutoff (epoch seconds) `slots` were last trimmed to — where
        /// this entry's minute timeline is complete from. Nil in entries
        /// written before v0.91.0, which were trimmed to the 8-day bound of
        /// their day. Read by `slotsTrimmed` so a LONGER retention can
        /// backfill a finished transcript, which mtime/size alone would
        /// never re-open.
        var slotsFrom: Double? = nil
    }

    /// One kept call's identity for the cross-file pass.
    struct CallKey: Sendable, Equatable {
        let hash: UInt64
        /// Token total with the high bit set when the record is NOT a
        /// sidechain echo, so one integer comparison ranks both dimensions at
        /// once: the parent's copy of a call outranks every echo, and among
        /// equals the larger record wins.
        let rank: UInt32

        init(hash: UInt64, tokens: Int, sidechain: Bool) {
            self.hash = hash
            let capped = UInt32(min(max(tokens, 0), 0x7FFF_FFFF))
            self.rank = sidechain ? capped : (capped | 0x8000_0000)
        }

        init(rawHash: UInt64, rawRank: UInt32) {
            self.hash = rawHash
            self.rank = rawRank
        }
    }

    /// FNV-1a. Deterministic across processes and runs, which `Hasher` is
    /// explicitly not — these hashes are persisted and compared between the
    /// daemon's writes and the CLI's reads.
    static func stableHash(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01B3
        }
        return hash
    }

    private static let hexDigits = Array("0123456789abcdef".utf8)

    /// 24 hex characters per call — 16 for the hash, 8 for the rank. One flat
    /// string rather than an array of objects: this is the largest thing in
    /// the cache by count, and JSON structure around every element would cost
    /// more than the payload.
    static func encodeCalls(_ calls: [CallKey]) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(calls.count * 24)
        for call in calls {
            var shift = 60
            while shift >= 0 {
                bytes.append(hexDigits[Int((call.hash >> UInt64(shift)) & 0xF)])
                shift -= 4
            }
            shift = 28
            while shift >= 0 {
                bytes.append(hexDigits[Int((call.rank >> UInt32(shift)) & 0xF)])
                shift -= 4
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func decodeCalls(_ blob: String) -> [CallKey] {
        let bytes = Array(blob.utf8)
        guard bytes.count % 24 == 0 else { return [] }
        var calls: [CallKey] = []
        calls.reserveCapacity(bytes.count / 24)
        var index = 0
        while index < bytes.count {
            var hash: UInt64 = 0
            var rank: UInt32 = 0
            var ok = true
            for offset in 0..<24 {
                let digit: UInt8
                switch bytes[index + offset] {
                case 0x30...0x39: digit = bytes[index + offset] - 0x30
                case 0x61...0x66: digit = bytes[index + offset] - 0x61 + 10
                default: ok = false; digit = 0
                }
                if offset < 16 {
                    hash = (hash << 4) | UInt64(digit)
                } else {
                    rank = (rank << 4) | UInt32(digit)
                }
            }
            guard ok else { return [] }
            calls.append(CallKey(rawHash: hash, rawRank: rank))
            index += 24
        }
        return calls
    }

    /// Order-independent, so a set's fingerprint never depends on iteration
    /// order. Zero for the empty set — the overwhelmingly common case, which
    /// is therefore free to compare.
    static func fingerprint(_ hashes: Set<UInt64>) -> UInt64 {
        var mixed: UInt64 = 0
        for hash in hashes {
            // Mix before combining, or XOR would cancel unrelated pairs.
            var value = hash &* 0xff51_afd7_ed55_8ccd
            value ^= value >> 33
            mixed ^= value
        }
        return mixed &+ UInt64(hashes.count)
    }

    private struct CacheFile: Codable {
        var version: Int
        var files: [String: FileEntry]
    }

    /// Synchronous and potentially slow on the first run — call off-main.
    /// `persistCache: false` is for out-of-process readers (usage-cli): they
    /// borrow the warm cache but must never race the app's writes.
    public func scan(now: Date = Date(), persistCache: Bool = true) -> TranscriptScan {
        scan(now: now, persistCache: persistCache, live: nil)
    }

    /// `live` is an engine's memory of the transcripts that are growing: of
    /// those only the new lines are read. Without it every changed one is read
    /// whole, and the result is the same.
    func scan(
        now: Date, persistCache: Bool = true, live: LiveFiles<TranscriptFold>?
    ) -> TranscriptScan {
        var turn = LiveFiles.Turn(live, now: now)
        func parse(_ url: URL, excluding: Set<UInt64> = []) -> FileParse? {
            turn.fold(of: url, empty: TranscriptFold(), maxLineBytes: Self.maxLineBytes)?
                .finish(excluding: excluding, days: dayFormatter)
        }
        let fileManager = FileManager.default
        let store = KeptTokenHistoryStore(cacheURL: cacheURL)
        // Before the cache: a save gives way to one made after this point.
        var opened = store.open(now: now)
        let cache = loadCache()
        let cutoff = now.addingTimeInterval(-Self.timelineRetention)
        var files: [String: FileEntry] = [:]
        /// Entries whose transcript no longer states them: deleted, or put
        /// back as an older copy.
        var gone: [String: FileEntry] = [:]

        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        let enumerator = fileManager.enumerator(at: root, includingPropertiesForKeys: keys)
        while let item = enumerator?.nextObject() as? URL {
            guard item.pathExtension == "jsonl" else { continue }
            let path = item.path
            guard let values = try? item.resourceValues(forKeys: Set(keys)),
                  let mtime = values.contentModificationDate?.timeIntervalSince1970,
                  let size = values.fileSize
            else { continue }
            let entry: FileEntry
            if let cached = cache.files[path], cached.mtime == mtime, cached.size == size,
               !slotsTrimmed(cached, cutoff: cutoff) {
                entry = cached
            } else if let parsed = parse(item) {
                entry = FileEntry(
                    mtime: mtime, size: size, days: parsed.days, slots: parsed.slots,
                    session: parsed.session, calls: Self.encodeCalls(parsed.calls), excluded: 0)
                if let cached = cache.files[path], Self.shrank(entry, from: cached) {
                    gone[path] = cached
                }
            } else {
                // Couldn't be read: what was known stands, under its old
                // stamp, and the next scan tries again. Never an empty entry
                // under today's stamp — a finished transcript would lose its
                // calls for good.
                files[path] = cache.files[path]
                continue
            }
            // Every pass re-trims, so slots age out of unchanged files too —
            // and stamps the bound it trimmed to.
            files[path] = FileEntry(
                mtime: entry.mtime, size: entry.size, days: entry.days,
                slots: entry.slots.filter { $0.t >= cutoff },
                session: entry.session, calls: entry.calls, excluded: entry.excluded,
                slotsFrom: cutoff.timeIntervalSince1970)
        }
        guard TranscriptPresence.canJudge(root: root, lastScan: opened.lastScan, now: now) else {
            // No root, no verdict: everything stands as last scanned.
            if persistCache { store.expire(opened, now: now) }
            return aggregate(files: trimmed(cache.files, to: cutoff), kept: opened.history)
        }
        for (path, entry) in cache.files where files[path] == nil {
            if TranscriptPresence.isGone(path) { gone[path] = entry } else { files[path] = entry }
        }
        keep(gone, cached: cache.files, live: files, in: &opened.history, cutoff: cutoff)

        // Second pass: exactly one file may count a call, so ownership is
        // settled across the whole corpus and the losers count again without
        // it (from memory when they are live).
        // A file that owns everything it holds fingerprints to 0 and is
        // untouched, which is all but a handful. A loser that can't be read
        // again keeps what it counted, as a record — and since that decides
        // who owns its calls, the rest settle once more.
        while true {
            let owners = Self.owners(of: files, beside: opened.history)
            var corrections: [String: FileEntry] = [:]
            var unreadable: [String] = []
            for (path, entry) in files {
                var disowned = Set<UInt64>()
                for call in Self.decodeCalls(entry.calls) where owners[call.hash] != path {
                    disowned.insert(call.hash)
                }
                let mark = Self.fingerprint(disowned)
                guard mark != entry.excluded else { continue }
                guard let parsed = parse(URL(fileURLWithPath: path), excluding: disowned)
                else {
                    unreadable.append(path)
                    continue
                }
                corrections[path] = FileEntry(
                    mtime: entry.mtime, size: entry.size, days: parsed.days,
                    slots: parsed.slots.filter { $0.t >= cutoff }, session: parsed.session,
                    calls: Self.encodeCalls(parsed.calls), excluded: mark,
                    slotsFrom: cutoff.timeIntervalSince1970)
            }
            files.merge(corrections) { $1 }
            if unreadable.isEmpty { break }
            for path in unreadable { files[path] = nil }
            keep(
                cache.files.filter { unreadable.contains($0.key) }, cached: cache.files,
                live: files, in: &opened.history, cutoff: cutoff)
        }
        opened.history.dropCovered(by: Self.returned(files, in: opened.history))
        turn.end { files[$0] != nil }

        if persistCache,
           let data = try? JSONEncoder().encode(CacheFile(version: Self.cacheVersion, files: files)) {
            store.save(opened, cache: data, now: now)
        }

        return aggregate(files: files, kept: opened.history)
    }

    private func trimmed(_ files: [String: FileEntry], to cutoff: Date) -> [String: FileEntry] {
        files.mapValues { entry in
            FileEntry(
                mtime: entry.mtime, size: entry.size, days: entry.days,
                slots: entry.slots.filter { $0.t >= cutoff },
                session: entry.session, calls: entry.calls, excluded: entry.excluded,
                slotsFrom: cutoff.timeIntervalSince1970)
        }
    }

    /// When the last complete scan was saved.
    public var savedScanAt: Date? { KeptTokenHistoryStore(cacheURL: cacheURL).savedAt }

    /// The previous complete scan's result exactly as its cache saved it —
    /// no stat, no parse, no write (2026-11-21). What a starting host
    /// publishes at once, while the full re-validation (tens of seconds to
    /// minutes on a loaded Mac) runs behind it. Its age is the cache file's
    /// mtime: when that scan finished. Minute slots older than the timeline's
    /// retention are dropped against `now`, as a scan would; the days are
    /// what they were. Nil when there is no usable cache.
    public func cachedScan(now: Date = Date()) -> CachedScan? {
        // Before the cache: a save in between shows as a newer time.
        guard let asOf = savedScanAt else { return nil }
        let kept = KeptTokenHistoryStore(cacheURL: cacheURL).open(now: now).history
        guard let cache = savedCache(), !(cache.files.isEmpty && kept.records.isEmpty)
        else { return nil }
        let files = trimmed(cache.files, to: now.addingTimeInterval(-Self.timelineRetention))
        return CachedScan(scan: aggregate(files: files, kept: kept), asOf: asOf)
    }

    /// Per-file entries, and what is kept of deleted ones → the day totals,
    /// the minute timeline and the sessions (live transcripts only): the
    /// half of a scan that never touches the disk.
    private func aggregate(
        files: [String: FileEntry], kept: KeptTokenHistory
    ) -> TranscriptScan {
        var totals: [String: DayCount] = [:]
        var slotTotals: [SlotKey: TokenTally] = [:]
        let remainders = kept.remainders(live: Self.returned(files, in: kept)).map { record in
            (days: record.days.mapValues { day in
                DayCount(
                    tokens: day.models.values.reduce(0) { $0 + $1.total },
                    messages: day.messages, models: day.models)
            }, slots: record.slots)
        }
        for entry in files.values.map({ (days: $0.days, slots: $0.slots) }) + remainders {
            for (day, count) in entry.days {
                var total = totals[day] ?? DayCount(tokens: 0, messages: 0)
                total.tokens += count.tokens
                total.messages += count.messages
                for (model, tally) in count.models {
                    var merged = total.models[model] ?? TokenTally()
                    merged.add(tally)
                    total.models[model] = merged
                }
                totals[day] = total
            }
            // Concurrent sessions can land in the same minute — merge them.
            for slot in entry.slots {
                var tally = slotTotals[SlotKey(t: slot.t, model: slot.model)] ?? TokenTally()
                tally.add(slot.tally)
                slotTotals[SlotKey(t: slot.t, model: slot.model)] = tally
            }
        }

        let formatter = dayFormatter
        let daily = totals
            .compactMap { key, count -> DailyActivity? in
                guard let date = formatter.date(from: key) else { return nil }
                return DailyActivity(
                    day: date, tokens: count.tokens, messages: count.messages,
                    models: count.models)
            }
            .sorted { $0.day < $1.day }
        let timeline = slotTotals
            .map { TokenSlot(t: $0.key.t, model: $0.key.model, tally: $0.value) }
            .sorted { ($0.t, $0.model) < ($1.t, $1.model) }
        return TranscriptScan(
            daily: daily, timeline: timeline, sessions: Self.mergeSessions(files: files))
    }

    /// Full parse of one listed session — the main file AND its subagent
    /// files, all fresh from disk (no cache involved, so nothing here can lag
    /// the sidebar's numbers). Subagent API calls join the rows flagged and
    /// time-interleaved: the running ledger must reach the session's whole
    /// spend, or the chart trails the card by exactly the subagents' cost.
    /// Nil when the id is unknown, the transcript left the disk, or the
    /// surrounding task was cancelled.
    /// Synchronous and slow on multi-MB sessions — call off-main.
    public func sessionDetail(id: String) -> SessionDetail? {
        guard let url = findTranscript(id: id) else { return nil }
        guard let session = parseSession(at: url, id: id, collectRows: true) else { return nil }
        let mainEntry = Self.freshEntry(session.main)

        // (source, ordinal) breaks timestamp ties deterministically: main
        // rows first, then parts in stable path order, each in file order.
        struct PendingRow {
            let t: Date
            let kind: SessionEvent.Kind
            let subagent: Bool
            let source: Int
            let ordinal: Int
        }
        var pending = session.main.rows.map {
            PendingRow(t: $0.t, kind: $0.kind, subagent: false, source: 0, ordinal: $0.id)
        }
        var truncated = session.main.truncated
        var partEntries: [FileEntry] = []
        for (index, part) in session.parts.enumerated() {
            partEntries.append(Self.freshEntry(part))
            truncated = truncated || part.truncated
            for row in part.rows {
                pending.append(PendingRow(
                    t: row.t, kind: row.kind, subagent: true,
                    source: index + 1, ordinal: row.id))
            }
        }
        guard let summary = Self.buildSummary(id: id, main: mainEntry, parts: partEntries)
        else { return nil }

        pending.sort { ($0.t, $0.source, $0.ordinal) < ($1.t, $1.source, $1.ordinal) }
        if pending.count > Self.detailRowCap {
            pending.removeLast(pending.count - Self.detailRowCap)
            truncated = true
        }
        var rows = pending.enumerated().map { index, row in
            SessionEvent(id: index, t: row.t, kind: row.kind, subagent: row.subagent)
        }
        if truncated {
            rows.append(SessionEvent(
                id: rows.count, t: summary.end,
                kind: .command(name: "… breakdown truncated")))
        }
        return SessionDetail(summary: summary, rows: rows)
    }

    /// One session's whole spend, summarized fresh from a transcript at an
    /// explicit path — `sessionDetail`'s first half without the row
    /// collection and without the `findTranscript` walk. This is how a
    /// transcript OUTSIDE this scanner's root (another config dir's
    /// `projects` tree, which the daemon never indexes) gets priced with the
    /// same parser and the same ownership rule as everything the app shows.
    /// The id is the filename's stem; the subagent parts are looked up
    /// beside it exactly as the scan does. Nil when the file isn't a
    /// transcript that produced any call or prompt. Reads only; nothing is
    /// cached.
    public func sessionSummary(at url: URL) -> SessionSummary? {
        guard url.pathExtension == "jsonl" else { return nil }
        let id = url.deletingPathExtension().lastPathComponent
        guard !id.isEmpty, FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        guard let session = parseSession(at: url, id: id, collectRows: false) else { return nil }
        return Self.buildSummary(
            id: id, main: Self.freshEntry(session.main), parts: session.parts.map(Self.freshEntry))
    }

    /// Main transcript plus every subagent part, parsed fresh from disk. The
    /// parent's copy of a call owns it; the echoes in its subagent
    /// transcripts are excluded as they're read, so a ledger over the result
    /// reaches the session's spend exactly once. Nil on cancellation.
    private func parseSession(
        at url: URL, id: String, collectRows: Bool
    ) -> (main: FileParse, parts: [FileParse])? {
        guard let main = parseFile(url, collectRows: collectRows) else { return nil }
        var claimed = Set(main.calls.map(\.hash))
        var parts: [FileParse] = []
        for partURL in subagentFiles(of: url, id: id) {
            if Task.isCancelled { return nil }
            guard let part = parseFile(partURL, collectRows: collectRows, excluding: claimed) else {
                if Task.isCancelled { return nil }
                continue
            }
            claimed.formUnion(part.calls.map(\.hash))
            parts.append(part)
        }
        return (main, parts)
    }

    /// A cache-shaped entry for a parse that never touches the cache —
    /// `buildSummary` reads entries, and a fresh parse has no mtime, size or
    /// slots worth carrying.
    private static func freshEntry(_ parse: FileParse) -> FileEntry {
        FileEntry(
            mtime: 0, size: 0, days: parse.days, slots: [], session: parse.session,
            calls: "", excluded: 0)
    }

    /// The session's subagent transcripts on disk right now, in stable path
    /// order. Empty when the directory doesn't exist.
    private func subagentFiles(of mainURL: URL, id: String) -> [URL] {
        let directory = mainURL.deletingLastPathComponent()
            .appending(path: "\(id)/subagents")
        guard let enumerator = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: nil)
        else { return [] }
        var files: [URL] = []
        while let item = enumerator.nextObject() as? URL {
            if item.pathExtension == "jsonl" { files.append(item) }
        }
        return files.sorted { $0.path < $1.path }
    }

    /// The transcript lives one level under a project directory, so ~80
    /// stats find it without a tree walk (cheaper than decoding the cache
    /// for its path keys).
    private func findTranscript(id: String) -> URL? {
        let fileManager = FileManager.default
        let direct = root.appending(path: "\(id).jsonl")
        if fileManager.fileExists(atPath: direct.path) { return direct }
        guard let projects = try? fileManager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return nil }
        for directory in projects {
            let candidate = directory.appending(path: "\(id).jsonl")
            if fileManager.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    // MARK: - Session merge

    /// Groups per-file cache entries into sessions. Classification is pure
    /// path math: everything under `<uuid>/subagents/` (including
    /// `subagents/workflows/wf_*/`) is a part of session `<uuid>`; top-level
    /// files ARE their session. Nothing role-related persists in the cache.
    private static func mergeSessions(files: [String: FileEntry]) -> [SessionSummary] {
        var mains: [String: FileEntry] = [:]
        var parts: [String: [FileEntry]] = [:]
        for (path, entry) in files {
            if let range = path.range(of: "/subagents/") {
                let parentDir = String(path[..<range.lowerBound])
                let id = URL(fileURLWithPath: parentDir).lastPathComponent
                parts[id, default: []].append(entry)
            } else {
                let id = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
                mains[id] = entry
            }
        }
        // Orphan part groups (main swept, directory lingering) have no
        // identity and are dropped with their mains-less keys.
        var sessions: [SessionSummary] = []
        for (id, main) in mains {
            if let summary = buildSummary(id: id, main: main, parts: parts[id] ?? []) {
                sessions.append(summary)
            }
        }
        return sessions.sorted { $0.end > $1.end }
    }

    private static func buildSummary(
        id: String, main: FileEntry, parts: [FileEntry]
    ) -> SessionSummary? {
        guard let mainMeta = main.session else { return nil }
        let group = [main] + parts

        var apiCalls = 0
        var models: [String: TokenTally] = [:]
        for entry in group {
            for count in entry.days.values {
                // DayCount.messages counts exactly the calls kept after
                // dedup, advisor sub-calls among them — the API-call count,
                // derived instead of stored twice.
                apiCalls += count.messages
                for (model, tally) in count.models {
                    var merged = models[model] ?? TokenTally()
                    merged.add(tally)
                    models[model] = merged
                }
            }
        }

        let metas = group.compactMap(\.session)
        let prompts = metas.reduce(0) { $0 + $1.prompts }
        // Metadata-only stubs and husks don't list.
        guard apiCalls > 0 || prompts > 0 else { return nil }
        guard let start = metas.compactMap(\.start).min(),
              let end = metas.compactMap(\.end).max()
        else { return nil }

        let kind: SessionKind =
            (mainMeta.entrypoint == nil || mainMeta.entrypoint == "cli")
            ? .interactive : .background
        let stretches = unionIntervals(metas.flatMap(\.stretches))
        return SessionSummary(
            id: id,
            title: mainMeta.title ?? mainMeta.firstPrompt ?? String(id.prefix(8)),
            projectPath: mainMeta.cwd,
            gitBranch: mainMeta.gitBranch,
            agentVersion: mainMeta.version,
            kind: kind,
            start: start,
            end: end,
            activeSeconds: stretches.reduce(0) { $0 + $1.duration },
            prompts: prompts,
            apiCalls: apiCalls,
            toolCalls: metas.reduce(0) { $0 + $1.toolCalls },
            subagentCount: parts.count,
            compactions: metas.reduce(0) { $0 + $1.compactions },
            models: models,
            stretches: stretches)
    }

    /// Merges possibly-overlapping stretches into chronological disjoint
    /// runs. A sweep-union, NOT a stitch over the concatenation — subagents
    /// run concurrently with their parent, and summing (or stitching, which
    /// requires non-overlapping input) would double-count parallel bursts.
    /// The merged list is both the card's `activeSeconds` (summed) and the
    /// audit strip's nubs.
    private static func unionIntervals(_ stretches: [DateInterval]) -> [DateInterval] {
        guard !stretches.isEmpty else { return [] }
        let sorted = stretches.sorted { $0.start < $1.start }
        var merged: [DateInterval] = []
        var runStart = sorted[0].start
        var runEnd = sorted[0].end
        for stretch in sorted.dropFirst() {
            if stretch.start <= runEnd {
                if stretch.end > runEnd { runEnd = stretch.end }
            } else {
                merged.append(DateInterval(start: runStart, end: runEnd))
                runStart = stretch.start
                runEnd = stretch.end
            }
        }
        merged.append(DateInterval(start: runStart, end: runEnd))
        return merged
    }

    struct SlotKey: Hashable {
        let t: Date
        let model: String
    }

    var dayFormatter: DateFormatter { KeptTokenHistory.dayFormatter(calendar) }

    /// A cache hit whose minute slots were trimmed under a SHORTER retention
    /// than today's: the bound it was last trimmed to (`slotsFrom`) lies
    /// after the current cutoff, and it recorded calls in the stretch
    /// between. Such an entry re-parses once despite matching mtime/size — a
    /// finished transcript never changes on its own, so nothing else would
    /// ever restore the slots a longer retention now wants. An entry without
    /// the marker was trimmed to the pre-v0.91.0 8-day bound of its day. A
    /// quiet stretch is not worth a parse: the entry is re-stamped as-is.
    private func slotsTrimmed(_ entry: FileEntry, cutoff: Date) -> Bool {
        let trimmedTo = entry.slotsFrom.map { Date(timeIntervalSince1970: $0) }
            ?? cutoff.addingTimeInterval(Self.timelineRetention - 8 * 86400)
        guard trimmedTo > cutoff.addingTimeInterval(1) else { return false }
        let formatter = dayFormatter
        return entry.days.contains { day, count in
            guard count.messages > 0, let start = formatter.date(from: day) else { return false }
            let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start
            return end > cutoff && start < trimmedTo
        }
    }

    private func loadCache() -> CacheFile {
        savedCache() ?? CacheFile(version: Self.cacheVersion, files: [:])
    }

    /// The cache on disk, when it is one this build can use.
    private func savedCache() -> CacheFile? {
        guard let data = try? Data(contentsOf: cacheURL),
              let cache = try? JSONDecoder().decode(CacheFile.self, from: data),
              cache.version == Self.cacheVersion
        else { return nil }
        return cache
    }
}
