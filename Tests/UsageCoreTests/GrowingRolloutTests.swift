import Foundation
import Testing
@testable import UsageCore

/// Codex rollouts in a `GrowingTree`.
private struct GrowingRollouts {
    typealias Memory = LiveFiles<CodexActivitySource.RolloutFold>
    let tree: GrowingTree
    let memory: Memory
    let read: Box<Int>

    init() throws {
        tree = try GrowingTree()
        let read = Box(0)
        self.read = read
        memory = Memory { handle, offset, count in
            let data = try LineReader.plainRead(handle, offset, count)
            read.mutate { $0 += data?.count ?? 0 }
            return data
        }
    }

    private func source(_ cache: String) -> CodexActivitySource {
        CodexActivitySource(
            root: tree.root, cacheDirectory: tree.base.appending(path: cache),
            calendar: GrowingTree.calendar)
    }

    @discardableResult
    func check(
        onlyGrew: Bool = false, now: Date = GrowingTree.now, _ note: String = "",
        at location: SourceLocation = #_sourceLocation
    ) -> TranscriptScan {
        let with = source("with").scan(now: now, persistCache: true, live: memory).tiesByID
        let without = source("without").scan(now: now, persistCache: true, live: nil).tiesByID
        #expect(with == without, "scan \(note)", sourceLocation: location)
        #expect(tree.saved("with") == tree.saved("without"), "saved \(note)", sourceLocation: location)
        if onlyGrew {
            tree.freshCaches += 1
            let cache = "fresh-\(tree.freshCaches)"
            #expect(
                with == source(cache).scan(now: now, persistCache: true, live: nil).tiesByID,
                "fresh \(note)", sourceLocation: location)
            #expect(tree.saved("with") == tree.saved(cache), "fresh saved \(note)", sourceLocation: location)
            try? FileManager.default.removeItem(at: tree.base.appending(path: cache))
        }
        return with
    }
}

/// Codex's rollouts grow like Claude's transcripts do, and then get
/// compressed under another name.
@Suite("Growing rollouts")
struct GrowingRolloutTests {
    private static let plain = "2026/10/04/rollout-2026-10-04T10-00-00-made-up.jsonl"
    private static let compressed = plain + ".zst"

    /// A frame of stored blocks: what the file name promises, no compressor.
    private static func zstd(_ data: Data) -> Data {
        var frame = Data([0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x58])
        var from = 0
        repeat {
            let count = min(1 << 17, data.count - from)
            let isLast = from + count == data.count
            let header = (isLast ? 1 : 0) | count << 3
            frame.append(contentsOf: [0, 8, 16].map { UInt8(header >> $0 & 0xFF) })
            frame.append(data.dropFirst(from).prefix(count))
            from += count
        } while from < data.count
        return frame
    }

    @Test("a short rollout, scanned after every byte")
    func everyByte() throws {
        let world = try GrowingRollouts()
        let bytes = MadeUp.data(MadeUp.rollout(calls: 4, seed: 3))
        try world.tree.create(Self.plain, Data())
        for (index, byte) in bytes.enumerated() {
            try world.tree.append(Self.plain, Data([byte]))
            world.check(onlyGrew: index % 16 == 0, "byte \(index)")
        }
        #expect(world.check(onlyGrew: true).sessions.first?.apiCalls == 4)
    }

