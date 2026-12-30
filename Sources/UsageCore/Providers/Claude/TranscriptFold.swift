import Foundation

/// Reading one transcript: what a line may hold, and what a file's lines add
/// up to. The scan over all files is in `TranscriptActivity.swift`.
extension TranscriptScanner {
    private struct Line: Decodable {
        let type: String?
        let timestamp: String?
        let requestId: String?
        let uuid: String?
        let parentUuid: String?
        let isSidechain: Bool?
        let isMeta: Bool?
        let isCompactSummary: Bool?
        let entrypoint: String?
        let cwd: String?
        let gitBranch: String?
        let version: String?
        let aiTitle: String?
        let summary: String?
        let promptSource: String?
        let message: Message?

        struct Message: Decodable {
            let id: String?
            let model: String?
            let usage: Usage?
            let content: BlockList?
        }

        struct Block: Decodable {
            let type: String?
            let id: String?
        }

        /// `message.content` is a plain string on user lines and an array of
        /// blocks on assistant lines. A synthesized `[Block]?` would throw
        /// typeMismatch on the string form — and the parse loop's `try?`
        /// would silently drop the WHOLE line, losing every command record,
        /// compaction marker, and typed prompt. This type absorbs the
        /// mismatch itself, one decode pass, no per-line second decode.
        struct BlockList: Decodable {
            let blocks: [Block]

            init(from decoder: Decoder) throws {
                guard var container = try? decoder.unkeyedContainer() else {
                    blocks = []
                    return
                }
                var collected: [Block] = []
                while !container.isAtEnd {
                    if let block = try? container.decode(Block.self) {
                        collected.append(block)
                    } else {
                        // Non-object item; consume it so the loop advances.
                        _ = try? container.decode(Ignored.self)
                    }
                }
                blocks = collected
            }

            private struct Ignored: Decodable {}
        }

        struct Usage: Decodable {
            let inputTokens: Int?
            let outputTokens: Int?
            let cacheCreationInputTokens: Int?
            let cacheReadInputTokens: Int?
            let cacheCreation: CacheCreation?
            /// Sub-calls the harness made while serving this turn. Their
            /// tokens are ADDITIVE to the enclosing `usage` block, never a
            /// restatement of it — see `advisorTallies`.
            let iterations: [Iteration]?

            struct CacheCreation: Decodable {
                let ephemeral1h: Int?

                private enum CodingKeys: String, CodingKey {
                    case ephemeral1h = "ephemeral_1h_input_tokens"
                }
            }

            /// One entry of `usage.iterations`. `type` distinguishes the
            /// turn's own restatement ("message") from a genuinely separate
            /// billable call ("advisor_message"), which carries its own model.
            struct Iteration: Decodable {
                let type: String?
                let model: String?
                let inputTokens: Int?
                let outputTokens: Int?
                let cacheCreationInputTokens: Int?
                let cacheReadInputTokens: Int?
                let cacheCreation: CacheCreation?

                private enum CodingKeys: String, CodingKey {
                    case type
                    case model
                    case inputTokens = "input_tokens"
                    case outputTokens = "output_tokens"
                    case cacheCreationInputTokens = "cache_creation_input_tokens"
                    case cacheReadInputTokens = "cache_read_input_tokens"
                    case cacheCreation = "cache_creation"
                }

                var tally: TokenTally {
                    TokenTally(
                        input: inputTokens ?? 0,
                        output: outputTokens ?? 0,
                        cacheCreation: cacheCreationInputTokens ?? 0,
                        cacheRead: cacheReadInputTokens ?? 0,
                        cacheCreation1h: cacheCreation?.ephemeral1h ?? 0)
                }
            }

            private enum CodingKeys: String, CodingKey {
                case inputTokens = "input_tokens"
                case outputTokens = "output_tokens"
                case cacheCreationInputTokens = "cache_creation_input_tokens"
                case cacheReadInputTokens = "cache_read_input_tokens"
                case cacheCreation = "cache_creation"
                case iterations
            }

            var tally: TokenTally {
                TokenTally(
                    input: inputTokens ?? 0,
                    output: outputTokens ?? 0,
                    cacheCreation: cacheCreationInputTokens ?? 0,
                    cacheRead: cacheReadInputTokens ?? 0,
                    cacheCreation1h: cacheCreation?.ephemeral1h ?? 0)
            }

            /// The separately-billed sub-calls, in file order, each with the
            /// model that served it. Only `advisor_message` qualifies: a
            /// "message" iteration restates the turn's own usage and counting
            /// it would double the turn.
            var advisorTallies: [(model: String, tally: TokenTally)] {
                (iterations ?? []).compactMap { iteration in
                    guard iteration.type == "advisor_message",
                          let model = iteration.model, !model.isEmpty
                    else { return nil }
                    return (model, iteration.tally)
                }
            }
        }
    }

