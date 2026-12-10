import CryptoKit
import Darwin
import Foundation
import Observation

// MediaStack updating itself from its GitHub releases. Checking is read-only and periodic; installing
// always needs a click. The installer verifies everything before it touches the running bundle, and the
// swap itself happens in a detached helper script after the app quit.

/// One published MediaStack release (GitHub `releases/latest`).
public struct AppRelease: Codable, Sendable, Equatable {
    public struct Asset: Codable, Sendable, Equatable {
        public var name: String
        public var url: URL
        public var size: Int

        public init(name: String, url: URL, size: Int) {
            self.name = name
            self.url = url
            self.size = size
        }
    }

    /// The tag without its `v` prefix; equals the app's CFBundleShortVersionString.
    public var version: String
    public var tag: String
    public var pageURL: URL?
    /// Release notes (Markdown source, shown as plain text).
    public var notes: String
    public var publishedAt: Date?
    /// `MediaStack-<version>.zip` (ditto `--keepParent`, contains MediaStack.app).
    public var app: Asset
    /// `SHA256SUMS.txt`: `<64 hex>  <file name>` per line.
    public var checksums: Asset
    /// `mediastackctl-<version>-macos-arm64.tar.gz`, when published.
    public var cli: Asset?

    public static func appAssetName(_ version: String) -> String { "MediaStack-\(version).zip" }
    public static let checksumsAssetName = "SHA256SUMS.txt"
    public static func cliAssetName(_ version: String) -> String { "mediastackctl-\(version)-macos-arm64.tar.gz" }

    /// Parses a GitHub release object.
    public static func parse(_ data: Data) throws -> AppRelease {
        struct Payload: Decodable {
            struct Asset: Decodable {
                var name: String
                var browser_download_url: URL
                var size: Int
            }
            var tag_name: String
            var html_url: URL?
            var body: String?
            var published_at: String?
            var assets: [Asset]?
        }
        let payload: Payload
        do {
            payload = try JSONDecoder().decode(Payload.self, from: data)
        } catch {
            throw AppUpdateError("GitHub answered with an unexpected release format")
        }
        let tag = payload.tag_name
        let version = tag.hasPrefix("v") || tag.hasPrefix("V") ? String(tag.dropFirst()) : tag
        guard VersionNumber(version) != nil else {
            throw AppUpdateError("the latest release tag \(tag) is not a version number")
        }
        let assets = (payload.assets ?? []).map { Asset(name: $0.name, url: $0.browser_download_url, size: $0.size) }
        func asset(_ name: String) -> Asset? { assets.first { $0.name == name } }
        guard let app = asset(appAssetName(version)) else {
            throw AppUpdateError("release \(tag) has no \(appAssetName(version)) asset")
        }
        guard let checksums = asset(checksumsAssetName) else {
            throw AppUpdateError("release \(tag) has no \(checksumsAssetName) asset")
        }
        return AppRelease(version: version, tag: tag, pageURL: payload.html_url, notes: payload.body ?? "",
                          publishedAt: payload.published_at.flatMap { ISO8601DateFormatter().date(from: $0) },
                          app: app, checksums: checksums, cli: asset(cliAssetName(version)))
    }

    /// True when `version` is newer than `current` (both may carry a `v` prefix).
    public static func isNewer(_ version: String, than current: String) -> Bool {
        guard let available = VersionNumber(version) else { return false }
        guard let installed = VersionNumber(current) else { return true }
        return available > installed
    }
}

public enum AppReleaseCheck: Sendable, Equatable {
    /// The repository has no published release (or does not exist yet).
    case noRelease
    case upToDate(AppRelease)
    case available(AppRelease)
    /// GitHub refused the check; retry after `resetAt` (unknown: nil).
    case rateLimited(resetAt: Date?)
}

public struct AppUpdateError: Error, Equatable, CustomStringConvertible {
    public var description: String
    public init(_ description: String) { self.description = description }
}

