import Foundation

public struct UpdateError: Error, Equatable, CustomStringConvertible {
    public var description: String
    /// True when the previous version was restored and is healthy again.
    public var rolledBack: Bool

    public init(_ description: String, rolledBack: Bool = false) {
        self.description = description
        self.rolledBack = rolledBack
    }
}

/// Installs an update the user asked for, then waits for the service to be healthy. If it is not
/// healthy in time, the previous version is restored and started again.
/// - Containers: pull → recreate → health; rollback retags the previous image and recreates.
/// - Plex (Homebrew cask): quit → copy the app aside → upgrade → open → health; rollback restores the copy.
public struct ServiceUpdater: Sendable {
    public typealias Log = @Sendable (String) async -> Void

    public var runner: any CommandRunner
    public var tools: StatusChecker.Tools
    public var homebrewPrefix: String
    /// Start/stop/restart through the process manager (Docker Compose, LaunchServices).
    public var control: @Sendable (ServiceAction, ServiceDefinition) async throws -> Void
    /// True once the service reports `running` (process up and health check passing).
    public var isHealthy: @Sendable (ServiceDefinition) async -> Bool
    /// Radarr/Sonarr can take minutes to answer after a start (database housekeeping).
    public var healthTimeout: Duration
    public var healthPollInterval: Duration
    public var applicationsDirectory: String

    public init(runner: any CommandRunner = ProcessRunner(),
                tools: StatusChecker.Tools = .init(),
                homebrewPrefix: String = "/opt/homebrew",
                control: @escaping @Sendable (ServiceAction, ServiceDefinition) async throws -> Void,
                isHealthy: @escaping @Sendable (ServiceDefinition) async -> Bool,
                healthTimeout: Duration = .seconds(300),
                healthPollInterval: Duration = .seconds(3),
                applicationsDirectory: String = "/Applications") {
        self.runner = runner
        self.tools = tools
        self.homebrewPrefix = homebrewPrefix
        self.control = control
        self.isHealthy = isHealthy
        self.healthTimeout = healthTimeout
        self.healthPollInterval = healthPollInterval
        self.applicationsDirectory = applicationsDirectory
    }

    /// The production wiring: controller + status checker.
    public init(controller: ServiceController, checker: StatusChecker, runner: any CommandRunner = ProcessRunner()) {
        self.init(runner: runner, tools: controller.tools,
                  control: { try await controller.perform($0, on: $1) },
                  isHealthy: { await checker.check($0).state == .running })
    }

    public func update(_ service: ServiceDefinition, to info: UpdateInfo, log: Log) async throws {
        guard let updater = service.updater else { throw UpdateError("\(service.name) has no updater") }
        let started = ContinuousClock.now
        switch updater {
        case .containerImage(let image):
            guard case .container(let name, let composeService, let file, let project) = service.kind else {
                throw UpdateError("containerImage updater needs a container service")
            }
            let compose = ServiceController.compose(file: file, project: project)
            let previousImage = try await run(tools.docker, ["inspect", "-f", "{{.Image}}", name], log: log)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            await log("running image \(previousImage)")
            try await run(tools.docker, compose + ["pull", composeService], timeout: .seconds(1800), log: log)
            try await run(tools.docker, compose + ["up", "-d", composeService], timeout: .seconds(300), log: log)
            guard await waitHealthy(service) else {
                await log("\(service.name) is not healthy; retagging \(previousImage) as \(image)")
                try await run(tools.docker, ["tag", previousImage, image], log: log)
                try await run(tools.docker, compose + ["up", "-d", "--force-recreate", composeService],
                              timeout: .seconds(300), log: log)
                throw await rollbackResult(service)
            }

        case .localBuild(let context):
            throw UpdateError("\(service.name) is built locally from \(context); it has no registry update")

        case .homebrewCask(let token):
            let app = try caskApp(token)
            let brewOptions = CommandOptions(environment: [
                "PATH": "\(homebrewPrefix)/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                "HOMEBREW_NO_ENV_HINTS": "1",
            ])
            await log("stopping \(service.name)")
            try await control(.stop, service)
            let backup = FileManager.default.temporaryDirectory.appending(path: "MediaStack-\(token)-previous.app").path
            try? FileManager.default.removeItem(atPath: backup)
            try await run("/usr/bin/ditto", [app, backup], log: log)
            do {
                try await run("\(homebrewPrefix)/bin/brew", ["upgrade", "--cask", token], options: brewOptions,
                              timeout: .seconds(1800), log: log)
            } catch {
                await log("upgrade failed; restoring \(app)")
                try await restoreApp(backup, to: app, log: log)
                try await control(.start, service)
                throw UpdateError("\(error)", rolledBack: await waitHealthy(service))
            }
            await log("starting \(service.name)")
            try await control(.start, service)
            guard await waitHealthy(service) else {
                await log("\(service.name) is not healthy; restoring the previous app")
                try await control(.stop, service)
                try await restoreApp(backup, to: app, log: log)
                try await control(.start, service)
                throw await rollbackResult(service)
            }
            try? FileManager.default.removeItem(atPath: backup)
        }
        let seconds = Int((ContinuousClock.now - started).components.seconds)
        await log("\(service.name) is healthy (update took \(seconds) s)")
    }

    // MARK: Steps

    private func rollbackResult(_ service: ServiceDefinition) async -> UpdateError {
        let healthy = await waitHealthy(service)
        return UpdateError(healthy
            ? "\(service.name) failed its health check after the update; the previous version was restored"
            : "\(service.name) failed after the update and also after restoring the previous version",
            rolledBack: healthy)
    }

    func waitHealthy(_ service: ServiceDefinition) async -> Bool {
        let deadline = ContinuousClock.now + healthTimeout
        while ContinuousClock.now < deadline {
            if await isHealthy(service) { return true }
            try? await Task.sleep(for: healthPollInterval)
        }
        return await isHealthy(service)
    }

    private func caskApp(_ token: String) throws -> String {
        // The only cask managed here; its app name is fixed by upstream.
        guard token == "plex-media-server" else { throw UpdateError("unknown cask \(token)") }
        return "\(applicationsDirectory)/Plex Media Server.app"
    }

    private func restoreApp(_ backup: String, to app: String, log: Log) async throws {
        try? FileManager.default.removeItem(atPath: app)
        try await run("/usr/bin/ditto", [backup, app], log: log)
    }

    @discardableResult
    private func run(_ executable: String, _ arguments: [String], options: CommandOptions = .init(),
                     timeout: Duration = .seconds(300), log: Log) async throws -> String {
        await log("$ \((executable as NSString).lastPathComponent) \(arguments.joined(separator: " "))")
        let result = try await runner.run(executable, arguments, timeout: timeout, options: options)
        for line in (result.stdout + result.stderr).split(separator: "\n").suffix(40) {
            await log("  \(line)")
        }
        guard result.status == 0 else {
            throw UpdateError("\((executable as NSString).lastPathComponent) exited \(result.status)")
        }
        return result.stdout
    }
}
