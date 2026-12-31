import Foundation
import Testing

@testable import UsageCore

@Suite("Limit alerts: available again")
@MainActor
struct AvailableAgainTests {
    typealias Life = LimitLife
    private let sessionEnd = LimitLife.at("2027-03-15 14:05")
    private let next = LimitLife.end + LimitLife.week

    @Test("handed to macOS while the limit is full, and comes with the app closed")
    func ahead() async {
        let life = Life()
        defer { life.close() }
        await life.read([Life.session(100, end: sessionEnd)], at: "2027-03-15 12:00", name: "Client work")
        #expect(life.shown.isEmpty)
        #expect(life.ahead == [sessionEnd])
        life.macOS.run(to: sessionEnd)
        #expect(life.shown == [Alert(
            id: "limit|default|availableAgain|\(Int(sessionEnd.timeIntervalSince1970 / 60))|Session (5h)",
            title: "Limit should be available again", subtitle: "Claude Code · Client work",
            body: "Session (5h) was full. Its reset time was Monday, Mar 15 at 14:05.",
            providerID: "claude", account: "default", limit: "Session (5h)")])
        await life.read([Life.session(4, end: sessionEnd + 5 * 3600)], at: "2027-03-15 14:10")
        life.bench.restart()
        await life.read([Life.session(5, end: sessionEnd + 5 * 3600)], at: "2027-03-15 14:20")
        #expect(life.shown.count == 1)
    }

    @Test("a week counts from the Error percentage, the 5-hour limit only when full")
    func nearlyFull() async {
        let life = Life()
        defer { life.close() }
        await life.read([Life.weekly(93), Life.session(97, end: sessionEnd)], at: "2027-03-15 12:00")
        #expect(life.ahead == [Life.end])
        #expect(life.macOS.held.values.map(\.alert.body)
            == ["Weekly · all models was 93% used. Its reset time was Friday, Mar 19 at 15:00."])
    }

    @Test("a stamp that wobbles by a second isn't handed over again")
    func wobble() async {
        let life = Life()
        defer { life.close() }
        await life.read([Life.weekly(100)], at: "2027-03-15 12:00")
        await life.read([Life.weekly(100, end: Life.end + 1)], at: "2027-03-15 13:00")
        await life.read([Life.weekly(100, end: Life.end - 1)], at: "2027-03-15 14:00")
        #expect(life.macOS.handedOver == 1)
        #expect(life.ahead == [Life.end])
    }

    @Test("a reset time that moves takes the alert along")
    func moved() async {
        let life = Life()
        defer { life.close() }
        await life.read([Life.weekly(100)], at: "2027-03-15 12:00")
        await life.read([Life.weekly(100, end: Life.end + 7200)], at: "2027-03-15 13:00")
        #expect(life.ahead == [Life.end + 7200])
        #expect(life.shown.isEmpty)
    }

    @Test("not for the 5-hour limit while the week is full")
    func behindTheWeek() async {
        let life = Life()
        defer { life.close() }
        await life.read([Life.session(100, end: sessionEnd), Life.weekly(98)], at: "2027-03-15 12:00")
        #expect(life.ahead == [sessionEnd, Life.end])
        await life.read([Life.session(100, end: sessionEnd), Life.weekly(100)], at: "2027-03-15 13:00")
        #expect(life.ahead == [Life.end])
        await life.read([Life.session(0, end: nil), Life.weekly(100)], at: "2027-03-15 15:00")
        await life.read([Life.session(0, end: nil), Life.weekly(0, end: next)], at: "2027-03-19 15:10")
        #expect(life.titles == ["Limit should be available again"])
        #expect(life.shown.last?.limit == "Weekly · all models")
    }

    @Test("still full after its time: taken back, and told once a reading shows it free")
    func stillFull() async {
        let life = Life()
        defer { life.close() }
        await life.read([Life.weekly(100)], at: "2027-03-18 12:00")
        await life.read([Life.weekly(100)], at: "2027-03-19 15:01")
        #expect(life.macOS.standing.count == 1)
        await life.read([Life.weekly(100)], at: "2027-03-19 15:10")
        #expect(life.macOS.standing.isEmpty)
        await life.read([Life.weekly(0, end: next)], at: "2027-03-19 16:00")
        #expect(life.titles == ["Limit should be available again", "Limit available again"])
        #expect(life.shown.last?.body == "Weekly · all models was full. It has reset.")
        #expect(life.macOS.standing.count == 1)
    }

    @Test("a check that fails takes nothing back; a blocked account does")
    func failed() async {
        let life = Life()
        defer { life.close() }
        await life.read([Life.weekly(100)], at: "2027-03-18 12:00")
        await life.fail(at: "2027-03-18 13:00")
        #expect(life.ahead == [Life.end])
        await life.fail(at: "2027-03-18 14:00", isBlocked: true)
        #expect(life.ahead.isEmpty)
        await life.fail(at: "2027-03-18 15:00")
        #expect(life.ahead == [Life.end])
    }

    /// Also for an agent that has no saved resets to ask for.
    @Test("off, unticked, hidden, forgotten or refused: macOS holds nothing, also after a restart", arguments: [true, false])
    func takenBack(asks: Bool) async {
        func held(_ change: (Life) async -> Void) async -> Int {
            let life = Life()
            defer { life.close() }
            await life.read([Life.weekly(100)], at: "2027-03-18 12:00", asks: asks)
            life.bench.restart()
            await life.read([Life.weekly(100)], at: "2027-03-18 12:05", asks: asks)
            #expect(life.ahead.count == 1)
            await change(life)
            return life.ahead.count
        }
        let now = Life.at("2027-03-18 12:10")
        #expect(await held { await $0.bench.desk.setOn(false, now: now) } == 0)
        #expect(await held { await $0.bench.desk.set(.availableAgain, on: false, now: now) } == 0)
        #expect(await held { await $0.bench.desk.look(at: [], now: now) } == 0)
        #expect(await held { await $0.bench.desk.forget(account: "default", now: now) } == 0)
        #expect(await held { $0.macOS.answer = .refused; await $0.read([Life.weekly(100)], at: "2027-03-18 12:10") } == 0)
        #expect(await held { await $0.bench.desk.set(.runningLow, on: false, now: now) } == 1)
    }

    @Test("ticked again, it is handed over again")
    func tickedAgain() async {
        let life = Life()
        defer { life.close() }
        await life.read([Life.weekly(100)], at: "2027-03-18 12:00")
        await life.bench.desk.set(.availableAgain, on: false, now: Life.at("2027-03-18 12:01"))
        await life.bench.desk.set(.availableAgain, on: true, now: Life.at("2027-03-18 12:02"))
        #expect(life.ahead == [Life.end])
    }

    @Test("lost in a sleep: up to twelve hours late, never later")
    func late() async {
        for (day, count) in [("2027-03-20 02:00", 1), ("2027-03-20 04:00", 0)] {
            let life = Life()
            defer { life.close() }
            await life.read([Life.weekly(100)], at: "2027-03-18 12:00")
            life.macOS.held = [:]
            life.bench.restart(at: Life.at(day))
            await life.fail(at: day)
            #expect(life.shown.count == count)
        }
    }

    // MARK: - Emptied early

    @Test("reset early: said as soon as it is seen, and what waited is taken back")
    func early() async {
        let life = Life()
        defer { life.close() }
        await life.read([Life.weekly(95)], at: "2027-03-16 12:00")
        await life.read([Life.weekly(0)], at: "2027-03-16 13:00")
        #expect(life.shown.map(\.title) == ["Limit available again"])
        #expect(life.shown.map(\.body) == ["Weekly · all models was 95% used. It has reset early."])
        #expect(life.ahead.isEmpty)
        await life.read([Life.weekly(2)], at: "2027-03-16 14:00")
        #expect(life.shown.count == 1)
    }

    @Test("a limit that falls and doesn't empty was corrected, not reset: nothing changes")
    func corrected() async {
        let life = Life()
        defer { life.close() }
        await life.read([Life.weekly(95)], at: "2027-03-16 12:00")
        await life.read([Life.weekly(40)], at: "2027-03-16 13:00")
        #expect(life.shown.isEmpty && life.ahead == [Life.end])
    }

    @Test("a limit with room left isn't news")
    func earlyWithRoom() async {
        let life = Life()
        defer { life.close() }
        await life.read([Life.weekly(70)], at: "2027-03-16 12:00")
        await life.read([Life.weekly(0)], at: "2027-03-16 13:00")
        #expect(life.shown.isEmpty)
    }

    /// What the digest says of one saved reset, used between two answers or not.
    private func list(_ count: Int, checkedAt: String, used: UsedReset? = nil) -> SavedResetsStatus {
        let answer = Life.at(checkedAt)
        let resets = count == 0 ? [] : [ResetWorld.weekly(count, end: Life.at("2027-05-01 11:00"))]
        return SavedResetsStatus(
            SavedResetsInput(
                words: ResetWorld.words, owner: "owner-a",
                answer: .init(resets: resets, checkedAt: answer, failingSince: nil, failure: nil, used: used),
                times: nil),
            now: answer, calendar: Life.calendar, locale: ResetWorld.locale)
    }

    /// Whether using one moves the reset time isn't known, so both.
    @Test("emptied by a saved reset of their own: silent, also once the next list has said so", arguments: [0, 5 * 86400])
    func ownReset(movesBy seconds: TimeInterval) async {
        let life = Life()
        defer { life.close() }
        let after = Life.weekly(0, end: Life.end + seconds)
        await life.read([Life.weekly(95)], at: "2027-03-16 12:00", saved: list(1, checkedAt: "2027-03-16 12:00"))
        life.macOS.shown = []
        await life.read([after], at: "2027-03-16 13:00", saved: list(1, checkedAt: "2027-03-16 12:30"))
        #expect(life.shown.isEmpty)
        let used = UsedReset(after: Life.at("2027-03-16 12:30"), before: Life.at("2027-03-16 13:10"))
        await life.read([after], at: "2027-03-16 13:10", saved: list(0, checkedAt: "2027-03-16 13:10", used: used))
        await life.read([after], at: "2027-03-16 16:00", saved: list(0, checkedAt: "2027-03-16 15:10", used: used))
        #expect(life.shown.isEmpty && life.ahead.isEmpty)
    }

    @Test("not by one of theirs: told as soon as the list says that it is still there")
    func vendorReset() async {
        let life = Life()
        defer { life.close() }
        await life.read([Life.weekly(95)], at: "2027-03-16 12:00", saved: list(1, checkedAt: "2027-03-16 12:00"))
        life.macOS.shown = []
        await life.read([Life.weekly(0)], at: "2027-03-16 13:00", saved: list(1, checkedAt: "2027-03-16 12:30"))
        #expect(life.shown.isEmpty)
        await life.read([Life.weekly(0)], at: "2027-03-16 13:30", saved: list(1, checkedAt: "2027-03-16 13:30"))
        #expect(life.titles == ["Limit available again"])
    }

    @Test("a list that doesn't come holds it back for two hours")
    func noList() async {
        let life = Life()
        defer { life.close() }
        let old = list(1, checkedAt: "2027-03-16 12:30")
        await life.read([Life.weekly(95)], at: "2027-03-16 12:35", saved: old)
        life.macOS.shown = []
        await life.read([Life.weekly(0)], at: "2027-03-16 13:00", saved: old)
        await life.read([Life.weekly(0)], at: "2027-03-16 14:50", saved: old)
        #expect(life.shown.isEmpty)
        await life.read([Life.weekly(0)], at: "2027-03-16 15:05", saved: old)
        #expect(life.titles == ["Limit available again"])
    }

    @Test("without a banner when the reset itself was announced within the hour")
    func announced() async {
        let life = Life()
        defer { life.close() }
        await life.read([Life.weekly(95)], at: "2027-03-16 12:00")
        life.macOS.shown = []
        let now = Life.at("2027-03-16 13:00")
        await life.bench.desk.look(
            at: [Life.account(
                .init(at: now, errorPercent: 90, limits: [Life.weekly(0)]),
                announced: [Announcement(
                    key: "a", startsAt: .distantPast, words: VendorWords(headline: "A reset", text: nil, source: "s"))])],
            now: now)
        #expect(life.titles == ["Claude announced a reset"])
        #expect(life.macOS.restored.count == 1)
    }
}

