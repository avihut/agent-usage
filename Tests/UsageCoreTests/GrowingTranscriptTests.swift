import Foundation
import Testing
@testable import UsageCore

/// The engine reads only what was appended to a growing transcript
/// (docs/MEASUREMENT.md). Every test holds it to one thing: the scan and what
/// it saves are the same as when every changed file is read whole.
@Suite("Growing transcripts")
struct GrowingTranscriptTests {
    private static let main = "demo/main.jsonl"

    // MARK: Cuts

    @Test("a short session, scanned after every byte")
    func everyByte() throws {
        let world = try GrowingTranscripts()
        let bytes = MadeUp.data([
            MadeUp.prompt("Grüße 🌱", at: 0, uuid: "p1", parent: "root"),
            MadeUp.call("r1", at: 5, output: 4, tools: ["t1"], parent: "p1"),
            MadeUp.call("r1", at: 6, output: 90, tools: ["t2"], parent: "p1", advisor: 7),
            MadeUp.title("Ein Titel ✳︎"),
        ])
        try world.tree.create(Self.main, Data())
        for (index, byte) in bytes.enumerated() {
            try world.tree.append(Self.main, Data([byte]))
            world.check(onlyGrew: index % 16 == 0, "byte \(index)")
        }
        let session = try #require(world.check(onlyGrew: true).sessions.first)
        #expect(session.apiCalls == 2 && session.prompts == 1 && session.toolCalls == 2)
        #expect(session.title == "Ein Titel ✳︎")
    }

    @Test("a long session, cut at line ends, beside them and anywhere", arguments: 1...6)
    func longSession(seed: UInt64) throws {
        let world = try GrowingTranscripts()
        let bytes = MadeUp.data(MadeUp.session(calls: 160, seed: seed))
        let newlines = bytes.indices.filter { bytes[$0] == 0x0A }
        let emoji = bytes.indices.filter { bytes[$0] == 0xF0 }
        var cuts = Set((1...25).map { bytes.count * $0 / 26 + Int(seed) })
        for index in stride(from: Int(seed), to: newlines.count, by: newlines.count / 12) {
            cuts.formUnion([newlines[index], newlines[index] + 1, newlines[index] + 2])
        }
        cuts.formUnion(emoji.enumerated().filter { $0.offset % 9 == 0 }.map { $0.element + 2 })
        cuts.insert(bytes.count)
        try world.tree.create(Self.main, Data())
        var from = 0
        for cut in cuts.sorted() where cut > from && cut <= bytes.count {
            try world.tree.append(Self.main, bytes[from..<cut])
            world.check(onlyGrew: true, "seed \(seed), byte \(cut)")
            from = cut
        }
        #expect(world.memory.paths.count == 1)
        let session = try #require(world.check().sessions.first)
        #expect(session.apiCalls > 100 && session.prompts > 20 && session.compactions > 0)
    }

    // MARK: Restated calls and half lines

    @Test("a call restated after the old end counts once, at its finished size")
    func restatedAcrossTheEnd() throws {
        let world = try GrowingTranscripts()
        try world.tree.create(Self.main, MadeUp.data([
            MadeUp.call("r1", at: 0, output: 4), MadeUp.call("r2", at: 60, output: 4),
        ]))
        world.check(onlyGrew: true)
        try world.tree.append(Self.main, MadeUp.data([
            MadeUp.call("r2", at: 200, output: 50), MadeUp.call("r1", at: 90_000, output: 700),
        ]))
        let scan = world.check(onlyGrew: true)
        #expect(scan.sessions.first?.apiCalls == 2)
        #expect(scan.daily.map(\.messages) == [1, 1])
        #expect(scan.daily.reduce(0) { $0 + $1.tokens } == 2 * 711 + 750)
    }

    @Test("a prompt's dead sibling is told by a link that comes later")
    func promptSettledLater() throws {
        let world = try GrowingTranscripts()
        try world.tree.create(Self.main, MadeUp.data([
            MadeUp.prompt("first try", at: 0, uuid: "a", parent: "root"),
            MadeUp.prompt("second try", at: 9, uuid: "b", parent: "root"),
        ]))
        #expect(world.check(onlyGrew: true).sessions.first?.title == "second try")
        try world.tree.append(Self.main, MadeUp.data([MadeUp.call("r1", at: 20, output: 5, parent: "a")]))
        let session = try #require(world.check(onlyGrew: true).sessions.first)
        #expect(session.prompts == 2 && session.title == "first try")
    }

