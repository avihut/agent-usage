import Foundation

/// The clock and the hands of `OpenFilesLook`.
extension UsageEngine {
    /// Once a minute, for an agent that keeps its files open; any other gets
    /// no timer at all.
    func watchOpenFiles(every spacing: Duration = .seconds(OpenFilesLook.spacing)) {
        openFilesTask?.cancel()
        openFilesTask = nil
        guard localActivity?.filesKeptOpen != nil else { return }
        // Its priority is the look's too, which it waits for.
        openFilesTask = Task(priority: EngineWork.heavy) { @MainActor [weak self] in
            while true {
                do { try await Task.sleep(for: spacing, tolerance: spacing / 10) } catch { return }
                guard let self, !self.isShutDown else { return }
                await self.lookAtOpenFiles()
            }
        }
    }

    func lookAtOpenFiles(clock: @escaping @Sendable () -> Date = { Date() }) async {
        guard !isShutDown, let files = localActivity?.filesKeptOpen else { return }
        let asked = openFiles
        let answer = await Task.detached(priority: EngineWork.heavy) {
            asked.ask(files, clock: clock)
        }.value
        guard !isShutDown else { return }
        let now = clock()
        guard let write = openFiles.land(answer, asked: asked, now: now) else { return }
        noteLocalAgentActivity(writtenAt: write, now: now)
    }
}
