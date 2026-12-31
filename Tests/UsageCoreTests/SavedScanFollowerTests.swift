import Foundation
import Testing

@testable import UsageCore

/// The decision alone: read what the engine saved, or scan, and why.
@Suite("Following the engine's saved scan")
struct SavedScanFollowerTests {
    private let t0 = Date(timeIntervalSince1970: 1_792_740_000)

    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    /// A digest's report, with its date as the file has it: whole seconds.
    private func scanned(_ seconds: TimeInterval) -> ActivityStatus {
        .scanned(at: at(seconds.rounded(.down)))
    }

    /// A face that has read the scan saved at 0.5 and reported at 1.
    private func following() -> SavedScanFollower {
        var rule = SavedScanFollower()
        rule.note(scanned(1))
        #expect(rule.step(savedAt: at(0.5), now: at(2)) == .read)
        rule.finishRead(at(0.5), savedAt: at(0.5))
        return rule
    }

    @Test("the same saved scan is read once, however many digests arrive")
    func readsOnce() {
        var rule = following()
        for second in stride(from: 3.0, through: 600, by: 20) {
            rule.note(scanned(1))
            #expect(rule.step(savedAt: at(0.5), now: at(second)) == .nothing)
        }
    }

    @Test("somebody looks: a new saved scan is read at once, with no spacing")
    func readsNewAtOnce() {
        var rule = following()
        rule.note(scanned(4))
        #expect(rule.step(savedAt: at(3.5), now: at(4), looks: true) == .read)
        rule.finishRead(at(3.5), savedAt: at(3.5))
        rule.note(scanned(6))
        #expect(rule.step(savedAt: at(5.5), now: at(6), looks: true) == .read)
    }

    @Test("nobody looks: a scan saved every minute is read every ten, and never made up for by an own one")
    func readsRarelyUnseen() {
        var rule = following()
        var reads: [TimeInterval] = []
        for minute in 1...30 {
            let saved = Double(minute) * 60 + 0.5
            rule.note(scanned(saved + 1))
            // Its digest, and the one of a poll.
            for second in [saved + 1, saved + 30] {
                let step = rule.step(savedAt: at(saved), now: at(second))
                guard step != .nothing else { continue }
                #expect(step == .read)
                rule.finishRead(at(saved), savedAt: at(saved))
                reads.append(second)
            }
        }
        // The first read was at 2.
        #expect(reads == [630.5, 1230.5, 1830.5])
    }

    @Test("nobody looks: what the last scan of a burst saved is read when the ten minutes are over")
    func readsTheLastOfABurst() {
        var rule = following()
        rule.note(scanned(61))
        #expect(rule.step(savedAt: at(60.5), now: at(61)) == .nothing)
        #expect(rule.step(savedAt: at(60.5), now: at(601)) == .nothing)
        #expect(rule.step(savedAt: at(60.5), now: at(602)) == .read)
        // A clock set back doesn't put it off.
        var other = following()
        other.note(scanned(61))
        #expect(other.step(savedAt: at(60.5), now: at(-5000)) == .read)
    }

    @Test("a look never waits behind the ten minutes, not even one during a read")
    func looksDontWait() {
        var rule = following()
        rule.note(scanned(61))
        #expect(rule.step(savedAt: at(60.5), now: at(61)) == .nothing)
        #expect(rule.step(savedAt: at(60.5), now: at(62), looks: true) == .read)
        // Looked at once more while it is read, and the engine saves the next.
        #expect(rule.step(savedAt: at(60.5), now: at(62.1), looks: true) == .nothing)
        rule.finishRead(at(60.5), savedAt: at(60.5))
        #expect(rule.step(savedAt: at(62.2), now: at(62.5)) == .read)
        rule.finishRead(at(62.2), savedAt: at(62.2))
        // Answered: what is saved after it waits again.
        #expect(rule.step(savedAt: at(62.2), now: at(63)) == .nothing)
        rule.note(scanned(121))
        #expect(rule.step(savedAt: at(120.5), now: at(121)) == .nothing)
    }

    @Test("nobody looks: a scan that never reached the disk is still noticed behind an unread one")
    func failedSaveUnseen() {
        var rule = following()
        rule.note(scanned(61))
        #expect(rule.step(savedAt: at(60.5), now: at(61)) == .nothing)
        rule.note(scanned(121))
        #expect(rule.step(savedAt: at(60.5), now: at(121)) == .scan(.notSaved))
    }