@Suite("Limit alerts: about to reset unused")
@MainActor
struct AboutToResetTests {
    typealias Life = LimitLife

    @Test("two readings of the last day agree that 40% or more is left")
    func words() async {
        let life = Life()
        defer { life.close() }
        await life.read([Life.weekly(30)], at: "2027-03-18 14:00")
        await life.read([Life.weekly(30)], at: "2027-03-18 15:30")
        #expect(life.shown.isEmpty)
        await life.read([Life.weekly(31)], at: "2027-03-18 16:00")
        #expect(life.titles == ["Limit about to reset unused"])
        #expect(life.shown.map(\.body) == ["Weekly · all models: 69% is left. It resets on Friday, Mar 19 at 15:00."])
        await life.read([Life.weekly(32)], at: "2027-03-18 17:00")
        #expect(life.shown.count == 1)
    }

    @Test("not when less is left, or will be by the forecast")
    func enoughUsed() async {
        for limit in [Life.weekly(61), Life.weekly(40, projected: 75)] {
            let life = Life()
            defer { life.close() }
            await life.read([Life.weekly(30)], at: "2027-03-18 14:00")
            for hour in 16...20 { await life.read([limit], at: "2027-03-18 \(hour):00") }
            #expect(life.shown.isEmpty)
        }
    }

