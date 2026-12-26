import Foundation
import Synchronization
import Testing
@testable import MediaStackCore

private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

private func json(_ text: String, headers: [String: String] = [:]) -> HTTPResponse {
    HTTPResponse(status: 200, headers: headers, body: Data(text.utf8))
}

/// Routes fake HTTP responses by URL prefix (longest prefix wins).
private func http(_ routes: [String: HTTPResponse]) -> FakeHTTP {
    FakeHTTP { request in
        let url = request.url!.absoluteString
        guard let match = routes.filter({ url.hasPrefix($0.key) }).max(by: { $0.key.count < $1.key.count }) else {
            Issue.record("unexpected URL \(url)")
            return HTTPResponse(status: 404)
        }
        return match.value
    }
}

/// ghcr.io answers for `repo:tag`: an index with arm64 + amd64, the arm64 manifest, and its config labels.
private func registry(_ repo: String, tag: String, digest: String, version: String) -> [String: HTTPResponse] {
    let base = "https://ghcr.io/v2/\(repo)"
    return [
        "https://ghcr.io/token?scope=repository:\(repo):pull": json(#"{"token":"t"}"#),
        "\(base)/manifests/\(tag)": json("""
            {"manifests":[{"digest":"sha256:amd","platform":{"os":"linux","architecture":"amd64"}},
                          {"digest":"sha256:arm","platform":{"os":"linux","architecture":"arm64"}}]}
            """, headers: ["docker-content-digest": digest]),
        "\(base)/manifests/sha256:arm": json(#"{"config":{"digest":"sha256:cfg"}}"#),
        "\(base)/blobs/sha256:cfg": json("""
            {"config":{"Labels":{"org.opencontainers.image.version":"\(version)",
                                 "org.opencontainers.image.source":"https://github.com/linuxserver/docker-radarr"}}}
            """),
    ]
}

private func checker(_ http: FakeHTTP, runner: FakeRunner = FakeRunner([:]), dirs: [String: [String]] = [:]) -> UpdateChecker {
    UpdateChecker(http: http, runner: runner, tools: testTools, directoryEntries: { dirs[$0] ?? [] }, now: { fixedNow })
}

private func localImage(id: String, repoDigests: [String], version: String) -> [String: CommandResult] {
    [
        "\(testDocker) inspect -f {{.Image}} radarr": CommandResult(status: 0, stdout: "\(id)\n"),
        "\(testDocker) image inspect -f {{json .RepoDigests}}\n{{json .Config.Labels}} \(id)": CommandResult(
            status: 0, stdout: "\(String(data: try! JSONEncoder().encode(repoDigests), encoding: .utf8)!)\n"
                + #"{"org.opencontainers.image.version":"\#(version)"}"# + "\n"),
    ]
}

@Suite struct VersionNumberTests {
    @Test func parsesStackVersionShapes() {
        #expect(VersionNumber("v3.5.2")!.components == [3, 5, 2])
        #expect(VersionNumber("4.1.5 (004527f8d1)")!.components == [4, 1, 5])
        #expect(VersionNumber("1.43.6.11212-fa660d0cd")!.components == [1, 43, 6, 11212])
        #expect(VersionNumber("1.43.6.11212,fa660d0cd")!.components == [1, 43, 6, 11212])
        #expect(VersionNumber("4.1.5_1")!.components == [4, 1, 5, 1])
        #expect(VersionNumber("latest") == nil)
    }

    @Test func ordersNumericallyAndPadsMissingParts() {
        #expect(VersionNumber("7.1.10")! > VersionNumber("7.1.9")!)
        #expect(VersionNumber("4.1.5_1")! > VersionNumber("4.1.5")!)
        #expect(VersionNumber("3.5")! == VersionNumber("3.5.0")!)
    }
}

@Suite struct ImageReferenceTests {
    @Test func lscrIsQueriedAtGhcr() throws {
        #expect(try ImageReference("lscr.io/linuxserver/radarr:nightly")
                == ImageReference(registry: "ghcr.io", repository: "linuxserver/radarr", tag: "nightly"))
        #expect(try ImageReference("ghcr.io/seerr-team/seerr").tag == "latest")
        #expect(throws: (any Error).self) { try ImageReference("linuxserver/radarr:latest") }
    }
}

extension ImageReference {
    init(registry: String, repository: String, tag: String) {
        self = try! ImageReference("\(registry)/\(repository):\(tag)")
    }
}

@Suite struct UpdateCheckerTests {
    @Test func newDigestOnOrbStackStoreIsAnUpdateWithLabelVersions() async throws {
        let routes = registry("linuxserver/radarr", tag: "nightly", digest: "sha256:new", version: "7.1.3.11050-ls41")
        let runner = FakeRunner(localImage(id: "sha256:old", repoDigests: ["ghcr.io/linuxserver/radarr@sha256:old"],
                                           version: "7.1.2.11038-ls40"))
        let info = try #require(await checker(http(routes), runner: runner).check(testService("radarr"), runningVersion: "7.1.2.11038"))
        #expect(info.updateAvailable)
        #expect(info.installed == "7.1.2.11038-ls40")
        #expect(info.available == "7.1.3.11050-ls41")
        #expect(info.remoteDigest == "sha256:new")
        #expect(info.releaseURL == URL(string: "https://github.com/linuxserver/docker-radarr"))
        #expect(info.error == nil)
    }

    @Test func sameDigestIsUpToDateOnBothImageStores() async throws {
        let routes = registry("linuxserver/radarr", tag: "nightly", digest: "sha256:idx", version: "7.1.2.11038-ls40")
        // OrbStack/containerd: image ID is the index digest.
        let orb = FakeRunner(localImage(id: "sha256:idx", repoDigests: [], version: "7.1.2.11038-ls40"))
        #expect(await checker(http(routes), runner: orb).check(testService("radarr"), runningVersion: nil)?.updateAvailable == false)
        // Docker Desktop: image ID is the config digest; the index digest is in RepoDigests.
        let desktop = FakeRunner(localImage(id: "sha256:cfgid", repoDigests: ["lscr.io/linuxserver/radarr@sha256:idx"],
                                            version: "7.1.2.11038-ls40"))
        #expect(await checker(http(routes), runner: desktop).check(testService("radarr"), runningVersion: nil)?.updateAvailable == false)
    }

    @Test func missingContainerIsReportedNotThrown() async throws {
        let runner = FakeRunner(["\(testDocker) inspect -f {{.Image}} radarr": CommandResult(status: 1, stderr: "No such object")])
        let info = try #require(await checker(FakeHTTP { _ in HTTPResponse(status: 500) }, runner: runner)
            .check(testService("radarr"), runningVersion: nil))
        #expect(!info.updateAvailable)
        #expect(info.error == "container radarr not found")
    }

    @Test func caskUsesHighestCaskroomVersion() async throws {
        let api = json(#"{"token":"plex-media-server","version":"1.43.7.12000,abc"}"#)
        let info = try #require(await checker(
            http(["https://formulae.brew.sh/api/cask/plex-media-server.json": api]),
            dirs: ["/opt/homebrew/Caskroom/plex-media-server": [".metadata", "1.40.1.8227,c0dd5a73e", "1.43.6.11212,fa660d0cd"]]
        ).check(testService("plex"), runningVersion: nil))
        #expect(info.installed == "1.43.6.11212,fa660d0cd")
        #expect(info.updateAvailable)
    }
}

