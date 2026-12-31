import Foundation

/// The rule for an account's limits: each alert once per limit until that limit
/// resets. Pure over the accounts, the memory and the clock; it knows only what
/// the app has read already and asks for nothing.
enum LimitAlerts {
    /// A limit counts as full for "available again".
    static func full(isShort: Bool, errorPercent: Int) -> Int { isShort ? 100 : min(errorPercent, 100) }
    /// A reading this long after the reset time is about what came after it.
    static let believesAfter: TimeInterval = 300
    /// "Available again" is no help any more.
    static let tooLateAfter: TimeInterval = 12 * 3600
    static let unusedAhead: TimeInterval = 24 * 3600
    static let unusedUntil: TimeInterval = 3 * 3600
    /// 40% left.
    static let unusedPercent = 60
    /// After this many weeks in a row it says nothing new.
    static let unusedWeeks = 2
    /// How long an early reset waits for the account's list, which says whether
    /// it was a saved one. The list is asked for once an hour.
    static let waitsForList: TimeInterval = 2 * 3600
    /// "You have a saved reset for it" needs a list no older than this.
    static let trustsList: TimeInterval = 2 * 3600
    /// An announced reset said it first.
    static let quietAfterAnnouncement: TimeInterval = 3600

    static func isOurs(_ id: String) -> Bool { id.hasPrefix(Alert.limitPrefix) }

    struct News: Sendable, Equatable {
        let alert: Alert
        let kind: LimitAlert
        let account: String
        let limits: [String]
    }

    struct Reminder: Sendable, Equatable {
        let planned: PlannedAlert
        let account: String
        let limits: [String]
    }

    /// What is true now, from the newest reading only.
    static func news(
        for accounts: [AlertAccount], told memory: AlertMemory, now: Date, calendar: Calendar, locale: Locale
    ) -> [News] {
        accounts.flatMap { account -> [News] in
            guard !account.isBlocked, let reading = account.reading else { return [] }
            let mine = (memory.limits ?? []).filter { limit in
                limit.account == account.key && reading.limits.contains { $0.name == limit.name }
            }
            let words = LimitWords { ResetWords.moment($0, calendar: calendar, locale: locale) }
            func news(_ kind: LimitAlert, _ limits: [AlertMemory.Limit], title: String, body: String) -> News {
                let names = limits.map(\.name)
                return News(
                    alert: Alert(
                        id: id(kind, names, at: limits[0].resetsAt, account: account.key), title: title,
                        subtitle: account.title, body: body, providerID: account.providerID, account: account.key,
                        limit: names[0]),
                    kind: kind, account: account.key, limits: names)
            }
            let low = mine.filter { $0.low?.isWanted == true && $0.percent >= reading.errorPercent }
            let hour = calendar.component(.hour, from: now)
            let isNight = !(ResetReminders.nightEnds..<ResetReminders.nightStarts).contains(hour)
            let unused = isNight ? [] : mine.filter {
                $0.unused?.isWanted == true && $0.percent <= unusedPercent
                    && $0.resetsAt.map { $0.timeIntervalSince(now) > unusedUntil } ?? false
            }
            return together(low, at: \.resetsAt).map {
                news(.runningLow, $0, title: words.lowTitle($0), body: words.low($0, saved: saved(for: $0, account, reading, now)))
            } + together(unused, at: \.resetsAt).map {
                news(.aboutToReset, $0, title: LimitWords.unusedTitle, body: words.unused($0))
            }
        }
    }

    /// Every "available again" that is still to come, or to be told. From the
    /// memory, whatever the digest says now: a check that failed frees nothing
    /// and ends nothing. One whose time is over is the desk's to judge.
    static func plan(
        for accounts: [AlertAccount], told memory: AlertMemory, now: Date, calendar: Calendar, locale: Locale
    ) -> [Reminder] {
        let all = memory.limits ?? []
        return accounts.flatMap { account -> [Reminder] in
            guard !account.isBlocked else { return [] }
            let open = all.filter { limit in
                guard limit.account == account.key, let free = limit.free, !free.isDone else { return false }
                return !limit.isBehindFullWeek(all) && !waits(free, for: account, now: now)
            }
            let words = LimitWords { ResetWords.moment($0, calendar: calendar, locale: locale) }
            let given = open.filter { $0.free?.seenSince == nil }, seen = open.filter { $0.free?.seenSince != nil }
            return (together(given, at: \.free?.at) + together(seen, at: \.free?.at)).compactMap { limits in
                guard let free = limits[0].free else { return nil }
                let names = limits.map(\.name)
                let isAnnounced = free.seenSince != nil && memory.announcements.contains {
                    $0.account == account.key && abs($0.toldAt.timeIntervalSince(free.at)) < quietAfterAnnouncement
                }
                return Reminder(
                    planned: PlannedAlert(
                        alert: Alert(
                            id: id(.availableAgain, names, at: free.at, account: account.key),
                            title: free.seenSince == nil ? LimitWords.freeTitle : LimitWords.seenFreeTitle,
                            subtitle: account.title, body: words.free(limits), providerID: account.providerID,
                            account: account.key, limit: names[0], isQuiet: isAnnounced),
                        at: free.at),
                    account: account.key, limits: names)
            }
        }
    }

    /// An early reset may be a saved one the person just used, and then there is
    /// nothing to tell them. The account's next list says so.
    private static func waits(_ free: AlertMemory.Free, for account: AlertAccount, now: Date) -> Bool {
        guard free.isEarly == true, account.asksForSaved, now.timeIntervalSince(free.at) < waitsForList,
              let list = HeldReset.list(in: account.saved, at: now)
        else { return false }
        return list.checkedAt.timeIntervalSince(free.at) < -1 && list.held.contains { $0.usable > 0 }
    }

    /// How many saved resets there are for this limit, from the list the app
    /// has; nothing is asked for it. Nil when the list is old, or none fits.
    private static func saved(
        for limits: [AlertMemory.Limit], _ account: AlertAccount, _ reading: AlertReading, _ now: Date
    ) -> Int? {
        guard limits.count == 1, account.asksForSaved, let status = account.saved, status.stateValue == .known,
              let checkedAt = status.checkedAt, abs(now.timeIntervalSince(checkedAt)) < trustsList,
              let limit = reading.limits.first(where: { $0.name == limits[0].name })
        else { return nil }
        let count = status.groups(at: now).filter { group in
            guard group.isUsable(at: now) else { return false }
            return switch SavedReset.Kind(rawValue: group.kind) {
            case .weekly: limit.isWholeWeek
            case .model: limit.model.map { group.name.hasPrefix("\($0) ") } ?? false
            case .session, .unknown, nil: false
            }
        }.reduce(0) { $0 + $1.count }
        return count > 0 ? count : nil
    }

    /// Limits of one account that say the same at the same moment share an
    /// alert.
    private static func together(
        _ limits: [AlertMemory.Limit], at date: (AlertMemory.Limit) -> Date?
    ) -> [[AlertMemory.Limit]] {
        limits.reduce(into: []) { all, limit in
            if let index = all.firstIndex(where: { !ResetStamp.moved(date($0[0]), date(limit)) }) {
                all[index].append(limit)
            } else {
                all.append([limit])
            }
        }
    }

    /// To the nearest minute: the stamps wobble around a full one.
    static func id(_ kind: LimitAlert, _ limits: [String], at date: Date?, account: String) -> String {
        let minute = date.map { String(Int(($0.timeIntervalSince1970 / 60).rounded())) } ?? "-"
        return "\(Alert.limitPrefix)\(account)|\(kind.rawValue)|\(minute)|\(limits.joined(separator: "+"))"
    }
}