/// Reads the latest release of `repository` (`owner/name`) from the GitHub API.
public struct AppReleaseChecker: Sendable {
    public var repository: String
    public var currentVersion: String
    public var http: any HTTPClient
    public var now: @Sendable () -> Date

    public init(repository: String, currentVersion: String,
                http: any HTTPClient = URLSessionHTTPClient(timeout: .seconds(20)),
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.repository = repository
        self.currentVersion = currentVersion
        self.http = http
        self.now = now
    }

    public var latestURL: URL { URL(string: "https://api.github.com/repos/\(repository)/releases/latest")! }

    /// `releases/latest` never returns drafts or prereleases.
    public func check() async throws -> AppReleaseCheck {
        var request = URLRequest(url: latestURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("MediaStack", forHTTPHeaderField: "User-Agent")
        let response = try await http.send(request)
        switch response.status {
        case 200:
            let release = try AppRelease.parse(response.body)
            return AppRelease.isNewer(release.version, than: currentVersion) ? .available(release) : .upToDate(release)
        case 404:
            return .noRelease
        case 403, 429:
            if let reset = rateLimitReset(response) { return .rateLimited(resetAt: reset) }
            if response.status == 429 { return .rateLimited(resetAt: nil) }
            throw AppUpdateError("GitHub refused the update check (HTTP 403)")
        default:
            throw AppUpdateError("GitHub answered HTTP \(response.status) to the update check")
        }
    }

    /// `retry-after` (seconds) or, with no requests left, `x-ratelimit-reset` (epoch seconds).
    private func rateLimitReset(_ response: HTTPResponse) -> Date? {
        if let seconds = response.header("retry-after").flatMap(TimeInterval.init) {
            return now().addingTimeInterval(seconds)
        }
        if response.header("x-ratelimit-remaining") == "0",
           let epoch = response.header("x-ratelimit-reset").flatMap(TimeInterval.init) {
            return Date(timeIntervalSince1970: epoch)
        }
        return nil
    }
}

// MARK: - Installing

/// Downloads one URL to a local file (following redirects: release assets live on a CDN).
public protocol FileDownloader: Sendable {
    func download(_ url: URL, to destination: URL) async throws
}

public struct URLSessionFileDownloader: FileDownloader {
    private let session: URLSession

    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 30 * 60
        config.urlCache = nil
        session = URLSession(configuration: config)
    }

    public func download(_ url: URL, to destination: URL) async throws {
        var request = URLRequest(url: url)
        request.setValue("MediaStack", forHTTPHeaderField: "User-Agent")
        let (file, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw AppUpdateError("downloading \(url.lastPathComponent) failed (HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0))")
        }
        try FileManager.default.moveItem(at: file, to: destination)
    }
}

/// Downloads, verifies and stages a release, then hands the swap to a detached helper script.
public struct AppUpdateInstaller: Sendable {
    public enum Phase: String, Sendable, Equatable {
        case downloading, verifying, installing, relaunching

        public var title: String {
            switch self {
            case .downloading: "Downloading…"
            case .verifying: "Verifying…"
            case .installing: "Installing…"
            case .relaunching: "Relaunching…"
            }
        }
    }

    /// A verified app waiting in its staging folder.
    public struct Prepared: Sendable, Equatable {
        public var version: String
        public var stagingDirectory: URL
        public var stagedApp: URL
    }

    public struct Tools: Sendable, Equatable {
        public var ditto = "/usr/bin/ditto"
        public var codesign = "/usr/bin/codesign"
        public var security = "/usr/bin/security"
        public var xattr = "/usr/bin/xattr"
        public var bash = "/bin/bash"
        public var open = "/usr/bin/open"
        public init() {}
    }

    /// Starts `executable arguments` detached, with stdout/stderr appended to `log`.
    public typealias Launcher = @Sendable (_ executable: String, _ arguments: [String], _ log: URL) throws -> Void

    public static let localSigningIdentity = "MediaStack Local Code Signing"
    public static let appName = "MediaStack.app"