    @Test("only for the whole week, not for a model's")
    func wholeWeek() async {
        let life = Life()
        defer { life.close() }
        for hour in 14...20 { await life.read([Life.model(10)], at: "2027-03-18 \(hour):00") }
        #expect(life.shown.isEmpty)
    }

    @Test("held at night until eight in the morning, and never in the last three hours")
    func night() async {
        let morning = Life.at("2027-03-19 21:00"), early = Life.at("2027-03-19 10:30")
        for (end, told) in [(morning, "2027-03-19 08:00"), (early, nil)] {
            let life = Life()
            defer { life.close() }
            await life.read([Life.weekly(30, end: end)], at: "2027-03-18 09:00")
            await life.read([Life.weekly(30, end: end)], at: "2027-03-18 22:30")
            await life.read([Life.weekly(30, end: end)], at: "2027-03-18 23:30")
            await life.read([Life.weekly(30, end: end)], at: "2027-03-19 07:50")
            #expect(life.shown.isEmpty)
            await life.read([Life.weekly(30, end: end)], at: "2027-03-19 08:00")
            #expect(life.shown.count == (told == nil ? 0 : 1))
        }
    }

    @Test("silent in the third week in a row, and back after a week that was used")
    func weeksInARow() async {
        let life = Life()
        defer { life.close() }
        var told: [Int] = []
        for week in 0..<6 {
            let end = Life.end + Double(week) * Life.week
            func read(_ percent: Int, _ before: TimeInterval) async {
                let now = end - before
                life.macOS.run(to: now)
                await life.bench.desk.look(
                    at: [Life.account(.init(at: now, errorPercent: 90, limits: [Life.weekly(percent, end: end)]))], now: now)
            }
            await read(5, 5 * 86400)
            let used = week == 3 ? 80 : 20
            await read(used, 23 * 3600)
            await read(used, 22 * 3600)
            await read(used, 3600)
            told.append(life.titles.filter { $0 == LimitWords.unusedTitle }.count)
        }
        #expect(told == [1, 2, 2, 2, 3, 4])
    }