    @Test("a digest during a read is caught up when the read ends")
    func digestDuringARead() {
        var rule = SavedScanFollower()
        rule.note(scanned(1))
        #expect(rule.step(savedAt: at(0.5), now: at(2), looks: true) == .read)
        rule.note(scanned(62))
        #expect(rule.step(savedAt: at(61.5), now: at(62)) == .nothing)
        rule.finishRead(at(0.5), savedAt: at(0.5))
        #expect(rule.step(savedAt: at(61.5), now: at(63)) == .read)
        rule.finishRead(at(61.5), savedAt: at(61.5))
        #expect(rule.step(savedAt: at(61.5), now: at(64)) == .nothing)
        #expect(rule.status == .scanned(at: at(61.5)))
    }

    @Test("a report that comes long after the save is not a failed save")
    func slowEngine() {
        var rule = following()
        // Saved at 70. The digests of polls still name the scan before it.
        rule.note(scanned(1))
        #expect(rule.step(savedAt: at(70), now: at(72), looks: true) == .read)
        rule.finishRead(at(70), savedAt: at(70))
        #expect(rule.step(savedAt: at(70), now: at(90)) == .nothing)
        // More than a minute later the starved engine reports it.
        rule.note(scanned(145))
        #expect(rule.step(savedAt: at(70), now: at(146)) == .nothing)
        // The one after is slower still.
        rule.note(scanned(145))
        #expect(rule.step(savedAt: at(210), now: at(211), looks: true) == .read)
        rule.finishRead(at(210), savedAt: at(210))
        rule.note(scanned(500))
        #expect(rule.step(savedAt: at(210), now: at(501)) == .nothing)
    }

    @Test("the first digest a face sees may be a slow engine's too")
    func slowEngineAtFirstLook() {
        var rule = SavedScanFollower()
        rule.note(scanned(200))
        #expect(rule.step(savedAt: at(100), now: at(201)) == .read)
        rule.finishRead(at(100), savedAt: at(100))
        #expect(rule.step(savedAt: at(100), now: at(202)) == .nothing)
        #expect(rule.status == .scanned(at: at(100)))
    }

    @Test("two scans within a second are told apart from a failed save")
    func forcedScansCloseTogether() {
        var rule = following()
        rule.note(scanned(2.0))
        #expect(rule.step(savedAt: at(1.95), now: at(2), looks: true) == .read)
        rule.finishRead(at(1.95), savedAt: at(1.95))
        #expect(rule.step(savedAt: at(1.95), now: at(3)) == .nothing)
    }

    @Test("a scan reported but not saved: one own scan for it, not one per digest")
    func failedSave() {
        var rule = following()
        rule.note(scanned(120))
        #expect(rule.step(savedAt: at(0.5), now: at(121)) == .scan(.notSaved))
        rule.finishScan(at: at(125))
        #expect(rule.status == .scanned(at: at(125)))
        #expect(rule.step(savedAt: at(0.5), now: at(300)) == .nothing)
        // The next one isn't saved either.
        rule.note(scanned(301))
        #expect(rule.step(savedAt: at(0.5), now: at(302)) == .scan(.notSaved))
        rule.finishScan(at: at(303))
        // Saving works again.
        rule.note(scanned(400))
        #expect(rule.step(savedAt: at(399), now: at(401), looks: true) == .read)
    }

    @Test("a failed save is noticed though the digest's whole seconds round the last report down")
    func failedSaveAfterRounding() {
        var rule = SavedScanFollower()
        rule.note(scanned(1.3))
        #expect(rule.step(savedAt: at(1.2), now: at(2)) == .read)
        rule.finishRead(at(1.2), savedAt: at(1.2))
        rule.note(scanned(120))
        #expect(rule.step(savedAt: at(1.2), now: at(121)) == .scan(.notSaved))
    }

    @Test("saves that failed before the face started are noticed at the first look")
    func failedSaveBeforeLaunch() {
        var rule = SavedScanFollower()
        rule.note(scanned(90_000))
        #expect(rule.step(savedAt: at(0), now: at(90_001)) == .read)
        rule.finishRead(at(0), savedAt: at(0))
        // Not vouched for: it says how old it is until the own scan lands.
        #expect(rule.status == .cached(asOf: at(0)))
        #expect(rule.step(savedAt: at(0), now: at(90_002)) == .scan(.notSaved))
    }

