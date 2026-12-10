import Foundation
import Synchronization
import Testing
@testable import MediaStackCore

private let ok = CommandResult(status: 0)
private let compose = "\(testDocker) compose -p mediastack -f /cfg/compose.yml"

private func controller(_ runner: FakeRunner, apps: any RunningAppLookup = NoApps()) -> ServiceController {
    ServiceController(runner: runner, apps: apps, tools: testTools, appQuitTimeout: .milliseconds(1200))
}

/// Plex is running until `quitAfter` lookups have happened.
final class QuittingApp: RunningAppLookup {
    let lookups = Mutex(0)
    let quitAfter: Int
    init(quitAfter: Int) { self.quitAfter = quitAfter }
    func runningApp(bundleID: String) -> (pid: Int32, launchDate: Date?)? {
        let n = lookups.withLock { $0 += 1; return $0 }
        return n <= quitAfter ? (99, nil) : nil
    }
}

@Suite struct ServiceControllerTests {
    @Test func containerActionsTargetOneComposeService() async throws {
        let runner = FakeRunner([
            "\(compose) up -d radarr": ok,
            "\(compose) stop radarr": ok,
            "\(compose) restart radarr": ok,
        ])
        for action in ServiceAction.allCases {
            try await controller(runner).perform(action, on: testService("radarr"))
        }
        #expect(runner.calls.withLock { $0 } == ["\(compose) up -d radarr", "\(compose) stop radarr", "\(compose) restart radarr"])
    }

    @Test func failureSurfacesStderr() async {
        let runner = FakeRunner(["\(compose) up -d seerr": CommandResult(status: 1, stderr: "Error response from daemon: port is already allocated\n")])
        await #expect(throws: ControlError("docker compose: Error response from daemon: port is already allocated")) {
            try await controller(runner).perform(.start, on: testService("seerr"))
        }
    }

    @Test func appRestartQuitsWaitsThenOpens() async throws {
        let runner = FakeRunner([
            "/usr/bin/osascript -e tell application id \"com.plexapp.plexmediaserver\" to quit": ok,
            "/usr/bin/open -g -b com.plexapp.plexmediaserver": ok,
        ])
        try await controller(runner, apps: QuittingApp(quitAfter: 2)).perform(.restart, on: testService("plex"))
        #expect(runner.calls.withLock { $0.last } == "/usr/bin/open -g -b com.plexapp.plexmediaserver")
    }

    @Test func appStopTimesOutIfAppKeepsRunning() async {
        let runner = FakeRunner(["/usr/bin/osascript -e tell application id \"com.plexapp.plexmediaserver\" to quit": ok])
        await #expect(throws: ControlError("com.plexapp.plexmediaserver did not quit")) {
            try await controller(runner, apps: QuittingApp(quitAfter: .max)).perform(.stop, on: testService("plex"))
        }
    }

    @Test func startOrderPutsDependenciesFirst() {
        #expect(ServiceController.startOrder(testServices).map(\.id) == [
            "flaresolverr", "prowlarr", "transmission", "radarr", "radarr4k", "sonarr", "sonarr4k", "plex", "seerr",
        ])
    }

    @Test func overallHealthIsWorstState() {
        #expect(OverallHealth([.running, .running]) == .ok)
        #expect(OverallHealth([.running, .starting]) == .warning)
        #expect(OverallHealth([.degraded, .stopped, .running]) == .error)
    }
}