    @Test("a last line without its newline counts, and only once when it gets it")
    func openLine() throws {
        let world = try GrowingTranscripts()
        // Without an id nothing would collapse a second reading of it.
        let line = Data(MadeUp.call(nil, at: 60, output: 9).utf8)
        try world.tree.create(Self.main, MadeUp.data([MadeUp.call(nil, at: 0, output: 4)]))
        world.check(onlyGrew: true)
        try world.tree.append(Self.main, line.prefix(100))
        #expect(world.check(onlyGrew: true).sessions.first?.apiCalls == 1)
        try world.tree.append(Self.main, line.dropFirst(100))
        #expect(world.check(onlyGrew: true).sessions.first?.apiCalls == 2)
        try world.tree.append(Self.main, MadeUp.data(["", MadeUp.call(nil, at: 90, output: 1)]))
        #expect(world.check(onlyGrew: true).sessions.first?.apiCalls == 3)
    }

    // MARK: A file that is no longer the one that was read

    // Each check of `LiveFile.update` has a test that fails without it, but
    // for the shorter file: the bytes before its old end give it away too.

    private static let old = MadeUp.session(calls: 40, seed: 11)

    @Test("shorter, in place: read whole")
    func shrank() throws {
        let world = try GrowingTranscripts()
        try world.tree.create(Self.main, MadeUp.data(Self.old))
        world.check(onlyGrew: true)
        try world.tree.rewrite(Self.main, MadeUp.data(Array(Self.old.prefix(30))))
        world.check()
        try world.tree.append(Self.main, MadeUp.data([MadeUp.call("new", at: 99_000, output: 8)]))
        world.check()
    }

