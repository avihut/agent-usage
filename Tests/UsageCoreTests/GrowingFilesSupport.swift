import Foundation
import Testing
@testable import UsageCore

/// A folder of files that agents write while they are being scanned, and two
/// scanners over it that differ in one thing: one has an engine's memory of
/// the growing files, one reads every changed file whole. Each has its own
/// cache, so both go through the same history.
final class GrowingTree {
    let base: URL
    let root: URL
    /// Past every made-up timestamp, inside the timeline's 56 days. Files
    /// written now are younger than that, so they count as growing.
    static let now = FlexibleISO8601.date(from: "2026-10-20T00:00:00.000Z")!
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Kolkata")!
        return calendar
    }()

    init() throws {
        base = FileManager.default.temporaryDirectory.appending(path: "growing-\(UUID().uuidString)")
        root = base.appending(path: "tree")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: base) }

    func url(_ name: String) -> URL { root.appending(path: name) }

    /// Puts a new file there, with an inode of its own.
    func create(_ name: String, _ data: Data) throws {
        try? FileManager.default.removeItem(at: url(name))
        try FileManager.default.createDirectory(
            at: url(name).deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url(name))
    }

    func append(_ name: String, _ data: Data) throws {
        let handle = try FileHandle(forWritingTo: url(name))
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        try handle.close()
    }

    /// Other bytes in the same file: the inode stays.
    func rewrite(_ name: String, _ data: Data) throws {
        let handle = try FileHandle(forWritingTo: url(name))
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: data)
        try handle.close()
    }

    func remove(_ name: String) throws { try FileManager.default.removeItem(at: url(name)) }

    func inode(_ name: String) throws -> Int {
        try #require(FileManager.default.attributesOfItem(atPath: url(name).path)[.systemFileNumber] as? Int)
    }

    /// Everything a scanner saved, decoded: an encoder promises no key order.
    func saved(_ cache: String) -> NSDictionary {
        var all: [String: Any] = [:]
        for name in ["activity-cache.json", "token-history.json"] {
            guard let data = try? Data(contentsOf: base.appending(path: "\(cache)/\(name)")),
                  let object = try? JSONSerialization.jsonObject(with: data) else { continue }
            all[name] = object
        }
        return all as NSDictionary
    }

    var freshCaches = 0

    /// What reading this many new bytes costs: every read after the first
    /// takes the 4 KB before it along, and the last one finds the end.
    static func cost(_ bytes: Int, after old: Int = 0) -> Int {
        let chunks = (bytes + (1 << 20) - 1) >> 20
        return bytes + LineReader.tailBytes * (chunks + (old > 0 ? 1 : 0))
    }
}

extension TranscriptScan {
    /// Sessions that end at the same instant come in no fixed order, from one
    /// whole scan to the next too: here by id.
    var tiesByID: TranscriptScan {
        TranscriptScan(
            daily: daily, timeline: timeline,
            sessions: sessions.sorted { ($1.end, $0.id) < ($0.end, $1.id) })
    }
}

/// Claude transcripts in such a tree.
struct GrowingTranscripts {
    typealias Memory = LiveFiles<TranscriptScanner.TranscriptFold>
    let tree: GrowingTree
    let memory: Memory
    private let counted: Box<Int>

    init(
        tree: GrowingTree? = nil, budget: Int = Memory.defaultBudget,
        read: @escaping LiveFile<TranscriptScanner.TranscriptFold>.Read
            = LineReader.plainRead
    ) throws {
        self.tree = try tree ?? GrowingTree()
        let counted = Box(0)
        self.counted = counted
        memory = Memory(budget: budget) { handle, offset, count in
            let data = try read(handle, offset, count)
            counted.mutate { $0 += data?.count ?? 0 }
            return data
        }
    }

    private func scanner(_ cache: String) -> TranscriptScanner {
        TranscriptScanner(
            root: tree.root, cacheDirectory: tree.base.appending(path: cache),
            calendar: GrowingTree.calendar)
    }

    /// Scans with and without the memory; both must say and save the same.
    /// `onlyGrew`: so must a scan that starts with nothing at all.
    @discardableResult
    func check(
        onlyGrew: Bool = false, now: Date = GrowingTree.now, _ note: String = "",
        at location: SourceLocation = #_sourceLocation
    ) -> TranscriptScan {
        let with = scanner("with").scan(now: now, live: memory).tiesByID
        let without = scanner("without").scan(now: now).tiesByID
        #expect(with == without, "scan \(note)", sourceLocation: location)
        #expect(tree.saved("with") == tree.saved("without"), "saved \(note)", sourceLocation: location)
        if onlyGrew {
            tree.freshCaches += 1
            let cache = "fresh-\(tree.freshCaches)"
            #expect(with == scanner(cache).scan(now: now).tiesByID, "fresh \(note)", sourceLocation: location)
            #expect(tree.saved("with") == tree.saved(cache), "fresh saved \(note)", sourceLocation: location)
            try? FileManager.default.removeItem(at: tree.base.appending(path: cache))
        }
        return with
    }

    /// What the scans with the memory read from the disk meanwhile.
    func bytesRead(_ body: () throws -> Void) rethrows -> Int {
        let before = counted.value
        try body()
        return counted.value - before
    }
}

