import Foundation
import Synchronization
import Testing
@testable import MediaStackCore

@Suite struct ServiceLogReaderTests {
    @Test func containerTailRunsDockerLogsAndRedactsSecrets() async throws {
        let runner = FakeRunner([
            "\(testDocker) logs --tail 200 --timestamps radarr4k": CommandResult(
                status: 0,
                stdout: "2026-12-09T10:00:00Z 2026-12-09 18:00:00 INFO Movie added\n"
                    + "2026-12-09T10:00:01Z api_key=super-secret-value\n",
                stderr: "2026-12-09T10:00:02Z connection failed\n"),
        ])
        let lines = try await ServiceLogReader(runner: runner, tools: testTools)
            .tail(testService("radarr4k"), lines: 200)
        #expect(lines == [
            "2026-12-09T10:00:00Z 2026-12-09 18:00:00 INFO Movie added",
            "2026-12-09T10:00:01Z api_key=<redacted>",
            "2026-12-09T10:00:02Z connection failed",
        ])
        #expect(runner.calls.withLock { $0 } == ["\(testDocker) logs --tail 200 --timestamps radarr4k"])
    }

    @Test func tailKeepsOnlyNewestLinesAndReportsDockerFailure() async throws {
        let ok = FakeRunner([
            "\(testDocker) logs --tail 2 --timestamps sonarr": CommandResult(
                status: 0, stdout: "a\nb\nc\n", stderr: ""),
        ])
        let lines = try await ServiceLogReader(runner: ok, tools: testTools)
            .tail(testService("sonarr"), lines: 2)
        #expect(lines == ["b", "c"])

        let failing = FakeRunner([
            "\(testDocker) logs --tail 5 --timestamps sonarr": CommandResult(
                status: 1, stderr: "Error: No such container: sonarr\n"),
        ])
        await #expect(throws: LogError("docker logs sonarr: Error: No such container: sonarr")) {
            try await ServiceLogReader(runner: failing, tools: testTools)
                .tail(testService("sonarr"), lines: 5)
        }
    }

    @Test func appTailReadsTheLastLinesOfItsLogFile() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "mediastack-logs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = folder.appending(path: "Plex Media Server.log")
        try """
        line 1
        line 2
        token=abcdef
        line 4
        line 5
        """.write(to: log, atomically: true, encoding: .utf8)

        let service = ServiceDefinition(
            id: "plex", name: "Plex", group: .mediaServer, kind: .app(bundleID: "com.plexapp.plexmediaserver"),
            port: nil, webURL: nil, health: nil, logs: [log.path])
        let lines = try await ServiceLogReader(runner: FakeRunner([:]), tools: testTools)
            .tail(service, lines: 2)
        #expect(lines == ["line 4", "line 5"])

        let secretLines = try await ServiceLogReader(runner: FakeRunner([:]), tools: testTools)
            .tail(service, lines: 5)
        #expect(secretLines[2] == "token=<redacted>")
    }

    @Test func missingAppLogThrows() async {
        let service = ServiceDefinition(
            id: "plex", name: "Plex", group: .mediaServer, kind: .app(bundleID: "com.plexapp.plexmediaserver"),
            port: nil, webURL: nil, health: nil, logs: ["/nonexistent/plex.log"])
        await #expect(throws: LogError("no readable log file for Plex")) {
            try await ServiceLogReader(runner: FakeRunner([:]), tools: testTools).tail(service, lines: 10)
        }
    }
}

@Suite struct LogRedactorTests {
    @Test func redactsEverySecretPattern() {
        let cases: [(String, String)] = [
            ("hash deadbeefdeadbeefdeadbeefdeadbeef end", "hash <redacted> end"),
            ("bot 123456789:AAHdqTcvCH1vGWJxfSeofSAs0K5PALDsaw99 end", "bot <redacted> end"),
            ("GET /api?apikey=SECRET123&x=1", "GET /api?apikey=<redacted>&x=1"),
            ("api_key: s3cr3t-value", "api_key: <redacted>"),
            ("X-Api-Key: 0123456789abcdef", "X-Api-Key: <redacted>"),
            ("url?token=abc.def", "url?token=<redacted>"),
            ("Authorization: Bearer abc.def-123", "Authorization: Bearer <redacted>"),
            ("[Unpackerr] temporary UI password: Hunter2!", "[Unpackerr] temporary UI password: <redacted>"),
            // The exact shapes Unpackerr 1.1 prints (fake value).
            ("[INFO] 2026/12/09 15:29:29 Generated temporary UI password for user admin: fAkE_pw-123",
             "[INFO] 2026/12/09 15:29:29 Generated temporary UI password for user admin: <redacted>"),
            ("Generated a temporary UI password for user admin: fAkE_pw-123",
             "Generated a temporary UI password for user admin: <redacted>"),
        ]
        for (input, expected) in cases {
            #expect(LogRedactor.redact(input) == expected, "\(input)")
        }
    }