/// Records start/stop calls; `healthy` decides health from real state, so rollback tests are deterministic.
private final class FakeService: @unchecked Sendable {
    let lock = NSLock()
    var actions: [ServiceAction] = []
    let healthy: @Sendable () -> Bool

    init(healthy: @escaping @Sendable () -> Bool) { self.healthy = healthy }

    func updater(runner: any CommandRunner, applications: String = "/Applications") -> ServiceUpdater {
        ServiceUpdater(runner: runner, tools: testTools,
                       control: { action, _ in self.lock.withLock { self.actions.append(action) } },
                       isHealthy: { _ in self.healthy() },
                       healthTimeout: .milliseconds(40), healthPollInterval: .milliseconds(10),
                       applicationsDirectory: applications)
    }
}

/// Runs a closure per command, for side effects a real tool would have.
final class ScriptedRunner: CommandRunner, @unchecked Sendable {
    let calls = Mutex<[String]>([])
    let script: @Sendable (String, [String]) throws -> CommandResult
    init(_ script: @escaping @Sendable (String, [String]) throws -> CommandResult) { self.script = script }

    func run(_ executable: String, _ arguments: [String], timeout: Duration,
             options: CommandOptions) async throws -> CommandResult {
        calls.withLock { $0.append(([executable] + arguments).joined(separator: " ")) }
        return try script(executable, arguments)
    }
}

