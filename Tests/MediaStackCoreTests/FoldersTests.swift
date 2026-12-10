import Foundation
import Synchronization
import Testing
@testable import MediaStackCore

@Suite struct FoldersTests {
    private func temp() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "mediastack-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func relocatorRefusesNonEmptyDestination() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appending(path: "old")
        let new = root.appending(path: "new")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: new, withIntermediateDirectories: true)
        try "x".write(to: new.appending(path: "file"), atomically: true, encoding: .utf8)
        let stack = StackConfig.defaults(dataRoot: "/data")
        let runner = ScriptedRunner { _, _ in CommandResult(status: 0) }
        let relocator = StackRelocator(runner: runner, tools: testTools, apps: NeverRunningApps(), homeDirectory: root)
        await #expect(throws: RelocatorError.self) {
            try await relocator.moveConfigFolder(from: old, to: new, stack: stack, copy: false)
        }
    }

    @Test func relocatorCommandSequence() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appending(path: "old")
        let new = root.appending(path: "new")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: old.appending(path: "plex/Plex Media Server"), withIntermediateDirectories: true)
        // symlink in temp home
        let home = root.appending(path: "home")
        let support = home.appending(path: "Library/Application Support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let plexLink = support.appending(path: "Plex Media Server")
        try FileManager.default.createSymbolicLink(at: plexLink, withDestinationURL: old.appending(path: "plex/Plex Media Server"))
        let storedBox = StoredBox()

        let stack = StackConfig.defaults(dataRoot: "/data")
        let runner = ScriptedRunner { _, _ in CommandResult(status: 0) }
        let relocator = StackRelocator(runner: runner, tools: testTools, apps: NeverRunningApps(), homeDirectory: home,
                                       storeConfig: { storedBox.value = $0 })
        try await relocator.moveConfigFolder(from: old, to: new, stack: stack, copy: false, log: { _ in })

        #expect(FileManager.default.fileExists(atPath: new.path))
        #expect(storedBox.value == new)
        // symlink re-pointed
        let dest = try FileManager.default.destinationOfSymbolicLink(atPath: plexLink.path)
        #expect(dest == new.appending(path: "plex/Plex Media Server").path)
        let calls = runner.calls.withLock { $0 }
        #expect(calls.first?.contains("stop") == true)
        #expect(calls.last?.contains("up") == true || calls.contains(where: { $0.contains(" up ") }))
    }

    /// Creates a temp Plex-like DB; returns its URL.
    private func makeLibrary(in root: URL, _ rows: [(table: String, value: String)]) throws -> URL {
        let db = root.appending(path: "lib.db")
        var sql = "CREATE TABLE section_locations (id INTEGER PRIMARY KEY, root_path TEXT);\n"
            + "CREATE TABLE media_parts (id INTEGER PRIMARY KEY, file TEXT);\n"
        for row in rows {
            let column = row.table == "section_locations" ? "root_path" : "file"
            sql += "INSERT INTO \(row.table) (\(column)) VALUES ('\(row.value.replacingOccurrences(of: "'", with: "''"))');\n"
        }
        _ = try sqlite(db, sql)
        return db
    }

    private func sqlite(_ db: URL, _ sql: String) throws -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [db.path, sql]
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        process.waitUntilExit()
        return CommandResult(status: process.terminationStatus,
                             stdout: String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                             stderr: String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    /// Runs only sqlite3 for real; Plex quit/open are recorded and act on `plex`, never on the real app.
    private func runner(plex: FakePlex, failSQL: Bool = false) -> ScriptedRunner {
        ScriptedRunner { executable, arguments in
            switch executable {
            case "/usr/bin/sqlite3":
                if failSQL, arguments.last?.hasPrefix("BEGIN") == true { return CommandResult(status: 1, stderr: "injected failure") }
                return try self.sqlite(URL(fileURLWithPath: arguments[0]), arguments[1])
            case testTools.osascript: plex.running.withLock { $0 = false }
            case testTools.open: plex.running.withLock { $0 = true }
            default: Issue.record("unexpected command \(executable)")
            }
            return CommandResult(status: 0)
        }
    }

    @Test func remapperRewritesOnlyExactPrefixesAndRestartsPlex() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try makeLibrary(in: root, [
            ("section_locations", "/old/Medias/Movies"), ("section_locations", "/old/MediasX/Movies"),
            ("section_locations", "/OLD/Medias/Movies"), ("media_parts", "/old/Medias/Movies/x_1%.mkv"),
            ("media_parts", "/old_Medias/y.mkv"), ("media_parts", "/old/Medias"),
        ])
        let plex = FakePlex(running: true)
        let commands = runner(plex: plex)
        let remapper = PlexLibraryRemapper(runner: commands, tools: testTools, apps: plex, sqliteBinary: "/usr/bin/sqlite3")
        try await remapper.remap(database: db, oldPrefix: "/old/Medias", newPrefix: "/new/Médias")

        let rows = try sqlite(db, "SELECT root_path FROM section_locations ORDER BY id; SELECT file FROM media_parts ORDER BY id;")
            .stdout.split(separator: "\n").map(String.init)
        #expect(rows == ["/new/Médias/Movies", "/old/MediasX/Movies", "/OLD/Medias/Movies",
                         "/new/Médias/Movies/x_1%.mkv", "/old_Medias/y.mkv", "/new/Médias"])
        let calls = commands.calls.withLock { $0 }
        #expect(calls.first?.hasPrefix(testTools.osascript) == true)
        #expect(calls.last?.hasPrefix(testTools.open) == true)
        #expect(plex.running.withLock { $0 })
    }

    @Test func remapperRestoresTheBackupOnFailure() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try makeLibrary(in: root, [("section_locations", "/old/Medias/Movies")])
        let plex = FakePlex(running: false)
        let remapper = PlexLibraryRemapper(runner: runner(plex: plex, failSQL: true), tools: testTools, apps: plex,
                                           sqliteBinary: "/usr/bin/sqlite3")
        await #expect(throws: RelocatorError.self) {
            try await remapper.remap(database: db, oldPrefix: "/old/Medias", newPrefix: "/new/Medias")
        }
        #expect(try sqlite(db, "SELECT root_path FROM section_locations;").stdout == "/old/Medias/Movies\n")
    }
}

struct NeverRunningApps: RunningAppLookup { func runningApp(bundleID: String) -> (pid: Int32, launchDate: Date?)? { nil } }
final class StoredBox: @unchecked Sendable { var value: URL? }

/// A Plex that the fake runner's quit/open commands stop and start.
final class FakePlex: RunningAppLookup, Sendable {
    let running: Mutex<Bool>
    init(running: Bool) { self.running = Mutex(running) }
    func runningApp(bundleID: String) -> (pid: Int32, launchDate: Date?)? { running.withLock { $0 } ? (1, nil) : nil }
}