    /// The running bundle; replaced in place so the login item (SMAppService.mainApp) stays valid.
    public var currentBundle: URL
    public var bundleIdentifier: String
    /// Each install gets a fresh folder below this one.
    public var stagingRoot: URL
    public var runner: any CommandRunner
    public var downloader: any FileDownloader
    public var tools: Tools
    public var launch: Launcher

    public init(currentBundle: URL, bundleIdentifier: String,
                stagingRoot: URL = FileManager.default.temporaryDirectory.appending(path: "MediaStack-Update"),
                runner: any CommandRunner = ProcessRunner(), downloader: any FileDownloader = URLSessionFileDownloader(),
                tools: Tools = Tools(), launch: @escaping Launcher = AppUpdateInstaller.spawnDetached) {
        self.currentBundle = currentBundle
        self.bundleIdentifier = bundleIdentifier
        self.stagingRoot = stagingRoot
        self.runner = runner
        self.downloader = downloader
        self.tools = tools
        self.launch = launch
    }

    /// Private builds carry the owner's settings here; they are copied into the new version.
    public var bundledDefaults: URL { currentBundle.appending(path: "Contents/Resources/Defaults") }

    /// Why this copy cannot replace itself, or nil.
    public func replaceabilityProblem() -> String? {
        let folder = currentBundle.deletingLastPathComponent().path
        if currentBundle.path.contains("/AppTranslocation/") {
            return "macOS runs this copy from a temporary location (App Translocation). Move MediaStack.app to /Applications, open it from there, then update."
        }
        let files = FileManager.default
        // Moving the bundle out of its folder needs write access to the folder and the bundle (its `..`).
        guard files.isWritableFile(atPath: folder), files.isWritableFile(atPath: currentBundle.path) else {
            return "MediaStack cannot replace itself: \(folder) is not writable by \(NSUserName()). Download the release and replace MediaStack.app by hand."
        }
        return nil
    }

    /// Downloads and verifies `release` and stages a ready-to-run copy. Never touches the running bundle.
    public func prepare(_ release: AppRelease, progress: @Sendable (Phase) async -> Void = { _ in }) async throws -> Prepared {
        if let problem = replaceabilityProblem() { throw AppUpdateError(problem) }
        let files = FileManager.default
        let staging = stagingRoot.appending(path: "\(release.version)-\(UUID().uuidString.prefix(8))")
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        var succeeded = false
        defer { if !succeeded { try? files.removeItem(at: staging) } }

        await progress(.downloading)
        let zip = staging.appending(path: release.app.name)
        let sums = staging.appending(path: release.checksums.name)
        try await downloader.download(release.checksums.url, to: sums)
        try await downloader.download(release.app.url, to: zip)

        await progress(.verifying)
        guard let expected = Self.checksum(in: try String(contentsOf: sums, encoding: .utf8), for: release.app.name) else {
            throw AppUpdateError("\(release.checksums.name) has no checksum for \(release.app.name)")
        }
        let actual = try Self.sha256(of: zip)
        guard actual == expected else {
            throw AppUpdateError("\(release.app.name) does not match its published SHA-256; the download was discarded")
        }

        let extracted = staging.appending(path: "extracted")
        try await tool(tools.ditto, ["-x", "-k", zip.path, extracted.path], "unpacking \(release.app.name)")
        let apps = try files.contentsOfDirectory(atPath: extracted.path).filter { $0.hasSuffix(".app") }
        guard apps == [Self.appName] else {
            throw AppUpdateError("\(release.app.name) must contain exactly one \(Self.appName) (found: \(apps.isEmpty ? "none" : apps.sorted().joined(separator: ", ")))")
        }
        let app = extracted.appending(path: Self.appName)
        let info = NSDictionary(contentsOf: app.appending(path: "Contents/Info.plist")) as? [String: Any] ?? [:]
        let identifier = info["CFBundleIdentifier"] as? String
        guard identifier == bundleIdentifier else {
            throw AppUpdateError("the downloaded app is \(identifier ?? "unidentified"), not \(bundleIdentifier)")
        }
        let version = info["CFBundleShortVersionString"] as? String
        guard version == release.version else {
            throw AppUpdateError("the downloaded app reports version \(version ?? "none"), but the release is \(release.version)")
        }
        try await verifySignature(app)

        await progress(.installing)
        if files.fileExists(atPath: bundledDefaults.path) {
            let target = app.appending(path: "Contents/Resources/Defaults")
            if files.fileExists(atPath: target.path) { try files.removeItem(at: target) }
            try files.copyItem(at: bundledDefaults, to: target)
            let identity = try await signingIdentity()
            try await tool(tools.codesign, ["--force", "--options", "runtime", "--timestamp=none", "-s", identity, app.path],
                           "signing the new version")
            try await verifySignature(app)
        }
        // Best effort: a download through URLSession is normally not quarantined at all.
        _ = try? await runner.run(tools.xattr, ["-dr", "com.apple.quarantine", app.path], timeout: .seconds(60))

        succeeded = true
        return Prepared(version: release.version, stagingDirectory: staging, stagedApp: app)
    }