    @Test("nothing saved: the own scan, a minute apart, unless forced")
    func nothingSaved() {
        var rule = SavedScanFollower()
        rule.note(.scanning)
        #expect(rule.step(savedAt: nil, now: at(0)) == .scan(.nothingSaved))
        rule.finishScan(at: at(5))
        #expect(rule.step(savedAt: nil, now: at(59)) == .nothing)
        #expect(rule.step(savedAt: nil, now: at(59), force: true) == .scan(.nothingSaved))
        rule.finishScan(at: at(200))
        // A scan longer than the spacing doesn't start the next by itself.
        #expect(rule.step(savedAt: nil, now: at(200), mayScan: false) == .nothing)
        #expect(rule.step(savedAt: nil, now: at(201)) == .scan(.nothingSaved))
        // The engine's first save, while that one runs.
        rule.finishScan(at: at(210))
        #expect(rule.step(savedAt: at(205), now: at(210), mayScan: false) == .read)
    }

    @Test("a saved scan of another version is tried once, then the own scan runs")
    func unreadable() {
        var rule = SavedScanFollower()
        rule.note(scanned(1))
        #expect(rule.step(savedAt: at(0), now: at(2)) == .read)
        rule.finishRead(nil, savedAt: at(0))
        #expect(rule.status == .scanning)
        #expect(rule.step(savedAt: at(0), now: at(2)) == .scan(.unreadable))
        rule.finishScan(at: at(3))
        #expect(rule.step(savedAt: at(0), now: at(63)) == .scan(.unreadable))
        rule.finishScan(at: at(64))
        #expect(rule.step(savedAt: at(100), now: at(101), looks: true) == .read)
    }

    @Test("a digest that says nothing of the account: saved scan first, then the own one")
    func hostDoesNotSay() {
        var rule = SavedScanFollower()
        rule.note(nil)
        #expect(rule.step(savedAt: at(-900), now: at(0)) == .read)
        rule.finishRead(at(-900), savedAt: at(-900))
        #expect(rule.status == .cached(asOf: at(-900)))
        #expect(rule.step(savedAt: at(-900), now: at(1)) == .scan(.hostDoesNotSay))
        rule.finishScan(at: at(2))
        #expect(rule.status == .scanned(at: at(2)))
        // An engine starts for it: what was saved before the own scan is old.
        rule.note(.cached(asOf: at(-900)))
        #expect(rule.step(savedAt: at(-900), now: at(90)) == .nothing)
        rule.note(scanned(95))
        #expect(rule.step(savedAt: at(94), now: at(95), looks: true) == .read)
    }

    /// A face that has read the scan saved at -900 of an account no engine
    /// runs for.
    private func switchedOff() -> SavedScanFollower {
        var rule = SavedScanFollower()
        rule.note(nil, hasEngine: false)
        #expect(rule.step(savedAt: at(-900), now: at(0)) == .read)
        rule.finishRead(at(-900), savedAt: at(-900))
        return rule
    }

    @Test("no engine runs for the account: one read, and no digest starts a scan")
    func noEngine() {
        var rule = switchedOff()
        for second in stride(from: 1.0, through: 7200, by: 60) {
            rule.note(nil, hasEngine: false)
            #expect(rule.step(savedAt: at(-900), now: at(second)) == .nothing)
        }
        #expect(rule.status == .cached(asOf: at(-900)))
        // Nothing was ever saved for it: a digest starts no scan either.
        var bare = SavedScanFollower()
        bare.note(nil, hasEngine: false)
        #expect(bare.step(savedAt: nil, now: at(0)) == .nothing)
        #expect(bare.step(savedAt: nil, now: at(1), looks: true) == .scan(.nothingSaved))
    }

