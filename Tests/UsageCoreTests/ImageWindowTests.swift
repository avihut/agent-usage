import Foundation
import Testing

/// The disk image's window (scripts/image-window.swift): what the script writes
/// is read back and held to the numbers of the design, written out here. That
/// the finished image carries it is scripts/verify-app.sh's to check, and that
/// Finder agrees takes a look at the real window.
@Suite struct ImageWindowTests {
    @Test func theWindowIsReadBackAsDesigned() throws {
        let window = try Window()
        defer { window.remove() }
        let folder = try window.folder("image")
        #expect(try window.run("check", folder).status == 1, "an empty folder has no window")

        #expect(try window.run("picture", folder.appending(path: ".background.tiff")).status == 0)
        #expect(try window.run("layout", folder).status == 0)
        let read = try window.run("check", folder)
        #expect(read.status == 0)
        #expect(read.output == """
        window: 640 x 360, icons only
        AgentUsage.app: 193, 128
        Applications: 447, 128
        picture: .background.tiff, found

        """)
    }

    @Test func aLayoutThatIsNotThisImagesIsRefused() throws {
        let window = try Window()
        defer { window.remove() }
        let folder = try window.folder("image")
        let layout = folder.appending(path: ".DS_Store")
        let picture = folder.appending(path: ".background.tiff")
        #expect(try window.run("layout", folder).output.contains("nothing to point to"))
        _ = try window.run("picture", picture)
        _ = try window.run("layout", folder)
        let written = try Data(contentsOf: layout)

        // The same two files in another place: its picture is not the one named.
        let other = try window.folder("other")
        try FileManager.default.copyItem(at: picture, to: other.appending(path: ".background.tiff"))
        try written.write(to: other.appending(path: ".DS_Store"))
        #expect(try window.run("check", other).output.contains("not the one beside it"))

        // Whose home it is stays unsaid: the answer lands in a public log.
        try (written + Data("/Users/somebody/".utf8)).write(to: layout)
        let traced = try window.run("check", folder)
        #expect(traced.status == 1)
        #expect(traced.output.contains("home folder"))
        #expect(!traced.output.contains("somebody"))

        for damaged in [Data(), written.prefix(3000), written.prefix(4200)] {
            try damaged.write(to: layout)
            let answer = try window.run("check", folder)
            #expect(answer.status == 1)
            #expect(answer.output.contains("damaged"))
        }
    }
}

/// The script, compiled once per test into a folder of its own: interpreting it
/// anew for every question would take most of the time.
private struct Window {
    let work: URL

    init() throws {
        work = FileManager.default.temporaryDirectory.appending(path: "image-window-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "scripts/image-window.swift")
        let built = try Self.launch("/usr/bin/xcrun", [
            "swiftc", "-warnings-as-errors", "-o", work.appending(path: "image-window").path, script.path,
        ])
        try #require(built.status == 0, "\(built.output)")
    }

    func remove() { try? FileManager.default.removeItem(at: work) }

    func folder(_ name: String) throws -> URL {
        let folder = work.appending(path: name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    func run(_ command: String, _ target: URL) throws -> (status: Int32, output: String) {
        try Self.launch(work.appending(path: "image-window").path, [command, target.path])
    }

    private static func launch(_ tool: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(filePath: tool)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self))
    }
}