    /// Writes the helper script next to the staged app and starts it detached. The caller quits the app next;
    /// the script waits for `pid` to exit, swaps the bundles and relaunches.
    @discardableResult
    public func handOff(_ prepared: Prepared, waitingFor pid: Int32) throws -> URL {
        let script = prepared.stagingDirectory.appending(path: "handoff.sh")
        let text = Self.handOffScript(pid: pid, current: currentBundle, staged: prepared.stagedApp,
                                      previous: prepared.stagingDirectory.appending(path: "MediaStack.previous.app"),
                                      open: tools.open)
        try text.write(to: script, atomically: true, encoding: .utf8)
        try launch(tools.bash, [script.path], prepared.stagingDirectory.appending(path: "handoff.log"))
        return script
    }

    /// The swap: wait for the old process, move the old bundle aside, move the new one in, relaunch, and put
    /// the old bundle back (and reopen it) if any step fails.
    public static func handOffScript(pid: Int32, current: URL, staged: URL, previous: URL, open: String,
                                     waitSeconds: Int = 120) -> String {
        """
        #!/bin/bash
        # MediaStack update hand-off (generated). Runs detached after MediaStack quits.
        set -u
        PID=\(pid)
        CURRENT=\(shellQuoted(current.path))
        STAGED=\(shellQuoted(staged.path))
        PREVIOUS=\(shellQuoted(previous.path))
        OPEN=\(shellQuoted(open))
        log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }

        waited=0
        while kill -0 "$PID" 2>/dev/null; do
          if (( waited >= \(waitSeconds * 10) )); then
            log "MediaStack (pid $PID) did not quit; update cancelled"
            exit 1
          fi
          sleep 0.1
          waited=$(( waited + 1 ))
        done

        restore() {
          log "$1; restoring the previous version"
          rm -rf "$CURRENT"
          if mv "$PREVIOUS" "$CURRENT"; then
            "$OPEN" "$CURRENT"
          else
            log "could not restore $CURRENT; the previous version is at $PREVIOUS"
          fi
          exit 1
        }

        rm -rf "$PREVIOUS"
        if ! mv "$CURRENT" "$PREVIOUS"; then
          log "cannot move $CURRENT aside; update cancelled"
          "$OPEN" "$CURRENT"
          exit 1
        fi
        mv "$STAGED" "$CURRENT" || restore "cannot move the new version into place"
        "$OPEN" "$CURRENT" || restore "the new version did not launch"
        rm -rf "$PREVIOUS"
        log "MediaStack updated"

        """
    }

