import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import MediaStackCore

private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
private let latestURL = "https://api.github.com/repos/bizkut/MediaStack/releases/latest"
private let assetBase = "https://github.com/bizkut/MediaStack/releases/download"

private func releaseJSON(tag: String = "v0.3.0", assets: [String]? = nil, notes: String = "Fixes things.\n- one") -> Data {
    let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
    let names = assets ?? ["MediaStack-\(version).zip", "mediastackctl-\(version)-macos-arm64.tar.gz", "SHA256SUMS.txt"]
    let assetJSON = names.enumerated().map { index, name in
        #"{"name":"\#(name)","size":\#(1000 + index),"browser_download_url":"\#(assetBase)/\#(tag)/\#(name)"}"#
    }
    let object: [String: Any] = [
        "tag_name": tag, "html_url": "https://github.com/bizkut/MediaStack/releases/tag/\(tag)",
        "body": notes, "published_at": "2026-12-01T10:00:00Z", "draft": false, "prerelease": false,
        "assets": try! JSONSerialization.jsonObject(with: Data("[\(assetJSON.joined(separator: ","))]".utf8)),
    ]
    return try! JSONSerialization.data(withJSONObject: object)
}

private func release(_ version: String = "0.3.0") -> AppRelease { try! AppRelease.parse(releaseJSON(tag: "v\(version)")) }

private func githubChecker(current: String, _ response: HTTPResponse) -> (AppReleaseChecker, FakeHTTP) {
    let http = FakeHTTP { _ in response }
    return (AppReleaseChecker(repository: "bizkut/MediaStack", currentVersion: current, http: http, now: { fixedNow }), http)
}

@Suite struct AppReleaseParsingTests {
    @Test func parsesTagNotesDateAndAssets() throws {
        let parsed = try AppRelease.parse(releaseJSON())
        #expect(parsed.version == "0.3.0")
        #expect(parsed.tag == "v0.3.0")
        #expect(parsed.notes == "Fixes things.\n- one")
        #expect(parsed.pageURL?.absoluteString == "https://github.com/bizkut/MediaStack/releases/tag/v0.3.0")
        #expect(parsed.publishedAt == ISO8601DateFormatter().date(from: "2026-12-01T10:00:00Z"))
        #expect(parsed.app == AppRelease.Asset(name: "MediaStack-0.3.0.zip",
                                               url: URL(string: "\(assetBase)/v0.3.0/MediaStack-0.3.0.zip")!, size: 1000))
        #expect(parsed.cli?.name == "mediastackctl-0.3.0-macos-arm64.tar.gz")
        #expect(parsed.checksums.url.absoluteString == "\(assetBase)/v0.3.0/SHA256SUMS.txt")
        #expect(parsed.checksums.size == 1002)
    }

    @Test func missingAppZipOrChecksumsIsAnError() {
        #expect(throws: AppUpdateError("release v0.3.0 has no MediaStack-0.3.0.zip asset")) {
            try AppRelease.parse(releaseJSON(assets: ["SHA256SUMS.txt"]))
        }
        #expect(throws: AppUpdateError("release v0.3.0 has no SHA256SUMS.txt asset")) {
            try AppRelease.parse(releaseJSON(assets: ["MediaStack-0.3.0.zip"]))
        }
        // A zip for another version does not count.
        #expect(throws: AppUpdateError("release v0.3.0 has no MediaStack-0.3.0.zip asset")) {
            try AppRelease.parse(releaseJSON(assets: ["MediaStack-0.2.0.zip", "SHA256SUMS.txt"]))
        }
    }

    @Test func cliTarballIsOptional() throws {
        #expect(try AppRelease.parse(releaseJSON(assets: ["MediaStack-0.3.0.zip", "SHA256SUMS.txt"])).cli == nil)
    }

    @Test func nonVersionTagIsRejected() {
        #expect(throws: AppUpdateError("the latest release tag nightly is not a version number")) {
            try AppRelease.parse(releaseJSON(tag: "nightly"))
        }
    }

    @Test func versionComparison() {
        #expect(AppRelease.isNewer("0.3.0", than: "0.2.0"))
        #expect(AppRelease.isNewer("v0.10.0", than: "0.9.9"))
        #expect(AppRelease.isNewer("1.0", than: "v0.9"))
        #expect(!AppRelease.isNewer("0.2.0", than: "0.2.0"))
        #expect(!AppRelease.isNewer("v0.2", than: "0.2.0"))
        #expect(!AppRelease.isNewer("0.1.9", than: "0.2.0"))
    }
}

