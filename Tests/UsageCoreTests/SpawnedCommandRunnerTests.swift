import Darwin
import Foundation
import Testing

@testable import UsageCore

/// The real runner, against system binaries only (`/bin/sh`, `/bin/sleep`,
/// `/usr/bin/env`) — never an agent's CLI.
@Suite("Spawned command runner")
struct SpawnedCommandRunnerTests {
    let runner = SpawnedCommandRunner()

    func sh(
        _ script: String, timeout: TimeInterval = 60, environment: [String: String] = [:],
        cwd: String = "/", stdoutCap: Int = 256 * 1024
    ) async -> AgentCommandResult {
        await runner.run(AgentCommandInvocation(
            executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
            environment: environment, workingDirectory: cwd, timeout: timeout,
            stdoutCap: stdoutCap))
    }

    func text(_ data: Data) -> String { String(data: data, encoding: .utf8) ?? "" }

    /// How long the processes that the children start would go on by themselves:
    /// much longer than any run here, on a busy machine too.
    let sleep: TimeInterval = 120

    /// Whether the `/bin/sleep` whose pid this run printed was killed: gone,
    /// once launchd has reaped it, before it could have ended by itself.
    /// `begun` is a time before the run.
    func wasKilled(_ result: AgentCommandResult, begun: ContinuousClock.Instant) async throws -> Bool {
        let pid = try #require(pid_t(text(result.stdout).trimmingCharacters(in: .newlines)))
        while kill(pid, 0) == 0 {
            guard ContinuousClock.now < begun + .seconds(sleep - 1) else {
                kill(pid, SIGKILL)
                return false
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        return ContinuousClock.now < begun + .seconds(sleep)
    }

    @Test("output, errors and the exit status come back as they were")
    func basics() async {
        let result = await sh("echo out; echo err >&2; exit 3")
        #expect(result.termination == .exited(3))
        #expect(text(result.stdout) == "out\n")
        #expect(text(result.stderr) == "err\n")
    }

    @Test("the child gets exactly the environment and folder it was given")
    func isolation() async throws {
        let env = await runner.run(AgentCommandInvocation(
            executable: URL(fileURLWithPath: "/usr/bin/env"), arguments: [],
            environment: ["ONLY": "this"], timeout: 60))
        #expect(text(env.stdout) == "ONLY=this\n")
        let pwd = await sh("/bin/pwd", cwd: "/usr/bin")
        #expect(text(pwd.stdout) == "/usr/bin\n")
        let root = await sh("/bin/pwd")
        #expect(text(root.stdout) == "/\n")
    }

    @Test("stdin is /dev/null, and no other descriptor of ours reaches the child")
    func descriptors() async throws {
        let path = FileManager.default.temporaryDirectory
            .appending(path: "fd-probe-\(UUID().uuidString)").path
        FileManager.default.createFile(atPath: path, contents: Data("x".utf8))
        defer { try? FileManager.default.removeItem(atPath: path) }
        // Deliberately without O_CLOEXEC, and well clear of 0–3 (ls itself
        // opens fd 3 to read the listing).
        let raw = open(path, O_RDONLY)
        let fd = dup2(raw, 77)
        close(raw)
        try #require(fd == 77)
        defer { close(fd) }
        let result = await sh("ls /dev/fd; read line && echo got-input")
        let listed = Set(text(result.stdout).split(separator: "\n").map(String.init))
        #expect(!listed.contains(String(fd)))
        #expect(listed.isSuperset(of: ["0", "1", "2"]))
        #expect(!listed.contains("got-input"))
    }

    /// 2026-11-22: a utility clamp (priority 20) starved the quota probe's
    /// CLI past its timeout on a saturated Mac. The child runs unclamped —
    /// at whatever priority any child of this process gets. Judged against
    /// a baseline child spawned without the runner, because a clamp on the
    /// test process itself (`taskpolicy -c utility`, `-b`) reaches every
    /// child whatever the runner does.
    @Test("the child runs as any child of the host would — never below it")
    func unclamped() async throws {
        let script = "/bin/ps -o pri= -p $$"
        let baseline = Process()
        baseline.executableURL = URL(fileURLWithPath: "/bin/sh")
        baseline.arguments = ["-c", script]
        let pipe = Pipe()
        baseline.standardOutput = pipe
        try baseline.run()
        baseline.waitUntilExit()
        let host = try #require(Int(text(pipe.fileHandleForReading.readDataToEndOfFile())
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        let result = await sh(script)
        let child = try #require(Int(text(result.stdout).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(child >= host)
        // An unclamped host's children run above utility's 20.
        if host > 20 { #expect(child > 20) }
    }

    @Test("a timeout terminates the whole process group, and reaps it")
    func timeout() async throws {
        // Half a second is enough for the shell to say whom it started, except
        // on a busy machine: then it gets longer.
        for limit in [0.5, 5, 30] {
            let begun = ContinuousClock.now
            let result = await sh("/bin/sleep \(Int(sleep)) & echo $!; wait", timeout: limit)
            #expect(result.termination == .timedOut)
            if result.stdout.isEmpty, limit < 30 { continue }
            #expect(result.duration < sleep)
            #expect(try await wasKilled(result, begun: begun))
            break
        }
    }

    @Test("a grandchild holding stdout open can't stall the result, nor outlive the run")
    func grandchildHoldsOutput() async throws {
        let begun = ContinuousClock.now
        let result = await sh("/bin/sleep \(Int(sleep)) & echo $!")
        #expect(result.termination == .exited(0))
        #expect(result.duration < sleep)
        #expect(try await wasKilled(result, begun: begun))
    }

    @Test("a clean exit's status survives the group kill")
    func cleanExitStatus() async {
        let result = await sh("exit 3")
        #expect(result.termination == .exited(3))
    }

    @Test("output past its cap is a failure, and stops the run")
    func overflow() async {
        let result = await runner.run(AgentCommandInvocation(
            executable: URL(fileURLWithPath: "/usr/bin/yes"), arguments: [],
            environment: [:], timeout: 60, stdoutCap: 1000))
        // Not `timedOut`: it was over as soon as the cap was passed.
        #expect(result.termination == .outputOverflow)
    }

    @Test("a missing executable is a launch failure, not a crash")
    func missing() async {
        let result = await runner.run(AgentCommandInvocation(
            executable: URL(fileURLWithPath: "/nonexistent/agy"), arguments: [],
            environment: [:], timeout: 10))
        #expect(result.termination == .launchFailed(ENOENT))
    }

    @Test("a child killed by a signal says so")
    func signaled() async {
        let result = await sh("kill -9 $$")
        #expect(result.termination == .signaled(SIGKILL))
    }
}