    @Test("not after the limit was reset early: of course much is left")
    func afterEarlyReset() async {
        let life = Life()
        defer { life.close() }
        await life.read([Life.weekly(70)], at: "2027-03-17 12:00")
        await life.read([Life.weekly(0)], at: "2027-03-17 13:00")
        for hour in 15...20 { await life.read([Life.weekly(3)], at: "2027-03-18 \(hour):00") }
        #expect(life.shown.isEmpty)
    }
}

@Suite("Limit alerts: boxes, card and files")
@MainActor
struct LimitAlertDeskTests {
    typealias Life = LimitLife

    @Test("whoever has alerts on already gets all three without doing anything")
    func startByThemselves() async {
        let life = Life()
        defer { life.close() }
        // As an older version leaves it: alerts on, and nothing about boxes.
        #expect(LimitAlert.allCases.allSatisfy { life.bench.settings.object(forKey: AlertDesk.boxKey($0)) == nil })
        #expect(life.bench.desk.limitAlerts == Set(LimitAlert.allCases))
        for hour in 14...16 { await life.read([Life.weekly(30)], at: "2027-03-18 \(hour):05") }
        await life.read([Life.weekly(95)], at: "2027-03-18 17:00")
        life.macOS.run(to: Life.end)
        #expect(life.titles == [LimitWords.unusedTitle, "Limit running low", "Limit should be available again"])
    }

