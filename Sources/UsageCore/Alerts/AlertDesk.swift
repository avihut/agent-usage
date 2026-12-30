import Foundation
import Observation

public enum AlertPermission: Sendable, Equatable {
    /// Not read yet, or this process has no way to send.
    case unknown
    case notAsked
    case allowed
    case refused
}

/// What talks to macOS. The app has the only real one (`AlertSender`; a lint
/// rule holds that), the tests a recording one.
@MainActor
public protocol AlertDelivery: AnyObject {
    /// Reads the answer; never shows the prompt.
    func permission() async -> AlertPermission
    /// Shows macOS's prompt, the first time. Only `AlertDesk.setOn` calls it.
    func ask() async -> AlertPermission
    func post(_ alert: Alert) async throws
    /// Our alerts in Notification Center, by id.
    func delivered() async -> Set<String>
    func withdraw(_ ids: Set<String>)
    /// Hands one over for later, in place of any with the same id.
    func schedule(_ planned: PlannedAlert) async throws
    /// What macOS still holds of those, as it was handed over.
    func waiting() async -> [PlannedAlert]
    func cancel(_ ids: Set<String>)
}

/// Switch, memory and delivery around the rules (`ResetAlerts` for what is
/// announced, `SavedResetAlerts` for an account's own list, `LimitAlerts` for
/// its limits, `UnshownNoticeAlerts` for the notice that saved resets are on). It lives in
/// the app's process and nowhere else: the engine only publishes what it
/// knows, so a change of host can't tell anything twice.
@MainActor
@Observable
public final class AlertDesk {
    public static let onKey = "alertsOn"
    /// THE TWO CHOICES ABOUT LIMITS (2026-12-31). Whoever has alerts on before
    /// there were any about limits: do these start by themselves?
    nonisolated public static let limitsStartByThemselves = true
    /// Does "available again" come with the app closed too?
    nonisolated public static let freeComesWhenClosed = true

    /// The person's wish. It stands when macOS says no, so allowing it later
    /// in System Settings is enough.
    public private(set) var isOn: Bool
    public private(set) var permission: AlertPermission
    /// The ticked boxes.
    public private(set) var limitAlerts: Set<LimitAlert>

    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private let delivery: (any AlertDelivery)?
    @ObservationIgnored private let calendar: () -> Calendar
    @ObservationIgnored private let locale: Locale
    @ObservationIgnored private let freeComesWhenClosed: Bool
    /// Since when the app has been open on a Mac that was awake. What was due
    /// before that came unseen, or not at all.
    @ObservationIgnored private var watchingSince: Date
    /// Seconds the Mac has been awake, at that moment.
    @ObservationIgnored private let uptime: @MainActor (Date) -> TimeInterval
    @ObservationIgnored private var lastCall: (at: Date, uptime: TimeInterval)
    @ObservationIgnored private var memory = AlertMemory()
    /// What the file holds. Differs from `memory` until a write succeeds.
    @ObservationIgnored private var saved = AlertMemory()
    /// Nil before the first look: nobody is known yet, which is not "nobody".
    @ObservationIgnored private var accounts: [AlertAccount]?
    @ObservationIgnored private var lookedAt = Date.distantPast
    /// The alerts that were last allowed to stay, so that Notification Center
    /// is asked only when that changed.
    @ObservationIgnored private var standing: Standing?
    /// macOS may hold reminders of ours. With alerts on, true at first: whoever
    /// ran before may have left some. With alerts never on, macOS isn't touched.
    @ObservationIgnored private var mayHaveWaiting: Bool
    /// The clock of the newest call: a round that began before it goes on with it.
    @ObservationIgnored private var clock = Date.distantPast
    /// When the running round of `tell` began.
    @ObservationIgnored private var tellingSince: Date?
    @ObservationIgnored private var hasMore = false

    private struct Standing: Equatable {
        /// Nil while that can't be told for every account.
        let announced: Set<String>?
        let saved: SavedResetAlerts.Standing
        /// Nil as above.
        let unshown: Set<String>?
        let limits: Set<String>