@Suite struct AppReleaseCheckerTests {
    @Test func newerReleaseIsAvailableAndRequestIsTheLatestEndpoint() async throws {
        let (checker, http) = githubChecker(current: "0.2.0", HTTPResponse(status: 200, body: releaseJSON(tag: "v0.3.0")))
        let result = try await checker.check()
        #expect(result == .available(release("0.3.0")))
        let request = try #require(http.requests.withLock { $0.first })
        #expect(request.url?.absoluteString == latestURL)
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "MediaStack")
    }

    @Test func sameOrOlderReleaseIsUpToDate() async throws {
        let same = githubChecker(current: "0.3.0", HTTPResponse(status: 200, body: releaseJSON(tag: "v0.3.0"))).0
        #expect(try await same.check() == .upToDate(release("0.3.0")))
        let older = githubChecker(current: "0.4.1", HTTPResponse(status: 200, body: releaseJSON(tag: "v0.3.0"))).0
        #expect(try await older.check() == .upToDate(release("0.3.0")))
        // A tag without `v` works too.
        let plain = githubChecker(current: "0.2.0", HTTPResponse(status: 200, body: releaseJSON(tag: "0.3.0"))).0
        guard case .available(let found) = try await plain.check() else { Issue.record("expected available"); return }
        #expect(found.version == "0.3.0")
    }

    @Test func notFoundMeansNoRelease() async throws {
        let checker = githubChecker(current: "0.2.0", HTTPResponse(status: 404, body: Data(#"{"message":"Not Found"}"#.utf8))).0
        #expect(try await checker.check() == .noRelease)
    }

    @Test func rateLimitUsesResetOrRetryAfter() async throws {
        let primary = githubChecker(current: "0.2.0", HTTPResponse(status: 403, headers: [
            "X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1800000900",
        ])).0
        #expect(try await primary.check() == .rateLimited(resetAt: Date(timeIntervalSince1970: 1_800_000_900)))
        let secondary = githubChecker(current: "0.2.0", HTTPResponse(status: 429, headers: ["Retry-After": "120"])).0
        #expect(try await secondary.check() == .rateLimited(resetAt: fixedNow.addingTimeInterval(120)))
        let bare429 = githubChecker(current: "0.2.0", HTTPResponse(status: 429)).0
        #expect(try await bare429.check() == .rateLimited(resetAt: nil))
    }

    @Test func forbiddenWithoutRateLimitHeadersIsAnError() async {
        let checker = githubChecker(current: "0.2.0", HTTPResponse(status: 403, headers: ["X-RateLimit-Remaining": "42"])).0
        await #expect(throws: AppUpdateError("GitHub refused the update check (HTTP 403)")) { try await checker.check() }
        let server = githubChecker(current: "0.2.0", HTTPResponse(status: 502)).0
        await #expect(throws: AppUpdateError("GitHub answered HTTP 502 to the update check")) { try await server.check() }
    }
}

// MARK: - Installer

/// Serves downloads from memory and records what was fetched.
private final class FakeDownloader: FileDownloader {
    let files: [URL: Data]
    let fetched = Mutex<[String]>([])
    init(_ files: [URL: Data]) { self.files = files }

    func download(_ url: URL, to destination: URL) async throws {
        fetched.withLock { $0.append(url.lastPathComponent) }
        guard let data = files[url] else { throw AppUpdateError("no such file \(url)") }
        try data.write(to: destination)
    }
}

private func sha256Hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

private func writeApp(at app: URL, identifier: String, version: String, marker: String = "") throws {
    let contents = app.appending(path: "Contents")
    try FileManager.default.createDirectory(at: contents.appending(path: "Resources"), withIntermediateDirectories: true)
    let plist: [String: Any] = ["CFBundleIdentifier": identifier, "CFBundleShortVersionString": version]
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        .write(to: contents.appending(path: "Info.plist"))
    try Data(marker.utf8).write(to: app.appending(path: "marker"))
}

/// A temp folder with an installed MediaStack.app and a staging root.
private struct Sandbox {
    let root: URL
    var applications: URL { root.appending(path: "Applications") }
    var bundle: URL { applications.appending(path: "MediaStack.app") }
    var staging: URL { root.appending(path: "staging") }

    init(privateBuild: Bool = false) throws {
        root = FileManager.default.temporaryDirectory.appending(path: "mediastack-appupdate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "Applications"), withIntermediateDirectories: true)
        try writeApp(at: root.appending(path: "Applications/MediaStack.app"), identifier: "local.media.MediaStack",
                     version: "0.2.0", marker: "old")
        if privateBuild {
            let defaults = root.appending(path: "Applications/MediaStack.app/Contents/Resources/Defaults")
            try FileManager.default.createDirectory(at: defaults.appending(path: "radarr"), withIntermediateDirectories: true)
            try Data("<Config/>".utf8).write(to: defaults.appending(path: "radarr/config.xml"))
        }
    }

    func cleanUp() {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: applications.path)
        try? FileManager.default.removeItem(at: root)
    }
}

private let zipBytes = Data("zip-bytes".utf8)

/// Downloads for release 0.3.0 whose checksum file lists `checksum` for the zip (default: the right one).
private func downloads(_ release: AppRelease, checksum: String? = nil) -> FakeDownloader {
    let sums = "\(sha256Hex(Data("other".utf8)))  \(release.cli!.name)\n\(checksum ?? sha256Hex(zipBytes))  \(release.app.name)\n"
    return FakeDownloader([release.app.url: zipBytes, release.checksums.url: Data(sums.utf8)])
}

/// Fake tools: `ditto -x -k` unpacks the given app; codesign/security/xattr answer as configured.
private func tools(extract identifier: String = "local.media.MediaStack", version: String = "0.3.0",
                   extraApp: Bool = false, verifyStatus: Int32 = 0, identities: String = "") -> ScriptedRunner {
    ScriptedRunner { executable, arguments in
        switch executable {
        case "/usr/bin/ditto":
            let destination = URL(fileURLWithPath: arguments[3])
            try writeApp(at: destination.appending(path: "MediaStack.app"), identifier: identifier, version: version, marker: "new")
            if extraApp {
                try writeApp(at: destination.appending(path: "Other.app"), identifier: identifier, version: version)
            }
            return CommandResult(status: 0)
        case "/usr/bin/codesign":
            if arguments.first == "--verify" {
                return CommandResult(status: verifyStatus, stderr: verifyStatus == 0 ? "" : "invalid signature")
            }
            return CommandResult(status: 0)
        case "/usr/bin/security":
            return CommandResult(status: 0, stdout: identities)
        case "/usr/bin/xattr":
            return CommandResult(status: 0)
        default:
            Issue.record("unexpected tool \(executable)")
            return CommandResult(status: 127)
        }
    }
}

/// Commands handed to the detached launcher.
private final class Launches: Sendable {
    let calls = Mutex<[[String]]>([])
}

private func installer(_ sandbox: Sandbox, runner: ScriptedRunner, downloader: FakeDownloader,
                       launched: Launches? = nil) -> AppUpdateInstaller {
    AppUpdateInstaller(currentBundle: sandbox.bundle, bundleIdentifier: "local.media.MediaStack",
                       stagingRoot: sandbox.staging, runner: runner, downloader: downloader,
                       launch: { executable, arguments, _ in launched?.calls.withLock { $0.append([executable] + arguments) } })
}

private func stagedFolders(_ sandbox: Sandbox) -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: sandbox.staging.path)) ?? []
}

