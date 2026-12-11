import Foundation

/// The programs that can answer the stack's Telegram bot. Telegram allows only one poller per token,
/// so they may run together only when each has its own token.
public enum TelegramBot: String, CaseIterable, Sendable, Codable {
    case teleseerr
    case overseerrBot = "overseerr-bot"
    case none

    /// Compose service id; nil for `none`.
    public var serviceID: String? { self == .none ? nil : rawValue }

    public var displayName: String {
        switch self {
        case .teleseerr: "Teleseerr"
        case .overseerrBot: "Overseerr bot"
        case .none: "Off"
        }
    }

    /// Secrets file relative to the config folder.
    public var envFile: String? {
        switch self {
        case .teleseerr: TeleseerrSettings.fileName
        case .overseerrBot: OverseerrBotSettings.fileName
        case .none: nil
        }
    }

    /// Env variable holding the bot token.
    public var tokenKey: String? {
        switch self {
        case .teleseerr: TeleseerrSettings.Key.botToken.rawValue
        case .overseerrBot: OverseerrBotSettings.Key.telegramToken.rawValue
        case .none: nil
        }
    }

    public var preset: ContainerSpec? {
        switch self {
        case .teleseerr: .teleseerr
        case .overseerrBot: .overseerrBot
        case .none: nil
        }
    }

    /// The bots that can be enabled.
    public static let programs: [TelegramBot] = [.teleseerr, .overseerrBot]
}

/// Which bots the stack runs.
public enum TelegramBotSelection: Sendable, Equatable {
    case bot(TelegramBot)
    /// Several bots are enabled, each with its own token: they run together.
    case both([TelegramBot])
    /// Several bots are enabled but share a token: they would fight over the token's updates.
    case conflict([TelegramBot])

    /// The enabled bots, in `TelegramBot.programs` order.
    public var bots: [TelegramBot] {
        switch self {
        case .bot(.none): []
        case .bot(let bot): [bot]
        case .both(let bots), .conflict(let bots): bots
        }
    }
}

extension StackConfig {
    /// Bots enabled in `mediastack.json`, in `TelegramBot.programs` order.
    public var enabledTelegramBots: [TelegramBot] {
        TelegramBot.programs.filter { bot in containers.contains { $0.id == bot.serviceID && $0.enabled } }
    }

    /// Count-only view: no token is read, so several enabled bots are `.both` until `telegramBot(configFolder:)`.
    public var telegramBot: TelegramBotSelection {
        let enabled = enabledTelegramBots
        return enabled.count > 1 ? .both(enabled) : .bot(enabled.first ?? .none)
    }

    /// Each enabled bot's token, read from its env file (missing when the file or key is absent).
    public func telegramBotTokens(configFolder: URL) -> [TelegramBot: String] {
        var tokens: [TelegramBot: String] = [:]
        for bot in enabledTelegramBots {
            guard let envFile = bot.envFile, let key = bot.tokenKey,
                  let env = try? EnvFile.load(configFolder.appending(path: envFile)) else { continue }
            tokens[bot] = env[key] ?? ""
        }
        return tokens
    }

    /// `.conflict` only when two enabled bots would poll the same non-empty token; otherwise `.both`.
    public func telegramBot(tokens: [TelegramBot: String]) -> TelegramBotSelection {
        let enabled = enabledTelegramBots
        guard enabled.count > 1 else { return telegramBot }
        let used = enabled.compactMap { bot -> String? in
            let token = tokens[bot] ?? ""
            return token.isEmpty ? nil : token
        }
        return Set(used).count < used.count ? .conflict(enabled) : .both(enabled)
    }

    public func telegramBot(configFolder: URL) -> TelegramBotSelection {
        telegramBot(tokens: telegramBotTokens(configFolder: configFolder))
    }
}

/// `overseerr-bot.env`: settings of LetsGoDude's Overseerr Request via Telegram Bot.
public struct OverseerrBotSettings: Sendable, Equatable {
    public static let fileName = "overseerr-bot.env"
    /// Seerr's API as seen from inside the stack network.
    public static let seerrAPIURL = "http://seerr:5055/api/v1"

    public enum Key: String, CaseIterable, Sendable {
        case apiURL = "OVERSEERR_API_URL"
        case apiKey = "OVERSEERR_API_KEY"
        case telegramToken = "TELEGRAM_TOKEN"
        /// Empty = anyone who finds the bot can use it.
        case password = "PASSWORD"
    }
}

/// Starts and stops the Telegram bots so exactly the requested ones run (neither, one, or both). Bots
/// leaving are stopped and confirmed gone before the new ones start; any failure restores the previous state.
public struct TelegramBotSwitcher: Sendable {
    public typealias Log = @Sendable (String) -> Void

    public var runner: any CommandRunner
    public var tools: StatusChecker.Tools
    public var http: any HTTPClient
    public var configFolder: URL
    /// How long the started bot gets to reach a steady `running` state.
    public var runningTimeout: Duration
    public var pollInterval: Duration