private func tempDir() throws -> String {
    let path = FileManager.default.temporaryDirectory.appending(path: "mediastack-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return path
}

@Suite struct ServiceUpdaterTests {
    private let compose = "\(testDocker) compose -p mediastack -f /cfg/compose.yml"

    @Test func containerUpdatePullsAndRecreatesOneService() async throws {
        let runner = ScriptedRunner { _, arguments in
            arguments.starts(with: ["inspect"]) ? CommandResult(status: 0, stdout: "sha256:old\n") : CommandResult(status: 0)
        }
        try await FakeService { true }.updater(runner: runner)
            .update(testService("sonarr"), to: UpdateInfo(updateAvailable: true, checkedAt: fixedNow)) { _ in }
        #expect(runner.calls.withLock { $0 } == [
            "\(testDocker) inspect -f {{.Image}} sonarr", "\(compose) pull sonarr", "\(compose) up -d sonarr",
        ])
    }

    @Test func unhealthyContainerIsRolledBackToThePreviousImage() async throws {
        let runner = ScriptedRunner { _, arguments in
            arguments.starts(with: ["inspect"]) ? CommandResult(status: 0, stdout: "sha256:old\n") : CommandResult(status: 0)
        }
        // The new image is broken: healthy only after the old one was retagged and recreated.
        let fake = FakeService { runner.calls.withLock { $0.contains("\(compose) up -d --force-recreate radarr4k") } }
        await #expect(throws: UpdateError("Radarr 4K failed its health check after the update; the previous version was restored",
                                          rolledBack: true)) {
            try await fake.updater(runner: runner)
                .update(testService("radarr4k"), to: UpdateInfo(updateAvailable: true, checkedAt: fixedNow)) { _ in }
        }
        #expect(runner.calls.withLock { $0 }.suffix(2) == [
            "\(testDocker) tag sha256:old lscr.io/linuxserver/radarr:nightly",
            "\(compose) up -d --force-recreate radarr4k",
        ])
    }

    @Test func plexUpgradeFailureRestoresTheAppCopy() async throws {
        let applications = try tempDir()
        defer { try? FileManager.default.removeItem(atPath: applications) }
        let app = "\(applications)/Plex Media Server.app"
        try FileManager.default.createDirectory(atPath: app, withIntermediateDirectories: true)
        try "old".write(toFile: "\(app)/version", atomically: true, encoding: .utf8)
        // ditto copies like the real tool; brew upgrade "installs" a broken app.
        let runner = ScriptedRunner { executable, arguments in
            if executable == "/usr/bin/ditto" {
                try? FileManager.default.removeItem(atPath: arguments[1])
                try FileManager.default.copyItem(atPath: arguments[0], toPath: arguments[1])
            } else if arguments.starts(with: ["upgrade"]) {
                try "broken".write(toFile: "\(app)/version", atomically: true, encoding: .utf8)
            }
            return CommandResult(status: 0)
        }
        let fake = FakeService { (try? String(contentsOfFile: "\(app)/version", encoding: .utf8)) == "old" }
        await #expect(throws: UpdateError.self) {
            try await fake.updater(runner: runner, applications: applications)
                .update(testService("plex"), to: UpdateInfo(updateAvailable: true, checkedAt: fixedNow)) { _ in }
        }
        #expect(try String(contentsOfFile: "\(app)/version", encoding: .utf8) == "old")
        #expect(fake.actions == [.stop, .start, .stop, .start])
    }
}

