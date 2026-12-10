import Foundation

public struct SettingsError: Error, Equatable, CustomStringConvertible {
    public var description: String
    public var rolledBack: Bool
    public init(_ d: String, rolledBack: Bool = false) {
        self.description = d
        self.rolledBack = rolledBack
    }
}

public enum ApplyMode: Sendable, Equatable {
    case recreate
    case restart
    case stopWriteStart
}

public struct SettingsApplier: Sendable {
    public typealias Log = @Sendable (String) -> Void
    public var runner: any CommandRunner
    public var tools: StatusChecker.Tools
    public var isHealthy: @Sendable (ServiceDefinition) async -> Bool
    public var healthTimeout: Duration
    public var healthPollInterval: Duration

    public init(runner: any CommandRunner = ProcessRunner(),
                tools: StatusChecker.Tools = .init(),
                isHealthy: @escaping @Sendable (ServiceDefinition) async -> Bool,
                healthTimeout: Duration = .seconds(180),
                healthPollInterval: Duration = .seconds(3)) {
        self.runner = runner
        self.tools = tools
        self.isHealthy = isHealthy
        self.healthTimeout = healthTimeout
        self.healthPollInterval = healthPollInterval
    }

    public init(checker: StatusChecker, runner: any CommandRunner = ProcessRunner()) {
        self.init(runner: runner, tools: checker.tools,
                  isHealthy: { await checker.check($0).state == .running })
    }

    private func backupURL(for file: URL) -> URL {
        file.deletingLastPathComponent().appendingPathComponent(file.lastPathComponent + ".mediastack-backup")
    }

    private func composeParts(_ service: ServiceDefinition) throws -> (name: String, file: String, project: String) {
        guard case .container(_, let name, let file, let project) = service.kind else {
            throw SettingsError("not a container service")
        }
        return (name, file, project)
    }

    private func runDocker(_ args: [String], log: Log) async throws {
        let result = try await runner.run(tools.docker, args, timeout: .seconds(300))
        let out = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let err = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if !out.isEmpty { log(out) }
        if !err.isEmpty { log(err) }
        guard result.status == 0 else {
            let msg = [err, out].first { !$0.isEmpty } ?? "exit \(result.status)"
            throw SettingsError(msg)
        }
    }

    private func waitHealthy(_ service: ServiceDefinition) async -> Bool {
        let deadline = ContinuousClock.now + healthTimeout
        while ContinuousClock.now < deadline {
            if await isHealthy(service) { return true }
            try? await Task.sleep(for: healthPollInterval)
        }
        return await isHealthy(service)
    }

    public func apply(_ contents: Data, to file: URL, service: ServiceDefinition, mode: ApplyMode, log: Log) async throws {
        let parts = try composeParts(service)   // refuse a non-container service before touching the file
        let fm = FileManager.default
        let backup = backupURL(for: file)
        let hadOriginal = fm.fileExists(atPath: file.path)
        if hadOriginal {
            try? fm.removeItem(at: backup)
            try fm.copyItem(at: file, to: backup)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
        }
        let compose = ["compose", "-p", parts.project, "-f", parts.file]
        func runMode() async throws {
            switch mode {
            case .recreate: try await runDocker(compose + ["up", "-d", "--force-recreate", parts.name], log: log)
            case .restart: try await runDocker(compose + ["restart", parts.name], log: log)
            case .stopWriteStart: try await runDocker(compose + ["up", "-d", parts.name], log: log)
            }
        }
        do {
            if mode == .stopWriteStart {
                try await runDocker(compose + ["stop", parts.name], log: log)
            }
            try contents.write(to: file, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            try await runMode()
            guard await waitHealthy(service) else {
                throw SettingsError("\(service.name) failed its health check after the change")
            }
            try? fm.removeItem(at: backup)
        } catch {
            // The only rollback path: restore the previous file once, then run the same mode with it.
            // stopWriteStart must stop again: the daemon may have started with the rejected file and
            // rewrites settings.json on exit, so the restore only sticks while it is stopped.
            if mode == .stopWriteStart {
                try? await runDocker(compose + ["stop", parts.name], log: log)
            }
            await rollbackFile(file: file, backup: backup, hadOriginal: hadOriginal, fm: fm)
            try? await runMode()
            let reason = (error as? SettingsError)?.description ?? "\(error)"
            throw SettingsError("\(reason); the previous settings were restored", rolledBack: true)
        }
    }

    private func rollbackFile(file: URL, backup: URL, hadOriginal: Bool, fm: FileManager) async {
        if hadOriginal, fm.fileExists(atPath: backup.path) {
            try? fm.removeItem(at: file)
            try? fm.moveItem(at: backup, to: file)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } else {
            try? fm.removeItem(at: file)
        }
    }

    public func applyStack(_ new: StackConfig, previous: StackConfig, configFolder: URL, changed: [String], log: Log) async throws {
        let fm = FileManager.default
        let stackURL = configFolder.appendingPathComponent(StackConfig.fileName)
        let composeURL = configFolder.appendingPathComponent(StackConfig.composeFileName)
        let backupStack = backupURL(for: stackURL)
        let backupCompose = backupURL(for: composeURL)
        let hadStack = fm.fileExists(atPath: stackURL.path)
        let hadCompose = fm.fileExists(atPath: composeURL.path)
        if hadStack { try? fm.removeItem(at: backupStack); try? fm.copyItem(at: stackURL, to: backupStack) }
        if hadCompose { try? fm.removeItem(at: backupCompose); try? fm.copyItem(at: composeURL, to: backupCompose) }

        do {
            try new.save(to: configFolder)
            try new.writeCompose(to: configFolder)
            let composeFile = composeURL.path
            let compose = ["compose", "-p", new.projectName, "-f", composeFile]
            try await runDocker(compose + ["up", "-d", "--remove-orphans"], log: log)
            let defs = new.serviceDefinitions(configFolder: configFolder)
            for id in changed {
                if let svc = defs.first(where: { $0.id == id }) {
                    guard await waitHealthy(svc) else {
                        throw SettingsError("service unhealthy: \(id)")
                    }
                }
            }
            try? fm.removeItem(at: backupStack)
            try? fm.removeItem(at: backupCompose)
        } catch {
            // restore
            if hadStack, fm.fileExists(atPath: backupStack.path) {
                try? fm.removeItem(at: stackURL)
                try? fm.moveItem(at: backupStack, to: stackURL)
            } else {
                try? fm.removeItem(at: stackURL)
            }
            if hadCompose, fm.fileExists(atPath: backupCompose.path) {
                try? fm.removeItem(at: composeURL)
                try? fm.moveItem(at: backupCompose, to: composeURL)
            } else {
                try? fm.removeItem(at: composeURL)
            }
            let compose = ["compose", "-p", previous.projectName, "-f", composeURL.path]
            try? await runDocker(compose + ["up", "-d", "--remove-orphans"], log: log)
            try? fm.removeItem(at: backupStack)
            try? fm.removeItem(at: backupCompose)
            if let se = error as? SettingsError {
                throw SettingsError(se.description, rolledBack: true)
            }
            throw SettingsError("\(error)", rolledBack: true)
        }
    }
}