    @Test("no engine: a look scans, a minute apart, and is over when the scan is")
    func noEngineLook() {
        var rule = switchedOff()
        #expect(rule.step(savedAt: at(-900), now: at(10), looks: true) == .scan(.hostDoesNotSay))
        // Looked at again meanwhile: that scan answers it.
        #expect(rule.step(savedAt: at(-900), now: at(11), looks: true) == .nothing)
        rule.finishScan(at: at(12))
        #expect(rule.status == .scanned(at: at(12)))
        #expect(rule.step(savedAt: at(-900), now: at(12), mayScan: false) == .nothing)
        #expect(rule.step(savedAt: at(-900), now: at(300)) == .nothing)
        // Within the minute the numbers are fresh, and nothing is owed later.
        #expect(rule.step(savedAt: at(-900), now: at(301), looks: true) == .scan(.hostDoesNotSay))
        rule.finishScan(at: at(302))
        #expect(rule.step(savedAt: at(-900), now: at(330), looks: true) == .nothing)
        #expect(rule.step(savedAt: at(-900), now: at(600)) == .nothing)
        #expect(rule.step(savedAt: at(-900), now: at(601), looks: true) == .scan(.hostDoesNotSay))
        rule.finishScan(at: at(602))
        // The Sessions window wants them seconds old.
        #expect(
            rule.step(savedAt: at(-900), now: at(603), looks: true, force: true) == .scan(.hostDoesNotSay))
    }

    @Test("no engine: a look while the saved scan is read is not forgotten")
    func noEngineLookDuringTheRead() {
        for looksFirst in [true, false] {
            var rule = SavedScanFollower()
            rule.note(nil, hasEngine: false)
            #expect(rule.step(savedAt: at(-900), now: at(0), looks: looksFirst) == .read)
            if !looksFirst { #expect(rule.step(savedAt: at(-900), now: at(1), looks: true) == .nothing) }
            rule.finishRead(at(-900), savedAt: at(-900))
            #expect(rule.step(savedAt: at(-900), now: at(2)) == .scan(.hostDoesNotSay))
        }
    }

    @Test("no engine: old numbers say their age until the look's scan lands")
    func noEngineOldNumbers() {
        var rule = switchedOff()
        _ = rule.step(savedAt: at(-900), now: at(10), looks: true)
        rule.finishScan(at: at(12))
        // An open panel: every digest is a look, and none says "old".
        #expect(rule.step(savedAt: at(-900), now: at(620), looks: true) == .scan(.hostDoesNotSay))
        #expect(rule.status == .scanned(at: at(12)))
        rule.finishScan(at: at(622))
        // Opened again the next day.
        #expect(rule.step(savedAt: at(-900), now: at(90_000), looks: true) == .scan(.hostDoesNotSay))
        #expect(rule.status == .cached(asOf: at(622)))
        rule.finishScan(at: at(90_002))
        #expect(rule.status == .scanned(at: at(90_002)))
    }

    @Test("switched off, then on again: the engine's last scan is read, then its new ones")
    func switchedOffAndOn() {
        var rule = following()
        // Its last scan was saved as it stopped.
        rule.note(nil, hasEngine: false)
        #expect(rule.step(savedAt: at(50), now: at(700)) == .read)
        rule.finishRead(at(50), savedAt: at(50))
        #expect(rule.step(savedAt: at(50), now: at(701)) == .nothing)
        rule.note(scanned(1500))
        #expect(rule.step(savedAt: at(1499), now: at(1501)) == .read)
        rule.finishRead(at(1499), savedAt: at(1499))
        #expect(rule.status == .scanned(at: at(1499)))
        // A scan of the engine that is never saved is noticed again.
        rule.note(scanned(1620))
        #expect(rule.step(savedAt: at(1499), now: at(1621)) == .scan(.notSaved))
    }

    @Test("an engine that restarts neither re-reads nor makes the numbers old again")
    func engineRestart() {
        var rule = SavedScanFollower()
        rule.note(.cached(asOf: at(0)))
        #expect(rule.step(savedAt: at(0), now: at(1)) == .read)
        rule.finishRead(at(0), savedAt: at(0))
        #expect(rule.status == .cached(asOf: at(0)))
        #expect(rule.step(savedAt: at(0), now: at(500)) == .nothing)
        rule.note(scanned(502))
        #expect(rule.step(savedAt: at(501), now: at(502), looks: true) == .read)
        rule.finishRead(at(501), savedAt: at(501))
        #expect(rule.status == .scanned(at: at(501)))
        for restarted in [ActivityStatus.scanning, .cached(asOf: at(501))] {
            rule.note(restarted)
            #expect(rule.step(savedAt: at(501), now: at(900)) == .nothing)
            #expect(rule.status == .scanned(at: at(501)))
        }
    }

    @Test("a fresh scan is asked of the engine only when the saved one is over a minute old")
    func wantsFreshScan() {
        var rule = following()
        #expect(!rule.wantsFreshScan(savedAt: at(0.5), now: at(60)))
        #expect(rule.wantsFreshScan(savedAt: at(0.5), now: at(61)))
        #expect(!rule.wantsFreshScan(savedAt: nil, now: at(61)))
        rule.note(nil)
        #expect(!rule.wantsFreshScan(savedAt: at(0.5), now: at(61)))
    }
}