    @Test("another file under its name, with the same bytes before the old end")
    func replaced() throws {
        let world = try GrowingTranscripts()
        let first = MadeUp.call("r1", at: 0, output: 100)
        let rest = MadeUp.session(calls: 40, seed: 12)
        try world.tree.create(Self.main, MadeUp.data([first] + rest))
        let inode = try world.tree.inode(Self.main)
        world.check(onlyGrew: true)
        let other = first.replacingOccurrences(of: #""output_tokens":100"#, with: #""output_tokens":900"#)
        let data = MadeUp.data([other] + rest + [MadeUp.call("r9", at: 99_000, output: 1)])
        // Beside it and renamed over it: a new inode for certain.
        try data.write(to: world.tree.url(Self.main), options: .atomic)
        #expect(try world.tree.inode(Self.main) != inode)
        world.check(onlyGrew: true)
    }

    @Test("rewritten in place at the same size, further back than the bytes that are compared")
    func sameSize() throws {
        let world = try GrowingTranscripts()
        let titles = (0..<200).map { MadeUp.title("The title number \($0)") }
        #expect(MadeUp.data(titles).count > LineReader.tailBytes)
        try world.tree.create(Self.main, MadeUp.data([MadeUp.call("r1", at: 0, output: 100)] + titles))
        world.check(onlyGrew: true)
        let data = try Data(contentsOf: world.tree.url(Self.main))
        let other = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: #""output_tokens":100"#, with: #""output_tokens":900"#)
        try world.tree.rewrite(Self.main, Data(other.utf8))
        #expect(world.check(onlyGrew: true).daily.first?.tokens == 1611)
    }

    @Test("a line taken out further up, and more written than it held", arguments: [2, 20, 60])
    func lineTakenOut(line: Int) throws {
        let world = try GrowingTranscripts()
        var lines = Self.old.filter { !$0.isEmpty }
        try world.tree.create(Self.main, MadeUp.data(lines))
        let size = MadeUp.data(lines).count
        world.check(onlyGrew: true)
        lines.remove(at: line)
        lines += MadeUp.session(calls: 9, seed: 13, name: "later")
        #expect(MadeUp.data(lines).count > size)
        try world.tree.rewrite(Self.main, MadeUp.data(lines))
        world.check()
    }

    @Test("deleted, and put back as it was, as an older copy, and with more")
    func deletedAndBack() throws {
        let world = try GrowingTranscripts()
        for back in [Self.old, Array(Self.old.prefix(20)), Self.old + [MadeUp.call("x", at: 99_000, output: 3)]] {
            try world.tree.create(Self.main, MadeUp.data(Self.old))
            world.check()
            try world.tree.remove(Self.main)
            world.check()
            #expect(world.memory.paths.isEmpty)
            try world.tree.create(Self.main, MadeUp.data(back))
            world.check()
            try world.tree.append(Self.main, MadeUp.data([MadeUp.call("y", at: 99_900, output: 3)]))
            world.check()
        }
    }

    // MARK: Who owns a call

    @Test("a call that moves to another file reads nothing again")
    func ownerChanges() throws {
        let world = try GrowingTranscripts()
        let history = MadeUp.session(calls: 60, seed: 21)
        try world.tree.create("demo/b.jsonl", MadeUp.data(history))
        world.check(onlyGrew: true)
        // The resumed session copies the history forward, and its name comes
        // first: every call of the old one is now its.
        let copy = MadeUp.data(history + [MadeUp.call("more", at: 99_000, output: 5)])
        try world.tree.create("demo/a.jsonl", copy)
        #expect(world.bytesRead { world.check(onlyGrew: true) } == GrowingTree.cost(copy.count))
        // Restated by the old one, larger: the call goes back.
        let line = MadeUp.data([MadeUp.call("req-7", at: 99_100, output: 900_000)])
        try world.tree.append("demo/b.jsonl", line)
        let read = world.bytesRead { world.check(onlyGrew: true) }
        #expect(read == GrowingTree.cost(line.count, after: history.count))
    }

    @Test("an echo in a subagent's transcript, before and after the parent's own")
    func echoes() throws {
        let world = try GrowingTranscripts()
        let sub = "demo/main/subagents/agent-1.jsonl"
        try world.tree.create(sub, MadeUp.data([
            MadeUp.call("r1", at: 5, output: 40, sidechain: true),
            MadeUp.call("s1", at: 9, output: 6, sidechain: true),
        ]))
        world.check(onlyGrew: true)
        try world.tree.create(Self.main, MadeUp.data([MadeUp.call("r1", at: 1, output: 4)]))
        world.check(onlyGrew: true)
        try world.tree.append(sub, MadeUp.data([MadeUp.call("s2", at: 20, output: 7, sidechain: true)]))
        try world.tree.append(Self.main, MadeUp.data([MadeUp.call("r1", at: 6, output: 40)]))
        #expect(world.check(onlyGrew: true).sessions.first?.apiCalls == 3)
        try world.tree.remove(Self.main)
        world.check()
        try world.tree.append(sub, MadeUp.data([MadeUp.call("s3", at: 30, output: 7, sidechain: true)]))
        world.check()
    }

    // MARK: Reading

    @Test("one more line reads that line and the few bytes that prove the rest")
    func bytesRead() throws {
        let world = try GrowingTranscripts()
        let bytes = MadeUp.data(MadeUp.session(calls: 2000, seed: 31))
        try world.tree.create(Self.main, bytes)
        #expect(world.bytesRead { world.check() } == GrowingTree.cost(bytes.count))
        for index in 0..<3 {
            let line = MadeUp.data([MadeUp.call("n\(index)", at: 2_000_000 + index, output: 5)])
            try world.tree.append(Self.main, line)
            #expect(world.bytesRead { world.check() } == GrowingTree.cost(line.count, after: bytes.count))
        }
        #expect(world.bytesRead { world.check(onlyGrew: true) } == 0)
    }

    @Test("reads that end anywhere, in the middle of a line or of a character")
    func shortReads() throws {
        // So many new bytes in each read, beside the ones that come along.
        for step in [1, 7, 4095] {
            let world = try GrowingTranscripts(read: { handle, offset, count in
                try LineReader.plainRead(handle, offset, min(count, LineReader.tailBytes + step))
            })
            let bytes = MadeUp.data(MadeUp.session(calls: step == 1 ? 12 : 60, seed: 41))
            try world.tree.create(Self.main, bytes.prefix(bytes.count / 2 + 3))
            world.check(onlyGrew: true, "step \(step)")
            try world.tree.append(Self.main, bytes.dropFirst(bytes.count / 2 + 3))
            world.check(onlyGrew: true, "step \(step)")
        }
    }

    @Test("a read that gives less than the file holds counts for nothing", arguments: [0, 1, 4096, 4200, 9000, 13_000])
    func readCutShort(given: Int) throws {
        let left = Box<Int?>(nil)
        let world = try GrowingTranscripts(read: { handle, offset, count in
            guard let rest = left.value else { return try LineReader.plainRead(handle, offset, count) }
            let data = try LineReader.plainRead(handle, offset, min(count, rest)) ?? Data()
            left.value = rest - data.count
            return data
        })
        try world.tree.create(Self.main, MadeUp.data(Self.old))
        let before = world.check(onlyGrew: true)
        try world.tree.append(Self.main, MadeUp.data(MadeUp.session(calls: 60, seed: 42, name: "later")))
        left.value = given
        let scanner = TranscriptScanner(
            root: world.tree.root, cacheDirectory: world.tree.base.appending(path: "with"),
            calendar: GrowingTree.calendar)
        #expect(scanner.scan(now: GrowingTree.now, live: world.memory) == before)
        #expect(world.memory.paths.isEmpty)
        left.value = nil
        world.check(onlyGrew: true)
    }

    @Test("what is written while it is read is not lost, nor counted twice")
    func grewWhileRead() throws {
        let writes = Box<[Data]>([])
        let target = Box<URL?>(nil)
        let world = try GrowingTranscripts(read: { handle, offset, count in
            if let url = target.value, !writes.value.isEmpty {
                let writer = try FileHandle(forWritingTo: url)
                try writer.seekToEnd()
                try writer.write(contentsOf: writes.value.removeFirst())
                try writer.close()
            }
            return try LineReader.plainRead(handle, offset, count)
        })
        try world.tree.create(Self.main, MadeUp.data(Self.old))
        target.value = world.tree.url(Self.main)
        let line = MadeUp.data([MadeUp.call("mid", at: 99_000, output: 70)])
        // Once before the bytes are read, once before the end is found.
        writes.value = [line.prefix(80), line.dropFirst(80)]
        let scanner = TranscriptScanner(
            root: world.tree.root, cacheDirectory: world.tree.base.appending(path: "with"),
            calendar: GrowingTree.calendar)
        let during = scanner.scan(now: GrowingTree.now, live: world.memory)
        #expect(writes.value.isEmpty)
        #expect(world.check(onlyGrew: true) == during)
    }

    @Test("a file that can't be read keeps what was known, and is read whole after")
    func unreadable() throws {
        let world = try GrowingTranscripts()
        try world.tree.create(Self.main, MadeUp.data(Self.old))
        let before = world.check(onlyGrew: true)
        try world.tree.append(Self.main, MadeUp.data([MadeUp.call("r", at: 99_000, output: 5)]))
        chmod(world.tree.url(Self.main).path, 0)
        #expect(world.check() == before)
        chmod(world.tree.url(Self.main).path, 0o644)
        #expect(world.check(onlyGrew: true) != before)
    }

    // MARK: Time, restarts, and what is held

    @Test("minutes age out of a session that is still written")
    func ageing() throws {
        let world = try GrowingTranscripts()
        try world.tree.create(Self.main, MadeUp.data(Self.old))
        let first = world.check(onlyGrew: true)
        for days in [40.0, 41, 57, 58, 90] {
            let now = GrowingTree.now.addingTimeInterval(days * 86400)
            let at = Int(now.timeIntervalSince1970) - 1_791_000_000 - 60
            try world.tree.append(Self.main, MadeUp.data([MadeUp.call("d\(days)", at: at, output: 5)]))
            try FileManager.default.setAttributes(
                [.modificationDate: now], ofItemAtPath: world.tree.url(Self.main).path)
            world.check(onlyGrew: true, now: now, "day \(days)")
            #expect(world.memory.paths.count == 1)
        }
        let last = world.check(now: GrowingTree.now.addingTimeInterval(90 * 86400))
        #expect(last.timeline.count < first.timeline.count && last.daily.count > first.daily.count)
    }

    @Test("a new engine starts from the cache the last one saved")
    func restart() throws {
        let world = try GrowingTranscripts()
        try world.tree.create(Self.main, MadeUp.data(Self.old))
        world.check(onlyGrew: true)
        let next = try GrowingTranscripts(tree: world.tree)
        #expect(next.bytesRead { next.check() } == 0)
        for index in 0..<3 {
            try next.tree.append(Self.main, MadeUp.data([MadeUp.call("n\(index)", at: 99_000 + index, output: 5)]))
            next.check(onlyGrew: true)
        }
        // The first one's memory is old by now, and catches up.
        world.check(onlyGrew: true)
    }

    @Test("a file is held for an hour after its last write, and within the budget")
    func bound() throws {
        let world = try GrowingTranscripts()
        try world.tree.create(Self.main, MadeUp.data(Self.old))
        world.check(now: Date().addingTimeInterval(3000))
        #expect(world.memory.paths.count == 1)
        world.check(now: Date().addingTimeInterval(3700))
        #expect(world.memory.paths.isEmpty)

        let weight = 40_000
        let small = try GrowingTranscripts(budget: weight)
        for index in 0..<5 {
            try small.tree.create("demo/s\(index).jsonl", MadeUp.data(MadeUp.session(calls: 40, seed: UInt64(index))))
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(Double(index))],
                ofItemAtPath: small.tree.url("demo/s\(index).jsonl").path)
        }
        small.check(onlyGrew: true)
        let held = small.memory.paths.map { URL(fileURLWithPath: $0).lastPathComponent }
        #expect(held.contains("s4.jsonl") && !held.contains("s0.jsonl"))
        for index in 0..<5 {
            try small.tree.append(
                "demo/s\(index).jsonl", MadeUp.data([MadeUp.call("n\(index)", at: 99_000 + index, output: 5)]))
        }
        small.check(onlyGrew: true)
    }

    @Test("only the engine's own scan has a memory")
    func onlyTheEngine() throws {
        let tree = try GrowingTree()
        try tree.create("projects/demo/main.jsonl", MadeUp.data(Self.old))
        let source = ClaudeActivitySource(
            home: ClaudeHome(directory: tree.root), cacheDirectory: tree.base.appending(path: "cache"))
        _ = source.scanTranscriptsReadOnly(now: GrowingTree.now)
        #expect(source.live.paths.isEmpty)
        _ = source.scanTranscripts(now: GrowingTree.now)
        #expect(source.live.paths.count == 1)
    }

    // MARK: Everything at once

    @Test("several files, and anything that can happen to them, in any order", arguments: 1...24)
    func anything(seed: UInt64) throws {
        let world = try GrowingTranscripts()
        var state = seed &* 7919
        func roll(_ upTo: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(upTo))
        }
        let names = ["p/a.jsonl", "p/b.jsonl", "p/a/subagents/x.jsonl", "q/c.jsonl"]
        // The same calls in all of them, so ownership keeps moving.
        let pool = MadeUp.session(calls: 50, seed: seed)
        var due: [String: Data] = [:]
        try world.tree.create(names[3], MadeUp.data(Array(pool.prefix(20))))
        for step in 0..<60 {
            let name = names[roll(names.count)]
            let exists = FileManager.default.fileExists(atPath: world.tree.url(name).path)
            let from = roll(pool.count - 12)
            let lines = MadeUp.data(Array(pool[from..<from + 1 + roll(11)]))
            switch exists ? roll(12) : 11 {
            case 0 where name != names[3]: try world.tree.remove(name); due[name] = nil
            case 1: try world.tree.rewrite(name, lines); due[name] = nil
            case 2:
                var held = [UInt8](try Data(contentsOf: world.tree.url(name)))
                held.removeSubrange(0..<min(held.count, 1 + roll(400)))
                try world.tree.rewrite(name, Data(held) + (due[name] ?? Data()) + lines)
                due[name] = nil
            case 11: try world.tree.create(name, lines); due[name] = nil
            default:
                let all = (due[name] ?? Data()) + lines
                let cut = roll(3) == 0 ? all.count - roll(all.count) : all.count
                try world.tree.append(name, Data(all.prefix(cut)))
                due[name] = Data(all.dropFirst(cut))
            }
            if roll(3) > 0 { world.check("seed \(seed), step \(step)") }
        }
        try world.tree.append(names[3], MadeUp.data([MadeUp.call("end", at: 99_000, output: 5)]))
        #expect(!world.check("seed \(seed), end").timeline.isEmpty)
    }
}