        func allows(_ id: String) -> Bool {
            if LimitAlerts.isOurs(id) { return limits.contains(id) }
            if SavedResetAlerts.isOurs(id) { return saved.allows(id) }
            if let owners = UnshownNoticeAlerts.owners(in: id) {
                return unshown.map { !$0.isDisjoint(with: owners) } ?? true
            }
            return announced.map { $0.contains(id) } ?? true
        }
    }

    public init(
        defaults: UserDefaults, fileURL: URL, delivery: any AlertDelivery, startedAt: Date = Date(),
        calendar: @escaping () -> Calendar = { .current }, locale: Locale = .current,
        limitsStartByThemselves: Bool = AlertDesk.limitsStartByThemselves,
        freeComesWhenClosed: Bool = AlertDesk.freeComesWhenClosed,
        uptime: @escaping @MainActor (Date) -> TimeInterval = { _ in ProcessInfo.processInfo.systemUptime }
    ) {
        self.defaults = defaults
        self.fileURL = fileURL
        self.delivery = delivery
        watchingSince = startedAt
        self.calendar = calendar
        self.locale = locale
        self.freeComesWhenClosed = freeComesWhenClosed
        self.uptime = uptime
        lastCall = (startedAt, uptime(startedAt))
        isOn = defaults.bool(forKey: Self.onKey)
        mayHaveWaiting = defaults.bool(forKey: Self.onKey)
        permission = .unknown
        // Decided once, for whoever had alerts on before: from then on the
        // boxes are the person's.
        if defaults.bool(forKey: Self.onKey) { Self.fillBoxes(limitsStartByThemselves, in: defaults) }
        limitAlerts = Set(LimitAlert.allCases.filter {
            defaults.object(forKey: Self.boxKey($0)) == nil || defaults.bool(forKey: Self.boxKey($0))
        })
        // Missing or broken: told again rather than swallowed.
        if let data = try? Data(contentsOf: fileURL),
           let known = try? JSONDecoder().decode(AlertMemory.self, from: data) {
            memory = known
            saved = known
        }
    }

    /// A picture of the card: reads no setting, writes nothing, sends nothing.
    /// What a demo, a snapshot and an unbundled run get.
    public init(
        pictured isOn: Bool, permission: AlertPermission = .unknown,
        limitAlerts: Set<LimitAlert> = Set(LimitAlert.allCases)
    ) {
        defaults = nil
        fileURL = nil
        delivery = nil
        watchingSince = .distantPast
        calendar = { .current }
        locale = .current
        freeComesWhenClosed = false
        uptime = { _ in 0 }
        lastCall = (.distantPast, 0)
        mayHaveWaiting = false
        self.isOn = isOn
        self.permission = permission
        self.limitAlerts = limitAlerts
    }

    static func boxKey(_ alert: LimitAlert) -> String { "alerts.\(alert.rawValue)" }

    /// Only boxes nobody has touched.
    private static func fillBoxes(_ isTicked: Bool, in defaults: UserDefaults) {
        for alert in LimitAlert.allCases where defaults.object(forKey: boxKey(alert)) == nil {
            defaults.set(isTicked, forKey: boxKey(alert))
        }
    }

    /// One of the boxes. It never asks macOS anything.
    public func set(_ alert: LimitAlert, on isTicked: Bool, now: Date = Date()) async {
        guard delivery != nil else { return }
        if isTicked { limitAlerts.insert(alert) } else { limitAlerts.remove(alert) }
        defaults?.set(isTicked, forKey: Self.boxKey(alert))
        await tell(now: now)
    }

    /// Turning it on is the ONE place macOS's prompt can come from (§10).
    public func setOn(_ on: Bool, now: Date = Date()) async {
        guard let delivery else { return }
        isOn = on
        defaults?.set(on, forKey: Self.onKey)
        // They were in front of the person as they turned it on.
        if on, let defaults { Self.fillBoxes(true, in: defaults) }
        followLimits(now: now)
        // Off too: whatever is there goes, also what the file lost track of.
        mayHaveWaiting = true
        if on { permission = await delivery.ask() }
        await tell(now: now)
    }

