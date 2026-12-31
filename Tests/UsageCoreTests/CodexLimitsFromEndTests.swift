import Foundation
import Synchronization
import Testing

@testable import UsageCore

/// The last hit of a file, sought from its end: always what reading it whole
/// and keeping the last hit gives.
@Suite("The last line that says something")
struct LastLineTests {
    /// A line that says something is "hit" and a number, whatever follows.
    private static func match(_ line: Data) -> String? {
        let text = String(decoding: line, as: UTF8.self)
        return text.hasPrefix("hit") ? text : nil
    }

    private static func whole(_ data: Data, maxLineBytes: Int) -> String? {
        var last: String?
        for line in LineReader(data: data, compressed: false, maxLineBytes: maxLineBytes) {
            last = match(line) ?? last
        }
        return last
    }

    private static func says(_ outcome: LastLine<String>.Outcome) -> String? {
        switch outcome {
        case .hit(let line): line
        case .nothing: nil
        case .unreadable: "unreadable"
        }
    }

    private struct Folder {
        let url = FileManager.default.temporaryDirectory.appending(path: "last-line-\(UUID().uuidString)")
        init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        func remove() { try? FileManager.default.removeItem(at: url) }
    }

    /// Goes on in the same file, as an agent does.
    private static func append(_ data: Data, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        try handle.close()
    }

    private static func randomText(_ random: inout SplitMix, count: Int) -> Data {
        var text = ""
        for _ in 0..<count {
            let filler = String(repeating: "ä", count: Int.random(in: 0...60, using: &random))
            switch Int.random(in: 0..<6, using: &random) {
            case 0: text += "hit \(Int.random(in: 0..<1000, using: &random)) \(filler)\n"
            case 1: text += "\n"
            case 2: text += "hit"  // half a line; what follows belongs to it
            default: text += "miss \(filler)\n"
            }
        }
        return Data(text.utf8)
    }

    @Test("the same as read whole, whatever the lines and wherever the parts begin, and as it grows")
    func sameAsWhole() throws {
        let folder = try Folder()
        defer { folder.remove() }
        var random = SplitMix(state: 31)
        for round in 0..<300 {
            let url = folder.url.appending(path: "\(round).jsonl")
            var data = Self.randomText(&random, count: Int.random(in: 0...12, using: &random))
            try data.write(to: url)
            let chunk = Int.random(in: 1...200, using: &random)
            let most = [40, 100, 1 << 20][round % 3]
            var search = LastLine<String>()
            for step in 0..<5 {
                let expected = Self.whole(data, maxLineBytes: most)
                let found = search.search(url, maxLineBytes: most, firstChunk: chunk, match: Self.match)
                #expect(Self.says(found) == expected, "round \(round), step \(step)")
                let more = Self.randomText(&random, count: Int.random(in: 0...4, using: &random))
                data += more
                try Self.append(more, to: url)
            }
        }
    }

