import Foundation

public enum PlexLinkError: Error, Equatable, CustomStringConvertible {
    case plexRunning
    case quitTimedOut
    case commandFailed(String)

    public var description: String {
        switch self {
        case .plexRunning:
            "Quit Plex first: its data folder cannot be linked while Plex is running"
        case .quitTimedOut:
            "Plex did not quit"
        case .commandFailed(let message):
            message
        }
    }
}

public enum PlexLinkOutcome: Sendable, Equatable {
    case unchanged
    /// The link did not exist and was created.
    case linked
    /// A real folder (or file) was moved aside, never deleted, then replaced by the link.
    case movedExistingData(aside: URL)
    /// A symlink to somewhere else was replaced.
    case replacedSymlink(previous: String)
}

/// Keeps Plex's data folder inside the portable config folder:
/// `~/Library/Application Support/Plex Media Server` becomes a symlink to
/// `<config>/plex/Plex Media Server`, and the preferences plist travels with the folder.
public struct PlexLink: Sendable {
    public static let defaultBundleID = "com.plexapp.plexmediaserver"
    public static let applicationPath = "/Applications/Plex Media Server.app"

    public var runner: any CommandRunner
    public var apps: any RunningAppLookup
    public var tools: StatusChecker.Tools
    public var bundleID: String
    public var homeDirectory: URL
    public var defaultsBinary: String
    public var now: @Sendable () -> Date
    /// How long to wait for Plex to quit.
    public var appQuitTimeout: Duration

    public init(runner: any CommandRunner = ProcessRunner(),
                apps: any RunningAppLookup = WorkspaceAppLookup(),
                tools: StatusChecker.Tools = .init(),
                bundleID: String = PlexLink.defaultBundleID,
                homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
                defaultsBinary: String = "/usr/bin/defaults",
                now: @escaping @Sendable () -> Date = { Date() },
                appQuitTimeout: Duration = .seconds(20)) {
        self.runner = runner
        self.apps = apps
        self.tools = tools
        self.bundleID = bundleID
        self.homeDirectory = homeDirectory
        self.defaultsBinary = defaultsBinary
        self.now = now
        self.appQuitTimeout = appQuitTimeout
    }

    public var isPlexInstalled: Bool {
        FileManager.default.fileExists(atPath: Self.applicationPath)
    }

    public var isPlexRunning: Bool {
        apps.runningApp(bundleID: bundleID) != nil
    }

    /// `~/Library/Application Support/Plex Media Server`.
    public var plexDataLink: URL {
        homeDirectory.appending(path: "Library/Application Support/Plex Media Server")
    }

    /// `<config>/plex/Plex Media Server`.
    public func plexDataTarget(configFolder: URL) -> URL {
        configFolder.appending(path: "plex/Plex Media Server")
    }

    /// `<config>/plex/Preferences.plist`.
    public func preferencesURL(configFolder: URL) -> URL {
        configFolder.appending(path: "plex/Preferences.plist")
    }