final class RecordingNotifier: Notifier, @unchecked Sendable {
    let posted = Mutex<[String]>([])
    func post(identifier: String, title: String, body: String, image: Data?) async { posted.withLock { $0.append(identifier) } }
}

final class MemoryLedger: UpdateLedger, @unchecked Sendable {
    let seen = Mutex<[String: String]>([:])
    let checks = Mutex<[(Date, [String: UpdateInfo])]>([])
    func announcedRelease(for serviceID: String) -> String? { seen.withLock { $0[serviceID] } }
    func recordAnnounced(_ release: String, for serviceID: String) { seen.withLock { $0[serviceID] = release } }
    func lastCheck() -> (date: Date, results: [String: UpdateInfo])? { checks.withLock { $0.last.map { ($0.0, $0.1) } } }
    func recordCheck(_ date: Date, results: [String: UpdateInfo]) { checks.withLock { $0.append((date, results)) } }
}

@Suite struct UpdateAnnouncementTests {
    @MainActor @Test func announcesEachReleaseOnceAndNewReleasesAgain() async {
        let notifier = RecordingNotifier()
        let ledger = MemoryLedger()
        func check(upstream: String) async {
            let api = http(["https://formulae.brew.sh/": json(#"{"version":"\#(upstream)"}"#)])
            let store = ServiceStore(
                services: [testService("plex")],
                checker: StatusChecker(runner: FakeRunner([:]), http: FakeHTTP { _ in throw URLError(.cannotConnectToHost) },
                                       tools: testTools),
                updateChecker: checker(api, dirs: ["/opt/homebrew/Caskroom/plex-media-server": ["1.43.6.11212,fa660d0cd"]]),
                notifier: notifier, ledger: ledger)
            await store.checkForUpdates()
        }
        await check(upstream: "1.43.6.11212,fa660d0cd")   // up to date: nothing
        await check(upstream: "1.43.7.12000,abc")         // new release: announce
        await check(upstream: "1.43.7.12000,abc")         // same release again (next launch): silent
        await check(upstream: "1.43.8.13000,def")         // newer release: announce again
        #expect(notifier.posted.withLock { $0 } == ["update-available.plex", "update-available.plex"])
        #expect(ledger.announcedRelease(for: "plex") == "1.43.8.13000,def")
    }
}

@Suite struct RegistryRateLimitTests {
    /// A registry whose tag digest/version can change between checks; records every request.
    private final class LiveRegistry: @unchecked Sendable {
        let state = Mutex<(digest: String, version: String)>(("sha256:one", "1.0"))
        lazy var http = FakeHTTP { [unowned self] request in
            let (digest, version) = self.state.withLock { $0 }
            let url = request.url!.absoluteString
            if url.contains("/token") { return json(#"{"token":"t"}"#) }
            if url.hasSuffix("/manifests/nightly") {
                return json(#"{"manifests":[{"digest":"sha256:arm","platform":{"os":"linux","architecture":"arm64"}}]}"#,
                            headers: ["docker-content-digest": digest])
            }
            if url.hasSuffix("/manifests/sha256:arm") { return json(#"{"config":{"digest":"sha256:cfg"}}"#) }
            if url.hasSuffix("/blobs/sha256:cfg") {
                return json(#"{"config":{"Labels":{"org.opencontainers.image.version":"\#(version)"}}}"#)
            }
            Issue.record("unexpected URL \(url)")
            return HTTPResponse(status: 404)
        }
        func requests() -> [String] {
            http.requests.withLock { $0.map { "\($0.httpMethod ?? "GET") \($0.url!.path)" } }
        }
    }

    private func runner() -> FakeRunner {
        var responses = localImage(id: "sha256:one", repoDigests: [], version: "1.0")
        responses["\(testDocker) inspect -f {{.Image}} radarr4k"] = CommandResult(status: 0, stdout: "sha256:one\n")
        return FakeRunner(responses)
    }

    // 13 services hit lscr.io's rate limit: shared images must be looked up once, and a tag seen
    // before must cost only a token and a digest-only request until the digest changes.
    @Test func sharedImagesAndKnownTagsCostFewRequests() async throws {
        let registry = LiveRegistry()
        let checker = UpdateChecker(http: registry.http, runner: runner(), tools: testTools, now: { fixedNow })
        async let a = checker.check(testService("radarr"), runningVersion: nil)
        async let b = checker.check(testService("radarr4k"), runningVersion: nil)
        let (first, second) = await (a, b)
        #expect(first?.available == "1.0" && second?.available == "1.0")
        #expect(registry.requests().filter { $0.hasSuffix("/manifests/nightly") }.count == 1)
        #expect(registry.requests().filter { $0.contains("/blobs/") }.count == 1)

        let before = registry.requests().count
        let again = await checker.check(testService("radarr"), runningVersion: nil)
        #expect(again?.available == "1.0" && again?.error == nil)
        #expect(Array(registry.requests().dropFirst(before)) == ["GET /token", "HEAD /v2/linuxserver/radarr/manifests/nightly"])

        registry.state.withLock { $0 = ("sha256:two", "2.0") }
        let changed = await checker.check(testService("radarr"), runningVersion: nil)
        #expect(changed?.available == "2.0" && changed?.updateAvailable == true)
    }

    @Test func http429IsReportedAsRateLimited() async throws {
        let checker = UpdateChecker(http: FakeHTTP { _ in HTTPResponse(status: 429) }, runner: runner(),
                                    tools: testTools, now: { fixedNow })
        let info = try #require(await checker.check(testService("radarr"), runningVersion: nil))
        #expect(info.rateLimited == true)
        #expect(info.error?.contains("rate-limiting checks (HTTP 429)") == true)
    }

    // The panel showed "Check failed: HTTP 429" for most services; a busy registry must keep the
    // last good answer, flag it, and not overwrite the saved check.
    @MainActor @Test func storeKeepsLastGoodResultWhenRateLimited() async {
        let ledger = MemoryLedger()
        let limited = Mutex(false)
        let api = FakeHTTP { _ in
            limited.withLock { $0 } ? HTTPResponse(status: 429) : json(#"{"version":"1.43.7.12000,abc"}"#)
        }
        let store = ServiceStore(
            services: [testService("plex")],
            checker: StatusChecker(runner: FakeRunner([:]), http: FakeHTTP { _ in throw URLError(.cannotConnectToHost) },
                                   tools: testTools),
            updateChecker: UpdateChecker(http: api, runner: FakeRunner([:]), tools: testTools,
                                         directoryEntries: { _ in ["1.43.6.11212,fa660d0cd"] }, now: { fixedNow }),
            notifier: RecordingNotifier(), ledger: ledger)
        #expect(await store.checkForUpdates() == false)
        #expect(ledger.checks.withLock { $0.count } == 1)

        limited.withLock { $0 = true }
        #expect(await store.checkForUpdates() == true)
        let shown = store.updates["plex"]
        #expect(shown?.available == "1.43.7.12000,abc" && shown?.updateAvailable == true)
        #expect(shown?.error == nil)
        #expect(shown?.note?.hasPrefix("Registry busy (rate limit)") == true)
        #expect(ledger.checks.withLock { $0.count } == 1)
    }
}