    /// The answer can change in System Settings while the app runs.
    public func readPermission(now: Date = Date()) async {
        guard let delivery else { return }
        permission = await delivery.permission()
        await tell(now: now)
    }

    /// Every shown account, at every new digest. Call it only with a digest in
    /// hand: the alerts of an account that is missing here are taken back.
    public func look(at accounts: [AlertAccount], now: Date = Date()) async {
        memory.settleQuiet(self.accounts ?? [], accounts, now: now)
        self.accounts = accounts
        lookedAt = now
        // Off or refused too: an offer that ends meanwhile has still ended.
        memory.follow(accounts, now: now)
        memory.followSaved(accounts, now: now)
        followLimits(now: now)
        await tell(now: now)
    }

    /// With alerts off nothing is kept of the limits, so turning them on is a
    /// first look: what is true by then isn't told.
    private func followLimits(now: Date) {
        if isOn { memory.followLimits(accounts ?? [], now: now) } else { memory.limits = nil }
    }

    /// The app quits. What macOS holds stays with it, if that is to come with
    /// the app closed.
    public func close() {
        guard !freeComesWhenClosed, isOn, let delivery else { return }
        let ids = Set((memory.limits ?? []).compactMap { $0.free?.isGiven == true && $0.free?.isDone == false ? $0.free?.id : nil })
        if !ids.isEmpty { delivery.cancel(ids) }
    }

    /// The person deletes the account's data: what was told of it goes too.
    public func forget(account: String, now: Date = Date()) async {
        accounts?.removeAll { $0.key == account }
        memory.announcements.removeAll { $0.account == account }
        memory.lists.removeAll { $0.account == account }
        memory.limits?.removeAll { $0.account == account }
        await tell(now: now)
    }

    /// Whose saved resets it still knows of for an account
    /// (`SavedResetsStatus.owner`), also after somebody else signed in there.
    public func savedOwners(of account: String) -> [String] {
        memory.lists.filter { $0.account == account }.map(\.owner)
    }

    /// Longer than macOS ever takes to answer.
    static let givesUpAfter: TimeInterval = 600

    /// One run at a time, or two digests in a row would tell the same thing
    /// twice; what came in meanwhile is taken by another round. A run that
    /// macOS never answers is given up, or no alert would come until the app
    /// is started again.
    private func tell(now: Date) async {
        hasMore = true
        clock = now
        noteSleep(now: now)
        if let tellingSince, abs(now.timeIntervalSince(tellingSince)) < Self.givesUpAfter { return }
        tellingSince = now
        defer { if tellingSince == now { tellingSince = nil } }
        while hasMore {
            hasMore = false
            await save()
            await tellNews()
            await tellLimits()
            await tellSaved()
            await tellUnshown()
            await takeBack()
        }
    }

    /// More time has passed than the Mac was awake for: it slept, or its clock
    /// was set.
    private func noteSleep(now: Date) {
        let uptime = uptime(now)
        if now.timeIntervalSince(lastCall.at) - (uptime - lastCall.uptime) > Self.macOSIsLate {
            watchingSince = now
        }
        lastCall = (now, uptime)
    }

    private func tellNews() async {
        guard let delivery, isOn, let accounts else { return }
        let news = ResetAlerts.news(for: accounts, told: memory)
        guard !news.isEmpty else { return }
        let answer = await delivery.permission()
        if answer != permission { permission = answer }
        for item in news {
            // Off, refused, or not taken by macOS: not marked as told, so the
            // next look tries again.
            guard isOn, answer == .allowed else { return }
            // One announcement can stand in two notices.
            guard memory.wants(item.key, account: item.account) else { continue }
            let foundAt = lookedAt
            guard (try? await delivery.post(item.alert)) != nil else { continue }
            memory.tell(item.key, account: item.account, at: foundAt)
            // It may be gone from the panel by now.
            standing = nil
            await save()
        }
    }