    @Test("rewritten, shortened or replaced: read anew, and never answered from memory")
    func otherwiseThanGrown() throws {
        let folder = try Folder()
        defer { folder.remove() }
        let old = "miss\nhit 1\nmiss\n"
        let changes: [(name: String, text: String, inPlace: Bool)] = [
            ("the same length", "miss\nmiss1\nmiss\n", true),
            ("shorter", "miss\n", true),
            ("longer, other lines", "miss\nmiss 2\nmiss\nmiss\n", true),
            ("another file, longer", "miss\nmiss1\nmiss\nmiss\n", false),
        ]
        for change in changes {
            let url = folder.url.appending(path: "\(change.name).jsonl")
            try Data(old.utf8).write(to: url)
            var search = LastLine<String>()
            #expect(Self.says(search.search(url, match: Self.match)) == "hit 1", "\(change.name)")
            if change.inPlace {
                let handle = try FileHandle(forWritingTo: url)
                try handle.truncate(atOffset: 0)
                try handle.write(contentsOf: Data(change.text.utf8))
                try handle.close()
            } else {
                try Data(change.text.utf8).write(to: url, options: .atomic)
            }
            // The clock's step is finer than this on any Mac, but not promised.
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: url.path)
            #expect(Self.says(search.search(url, match: Self.match)) == nil, "\(change.name)")
        }
    }

    @Test("another file with the same lines before the old end is another file")
    func replacedByAlmostTheSame() throws {
        let folder = try Folder()
        defer { folder.remove() }
        let url = folder.url.appending(path: "a.jsonl")
        let same = String(repeating: "miss, and a little more\n", count: 300)
        try Data(("hit 1\n" + same).utf8).write(to: url)
        var search = LastLine<String>()
        #expect(Self.says(search.search(url, match: Self.match)) == "hit 1")
        try Data(("hit 2\n" + same + "miss\n").utf8).write(to: url, options: .atomic)
        #expect(Self.says(search.search(url, match: Self.match)) == "hit 2")
    }

    @Test("a last line without its newline counts, but isn't kept: it may still turn into something else")
    func openLine() throws {
        let folder = try Folder()
        defer { folder.remove() }
        let url = folder.url.appending(path: "a.jsonl")
        try Data("hit 1\nhit 2".utf8).write(to: url)
        func match(_ line: Data) -> String? { line.last == UInt8(ascii: "x") ? nil : Self.match(line) }
        var search = LastLine<String>()
        #expect(Self.says(search.search(url, match: match)) == "hit 2")
        try Self.append(Data("x\n".utf8), to: url)
        #expect(Self.says(search.search(url, match: match)) == "hit 1")
    }

    @Test("a read that fails, falls short or meets another version vouches for nothing, and isn't remembered")
    func failsOnTheWay() throws {
        let folder = try Folder()
        defer { folder.remove() }
        struct Broken: Error {}
        let url = folder.url.appending(path: "a.jsonl")
        let text = "hit 1\n" + String(repeating: "miss, and a little more\n", count: 40)
        try Data(text.utf8).write(to: url)
        let failures: [(String, (Data?) throws -> Data?)] = [
            ("fails", { _ in throw Broken() }),
            ("ends early", { $0?.dropLast() }),
            ("nothing there", { _ in nil }),
            ("another version", { data in data.map { Data($0.dropLast()) + Data("#".utf8) } }),
        ]
        for (name, failure) in failures {
            var search = LastLine<String>()
            var reads = 0
            let outcome = search.search(
                url, firstChunk: 100,
                read: { handle, offset, count in
                    reads += 1
                    let data = try LineReader.plainRead(handle, offset, count)
                    return reads == 3 ? try failure(data) : data
                }, match: Self.match)
            #expect(Self.says(outcome) == "unreadable", "\(name)")
            #expect(Self.says(search.search(url, match: Self.match)) == "hit 1", "\(name)")
        }
        var search = LastLine<String>()
        let gone = folder.url.appending(path: "gone.jsonl")
        #expect(Self.says(search.search(gone, match: Self.match)) == "unreadable")
    }

    @Test("written to while it is searched: its time vouches for nothing")
    func grewMeanwhile() throws {
        let folder = try Folder()
        defer { folder.remove() }
        let url = folder.url.appending(path: "a.jsonl")
        try Data("hit 1\nmiss\n".utf8).write(to: url)
        var search = LastLine<String>()
        var hasGrown = false
        let first = search.search(
            url,
            read: { handle, offset, count in
                let data = try LineReader.plainRead(handle, offset, count)
                if !hasGrown {
                    hasGrown = true
                    try Self.append(Data("hit 2\n".utf8), to: url)
                }
                return data
            }, match: Self.match)
        #expect(Self.says(first) == "hit 1")
        #expect(Self.says(search.search(url, match: Self.match)) == "hit 2")
    }
}

/// Fixed, so that a failure comes back.
private struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite("Codex's limits, read from the end")
struct CodexLimitsFromEndTests {
    private static func limits(_ percent: Int, minute: Int = 0) -> String {
        """
        {"timestamp":"2026-10-14T10:\(String(format: "%02d", minute)):00.000Z","type":"event_msg","payload":\
        {"type":"token_count","info":null,"rate_limits":{"primary":{"used_percent":\(percent),\
        "window_minutes":300,"resets_at":1792000000},"secondary":null,"plan_type":"plus"}}}
        """
    }

