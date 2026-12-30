import Foundation

/// The alerts about a limit. Each has its own box in the settings.
public enum LimitAlert: String, Sendable, CaseIterable {
    /// It reached the Error percentage.
    case runningLow
    /// It was full, and its reset time has come.
    case availableAgain
    /// It resets within a day, and much of it is left.
    case aboutToReset
}

extension AlertMemory {
    /// One limit of one account, in the window it was last read in. Kept only
    /// while alerts are on.
    struct Limit: Codable, Sendable, Equatable {
        let account: String
        let name: String
        var readAt: Date
        var percent: Int
        /// As first seen, so that a time that wobbles by a second is the same.
        var resetsAt: Date?
        var isShort: Bool
        var isWholeWeek: Bool
        var pool: String?
        var low: Mark?
        var unused: Mark?
        /// The first reading of the last day found much of it unused.
        var wasUnused: Bool?
        /// Told so many weeks in a row.
        var unusedWeeks: Int?
        /// Emptied early, in this window.
        var wasEmptied: Bool?
        var free: Free?
        /// Still full past its time, or full without one: a reading has to
        /// show that it is free.
        var isOverdue: Bool?
    }

    /// Nothing, wanted, or over with. The id is there once macOS took it.
    struct Mark: Codable, Sendable, Equatable {
        var isWanted = false
        var id: String?
    }

    /// A limit that was full (or close to it) and is, or will be, free again.
    struct Free: Codable, Sendable, Equatable {
        /// The given reset time, or the reading that showed it.
        var at: Date
        /// How full it was.
        var percent: Int
        /// The reading before, where a reading showed it; nil for a given time.
        var seenSince: Date?
        var isEarly: Bool?
        /// macOS holds it, or held it.
        var isGiven = false
        var isDone = false
        var id: String?
    }

    var hasLimitsToFree: Bool { limits?.contains { $0.free?.isDone == false } ?? false }

    /// The alerts of these accounts that may stay in Notification Center.
    func limitIDs(of accounts: [AlertAccount]) -> Set<String> {
        Set((limits ?? []).filter { limit in accounts.contains { $0.key == limit.account } }
            .flatMap { [$0.low?.id, $0.unused?.id, $0.free?.id] }.compactMap(\.self))
    }

    mutating func edit(limits names: [String], of account: String, _ body: (inout Limit) -> Void) {
        for index in (limits ?? []).indices
        where limits![index].account == account && names.contains(limits![index].name) {
            body(&limits![index])
        }
    }

    /// Takes in every reading that is new. An account without one changes
    /// nothing: not knowing ends no limit and frees none.
    mutating func followLimits(_ accounts: [AlertAccount], now: Date) {
        var all = limits ?? []
        for account in accounts {
            for limit in account.reading?.limits ?? [] {
                guard let reading = account.reading else { continue }
                if let index = all.firstIndex(where: { $0.account == account.key && $0.name == limit.name }) {
                    // A clock that was once ahead mustn't hide what comes next.
                    all[index].readAt = min(all[index].readAt, now)
                    all[index].follow(limit, readAt: reading.at, errorPercent: reading.errorPercent)
                } else {
                    all.append(Limit(limit, account: account.key, readAt: reading.at, errorPercent: reading.errorPercent))
                }
            }
            for index in all.indices where all[index].account == account.key {
                // The person emptied it: no news to them.
                if let free = all[index].free, let since = free.seenSince, !free.isDone,
                   account.saved?.used?.covers(since, free.at) == true { all[index].free?.isDone = true }
                // Its hour came while the week was full: it wasn't free then.
                if let at = all[index].free?.at, at <= now, all[index].isBehindFullWeek(all) {
                    all[index].free?.isDone = true
                }
            }
        }
        all.removeAll { now.timeIntervalSince($0.readAt) > Self.forgetsLimitAfter }
        limits = all.isEmpty ? nil : all
    }

    /// Longer than two weeks without a word of it: the limit isn't there any more.
    static let forgetsLimitAfter: TimeInterval = 30 * 86400
}

extension AlertMemory.Limit {
    /// The first look at a limit only takes note: what is true already isn't
    /// told. That it will be free again is.
    init(_ limit: AlertLimit, account: String, readAt: Date, errorPercent: Int) {
        self.init(fresh: limit, account: account, readAt: readAt)
        if !isShort, percent >= errorPercent { low = .init() }
        if let left = resetsAt?.timeIntervalSince(readAt), left <= LimitAlerts.unusedAhead { unused = .init() }
        noteFull(at: LimitAlerts.full(isShort: isShort, errorPercent: errorPercent))
    }