    /// What a limit has to tell. "Told twice beats not told" isn't true here: the
    /// panel says it too. So whatever may not be sent now is over with.
    private func tellLimits() async {
        guard let delivery, isOn, let accounts else { return }
        let news = LimitAlerts.news(for: accounts, told: memory, now: clock, calendar: calendar(), locale: locale)
        guard !news.isEmpty || memory.hasLimitsToFree else { return }
        let answer = await delivery.permission()
        if answer != permission { permission = answer }
        for item in news {
            guard isOn else { return }
            let isWanted = answer == .allowed && limitAlerts.contains(item.kind)
            // Not taken by macOS: still true at the next look, and tried again.
            if isWanted, (try? await delivery.post(item.alert)) == nil { continue }
            let mark = AlertMemory.Mark(id: isWanted ? item.alert.id : nil)
            memory.edit(limits: item.limits, of: item.account) {
                switch item.kind {
                case .runningLow: $0.low = mark
                case .aboutToReset:
                    $0.unused = mark
                    if isWanted { $0.unusedWeeks = ($0.unusedWeeks ?? 0) + 1 }
                case .availableAgain: break
                }
            }
            standing = nil
            await save()
        }
        guard isOn else { return }
        await tellFree(delivery, accounts, isAllowed: answer == .allowed && limitAlerts.contains(.availableAgain))
        await save()
    }

    /// "Available again" is handed to macOS while the limit is still full, like
    /// the reminders of a saved reset (`remind`).
    private func tellFree(_ delivery: any AlertDelivery, _ accounts: [AlertAccount], isAllowed: Bool) async {
        let waiting = Dictionary(
            await delivery.waiting().filter { LimitAlerts.isOurs($0.alert.id) }.map { ($0.alert.id, $0) },
            uniquingKeysWith: { first, _ in first })
        let now = clock
        let plan = LimitAlerts.plan(for: accounts, told: memory, now: now, calendar: calendar(), locale: locale)
        let due = plan.filter { $0.planned.at <= now }
        let delivered = due.isEmpty ? [] : await delivery.delivered()
        for item in due {
            guard isOn else { return }
            let id = item.planned.alert.id
            let late = now.timeIntervalSince(item.planned.at)
            if isAllowed, waiting[id] != nil, late < Self.macOSIsLate { continue }
            let wasGiven = memory.limits?.contains { $0.account == item.account && $0.free?.id == id } ?? false
            let hasCome = delivered.contains(id)
                || (waiting[id] == nil && wasGiven && item.planned.at >= watchingSince)
            let isTold = hasCome || (isAllowed && late < LimitAlerts.tooLateAfter)
            if isTold, !hasCome, (try? await delivery.post(item.planned.alert)) == nil { continue }
            memory.edit(limits: item.limits, of: item.account) {
                $0.free?.isDone = true
                $0.free?.id = isTold ? id : nil
            }
            standing = nil
        }
        let later = isAllowed ? plan.filter { $0.planned.at > now } : []
        for item in later where waiting[item.planned.alert.id] != item.planned {
            guard isOn else { return await takeBackWaiting(delivery) }
            if waiting[item.planned.alert.id] != nil,
               item.planned.at.timeIntervalSince(now) < Self.macOSIsLate { continue }
            guard (try? await delivery.schedule(item.planned)) != nil else { continue }
            mayHaveWaiting = true
            memory.edit(limits: item.limits, of: item.account) {
                $0.free?.isGiven = true
                $0.free?.id = item.planned.alert.id
            }
        }
        let wanted = Set((later + (isAllowed ? due : [])).map(\.planned.alert.id))
        let stale = Set(waiting.keys).subtracting(wanted)
        guard !stale.isEmpty else { return }
        delivery.cancel(stale)
        forgetGiven(stale)
    }