    /// `posix_spawn` in a new session (POSIX_SPAWN_SETSID), so the helper outlives the app.
    public static let spawnDetached: Launcher = { executable, arguments, log in
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, log.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)
        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let status = posix_spawn(&pid, executable, &actions, &attributes, argv, environ)
        guard status == 0 else {
            throw AppUpdateError("cannot start the update helper: \(String(cString: strerror(status)))")
        }
    }

    // MARK: Helpers

    /// "MediaStack Local Code Signing" when the keychain has it (listed without `-v`: the self-signed
    /// certificate is not trusted for policy checks, but codesign can use it, as in scripts/build-app.sh), else ad-hoc.
    func signingIdentity() async throws -> String {
        let result = try await runner.run(tools.security, ["find-identity", "-p", "codesigning"], timeout: .seconds(20))
        return result.status == 0 && result.stdout.contains("\"\(Self.localSigningIdentity)\"")
            ? Self.localSigningIdentity : "-"
    }

    private func verifySignature(_ app: URL) async throws {
        try await tool(tools.codesign, ["--verify", "--strict", app.path], "verifying the code signature")
    }

    private func tool(_ executable: String, _ arguments: [String], _ step: String) async throws {
        let result = try await runner.run(executable, arguments, timeout: .seconds(300))
        guard result.status == 0 else {
            let detail = (result.stderr.isEmpty ? result.stdout : result.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
            throw AppUpdateError("\(step) failed\(detail.isEmpty ? "" : ": \(detail)")")
        }
    }

    /// The lowercase hex digest listed for `file` (`<hex>  <file>` or `<hex> *<file>`).
    static func checksum(in sums: String, for file: String) -> String? {
        for line in sums.split(whereSeparator: \.isNewline) {
            let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 2 else { continue }
            var name = parts[1].trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("*") { name.removeFirst() }
            let hex = parts[0].lowercased()
            if name == file, hex.count == 64, hex.allSatisfy(\.isHexDigit) { return hex }
        }
        return nil
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func shellQuoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

// MARK: - Policy

/// Remembers the last app update check and which release was announced, across launches.
public protocol AppUpdateLedger: Sendable {
    func lastCheck() -> (date: Date, release: AppRelease?)?
    func recordCheck(_ date: Date, release: AppRelease?)
    func announcedVersion() -> String?
    func recordAnnounced(_ version: String)
}

public struct UserDefaultsAppUpdateLedger: AppUpdateLedger, @unchecked Sendable {
    private let defaults: UserDefaults
    private let checkKey = "appUpdate.lastCheck"
    private let announcedKey = "appUpdate.announcedVersion"

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private struct Saved: Codable { var date: Date; var release: AppRelease? }

    public func lastCheck() -> (date: Date, release: AppRelease?)? {
        guard let data = defaults.data(forKey: checkKey),
              let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return nil }
        return (saved.date, saved.release)
    }

    public func recordCheck(_ date: Date, release: AppRelease?) {
        if let data = try? JSONEncoder().encode(Saved(date: date, release: release)) { defaults.set(data, forKey: checkKey) }
    }

    public func announcedVersion() -> String? { defaults.string(forKey: announcedKey) }
    public func recordAnnounced(_ version: String) { defaults.set(version, forKey: announcedKey) }
}

/// UI state for MediaStack's own updates. Checks 1 minute after launch, then every 6 hours; announces each
/// release once; installs only when asked.
@MainActor @Observable
public final class AppUpdateController {
    public static let notificationIdentifier = "mediastack-app-update"
    public static let rateLimitRetry: Duration = .seconds(30 * 60)

    public let currentVersion: String
    /// Why checks are off for this copy (no `MSUpdateRepository`, a `--config` test instance, …); nil when on.
    public let disabledReason: String?
    /// The newest release seen by the last successful check.
    public private(set) var latest: AppRelease?
    /// The last successful check found no published release.
    public private(set) var noRelease = false
    public private(set) var lastChecked: Date?
    public private(set) var checking = false
    public private(set) var checkError: String?
    /// GitHub rate-limited the last check (a note, not an error); the previous answer stays visible.
    public private(set) var rateLimitNote: String?
    public private(set) var phase: AppUpdateInstaller.Phase?
    public private(set) var installError: String?

    private let checker: AppReleaseChecker?
    private let installer: AppUpdateInstaller?
    private let notifier: any Notifier
    private let ledger: any AppUpdateLedger
    private let now: @Sendable () -> Date
    private var loop: Task<Void, Never>?

    public init(currentVersion: String, checker: AppReleaseChecker?, installer: AppUpdateInstaller?,
                notifier: any Notifier = NoNotifier(), ledger: any AppUpdateLedger = UserDefaultsAppUpdateLedger(),
                disabledReason: String? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.currentVersion = currentVersion
        self.checker = checker
        self.installer = installer
        self.notifier = notifier
        self.ledger = ledger
        self.now = now
        self.disabledReason = disabledReason ?? (checker == nil ? "Update checks are off for this copy." : nil)
        if self.disabledReason == nil, let saved = ledger.lastCheck() {
            lastChecked = saved.date
            latest = saved.release
            noRelease = saved.release == nil
        }
    }

    public var enabled: Bool { disabledReason == nil }

    /// The release to offer, when newer than this copy.
    public var availableUpdate: AppRelease? {
        guard let latest, AppRelease.isNewer(latest.version, than: currentVersion) else { return nil }
        return latest
    }

    public var installing: Bool { phase != nil }

    public func start(firstDelay: Duration = .seconds(60), every interval: Duration = .seconds(6 * 3600)) {
        guard enabled else { return }
        loop?.cancel()
        loop = Task { [weak self] in
            try? await Task.sleep(for: firstDelay)
            while !Task.isCancelled {
                guard let self else { return }
                let result = await self.checkNow()
                var delay = interval
                if case .rateLimited(let reset) = result {
                    delay = reset.map { .seconds(min(max($0.timeIntervalSince(self.now()), 60), 6 * 3600)) }
                        ?? Self.rateLimitRetry
                }
                try? await Task.sleep(for: delay)
            }
        }
    }

    public func stop() {
        loop?.cancel()
        loop = nil
    }

    /// One check; announces a newer release the first time it is seen.
    @discardableResult
    public func checkNow() async -> AppReleaseCheck? {
        guard let checker, !checking else { return nil }
        checking = true
        defer { checking = false }
        let result: AppReleaseCheck
        do {
            result = try await checker.check()
        } catch {
            checkError = String(describing: error)
            return nil
        }
        checkError = nil
        let date = now()
        switch result {
        case .rateLimited(let reset):
            rateLimitNote = "GitHub is rate-limiting update checks"
                + (reset.map { "; MediaStack retries after \($0.formatted(date: .omitted, time: .shortened))" } ?? "; retrying in 30 minutes")
            return result
        case .noRelease:
            latest = nil
            noRelease = true
        case .upToDate(let release), .available(let release):
            latest = release
            noRelease = false
        }
        rateLimitNote = nil
        lastChecked = date
        ledger.recordCheck(date, release: latest)
        if case .available(let release) = result, ledger.announcedVersion() != release.version {
            ledger.recordAnnounced(release.version)
            await notifier.post(identifier: Self.notificationIdentifier, title: "MediaStack \(release.version) is available",
                                body: "You have \(currentVersion). Install it from the MediaStack menu or Settings › General.")
        }
        return result
    }

    /// Downloads, verifies and stages the available release, then starts the hand-off helper.
    /// Returns true when the caller must quit the app now so the helper can swap and relaunch.
    public func install(waitingFor pid: Int32 = ProcessInfo.processInfo.processIdentifier) async -> Bool {
        guard let installer, let release = availableUpdate, phase == nil else { return false }
        installError = nil
        phase = .downloading
        do {
            let prepared = try await installer.prepare(release) { step in
                await self.setPhase(step)
            }
            phase = .relaunching
            try installer.handOff(prepared, waitingFor: pid)
            return true
        } catch {
            phase = nil
            installError = String(describing: error)
            return false
        }
    }

    /// Why installing is impossible for this copy (not writable, translocated), or nil.
    public var installProblem: String? { installer?.replaceabilityProblem() }

    private func setPhase(_ step: AppUpdateInstaller.Phase) { phase = step }
}