/// The runner over sources that count what is asked of them.
@Suite("Activity follower")
@MainActor
struct ActivityFollowerTests {
    /// The engine's side and the face's side of one account.
    private final class CountingSource: LocalActivitySource, @unchecked Sendable {
        // @unchecked: every access to the state below holds `lock`.
        private let lock = NSLock()
        private var saved: CachedScan?
        private var savedReadable = true
        private var readCount = 0
        private var scanCount = 0
        private var priorities: [TaskPriority] = []
        /// While set, a read has taken its scan and waits before returning it.
        private var gate: DispatchSemaphore?

        var watchDirectories: [URL] { [] }
        var displayPath: String { "" }
        func scanPromptDays() -> [Date: Int] { [:] }
        func diskUsage(now: Date) -> TranscriptDiskUsage? { nil }
        func scanTranscripts(now: Date) -> TranscriptScan { TranscriptScan(daily: [], timeline: []) }

        var savedScanAt: Date? { lock.withLock { saved?.asOf } }
        func cachedScan(now: Date) -> CachedScan? {
            let (found, gate) = lock.withLock {
                readCount += 1
                priorities.append(Task.currentPriority)
                return (savedReadable ? saved : nil, self.gate)
            }
            gate?.wait()
            return found
        }
        func holdReads() { lock.withLock { gate = DispatchSemaphore(value: 0) } }
        func releaseReads() {
            lock.withLock {
                gate?.signal()
                gate = nil
            }
        }
        func scanTranscriptsReadOnly(now: Date) -> TranscriptScan {
            lock.withLock { scanCount += 1 }
            return ActivityFollowerTests.scan(tokens: -1)
        }

        func save(tokens: Int, at time: Date, readable: Bool = true) {
            lock.withLock {
                saved = CachedScan(scan: ActivityFollowerTests.scan(tokens: tokens), asOf: time)
                savedReadable = readable
            }
        }
        var reads: Int { lock.withLock { readCount } }
        var readPriorities: [TaskPriority] { lock.withLock { priorities } }
        var ownScans: Int { lock.withLock { scanCount } }
    }

    nonisolated private static func scan(tokens: Int) -> TranscriptScan {
        TranscriptScan(
            daily: [DailyActivity(day: Date(timeIntervalSince1970: 0), tokens: tokens, messages: 1)],
            timeline: [])
    }

    private final class Face {
        var tokens: [Int] = []
        /// What the face says of the activity as each landing arrives.
        var statuses: [ActivityStatus] = []
        var asked = 0
        private(set) var follower: ActivityFollower!

        @MainActor init(_ source: any LocalActivitySource) {
            follower = ActivityFollower(
                source: source, askForScan: { [weak self] in self?.asked += 1 },
                onLanding: { [weak self] in
                    guard let self else { return }
                    // 0 stands for an empty landing.
                    tokens.append($0.activity.first?.tokens ?? 0)
                    statuses.append(follower.status)
                })
        }
    }

    @Test("with a saved scan the transcripts are never scanned, whatever arrives")
    func neverScansForItself() async {
        let source = CountingSource()
        let face = Face(source)
        let start = Date().addingTimeInterval(-3600)
        for pass in 0..<5 {
            let saved = start.addingTimeInterval(Double(pass) * 300)
            source.save(tokens: pass, at: saved)
            // The report of a loaded engine, and the polls after it.
            let report = ActivityStatus.scanned(at: saved.addingTimeInterval(90))
            face.follower.follow(report, inView: true)
            #expect(await eventually { face.tokens.last == pass })
            for _ in 0..<5 {
                face.follower.follow(report)
                face.follower.look()
            }
            #expect(face.follower.status == .scanned(at: saved))
        }
        face.follower.look(fresh: true)
        #expect(face.asked == 1)
        #expect(source.reads == 5)
        #expect(face.tokens == [0, 1, 2, 3, 4])
        #expect(source.ownScans == 0)
    }