    @Test("an unticked box stays so, over a restart and alerts turned off and on", arguments: LimitAlert.allCases)
    func untickedStays(box: LimitAlert) async {
        let life = Life()
        defer { life.close() }
        let rest = Set(LimitAlert.allCases).subtracting([box])
        await life.bench.desk.set(box, on: false)
        life.bench.restart()
        #expect(life.bench.desk.limitAlerts == rest)
        await life.bench.desk.setOn(false)
        life.bench.restart()
        #expect(life.bench.desk.limitAlerts == rest)
        await life.bench.desk.setOn(true)
        #expect(life.bench.desk.limitAlerts == rest)
        life.bench.restart()
        #expect(life.bench.desk.limitAlerts == rest)
        // Only the person ticks it again.
        await life.bench.desk.set(box, on: true)
        life.bench.restart()
        #expect(life.bench.desk.limitAlerts == Set(LimitAlert.allCases))
    }

    @Test("with alerts off the boxes are ticked, and turning alerts on keeps them so")
    func tickedWhileOff() async {
        let life = Life(isOn: false)
        defer { life.close() }
        #expect(life.bench.desk.limitAlerts == Set(LimitAlert.allCases))
        await life.bench.desk.setOn(true)
        life.bench.restart()
        #expect(life.bench.desk.limitAlerts == Set(LimitAlert.allCases))
    }

    @Test("'available again' stays with macOS when the app quits, and isn't told twice when it opens again")
    func closed() async {
        for opensAgain in ["2027-03-19 14:00", "2027-03-19 15:10"] {
            let life = Life()
            defer { life.close() }
            await life.read([Life.weekly(100)], at: "2027-03-18 12:00")
            // Quitting takes nothing back: the desk is gone, macOS keeps it.
            life.bench.restart(at: Life.at(opensAgain))
            #expect(life.ahead == [Life.end])
            let isFree = Life.at(opensAgain) > Life.end
            await life.read(
                [isFree ? Life.weekly(2, end: Life.end + Life.week) : Life.weekly(100)], at: opensAgain)
            await life.read([Life.weekly(3, end: Life.end + Life.week)], at: "2027-03-19 15:30")
            #expect(life.titles == ["Limit should be available again"])
            #expect(life.macOS.handedOver == 1 && life.ahead.isEmpty)
        }
    }

