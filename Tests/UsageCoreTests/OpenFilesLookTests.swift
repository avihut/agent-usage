import Foundation
import Testing

@testable import UsageCore

/// The rule alone, over invented files and a clock that stands still.
@Suite("Files an agent keeps open: the rule")
struct OpenFilesLookTests {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)

    /// Files with set dates, in seconds after `start`.
    private struct Folder {
        let root = FileManager.default.temporaryDirectory.appending(path: "open-files-\(UUID().uuidString)")

        init(_ files: [String: TimeInterval]) throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for (name, date) in files { try write(name, at: date) }
        }

        func write(_ name: String, at date: TimeInterval) throws {
            let url = root.appending(path: name)
            if !FileManager.default.fileExists(atPath: url.path) { try Data().write(to: url) }
            try FileManager.default.setAttributes(
                [.modificationDate: start.addingTimeInterval(date)], ofItemAtPath: url.path)
        }

        func list() -> [URL] {
            ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).map { root.appending(path: $0) }
        }

        func tearDown() { try? FileManager.default.removeItem(at: root) }
    }

    /// One look at `second`; the write it counts, in seconds after `start`.
    private func look(
        _ state: inout OpenFilesLook, _ folder: Folder, at second: TimeInterval, limit: Int = OpenFilesLook.limit
    ) -> TimeInterval? {
        let now = Self.start.addingTimeInterval(second)
        let answer = state.ask(folder.list, limit: limit, clock: { now })
        guard let write = state.land(answer, asked: state, now: now) else { return nil }
        state.noteActivity(at: now, reported: false)
        return write.timeIntervalSince(Self.start)
    }

    @Test("a write counts once, and what was there before the start never")
    func once() throws {
        let folder = try Folder(["old": -900, "last": -1])
        defer { folder.tearDown() }
        var state = OpenFilesLook(startedAt: Self.start)
        #expect(look(&state, folder, at: 60) == nil)
        #expect(look(&state, folder, at: 120) == nil)
        try folder.write("old", at: 150)
        #expect(look(&state, folder, at: 180) == 150)
        #expect(look(&state, folder, at: 240) == nil)
        #expect(look(&state, folder, at: 3600) == nil)
    }

    @Test("a write that macOS reported doesn't count again")
    func reported() throws {
        let folder = try Folder(["a": -900])
        defer { folder.tearDown() }
        var state = OpenFilesLook(startedAt: Self.start)
        try folder.write("a", at: 20)
        state.noteActivity(at: Self.start.addingTimeInterval(21), reported: true)
        #expect(look(&state, folder, at: 60) == nil)
    }

    @Test("a new file is known once macOS reports it, or ten minutes later")
    func newFiles() throws {
        let folder = try Folder(["a": -900])
        defer { folder.tearDown() }
        var state = OpenFilesLook(startedAt: Self.start)
        #expect(look(&state, folder, at: 60) == nil)
        try folder.write("b", at: 70)
        #expect(look(&state, folder, at: 120) == nil)
        state.noteActivity(at: Self.start.addingTimeInterval(130), reported: true)
        try folder.write("b", at: 140)
        #expect(look(&state, folder, at: 180) == 140)
        try folder.write("c", at: 200)
        #expect(look(&state, folder, at: 779) == nil)
        #expect(look(&state, folder, at: 780) == 200)
    }

    @Test("a notice that comes during a look isn't lost")
    func noticeMeanwhile() throws {
        let folder = try Folder(["a": -900])
        defer { folder.tearDown() }
        var state = OpenFilesLook(startedAt: Self.start)
        let asked = state
        let now = Self.start.addingTimeInterval(60)
        let answer = asked.ask(folder.list, clock: { now })
        state.noteActivity(at: now, reported: true)
        #expect(state.land(answer, asked: asked, now: now) == nil)
        #expect(state.list == nil)
        #expect(look(&state, folder, at: 120) == nil)
        #expect(state.list?.paths.count == 1)
    }

    @Test("the newest files are asked each time, the others every ten minutes")
    func limit() throws {
        let folder = try Folder(["oldest": -900, "older": -800, "a": -20, "b": -10])
        defer { folder.tearDown() }
        var state = OpenFilesLook(startedAt: Self.start)
        #expect(look(&state, folder, at: 60, limit: 2) == nil)
        #expect(state.list?.paths.map { ($0 as NSString).lastPathComponent } == ["b", "a"])
        try folder.write("oldest", at: 70)
        #expect(look(&state, folder, at: 120, limit: 2) == nil)
        try folder.write("a", at: 130)
        #expect(look(&state, folder, at: 180, limit: 2) == 130)
        try folder.write("oldest", at: 600)
        #expect(look(&state, folder, at: 660, limit: 2) == 600)
        #expect(state.list?.paths.first?.hasSuffix("/oldest") == true)
    }

    @Test("a file that is written all the time counts, one dated in the future doesn't")
    func dates() throws {
        let folder = try Folder(["future": 86400])
        defer { folder.tearDown() }
        var state = OpenFilesLook(startedAt: Self.start)
        #expect(look(&state, folder, at: 60) == nil)
        #expect(look(&state, folder, at: 120) == nil)
        // The write falls between the look's start and its end.
        try folder.write("busy", at: 180.5)
        let times = Box([180.0, 181.0].map(Self.start.addingTimeInterval))
        let fresh = OpenFilesLook(startedAt: Self.start)
        let answer = fresh.ask(folder.list, clock: {
            var next = Date.distantPast
            times.mutate { next = $0.removeFirst() }
            return next
        })
        #expect(answer.newestWrite == Self.start.addingTimeInterval(180.5))
    }

    @Test("a clock set back doesn't make the look blind")
    func clockSetBack() throws {
        let folder = try Folder(["a": -9000])
        defer { folder.tearDown() }
        var state = OpenFilesLook(startedAt: Self.start)
        #expect(look(&state, folder, at: -3600) == nil)
        try folder.write("a", at: -3570)
        #expect(look(&state, folder, at: -3540) == -3570)
    }

    @Test("files that are gone, and a folder that is, count nothing")
    func gone() throws {
        let folder = try Folder(["a": -900])
        var state = OpenFilesLook(startedAt: Self.start)
        #expect(look(&state, folder, at: 60) == nil)
        folder.tearDown()
        #expect(look(&state, folder, at: 120) == nil)
        #expect(look(&state, folder, at: 720) == nil)
    }
}