    /// Second decode pass, run ONLY on non-sidechain, non-meta user lines:
    /// pulls the prompt text without materializing tool_result payloads on
    /// the assistant-dominated hot path.
    private struct UserLine: Decodable {
        let message: UserMessage?

        struct UserMessage: Decodable {
            let content: TextContent?
        }

        struct TextContent: Decodable {
            /// The string itself, or the first text-typed item of an array.
            let text: String?
            let hasToolResult: Bool

            init(from decoder: Decoder) throws {
                if let single = try? decoder.singleValueContainer(),
                   let string = try? single.decode(String.self) {
                    text = string
                    hasToolResult = false
                    return
                }
                guard var container = try? decoder.unkeyedContainer() else {
                    text = nil
                    hasToolResult = false
                    return
                }
                var firstText: String?
                var sawToolResult = false
                while !container.isAtEnd {
                    if let item = try? container.decode(Item.self) {
                        if item.type == "text", firstText == nil { firstText = item.text }
                        if item.type == "tool_result" { sawToolResult = true }
                    } else {
                        _ = try? container.decode(Ignored.self)
                    }
                }
                text = firstText
                hasToolResult = sawToolResult
            }

            struct Item: Decodable {
                let type: String?
                let text: String?
            }

            private struct Ignored: Decodable {}
        }
    }

    // MARK: - Per-file parse

    struct FileParse {
        var days: [String: DayCount] = [:]
        var slots: [TokenSlot] = []
        var session: SessionFileSummary?
        var rows: [SessionEvent] = []
        var truncated = false
        /// Every call the file holds, whether or not it was aggregated —
        /// the exclusion set narrows the tallies, never this list.
        var calls: [CallKey] = []
    }

    /// One API call as a file will count it, held open until the file ends.
    /// Claude Code writes a streamed call as SEVERAL lines sharing one request
    /// id, each restating the usage known so far — `output_tokens` climbing
    /// 4, 4, 4, 4, 739 across the group — so the record to keep is the
    /// largest, never the first one seen.
    private struct PendingCall {
        var t: Date
        var model: String
        var tally: TokenTally
        var sidechain: Bool
        var rowIndex: Int?
        var toolUses: Int
    }

    /// Does this record outrank the one already held for its call? Sidechain
    /// rank is decided before size: one call is echoed verbatim into every
    /// subagent transcript forked from it, and the parent's copy is the
    /// billable one even when an echo happens to carry more.
    private static func outranks(
        tally: TokenTally, sidechain: Bool, existing: PendingCall
    ) -> Bool {
        if sidechain != existing.sidechain { return existing.sidechain }
        return tally.total > existing.tally.total
    }

    /// A user prompt as first seen in the stream — countable only once the
    /// whole file's parent links are known (see `survivingPromptIndexes`).
    private struct PromptCandidate {
        let uuid: String?
        let parentUuid: String?
        let t: Date
        let preview: String
        let rowIndex: Int?
    }

    /// April-era transcripts hold duplicate sibling user records — same
    /// `parentUuid`, distinct `uuid`s: dead message-tree branches left by
    /// retries and edits. A sibling prompt with no descendants produced
    /// nothing and doesn't count. The LAST member of a group always counts
    /// (a just-submitted prompt at EOF legitimately has no reply yet), and
    /// prompts without tree ids can't be proven dead, so they count too.
    /// Dead branches' assistant calls are untouched: those tokens were
    /// billed, and cost must stay honest.
    private static func survivingPromptIndexes(
        candidates: [PromptCandidate], parents: Set<UInt64>
    ) -> Set<Int> {
        var groupCounts: [String: Int] = [:]
        var lastOfGroup: [String: Int] = [:]
        for (index, candidate) in candidates.enumerated() {
            guard let parent = candidate.parentUuid else { continue }
            groupCounts[parent, default: 0] += 1
            lastOfGroup[parent] = index
        }
        var survivors = Set<Int>()
        for (index, candidate) in candidates.enumerated() {
            guard let parent = candidate.parentUuid,
                  groupCounts[parent, default: 0] > 1,
                  lastOfGroup[parent] != index,
                  let uuid = candidate.uuid
            else {
                survivors.insert(index)
                continue
            }
            if parents.contains(stableHash(uuid)) { survivors.insert(index) }
        }
        return survivors
    }