    @Test("the card says which comes with the app closed, and which two only while it is open")
    func cardWords() {
        let app = "Agent Usage", closed = "Comes even while Agent Usage is closed."
        let boxes = LimitAlert.allCases.map { AlertsPhrasing.box($0, errorPercent: 85, app: app) }
        #expect(boxes.map { $0.detail.hasSuffix(closed) } == LimitAlert.allCases.map { $0 == .availableAgain })
        #expect(boxes[0].detail.contains("now 85%") && boxes[2].detail.contains("40% or more"))
        #expect(AlertsPhrasing.aboutLimits(app: app)
            == "Running low and About to reset unused come while Agent Usage is open."
            + " Each comes once per limit until it resets. They name the account and the limit, never your email.")
        // By the names their boxes have.
        #expect(AlertsPhrasing.aboutLimits(app: app).hasPrefix("\(boxes[0].title) and \(boxes[2].title) come"))
    }

    @Test("two accounts are told of apart")
    func accounts() async {
        let life = Life()
        defer { life.close() }
        for (hour, percents) in [(10, (50, 50)), (11, (92, 50)), (12, (93, 91))] {
            let now = Life.at("2027-03-15 \(hour):00")
            await life.bench.desk.look(
                at: [("default", percents.0, "Client work"), ("claude.b", percents.1, "personal")].map {
                    Life.account(.init(at: now, errorPercent: 90, limits: [Life.weekly($0.1)]), name: $0.2, key: $0.0)
                }, now: now)
        }
        #expect(life.shown.map(\.subtitle) == ["Claude Code · Client work", "Claude Code · personal"])
        #expect(life.shown.map(\.account) == ["default", "claude.b"])
    }

    @Test("no id that 0.104.0 would clear away, and the desk clears its own")
    func ids() async {
        #expect(!LimitAlerts.id(.runningLow, ["a"], at: Life.end, account: "default").hasPrefix("reset|"))
        let life = Life()
        defer { life.close() }
        await life.read([Life.weekly(70)], at: "2027-03-15 10:00")
        await life.read([Life.weekly(91)], at: "2027-03-15 11:00")
        #expect(life.macOS.standing.count == 1)
        await life.read([Life.weekly(2, end: Life.end + Life.week)], at: "2027-03-19 15:30")
        #expect(!life.macOS.standing.contains { $0.contains("runningLow") })
    }

    /// `alerts.json` as 0.104.0 declares it (tag v0.104.0, `AlertMemory`). Told
    /// resets and lists are the same types today.
    private struct Memory0104: Codable {
        var announcements: [AlertMemory.Told] = []
        var saved: [AlertMemory.List]?
    }

    @Test("a file 0.104.0 wrote is read, and 0.104.0 can read ours and write it back")
    func otherVersions() async throws {
        let life = Life()
        defer { life.close() }
        try FileManager.default.createDirectory(at: life.bench.folder, withIntermediateDirectories: true)
        try Data("""
            {
              "announcements" : [
                {"account" : "default", "isTakenBack" : false, "key" : "a", "toldAt" : 800000000}
              ],
              "saved" : []
            }
            """.utf8).write(to: life.bench.file)
        life.bench.restart()
        let gift = Announcement(
            key: "a", startsAt: .distantPast, words: VendorWords(headline: "A reset", text: nil, source: "s"))
        func look(_ percent: Int, _ date: String) async {
            let now = Life.at(date)
            await life.bench.desk.look(
                at: [Life.account(.init(at: now, errorPercent: 90, limits: [Life.weekly(percent)]), announced: [gift])],
                now: now)
        }
        await look(70, "2027-03-15 10:00")
        await look(91, "2027-03-15 11:00")
        #expect(life.titles == ["Limit running low"])

        let old = try JSONDecoder().decode(Memory0104.self, from: Data(contentsOf: life.bench.file))
        #expect(old.announcements.map(\.key) == ["a"])
        try JSONEncoder().encode(old).write(to: life.bench.file)
        life.bench.restart()
        await look(92, "2027-03-15 12:00")
        await look(93, "2027-03-15 13:00")
        #expect(life.titles == ["Limit running low"])
    }

    @Test("a reading comes from a good check only: not from one that failed, nor from an old one")
    func readings() throws {
        func digest(_ edit: (inout [String: Any]) -> Void = { _ in }) throws -> LiveState {
            let url = try #require(Bundle.module.url(
                forResource: "live-state-v1", withExtension: "json", subdirectory: "Fixtures/digest"))
            var object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            edit(&object)
            return try LiveState.decoder().decode(LiveState.self, from: JSONSerialization.data(withJSONObject: object))
        }
        func engine(_ key: String, _ value: Any) -> (inout [String: Any]) -> Void {
            {
                var engine = $0["engine"] as? [String: Any] ?? [:]
                engine[key] = value
                $0["engine"] = engine
            }
        }
        let good = try digest()
        let reading = try #require(AlertReading(good, errorPercent: 85))
        #expect(reading.at == good.engine.fetchedAt && reading.errorPercent == 85)
        #expect(reading.limits.map(\.name) == good.meters.filter { $0.percent != nil }.map(\.label))
        #expect(reading.limits.map(\.resetsAt) == good.meters.filter { $0.percent != nil }.map(\.resetsAt))
        #expect(!good.isAccountBlocked)
        #expect(AlertReading(try digest(engine("asOf", "2026-08-16T09:00:00Z")), errorPercent: 85) == nil)
        for (code, isBlocked) in [("network", false), ("signInExpired", false), ("noCredentials", true), ("paymentLapsed", true)] {
            let failed = try digest(engine("error", ["code": code, "text": "x"]))
            #expect(AlertReading(failed, errorPercent: 85) == nil)
            #expect(failed.isAccountBlocked == isBlocked)
        }
    }

    @Test("a day is long also when the clocks make it shorter, and a limit without a length goes by its rank")
    func kinds() {
        func limit(_ window: TimeInterval?, _ rank: Int) -> AlertLimit {
            AlertLimit(name: "a", percent: 1, resetsAt: nil, window: window, rank: rank)
        }
        #expect(!limit(23 * 3600, 0).isShort && limit(5 * 3600, 1).isShort && limit(nil, 0).isShort)
        #expect(limit(nil, 1).isWholeWeek && !limit(nil, 2).isWholeWeek && !limit(86400, 1).isWholeWeek)
    }
}
