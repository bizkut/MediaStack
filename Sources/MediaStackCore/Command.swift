import Foundation

public struct CommandResult: Sendable, Equatable {
    public var status: Int32
    public var stdout: String
    public var stderr: String

    public init(status: Int32, stdout: String = "", stderr: String = "") {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
    }
}

public enum CommandError: Error, Equatable, CustomStringConvertible {
    case timedOut(String)

    public var description: String {
        switch self {
        case .timedOut(let executable): "\(executable) timed out"
        }
    }
}

/// Extra process settings for tools that need them (Homebrew, git, pnpm).
public struct CommandOptions: Sendable, Equatable {
    /// Merged over the current environment.
    public var environment: [String: String]
    public var workingDirectory: String?

    public init(environment: [String: String] = [:], workingDirectory: String? = nil) {
        self.environment = environment
        self.workingDirectory = workingDirectory
    }
}

/// Runs external tools (`launchctl`, `docker`, `security`, …). Every shell-out goes through
/// this so probes and actions can be tested with a fake.
public protocol CommandRunner: Sendable {
    func run(_ executable: String, _ arguments: [String], timeout: Duration,
             options: CommandOptions) async throws -> CommandResult
    func run(_ executable: String, _ arguments: [String], timeout: Duration,
             options: CommandOptions, onLine: (@Sendable (String) -> Void)?) async throws -> CommandResult
}

extension CommandRunner {
    public func run(_ executable: String, _ arguments: [String], timeout: Duration) async throws -> CommandResult {
        try await run(executable, arguments, timeout: timeout, options: CommandOptions())
    }
    public func run(_ executable: String, _ arguments: [String], timeout: Duration,
                    options: CommandOptions, onLine: (@Sendable (String) -> Void)?) async throws -> CommandResult {
        let result = try await run(executable, arguments, timeout: timeout, options: options)
        if let onLine {
            for line in result.stdout.split(separator: "\n") { onLine(String(line)) }
            for line in result.stderr.split(separator: "\n") { onLine(String(line)) }
        }
        return result
    }
}

public struct ProcessRunner: CommandRunner {
    public init() {}

    public func run(_ executable: String, _ arguments: [String], timeout: Duration,
                    options: CommandOptions) async throws -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        // Apps started by launchd get PATH=/usr/bin:/bin:/usr/sbin:/sbin, so docker cannot find its
        // helpers (docker-credential-osxkeychain, compose/buildx plugins). Always add the tool folders.
        var environment = ProcessInfo.processInfo.environment.merging(options.environment) { $1 }
        environment["PATH"] = Self.toolPath(executable: executable, current: environment["PATH"])
        process.environment = environment
        if let directory = options.workingDirectory {
            process.currentDirectoryURL = URL(fileURLWithPath: directory)
        }
        process.standardInput = FileHandle.nullDevice
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err

        let state = RunState(process)
        return try await withCheckedThrowingContinuation { continuation in
            let group = DispatchGroup()
            group.enter()
            process.terminationHandler = { _ in group.leave() }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
                return
            }
            // Drain both pipes concurrently so a chatty child cannot block on a full pipe.
            group.enter()
            DispatchQueue.global().async {
                state.setStdout(out.fileHandleForReading.readDataToEndOfFile())
                group.leave()
            }
            group.enter()
            DispatchQueue.global().async {
                state.setStderr(err.fileHandleForReading.readDataToEndOfFile())
                group.leave()
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout.timeInterval) {
                state.terminateIfRunning()
            }
            group.notify(queue: .global()) {
                continuation.resume(with: state.result(executable: executable))
            }
        }
    }

    /// The executable's own folder, the usual Docker/Homebrew folders, then the inherited PATH (no duplicates).
    static func toolPath(executable: String, current: String?, home: String = NSHomeDirectory()) -> String {
        let preferred = [URL(fileURLWithPath: executable).deletingLastPathComponent().path,
                         "\(home)/.orbstack/bin", "/usr/local/bin", "/opt/homebrew/bin",
                         "/Applications/Docker.app/Contents/Resources/bin"]
        let inherited = (current ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        var seen = Set<String>()
        return (preferred + inherited).filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
    }
}

/// Mutable state shared between the pipe readers, the timeout and the completion handler.
private final class RunState: @unchecked Sendable {
    private let lock = NSLock()
    private let process: Process
    private var stdout = Data()
    private var stderr = Data()
    private var timedOut = false

    init(_ process: Process) { self.process = process }

    func setStdout(_ data: Data) { lock.withLock { stdout = data } }
    func setStderr(_ data: Data) { lock.withLock { stderr = data } }

    func terminateIfRunning() {
        lock.withLock {
            guard process.isRunning else { return }
            timedOut = true
            process.terminate()
        }
    }

    func result(executable: String) -> Result<CommandResult, Error> {
        lock.withLock {
            if timedOut { return .failure(CommandError.timedOut(executable)) }
            return .success(CommandResult(
                status: process.terminationStatus,
                stdout: String(decoding: stdout, as: UTF8.self),
                stderr: String(decoding: stderr, as: UTF8.self)))
        }
    }
}

extension Duration {
    var timeInterval: TimeInterval {
        let (s, atto) = components
        return Double(s) + Double(atto) / 1e18
    }
}