    @Test("a long rollout, cut anywhere", arguments: 1...4)
    func longRollout(seed: UInt64) throws {
        let world = try GrowingRollouts()
        let bytes = MadeUp.data(MadeUp.rollout(calls: 300, seed: seed))
        try world.tree.create(Self.plain, Data())
        var from = 0
        for index in 1...40 {
            let cut = index == 40 ? bytes.count : bytes.count * index / 40 + Int(seed)
            try world.tree.append(Self.plain, bytes[from..<cut])
            world.check(onlyGrew: true, "seed \(seed), byte \(cut)")
            from = cut
        }
        #expect(world.check().sessions.first?.apiCalls == 300)
        let line = MadeUp.data([#"{"type":"turn_context","payload":{"model":"gpt-5"}}"#])
        try world.tree.append(Self.plain, line)
        let before = world.read.value
        world.check()
        #expect(world.read.value - before == GrowingTree.cost(line.count, after: bytes.count))
    }

    @Test("rewritten, replaced, shortened, deleted and put back")
    func noLongerTheSame() throws {
        let world = try GrowingRollouts()
        let lines = MadeUp.rollout(calls: 60, seed: 5)
        let more = MadeUp.rollout(calls: 9, seed: 6)
        try world.tree.create(Self.plain, MadeUp.data(lines))
        world.check(onlyGrew: true)
        try world.tree.rewrite(Self.plain, MadeUp.data(Array(lines.dropFirst(2)) + more))
        world.check()
        try MadeUp.data(more + lines + more).write(to: world.tree.url(Self.plain), options: .atomic)
        world.check()
        try world.tree.rewrite(Self.plain, MadeUp.data(Array(lines.prefix(9))))
        world.check()
        try world.tree.remove(Self.plain)
        world.check()
        try world.tree.create(Self.plain, MadeUp.data(lines))
        world.check()
    }

    /// `half`: the old end is in the middle of a line when the compressed
    /// file appears, and the line is finished (or not) after that.
    @Test(
        "compressed while it is followed: nothing missing, nothing twice, nothing held",
        arguments: [false, true], [false, true])
    func handOver(half: Bool, finished: Bool) throws {
        let world = try GrowingRollouts()
        let bytes = MadeUp.data(MadeUp.rollout(calls: 80, seed: 8))
        // One call's line at the end, so that half of it is a call missing.
        let end = bytes.count - (half ? 40 : 0)
        try world.tree.create(Self.plain, bytes.prefix(end / 2))
        world.check(onlyGrew: true, "begun")
        try world.tree.append(Self.plain, bytes[end / 2..<end])
        let whole = world.check(onlyGrew: true, "followed")
        #expect(world.memory.paths.count == 1)

        try world.tree.create(Self.compressed, Self.zstd(finished ? bytes : bytes.prefix(end)))
        #expect(world.check(onlyGrew: true, "both names") == whole)
        #expect(world.memory.paths.allSatisfy { $0.hasSuffix(".jsonl") })
        if half && finished {
            try world.tree.append(Self.plain, bytes[end...])
            #expect(world.check(onlyGrew: true, "both, finished").sessions.first?.apiCalls == 80)
        }

        try world.tree.remove(Self.plain)
        let last = world.check("plain gone")
        #expect(last.sessions.count == 1)
        #expect(world.memory.paths.isEmpty)
        if finished { #expect(last.sessions.first?.apiCalls == 80) } else { #expect(last == whole) }

        // Resumed: inflated under the old name again, and it goes on.
        try world.tree.create(Self.plain, bytes)
        world.check("inflated")
        try world.tree.remove(Self.compressed)
        world.check("inflated alone")
        try world.tree.append(Self.plain, MadeUp.data(MadeUp.rollout(calls: 3, seed: 9)))
        #expect(world.check("resumed").sessions.first?.apiCalls == 83)
    }

    @Test("only the engine's own scan has a memory")
    func onlyTheEngine() throws {
        let tree = try GrowingTree()
        try tree.create(Self.plain, MadeUp.data(MadeUp.rollout(calls: 5, seed: 1)))
        let source = CodexActivitySource(root: tree.root, cacheDirectory: tree.base.appending(path: "cache"))
        _ = source.scanTranscriptsReadOnly(now: GrowingTree.now)
        #expect(source.live.paths.isEmpty)
        _ = source.scanTranscripts(now: GrowingTree.now)
        #expect(source.live.paths.count == 1)
    }
}