private func marker(_ app: URL) -> String? {
    (try? String(contentsOf: app.appending(path: "marker"), encoding: .utf8))
}

@Suite struct AppUpdateInstallerTests {
    @Test func publicBuildIsDownloadedVerifiedAndStaged() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        let runner = tools()
        let downloader = downloads(release())
        let phases = Mutex<[AppUpdateInstaller.Phase]>([])
        let prepared = try await installer(sandbox, runner: runner, downloader: downloader)
            .prepare(release()) { phase in phases.withLock { $0.append(phase) } }
        let staging = prepared.stagingDirectory.path
        #expect(prepared.stagedApp.path == "\(staging)/extracted/MediaStack.app")
        #expect(downloader.fetched.withLock { $0 } == ["SHA256SUMS.txt", "MediaStack-0.3.0.zip"])
        #expect(runner.calls.withLock { $0 } == [
            "/usr/bin/ditto -x -k \(staging)/MediaStack-0.3.0.zip \(staging)/extracted",
            "/usr/bin/codesign --verify --strict \(staging)/extracted/MediaStack.app",
            "/usr/bin/xattr -dr com.apple.quarantine \(staging)/extracted/MediaStack.app",
        ])
        #expect(phases.withLock { $0 } == [.downloading, .verifying, .installing])
        #expect(marker(prepared.stagedApp) == "new")
        #expect(marker(sandbox.bundle) == "old")
        #expect(!FileManager.default.fileExists(atPath: prepared.stagedApp.appending(path: "Contents/Resources/Defaults").path))
    }

    @Test func checksumMismatchAbortsBeforeExtracting() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        let runner = tools()
        await #expect(throws: AppUpdateError("MediaStack-0.3.0.zip does not match its published SHA-256; the download was discarded")) {
            try await installer(sandbox, runner: runner, downloader: downloads(release(), checksum: String(repeating: "a", count: 64)))
                .prepare(release())
        }
        #expect(runner.calls.withLock { $0 }.isEmpty)
        #expect(stagedFolders(sandbox).isEmpty)
        #expect(marker(sandbox.bundle) == "old")
    }

    @Test func missingChecksumLineAborts() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        let rel = release()
        let downloader = FakeDownloader([rel.app.url: zipBytes, rel.checksums.url: Data("\(sha256Hex(zipBytes))  other.zip\n".utf8)])
        let runner = tools()
        await #expect(throws: AppUpdateError("SHA256SUMS.txt has no checksum for MediaStack-0.3.0.zip")) {
            try await installer(sandbox, runner: runner, downloader: downloader).prepare(rel)
        }
        #expect(runner.calls.withLock { $0 }.isEmpty)
    }

    @Test func wrongBundleIdentifierIsRefused() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        let runner = tools(extract: "com.example.Evil")
        await #expect(throws: AppUpdateError("the downloaded app is com.example.Evil, not local.media.MediaStack")) {
            try await installer(sandbox, runner: runner, downloader: downloads(release())).prepare(release())
        }
        #expect(runner.calls.withLock { $0 }.count == 1) // ditto only: never signed or verified
        #expect(stagedFolders(sandbox).isEmpty)
        #expect(marker(sandbox.bundle) == "old")
    }

    @Test func wrongVersionIsRefused() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        await #expect(throws: AppUpdateError("the downloaded app reports version 0.2.9, but the release is 0.3.0")) {
            try await installer(sandbox, runner: tools(version: "0.2.9"), downloader: downloads(release())).prepare(release())
        }
        #expect(stagedFolders(sandbox).isEmpty)
    }

    @Test func secondAppInTheZipIsRefused() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        await #expect(throws: AppUpdateError("MediaStack-0.3.0.zip must contain exactly one MediaStack.app (found: MediaStack.app, Other.app)")) {
            try await installer(sandbox, runner: tools(extraApp: true), downloader: downloads(release())).prepare(release())
        }
    }

    @Test func failingCodeSignatureIsRefused() async throws {
        let sandbox = try Sandbox(privateBuild: true)
        defer { sandbox.cleanUp() }
        let runner = tools(verifyStatus: 1)
        await #expect(throws: AppUpdateError("verifying the code signature failed: invalid signature")) {
            try await installer(sandbox, runner: runner, downloader: downloads(release())).prepare(release())
        }
        // Refused before Defaults were copied or anything was re-signed.
        #expect(!runner.calls.withLock { $0 }.contains { $0.contains("--force") || $0.hasPrefix("/usr/bin/security") })
        #expect(stagedFolders(sandbox).isEmpty)
    }

    @Test func privateBuildCopiesDefaultsAndSignsWithTheLocalIdentity() async throws {
        let sandbox = try Sandbox(privateBuild: true)
        defer { sandbox.cleanUp() }
        let runner = tools(identities: """
              1) 0123456789ABCDEF0123456789ABCDEF01234567 "MediaStack Local Code Signing" (CSSMERR_TP_NOT_TRUSTED)
                 1 identities found
            """)
        let prepared = try await installer(sandbox, runner: runner, downloader: downloads(release())).prepare(release())
        let app = prepared.stagedApp.path
        #expect(Array(runner.calls.withLock { $0 }.dropFirst()) == [
            "/usr/bin/codesign --verify --strict \(app)",
            "/usr/bin/security find-identity -p codesigning",
            "/usr/bin/codesign --force --options runtime --timestamp=none -s MediaStack Local Code Signing \(app)",
            "/usr/bin/codesign --verify --strict \(app)",
            "/usr/bin/xattr -dr com.apple.quarantine \(app)",
        ])
        let copied = try String(contentsOf: prepared.stagedApp.appending(path: "Contents/Resources/Defaults/radarr/config.xml"),
                                encoding: .utf8)
        #expect(copied == "<Config/>")
    }

    @Test func privateBuildSignsAdHocWithoutTheIdentity() async throws {
        let sandbox = try Sandbox(privateBuild: true)
        defer { sandbox.cleanUp() }
        let runner = tools(identities: "     0 identities found\n")
        let prepared = try await installer(sandbox, runner: runner, downloader: downloads(release())).prepare(release())
        #expect(runner.calls.withLock { $0 }.contains(
            "/usr/bin/codesign --force --options runtime --timestamp=none -s - \(prepared.stagedApp.path)"))
    }

    @Test func readOnlyApplicationsFolderIsRefusedBeforeDownloading() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: sandbox.applications.path)
        let downloader = downloads(release())
        do {
            _ = try await installer(sandbox, runner: tools(), downloader: downloader).prepare(release())
            Issue.record("expected a refusal")
        } catch let error as AppUpdateError {
            #expect(error.description.hasPrefix("MediaStack cannot replace itself: \(sandbox.applications.path) is not writable"))
        }
        #expect(downloader.fetched.withLock { $0 }.isEmpty)
    }

    @Test func handOffWritesTheScriptAndLaunchesItWithBash() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        let launched = Launches()
        let subject = installer(sandbox, runner: tools(), downloader: downloads(release()), launched: launched)
        let prepared = try await subject.prepare(release())
        let script = try subject.handOff(prepared, waitingFor: 4242)
        #expect(script == prepared.stagingDirectory.appending(path: "handoff.sh"))
        #expect(launched.calls.withLock { $0 } == [["/bin/bash", script.path]])
        let text = try String(contentsOf: script, encoding: .utf8)
        #expect(text.contains("PID=4242\n"))
        #expect(text.contains("CURRENT='\(sandbox.bundle.path)'\n"))
        #expect(text.contains("STAGED='\(prepared.stagedApp.path)'\n"))
        #expect(text.contains("PREVIOUS='\(prepared.stagingDirectory.path)/MediaStack.previous.app'\n"))
        #expect(text.contains("OPEN='/usr/bin/open'\n"))
    }
}

