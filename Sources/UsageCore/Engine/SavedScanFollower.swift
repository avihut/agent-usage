import Foundation

/// What a face that renders another process's digest does for its activity:
/// READ the scan the engine saved, and scan for itself only when that can't
/// be had (2026-12-27: the app used to follow every digest with a whole scan
/// of its own, right after the engine had done the same one).
///
/// The engine saves its scan, then publishes, so a digest that reports a scan
/// always finds it on disk. The saved file's time says which scan it is: a
/// new time is read at once, however recent the last read, and the same time
/// is never read twice. `ActivityFollower` runs the steps; this decides, and
/// is pure so the decisions are unit-tested.
struct SavedScanFollower: Equatable {
    /// The least time between two scans of the face's own.
    static let spacing: TimeInterval = 60
    /// How much older than the first scan a digest reports the saved file may
    /// be. Only for that first look, when no earlier scan is known to compare
    /// with; a starved engine can take minutes from saving to publishing.
    static let firstLookSlack: TimeInterval = 600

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
    /// The last scan the host reported, and the one before it. Whole seconds,
    /// as the digest writes its dates.
    private var landed: Date?
    private var landedBefore: Date?
    /// The time of the saved scan last read, and of one that couldn't be.
    private var read: Date?
    private var unreadable: Date?
    /// When the face's own last scan started, and the host's scan it stood in
    /// for when that one wasn't saved.
    private var ownStart: Date?
    private var stoodInFor: Date?
    /// An engine has vouched for what is shown, or the face scanned itself.
    /// Never taken back: a restarting engine doesn't make the numbers older.
    private var isConfirmed = false

    /// Where the shown activity stands, dated by the scan it comes from.
    var status: ActivityStatus {
        switch shown {
        case .nothing: .scanning
        case .saved(let time): isConfirmed ? .scanned(at: time) : .cached(asOf: time)
        case .own(let time): .scanned(at: time)
        }
    }

    /// What the newest digest says about this account's activity; nil when it
    /// says nothing.
    mutating func note(_ host: ActivityStatus?) {
        self.host = host
        if let host, host.state == .scanned, let time = host.asOf, time != landed {
            landedBefore = landed
            landed = time
        }
        confirm()
    }

    /// The next step, given the saved scan's time right now. `force` skips
    /// the spacing of the face's own scans; `mayScan` false only reads.
    mutating func step(
        savedAt: Date?, now: Date, force: Bool = false, mayScan: Bool = true
    ) -> Step {
        guard !isBusy else { return .nothing }
        if let savedAt, isNew(savedAt), host != nil || shown == .nothing {
            isBusy = true
            return .read
        }
        guard mayScan, let reason = reasonToScan(savedAt: savedAt) else { return .nothing }
        if !force, let ownStart, now.timeIntervalSince(ownStart) < Self.spacing { return .nothing }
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