    private init(fresh limit: AlertLimit, account: String, readAt: Date) {
        self.init(
            account: account, name: limit.name, readAt: readAt, percent: limit.percent, resetsAt: limit.resetsAt,
            isShort: limit.isShort, isWholeWeek: limit.isWholeWeek, pool: limit.pool)
    }

    /// While the account's whole week is full, a shorter limit isn't free.
    func isBehindFullWeek(_ all: [Self]) -> Bool {
        guard isShort, let free else { return false }
        return all.contains { week in
            week.account == account && week.isWholeWeek && week.percent >= 100
                && (week.pool == nil || week.pool == pool) && week.resetsAt.map { $0 > free.at } ?? true
        }
    }

    mutating func follow(_ limit: AlertLimit, readAt: Date, errorPercent: Int) {
        // By its own time: a digest repeats a reading many times. It has whole
        // seconds only.
        guard readAt.timeIntervalSince(self.readAt) >= 1 else { return }
        let full = LimitAlerts.full(isShort: limit.isShort, errorPercent: errorPercent)
        let hasMoved = resetsAt != nil && limit.resetsAt != nil && ResetStamp.moved(resetsAt, limit.resetsAt)
        var before = percent
        if isOver(in: limit, readAt: readAt, full: full, hasMoved: hasMoved) {
            begin(limit, readAt: readAt, hasMoved: hasMoved)
            before = 0
        } else if hasMoved {
            // The vendor gave the same window another time.
            resetsAt = limit.resetsAt
            if free?.seenSince == nil { free = nil }
        } else {
            resetsAt = resetsAt ?? limit.resetsAt
        }
        percent = limit.percent
        self.readAt = readAt
        noteFull(at: full)
        if !isShort, low == nil, percent >= errorPercent { low = .init(isWanted: before < errorPercent) }
        noteUnused(projected: limit.projected)
    }

    /// Whether the window it was last read in is over. "Full" in the next one
    /// too can only be true after a whole window; sooner, the time was moved.
    private func isOver(in limit: AlertLimit, readAt: Date, full: Int, hasMoved: Bool) -> Bool {
        let hasDropped = limit.percent < full && ResetCliffs.resetKind(
            from: .init(t: self.readAt, percent: percent, resetsAt: resetsAt),
            to: .init(t: readAt, percent: limit.percent, resetsAt: limit.resetsAt)) != nil
        guard let resetsAt, resetsAt <= readAt else { return hasDropped }
        if hasMoved, let next = limit.resetsAt,
           next.timeIntervalSince(resetsAt) >= 0.9 * (limit.window ?? 0) { return true }
        return hasDropped || (limit.resetsAt == nil && limit.percent < full)
    }

    /// The next window. What is still to be told of the old one stays.
    private mutating func begin(_ limit: AlertLimit, readAt: Date, hasMoved: Bool) {
        let old = self
        self = Self(fresh: limit, account: account, readAt: readAt)
        let isEarly = old.resetsAt.map { $0 > readAt } ?? true
        if old.isOverdue == true || (isEarly && old.free?.isDone == false) {
            free = .init(
                at: readAt, percent: old.free?.percent ?? old.percent, seenSince: old.readAt,
                isEarly: old.isOverdue == true ? nil : true)
        } else if !isEarly {
            free = old.free
        }
        if isEarly, !hasMoved { wasEmptied = true }
        // A week that ended with less left breaks the row.
        unusedWeeks = isEarly || old.percent <= LimitAlerts.unusedPercent ? old.unusedWeeks : nil
    }

    private mutating func noteFull(at full: Int) {
        guard percent >= full else { return }
        guard let resetsAt, resetsAt > readAt else {
            // Around the reset itself a reading can still be of the old window.
            if resetsAt.map({ readAt.timeIntervalSince($0) >= LimitAlerts.believesAfter }) ?? true {
                if free?.seenSince == nil { free = nil }
                isOverdue = true
            }
            return
        }
        isOverdue = nil
        if let free, free.at == resetsAt, free.seenSince == nil {
            self.free?.percent = percent
        } else {
            free = .init(at: resetsAt, percent: percent)
        }
    }

    /// The first two readings of the last day decide, and the last hours don't
    /// count: there is too little time left to use it.
    private mutating func noteUnused(projected: Int?) {
        guard isWholeWeek, unused == nil, wasEmptied != true,
              let left = resetsAt?.timeIntervalSince(readAt),
              left <= LimitAlerts.unusedAhead, left > LimitAlerts.unusedUntil
        else { return }
        if max(percent, projected ?? 0) > LimitAlerts.unusedPercent {
            unused = .init()
        } else if wasUnused == true {
            unused = .init(isWanted: (unusedWeeks ?? 0) < LimitAlerts.unusedWeeks)
        } else {
            wasUnused = true
        }
    }
}