    /// One transcript, read whole: a fold that starts with nothing. Nil when
    /// the file can't be read (that is not an empty transcript) or, while rows
    /// are collected, when the task was cancelled.
    ///
    /// `excluding` as in `TranscriptFold.finish`.
    func parseFile(
        _ url: URL, collectRows: Bool, excluding: Set<UInt64> = []
    ) -> FileParse? {
        var file = LiveFile(empty: TranscriptFold(collectRows: collectRows))
        guard file.update(
            from: url, maxLineBytes: Self.maxLineBytes, stopsWhenCancelled: collectRows)
        else { return nil }
        return file.current.finish(excluding: excluding, days: dayFormatter)
    }

    /// No line of a transcript is too long to count.
    static let maxLineBytes = Int.max

    /// What a transcript's lines add up to so far. Rules run in a deliberate
    /// order: the metadata/title/prompt rules must see every line BEFORE the
    /// usage keep-rule — `ai-title` records have no timestamp and user records
    /// no usage, so the guard that filters tally lines would eat them first.
    ///
    /// Only what no later line can change is settled in `feed`. The rest —
    /// which record of a call wins, which prompts live, every total — waits
    /// for `finish`, which changes nothing here: the file may grow, and the
    /// fold goes on. A new field that later lines can still change belongs in
    /// `finish` too.
    struct TranscriptFold: LineFold {
        private let collectRows: Bool
        private var rows: [SessionEvent] = []
        private var truncated = false
        private var meta = SessionFileSummary()
        private var aiTitle: String?
        private var legacyTitle: String?
        /// Hashed (`stableHash`), like the parent links: only counted and
        /// looked up, and an eighth of the memory of their text.
        private var toolUseIDs = Set<UInt64>()
        private var parentUuids = Set<UInt64>()
        private var promptCandidates: [PromptCandidate] = []
        /// Winners by dedup key. `unkeyed` holds the records that carry no id
        /// to collapse on — they can't be duplicates of anything, and must
        /// never share a synthetic key, which would collapse them against each
        /// other.
        private var pending: [String: PendingCall] = [:]
        private var unkeyed: [PendingCall] = []

        init(collectRows: Bool = false) { self.collectRows = collectRows }

        /// Measured on a made-up session: about 250 bytes a call, 14 a hash.
        var weight: Int {
            pending.count * 250 + unkeyed.count * 100 + promptCandidates.count * 400
                + (toolUseIDs.count + parentUuids.count) * 14
        }