    @Test("a scan saved while the last one is read is on screen without another digest")
    func neverAPassBehind() async {
        let source = CountingSource()
        let face = Face(source)
        let saved = Date().addingTimeInterval(-10)
        source.save(tokens: 1, at: saved)
        source.holdReads()
        face.follower.follow(.scanned(at: saved))
        #expect(await eventually { source.reads == 1 })
        // The read holds the first scan; the next one and its digest arrive.
        source.save(tokens: 2, at: saved.addingTimeInterval(5))
        face.follower.follow(.scanned(at: saved.addingTimeInterval(5)), inView: true)
        source.releaseReads()
        #expect(await eventually { face.tokens == [1, 2] })
        #expect(source.reads == 2)
        #expect(source.ownScans == 0)
    }

    @Test("nobody looks: digests read once; a look reads the new scan at once, ahead of the agents")
    func readsWhenSomebodyLooks() async {
        let source = CountingSource()
        let face = Face(source)
        let begun = Date()
        let start = begun.addingTimeInterval(-600)
        for pass in 0..<4 {
            let saved = start.addingTimeInterval(Double(pass) * 60)
            source.save(tokens: pass, at: saved)
            face.follower.follow(.scanned(at: saved.addingTimeInterval(1)))
            #expect(await eventually { face.tokens.first == 0 })
        }
        // On a Mac so busy that this took ten minutes, the next read is due.
        guard Date() < begun + SavedScanFollower.restingSpacing else { return }
        #expect(face.tokens == [0])
        face.follower.look()
        #expect(await eventually { face.tokens == [0, 3] })
        #expect(source.reads == 2 && source.ownScans == 0 && face.asked == 0)
        // Somebody waits for both: the first, and the one a look started.
        #expect(source.readPriorities.allSatisfy { $0 >= EngineWork.startup })
    }

    @Test("without a usable saved scan the own one runs once, and the engine isn't asked")
    func scansWhenItMust() async {
        for unreadable in [false, true] {
            let source = CountingSource()
            if unreadable { source.save(tokens: 1, at: Date().addingTimeInterval(-300), readable: false) }
            let face = Face(source)
            let begun = Date()
            face.follower.follow(.scanning)
            #expect(await eventually { face.tokens == [-1] })
            // On a Mac so busy that this took a minute, the next one is due.
            guard Date() < begun + SavedScanFollower.spacing else { continue }
            face.follower.follow(.scanning)
            face.follower.look()
            #expect(source.ownScans == 1)
            #expect(source.reads == (unreadable ? 1 : 0))
            // A window that wants fresh numbers skips the spacing.
            face.follower.look(fresh: true)
            #expect(await eventually { face.tokens == [-1, -1] })
            #expect(face.asked == 0)
        }
    }

    @Test("an old saved scan shows at once with its age, then the own scan: never an empty landing")
    func oldSavedScanThenOwn() async throws {
        // Nobody speaks for the account; or the engine reports a scan far
        // newer than the saved one, which was never saved.
        for host in [nil, ActivityStatus.scanned(at: Date())] {
            let source = CountingSource()
            let saved = Date().addingTimeInterval(-86400)
            source.save(tokens: 7, at: saved)
            let face = Face(source)
            #expect(face.follower.status == .scanning)
            let begun = Date()
            face.follower.follow(host)
            #expect(await eventually { face.tokens.count == 2 })
            #expect(face.tokens == [7, -1])
            #expect(face.statuses.first == .cached(asOf: saved))
            #expect(face.statuses.last?.state == .scanned)
            #expect(try #require(face.statuses.last?.asOf) > saved)
            // The digests after it change nothing, for a minute.
            guard Date() < begun + SavedScanFollower.spacing else { continue }
            face.follower.follow(host)
            face.follower.look()
            #expect(source.reads == 1 && source.ownScans == 1)
            #expect(face.tokens == [7, -1])
        }
    }

