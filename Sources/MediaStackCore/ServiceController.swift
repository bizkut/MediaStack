import Foundation

public enum ServiceAction: String, Sendable, CaseIterable {
    case start, stop, restart
}

public struct ControlError: Error, Equatable, CustomStringConvertible {
    public var description: String
    public init(_ description: String) { self.description = description }
}

/// Starts, stops and restarts services through Docker Compose (containers) or LaunchServices
/// (Plex). MediaStack never parents a service: containers keep running if the app quits.
public struct ServiceController: Sendable {
    public var runner: any CommandRunner
    public var apps: any RunningAppLookup
    public var tools: StatusChecker.Tools
    /// How long to wait for an app (Plex) to quit before giving up.
    public var appQuitTimeout: Duration

    public init(runner: any CommandRunner = ProcessRunner(), apps: any RunningAppLookup = WorkspaceAppLookup(),
                tools: StatusChecker.Tools = .init(), appQuitTimeout: Duration = .seconds(20)) {
        self.runner = runner
        self.apps = apps
        self.tools = tools
        self.appQuitTimeout = appQuitTimeout
    }

    public func perform(_ action: ServiceAction, on service: ServiceDefinition) async throws {
        switch service.kind {
        case .container(_, let name, let composeFile, let project):
            // `up -d` creates the container if it does not exist yet; `start` would not.
            let verb = switch action {
            case .start: ["up", "-d"]
            case .stop: ["stop"]
            case .restart: ["restart"]
            }
            try await run(tools.docker, Self.compose(file: composeFile, project: project) + verb + [name],
                          timeout: .seconds(300))
        case .app(let bundleID):
            try await app(action, bundleID: bundleID)
        }
    }

    /// `docker compose -p <project> -f <file>`.
    public static func compose(file: String, project: String) -> [String] {
        ["compose", "-p", project, "-f", file]
    }

    /// Dependencies first: FlareSolverr/indexers → downloaders → arrs → automation → Plex/Tautulli → Seerr/Teleseerr → tunnel.
    public static func startOrder(_ services: [ServiceDefinition]) -> [ServiceDefinition] {
        let groupRank: [ServiceGroup: Int] = [.indexers: 0, .downloaders: 1, .arr: 2, .automation: 3, .mediaServer: 4, .requests: 5, .network: 6]
        func rank(_ s: ServiceDefinition) -> Int {
            // FlareSolverr before Jackett: the only container without a config folder dependency.
            if s.id == "flaresolverr" { return -1 }
            return groupRank[s.group] ?? 5
        }
        return services.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
    }

    // MARK: app

    private func app(_ action: ServiceAction, bundleID: String) async throws {
        if action != .start, apps.runningApp(bundleID: bundleID) != nil {
            try await run(tools.osascript, ["-e", "tell application id \"\(bundleID)\" to quit"], timeout: .seconds(30))
            let deadline = ContinuousClock.now + appQuitTimeout
            while apps.runningApp(bundleID: bundleID) != nil {
                guard ContinuousClock.now < deadline else { throw ControlError("\(bundleID) did not quit") }
                try await Task.sleep(for: .milliseconds(500))
            }
        }
        if action != .stop {
            try await run(tools.open, ["-g", "-b", bundleID])
        }
    }

    private func run(_ executable: String, _ arguments: [String], timeout: Duration = .seconds(15)) async throws {
        let result = try await runner.run(executable, arguments, timeout: timeout)
        guard result.status == 0 else {
            let message = [result.stderr, result.stdout]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? "exit status \(result.status)"
            throw ControlError("\((executable as NSString).lastPathComponent) \(arguments.first ?? ""): \(message)")
        }
    }
}