// MARK: - Hand-off script

@Suite(.serialized) struct HandOffScriptTests {
    @Test func scriptWaitsSwapsRelaunchesAndRestores() {
        let text = AppUpdateInstaller.handOffScript(pid: 99, current: URL(fileURLWithPath: "/Applications/MediaStack.app"),
                                                    staged: URL(fileURLWithPath: "/tmp/s/MediaStack.app"),
                                                    previous: URL(fileURLWithPath: "/tmp/s/MediaStack.previous.app"),
                                                    open: "/usr/bin/open")
        #expect(text.hasPrefix("#!/bin/bash\n"))
        #expect(text.contains("while kill -0 \"$PID\" 2>/dev/null; do"))
        #expect(text.contains("if ! mv \"$CURRENT\" \"$PREVIOUS\"; then"))
        #expect(text.contains("mv \"$STAGED\" \"$CURRENT\" || restore \"cannot move the new version into place\""))
        #expect(text.contains("\"$OPEN\" \"$CURRENT\" || restore \"the new version did not launch\""))
        #expect(text.contains("if mv \"$PREVIOUS\" \"$CURRENT\"; then"))
    }

    @Test func pathsWithQuotesAreShellQuoted() {
        #expect(AppUpdateInstaller.shellQuoted("/Users/o'neil/Apps") == #"'/Users/o'\''neil/Apps'"#)
    }

