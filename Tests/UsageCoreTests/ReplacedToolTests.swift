import Foundation
import Testing

@testable import UsageCore

/// The built `usage-cli` and `usaged`, started while their folder is out of
/// reach — what the app being replaced does to them. Opening the settings
/// crashes there (`AppDefaults.isReachable`), so they end first.
///
/// No race: a program started by a relative path, below a folder that can't be
/// searched, never has a main bundle. And neither run can start an engine or
/// write a setting, whichever way it goes: `prices` only reads, and
/// `run-isolated` with no folder to run in ends by itself.
///
/// The words are chosen to hold WHEN the tools ask, too. A command that asks any
/// later than its first line prints its version and ends with 0; an engine that
/// asks after it looked at its arguments misses `--root` and ends with 2.
@Suite("Tools whose folder is gone") struct ReplacedToolTests {
    @Test("a command says so in one line and ends with 27, before it does anything else",
          arguments: [["prices", "--json", "--digest", "/dev/null"], ["--version"]])
    func command(_ words: [String]) async throws {
        let ended = try await run("usage-cli", words)
        #expect(ended.termination == .exited(27))
        #expect(ended.stdout.isEmpty)
        #expect(String(decoding: ended.stderr, as: UTF8.self) == "[usage-cli] \(AppDefaults.unreachable)\n")
    }

    @Test("the engine's program ends before its first setting")
    func engine() async throws {
        let ended = try await run("usaged", ["run-isolated"])
        #expect(ended.termination == .exited(1))
        #expect(ended.stdout.isEmpty)
        #expect(String(decoding: ended.stderr, as: UTF8.self) == "[usaged] \(AppDefaults.unreachable)\n")
    }

    /// Starts a copy of the built tool from a folder that is locked once the
    /// shell stands in it. `env`, because the shell's own `exec` would look the
    /// tool up by its full path.
    private func run(_ tool: String, _ arguments: [String]) async throws -> AgentCommandResult {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "replaced-\(UUID().uuidString)")
        let locked = root.appending(path: "locked")
        try files.createDirectory(at: locked.appending(path: "in"), withIntermediateDirectories: true)
        defer {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
            try? files.removeItem(at: root)
        }
        try files.copyItem(at: products().appending(path: tool), to: locked.appending(path: "in/\(tool)"))
        // The limit only ends a hang. Nothing is judged by it.
        return await SpawnedCommandRunner().run(AgentCommandInvocation(
            executable: URL(filePath: "/bin/sh"),
            arguments: ["-c", #"cd "$0/in" && chmod 000 "$0" && exec /usr/bin/env "./$@""#, locked.path, tool] + arguments,
            environment: ["PATH": "/usr/bin:/bin"], timeout: 180))
    }

    /// The folder this test run's own build put the tools in, somewhere above
    /// the fixtures — `swift test` builds every product, whatever the
    /// configuration and the build folder.
    private func products() throws -> URL {
        let start = Bundle.module.bundleURL
        var folder = start
        while folder.path != "/" {
            folder.deleteLastPathComponent()
            if ["usage-cli", "usaged"].allSatisfy({
                FileManager.default.isExecutableFile(atPath: folder.appending(path: $0).path)
            }) { return folder }
        }
        Issue.record("no built usage-cli and usaged in any folder above \(start.path): build the whole package first")
        throw CocoaError(.fileNoSuchFile)
    }
}
