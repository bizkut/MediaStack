import Foundation
import Synchronization
import Testing
@testable import MediaStackCore

private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

// MARK: - Compose and updates for built services

@Suite struct BuiltServiceTests {
    private let base = StackConfig(dataRoot: "/Volumes/Media", puid: 501, pgid: 20, timeZone: "Europe/Berlin",
                                   containers: StackConfig.defaults(dataRoot: "/Volumes/Media").containers + [.teleseerr])

    /// The Overseerr bot as an existing mediastack.json stores it: built from a folder in the config folder.
    private func localBot() throws -> ContainerSpec {
        try JSONDecoder().decode(ContainerSpec.self, from: Data("""
            {"build":"build/overseerr-bot","configMount":"/app/data","enabled":true,"envFile":"overseerr-bot.env",
             "environment":{},"group":"requests","id":"overseerr-bot","image":"mediastack/overseerr-telegram-bot:local",
             "initProcess":false,"mountsData":false,"name":"Overseerr Telegram Bot","ports":[],"runAsStackUser":true}
            """.utf8))
    }

    @Test func localBuildFolderKeepsItsRelativeContext() throws {
        var config = base
        config.containers.append(try localBot())
        let yaml = config.composeYAML()
        #expect(yaml.contains("""
              overseerr-bot:
                image: "mediastack/overseerr-telegram-bot:local"
                build:
                  context: "./build/overseerr-bot"
                  dockerfile: "Dockerfile"
                container_name: "overseerr-bot"
                restart: unless-stopped
                user: "501:20"
                environment:
                  PGID: "20"
                  PUID: "501"
                  TZ: "Europe/Berlin"
                env_file: "./overseerr-bot.env"
                volumes:
                  - "./overseerr-bot:/app/data"
            """))
        #expect(!yaml.contains("pull_policy"))
        // Compose resolves the context against compose.yml's folder, the config folder.
        let folder = URL(fileURLWithPath: "/cfg", isDirectory: true)
        #expect(URL(fileURLWithPath: "./build/overseerr-bot", relativeTo: folder).standardizedFileURL.path
            == "/cfg/build/overseerr-bot")
    }

    @Test func presetBuildsFromThePinnedUpstreamCommitVerbatim() throws {
        let url = "https://github.com/LetsGoDude/OverseerrRequestViaTelegramBot.git#ba78824a84ffbbcdd5beda51d3d16e735c24d4db"
        #expect(ContainerSpec.overseerrBot.build == url)
        var config = base
        var bot = ContainerSpec.overseerrBot
        bot.enabled = true
        config.containers.append(bot)
        let yaml = config.composeYAML()
        #expect(yaml.contains("""
              overseerr-bot:
                image: "mediastack/overseerr-telegram-bot:local"
                build:
                  context: "\(url)"
                  dockerfile: "Dockerfile"
                container_name: "overseerr-bot"
            """))
        #expect(!yaml.contains("./https:"))
    }

    @Test(arguments: [
        ("https://github.com/owner/repo.git#ba78824a84ffbbcdd5beda51d3d16e735c24d4db",
         "https://github.com/owner/repo.git", "ba78824a84ffbbcdd5beda51d3d16e735c24d4db", "github.com/owner/repo@ba78824"),
        ("https://github.com/owner/repo.git", "https://github.com/owner/repo.git", nil, "github.com/owner/repo"),
        ("https://github.com/owner/repo.git#v4.0.0:docker", "https://github.com/owner/repo.git", "v4.0.0",
         "github.com/owner/repo@v4.0.0"),
        ("https://example.com/repo.git#:docker", "https://example.com/repo.git", nil, "example.com/repo"),
        ("git@github.com:owner/repo.git#main", "git@github.com:owner/repo.git", "main", "github.com/owner/repo@main"),
    ] as [(String, String, String?, String)])
    func remoteContextsParse(_ context: String, _ repository: String, _ ref: String?, _ summary: String) throws {
        let remote = try #require(RemoteBuildContext(context))
        #expect(remote.repository == repository && remote.ref == ref && remote.summary == summary)
    }

    @Test(arguments: ["build/overseerr-bot", "./build/overseerr-bot", "/opt/src/bot", "bot#main"])
    func localContextsAreNotRemote(_ context: String) {
        #expect(RemoteBuildContext(context) == nil)
    }

    @Test func servicesWithoutBuildRenderAsBefore() throws {
        var withDisabledBot = base
        withDisabledBot.containers.append(.overseerrBot)
        #expect(withDisabledBot.composeYAML() == base.composeYAML())
        #expect(!base.composeYAML().contains("build:"))
        // An old mediastack.json (no `build` key) decodes to a pulled image.
        let encoded = try JSONEncoder().encode(ContainerSpec.teleseerr)
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "build")
        let decoded = try JSONDecoder().decode(ContainerSpec.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded == .teleseerr)
    }

    @Test func overseerrBotPresetIsDisabledAndNotInTheDefaults() {
        let preset = ContainerSpec.overseerrBot
        #expect(!preset.enabled && preset.ports.isEmpty && preset.webPort == nil && preset.health == nil)
        #expect(preset.runAsStackUser == true && preset.group == .requests)
        #expect(ContainerSpec.presets.contains(preset))
        #expect(!StackConfig.defaults(dataRoot: "/d").containers.contains { $0.id == "overseerr-bot" })
    }

    @Test func updateCheckSkipsBuiltServicesWithoutDockerOrRegistry() async throws {
        var config = base
        var bot = ContainerSpec.overseerrBot
        bot.enabled = true
        config.containers.append(bot)
        let service = try #require(config.serviceDefinitions(configFolder: testConfig).first { $0.id == "overseerr-bot" })
        #expect(service.updater == .localBuild(context: bot.build!))
        let runner = FakeRunner([:])
        let http = FakeHTTP { _ in HTTPResponse(status: 500) }
        let checker = UpdateChecker(http: http, runner: runner, tools: testTools, now: { fixedDate })
        let info = try #require(await checker.check(service, runningVersion: nil))
        #expect(info.note == "built from github.com/LetsGoDude/OverseerrRequestViaTelegramBot@ba78824")
        #expect(!info.updateAvailable && info.error == nil)

        var local = base
        local.containers.append(try localBot())
        let localService = try #require(local.serviceDefinitions(configFolder: testConfig).first { $0.id == "overseerr-bot" })
        #expect(localService.updater == .localBuild(context: "build/overseerr-bot"))
        let localInfo = try #require(await checker.check(localService, runningVersion: nil))
        #expect(localInfo.note == "built locally from build/overseerr-bot")
        #expect(runner.calls.withLock { $0 }.isEmpty && http.requests.withLock { $0 }.isEmpty)

        let updaterRunner = FakeRunner([:])
        let updater = ServiceUpdater(runner: updaterRunner, tools: testTools, control: { _, _ in Issue.record("control") },
                                     isHealthy: { _ in true })
        await #expect(throws: UpdateError.self) {
            try await updater.update(service, to: UpdateInfo(updateAvailable: true, checkedAt: fixedDate)) { _ in }
        }
        #expect(updaterRunner.calls.withLock { $0 }.isEmpty)
    }
}

// MARK: - Switcher

final class LockedBox<T>: @unchecked Sendable {
    let lock = NSLock()
    var value: T
    init(_ value: T) { self.value = value }
    func with<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&value) } }
}

/// A config folder with Seerr, Teleseerr (enabled unless `current` says otherwise) and the Overseerr bot, built
/// from `overseerrBuild` (default: a local folder, as in existing config folders).
struct Fixture {
    let folder: URL
    let compose: String
    let webhookEnabled: LockedBox<Bool>
    let http: FakeHTTP

    init(current: TelegramBot = .teleseerr, overseerrInStack: Bool = true, overseerrToken: String? = "123:abc",
         overseerrBuild: String = "build/overseerr-bot", dockerfile: Bool = true, postStatus: Int = 200) throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "mediastack-bot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var config = StackConfig(dataRoot: "/d", puid: 501, pgid: 20, timeZone: "UTC",
                                 containers: StackConfig.defaults(dataRoot: "/d").containers.filter { $0.id == "seerr" }
                                     + [.teleseerr] + (overseerrInStack ? [.overseerrBot] : []))
        for index in config.containers.indices where config.containers[index].id == "overseerr-bot" {
            config.containers[index].build = overseerrBuild
        }
        for index in config.containers.indices where TelegramBot.programs.contains(where: { $0.serviceID == config.containers[index].id }) {
            config.containers[index].enabled = config.containers[index].id == current.serviceID
        }
        try config.save(to: folder)
        try config.writeCompose(to: folder)
        try Data("TELEGRAM_BOT_TOKEN=123:abc\n".utf8).write(to: folder.appending(path: "teleseerr.env"))
        if let overseerrToken {
            try Data("OVERSEERR_API_URL=http://seerr:5055/api/v1\nTELEGRAM_TOKEN=\(overseerrToken)\n".utf8)
                .write(to: folder.appending(path: "overseerr-bot.env"))
        }
        if dockerfile {
            let build = folder.appending(path: "build/overseerr-bot")
            try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
            try Data("FROM python:3.11-slim\n".utf8).write(to: build.appending(path: "Dockerfile"))
        }
        try FileManager.default.createDirectory(at: folder.appending(path: "seerr"), withIntermediateDirectories: true)
        try Data(#"{"main":{"apiKey":"seerr-key"}}"#.utf8).write(to: folder.appending(path: "seerr/settings.json"))
        compose = "\(testDocker) compose -p mediastack -f \(folder.path)/compose.yml"
        let enabled = LockedBox(current == .teleseerr)
        webhookEnabled = enabled
        http = FakeHTTP { request in
            #expect(request.value(forHTTPHeaderField: "X-Api-Key") == "seerr-key")
            #expect(request.url?.absoluteString == "http://127.0.0.1:5055/api/v1/settings/notifications/webhook")
            if request.httpMethod == "POST" {
                guard postStatus == 200 else { return HTTPResponse(status: postStatus) }
                let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
                #expect(body?["types"] as? Int == 4062)
                enabled.with { $0 = body?["enabled"] as? Bool ?? false }
                return HTTPResponse(status: 200, body: Data("{}".utf8))
            }
            let on = enabled.with { $0 }
            return HTTPResponse(status: 200, body: Data(#"{"enabled":\#(on),"types":4062,"options":{}}"#.utf8))
        }
    }

    func switcher(_ runner: any CommandRunner) -> TelegramBotSwitcher {
        TelegramBotSwitcher(runner: runner, tools: testTools, http: http, configFolder: folder,
                            runningTimeout: .milliseconds(200), pollInterval: .milliseconds(1))
    }

    func stack() throws -> StackConfig { try StackConfig.load(from: folder) }
    func file(_ name: String) throws -> Data { try Data(contentsOf: folder.appending(path: name)) }
    func remove() { try? FileManager.default.removeItem(at: folder) }
}

/// docker: `ps -q` answers empty (stopped), inspect answers running; `failUp` makes `up -d <id>` fail.
private func dockerRunner(failUp: String? = nil, onUp: (@Sendable (String) -> Void)? = nil) -> ScriptedRunner {
    ScriptedRunner { _, arguments in
        if arguments.first == "inspect" { return CommandResult(status: 0, stdout: "running 0\n") }
        if arguments.contains("up"), let id = arguments.last {
            onUp?(id)
            if id == failUp { return CommandResult(status: 1, stderr: "build failed") }
        }
        return CommandResult(status: 0)
    }
}

@Suite struct TelegramBotSwitcherTests {
    @Test func switchStopsTheOldBotBeforeStartingTheNewOneThenDisablesTheWebhook() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let stateAtUp = LockedBox<(json: StackConfig?, webhookCalls: Int)>((nil, -1))
        let runner = dockerRunner(onUp: { _ in
            stateAtUp.with { $0 = (try? fixture.stack(), fixture.http.requests.withLock { $0.count }) }
        })
        try await fixture.switcher(runner).switch(to: .overseerrBot) { _ in }

        let c = fixture.compose
        #expect(runner.calls.withLock { $0 } == [
            "\(c) stop teleseerr", "\(c) rm -f teleseerr", "\(c) ps -q teleseerr",
            "\(c) up -d overseerr-bot",
            "\(testDocker) inspect -f {{.State.Status}} {{.RestartCount}} overseerr-bot",
            "\(testDocker) inspect -f {{.State.Status}} {{.RestartCount}} overseerr-bot",
        ])
        // mediastack.json was saved exclusively before `up`; Seerr was not touched yet.
        #expect(stateAtUp.with { $0.json?.telegramBot } == .bot(.overseerrBot))
        #expect(stateAtUp.with { $0.webhookCalls } == 0)
        #expect(try fixture.stack().telegramBot == .bot(.overseerrBot))
        let compose = String(decoding: try fixture.file("compose.yml"), as: UTF8.self)
        #expect(compose.contains("  overseerr-bot:") && !compose.contains("  teleseerr:"))
        #expect(fixture.webhookEnabled.with { $0 } == false)
        #expect(fixture.http.requests.withLock { $0.map { $0.httpMethod ?? "GET" } } == ["GET", "POST", "GET"])
    }

    @Test func oldBotStillRunningAfterStopAbortsBeforeTheNewOneStarts() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let json = try fixture.file("mediastack.json")
        let runner = ScriptedRunner { _, arguments in
            arguments.contains("ps") ? CommandResult(status: 0, stdout: "abc123\n") : CommandResult(status: 0)
        }
        await #expect(throws: SettingsError.self) { try await fixture.switcher(runner).switch(to: .overseerrBot) { _ in } }
        let calls = runner.calls.withLock { $0 }
        #expect(!calls.contains("\(fixture.compose) up -d overseerr-bot"))
        #expect(calls.last == "\(fixture.compose) up -d teleseerr")
        #expect(try fixture.file("mediastack.json") == json)
        #expect(fixture.http.requests.withLock { $0 }.isEmpty)
    }

    @Test func failedStartRestoresFilesRestartsTheOldBotAndLeavesTheWebhook() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let json = try fixture.file("mediastack.json")
        let compose = try fixture.file("compose.yml")
        let runner = dockerRunner(failUp: "overseerr-bot")
        let error = await #expect(throws: SettingsError.self) {
            try await fixture.switcher(runner).switch(to: .overseerrBot) { _ in }
        }
        #expect(error?.rolledBack == true)
        #expect(error?.description.contains("restarted teleseerr") == true)
        let c = fixture.compose
        #expect(runner.calls.withLock { $0 } == [
            "\(c) stop teleseerr", "\(c) rm -f teleseerr", "\(c) ps -q teleseerr",
            "\(c) up -d overseerr-bot",
            "\(c) stop overseerr-bot", "\(c) rm -f overseerr-bot",
            "\(c) up -d teleseerr",
        ])
        #expect(try fixture.file("mediastack.json") == json)
        #expect(try fixture.file("compose.yml") == compose)
        #expect(fixture.webhookEnabled.with { $0 } == true)
        #expect(fixture.http.requests.withLock { $0 }.isEmpty)
    }

    @Test func webhookFailureRollsBackEverythingIncludingTheWebhook() async throws {
        // Switching to Teleseerr from the Overseerr bot: Seerr refuses the change.
        let fixture = try Fixture(current: .overseerrBot, postStatus: 500)
        defer { fixture.remove() }
        let json = try fixture.file("mediastack.json")
        let runner = dockerRunner()
        await #expect(throws: SettingsError.self) { try await fixture.switcher(runner).switch(to: .teleseerr) { _ in } }
        let c = fixture.compose
        #expect(runner.calls.withLock { $0 }.suffix(3) == [
            "\(c) stop teleseerr", "\(c) rm -f teleseerr", "\(c) up -d overseerr-bot",
        ])
        #expect(try fixture.file("mediastack.json") == json)
        #expect(fixture.webhookEnabled.with { $0 } == false)
    }

    @Test func noneStopsTheBotDisablesBothAndTheWebhookWithoutStartingAnything() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let runner = dockerRunner()
        try await fixture.switcher(runner).switch(to: .none) { _ in }
        let c = fixture.compose
        #expect(runner.calls.withLock { $0 } == ["\(c) stop teleseerr", "\(c) rm -f teleseerr", "\(c) ps -q teleseerr"])
        #expect(try fixture.stack().telegramBot == .bot(.none))
        #expect(fixture.webhookEnabled.with { $0 } == false)
    }

    @Test func sharedTokenIsAConflictAndSwitchingStopsOnlyTheOtherBot() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var config = try fixture.stack()
        for index in config.containers.indices { config.containers[index].enabled = true }
        try config.save(to: fixture.folder)
        // Both env files hold the same token 123:abc.
        #expect(config.telegramBot == .both([.teleseerr, .overseerrBot]))
        #expect(config.telegramBot(configFolder: fixture.folder) == .conflict([.teleseerr, .overseerrBot]))
        let runner = dockerRunner()
        try await fixture.switcher(runner).switch(to: .teleseerr) { _ in }
        let c = fixture.compose
        // Teleseerr already runs: only the Overseerr bot is stopped.
        #expect(runner.calls.withLock { $0 } == [
            "\(c) stop overseerr-bot", "\(c) rm -f overseerr-bot", "\(c) ps -q overseerr-bot",
        ])
        #expect(try fixture.stack().telegramBot == .bot(.teleseerr))
    }

    @Test func bothBotsRunTogetherWithDifferentTokens() async throws {
        let fixture = try Fixture(overseerrToken: "456:def")
        defer { fixture.remove() }
        let runner = dockerRunner()
        try await fixture.switcher(runner).apply(enabled: [.teleseerr, .overseerrBot]) { _ in }
        let c = fixture.compose
        // Teleseerr keeps running; only the Overseerr bot starts.
        #expect(runner.calls.withLock { $0 } == [
            "\(c) up -d overseerr-bot",
            "\(testDocker) inspect -f {{.State.Status}} {{.RestartCount}} overseerr-bot",
            "\(testDocker) inspect -f {{.State.Status}} {{.RestartCount}} overseerr-bot",
        ])
        let stack = try fixture.stack()
        #expect(stack.telegramBot == .both([.teleseerr, .overseerrBot]))
        #expect(stack.telegramBot(configFolder: fixture.folder) == .both([.teleseerr, .overseerrBot]))
        // Teleseerr stayed enabled, so Seerr was not contacted at all.
        #expect(fixture.webhookEnabled.with { $0 } == true)
        #expect(fixture.http.requests.withLock { $0 }.isEmpty)
    }

    @Test func sameTokenIsRefusedBeforeAnyDockerCall() async throws {
        let fixture = try Fixture(current: .none)
        defer { fixture.remove() }
        let json = try fixture.file("mediastack.json")
        let runner = dockerRunner()
        let error = await #expect(throws: SettingsError.self) {
            try await fixture.switcher(runner).apply(enabled: [.teleseerr, .overseerrBot]) { _ in }
        }
        #expect(error?.description.contains("use the same Telegram bot token") == true)
        #expect(runner.calls.withLock { $0 }.isEmpty)
        #expect(fixture.http.requests.withLock { $0 }.isEmpty)
        #expect(try fixture.file("mediastack.json") == json)
    }

    @Test(arguments: [
        ("missing env", Fixture.Variant.missingEnv, "overseerr-bot.env is missing"),
        ("empty token", .emptyToken, "TELEGRAM_TOKEN in overseerr-bot.env is empty"),
        ("not in stack", .notInStack, "mediastackctl add overseerr-bot"),
        ("no Dockerfile", .noDockerfile, "build/overseerr-bot/Dockerfile is missing"),
    ])
    func validationFailuresMakeNoDockerOrSeerrCalls(_ name: String, _ variant: Fixture.Variant, _ message: String) async throws {
        let fixture = try variant.fixture()
        defer { fixture.remove() }
        let json = try fixture.file("mediastack.json")
        let runner = FakeRunner([:])
        let error = await #expect(throws: SettingsError.self) { try await fixture.switcher(runner).switch(to: .overseerrBot) { _ in } }
        #expect(error?.description.contains(message) == true, "\(name): \(error?.description ?? "")")
        #expect(error?.rolledBack == false)
        #expect(runner.calls.withLock { $0 }.isEmpty)
        #expect(fixture.http.requests.withLock { $0 }.isEmpty)
        #expect(try fixture.file("mediastack.json") == json)
    }

    @Test func remoteBuildContextNeedsNoLocalDockerfile() async throws {
        let fixture = try Fixture(overseerrBuild: ContainerSpec.overseerrBot.build!, dockerfile: false)
        defer { fixture.remove() }
        let runner = dockerRunner()
        try await fixture.switcher(runner).switch(to: .overseerrBot) { _ in }
        #expect(runner.calls.withLock { $0 }.contains("\(fixture.compose) up -d overseerr-bot"))
        #expect(try fixture.stack().telegramBot == .bot(.overseerrBot))
        let compose = String(decoding: try fixture.file("compose.yml"), as: UTF8.self)
        #expect(compose.contains("context: \"\(ContainerSpec.overseerrBot.build!)\""))
    }
}

extension Fixture {
    enum Variant: Sendable, CustomTestStringConvertible {
        case missingEnv, emptyToken, notInStack, noDockerfile
        var testDescription: String { "\(self)" }
        func fixture() throws -> Fixture {
            switch self {
            case .missingEnv: try Fixture(overseerrToken: nil)
            case .emptyToken: try Fixture(overseerrToken: "")
            case .notInStack: try Fixture(overseerrInStack: false)
            case .noDockerfile: try Fixture(dockerfile: false)
            }
        }
    }
}

// MARK: - CLI

@Suite struct CTLArgumentsTests {
    @Test func telegramBotStatusAndSwitchParse() throws {
        let status = try #require(CTLArguments.parse(["telegram-bot"]))
        #expect(status.command == "telegram-bot" && status.target == nil)
        let switching = try #require(CTLArguments.parse(["--config", "/tmp/c", "telegram-bot", "overseerr-bot"]))
        #expect(switching.target == "overseerr-bot")
        #expect(switching.configFolder == URL(fileURLWithPath: "/tmp/c"))
        #expect(CTLArguments.parse(["telegram-bot", "none"])?.target == "none")
        #expect(CTLArguments.parse(["telegram-bot", "teleseerr"])?.target == "teleseerr")
    }

    @Test func invalidCommandLinesAreRejected() {
        #expect(CTLArguments.parse(["telegram-bot", "overseerr"]) == nil)
        #expect(CTLArguments.parse(["telegram-bot", "teleseerr", "none"]) == nil)
        #expect(CTLArguments.parse(["status", "radarr"]) == nil)
        #expect(CTLArguments.parse(["--config"]) == nil)
        #expect(CTLArguments.parse([]) == nil)
    }

    @Test func existingCommandsKeepTheirOptions() throws {
        let update = try #require(CTLArguments.parse(["update", "radarr", "--force"]))
        #expect(update.command == "update" && update.target == "radarr" && update.force)
        let initArgs = try #require(CTLArguments.parse(["init", "--data", "/d", "--project", "p", "--defaults", "/x"]))
        #expect(initArgs.dataRoot == "/d" && initArgs.projectName == "p" && initArgs.defaultsFolder == URL(fileURLWithPath: "/x"))
        #expect(CTLArguments.parse(["connections", "--fix", "--json"]).map { $0.fix && $0.json } == true)
    }
}
