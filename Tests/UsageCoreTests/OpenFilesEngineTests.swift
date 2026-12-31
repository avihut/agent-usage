import Foundation
import Testing

@testable import UsageCore

/// Engines over invented sessions whose file THE TEST keeps open, as the agent
/// does. The folder comes after the engine's start, so macOS's watcher isn't
/// there: what happens below is the look's doing. Its own timer is stopped,
/// and every look gets a clock ahead of the real one: past the gate's three
/// minutes and the scan's one, without waiting for them.
@Suite("Files an agent keeps open: the engine", .serialized)
@MainActor
struct OpenFilesEngineTests {
    @MainActor
    private final class Rig {
        let root = FileManager.default.temporaryDirectory.appending(path: "open-engine-\(UUID().uuidString)")
        let engine: UsageEngine
        let codex: URL
        var open: [FileHandle] = []

        init(antigravity: AntigravityFixture? = nil) {
            codex = root.appending(path: "sessions")
            let roots = StorageScope.Roots(
                support: root.appending(path: "support"), caches: root.appending(path: "caches"))
            let provider: any UsageProvider = antigravity.map {
                AntigravityProvider(home: $0.home, userHome: $0.root, agyCandidates: [])
            } ?? CodexProvider(sessionsRoot: codex)
            engine = UsageEngine(
                provider: provider, profileID: "default",
                services: ProviderServices(
                    provider: provider, bundleID: "com.test.open", roots: roots, pollsStatus: false),
                defaults: MemorySettings(), bundleID: "com.test.open", roots: roots, host: .daemon,
                publish: { _ in })
        }

        /// The timer runs from the start; from here on the test looks itself.
        func settle() async {
            #expect(engine.openFilesTask != nil)
            engine.openFilesTask?.cancel()
            #expect(await isQuiet())
        }

        func isQuiet() async -> Bool {
            await eventually {
                self.engine.startupSettled && !self.engine.isRefreshing && !self.engine.scanThrottle.isScanning
            }
        }

        /// A look `ahead` seconds from now.
        func look(ahead: TimeInterval) async {
            await engine.lookAtOpenFiles(clock: { Date().addingTimeInterval(ahead) })
        }

        func rollout(_ name: String) -> URL { codex.appending(path: "2026/11/18/rollout-\(name).jsonl") }

        /// Opens a file for appending, new if it isn't there, and leaves it open.
        func hold(_ url: URL) throws -> FileHandle {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
            }
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            open.append(handle)
            return handle
        }