    public init(runner: any CommandRunner = ProcessRunner(), tools: StatusChecker.Tools = .init(),
                http: any HTTPClient = URLSessionHTTPClient(timeout: .seconds(10)), configFolder: URL,
                runningTimeout: Duration = .seconds(60), pollInterval: Duration = .seconds(2)) {
        self.runner = runner
        self.tools = tools
        self.http = http
        self.configFolder = configFolder
        self.runningTimeout = runningTimeout
        self.pollInterval = pollInterval
    }

    public func apply(enabled target: Set<TelegramBot>, log: Log) async throws {
        let stack = try StackConfig.load(from: configFolder)
        for bot in TelegramBot.programs where target.contains(bot) { try validate(bot, stack: stack) }
        try validateDistinctTokens(target)

        let stackURL = configFolder.appending(path: StackConfig.fileName)
        let composeURL = configFolder.appending(path: StackConfig.composeFileName)
        let savedStack = try Data(contentsOf: stackURL)
        let savedCompose = try? Data(contentsOf: composeURL)
        let compose = ["compose", "-p", stack.projectName, "-f", composeURL.path]
        let old = stack.enabledTelegramBots
        let stopping = old.filter { !target.contains($0) }
        let starting = TelegramBot.programs.filter { target.contains($0) && !old.contains($0) }
        var started: [TelegramBot] = []
        var previousWebhook: [String: Any]?

        do {
            for bot in stopping {
                guard let id = bot.serviceID else { continue }
                log("stopping \(id)")
                try await docker(compose + ["stop", id], log: log)
                try await docker(compose + ["rm", "-f", id], log: log)
                let left = try await docker(compose + ["ps", "-q", id], log: log)
                guard left.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw SettingsError("\(id) is still running after stop")
                }
            }

            var updated = stack
            for index in updated.containers.indices
            where TelegramBot.programs.contains(where: { $0.serviceID == updated.containers[index].id }) {
                updated.containers[index].enabled = target.contains(TelegramBot(rawValue: updated.containers[index].id) ?? .none)
            }
            try updated.save(to: configFolder)
            try updated.writeCompose(to: configFolder)

            for bot in starting {
                guard let id = bot.serviceID else { continue }
                log("starting \(id)\(bot == .overseerrBot ? " (the first start builds its image)" : "")")
                started.append(bot)
                try await docker(compose + ["up", "-d", id], timeout: .seconds(900), log: log)
                try await waitRunning(updated.containerName(id), log: log)
            }

            // Only a Teleseerr change affects Seerr's webhook; an unrelated apply must not need Seerr.
            if old.contains(.teleseerr) != target.contains(.teleseerr) {
                previousWebhook = try await setWebhook(enabled: target.contains(.teleseerr), stack: stack, log: log)
            } else {
                log("Seerr webhook unchanged (Teleseerr is \(target.contains(.teleseerr) ? "enabled" : "disabled"))")
            }
            log("Telegram bots: \(Self.names(target))")
        } catch {
            var restored = ["mediastack.json", "compose.yml"]
            for bot in started.reversed() {
                guard let id = bot.serviceID else { continue }
                _ = try? await docker(compose + ["stop", id], log: log)
                _ = try? await docker(compose + ["rm", "-f", id], log: log)
                restored.insert("stopped \(id)", at: 0)
            }
            try? savedStack.write(to: stackURL, options: .atomic)
            if let savedCompose { try? savedCompose.write(to: composeURL, options: .atomic) }
            for bot in stopping {
                guard let id = bot.serviceID else { continue }
                if (try? await docker(compose + ["up", "-d", id], timeout: .seconds(900), log: log)) != nil {
                    restored.append("restarted \(id)")
                }
            }
            if let previousWebhook, (try? await postWebhook(previousWebhook, stack: stack)) != nil {
                restored.append("Seerr webhook")
            }
            let reason = (error as? SettingsError)?.description ?? "\(error)"
            throw SettingsError("\(reason); rolled back: \(restored.joined(separator: ", "))", rolledBack: true)
        }
    }

    /// Switches to exactly one bot (or off), stopping any other.
    public func `switch`(to target: TelegramBot, log: Log) async throws {
        try await apply(enabled: target == .none ? [] : [target], log: log)
    }

    public static func names<S: Sequence>(_ bots: S) -> String where S.Element == TelegramBot {
        let set = Set(bots)
        return set.isEmpty ? "off" : TelegramBot.programs.filter(set.contains).map(\.displayName).joined(separator: " and ")
    }

    /// Telegram allows one poller per token: two bots configured with the same token would fight over updates.
    func validateDistinctTokens(_ target: Set<TelegramBot>) throws {
        var seen: [String: TelegramBot] = [:]
        for bot in TelegramBot.programs where target.contains(bot) {
            guard let token = token(bot), !token.isEmpty else { continue }
            if let other = seen[token] {
                throw SettingsError("\(other.displayName) and \(bot.displayName) use the same Telegram bot token; "
                    + "Telegram allows only one poller per token, so give one of them a different token")
            }
            seen[token] = bot
        }
    }

    func token(_ bot: TelegramBot) -> String? {
        guard let envFile = bot.envFile, let key = bot.tokenKey,
              let env = try? EnvFile.load(configFolder.appending(path: envFile)) else { return nil }
        return env[key]
    }

    // MARK: Steps

    func validate(_ target: TelegramBot, stack: StackConfig) throws {
        guard let id = target.serviceID, let envFile = target.envFile, let tokenKey = target.tokenKey else { return }
        guard stack.containers.contains(where: { $0.id == id }) else {
            throw SettingsError("\(id) is not in the stack; run `mediastackctl add \(id)` first")
        }
        guard let env = try? EnvFile.load(configFolder.appending(path: envFile)) else {
            throw SettingsError("\(envFile) is missing")
        }
        guard !(env[tokenKey] ?? "").isEmpty else { throw SettingsError("\(tokenKey) in \(envFile) is empty") }
        // Remote (git) contexts are fetched by docker; only a local folder can be checked up front.
        if let build = stack.containers.first(where: { $0.id == id })?.build, RemoteBuildContext(build) == nil {
            let dockerfile = configFolder.appending(path: build).appending(path: "Dockerfile")
            guard FileManager.default.fileExists(atPath: dockerfile.path) else {
                throw SettingsError("\(build)/Dockerfile is missing in the config folder")
            }
        }
    }

    /// Running twice in a row with the same restart count (a crash-looping container is not).
    private func waitRunning(_ container: String, log: Log) async throws {
        let deadline = ContinuousClock.now + runningTimeout
        var lastRunning: String?
        while true {
            let result = try await runner.run(tools.docker, ["inspect", "-f", "{{.State.Status}} {{.RestartCount}}", container],
                                              timeout: .seconds(15))
            let state = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if result.status == 0, state.hasPrefix("running ") {
                if state == lastRunning { return }
                lastRunning = state
            } else {
                lastRunning = nil
            }
            guard ContinuousClock.now < deadline else {
                throw SettingsError("\(container) is not running (\(state.isEmpty ? "missing" : state))")
            }
            try await Task.sleep(for: pollInterval)
        }
    }

    /// Sets Seerr's webhook agent; returns its previous settings when they changed.
    private func setWebhook(enabled: Bool, stack: StackConfig, log: Log) async throws -> [String: Any]? {
        guard let api = seerrAPI(stack) else {
            log("Seerr is not in the stack; webhook unchanged")
            return nil
        }
        let previous = try await getWebhook(api)
        guard previous["enabled"] as? Bool != enabled else { return nil }
        var updated = previous
        updated["enabled"] = enabled
        do {
            try await postWebhook(updated, stack: stack)
            guard try await getWebhook(api)["enabled"] as? Bool == enabled else {
                throw SettingsError("Seerr kept its webhook \(enabled ? "disabled" : "enabled")")
            }
        } catch {
            try? await postWebhook(previous, stack: stack)
            throw error
        }
        log("Seerr webhook \(enabled ? "enabled" : "disabled")")
        return previous
    }

    private struct SeerrAPI { var url: URL; var key: String }

    private func seerrAPI(_ stack: StackConfig) -> SeerrAPI? {
        guard let port = stack.containers.first(where: { $0.id == "seerr" && $0.enabled })?.webPort,
              let data = try? Data(contentsOf: configFolder.appending(path: "seerr/settings.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let key = (object["main"] as? [String: Any])?["apiKey"] as? String else { return nil }
        return SeerrAPI(url: URL(string: "http://127.0.0.1:\(port)/api/v1/settings/notifications/webhook")!, key: key)
    }

    private func getWebhook(_ api: SeerrAPI) async throws -> [String: Any] {
        var request = URLRequest(url: api.url)
        request.setValue(api.key, forHTTPHeaderField: "X-Api-Key")
        let response = try await http.send(request)
        guard response.status == 200,
              let object = try JSONSerialization.jsonObject(with: response.body) as? [String: Any] else {
            throw SettingsError("GET Seerr webhook settings: HTTP \(response.status)")
        }
        return object
    }

    private func postWebhook(_ body: [String: Any], stack: StackConfig) async throws {
        guard let api = seerrAPI(stack) else { return }
        var request = URLRequest(url: api.url)
        request.httpMethod = "POST"
        request.setValue(api.key, forHTTPHeaderField: "X-Api-Key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let response = try await http.send(request)
        guard (200..<300).contains(response.status) else {
            throw SettingsError("POST Seerr webhook settings: HTTP \(response.status)")
        }
    }

    @discardableResult
    private func docker(_ arguments: [String], timeout: Duration = .seconds(300), log: Log) async throws -> String {
        let result = try await runner.run(tools.docker, arguments, timeout: timeout)
        for line in (result.stdout + result.stderr).split(separator: "\n").suffix(20) { log("  \(line)") }
        guard result.status == 0 else {
            let message = [result.stderr, result.stdout].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? "exit \(result.status)"
            throw SettingsError("docker \(arguments.dropFirst(5).joined(separator: " ")): \(message)")
        }
        return result.stdout
    }
}