    @Test func ordinaryLinesAreUntouched() {
        let lines = [
            "2026-12-09 18:00:00 INFO [Radarr] Movie added: Dune (2021)",
            "2026-12-09T10:00:00.123456789Z stdout F Request finished in 23.5ms",
            "short hash deadbeef",
            "Token refresh scheduled for tomorrow",
        ]
        for line in lines { #expect(LogRedactor.redact(line) == line, "\(line)") }
    }
}

@Suite struct DiskUsageTests {
    private func usage(probe: VolumeProbe) -> DiskUsage {
        DiskUsage(runner: FakeRunner([:]), tools: testTools, volumeProbe: probe)
    }

    @Test func groupsPathsByVolumeInFirstSeenOrder() {
        let probe = VolumeProbe { url in
            switch url.path {
            case "/data/Medias", "/config": VolumeInfo(name: "Thunder", total: 4_000, available: 1_000)
            case "/external": VolumeInfo(name: "External", total: 2_000, available: 100)
            default: nil
            }
        }
        let volumes = usage(probe: probe).volumes(for: [
            URL(fileURLWithPath: "/data/Medias"),
            URL(fileURLWithPath: "/config"),
            URL(fileURLWithPath: "/external"),
            URL(fileURLWithPath: "/unmounted"),
        ])
        #expect(volumes.map(\.name) == ["Thunder", "External"])
        #expect(volumes[0].paths == ["/data/Medias", "/config"])
        #expect(volumes[0].total == 4_000)
        #expect(volumes[0].available == 1_000)
        #expect(volumes[1].freeFraction == 0.05)
        #expect(volumes[1].usedFraction == 0.95)
    }

    @Test func parsesDockerSystemDFJSON() throws {
        let output = """
        {"Type":"Images","TotalCount":8,"Active":6,"Size":"1.326GB","Reclaimable":"762.5MB (57%)"}
        {"Type":"Containers","TotalCount":2,"Active":1,"Size":"13.2MB","Reclaimable":"0B"}
        {"Type":"Local Volumes","TotalCount":"12","Active":"3","Size":"1.02GB","Reclaimable":"1.02GB"}
        {"Type":"Build Cache","TotalCount":0,"Active":0,"Size":"0B","Reclaimable":"0B"}

        """
        let df = try DockerDiskUsage.parse(output)
        #expect(df.entries.count == 4)
        #expect(df.images?.size == "1.326GB")
        #expect(df.images?.totalCount == 8)
        #expect(df.volumes?.totalCount == 12)
        #expect(df.buildCache?.size == "0B")
        #expect(df.entry("Containers")?.reclaimable == "0B")
        #expect(df.images?.reclaimable == "762.5MB (57%)")
    }

    @Test func dockerDiskUsageCommandAndFailure() async throws {
        let runner = FakeRunner([
            "\(testDocker) system df --format {{json .}}": CommandResult(
                status: 0, stdout: #"{"Type":"Images","TotalCount":1,"Active":1,"Size":"1GB","Reclaimable":"0B"}"#),
        ])
        let df = try await DiskUsage(runner: runner, tools: testTools).dockerDiskUsage()
        #expect(df.images?.size == "1GB")

        let failing = FakeRunner([
            "\(testDocker) system df --format {{json .}}": CommandResult(
                status: 1, stderr: "Cannot connect to the Docker daemon\n"),
        ])
        await #expect(throws: DiskUsageError("Cannot connect to the Docker daemon")) {
            try await DiskUsage(runner: failing, tools: testTools).dockerDiskUsage()
        }
    }