        /// Dates the last write `ahead` seconds from now, on the looks' clock.
        func date(_ url: URL, ahead: TimeInterval) throws {
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(ahead)], ofItemAtPath: url.path)
        }

        func age(_ url: URL, days: Double) throws { try date(url, ahead: -days * 86400) }

        /// The weekly percent on screen, and the tokens of all days.
        var shown: [Int?] {
            [engine.state.snapshot?.meters.first { $0.label == "Weekly" }?.percent,
             engine.activity.reduce(0) { $0 + $1.tokens }]
        }

        func tearDown() {
            for handle in open { try? handle.close() }
            engine.shutdown()
            #expect(engine.openFilesTask == nil)
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// One answer of an invented session: 1,200 tokens, and the limits.
    private func answer(_ call: Int, weekly: Int, daysAgo: Double = 0) -> Data {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let stamp = formatter.string(from: Date().addingTimeInterval(-daysAgo * 86400))
        let reset = Int(Date().addingTimeInterval(2 * 86400).timeIntervalSince1970)
        return Data("""
            {"timestamp":"\(stamp)","type":"event_msg","payload":{"type":"token_count",\
            "info":{"total_token_usage":{"input_tokens":\(1000 * call),"output_tokens":\(200 * call),\
            "total_tokens":\(1200 * call)},"last_token_usage":{"input_tokens":1000,"output_tokens":200,\
            "total_tokens":1200}},"rate_limits":{"primary":null,"secondary":{"used_percent":\(weekly),\
            "window_minutes":10080,"resets_at":\(reset)},"plan_type":"plus"}}}\n
            """.utf8)
    }

    /// After a look that found the write to `url`: the pace, the poll, the scan.
    private func expectCounted(_ url: URL, _ rig: Rig, _ comment: Comment? = nil) {
        #expect(rig.engine.cadence.lastEvidence == OpenFilesLook.written(url.path), comment)
        #expect(rig.engine.isRefreshing, comment)
        #expect(rig.engine.scanThrottle.isScanning, comment)
    }

    private func expectNothing(_ rig: Rig, evidence: Date, _ comment: Comment? = nil) {
        #expect(rig.engine.cadence.lastEvidence == evidence, comment)
        #expect(!rig.engine.isRefreshing && !rig.engine.scanThrottle.isScanning, comment)
        #expect(!rig.engine.scanThrottle.owed, comment)
    }

    @Test("a session resumed after weeks: pace, limits and tokens, while the file stays open")
    func resumed() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        await rig.settle()
        let url = rig.rollout("old")
        let file = try rig.hold(url)
        try file.write(contentsOf: answer(1, weekly: 30, daysAgo: 21))
        try rig.age(url, days: 21)
        rig.engine.refresh(.manual)
        rig.engine.scanActivity(force: true)
        #expect(await rig.isQuiet())
        #expect(rig.shown == [30, 1200])

        // Nobody works: a look changes nothing.
        let quiet = rig.engine.cadence.lastEvidence
        await rig.look(ahead: 200)
        expectNothing(rig, evidence: quiet)

        try file.write(contentsOf: answer(2, weekly: 41))
        await rig.look(ahead: 200)
        expectCounted(url, rig)
        #expect(await rig.isQuiet())
        #expect(rig.shown == [41, 2400])

        // Counted once, however often it is looked at.
        let counted = rig.engine.cadence.lastEvidence
        await rig.look(ahead: 400)
        expectNothing(rig, evidence: counted)

        try file.write(contentsOf: answer(3, weekly: 42))
        try rig.date(url, ahead: 590)
        await rig.look(ahead: 600)
        expectCounted(url, rig)
        #expect(await rig.isQuiet())
        #expect(rig.shown == [42, 3600])
    }

    @Test("a new session: macOS reports its file once, the look what follows")
    func new() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        await rig.settle()
        await rig.look(ahead: 0)
        let url = rig.rollout("new")
        let file = try rig.hold(url)
        try file.write(contentsOf: answer(1, weekly: 30))
        // What macOS's watcher calls when the file is made.
        rig.engine.noteLocalAgentActivity(now: Date().addingTimeInterval(200))
        #expect(await rig.isQuiet())
        #expect(rig.shown == [30, 1200])

        // The same write isn't counted and scanned a second time.
        let reported = rig.engine.cadence.lastEvidence
        await rig.look(ahead: 300)
        expectNothing(rig, evidence: reported)

        try file.write(contentsOf: answer(2, weekly: 35))
        try rig.date(url, ahead: 590)
        await rig.look(ahead: 600)
        expectCounted(url, rig)
        #expect(await rig.isQuiet())
        #expect(rig.shown == [35, 2400])
    }

    @Test("a file replaced under the same name, and growing while open")
    func replaced() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        await rig.settle()
        let url = rig.rollout("same")
        try rig.hold(url).write(contentsOf: answer(1, weekly: 30, daysAgo: 9))
        try rig.age(url, days: 9)
        await rig.look(ahead: 0)
        let other = rig.root.appending(path: "other.jsonl")
        let file = try rig.hold(other)
        try file.write(contentsOf: answer(1, weekly: 30, daysAgo: 9))
        #expect(rename(other.path, url.path) == 0)
        try file.write(contentsOf: answer(2, weekly: 44))
        await rig.look(ahead: 200)
        expectCounted(url, rig)
        #expect(await rig.isQuiet())
        #expect(rig.shown == [44, 2400])
    }

    @Test("a conversation database held open: its -wal counts, its -shm doesn't")
    func wal() async throws {
        let fixture = try AntigravityFixture()
        defer { fixture.tearDown() }
        let folder = fixture.home.appending(path: "conversations")
        try FileManager.default.removeItem(at: folder)
        let rig = Rig(antigravity: fixture)
        defer { rig.tearDown() }
        await rig.settle()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let first = AntigravityFixture.call(at: Date(), input: 100, output: 10)
        let id = try fixture.conversation(rows: [first], age: 20 * 86400)
        let log = folder.appending(path: "\(id).db-wal")
        let wal = try rig.hold(log)
        let index = folder.appending(path: "\(id).db-shm")
        let shm = try rig.hold(index)
        try rig.age(log, days: 20)
        let quiet = rig.engine.cadence.lastEvidence
        await rig.look(ahead: 200)
        expectNothing(rig, evidence: quiet)

        try fixture.transcript(id, rows: [first, AntigravityFixture.call(at: Date(), input: 200, output: 20, step: 2)])
        try wal.write(contentsOf: Data("page".utf8))
        await rig.look(ahead: 200)
        expectCounted(log, rig)
        #expect(await rig.isQuiet())
        #expect(rig.shown[1] == 330)

        let counted = rig.engine.cadence.lastEvidence
        try shm.write(contentsOf: Data("index".utf8))
        try rig.date(index, ahead: 390)
        await rig.look(ahead: 400)
        expectNothing(rig, evidence: counted)
    }

    @Test("the engine's own timer looks, until the engine is shut down")
    func timer() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        await rig.settle()
        let url = rig.rollout("own")
        let file = try rig.hold(url)
        rig.engine.watchOpenFiles(every: .milliseconds(20))
        try file.write(contentsOf: answer(1, weekly: 30))
        let written = try #require(OpenFilesLook.written(url.path))
        #expect(await eventually { rig.engine.cadence.lastEvidence == written })
        rig.engine.shutdown()
        try file.write(contentsOf: answer(2, weekly: 31))
        try rig.date(url, ahead: 190)
        await rig.look(ahead: 200)
        #expect(rig.engine.cadence.lastEvidence == written)
    }

    @Test("a compressed rollout no longer grows and isn't asked")
    func compressed() throws {
        let rig = Rig()
        defer { rig.tearDown() }
        let plain = rig.rollout("a")
        _ = try rig.hold(plain)
        _ = try rig.hold(plain.deletingLastPathComponent().appending(path: "rollout-b.jsonl.zst"))
        let source = CodexActivitySource(root: rig.codex, cacheDirectory: rig.root)
        #expect(source.filesKeptOpen?().map(\.lastPathComponent) == ["rollout-a.jsonl"])
    }

    @Test("only the agents that keep their files open are asked")
    func declared() {
        let home = FileManager.default.temporaryDirectory.appending(path: "nobody-\(UUID().uuidString)")
        func keepsOpen(_ provider: any UsageProvider) -> Bool {
            provider.makeLocalActivity(cacheDirectory: home)?.filesKeptOpen != nil
        }
        #expect(keepsOpen(CodexProvider(sessionsRoot: home)))
        #expect(keepsOpen(AntigravityProvider(home: home, userHome: home, agyCandidates: [])))
        // It closes its file after each write, and macOS reports it.
        #expect(!keepsOpen(ClaudeProvider().withHome(home)))
    }
}