    /// What macOS doesn't hold any more was never handed over.
    private func forgetGiven(_ ids: Set<String>) {
        for index in (memory.limits ?? []).indices {
            guard let free = memory.limits?[index].free, !free.isDone, let id = free.id, ids.contains(id) else { continue }
            memory.limits?[index].free?.isGiven = false
            memory.limits?[index].free?.id = nil
        }
    }

    /// Somebody still has to be shown the notice that saved resets are on.
    private func tellUnshown() async {
        guard let delivery, isOn, let accounts else { return }
        let news = UnshownNoticeAlerts.news(
            for: accounts, told: memory.toldUnshown ?? [], now: clock, calendar: calendar(), locale: locale)
        guard !news.isEmpty else { return }
        let answer = await delivery.permission()
        if answer != permission { permission = answer }
        for item in news {
            guard isOn, answer == .allowed else { return }
            guard (try? await delivery.post(item.alert)) != nil else { continue }
            memory.toldUnshown = (memory.toldUnshown ?? []) + item.owners
            standing = nil
            await save()
        }
    }

    /// An account's own list: what is new, and the reminders. Those are handed
    /// to macOS ahead of time, so they come with the app closed.
    private func tellSaved() async {
        guard let delivery, memory.hasSavedResets || mayHaveWaiting else { return }
        guard isOn else { return await takeBackWaiting(delivery) }
        if memory.hasSavedResets {
            let answer = await delivery.permission()
            if answer != permission { permission = answer }
            // Refused, macOS would drop them without a word when they fall due.
            guard isOn, answer == .allowed else { return await takeBackWaiting(delivery) }
        }
        guard let accounts else { return }
        let news = SavedResetAlerts.news(
            for: accounts, told: memory, now: clock, calendar: calendar(), locale: locale)
        for item in news {
            guard isOn else { return }
            guard (try? await delivery.post(item.alert)) != nil else { continue }
            let toldAt = clock
            memory.edit(item.name.reset, account: item.name.account) {
                $0.told = item.count
                $0.toldAt = toldAt
                $0.isQuiet = false
            }
            standing = nil
            await save()
        }
        await remind(delivery, accounts)
        await save()
    }

    /// Macs sleep, restart and are switched off: what fell due is compared with
    /// what macOS still holds and what it shows.
    private func remind(_ delivery: any AlertDelivery, _ accounts: [AlertAccount]) async {
        let held = await delivery.waiting()
        // Their limits are forgotten, so `tellFree` had nothing to compare.
        let forgotten = memory.hasLimitsToFree ? [] : held.map(\.alert.id).filter(LimitAlerts.isOurs)
        if !forgotten.isEmpty { delivery.cancel(Set(forgotten)) }
        let waiting = Dictionary(
            held.filter { SavedResetAlerts.isOurs($0.alert.id) }.map { ($0.alert.id, $0) },
            uniquingKeysWith: { first, _ in first })
        let now = clock
        let plan = SavedResetAlerts.plan(
            for: accounts, told: memory, now: now, calendar: calendar(), locale: locale)
        let delivered = plan.due.isEmpty ? [] : await delivery.delivered()
        for due in plan.due {
            guard isOn else { return }
            let id = due.planned.alert.id
            // About to come by itself.
            if waiting[id] != nil, now.timeIntervalSince(due.planned.at) < Self.macOSIsLate { continue }
            let wasGiven = memory.reset(due.name.reset, account: due.name.account)?.given.contains(due.step) ?? false
            // Neither waiting nor there: it came and was cleared away, unless
            // nobody was watching. Then a restart or the Mac's sleep may have
            // swallowed it.
            let hasCome = delivered.contains(id)
                || (waiting[id] == nil && wasGiven && due.planned.at >= watchingSince)
            // In place of the one that waits: it has the same id. Cancelling
            // that id now could take the new one along.
            if !hasCome, (try? await delivery.post(due.planned.alert)) == nil { continue }
            memory.edit(due.name.reset, account: due.name.account) { $0.shown = due.step }
            standing = nil
        }
        var hasScheduled = false
        for later in plan.later {
            if waiting[later.planned.alert.id] != later.planned {
                guard isOn else { return await takeBackWaiting(delivery) }
                // Too close to be replaced: the old one is about to come.
                if waiting[later.planned.alert.id] != nil,
                   later.planned.at.timeIntervalSince(now) < Self.macOSIsLate { continue }
                guard (try? await delivery.schedule(later.planned)) != nil else { continue }
                mayHaveWaiting = true
                hasScheduled = true
            }
            memory.edit(later.name.reset, account: later.name.account) {
                if !$0.given.contains(later.step) { $0.given.append(later.step) }
            }
        }
        let wanted = Set((plan.later + plan.due).map(\.planned.alert.id))
        let stale = waiting.keys.filter { !wanted.contains($0) && !plan.standing.allows($0) }
        cancel(Set(stale), delivery)
        // Not while a list is still to come, nor when they were forgotten as
        // they were being handed over: another round looks again.
        if !memory.hasSavedResets, !hasScheduled, plan.standing.untouched.isEmpty, !memory.hasLimitsToFree {
            mayHaveWaiting = false
        }
    }