    /// True when the home data link points at this config folder (export sync runs only then).
    public func isPlexDataLinked(to configFolder: URL) -> Bool {
        let link = plexDataLink
        guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) else {
            return false
        }
        let target = plexDataTarget(configFolder: configFolder).resolvingSymlinksInPath().path
        let resolved = URL(fileURLWithPath: destination, relativeTo: link.deletingLastPathComponent())
            .resolvingSymlinksInPath().path
        return resolved == target || resolved.hasPrefix(target + "/")
    }

    // MARK: Link

    /// Makes the Plex data folder live inside the config folder. Existing data is moved aside
    /// with a timestamp; it is never deleted. Refuses while Plex is running if anything must change.
    @discardableResult
    public func link(configFolder: URL) throws -> PlexLinkOutcome {
        let files = FileManager.default
        let target = plexDataTarget(configFolder: configFolder)
        try files.createDirectory(at: target, withIntermediateDirectories: true)

        let link = plexDataLink
        let linkParent = link.deletingLastPathComponent()
        let targetPath = target.resolvingSymlinksInPath().path

        if let destination = try? files.destinationOfSymbolicLink(atPath: link.path) {
            let resolved = URL(fileURLWithPath: destination, relativeTo: linkParent)
                .resolvingSymlinksInPath().path
            if resolved == targetPath { return .unchanged }
            try requirePlexNotRunning()
            try files.removeItem(at: link)
            try files.createSymbolicLink(at: link, withDestinationURL: target)
            return .replacedSymlink(previous: destination)
        }

        if files.fileExists(atPath: link.path) {
            try requirePlexNotRunning()
            let aside = uniqueAsideURL(for: link, at: now())
            try files.moveItem(at: link, to: aside)
            try files.createSymbolicLink(at: link, withDestinationURL: target)
            return .movedExistingData(aside: aside)
        }

        try requirePlexNotRunning()
        try files.createDirectory(at: linkParent, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: link, withDestinationURL: target)
        return .linked
    }

    // MARK: Preferences

    /// Imports `<config>/plex/Preferences.plist` only when the local Plex domain is missing or empty.
    @discardableResult
    public func importPreferencesIfMissing(configFolder: URL) async throws -> Bool {
        let preferences = preferencesURL(configFolder: configFolder)
        guard FileManager.default.fileExists(atPath: preferences.path) else { return false }
        let current = try await runner.run(defaultsBinary, ["read", bundleID], timeout: .seconds(10))
        let compact = current.stdout.filter { !$0.isWhitespace }
        let missingOrEmpty = current.status != 0 || compact.isEmpty || compact == "{}" || compact == "()"
        guard missingOrEmpty else { return false }
        if isPlexRunning { throw PlexLinkError.plexRunning }
        let result = try await runner.run(defaultsBinary, ["import", bundleID, preferences.path], timeout: .seconds(30))
        guard result.status == 0 else {
            throw PlexLinkError.commandFailed("defaults import: \(Self.message(result))")
        }
        return true
    }

    /// Exports the local Plex domain into `<config>/plex/Preferences.plist` (0600) when it changed.
    /// Returns false when the domain is missing or the file is already identical.
    @discardableResult
    public func exportPreferencesIfChanged(configFolder: URL) async throws -> Bool {
        let result = try await runner.run(defaultsBinary, ["export", bundleID, "-"], timeout: .seconds(30))
        guard result.status == 0 else { return false }
        let data = Data(result.stdout.utf8)
        guard !data.isEmpty else { return false }
        let destination = preferencesURL(configFolder: configFolder)
        if let existing = try? Data(contentsOf: destination), existing == data { return false }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: destination, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        return true
    }

    // MARK: App

    public func quitPlex() async throws {
        guard isPlexRunning else { return }
        let result = try await runner.run(
            tools.osascript, ["-e", "tell application id \"\(bundleID)\" to quit"], timeout: .seconds(30))
        guard result.status == 0 else {
            throw PlexLinkError.commandFailed("osascript: \(Self.message(result))")
        }
        let deadline = ContinuousClock.now + appQuitTimeout
        while isPlexRunning {
            guard ContinuousClock.now < deadline else { throw PlexLinkError.quitTimedOut }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    public func startPlex() async throws {
        guard !isPlexRunning else { return }
        let result = try await runner.run(tools.open, ["-g", "-b", bundleID], timeout: .seconds(30))
        guard result.status == 0 else {
            throw PlexLinkError.commandFailed("open: \(Self.message(result))")
        }
    }

    // MARK: Helpers

    private func requirePlexNotRunning() throws {
        if isPlexRunning { throw PlexLinkError.plexRunning }
    }

    /// `Plex Media Server.before-mediastack-<yyyyMMdd-HHmmss>`, numbered if that name exists.
    private func uniqueAsideURL(for url: URL, at date: Date) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let base = url.deletingLastPathComponent()
            .appending(path: "\(url.lastPathComponent).before-mediastack-\(formatter.string(from: date))")
        var candidate = base
        var suffix = 2
        while itemExists(candidate) {
            candidate = URL(fileURLWithPath: "\(base.path)-\(suffix)")
            suffix += 1
        }
        return candidate
    }

    private func itemExists(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
            || FileManager.default.fileExists(atPath: url.path)
    }

    private static func message(_ result: CommandResult) -> String {
        [result.stderr, result.stdout]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? "exit status \(result.status)"
    }
}