        mutating func feed(_ raw: Data, decoder: JSONDecoder) {
            guard let line = try? decoder.decode(Line.self, from: raw) else {
                return
            }

            // Every line's parent link feeds the descendant test that
            // resolves sibling prompt groups in `finish`.
            if let parent = line.parentUuid { parentUuids.insert(TranscriptScanner.stableHash(parent)) }

            // Identity scalars: first non-nil sticks (cwd verifiably varies
            // mid-session; first-seen is the session's stable identity).
            if meta.cwd == nil { meta.cwd = line.cwd }
            if meta.gitBranch == nil { meta.gitBranch = line.gitBranch }
            if meta.entrypoint == nil { meta.entrypoint = line.entrypoint }
            // The highest one, though: a session resumed after an update is
            // written by both, and what runs here now is asked of it
            // (`ClaudeSavedResets.agentVersion`).
            if meta.version == nil {
                meta.version = line.version
            } else if line.version != meta.version,
                      let seen = line.version.flatMap(ClaudeCodeVersion.init),
                      let kept = meta.version.flatMap(ClaudeCodeVersion.init), seen > kept {
                meta.version = seen.text
            }

            // Titles: the file's LAST non-blank ai-title represents the
            // session (they repeat and change mid-file). `summary` records
            // are a legacy shape kept defensively.
            if line.type == "ai-title" {
                if let title = TranscriptScanner.nonBlank(line.aiTitle) { aiTitle = title }
                return
            }
            if line.type == "summary" {
                if let title = TranscriptScanner.nonBlank(line.summary) { legacyTitle = title }
                return
            }
            // Queue operations duplicate their content as a real user record
            // on dequeue — counting both would double prompts.
            if line.type == "queue-operation" { return }

            let date = line.timestamp.flatMap { FlexibleISO8601.date(from: $0) }

            // Tool calls: streamed lines of one API call each carry DISTINCT
            // tool_use blocks while sharing usage — so this must see every
            // assistant line, not just dedup winners, and must not require a
            // timestamp or usage.
            var lineToolUses = 0
            if line.type == "assistant", let blocks = line.message?.content?.blocks {
                for block in blocks where block.type == "tool_use" {
                    lineToolUses += 1
                    if let blockID = block.id { toolUseIDs.insert(TranscriptScanner.stableHash(blockID)) }
                }
            }

            // Prompts, commands, compactions — non-sidechain user lines only.
            if line.type == "user", line.isSidechain != true, line.isMeta != true {
                if line.isCompactSummary == true {
                    meta.compactions += 1
                    if let date {
                        meta.touch(date)
                        _ = appendRow(date, .compaction)
                    }
                } else if let date,
                          let user = try? decoder.decode(UserLine.self, from: raw),
                          let content = user.message?.content,
                          !content.hasToolResult,
                          let text = content.text, !text.isEmpty {
                    if TranscriptScanner.isSkippableUserText(text) || line.promptSource == "system" {
                        // Command output, caveats, task notifications — noise.
                    } else if let command = PromptPreview.commandName(text) {
                        _ = appendRow(date, .command(name: command))
                    } else if let preview = PromptPreview.scrub(text) {
                        // Buffered, not counted: whether this prompt is real
                        // or a retry's dead sibling is only decidable once
                        // every parent link has been seen.
                        promptCandidates.append(PromptCandidate(
                            uuid: line.uuid, parentUuid: line.parentUuid,
                            t: date, preview: preview,
                            rowIndex: appendRow(date, .prompt(preview: preview))))
                    }
                }
            }

            // Only timestamped lines carrying usage can move tallies; whether
            // a record actually moved any is `record`'s own guard, so a turn
            // whose own usage is empty still surrenders its sub-calls.
            guard let usage = line.message?.usage, let date else { return }
            let dedupKey = line.requestId ?? line.message?.id
            let sidechain = line.isSidechain == true
            record(
                key: dedupKey, t: date, model: line.message?.model ?? "unknown",
                tally: usage.tally, sidechain: sidechain, toolUses: lineToolUses)
            // An advisor sub-call is a separate call to a separate model,
            // billed on top of the line's own usage. It takes the line's
            // dedup key suffixed by position, so the sibling lines that each
            // restate the whole iterations array collapse onto one record.
            for (index, advisor) in usage.advisorTallies.enumerated() {
                record(
                    key: dedupKey.map { "\($0):advisor:\(index)" }, t: date,
                    model: advisor.model, tally: advisor.tally, sidechain: sidechain,
                    toolUses: 0)
            }
        }

        private mutating func appendRow(_ t: Date, _ kind: SessionEvent.Kind) -> Int? {
            guard collectRows else { return nil }
            guard rows.count < TranscriptScanner.detailRowCap else {
                truncated = true
                return nil
            }
            let index = rows.count
            rows.append(SessionEvent(id: index, t: t, kind: kind))
            return index
        }

        /// Files the record under its call, keeping the ranking record. The
        /// row is created once, at the call's FIRST line so the detail
        /// timeline keeps file order, and restated in place as later lines
        /// raise the tally or add tool_use blocks.
        private mutating func record(
            key: String?, t: Date, model: String, tally: TokenTally, sidechain: Bool,
            toolUses: Int
        ) {
            guard tally.total > 0 else { return }
            let fresh = PendingCall(
                t: t, model: model, tally: tally, sidechain: sidechain,
                rowIndex: nil, toolUses: toolUses)
            guard let key else {
                var call = fresh
                call.rowIndex = appendRow(
                    t, .apiCall(model: model, tally: tally, toolUses: toolUses))
                unkeyed.append(call)
                return
            }
            guard var existing = pending[key] else {
                var call = fresh
                call.rowIndex = appendRow(
                    t, .apiCall(model: model, tally: tally, toolUses: toolUses))
                pending[key] = call
                return
            }
            // Distinct tool_use blocks ride distinct streamed lines of one
            // call, so they accumulate across the group — winner or not.
            existing.toolUses += toolUses
            if TranscriptScanner.outranks(tally: tally, sidechain: sidechain, existing: existing) {
                existing.t = t
                existing.model = model
                existing.tally = tally
                existing.sidechain = sidechain
            }
            pending[key] = existing
            if let index = existing.rowIndex {
                rows[index] = SessionEvent(
                    id: index, t: rows[index].t,
                    kind: .apiCall(
                        model: existing.model, tally: existing.tally,
                        toolUses: existing.toolUses))
            }
        }

