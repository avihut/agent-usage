import Foundation
import Testing
@testable import UsageCore

/// Keeps the lines themselves, so that a wrong state shows as wrong lines.
private struct Lines: LineFold {
    var all: [Data] = []
    var weight: Int { 0 }
    mutating func feed(_ line: Data, decoder: JSONDecoder) { all.append(line) }
}

/// An agent may rewrite its file while the engine reads it. That read may give
/// anything or nothing, but it must not leave a state that stays wrong.
@Suite("Live files")
struct LiveFileTests {
    enum Change: CaseIterable, Sendable {
        case append, halfLine, lineOut, lineOutAndMore, lineOutLate, sameLength, sameLengthLate, shorter
        case emptiedAndMore, replaced
    }

    private static func body(_ name: String, _ count: Int) -> [String] {
        (0..<count).map { "\(name)-\($0)-\(UUID().uuidString)-" + String(repeating: "q", count: 280 + $0 % 90) }
    }

    private static func write(_ data: Data, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: data)
        try handle.close()
    }

    private static func apply(_ change: Change, to url: URL) throws {
        let old = try Data(contentsOf: url)
        var lines = String(decoding: old, as: UTF8.self).split(separator: "\n").map(String.init)
        let more = body("more", 40)
        func out(_ index: Int, _ add: [String]) {
            lines.remove(at: index)
            lines += add
        }
        func swap(_ index: Int) { lines[index] = String(lines[index].reversed()) }
        switch change {
        case .append: lines += more
        case .halfLine: return try write(old + Data(more[0].prefix(100).utf8), to: url)
        case .lineOut: out(3, [])
        case .lineOutAndMore: out(3, more)
        case .lineOutLate: out(lines.count - 3, more)
        case .sameLength: swap(3)
        case .sameLengthLate: swap(lines.count - 2)
        case .shorter: lines = Array(lines.prefix(lines.count / 2))
        case .emptiedAndMore: lines = Self.body("other", lines.count + 40)
        case .replaced:
            lines = Self.body("other", lines.count + 40)
            return try MadeUp.data(lines).write(to: url, options: .atomic)
        }
        try write(MadeUp.data(lines), to: url)
    }

    /// `goingOn`: the read that is disturbed is of appended lines, not of the
    /// whole file. A read here brings 26,000 new bytes, so there are several.
    /// `grows`: more is appended before the next read. A file that stays quiet
    /// is read whole then, which would hide a wrong state.
    @Test("changed before or after any read of it", arguments: Change.allCases, [
        (goingOn: false, grows: false), (false, true), (true, false), (true, true)
    ])
    func changedWhileRead(change: Change, how: (goingOn: Bool, grows: Bool)) throws {
        // The one change that isn't noticed, during a read or between two: far
        // back, the same length to the byte, and the file then grew
        // (docs/MEASUREMENT.md).
        if change == .sameLength, how.grows { return }
        let folder = FileManager.default.temporaryDirectory.appending(path: "live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var moments = 0
        for moment in 0..<20 {
            let url = folder.appending(path: "\(moment).jsonl")
            let lines = Self.body("a", 90)
            try MadeUp.data(lines).write(to: url)
            var file = LiveFile(empty: Lines())
            if how.goingOn {
                let first = file.update(from: url)
                #expect(first)
                try Self.write(MadeUp.data(lines + Self.body("b", 90)), to: url)
            }
            let count = Box(0)
            let read = file.update(from: url) { handle, offset, wanted in
                let mine = count.value
                count.mutate { $0 += 1 }
                if mine * 2 == moment { try Self.apply(change, to: url) }
                let data = try LineReader.plainRead(handle, offset, min(wanted, 30_096))
                if mine * 2 + 1 == moment { try Self.apply(change, to: url) }
                return data
            }
            guard moment < count.value * 2 else { break }
            moments += 1
            if !read { file = LiveFile(empty: Lines()) }
            func append(_ line: String) throws {
                try Self.write(Data(contentsOf: url) + Data("\(line)\n".utf8), to: url)
            }
            if how.grows { try append("before the next read") }
            for round in 0..<3 {
                let again = file.update(from: url)
                #expect(again)
                let now = try Data(contentsOf: url)
                #expect(
                    file.current.all == now.split(separator: 0x0A).map { Data($0) },
                    "moment \(moment), round \(round)")
                try append("then \(round)")
            }
        }
        #expect(moments >= 6)
    }
}
