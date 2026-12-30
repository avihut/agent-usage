import Foundation

/// One of an account's limits, as far as alerts are concerned.
public struct AlertLimit: Sendable, Equatable {
    /// `LiveMeter.label`: alerts name a limit as the panel does.
    let name: String
    let percent: Int
    let resetsAt: Date?
    let window: TimeInterval?
    /// `LiveMeter.rank`
    let rank: Int
    /// What the forecast says it will have reached at its reset; nil without
    /// a forecast.
    let projected: Int?
    /// The model a scoped limit covers.
    let model: String?
    /// Which of an account's independent pools it counts; nil for all of it.
    let pool: String?

    public init(
        name: String, percent: Int, resetsAt: Date?, window: TimeInterval?, rank: Int,
        projected: Int? = nil, model: String? = nil, pool: String? = nil
    ) {
        self.name = name
        self.percent = percent
        self.resetsAt = resetsAt
        self.window = window
        self.rank = rank
        self.projected = projected
        self.model = model
        self.pool = pool
    }

    /// The 5-hour kind. A day that the clocks make shorter is still a day.
    var isShort: Bool { window.map { $0 < 20 * 3600 } ?? (rank == 0) }
    var isWholeWeek: Bool { rank == 1 && (window ?? 7 * 86400) >= 6 * 86400 }
}

/// What a check that worked found.
public struct AlertReading: Sendable, Equatable {
    let at: Date
    /// The person's Error percentage.
    let errorPercent: Int
    let limits: [AlertLimit]

    public init(at: Date, errorPercent: Int, limits: [AlertLimit]) {
        self.at = at
        self.errorPercent = errorPercent
        self.limits = limits
    }

    /// Nil for a check that failed and for a reading that is old: neither says
    /// what is true now. A limit without a percentage says nothing either.
    public init?(_ digest: LiveState, errorPercent: Int) {
        let engine = digest.engine
        guard engine.error == nil, engine.asOf == nil, !engine.stale, let fetchedAt = engine.fetchedAt
        else { return nil }
        self.init(
            at: fetchedAt, errorPercent: errorPercent,
            limits: digest.meters.compactMap { meter in
                meter.percent.map {
                    AlertLimit(
                        name: meter.label, percent: $0, resetsAt: meter.resetsAt, window: meter.limitWindow,
                        rank: meter.rank, projected: meter.forecast?.projectedAtReset, model: meter.scopedModelName,
                        pool: meter.modelScope?.joined(separator: " "))
                }
            })
    }
}

extension LiveState {
    /// The account can't be used at all (`UsageError.blocksAccount`), so none
    /// of its limits will be free at its reset.
    public var isAccountBlocked: Bool {
        engine.error.map { LiveStateBuilder.usageError(code: $0.code, httpStatus: $0.httpStatus).blocksAccount } ?? false
    }
}