    private static let empty = """
        {"timestamp":"2026-10-14T10:30:00.000Z","type":"event_msg","payload":{"type":"token_count",\
        "info":null,"rate_limits":{"primary":null,"secondary":null}}}
        """
    private static let noDate = #"{"type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":77}}}}"#

    private static func output(_ length: Int) -> String {
        #"{"timestamp":"2026-10-14T10:40:00.000Z","type":"response_item","payload":{"type":"message","message":""#
            + String(repeating: "rate_limits ", count: length / 12) + #""}}"#
    }

    /// The rule before: every line, and the last one with limits.
    private static func readWhole(_ url: URL) -> CodexUsagePayload? {
        guard let lines = CodexRollouts.lines(of: url) else { return nil }
        var latest: CodexUsagePayload?
        for line in lines {
            latest = CodexRollouts.rateLimitSnapshot(in: line, decoder: JSONDecoder()) ?? latest
        }
        return lines.failure == nil ? latest : nil
    }

    private static func fromEnd(
        _ fixture: CodexFixture, memory: CodexLimitsMemory = CodexLimitsMemory(),
        read: @escaping LastLine<CodexUsagePayload>.Read = LineReader.plainRead
    ) -> CodexUsagePayload? {
        (try? CodexRollouts.latestUsagePayload(root: fixture.root, memory: memory, read: read))
            .flatMap { try? JSONDecoder().decode(CodexUsagePayload.self, from: $0) }
    }

    /// Counts what is asked of the files.
    private final class Counter: Sendable {
        private let counted = Mutex(0)
        var bytes: Int { counted.withLock { $0 } }
        func reset() { counted.withLock { $0 = 0 } }
        var read: LastLine<CodexUsagePayload>.Read {
            { [self] handle, offset, count in
                let data = try LineReader.plainRead(handle, offset, count)
                counted.withLock { $0 += data?.count ?? 0 }
                return data
            }
        }
    }

    private static let name = "2026/10/14/rollout-a.jsonl"

    private struct Sample {
        let name: String
        let lines: [String]
        let percent: Double?
        /// Nothing stands behind the last line unless `lines` ends with "".
        init(_ name: String, _ lines: [String], _ percent: Double?) {
            self.name = name
            self.lines = lines
            self.percent = percent
        }
    }

    private static let half = String(limits(60, minute: 50).dropLast(20))
    private static let two = [limits(10), limits(20, minute: 1)]
    private static let longLines = (0..<4).map { _ in output(900_000) }
    private static let samples: [Sample] = [
        Sample("the last line", [output(50)] + two + [""], 20),
        Sample("no newline behind it", two, 20),
        Sample("the last line half written", two + [half], 20),
        Sample("only half a line", [half], nil),
        Sample("far from the end, behind long lines", two + longLines, 20),
        Sample("the later ones are empty", [limits(10), empty, noDate, output(200), empty, ""], 10),
        Sample("none at all", [output(80), empty, output(70_000), ""], nil),
        Sample("broken lines and empty ones", ["{", "", limits(10), "", "", "}{", "\u{0}", ""], 10),
        Sample("an empty file", [], nil),
    ]

    @Test("every file gives what reading it whole gives")
    func sideBySide() throws {
        for sample in Self.samples {
            let fixture = try CodexFixture()
            defer { fixture.tearDown() }
            try fixture.writeRollout(Self.name, lines: sample.lines)
            let whole = Self.readWhole(fixture.root.appending(path: Self.name))
            let found = Self.fromEnd(fixture)
            #expect(found == whole, "\(sample.name)")
            #expect(found?.primary?.usedPercent == sample.percent, "\(sample.name)")
        }
    }

    @Test("a long session costs its end, at every poll")
    func readsOnlyTheEnd() throws {
        let fixture = try CodexFixture()
        defer { fixture.tearDown() }
        let long = (0..<200).map { _ in Self.output(20_000) }
        try fixture.writeRollout(Self.name, lines: long + [Self.limits(20), Self.output(100)])
        let counter = Counter()
        #expect(Self.fromEnd(fixture, read: counter.read)?.primary?.usedPercent == 20)
        #expect(counter.bytes > 0 && counter.bytes < 100_000)
    }

