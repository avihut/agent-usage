import Foundation
import Testing

@testable import UsageCore

/// The alerts about a limit, against a macOS that only writes down what it is
/// told. Every account, percentage and date is invented.
@MainActor
struct LimitLife {
    static let calendar = ResetWorld.calendar("Pacific/Auckland")
    static func at(_ text: String) -> Date { ResetWorld.at(text, in: calendar) }

    /// The week of these tests ends then.
    static let end = at("2027-03-19 15:00")
    static let week: TimeInterval = 7 * 86400

    let bench: ResetAlertTests.Bench
    var macOS: ResetAlertTests.Recorder { bench.macOS }
    var shown: [Alert] { macOS.shown }
    var titles: [String] { macOS.shown.map(\.title) }
    var ahead: [Date] { macOS.held.values.map(\.at).sorted() }

    init(isOn: Bool = true, choices: (startByThemselves: Bool, whenClosed: Bool) = (true, true)) {
        bench = .init(isOn: isOn, calendar: Self.calendar, choices: choices)
    }

    static func weekly(_ percent: Int, end: Date? = end, projected: Int? = nil) -> AlertLimit {
        AlertLimit(
            name: "Weekly · all models", percent: percent, resetsAt: end, window: week, rank: 1, projected: projected)
    }

    static func model(_ percent: Int, end: Date? = end) -> AlertLimit {
        AlertLimit(name: "Weekly · Fable", percent: percent, resetsAt: end, window: week, rank: 2, model: "Fable")
    }

    static func session(_ percent: Int, end: Date?) -> AlertLimit {
        AlertLimit(name: "Session (5h)", percent: percent, resetsAt: end, window: 5 * 3600, rank: 0)
    }

    static func account(
        _ reading: AlertReading?, name: String? = nil, key: String = "default", saved: SavedResetsStatus? = nil,
        asks: Bool = true, isBlocked: Bool = false, announced: [Announcement]? = []
    ) -> AlertAccount {
        AlertAccount(
            key: key, providerID: "claude", agentName: "Claude Code", serviceName: "Claude", name: name,
            announced: announced, saved: saved, asksForSaved: asks, reading: reading, isBlocked: isBlocked)
    }

    /// Time passes to `date`, and a check reads these limits.
    func read(
        _ limits: [AlertLimit], at date: String, errorPercent: Int = 90, name: String? = nil,
        saved: SavedResetsStatus? = nil, asks: Bool = true
    ) async {
        let now = Self.at(date)
        macOS.run(to: now)
        await bench.desk.look(
            at: [Self.account(
                .init(at: now, errorPercent: errorPercent, limits: limits), name: name, saved: saved, asks: asks)],
            now: now)
    }

    /// A check that says nothing about the limits.
    func fail(at date: String, isBlocked: Bool = false) async {
        let now = Self.at(date)
        macOS.run(to: now)
        await bench.desk.look(at: [Self.account(nil, isBlocked: isBlocked)], now: now)
    }

    func close() { bench.close() }
}

@Suite("Limit alerts: running low")
@MainActor
struct RunningLowTests {
    typealias Life = LimitLife

