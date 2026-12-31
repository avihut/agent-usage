import Foundation

/// What a face that renders another process's digest does for its activity:
/// READ the scan the engine saved, and scan for itself only when that can't
/// be had (2026-12-27: the app used to follow every digest with a whole scan
/// of its own, right after the engine had done the same one).
///
/// The engine saves its scan, then publishes, so a digest that reports a scan
/// always finds it on disk. The saved file's time says which scan it is: a
/// new time is read at once while somebody looks, and otherwise at most every
/// `restingSpacing`; the same time is never read twice. `ActivityFollower` runs
/// the steps; this decides, and is pure so the decisions are unit-tested.
///
/// An account NO ENGINE RUNS FOR (switched off, dormant) is read the same way,
/// but scanned only when somebody looks at it: its digests say nothing new, and
/// each used to start a whole scan that hardly anybody saw.
struct SavedScanFollower: Equatable {
    /// The least time between two scans of the face's own.
    static let spacing: TimeInterval = 60
    /// The least time between two reads while nobody looks. While agents work
    /// the engine saves a scan a minute, and unpacking a long history costs
    /// more than a second; what nobody sees can wait.
    static let restingSpacing: TimeInterval = 600
    /// How much older than the first scan a digest reports the saved file may
    /// be. Only for that first look, when no earlier scan is known to compare
    /// with; a starved engine can take minutes from saving to publishing.
    static let firstLookSlack: TimeInterval = 600
    /// From this age on, what is shown for an account no engine runs for says
    /// how old it is while a look's scan runs. Longer than the pause between
    /// two digests of a host with nothing to do (ten minutes), so an open
    /// panel doesn't say it again and again.
    static let oldAfter: TimeInterval = 900

    enum Step: Equatable {
        /// Decode the saved scan.
        case read
        /// Scan the transcripts, and why the saved scan would not do.
        case scan(Reason)
        case nothing
    }

    enum Reason: Equatable {
        /// The source keeps no saved scan, or no engine has saved one yet.
        case nothingSaved
        /// Saved by a build whose format this one can't read, or damaged.
        case unreadable
        /// The digest doesn't say where this account's activity stands: no
        /// digest or section, an account without an engine, an old engine.
        case hostDoesNotSay
        /// The engine scanned again, and its result never reached the disk.
        case notSaved
    }

    private enum Shown: Equatable {
        case nothing
        /// The saved scan of this time.
        case saved(Date)
        /// The face's own scan, landed at this time.
        case own(Date)
    }

    private var shown = Shown.nothing
    private var isBusy = false
    private var host: ActivityStatus?
    /// False only when the digest says that no engine runs for the account.
    private var hasEngine = true
    /// Somebody looks and hasn't been answered yet: a step was running, or
    /// what it read may still not be the newest.
    private(set) var lookWaits = false
    /// The last scan the host reported, and the one before it. Whole seconds,
    /// as the digest writes its dates.
    private var landed: Date?
    private var landedBefore: Date?
    /// The time of the saved scan last read, and of one that couldn't be.
    private var read: Date?
    private var unreadable: Date?
    private var readStart: Date?
    /// When the face's own last scan started, and the host's scan it stood in
    /// for when that one wasn't saved.
    private var ownStart: Date?
    private var stoodInFor: Date?
    /// An engine has vouched for what is shown, or the face scanned itself.
    /// A restarting engine doesn't take it back: that makes no number older.
    /// Without an engine nobody keeps up, so a look at old numbers does.
    private var isConfirmed = false

    /// Where the shown activity stands, dated by the scan it comes from.
    var status: ActivityStatus {
        switch shown {
        case .nothing: .scanning
        case .saved(let time): isConfirmed ? .scanned(at: time) : .cached(asOf: time)
        case .own(let time): isConfirmed ? .scanned(at: time) : .cached(asOf: time)
        }
    }

    /// What the newest digest says about this account's activity; nil when it
    /// says nothing. `hasEngine` false: it says that no engine runs for it,
    /// which an old engine that doesn't know the field never does.
    mutating func note(_ host: ActivityStatus?, hasEngine: Bool = true) {
        self.host = host
        self.hasEngine = hasEngine
        if let host, host.state == .scanned, let time = host.asOf, time != landed {
            landedBefore = landed
            landed = time
        }
        confirm()
    }

