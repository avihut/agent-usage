import Foundation

/// Runs `SavedScanFollower` over one account's local source: the activity of
/// a face that renders another process's digest. Read-only throughout; the
/// engine host stays the only writer of what is read here.
@MainActor
public final class ActivityFollower {
    /// Activity to show: the engine's saved scan, or the face's own.
    public struct Landing: Sendable {
        public let activity: [DailyActivity]
        public let timeline: [TokenSlot]
        public let sessions: [SessionSummary]
    }

    /// Where the shown activity stands, dated by the scan it comes from.
    public var status: ActivityStatus { rule.status }

    private let source: any LocalActivitySource
    private let askForScan: () -> Void
    private let onLanding: (Landing) -> Void
    private var rule = SavedScanFollower()
    private var hasRead = false
    private var isStopped = false

    /// `askForScan` asks the engine for a scan now. Nothing waits for it, so
    /// an engine that is gone or refuses is no error.
    public init(
        source: any LocalActivitySource, askForScan: @escaping () -> Void,
        onLanding: @escaping (Landing) -> Void
    ) {
        self.source = source
        self.askForScan = askForScan
        self.onLanding = onLanding
    }

    public func stop() { isStopped = true }

    /// A digest arrived: what it says about this account's activity, nil when
    /// it says nothing. `inView`: the account is on the screen right now, so
    /// this counts as a look, and a new saved scan is read at once. `hasEngine`
    /// false when it says that no engine runs for the account: then only a
    /// look scans.
    public func follow(_ host: ActivityStatus?, hasEngine: Bool = true, inView: Bool = false) {
        rule.note(host, hasEngine: hasEngine)
        advance(looks: inView)
    }

    /// Somebody is looking. `fresh` is for a window whose numbers should be
    /// seconds old.
    public func look(fresh: Bool = false) {
        guard !isStopped else { return }
        if fresh, rule.wantsFreshScan(savedAt: source.savedScanAt, now: Date()) { askForScan() }
        advance(looks: true, force: fresh)
    }

    private func advance(looks: Bool = false, force: Bool = false, mayScan: Bool = true) {
        guard !isStopped else { return }
        let source = source
        let savedAt = source.savedScanAt
        switch rule.step(
            savedAt: savedAt, now: Date(), looks: looks, force: force, mayScan: mayScan) {
        case .nothing:
            break
        case .read:
            // The bounded step a person waits on, at the first read and at a
            // look (0.72 s at user-initiated, 52.7 s at utility under load,
            // docs/DAEMON.md).
            let priority = hasRead && !rule.lookWaits ? EngineWork.heavy : EngineWork.startup
            hasRead = true
            Task.detached(priority: priority) { [weak self] in
                let saved = source.cachedScan(now: Date())
                let landing = saved.map { Self.landing($0.scan, source) }
                await self?.finishRead(landing, found: saved?.asOf, savedAt: savedAt)
            }
        case .scan:
            Task.detached(priority: EngineWork.heavy) { [weak self] in
                let landing = Self.landing(source.scanTranscriptsReadOnly(now: Date()), source)
                await self?.finishScan(landing)
            }
        }
    }

    private nonisolated static func landing(
        _ scan: TranscriptScan, _ source: any LocalActivitySource
    ) -> Landing {
        Landing(
            activity: ActivityMerge.merge(transcripts: scan.daily, prompts: source.scanPromptDays()),
            timeline: scan.timeline, sessions: scan.sessions)
    }

    private func finishRead(_ landing: Landing?, found: Date?, savedAt: Date?) {
        guard !isStopped else { return }
        rule.finishRead(found, savedAt: savedAt)
        if let landing { onLanding(landing) }
        advance()
    }

    private func finishScan(_ landing: Landing) {
        guard !isStopped else { return }
        rule.finishScan(at: Date())
        onLanding(landing)
        advance(mayScan: false)
    }
}