/// Lines as an agent writes them, all made up.
enum MadeUp {
    static func stamp(_ seconds: Int) -> String {
        Date(timeIntervalSince1970: 1_791_000_000 + Double(seconds))
            .formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    static func data(_ lines: [String]) -> Data { Data(lines.map { $0 + "\n" }.joined().utf8) }

    static func call(
        _ request: String?, at seconds: Int, output: Int, model: String = "claude-opus-5",
        tools: [String] = [], parent: String? = nil, sidechain: Bool = false, advisor: Int? = nil,
        version: String = "2.1.0"
    ) -> String {
        let blocks = tools.map { #"{"type":"tool_use","id":"\#($0)"}"# }.joined(separator: ",")
        let iterations = advisor.map {
            #","iterations":[{"type":"message","output_tokens":\#(output)},"#
                + #"{"type":"advisor_message","model":"claude-haiku-4-5","input_tokens":\#($0),"output_tokens":3}]"#
        } ?? ""
        return #"{"type":"assistant","timestamp":"\#(stamp(seconds))","uuid":"\#(UUID().uuidString)""#
            + (request.map { #","requestId":"\#($0)""# } ?? "")
            + (parent.map { #","parentUuid":"\#($0)""# } ?? "")
            + #","isSidechain":\#(sidechain),"cwd":"/work/demo","gitBranch":"main","version":"\#(version)""#
            + #","message":{"model":"\#(model)","content":[\#(blocks)],"usage":{"input_tokens":11,"#
            + #""output_tokens":\#(output),"cache_read_input_tokens":700\#(iterations)}}}"#
    }

    static func prompt(
        _ text: String, at seconds: Int, uuid: String = UUID().uuidString, parent: String? = nil
    ) -> String {
        #"{"type":"user","timestamp":"\#(stamp(seconds))","uuid":"\#(uuid)""#
            + (parent.map { #","parentUuid":"\#($0)""# } ?? "")
            + #","entrypoint":"cli","message":{"role":"user","content":"\#(text)"}}"#
    }

    static func title(_ text: String) -> String { #"{"type":"ai-title","aiTitle":"\#(text)"}"# }

    static func compaction(at seconds: Int) -> String {
        #"{"type":"user","isCompactSummary":true,"timestamp":"\#(stamp(seconds))","message":{"content":"…"}}"#
    }

    /// A session with everything the parser looks at, the same for one seed.
    static func session(calls: Int, seed: UInt64, name: String = "req") -> [String] {
        var state = seed
        func roll(_ upTo: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(upTo))
        }
        var lines = [#"{"type":"summary","summary":"An older title"}"#]
        var time = roll(5000)
        var parent = "root"
        for index in 0..<calls {
            time += roll(900)
            if roll(4) == 0 {
                // A retry leaves a dead sibling; which one lives is only
                // known from links that come later.
                let ids = (0...roll(3)).map { "p\(seed)-\(index)-\($0)" }
                for id in ids {
                    lines.append(prompt("Frage \(index) 🌱 \(id)", at: time, uuid: id, parent: parent))
                }
                parent = ids[roll(ids.count)]
            }
            let final = 5 + roll(4000)
            // Now and then a line of an earlier call comes late.
            let request = roll(9) == 0 && index > 3 ? "\(name)-\(index - 1 - roll(3))" : "\(name)-\(index)"
            for step in 0...roll(4) {
                lines.append(call(
                    roll(25) == 0 ? nil : request, at: time + step, output: step == 0 ? 4 : final,
                    model: roll(5) == 0 ? "claude-sonnet-5" : "claude-opus-5",
                    tools: roll(2) == 0 ? ["tool-\(index)-\(step)"] : [], parent: parent,
                    advisor: roll(12) == 0 ? 40 + roll(50) : nil, version: "2.1.\(index / 5)"))
            }
            switch roll(14) {
            case 0: lines.append(title("Title \(index) ✳︎"))
            case 1: lines.append(compaction(at: time + 9))
            case 2: lines.append("")
            case 3: lines.append("{ not a line")
            case 4: lines.append(prompt("<command-name>/clear</command-name>", at: time))
            default: break
            }
        }
        return lines
    }

    /// A Codex rollout with calls, restated usage, prompts and model changes.
    static func rollout(calls: Int, seed: UInt64) -> [String] {
        var state = seed
        func roll(_ upTo: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(upTo))
        }
        func event(_ time: Int, _ payload: String) -> String {
            #"{"timestamp":"\#(stamp(time))","type":"event_msg","payload":\#(payload)}"#
        }
        var lines = [#"{"type":"session_meta","payload":{"cwd":"/work/demo","cli_version":"0.170.0"}}"#]
        var time = roll(5000), input = 0, output = 0
        for index in 0..<calls {
            time += roll(700)
            if roll(5) == 0 {
                lines.append(#"{"type":"turn_context","payload":{"model":"gpt-5.\#(roll(3))"}}"#)
            }
            if roll(4) == 0 {
                lines.append(event(time, #"{"type":"user_message","message":"Frage \#(index) 🌱"}"#))
            }
            let more = (100 + roll(900), 1 + roll(90))
            input += more.0
            output += more.1
            let usage = event(time, #"{"type":"token_count","info":{"last_token_usage":{"input_tokens":\#(more.0),"#
                + #""cached_input_tokens":\#(more.0 / 2),"output_tokens":\#(more.1)},"total_token_usage":"#
                + #"{"input_tokens":\#(input),"output_tokens":\#(output)}}}"#)
            lines.append(usage)
            // The same usage again with no call behind it.
            if roll(3) == 0 { lines.append(usage) }
        }
        return lines
    }
}