    /// The next step, given the saved scan's time right now. `looks`:
    /// somebody has this account's activity in front of them. `force` skips
    /// the spacing of the face's own scans; `mayScan` false only reads.
    mutating func step(
        savedAt: Date?, now: Date, looks: Bool = false, force: Bool = false, mayScan: Bool = true
    ) -> Step {
        if looks { lookWaits = true }
        guard !isBusy else { return .nothing }
        if let savedAt, isNew(savedAt), host != nil || !hasEngine || shown == .nothing,
           lookWaits || isReadDue(now) {
            isBusy = true
            readStart = now
            return .read
        }
        guard mayScan else { return .nothing }
        let looked = lookWaits
        lookWaits = false
        guard hasEngine || looked, let reason = reasonToScan(savedAt: savedAt) else { return .nothing }
        if !force, let ownStart, now.timeIntervalSince(ownStart) < Self.spacing { return .nothing }
        if !hasEngine, let time = shownAt, now.timeIntervalSince(time) > Self.oldAfter {
            isConfirmed = false
        }
        isBusy = true
        ownStart = now
        stoodInFor = landed
        return .scan(reason)
    }

    /// A read ended: the time of the scan it found, or nil when the file
    /// `savedAt` names held none this build can use. The caller asks for the
    /// next step right away, so a scan saved meanwhile is never left behind.
    mutating func finishRead(_ found: Date?, savedAt: Date?) {
        isBusy = false
        guard let found else {
            unreadable = savedAt
            return
        }
        read = found
        shown = .saved(found)
        confirm()
    }

    /// The face's own scan landed. The caller then looks once more, only to
    /// read: a scan that outlasts the spacing must not start the next one.
    mutating func finishScan(at now: Date) {
        isBusy = false
        lookWaits = false
        shown = .own(now)
        isConfirmed = true
    }

    /// Whether a person who wants numbers seconds old should have the engine
    /// scan now: it is the one that scans this account, and what it saved is
    /// older than the spacing. Below that its own catch-up is on the way.
    func wantsFreshScan(savedAt: Date?, now: Date) -> Bool {
        guard let savedAt, host != nil, savedAt != unreadable else { return false }
        return now.timeIntervalSince(savedAt) > Self.spacing
    }

    private var shownAt: Date? {
        switch shown {
        case .nothing: nil
        case .saved(let time), .own(let time): time
        }
    }

    /// A clock set back doesn't put the read off.
    private func isReadDue(_ now: Date) -> Bool {
        guard let readStart else { return true }
        return !(0..<Self.restingSpacing).contains(now.timeIntervalSince(readStart))
    }

    private func isNew(_ savedAt: Date) -> Bool {
        // Not one from before the face's own scan: that would go back in time.
        savedAt != read && savedAt != unreadable && savedAt > (ownStart ?? .distantPast)
    }

    private func reasonToScan(savedAt: Date?) -> Reason? {
        guard let savedAt else { return .nothingSaved }
        guard host != nil else { return .hostDoesNotSay }
        if savedAt == unreadable { return .unreadable }
        // One scan stands in for one that wasn't saved, not one per digest.
        return isReported(savedAt) || stoodInFor == landed ? nil : .notSaved
    }

    /// Whether the scan saved at `savedAt` is the last one the host reported
    /// (or a newer one). An engine's scans never overlap, so a scan is always
    /// saved AFTER the one before it was reported, however long its own
    /// report takes: the distance to that report proves nothing on a loaded
    /// Mac. A second is allowed for the digest's whole-second dates, unless
    /// file and report are within one second of each other anyway.
    private func isReported(_ savedAt: Date) -> Bool {
        guard let landed else { return true }
        guard let landedBefore else {
            return savedAt >= landed.addingTimeInterval(-Self.firstLookSlack)
        }
        return savedAt >= min(landedBefore.addingTimeInterval(1), landed.addingTimeInterval(-1))
    }

    private mutating func confirm() {
        guard case .saved(let time) = shown, host?.state == .scanned, isReported(time) else { return }
        isConfirmed = true
    }
}