    @Test("no engine runs for the account: digests read once, a look or an open window scans")
    func noEngineRuns() async {
        for inView in [false, true] {
            let source = CountingSource()
            let saved = Date().addingTimeInterval(-86400)
            source.save(tokens: 7, at: saved)
            let face = Face(source)
            face.follower.follow(nil, hasEngine: false)
            #expect(await eventually { face.tokens == [7] })
            for _ in 0..<5 { face.follower.follow(nil, hasEngine: false) }
            #expect(source.reads == 1 && source.ownScans == 0)
            #expect(face.follower.status == .cached(asOf: saved))
            if inView {
                face.follower.follow(nil, hasEngine: false, inView: true)
            } else {
                face.follower.look()
            }
            #expect(await eventually { face.tokens == [7, -1] })
            #expect(face.follower.status.state == .scanned)
            #expect(source.reads == 1 && source.ownScans == 1)
            // The engine isn't asked: none runs.
            #expect(face.asked == 0)
        }
    }

    @Test("a stopped follower does nothing more")
    func stopped() async {
        let source = CountingSource()
        let face = Face(source)
        face.follower.stop()
        source.save(tokens: 1, at: Date())
        face.follower.follow(.scanned(at: Date()))
        face.follower.look(fresh: true)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(source.reads == 0 && source.ownScans == 0 && face.asked == 0 && face.tokens.isEmpty)
    }
}

/// The saved scan holds what the face's own scan would find: one over the
/// engine's cache, and one that has to parse every transcript itself.
@Suite("The saved scan equals the face's own")
struct SavedScanEqualityTests {
    private func check(
        storage: URL, now: Date, source make: (URL) -> some LocalActivitySource,
        delete: () throws -> Void
    ) throws {
        let source = make(storage)
        let fresh = make(storage.appending(path: "empty"))
        #expect(source.savedScanAt == nil)
        for step in ["whole", "deleted"] {
            if step == "deleted" { try delete() }
            _ = source.scanTranscripts(now: now)
            let own = source.scanTranscriptsReadOnly(now: now)
            let saved = try #require(source.cachedScan(now: now))
            #expect(!own.daily.isEmpty && !own.timeline.isEmpty, "\(step)")
            #expect(own.sessions.isEmpty != source.providesSessions, "\(step)")
            #expect(saved.scan == own, "\(step)")
            if step == "whole" { #expect(saved.scan == fresh.scanTranscriptsReadOnly(now: now)) }
            #expect(saved.asOf == source.savedScanAt, "\(step)")
        }
    }

    @Test("Claude Code")
    func claude() throws {
        let fixture = try KeptFixture()
        defer { fixture.tearDown() }
        try fixture.write("projects/p/a.jsonl", KeptTranscriptTests.calls(1...12))
        try fixture.write("projects/p/a/subagents/agent-1.jsonl", KeptTranscriptTests.calls(10...15))
        try fixture.write("projects/p/b.jsonl", KeptTranscriptTests.calls(20...22))
        let home = ClaudeHome(directory: fixture.root, userHome: fixture.base)
        try check(
            storage: fixture.storage, now: KeptTranscriptTests.now,
            source: { ClaudeActivitySource(home: home, cacheDirectory: $0) },
            delete: { try fixture.delete("projects/p/b.jsonl") })
    }

    @Test("Codex")
    func codex() throws {
        let fixture = try KeptFixture()
        defer { fixture.tearDown() }
        try fixture.write("2026/10/14/rollout-a.jsonl", KeptRolloutTests.lines(7))
        try fixture.write("2026/10/14/rollout-b.jsonl", KeptRolloutTests.lines(2))
        try check(
            storage: fixture.storage, now: Date(timeIntervalSince1970: 1_792_500_000),
            source: {
                CodexActivitySource(root: fixture.root, cacheDirectory: $0, calendar: KeptFixture.utc)
            },
            delete: { try fixture.delete("2026/10/14/rollout-a.jsonl") })
    }

    @Test("Antigravity")
    func antigravity() throws {
        let fixture = try AntigravityFixture()
        defer { fixture.tearDown() }
        let now = AntigravityFixture.midday()
        func rows(_ range: ClosedRange<Int>) -> [String] {
            range.map {
                AntigravityFixture.call(
                    at: now.addingTimeInterval(Double(-$0) * 7200), input: 1000 + $0, output: $0, step: $0)
            }
        }
        try fixture.conversation(rows: rows(1...9))
        let gone = try fixture.conversation(rows: rows(20...24))
        try check(
            storage: fixture.cache, now: now,
            source: { AntigravityActivitySource(home: fixture.home, cacheDirectory: $0) },
            delete: {
                try FileManager.default.removeItem(
                    at: fixture.home.appending(path: "conversations/\(gone).db"))
            })
    }
}