    @Test("at the Error percentage: which account, which limit, how much, and when it resets")
    func words() async {
        let life = Life()
        defer { life.close() }
        await life.read([Life.weekly(70)], at: "2027-03-15 10:00", name: "Client work")
        #expect(life.shown.isEmpty)
        await life.read([Life.weekly(91)], at: "2027-03-15 11:00", name: "Client work")
        #expect(life.shown == [Alert(
            id: "limit|default|runningLow|\(Int(Life.end.timeIntervalSince1970 / 60))|Weekly · all models",
            title: "Limit running low", subtitle: "Claude Code · Client work",
            body: "Weekly · all models: 91% used. It resets on Friday, Mar 19 at 15:00.",
            providerID: "claude", account: "default", limit: "Weekly · all models")])
    }

    @Test("a full limit isn't said to run low")
    func full() async {
        let life = Life()
        defer { life.close() }
        await life.read([Life.weekly(80)], at: "2027-03-15 10:00")
        await life.read([Life.weekly(100)], at: "2027-03-15 11:00")
        #expect(life.titles == ["Limit full"])
    }

    @Test("once until the reset: not after a wobble, nor a restart, and again in the next week")
    func once() async {
        let life = Life()
        defer { life.close() }
        for (hour, percent) in [(10, 89), (11, 90), (12, 89), (13, 90), (14, 95)] {
            await life.read([Life.weekly(percent)], at: "2027-03-15 \(hour):00")
        }
        life.bench.restart()
        await life.read([Life.weekly(96)], at: "2027-03-15 15:00")
        #expect(life.titles == ["Limit running low"])
        let next = Life.end + Life.week
        await life.read([Life.weekly(3, end: next)], at: "2027-03-19 16:00")
        await life.read([Life.weekly(92, end: next)], at: "2027-03-23 16:00")
        #expect(life.titles.filter { $0 == "Limit running low" }.count == 2)
    }

    @Test("a restart between two readings hides nothing")
    func restart() async {
        let life = Life()
        defer { life.close() }
        await life.read([Life.weekly(70)], at: "2027-03-15 10:00")
        life.bench.restart()
        await life.read([Life.weekly(91)], at: "2027-03-15 11:00")
        #expect(life.titles == ["Limit running low"])
    }

    @Test("the first look only takes note, and so does turning alerts on")
    func firstLook() async {
        let life = Life(isOn: false)
        defer { life.close() }
        await life.read([Life.weekly(50)], at: "2027-03-15 10:00")
        await life.read([Life.weekly(93)], at: "2027-03-15 11:00")
        await life.bench.desk.setOn(true, now: Life.at("2027-03-15 11:01"))
        await life.read([Life.weekly(94)], at: "2027-03-15 12:00")
        #expect(life.shown.isEmpty)
    }

    @Test("moving the Error percentage tells nothing; the limit has to reach it")
    func threshold() async {
        let life = Life()
        defer { life.close() }
        await life.read([Life.weekly(85)], at: "2027-03-15 10:00")
        await life.read([Life.weekly(85)], at: "2027-03-15 11:00", errorPercent: 80)
        await life.read([Life.weekly(86)], at: "2027-03-15 12:00", errorPercent: 80)
        #expect(life.shown.isEmpty)
    }

    @Test("never for the 5-hour limit")
    func session() async {
        let life = Life()
        defer { life.close() }
        await life.read([Life.session(50, end: Life.at("2027-03-15 14:00"))], at: "2027-03-15 10:00")
        await life.read([Life.session(97, end: Life.at("2027-03-15 14:00"))], at: "2027-03-15 11:00")
        #expect(life.shown.isEmpty)
    }

    @Test("two limits with one reset share an alert")
    func together() async {
        let life = Life()
        defer { life.close() }
        await life.read([Life.weekly(70), Life.model(80)], at: "2027-03-15 10:00")
        await life.read([Life.weekly(90), Life.model(95)], at: "2027-03-15 11:00")
        #expect(life.shown.map(\.body) == [
            "Weekly · all models: 90% used. Weekly · Fable: 95% used. They reset on Friday, Mar 19 at 15:00."])
    }

    @Test("not taken by macOS: tried again; refused or unticked: over with")
    func notSent() async {
        let life = Life()
        defer { life.close() }
        await life.read([Life.weekly(70), Life.model(70, end: Life.end + 86400)], at: "2027-03-15 10:00")
        life.macOS.fails = true
        await life.read([Life.weekly(91), Life.model(70, end: Life.end + 86400)], at: "2027-03-15 11:00")
        life.macOS.fails = false
        await life.read([Life.weekly(92), Life.model(70, end: Life.end + 86400)], at: "2027-03-15 12:00")
        #expect(life.titles == ["Limit running low"])
        await life.bench.desk.set(.runningLow, on: false, now: Life.at("2027-03-15 12:01"))
        await life.read([Life.weekly(93), Life.model(94, end: Life.end + 86400)], at: "2027-03-15 13:00")
        await life.bench.desk.set(.runningLow, on: true, now: Life.at("2027-03-15 13:01"))
        await life.read([Life.weekly(94), Life.model(95, end: Life.end + 86400)], at: "2027-03-15 14:00")
        #expect(life.titles == ["Limit running low"])
    }

    // MARK: - A saved reset for it

    @Test("names a saved reset that fits, from a fresh list only, and asks for nothing")
    func savedReset() async {
        let now = Life.at("2027-03-15 11:00"), late = Life.at("2027-05-01 11:00")
        func body(_ resets: [SavedReset], checkedAt: Date = now, asks: Bool = true, _ limit: AlertLimit) async -> String? {
            let life = Life()
            defer { life.close() }
            let saved = ResetWorld.status(resets, checkedAt: checkedAt, now: now)
            let before = AlertLimit(
                name: limit.name, percent: 60, resetsAt: limit.resetsAt, window: limit.window, rank: limit.rank,
                model: limit.model)
            await life.read([before], at: "2027-03-15 10:00", saved: saved, asks: asks)
            life.macOS.shown = []
            await life.read([limit], at: "2027-03-15 11:00", saved: saved, asks: asks)
            return life.shown.first { $0.id.hasPrefix("limit|") }?.body
        }
        let plain = "Weekly · all models: 92% used. It resets on Friday, Mar 19 at 15:00."
        #expect(await body([ResetWorld.weekly(end: late)], Life.weekly(92)) == plain + " You have a saved reset for it.")
        #expect(await body([ResetWorld.weekly(2, end: late)], Life.weekly(92)) == plain + " You have 2 saved resets for it.")
        #expect(await body([ResetWorld.fable(end: late)], Life.weekly(92)) == plain)
        #expect(await body([ResetWorld.fable(end: late)], Life.model(92))?.hasSuffix("You have a saved reset for it.") == true)
        #expect(await body([ResetWorld.weekly(1, end: late, .notNow)], Life.weekly(92)) == plain)
        #expect(await body([ResetWorld.weekly(end: late)], asks: false, Life.weekly(92)) == plain)
        #expect(await body([ResetWorld.weekly(end: late)], checkedAt: now - 3 * 3600, Life.weekly(92)) == plain)
    }

    /// `Alerts/` works on what the engine has read. Nothing in it can reach the
    /// network, the engine or a command, so no alert can cause a request.
    @Test("no file of the alerts can ask for anything")
    func asksForNothing() throws {
        let folder = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources/UsageCore/Alerts")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        #expect(files.count > 5)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for word in ["URLSession", "URLRequest", "UsageEngine", "MeteringHost", "SavedResetsLedger", "SavedResetsClient",
                         "ControlCommand", "Process()", ".refresh("] {
                #expect(!text.contains(word), "\(file.lastPathComponent) says \(word)")
            }
        }
    }
}