    @Test("twenty sessions without limits are read once, then only what they gain")
    func remembersThatThereAreNone() throws {
        let fixture = try CodexFixture()
        defer { fixture.tearDown() }
        for number in 0..<20 {
            try fixture.writeRollout(
                "2026/10/14/rollout-\(number).jsonl", lines: [Self.output(30_000), Self.empty, ""],
                age: TimeInterval(100 + number))
        }
        // The twenty-first isn't asked.
        try fixture.writeRollout("2026/10/13/rollout-old.jsonl", lines: [Self.limits(90)], age: 9000)
        let counter = Counter(), memory = CodexLimitsMemory()
        #expect(Self.fromEnd(fixture, memory: memory, read: counter.read) == nil)
        #expect(counter.bytes > 20 * 30_000)
        counter.reset()
        #expect(Self.fromEnd(fixture, memory: memory, read: counter.read) == nil)
        #expect(counter.bytes == 0)
        // One goes on: with nothing to say, then with limits.
        let url = fixture.root.appending(path: "2026/10/14/rollout-7.jsonl")
        let gained: [(String, Double?)] = [
            (Self.output(5000), nil), (Self.limits(40), 40), (Self.output(5000), 40),
        ]
        for (line, percent) in gained {
            counter.reset()
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((line + "\n").utf8))
            try handle.close()
            #expect(Self.fromEnd(fixture, memory: memory, read: counter.read)?.primary?.usedPercent == percent)
            #expect(counter.bytes > 0 && counter.bytes < 20_000)
        }
        // It is deleted: the next older one takes its place, here and in memory.
        try FileManager.default.removeItem(at: url)
        #expect(Self.fromEnd(fixture, memory: memory)?.primary?.usedPercent == 90)
        #expect(memory.rollouts.withLock { $0.count } == 20)
    }

    @Test("limits far from the end are searched for once")
    func remembersWhatItFound() throws {
        let fixture = try CodexFixture()
        defer { fixture.tearDown() }
        try fixture.writeRollout(Self.name, lines: [Self.limits(20)] + (0..<30).map { _ in Self.output(40_000) } + [""])
        let counter = Counter(), memory = CodexLimitsMemory()
        #expect(Self.fromEnd(fixture, memory: memory, read: counter.read)?.primary?.usedPercent == 20)
        #expect(counter.bytes > 1_000_000)
        counter.reset()
        #expect(Self.fromEnd(fixture, memory: memory, read: counter.read)?.primary?.usedPercent == 20)
        #expect(counter.bytes == 0)
    }

    @Test("a rollout that can't be read through vouches for nothing: the next one is asked")
    func failsHalfWay() throws {
        let fixture = try CodexFixture()
        defer { fixture.tearDown() }
        struct Broken: Error {}
        let long = (0..<20).map { _ in Self.output(40_000) }
        try fixture.writeRollout(Self.name, lines: [Self.limits(20)] + long, age: 60)
        try fixture.writeRollout("2026/10/13/rollout-b.jsonl", lines: [Self.limits(70)], age: 600)
        let memory = CodexLimitsMemory()
        let broken = Self.fromEnd(fixture, memory: memory) { handle, offset, count in
            // Only the long one has anything there.
            if offset > 0, offset < 400_000 { throw Broken() }
            return try LineReader.plainRead(handle, offset, count)
        }
        #expect(broken?.primary?.usedPercent == 70)
        #expect(Self.fromEnd(fixture, memory: memory)?.primary?.usedPercent == 20)
    }

    @Test("a provider's polls share what they read")
    func providerRemembers() async throws {
        let fixture = try CodexFixture()
        defer { fixture.tearDown() }
        try fixture.writeRollout(Self.name, lines: [Self.limits(20), ""])
        let provider = CodexProvider(sessionsRoot: fixture.root)
        for percent in [20.0, 35.0] {
            let body = try await provider.fetchRawUsage(accessToken: "")
            let payload = try JSONDecoder().decode(CodexUsagePayload.self, from: body)
            #expect(payload.primary?.usedPercent == percent)
            let handle = try FileHandle(forWritingTo: fixture.root.appending(path: Self.name))
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((Self.limits(35, minute: 5) + "\n").utf8))
            try handle.close()
        }
        #expect(provider.limits.rollouts.withLock { $0.count } == 1)
    }
}
