import Foundation
import Testing
@testable import MediaStackCore

@Suite struct OnboardingTests {
    private func temp() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "mediastack-onboarding-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func neverRunner() -> ScriptedRunner {
        ScriptedRunner { executable, arguments in
            Issue.record("unexpected command: \(executable) \(arguments.joined(separator: " "))")
            return CommandResult(status: 0)
        }
    }

    // MARK: Docker

    @Test func dockerCheckReportsReadyWithVersionAndEngine() async {
        let runner = ScriptedRunner { executable, arguments in
            #expect(executable == "/opt/homebrew/bin/docker")
            #expect(arguments == ["info", "--format", "{{.ServerVersion}}|{{.Name}}"])
            return CommandResult(status: 0, stdout: "28.5.1|orbstack\n")
        }
        let check = DockerCheck(runner: runner, dockerPath: { "/opt/homebrew/bin/docker" })
        let status = await check.check()
        #expect(status == .ready(version: "28.5.1", engine: "orbstack"))
    }

    @Test func dockerCheckReportsMissingWhenNoCLIIsFound() async {
        let runner = neverRunner()
        let check = DockerCheck(runner: runner, dockerPath: { nil })
        let status = await check.check()
        #expect(status == .missing)
        #expect(runner.calls.withLock { $0 }.isEmpty)
    }

    @Test func dockerCheckReportsDaemonDownWithTheFirstErrorLine() async {
        let runner = ScriptedRunner { _, _ in
            CommandResult(status: 1, stderr: "Cannot connect to the Docker daemon at unix:///var/run/docker.sock\nmore\n")
        }
        let check = DockerCheck(runner: runner, dockerPath: { "/usr/local/bin/docker" })
        let status = await check.check()
        #expect(status == .notRunning("Cannot connect to the Docker daemon at unix:///var/run/docker.sock"))
    }

    // MARK: Inspection

    @Test func inspectionDistinguishesEveryConfigFolderState() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(ConfigFolderInspection.inspect(root.appending(path: "missing")) == .missing)

        let empty = root.appending(path: "empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try "".write(to: empty.appending(path: ".DS_Store"), atomically: true, encoding: .utf8)
        #expect(ConfigFolderInspection.inspect(empty) == .empty)

        let stackFolder = root.appending(path: "stack")
        try FileManager.default.createDirectory(at: stackFolder, withIntermediateDirectories: true)
        var stack = StackConfig.defaults(dataRoot: "/data")
        stack.projectName = "adopted"
        try stack.save(to: stackFolder)
        try FileManager.default.createDirectory(at: stackFolder.appending(path: "radarr"), withIntermediateDirectories: true)
        try "x".write(to: stackFolder.appending(path: "radarr/config.xml"), atomically: true, encoding: .utf8)
        #expect(ConfigFolderInspection.inspect(stackFolder) == .stack(stack))

        let plain = root.appending(path: "plain")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        try "x".write(to: plain.appending(path: "notes.txt"), atomically: true, encoding: .utf8)
        #expect(ConfigFolderInspection.inspect(plain) == .notAStack)

        let broken = root.appending(path: "broken")
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try "{not json".write(to: broken.appending(path: StackConfig.fileName), atomically: true, encoding: .utf8)
        guard case .invalid(let message) = ConfigFolderInspection.inspect(broken) else {
            Issue.record("expected .invalid, got \(ConfigFolderInspection.inspect(broken))")
            return
        }
        #expect(message.contains(StackConfig.fileName))
    }

    // MARK: Adoption

    @Test func adoptRefreshesThisMachinesUserAndAlwaysRewritesCompose() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        var stack = StackConfig.defaults(dataRoot: "/data")
        stack.puid = 1
        stack.pgid = 2
        stack.timeZone = "UTC"
        try stack.save(to: root)
        try "stale".write(to: root.appending(path: StackConfig.composeFileName), atomically: true, encoding: .utf8)

        let adopter = StackAdopter(userID: 501, groupID: 20, timeZone: "Europe/Berlin")
        let adoption = try adopter.adopt(configFolder: root)

        #expect(adoption.changedFields == ["puid", "pgid", "timeZone"])
        #expect(adoption.stack.puid == 501)
        #expect(adoption.stack.pgid == 20)
        #expect(adoption.stack.timeZone == "Europe/Berlin")
        #expect(try StackConfig.load(from: root) == adoption.stack)
        let compose = try String(contentsOf: root.appending(path: StackConfig.composeFileName), encoding: .utf8)
        #expect(compose == adoption.stack.composeYAML())
    }

    @Test func adoptLeavesMatchingFieldsAloneButStillRewritesCompose() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        var stack = StackConfig.defaults(dataRoot: "/data")
        stack.puid = 501
        stack.pgid = 20
        stack.timeZone = "Europe/Berlin"
        try stack.save(to: root)
        try "stale".write(to: root.appending(path: StackConfig.composeFileName), atomically: true, encoding: .utf8)

        let adoption = try StackAdopter(userID: 501, groupID: 20, timeZone: "Europe/Berlin")
            .adopt(configFolder: root)

        #expect(adoption.changedFields.isEmpty)
        #expect(try StackConfig.load(from: root) == stack)
        let compose = try String(contentsOf: root.appending(path: StackConfig.composeFileName), encoding: .utf8)
        #expect(compose == stack.composeYAML())
    }

    // MARK: Plex link

    private func plexHome(_ root: URL) throws -> (home: URL, support: URL, link: URL) {
        let home = root.appending(path: "home")
        let support = home.appending(path: "Library/Application Support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return (home, support, support.appending(path: "Plex Media Server"))
    }

    @Test func linkIsANoOpWhenTheSymlinkAlreadyPointsAtTheConfigFolder() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appending(path: "config")
        let runner = neverRunner()
        let link = PlexLink(runner: runner, apps: NeverRunningApps(), tools: testTools, homeDirectory: root.appending(path: "home"))
        let target = link.plexDataTarget(configFolder: config)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let places = try plexHome(root)
        try FileManager.default.createSymbolicLink(at: places.link, withDestinationURL: target)

        let outcome = try link.link(configFolder: config)
        #expect(outcome == .unchanged)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: places.link.path) == target.path)
        #expect(runner.calls.withLock { $0 }.isEmpty)
    }

    @Test func linkMovesRealPlexDataAsideTimestampedAndNeverDeletesIt() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appending(path: "config")
        let places = try plexHome(root)
        try FileManager.default.createDirectory(at: places.link, withIntermediateDirectories: true)
        try "library".write(to: places.link.appending(path: "Media.localized"), atomically: true, encoding: .utf8)

        let link = PlexLink(runner: neverRunner(), apps: NeverRunningApps(), tools: testTools, homeDirectory: places.home)
        let outcome = try link.link(configFolder: config)

        guard case .movedExistingData(let aside) = outcome else {
            Issue.record("expected .movedExistingData, got \(outcome)")
            return
        }
        #expect(aside.deletingLastPathComponent().standardizedFileURL.path == places.support.standardizedFileURL.path)
        let prefix = "Plex Media Server.before-mediastack-"
        #expect(aside.lastPathComponent.hasPrefix(prefix))
        let stamp = String(aside.lastPathComponent.dropFirst(prefix.count))
        #expect(stamp.range(of: #"^\d{8}-\d{6}$"#, options: .regularExpression) != nil)
        #expect(try String(contentsOf: aside.appending(path: "Media.localized"), encoding: .utf8) == "library")
        let target = link.plexDataTarget(configFolder: config)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: places.link.path) == target.path)
    }

    @Test func linkRefusesToMoveRealPlexDataWhilePlexIsRunning() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appending(path: "config")
        let places = try plexHome(root)
        try FileManager.default.createDirectory(at: places.link, withIntermediateDirectories: true)
        try "library".write(to: places.link.appending(path: "Media.localized"), atomically: true, encoding: .utf8)
        let plex = FakePlex(running: true)
        let link = PlexLink(runner: neverRunner(), apps: plex, tools: testTools, homeDirectory: places.home)

        #expect(throws: PlexLinkError.plexRunning) { try link.link(configFolder: config) }
        #expect(FileManager.default.fileExists(atPath: places.link.appending(path: "Media.localized").path))
        #expect((try? FileManager.default.attributesOfItem(atPath: places.link.path)[.type] as? FileAttributeType) == .typeDirectory)
        // Nothing was moved aside.
        let supportEntries = try FileManager.default.contentsOfDirectory(atPath: places.support.path)
        #expect(!supportEntries.contains { $0.contains(".before-mediastack-") })
    }

    @Test func linkReplacesAForeignSymlinkWithoutTouchingItsTarget() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appending(path: "config")
        let places = try plexHome(root)
        let foreign = root.appending(path: "foreign-plex")
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: places.link, withDestinationURL: foreign)
        let link = PlexLink(runner: neverRunner(), apps: NeverRunningApps(), tools: testTools, homeDirectory: places.home)

        let outcome = try link.link(configFolder: config)
        #expect(outcome == .replacedSymlink(previous: foreign.path))
        #expect(FileManager.default.fileExists(atPath: foreign.path))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: places.link.path)
                == link.plexDataTarget(configFolder: config).path)
    }

    @Test func linkCreatesTheTargetFolderAndLinkWhenNothingExists() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appending(path: "config")
        let places = try plexHome(root)
        let link = PlexLink(runner: neverRunner(), apps: NeverRunningApps(), tools: testTools, homeDirectory: places.home)

        #expect(!link.isPlexDataLinked(to: config))
        let outcome = try link.link(configFolder: config)
        #expect(outcome == .linked)
        let target = link.plexDataTarget(configFolder: config)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory))
        #expect(isDirectory.boolValue)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: places.link.path) == target.path)
        // The hourly preferences export only runs for this config folder.
        #expect(link.isPlexDataLinked(to: config))
        #expect(!link.isPlexDataLinked(to: root.appending(path: "other-config")))
        // Calling it again is a no-op.
        let repeated = try link.link(configFolder: config)
        #expect(repeated == .unchanged)
    }

    // MARK: Plex preferences

    @Test func importRunsOnlyWhenTheLocalDomainIsMissingAndThePlistExists() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = root.appending(path: "plex/Preferences.plist")
        try FileManager.default.createDirectory(at: preferences.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "plist".write(to: preferences, atomically: true, encoding: .utf8)
        let read = "/usr/bin/defaults read com.plexapp.plexmediaserver"
        let importCommand = "/usr/bin/defaults import com.plexapp.plexmediaserver \(preferences.path)"

        let present = FakeRunner([read: CommandResult(status: 0, stdout: "{\n  a = b;\n}")])
        let presentLink = PlexLink(runner: present, apps: NeverRunningApps(), tools: testTools, homeDirectory: root)
        let importedPresent = try await presentLink.importPreferencesIfMissing(configFolder: root)
        #expect(importedPresent == false)
        #expect(present.calls.withLock { $0 } == [read])

        let missing = FakeRunner([
            read: CommandResult(status: 1, stderr: "The domain/default pair does not exist"),
            importCommand: CommandResult(status: 0),
        ])
        let missingLink = PlexLink(runner: missing, apps: NeverRunningApps(), tools: testTools, homeDirectory: root)
        let importedMissing = try await missingLink.importPreferencesIfMissing(configFolder: root)
        #expect(importedMissing == true)
        #expect(missing.calls.withLock { $0 } == [read, importCommand])
    }

    @Test func importDoesNothingWithoutAPreferencesFile() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = neverRunner()
        let link = PlexLink(runner: runner, apps: NeverRunningApps(), tools: testTools, homeDirectory: root)
        let imported = try await link.importPreferencesIfMissing(configFolder: root)
        #expect(imported == false)
        #expect(runner.calls.withLock { $0 }.isEmpty)
    }

    @Test func importRefusesToTouchPreferencesWhilePlexIsRunning() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = root.appending(path: "plex/Preferences.plist")
        try FileManager.default.createDirectory(at: preferences.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "plist".write(to: preferences, atomically: true, encoding: .utf8)
        let read = "/usr/bin/defaults read com.plexapp.plexmediaserver"
        let runner = FakeRunner([read: CommandResult(status: 1, stderr: "missing")])
        let link = PlexLink(runner: runner, apps: FakePlex(running: true), tools: testTools, homeDirectory: root)

        await #expect(throws: PlexLinkError.plexRunning) {
            try await link.importPreferencesIfMissing(configFolder: root)
        }
        #expect(runner.calls.withLock { $0 } == [read])
    }

    @Test func exportWritesOnlyOnChangeWithPrivatePermissions() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let export = "/usr/bin/defaults export com.plexapp.plexmediaserver -"
        let destination = root.appending(path: "plex/Preferences.plist")
        func link(_ plist: String) -> PlexLink {
            PlexLink(runner: FakeRunner([export: CommandResult(status: 0, stdout: plist)]),
                     apps: NeverRunningApps(), tools: testTools, homeDirectory: root)
        }

        let firstExport = try await link("one").exportPreferencesIfChanged(configFolder: root)
        #expect(firstExport == true)
        #expect(try String(contentsOf: destination, encoding: .utf8) == "one")
        let permissions = try FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions] as? Int
        #expect(permissions.map { $0 & 0o777 } == 0o600)

        let unchangedExport = try await link("one").exportPreferencesIfChanged(configFolder: root)
        #expect(unchangedExport == false)
        #expect(try String(contentsOf: destination, encoding: .utf8) == "one")

        let changedExport = try await link("two").exportPreferencesIfChanged(configFolder: root)
        #expect(changedExport == true)
        #expect(try String(contentsOf: destination, encoding: .utf8) == "two")
        let changedPermissions = try FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions] as? Int
        #expect(changedPermissions.map { $0 & 0o777 } == 0o600)
    }

    @Test func exportDoesNothingWhenTheDomainIsMissing() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let export = "/usr/bin/defaults export com.plexapp.plexmediaserver -"
        let runner = FakeRunner([export: CommandResult(status: 1, stderr: "domain missing")])
        let link = PlexLink(runner: runner, apps: NeverRunningApps(), tools: testTools, homeDirectory: root)
        let exported = try await link.exportPreferencesIfChanged(configFolder: root)
        #expect(exported == false)
        #expect(!FileManager.default.fileExists(atPath: link.preferencesURL(configFolder: root).path))
    }

    @Test func quitAndStartUseTheSameOsascriptAndOpenPatternAsServiceControl() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let plex = FakePlex(running: true)
        let runner = ScriptedRunner { executable, arguments in
            switch executable {
            case testTools.osascript:
                #expect(arguments == ["-e", "tell application id \"com.plexapp.plexmediaserver\" to quit"])
                plex.running.withLock { $0 = false }
            case testTools.open:
                #expect(arguments == ["-g", "-b", "com.plexapp.plexmediaserver"])
                plex.running.withLock { $0 = true }
            default:
                Issue.record("unexpected command: \(executable)")
            }
            return CommandResult(status: 0)
        }
        let link = PlexLink(runner: runner, apps: plex, tools: testTools, homeDirectory: root)
        try await link.quitPlex()
        #expect(!link.isPlexRunning)
        try await link.startPlex()
        #expect(link.isPlexRunning)
        #expect(runner.calls.withLock { $0 } == [
            "\(testTools.osascript) -e tell application id \"com.plexapp.plexmediaserver\" to quit",
            "\(testTools.open) -g -b com.plexapp.plexmediaserver",
        ])
    }

    // MARK: Bootstrap

    private func defaultsFolder(in root: URL) throws -> URL {
        let defaults = root.appending(path: "Defaults")
        try FileManager.default.createDirectory(at: defaults, withIntermediateDirectories: true)
        var template = StackConfig.defaults(dataRoot: "")
        template.puid = 999
        try template.save(to: defaults)
        try "<Config/>".write(to: defaults.appending(path: "extra.txt"), atomically: true, encoding: .utf8)
        return defaults
    }

    @Test func bootstrapSeedsANewFolderThenRunsExactlyOneComposeUp() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try defaultsFolder(in: root)
        let config = root.appending(path: "config")
        let data = root.appending(path: "data")
        let runner = ScriptedRunner { executable, arguments in
            #expect(executable == testDocker)
            #expect(arguments == ["compose", "-p", "mediastack-test",
                                  "-f", config.appending(path: StackConfig.composeFileName).path,
                                  "up", "-d"])
            return CommandResult(status: 0)
        }
        let bootstrap = StackBootstrap(runner: runner, tools: testTools, defaults: defaults)

        let stack = try await bootstrap.bootstrap(
            configFolder: config, mode: .new(dataRoot: data.path, projectName: "mediastack-test"))

        #expect(stack.projectName == "mediastack-test")
        #expect(stack.dataRoot == data.path)
        #expect(try StackConfig.load(from: config) == stack)
        #expect(try String(contentsOf: config.appending(path: "extra.txt"), encoding: .utf8) == "<Config/>")
        for folder in StackSeeder.dataFolders {
            #expect(FileManager.default.fileExists(atPath: data.appending(path: folder).path))
        }
        #expect(runner.calls.withLock { $0 }.count == 1)
    }

    @Test func bootstrapRefusesAnEmptyDataRootBeforeSeedingOrStarting() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try defaultsFolder(in: root)
        let config = root.appending(path: "config")
        let runner = neverRunner()
        let bootstrap = StackBootstrap(runner: runner, tools: testTools, defaults: defaults)

        await #expect(throws: BootstrapError("choose a data folder")) {
            try await bootstrap.bootstrap(configFolder: config, mode: .new(dataRoot: "", projectName: "p"))
        }
        #expect(!FileManager.default.fileExists(atPath: config.path))
        #expect(runner.calls.withLock { $0 }.isEmpty)
    }

    @Test func bootstrapExistingLoadsTheStackAndStartsItWithoutSeeding() async throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appending(path: "config")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        let stack = StackConfig.defaults(dataRoot: "/data", projectName: "mediastack-test")
        try stack.save(to: config)
        try stack.writeCompose(to: config)
        let runner = ScriptedRunner { _, arguments in
            #expect(arguments == ["compose", "-p", "mediastack-test",
                                  "-f", config.appending(path: StackConfig.composeFileName).path,
                                  "up", "-d"])
            return CommandResult(status: 0)
        }
        let bootstrap = StackBootstrap(runner: runner, tools: testTools, defaults: nil)

        let loaded = try await bootstrap.bootstrap(configFolder: config, mode: .existing)
        #expect(loaded == stack)
        #expect(runner.calls.withLock { $0 }.count == 1)
    }
}
