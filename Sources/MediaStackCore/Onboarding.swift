import Foundation

/// Docker CLI and daemon check for onboarding: OrbStack, Docker Desktop and Homebrew
/// installs are found in the same order as `StatusChecker.Tools.findDocker()`.
public struct DockerCheck: Sendable {
    public enum Status: Sendable, Equatable {
        case missing
        case notRunning(String)
        case ready(version: String, engine: String)
    }

    public var runner: any CommandRunner
    /// Resolves the docker CLI; nil = not installed. Injected so tests never look at this Mac.
    public var dockerPath: @Sendable () -> String?

    public init(runner: any CommandRunner = ProcessRunner(),
                homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
                dockerPath: (@Sendable () -> String?)? = nil) {
        self.runner = runner
        if let dockerPath {
            self.dockerPath = dockerPath
        } else {
            self.dockerPath = { StatusChecker.Tools.findDocker(home: homeDirectory.path) }
        }
    }

    public func check() async -> Status {
        guard let docker = dockerPath() else { return .missing }
        do {
            let result = try await runner.run(
                docker, ["info", "--format", "{{.ServerVersion}}|{{.Name}}"], timeout: .seconds(20))
            guard result.status == 0 else {
                return .notRunning(Self.firstLine(result.stderr) ?? Self.firstLine(result.stdout)
                                   ?? "docker info exited \(result.status)")
            }
            let output = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = output.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            let version = parts.first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            guard !version.isEmpty else {
                return .notRunning(output.isEmpty ? "docker info returned nothing" : output)
            }
            let name = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            return .ready(version: version, engine: Self.engineName(name))
        } catch {
            return .notRunning(String(describing: error))
        }
    }

    private static func firstLine(_ text: String) -> String? {
        text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
    }

    /// `docker info` reports the engine name (`orbstack`, `desktop-linux`, …).
    private static func engineName(_ name: String) -> String {
        let lower = name.lowercased()
        return lower.isEmpty ? "docker" : lower
    }
}

/// What a folder chosen for onboarding contains.
public enum ConfigFolderState: Sendable, Equatable {
    case missing
    /// Missing or only hidden files (e.g. `.DS_Store`).
    case empty
    case stack(StackConfig)
    /// Non-empty without `mediastack.json` (or not a directory at all).
    case notAStack
    /// `mediastack.json` exists but does not decode.
    case invalid(String)
}

public enum ConfigFolderInspection {
    public static func inspect(_ folder: URL) -> ConfigFolderState {
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        guard files.fileExists(atPath: folder.path, isDirectory: &isDirectory) else { return .missing }
        guard isDirectory.boolValue else { return .notAStack }
        if StackSeeder.isEmpty(folder) { return .empty }
        let manifest = folder.appending(path: StackConfig.fileName)
        guard files.fileExists(atPath: manifest.path) else { return .notAStack }
        do {
            return .stack(try StackConfig.load(from: folder))
        } catch {
            return .invalid("Cannot read \(manifest.path): \(error)")
        }
    }
}

public struct StackAdoption: Sendable, Equatable {
    public var stack: StackConfig
    /// Names of the fields refreshed from this Mac, e.g. `["puid", "pgid", "timeZone"]`.
    public var changedFields: [String]

    public init(stack: StackConfig, changedFields: [String]) {
        self.stack = stack
        self.changedFields = changedFields
    }
}

/// Adopts a copied config folder: the stack runs as the current Mac user and time zone.
/// `compose.yml` is always regenerated, even when nothing changed.
public struct StackAdopter: Sendable {
    public var userID: Int
    public var groupID: Int
    public var timeZone: String

    public init(userID: Int = Int(getuid()), groupID: Int = Int(getgid()),
                timeZone: String = TimeZone.current.identifier) {
        self.userID = userID
        self.groupID = groupID
        self.timeZone = timeZone
    }

    public func adopt(configFolder: URL) throws -> StackAdoption {
        var stack = try StackConfig.load(from: configFolder)
        var changed: [String] = []
        if stack.puid != userID {
            stack.puid = userID
            changed.append("puid")
        }
        if stack.pgid != groupID {
            stack.pgid = groupID
            changed.append("pgid")
        }
        if stack.timeZone != timeZone {
            stack.timeZone = timeZone
            changed.append("timeZone")
        }
        if !changed.isEmpty {
            try stack.save(to: configFolder)
        }
        try stack.writeCompose(to: configFolder)
        return StackAdoption(stack: stack, changedFields: changed)
    }
}

public struct BootstrapError: Error, Equatable, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// Creates a config folder (from the app's bundled defaults when there are any, else a fresh stack) and starts it.
public struct StackBootstrap: Sendable {
    public enum Mode: Sendable, Equatable {
        case existing
        case new(dataRoot: String, projectName: String)
    }

    public var runner: any CommandRunner
    public var tools: StatusChecker.Tools
    /// `Contents/Resources/Defaults` inside the app bundle. Public builds have none: new folders then get a
    /// fresh stack (`FreshStackSeeder`) that `StackWirer` connects once it runs.
    public var defaults: URL?
    /// Secrets for fresh stacks.
    public var keys: FreshStackKeys

    public init(runner: any CommandRunner = ProcessRunner(), tools: StatusChecker.Tools = .init(),
                defaults: URL? = nil, keys: FreshStackKeys = .system) {
        self.runner = runner
        self.tools = tools
        self.defaults = defaults
        self.keys = keys
    }

    /// True when `defaults` holds a `mediastack.json` (a private build with the owner's settings).
    public var usesBundledDefaults: Bool {
        guard let defaults else { return false }
        return FileManager.default.fileExists(atPath: defaults.appending(path: StackConfig.fileName).path)
    }

    /// Seeds a new folder (no containers) and returns its stack. Without bundled defaults the stack is
    /// fresh and still needs `StackWirer` after it starts.
    @discardableResult
    public func seed(configFolder: URL, dataRoot: String, projectName: String = "mediastack") throws -> StackConfig {
        let root = dataRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !root.isEmpty else { throw BootstrapError("choose a data folder") }
        guard usesBundledDefaults, let defaults else {
            try FreshStackSeeder.seed(configFolder: configFolder, dataRoot: root, projectName: projectName, keys: keys)
            return try StackConfig.load(from: configFolder)
        }
        return try StackSeeder.seed(configFolder: configFolder, defaults: defaults, dataRoot: root,
                                    projectName: projectName)
    }

    /// Seeds when needed, then runs `docker compose -p <project> -f <folder>/compose.yml up -d`.
    @discardableResult
    public func bootstrap(configFolder: URL, mode: Mode) async throws -> StackConfig {
        let stack: StackConfig
        switch mode {
        case .existing:
            stack = try StackConfig.load(from: configFolder)
        case .new(let dataRoot, let projectName):
            stack = try seed(configFolder: configFolder, dataRoot: dataRoot, projectName: projectName)
        }
        try await start(configFolder: configFolder, stack: stack)
        return stack
    }

    /// Brings up every enabled service in dependency-free compose order.
    public func start(configFolder: URL, stack: StackConfig) async throws {
        let compose = configFolder.appending(path: StackConfig.composeFileName).path
        let result = try await runner.run(
            tools.docker, ["compose", "-p", stack.projectName, "-f", compose, "up", "-d"],
            timeout: .seconds(300))
        guard result.status == 0 else {
            let message = [result.stderr, result.stdout]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? "exit status \(result.status)"
            throw BootstrapError("docker compose up: \(message)")
        }
    }
}