        /// The file's numbers as it stands. `excluding` names calls another file
        /// owns — one call is echoed verbatim into every subagent transcript
        /// forked from it, and into a resumed session's copy of its history, so
        /// the same request id can legitimately appear in several files.
        /// Excluded calls are dropped from every tally and row but still listed
        /// in `calls`, which is what keeps ownership recomputable without
        /// reading anything again.
        func finish(excluding: Set<UInt64>, days formatter: DateFormatter) -> FileParse {
            var result = FileParse(rows: rows, truncated: truncated)
            var meta = meta
            var days: [String: DayCount] = [:]
            var slots: [SlotKey: TokenTally] = [:]
            var activeMinutes = Set<Date>()

            func aggregate(_ call: PendingCall) {
                let key = formatter.string(from: call.t)
                var count = days[key] ?? DayCount(tokens: 0, messages: 0)
                count.tokens += call.tally.total
                count.messages += 1
                var modelTally = count.models[call.model] ?? TokenTally()
                modelTally.add(call.tally)
                count.models[call.model] = modelTally
                days[key] = count

                let minute = Date(
                    timeIntervalSince1970: (call.t.timeIntervalSince1970 / 60).rounded(.down) * 60)
                let slotKey = SlotKey(t: minute, model: call.model)
                var tally = slots[slotKey] ?? TokenTally()
                tally.add(call.tally)
                slots[slotKey] = tally

                meta.touch(call.t)
                activeMinutes.insert(minute)
            }

            // Deterministic order so the encoded call list is byte-stable across
            // runs — the cache compares it, and an unstable order would look like
            // a change on every scan.
            var disownedRows = Set<Int>()
            for key in pending.keys.sorted() {
                guard let call = pending[key] else { continue }
                let hash = TranscriptScanner.stableHash(key)
                result.calls.append(CallKey(
                    hash: hash, tokens: call.tally.total, sidechain: call.sidechain))
                guard !excluding.contains(hash) else {
                    if let index = call.rowIndex { disownedRows.insert(index) }
                    continue
                }
                aggregate(call)
            }
            // A call with no id to collapse on can't be another file's copy.
            for call in unkeyed { aggregate(call) }

            // Prompt candidates resolve now that every parent link is known:
            // dead retry siblings drop from counts, the first prompt, start/end
            // reach, and (when collecting) the rows themselves.
            let survivorIndexes = TranscriptScanner.survivingPromptIndexes(
                candidates: promptCandidates, parents: parentUuids)
            let survivors = survivorIndexes.sorted().map { promptCandidates[$0] }
            meta.prompts = survivors.count
            meta.firstPrompt = survivors.first?.preview
            for candidate in survivors { meta.touch(candidate.t) }
            if collectRows {
                // Dead retry siblings and calls another file owns leave the same
                // way: one rebuild, so row.id == its index stays true.
                var deadRows = disownedRows
                if survivors.count < promptCandidates.count {
                    deadRows.formUnion(promptCandidates.enumerated()
                        .filter { !survivorIndexes.contains($0.offset) }
                        .compactMap { $0.element.rowIndex })
                }
                if !deadRows.isEmpty {
                    var kept: [SessionEvent] = []
                    kept.reserveCapacity(result.rows.count - deadRows.count)
                    for row in result.rows where !deadRows.contains(row.id) {
                        kept.append(SessionEvent(id: kept.count, t: row.t, kind: row.kind))
                    }
                    result.rows = kept
                }
            }

            meta.title = aiTitle ?? legacyTitle
            meta.toolCalls = toolUseIDs.count
            meta.stretches = TranscriptScanner.stitchedStretches(minutes: activeMinutes)

            result.days = days
            result.slots = slots
                .map { TokenSlot(t: $0.key.t, model: $0.key.model, tally: $0.value) }
                .sorted { ($0.t, $0.model) < ($1.t, $1.model) }
            result.session = meta.isEmpty ? nil : meta
            return result
        }
    }

    /// Active minutes → chronological 60s runs → grace-stitched stretches.
    /// The sort is load-bearing: `ActivityGrace.stitch` requires
    /// chronological non-overlapping input and merges garbage silently
    /// otherwise.
    private static func stitchedStretches(minutes: Set<Date>) -> [DateInterval] {
        guard !minutes.isEmpty else { return [] }
        let runs = minutes.sorted().map { DateInterval(start: $0, duration: 60) }
        return ActivityGrace.stitch(runs, grace: ActivityGrace.defaultSeconds)
    }

    private static func nonBlank(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Local-command output, caveat wrappers, and background-task
    /// notifications read as user records but aren't the user speaking.
    private static func isSkippableUserText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("<local-command-stdout>")
            || trimmed.hasPrefix("<local-command-caveat>")
            || trimmed.hasPrefix("Caveat:")
            || trimmed.hasPrefix("[SYSTEM NOTIFICATION")
            || trimmed.contains("<task-notification>")
    }
}
