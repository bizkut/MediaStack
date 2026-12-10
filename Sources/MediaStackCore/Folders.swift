import Foundation

public struct StackRelocator: Sendable {
    public var runner: any CommandRunner
    public var tools: StatusChecker.Tools
    public var apps: any RunningAppLookup
    public var homeDirectory: URL
    public var storeConfig: @Sendable (URL) -> Void

    public init(runner: any CommandRunner = ProcessRunner(),
                tools: StatusChecker.Tools = .init(),
                apps: any RunningAppLookup = WorkspaceAppLookup(),
                homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
                storeConfig: @escaping @Sendable (URL) -> Void = { ConfigLocation.store($0) }) {
        self.runner = runner
        self.tools = tools
        self.apps = apps
        self.homeDirectory = homeDirectory
        self.storeConfig = storeConfig
    }

    public func moveConfigFolder(from old: URL, to new: URL, stack: StackConfig,
                                 copy: Bool = false,
                                 log: @Sendable (String) -> Void = { _ in }) async throws {
        // Refuse a non-empty destination.
        if FileManager.default.fileExists(atPath: new.path) {
            if !StackSeeder.isEmpty(new) {
                throw RelocatorError("destination is not empty: \(new.path)")
            }
        } else {
            try FileManager.default.createDirectory(at: new.deletingLastPathComponent(), withIntermediateDirectories: true)
        }

        let bundleID = stack.plex?.bundleID ?? "com.plexapp.plexmediaserver"
        let wasRunning = apps.runningApp(bundleID: bundleID) != nil

        // Quit Plex if running (its data lives in config/plex).
        if wasRunning {
            try await quitApp(bundleID: bundleID)
        }

        var moved = false
        do {
            // Stop the stack.
            let composeFile = old.appending(path: StackConfig.composeFileName).path
            try await run(tools.docker, ["compose", "-p", stack.projectName, "-f", composeFile, "stop"],
                          timeout: .seconds(300))

            // Move (or copy) the folder.
            if copy {
                try await run("/usr/bin/ditto", [old.path, new.path], timeout: .seconds(600))
            } else {
                try FileManager.default.moveItem(at: old, to: new)
            }
            moved = true

            // Re-point the Plex Media Server symlink if it points into the old folder.
            let link = homeDirectory.appending(path: "Library/Application Support/Plex Media Server")
            if let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) {
                if dest.hasPrefix(old.path) {
                    try? FileManager.default.removeItem(at: link)
                    let target = new.appending(path: "plex/Plex Media Server")
                    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
                }
            }

            // Store the new location.
            storeConfig(new)

            // Bring the stack back up.
            let newCompose = new.appending(path: StackConfig.composeFileName).path
            try await run(tools.docker, ["compose", "-p", stack.projectName, "-f", newCompose, "up", "-d"],
                          timeout: .seconds(300))

            if wasRunning {
                try await openApp(bundleID: bundleID)
            }
        } catch {
            if !moved {
                // Restart the old stack.
                let composeFile = old.appending(path: StackConfig.composeFileName).path
                _ = try? await runner.run(tools.docker,
                                          ["compose", "-p", stack.projectName, "-f", composeFile, "up", "-d"],
                                          timeout: .seconds(300))
            }
            throw error
        }
    }

    public func changeDataFolders(new: StackConfig, previous: StackConfig, configFolder: URL,
                                 log: @Sendable (String) -> Void = { _ in }) async throws {
        // Validate roots.
        func requireDir(_ path: String) throws {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                throw RelocatorError("folder does not exist: \(path)")
            }
        }
        func requireSubfolders(_ root: String) throws {
            try requireDir(root)
            for sub in ["Medias", "Downloads"] {
                var isDir: ObjCBool = false
                let p = (root as NSString).appendingPathComponent(sub)
                guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue else {
                    throw RelocatorError("missing \(sub) under \(root)")
                }
            }
        }
        if let mr = new.mediaRoot, let dr = new.downloadsRoot {
            try requireDir(mr); try requireDir(dr)
        } else {
            try requireSubfolders(new.dataRoot)
        }

        // Save config + compose.
        try new.save(to: configFolder)
        try new.writeCompose(to: configFolder)

        // Recreate data-mounting containers.
        let composeFile = configFolder.appending(path: StackConfig.composeFileName).path
        try await run(tools.docker, ["compose", "-p", new.projectName, "-f", composeFile, "up", "-d"],
                      timeout: .seconds(300))

        // Remap Plex library prefixes for media location changes (only where this folder holds Plex's library).
        let oldMedia = previous.mediaRoot ?? (previous.dataRoot as NSString).appendingPathComponent("Medias")
        let newMedia = new.mediaRoot ?? (new.dataRoot as NSString).appendingPathComponent("Medias")
        let dbPath = configFolder.appending(path: "plex/Plex Media Server/Plug-in Support/Databases/com.plexapp.plugins.library.db")
        if oldMedia != newMedia, let plex = new.plex, plex.enabled, FileManager.default.fileExists(atPath: dbPath.path) {
            let remapper = PlexLibraryRemapper(runner: runner, tools: tools, apps: apps, bundleID: plex.bundleID)
            try await remapper.remap(database: dbPath, oldPrefix: oldMedia, newPrefix: newMedia)
            log("Plex library paths moved from \(oldMedia) to \(newMedia)")
        }
    }

    private func run(_ executable: String, _ arguments: [String], timeout: Duration) async throws {
        let result = try await runner.run(executable, arguments, timeout: timeout)
        guard result.status == 0 else {
            let message = [result.stderr, result.stdout]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? "exit status \(result.status)"
            throw RelocatorError("\(executable): \(message)")
        }
    }

    private func quitApp(bundleID: String) async throws {
        if apps.runningApp(bundleID: bundleID) == nil { return }
        _ = try? await runner.run(tools.osascript, ["-e", "tell application id \"\(bundleID)\" to quit"], timeout: .seconds(30))
        let deadline = ContinuousClock.now + .seconds(20)
        while apps.runningApp(bundleID: bundleID) != nil {
            guard ContinuousClock.now < deadline else { throw RelocatorError("\(bundleID) did not quit") }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    private func openApp(bundleID: String) async throws {
        try await run(tools.open, ["-g", "-b", bundleID], timeout: .seconds(30))
    }
}

public struct PlexLibraryRemapper: Sendable {
    public var runner: any CommandRunner
    public var tools: StatusChecker.Tools
    public var apps: any RunningAppLookup
    public var bundleID: String
    public var sqliteBinary: String

    public init(runner: any CommandRunner = ProcessRunner(),
                tools: StatusChecker.Tools = .init(),
                apps: any RunningAppLookup = WorkspaceAppLookup(),
                bundleID: String = "com.plexapp.plexmediaserver",
                sqliteBinary: String? = nil) {
        self.runner = runner
        self.tools = tools
        self.apps = apps
        self.bundleID = bundleID
        if let sqliteBinary {
            self.sqliteBinary = sqliteBinary
        } else {
            let plexPath = "/Applications/Plex Media Server.app/Contents/MacOS/Plex SQLite"
            self.sqliteBinary = FileManager.default.isExecutableFile(atPath: plexPath) ? plexPath : "/usr/bin/sqlite3"
        }
    }

    /// Rewrites library paths under `oldPrefix` to `newPrefix` (exact, case-sensitive prefix on a `/` boundary).
    public func remap(database db: URL, oldPrefix: String, newPrefix: String) async throws {
        if oldPrefix == newPrefix { return }
        let wasRunning = apps.runningApp(bundleID: bundleID) != nil
        if wasRunning {
            _ = try? await runner.run(tools.osascript, ["-e", "tell application id \"\(bundleID)\" to quit"], timeout: .seconds(30))
            let deadline = ContinuousClock.now + .seconds(20)
            while apps.runningApp(bundleID: bundleID) != nil {
                guard ContinuousClock.now < deadline else { throw RelocatorError("\(bundleID) did not quit") }
                try await Task.sleep(for: .milliseconds(200))
            }
        }

        let backup = db.deletingLastPathComponent().appending(path: db.lastPathComponent + ".mediastack-backup")
        do {
            // Backup via SQLite .backup
            let backupResult = try await runner.run(sqliteBinary, [db.path, ".backup \(backup.path)"], timeout: .seconds(120))
            guard backupResult.status == 0 else { throw RelocatorError("backup failed") }

            // Exact prefix test with SQLite's own lengths: LIKE would treat `_`/`%` in paths as wildcards and
            // ignore ASCII case; Swift's count (grapheme clusters) can differ from SQLite's (characters).
            let old = sqlQuote(oldPrefix)
            let new = sqlQuote(newPrefix)
            func rewrite(_ table: String, _ column: String) -> String {
                """
                UPDATE \(table) SET \(column) = \(new) || substr(\(column), length(\(old)) + 1)
                WHERE \(column) = \(old) OR substr(\(column), 1, length(\(old)) + 1) = \(old) || '/';
                """
            }
            let sql = "BEGIN IMMEDIATE;\n\(rewrite("section_locations", "root_path"))\n\(rewrite("media_parts", "file"))\nCOMMIT;"
            let result = try await runner.run(sqliteBinary, [db.path, sql], timeout: .seconds(120))
            guard result.status == 0 else { throw RelocatorError(result.stderr.isEmpty ? result.stdout : result.stderr) }

            // Verify integrity.
            let check = try await runner.run(sqliteBinary, [db.path, "PRAGMA integrity_check;"], timeout: .seconds(120))
            let out = check.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard out.lowercased().contains("ok") else {
                throw RelocatorError("integrity check failed: \(out)")
            }
        } catch {
            // Restore backup if present.
            if FileManager.default.fileExists(atPath: backup.path) {
                try? FileManager.default.removeItem(at: db)
                try? FileManager.default.copyItem(at: backup, to: db)
            }
            if wasRunning {
                _ = try? await runner.run(tools.open, ["-g", "-b", bundleID], timeout: .seconds(30))
            }
            throw error
        }

        if wasRunning {
            _ = try? await runner.run(tools.open, ["-g", "-b", bundleID], timeout: .seconds(30))
        }
    }

    private func sqlQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "''") + "'"
    }
}

public struct RelocatorError: Error, Equatable, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}