    /// A folder with the installed app, a staged app and a fake `open` that logs its calls
    /// (failing the first `failFirst` calls) and whether `pid` was still alive when it ran.
    private struct Run {
        let root: URL
        var current: URL { root.appending(path: "Applications/MediaStack.app") }
        var staged: URL { root.appending(path: "staging/MediaStack.app") }
        var previous: URL { root.appending(path: "staging/MediaStack.previous.app") }
        var openLog: URL { root.appending(path: "open.log") }
        var log: URL { root.appending(path: "staging/handoff.log") }

        init(stageNewApp: Bool = true, failFirst: Int, pid: Int32) throws {
            root = FileManager.default.temporaryDirectory.appending(path: "mediastack-handoff-\(UUID().uuidString)")
            try writeApp(at: root.appending(path: "Applications/MediaStack.app"), identifier: "local.media.MediaStack",
                         version: "0.2.0", marker: "old")
            try FileManager.default.createDirectory(at: root.appending(path: "staging"), withIntermediateDirectories: true)
            if stageNewApp {
                try writeApp(at: root.appending(path: "staging/MediaStack.app"), identifier: "local.media.MediaStack",
                             version: "0.3.0", marker: "new")
            }
            let fakeOpen = root.appending(path: "fake-open")
            try """
                #!/bin/bash
                n=$(wc -l < '\(openLog.path)' 2>/dev/null || echo 0)
                if kill -0 \(pid) 2>/dev/null; then alive=alive; else alive=gone; fi
                echo "$1 $(cat "$1/marker") $alive" >> '\(openLog.path)'
                (( n < \(failFirst) )) && exit 1
                exit 0

                """.write(to: fakeOpen, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeOpen.path)
        }

