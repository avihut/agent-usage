import Foundation

/// Every word of an alert about a limit. It names the limit as the panel does,
/// says what was read and when it resets, and forecasts nothing.
struct LimitWords {
    let moment: (Date) -> String

    static let freeTitle = "Limit should be available again"
    static let seenFreeTitle = "Limit available again"
    static let unusedTitle = "Limit about to reset unused"

    func lowTitle(_ limits: [AlertMemory.Limit]) -> String {
        limits.allSatisfy { $0.percent >= 100 } ? "Limit full" : "Limit running low"
    }

    /// "Weekly · all models: 90% used. It resets on Friday, Jan 15 at 09:00."
    func low(_ limits: [AlertMemory.Limit], saved: Int?) -> String {
        let has = saved.map { "You have \($0 == 1 ? "a saved reset" : "\($0) saved resets") for it." }
        return sentences(limits.map { "\($0.name): \($0.percent)% used." } + [resets(limits), has])
    }

    func unused(_ limits: [AlertMemory.Limit]) -> String {
        sentences(limits.map { "\($0.name): \(100 - $0.percent)% is left." } + [resets(limits)])
    }

    /// "Session (5h) was full. Its reset time was Thursday, Jan 14 at 14:05."
    func free(_ limits: [AlertMemory.Limit]) -> String {
        let was = limits.map { limit in
            let percent = limit.free?.percent ?? limit.percent
            return "\(limit.name) was \(percent >= 100 ? "full" : "\(percent)% used")"
        }.joined(separator: " and ") + "."
        let isOne = limits.count == 1
        guard let free = limits[0].free else { return was }
        let end = free.seenSince == nil
            ? "\(isOne ? "Its" : "Their") reset time was \(moment(free.at))."
            : "\(isOne ? "It has" : "They have") reset\(free.isEarly == true ? " early" : "")."
        return sentences([was, end])
    }

    private func resets(_ limits: [AlertMemory.Limit]) -> String? {
        limits[0].resetsAt.map { "\(limits.count == 1 ? "It resets" : "They reset") on \(moment($0))." }
    }

    private func sentences(_ parts: [String?]) -> String { parts.compactMap(\.self).joined(separator: " ") }
}
