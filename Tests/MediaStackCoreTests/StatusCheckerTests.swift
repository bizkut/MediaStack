import Foundation
import Synchronization
import Testing
@testable import MediaStackCore

/// Answers commands by `"<executable> <args…>"`; unknown commands fail the test via status 127.
final class FakeRunner: CommandRunner {
    private let responses: [String: CommandResult]
    let calls = Mutex<[String]>([])
    init(_ responses: [String: CommandResult]) { self.responses = responses }

    func run(_ executable: String, _ arguments: [String], timeout: Duration,
             options: CommandOptions) async throws -> CommandResult {
        let key = ([executable] + arguments).joined(separator: " ")
        calls.withLock { $0.append(key) }
        guard let result = responses[key] else {
            Issue.record("unexpected command: \(key)")
            return CommandResult(status: 127)
        }
        return result
    }
}

final class FakeHTTP: HTTPClient {
    private let handler: @Sendable (URLRequest) throws -> HTTPResponse
    let requests = Mutex<[URLRequest]>([])
    init(_ handler: @escaping @Sendable (URLRequest) throws -> HTTPResponse) { self.handler = handler }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        requests.withLock { $0.append(request) }
        return try handler(request)
    }
}

struct NoApps: RunningAppLookup {
    func runningApp(bundleID: String) -> (pid: Int32, launchDate: Date?)? { nil }
}

let testDocker = "/usr/local/bin/docker"
let testTools = StatusChecker.Tools(docker: testDocker)
let testConfig = URL(fileURLWithPath: "/cfg")
/// The default stack as seen from config folder `/cfg`.
let testServices = StackConfig.defaults(dataRoot: "/data-root").serviceDefinitions(configFolder: testConfig)
func testService(_ id: String) -> ServiceDefinition { testServices.first { $0.id == id }! }

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func checker(runner: [String: CommandResult] = [:], http: FakeHTTP = FakeHTTP { _ in HTTPResponse(status: 200) },
                     apps: any RunningAppLookup = NoApps(), files: [String: String] = [:]) -> StatusChecker {
    StatusChecker(
        runner: FakeRunner(runner), http: http, apps: apps, tools: testTools,
        processStartTime: { _ in now.addingTimeInterval(-600) },
        isPortListening: { _ in true },
        readFile: { files[$0] },
        now: { now })
}

private let inspectRadarr4k = "\(testDocker) inspect -f {{json .State}} radarr4k"
private func state(running: Bool, startedSecondsAgo: Int = 600, exit: Int = 0, status: String = "running") -> CommandResult {
    let started = ISO8601DateFormatter().string(from: now.addingTimeInterval(-Double(startedSecondsAgo)))
    return CommandResult(status: 0, stdout: #"{"Status":"\#(status)","Running":\#(running),"ExitCode":\#(exit),"StartedAt":"\#(started)"}"#)
}

@Suite struct StatusCheckerTests {
    @Test func runningContainerWithHealthyAPIIsRunning() async throws {
        let http = FakeHTTP { request in
            #expect(request.url?.absoluteString == "http://127.0.0.1:17878/api/v3/system/status")
            #expect(request.value(forHTTPHeaderField: "X-Api-Key") == "abc123")
            return HTTPResponse(status: 200, body: Data(#"{"version":"7.1.2.11038"}"#.utf8))
        }
        let status = await checker(runner: [inspectRadarr4k: state(running: true)], http: http,
                                   files: ["/cfg/radarr4k/config.xml": "<Config><ApiKey>abc123</ApiKey></Config>"])
            .check(testService("radarr4k"))
        #expect(status.state == .running)
        #expect(status.pid == nil)
        #expect(status.version == "7.1.2.11038")
    }

    @Test func unhealthyContainerIsStartingThenDegraded() async {
        let files = ["/cfg/radarr4k/config.xml": "<ApiKey>k</ApiKey>"]
        let refused = FakeHTTP { _ in throw URLError(.cannotConnectToHost) }
        let young = await checker(runner: [inspectRadarr4k: state(running: true, startedSecondsAgo: 10)],
                                  http: refused, files: files).check(testService("radarr4k"))
        #expect(young.state == .starting)
        #expect(young.detail == "connection refused")
        let old = await checker(runner: [inspectRadarr4k: state(running: true, startedSecondsAgo: 120)],
                                http: refused, files: files).check(testService("radarr4k"))
        #expect(old.state == .degraded)
    }

    @Test func missingContainerIsStoppedAndNonZeroExitIsCrashed() async {
        let refused = FakeHTTP { _ in throw URLError(.cannotConnectToHost) }
        let files = ["/cfg/radarr4k/config.xml": "<ApiKey>k</ApiKey>"]
        let missing = await checker(
            runner: [inspectRadarr4k: CommandResult(status: 1, stderr: "Error: No such object: radarr4k\n")],
            http: refused, files: files).check(testService("radarr4k"))
        #expect(missing.state == .stopped)
        #expect(missing.detail == "no container")

        let crashed = await checker(runner: [inspectRadarr4k: state(running: false, exit: 137, status: "exited")],
                                    http: refused, files: files).check(testService("radarr4k"))
        #expect(crashed.state == .crashed)
        #expect(crashed.detail == "exited, exit code 137")
    }

    @Test func dockerDaemonDownIsUnknown() async {
        let status = await checker(
            runner: ["\(testDocker) inspect -f {{json .State}} flaresolverr":
                        CommandResult(status: 1, stderr: "Cannot connect to the Docker daemon at unix:///var/run/docker.sock\n")],
            http: FakeHTTP { _ in throw URLError(.cannotConnectToHost) }).check(testService("flaresolverr"))
        #expect(status.state == .unknown)
        #expect(status.detail.hasPrefix("Cannot connect to the Docker daemon"))
    }

    @Test func missingAPIKeyFailsHealthWithoutCallingHTTP() async {
        let http = FakeHTTP { _ in HTTPResponse(status: 200) }
        let status = await checker(runner: [inspectRadarr4k: state(running: true)], http: http).check(testService("radarr4k"))
        #expect(status.state == .degraded)
        #expect(status.detail == "cannot read /cfg/radarr4k/config.xml")
        #expect(http.requests.withLock { $0.isEmpty })
    }

    @Test func transmissionUnauthorizedStillCountsAsUp() async {
        let status = await checker(
            runner: ["\(testDocker) inspect -f {{json .State}} transmission": state(running: true)],
            http: FakeHTTP { _ in HTTPResponse(status: 401) }).check(testService("transmission"))
        #expect(status.state == .running)
    }

    @Test func plexNotRunningIsStopped() async {
        let status = await checker(http: FakeHTTP { _ in throw URLError(.cannotConnectToHost) }).check(testService("plex"))
        #expect(status.state == .stopped)
        #expect(status.detail == "not running")
    }

    @Test func checkAllKeepsRegistryOrder() async {
        let services = testServices.filter { $0.id == "plex" || $0.id == "radarr4k" }
        let statuses = await checker(
            runner: [inspectRadarr4k: CommandResult(status: 1, stderr: "No such object")],
            http: FakeHTTP { _ in throw URLError(.cannotConnectToHost) },
            files: ["/cfg/radarr4k/config.xml": "<ApiKey>k</ApiKey>"]).check(services)
        #expect(statuses.map(\.id) == ["plex", "radarr4k"])
    }
}