        /// Runs the generated script through the real detached launcher and waits for it to finish
        /// (a wrapper appends `exit N` to the log when the script ends).
        func execute(pid: Int32, waitSeconds: Int = 10) async throws -> String {
            let script = root.appending(path: "staging/handoff.sh")
            try AppUpdateInstaller.handOffScript(pid: pid, current: current, staged: staged, previous: previous,
                                                 open: root.appending(path: "fake-open").path, waitSeconds: waitSeconds)
                .write(to: script, atomically: true, encoding: .utf8)
            try AppUpdateInstaller.spawnDetached("/bin/bash", ["-c", #"/bin/bash "$0"; echo "exit $?""#, script.path], log)
            for _ in 0..<150 {
                let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
                if text.contains("exit ") { return text }
                try await Task.sleep(for: .milliseconds(100))
            }
            Issue.record("hand-off script did not finish: \((try? String(contentsOf: log, encoding: .utf8)) ?? "no log")")
            return ""
        }

        func openCalls() -> [String] {
            ((try? String(contentsOf: openLog, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
    }

    /// The PID of a `sleep` that is not our child (re-parented to launchd, so it is reaped when it exits).
    private func shortLivedPID(seconds: String = "0.6") throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", "/bin/sleep \(seconds) </dev/null >/dev/null 2>&1 & echo $!"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return try #require(Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    @Test func swapsAfterTheProcessExitsAndRelaunchesTheNewVersion() async throws {
        let pid = try shortLivedPID()
        let run = try Run(failFirst: 0, pid: pid)
        defer { try? FileManager.default.removeItem(at: run.root) }
        let log = try await run.execute(pid: pid)
        #expect(log.contains("MediaStack updated"))
        #expect(log.hasSuffix("exit 0\n"))
        #expect(marker(run.current) == "new")
        #expect(!FileManager.default.fileExists(atPath: run.staged.path))
        #expect(!FileManager.default.fileExists(atPath: run.previous.path))
        // Opened once, the new copy, only after the old process was gone.
        #expect(run.openCalls() == ["\(run.current.path) new gone"])
    }

    @Test func failedLaunchRestoresAndReopensThePreviousVersion() async throws {
        let pid = try shortLivedPID()
        let run = try Run(failFirst: 1, pid: pid)
        defer { try? FileManager.default.removeItem(at: run.root) }
        let log = try await run.execute(pid: pid)
        #expect(log.contains("the new version did not launch; restoring the previous version"))
        #expect(log.hasSuffix("exit 1\n"))
        #expect(marker(run.current) == "old")
        #expect(!FileManager.default.fileExists(atPath: run.previous.path))
        #expect(run.openCalls() == ["\(run.current.path) new gone", "\(run.current.path) old gone"])
    }

    @Test func failedMoveRestoresThePreviousVersion() async throws {
        let pid = try shortLivedPID()
        let run = try Run(stageNewApp: false, failFirst: 0, pid: pid)
        defer { try? FileManager.default.removeItem(at: run.root) }
        let log = try await run.execute(pid: pid)
        #expect(log.contains("cannot move the new version into place; restoring the previous version"))
        #expect(marker(run.current) == "old")
        #expect(run.openCalls() == ["\(run.current.path) old gone"])
    }

    @Test func processThatNeverQuitsCancelsTheUpdate() async throws {
        let pid = try shortLivedPID(seconds: "5")
        let run = try Run(failFirst: 0, pid: pid)
        defer {
            kill(pid, SIGTERM)
            try? FileManager.default.removeItem(at: run.root)
        }
        let log = try await run.execute(pid: pid, waitSeconds: 1)
        #expect(log.contains("MediaStack (pid \(pid)) did not quit; update cancelled"))
        #expect(marker(run.current) == "old")
        #expect(marker(run.staged) == "new")
        #expect(run.openCalls().isEmpty)
    }
}

// MARK: - Policy

private final class AppUpdateNotifierSpy: Notifier {
    let posts = Mutex<[String]>([])
    func post(identifier: String, title: String, body: String, image: Data?) async {
        posts.withLock { $0.append("\(identifier): \(title)") }
    }
}

private final class MemoryAppUpdateLedger: AppUpdateLedger {
    let state = Mutex<(check: (Date, AppRelease?)?, announced: String?)>((nil, nil))
    init(check: (Date, AppRelease?)? = nil) { state.withLock { $0.check = check } }
    func lastCheck() -> (date: Date, release: AppRelease?)? { state.withLock { $0.check.map { ($0.0, $0.1) } } }
    func recordCheck(_ date: Date, release: AppRelease?) { state.withLock { $0.check = (date, release) } }
    func announcedVersion() -> String? { state.withLock { $0.announced } }
    func recordAnnounced(_ version: String) { state.withLock { $0.announced = version } }
}

/// GitHub answers with whatever `latest` holds at the time of the request.
private final class SwitchableGitHub: @unchecked Sendable {
    let response = Mutex(HTTPResponse(status: 404))
    lazy var http = FakeHTTP { [unowned self] _ in self.response.withLock { $0 } }
    func serve(_ tag: String) { response.withLock { $0 = HTTPResponse(status: 200, body: releaseJSON(tag: tag)) } }
}

@MainActor @Suite struct AppUpdateControllerTests {
    private func controller(_ github: SwitchableGitHub, notifier: AppUpdateNotifierSpy, ledger: MemoryAppUpdateLedger,
                            installer: AppUpdateInstaller? = nil) -> AppUpdateController {
        AppUpdateController(currentVersion: "0.2.0",
                            checker: AppReleaseChecker(repository: "bizkut/MediaStack", currentVersion: "0.2.0",
                                                       http: github.http, now: { fixedNow }),
                            installer: installer, notifier: notifier, ledger: ledger, now: { fixedNow })
    }

    @Test func notifiesOncePerRelease() async {
        let github = SwitchableGitHub()
        let notifier = AppUpdateNotifierSpy()
        let ledger = MemoryAppUpdateLedger()
        let subject = controller(github, notifier: notifier, ledger: ledger)
        github.serve("v0.3.0")
        await subject.checkNow()
        await subject.checkNow()
        #expect(subject.availableUpdate?.version == "0.3.0")
        #expect(notifier.posts.withLock { $0 } == ["mediastack-app-update: MediaStack 0.3.0 is available"])
        // A relaunch (new controller, same ledger) does not announce it again.
        let relaunched = controller(github, notifier: notifier, ledger: ledger)
        #expect(relaunched.availableUpdate?.version == "0.3.0")
        #expect(relaunched.lastChecked == fixedNow)
        await relaunched.checkNow()
        #expect(notifier.posts.withLock { $0 }.count == 1)
        github.serve("v0.4.0")
        await relaunched.checkNow()
        #expect(notifier.posts.withLock { $0 }.last == "mediastack-app-update: MediaStack 0.4.0 is available")
        #expect(notifier.posts.withLock { $0 }.count == 2)
    }

    @Test func upToDateAndNoReleaseNeverNotify() async {
        let github = SwitchableGitHub()
        let notifier = AppUpdateNotifierSpy()
        let subject = controller(github, notifier: notifier, ledger: MemoryAppUpdateLedger())
        await subject.checkNow()
        #expect(subject.noRelease)
        #expect(subject.latest == nil)
        github.serve("v0.2.0")
        await subject.checkNow()
        #expect(subject.latest?.version == "0.2.0")
        #expect(subject.availableUpdate == nil)
        #expect(notifier.posts.withLock { $0 }.isEmpty)
    }

    @Test func rateLimitKeepsTheLastAnswerAndIsNotAnError() async {
        let github = SwitchableGitHub()
        let ledger = MemoryAppUpdateLedger()
        let subject = controller(github, notifier: AppUpdateNotifierSpy(), ledger: ledger)
        github.serve("v0.3.0")
        await subject.checkNow()
        github.response.withLock { $0 = HTTPResponse(status: 429, headers: ["Retry-After": "60"]) }
        let result = await subject.checkNow()
        #expect(result == .rateLimited(resetAt: fixedNow.addingTimeInterval(60)))
        #expect(subject.availableUpdate?.version == "0.3.0")
        #expect(subject.checkError == nil)
        #expect(subject.rateLimitNote?.hasPrefix("GitHub is rate-limiting update checks; MediaStack retries after") == true)
        #expect(ledger.lastCheck()?.release?.version == "0.3.0")
    }

    @Test func failedCheckShowsAnError() async {
        let github = SwitchableGitHub()
        github.response.withLock { $0 = HTTPResponse(status: 500) }
        let subject = controller(github, notifier: AppUpdateNotifierSpy(), ledger: MemoryAppUpdateLedger())
        await subject.checkNow()
        #expect(subject.checkError == "GitHub answered HTTP 500 to the update check")
        #expect(subject.lastChecked == nil)
    }

    @Test func disabledCopiesNeverCheck() async {
        let subject = AppUpdateController(currentVersion: "0.2.0", checker: nil, installer: nil,
                                          ledger: MemoryAppUpdateLedger(check: (fixedNow, release())),
                                          disabledReason: "Update checks are off for test instances (--config).")
        #expect(!subject.enabled)
        #expect(subject.latest == nil)
        #expect(await subject.checkNow() == nil)
    }

    @Test func installPreparesAndHandsOffToTheHelper() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        let github = SwitchableGitHub()
        github.serve("v0.3.0")
        let launched = Launches()
        let subject = controller(github, notifier: AppUpdateNotifierSpy(), ledger: MemoryAppUpdateLedger(),
                                 installer: installer(sandbox, runner: tools(), downloader: downloads(release()), launched: launched))
        await subject.checkNow()
        #expect(await subject.install(waitingFor: 31337))
        #expect(subject.phase == .relaunching)
        let call = try #require(launched.calls.withLock { $0.first })
        let script = try String(contentsOfFile: call[1], encoding: .utf8)
        #expect(script.contains("PID=31337\n"))
        #expect(marker(sandbox.bundle) == "old")
    }

    @Test func failedInstallReportsAndResets() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        let github = SwitchableGitHub()
        github.serve("v0.3.0")
        let subject = controller(github, notifier: AppUpdateNotifierSpy(), ledger: MemoryAppUpdateLedger(),
                                 installer: installer(sandbox, runner: tools(verifyStatus: 1), downloader: downloads(release())))
        await subject.checkNow()
        #expect(await subject.install(waitingFor: 1) == false)
        #expect(subject.phase == nil)
        #expect(subject.installError == "verifying the code signature failed: invalid signature")
    }
}