    @Test func folderSizesParseKilobytesAndReportFailures() async {
        let ok = FakeRunner([
            "/usr/bin/du -sk /data/Medias/Movies": CommandResult(status: 0, stdout: "2048\t/data/Medias/Movies\n"),
        ])
        let sizes = await DiskUsage(runner: ok, tools: testTools, volumeProbe: VolumeProbe { _ in nil })
            .folderSizes([URL(fileURLWithPath: "/data/Medias/Movies")])
        #expect(sizes.count == 1)
        #expect(sizes[0].bytes == 2_097_152)
        #expect(sizes[0].error == nil)

        let failing = FakeRunner([
            "/usr/bin/du -sk /data/Downloads": CommandResult(status: 1, stderr: "du: Permission denied\n"),
        ])
        let failed = await DiskUsage(runner: failing, tools: testTools, volumeProbe: VolumeProbe { _ in nil })
            .folderSizes([URL(fileURLWithPath: "/data/Downloads")])
        #expect(failed[0].bytes == nil)
        #expect(failed[0].error == "du: Permission denied")

        let timingOut = ScriptedRunner { _, _ in throw CommandError.timedOut("/usr/bin/du") }
        let timedOut = await DiskUsage(runner: timingOut, tools: testTools, volumeProbe: VolumeProbe { _ in nil })
            .folderSizes([URL(fileURLWithPath: "/data/Downloads")])
        #expect(timedOut[0].error?.contains("timed out") == true)
    }

    @Test func folderSizesKeepInputOrderAndMixFailuresWithSizes() async {
        let runner = ScriptedRunner { _, arguments in
            switch arguments.last {
            case "/a": CommandResult(status: 0, stdout: "1\t/a\n")
            case "/b": CommandResult(status: 1, stderr: "no such folder\n")
            default: CommandResult(status: 0, stdout: "3\t/c\n")
            }
        }
        let sizes = await DiskUsage(runner: runner, tools: testTools, volumeProbe: VolumeProbe { _ in nil })
            .folderSizes([URL(fileURLWithPath: "/a"), URL(fileURLWithPath: "/b"), URL(fileURLWithPath: "/c")])
        #expect(sizes.map(\.path) == ["/a", "/b", "/c"])
        #expect(sizes.map(\.bytes) == [1024, nil, 3072])
    }
}

private final class MemoryDiskLedger: DiskUsageLedger, @unchecked Sendable {
    let days = Mutex<[String: String]>([:])
    func lastNoticeDay(for volume: String) -> String? { days.withLock { $0[volume] } }
    func recordNoticeDay(_ day: String, for volume: String) { days.withLock { $0[volume] = day } }
}

@Suite struct DiskMonitorTests {
    private let day1 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func postsOncePerVolumePerDayOnlyUnderThresholds() async {
        let notifier = RecordingNotifier()
        let clock = Mutex(day1)
        let monitor = DiskMonitor(
            usage: DiskUsage(runner: FakeRunner([:]), tools: testTools, volumeProbe: VolumeProbe { url in
                switch url.path {
                case "/full": VolumeInfo(name: "Full", total: 1_000_000, available: 10_000)
                case "/tight": VolumeInfo(name: "Tight", total: 700_000, available: 40_000)
                case "/empty": VolumeInfo(name: "Empty", total: 1_000_000, available: 900_000)
                default: nil
                }
            }),
            notifier: notifier, ledger: MemoryDiskLedger(),
            minimumFraction: 0.05, minimumFreeBytes: 50_000,
            calendar: {
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = TimeZone(identifier: "UTC")!
                return calendar
            }(),
            now: { clock.withLock { $0 } })

        let paths = ["/full", "/tight", "/empty", "/missing"].map { URL(fileURLWithPath: $0) }
        await monitor.check(paths: paths)
        // Full is under 5 %; Tight is above 5 % but under 50 kB free; Empty is fine.
        #expect(notifier.posted.withLock { $0 } == ["disk-low.Full", "disk-low.Tight"])

        // Same day: no repeat.
        clock.withLock { $0 = day1.addingTimeInterval(3600) }
        await monitor.check(paths: paths)
        #expect(notifier.posted.withLock { $0 }.count == 2)

        // Next day: announced again.
        clock.withLock { $0 = day1.addingTimeInterval(26 * 3600) }
        await monitor.check(paths: paths)
        #expect(notifier.posted.withLock { $0 }.count == 4)
    }

    @Test func healthyVolumeIsNeverAnnounced() async {
        let notifier = RecordingNotifier()
        let day = day1
        let monitor = DiskMonitor(
            usage: DiskUsage(runner: FakeRunner([:]), tools: testTools, volumeProbe: VolumeProbe { _ in
                VolumeInfo(name: "Empty", total: 1_000_000, available: 900_000)
            }),
            notifier: notifier, ledger: MemoryDiskLedger(),
            minimumFraction: 0.05, minimumFreeBytes: 50_000, now: { day })
        await monitor.check(paths: [URL(fileURLWithPath: "/empty")])
        #expect(notifier.posted.withLock { $0 }.isEmpty)
    }
}