    /// How long macOS gets to deliver what is due.
    static let macOSIsLate: TimeInterval = 60

    /// Alerts are off or refused: macOS holds nothing of ours. What was told
    /// stays told. Off, and nothing was ever handed over, macOS isn't touched.
    private func takeBackWaiting(_ delivery: any AlertDelivery) async {
        guard mayHaveWaiting || memory.lists.contains(where: { $0.resets.contains { !$0.given.isEmpty } })
            || memory.hasLimitsToFree
        else { return }
        let waiting = Set(await delivery.waiting().map(\.alert.id).filter(Alert.isOurs))
        cancel(waiting, delivery)
        forgetGiven(waiting)
        for list in memory.lists.indices {
            for reset in memory.lists[list].resets.indices { memory.lists[list].resets[reset].given = [] }
        }
        mayHaveWaiting = false
        await save()
    }

    /// One that isn't held any more was never handed over: if it falls due
    /// after all, it is sent.
    private func cancel(_ ids: Set<String>, _ delivery: any AlertDelivery) {
        guard !ids.isEmpty else { return }
        delivery.cancel(ids)
        for id in ids { note(id) { reset, step in reset.given.removeAll { $0 == step } } }
    }

    private func note(_ id: String, _ body: (inout AlertMemory.Reset, Int) -> Void) {
        for list in memory.lists {
            for reset in list.resets {
                let name = SavedResetAlerts.Name(account: list.account, reset: reset.id)
                guard let step = ResetReminders.steps.first(where: { name.id($0) == id }) else { continue }
                memory.edit(reset.id, account: list.account) { body(&$0, step) }
            }
        }
    }

    /// Whatever was dismissed in the panel, withdrawn by the vendor, used or
    /// over leaves Notification Center too.
    private func takeBack() async {
        guard let delivery, isOn, let accounts else { return }
        let allowed = Standing(
            announced: ResetAlerts.standing(for: accounts),
            saved: SavedResetAlerts.plan(
                for: accounts, told: memory, now: clock, calendar: calendar(), locale: locale).standing,
            unshown: UnshownNoticeAlerts.standing(for: accounts), limits: memory.limitIDs(of: accounts))
        guard allowed != standing else { return }
        standing = allowed
        let stale = await delivery.delivered().filter { !allowed.allows($0) }
        guard !stale.isEmpty else { return }
        delivery.withdraw(stale)
        memory.takeBack(stale)
        await save()
    }

    /// Off the main thread, and only from `tell`, so one at a time. Not
    /// written: tried again at the next look, and after a restart told again,
    /// which beats not at all.
    private func save() async {
        guard let fileURL, memory != saved else { return }
        let memory = memory
        let isWritten = await Task.detached(priority: .utility) {
            (try? memory.write(to: fileURL)) != nil
        }.value
        if isWritten { saved = memory }
    }
}
