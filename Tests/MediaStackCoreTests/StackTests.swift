import Foundation
import Testing
@testable import MediaStackCore

@Suite struct StackTests {
    private let stack = StackConfig(dataRoot: "/Volumes/Media", puid: 501, pgid: 20, timeZone: "Europe/Berlin",
                                    containers: StackConfig.defaults(dataRoot: "/Volumes/Media").containers)

    @Test func composeUsesRelativeConfigMountsAndSharedDataMount() {
        let yaml = stack.composeYAML()
        #expect(yaml.contains("""
              radarr4k:
                image: "lscr.io/linuxserver/radarr:nightly"
                container_name: "radarr4k"
                restart: unless-stopped
                environment:
                  PGID: "20"
                  PUID: "501"
                  TZ: "Europe/Berlin"
                ports:
                  - "17878:17878"
                volumes:
                  - "./radarr4k:/config"
                  - "/Volumes/Media:/data"
            """))
        #expect(yaml.contains(#"- "127.0.0.1:8191:8191""#))
        #expect(yaml.contains(#"- "51413:51413/udp""#))
        #expect(yaml.contains("  seerr:\n    image: \"ghcr.io/seerr-team/seerr:latest\"\n    container_name: \"seerr\"\n    restart: unless-stopped\n    init: true"))
        #expect(yaml.contains(#"- "./seerr:/app/config""#))
        // FlareSolverr has neither a config folder nor the data mount.
        let flaresolverr = yaml.components(separatedBy: "  flaresolverr:\n")[1].components(separatedBy: "\n  transmission:")[0]
        #expect(!flaresolverr.contains("volumes:"))
    }

    @Test func composeIsDeterministicAndSkipsDisabledServices() {
        var copy = stack
        copy.containers[0].enabled = false
        #expect(copy.composeYAML() == copy.composeYAML())
        #expect(!copy.composeYAML().contains("  seerr:"))
    }

    @Test func definitionsResolveAPIKeysInsideTheConfigFolder() throws {
        let definitions = stack.serviceDefinitions(configFolder: URL(fileURLWithPath: "/Users/me/config"))
        #expect(definitions.map(\.id) == ["plex", "seerr", "prowlarr", "flaresolverr", "transmission",
                                          "radarr", "radarr4k", "sonarr", "sonarr4k"])
        let sonarr4k = try #require(definitions.first { $0.id == "sonarr4k" })
        #expect(sonarr4k.health == .http(path: "/api/v3/system/status", acceptedStatus: [200],
                                         apiKey: .servarrConfig(path: "/Users/me/config/sonarr4k/config.xml"),
                                         versionKey: "version"))
        #expect(sonarr4k.kind == .container(name: "sonarr4k", service: "sonarr4k",
                                            composeFile: "/Users/me/config/compose.yml", project: "mediastack"))
        #expect(sonarr4k.updater == .containerImage(image: "lscr.io/linuxserver/sonarr:latest"))
        #expect(sonarr4k.webURL?.absoluteString == "http://127.0.0.1:18989")
    }

    @Test func saveAndLoadRoundTrip() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mediastack-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try stack.save(to: folder)
        #expect(try StackConfig.load(from: folder) == stack)
        let compose = try stack.writeCompose(to: folder)
        #expect(try String(contentsOf: compose, encoding: .utf8) == stack.composeYAML())
    }

    @Test func testProjectsPrefixContainerNames() {
        let test = StackConfig.defaults(dataRoot: "/tmp/data", projectName: "mediastack-test")
        #expect(test.composeYAML().contains(#"container_name: "mediastack-test-radarr""#))
        let radarr = test.serviceDefinitions(configFolder: URL(fileURLWithPath: "/t")).first { $0.id == "radarr" }
        #expect(radarr?.kind == .container(name: "mediastack-test-radarr", service: "radarr",
                                           composeFile: "/t/compose.yml", project: "mediastack-test"))
        #expect(stack.containerName("radarr") == "radarr")
    }
}

@Suite struct StackSeederTests {
    private func temp() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "mediastack-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func seedsEmptyFolderWithThisMachinesSettings() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = root.appending(path: "Defaults")
        try FileManager.default.createDirectory(at: defaults.appending(path: "radarr"), withIntermediateDirectories: true)
        try "<Config/>".write(to: defaults.appending(path: "radarr/config.xml"), atomically: true, encoding: .utf8)
        var template = StackConfig.defaults(dataRoot: "")
        template.puid = 999
        template.timeZone = "UTC"
        try template.save(to: defaults)

        let config = root.appending(path: "config")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try "".write(to: config.appending(path: ".DS_Store"), atomically: true, encoding: .utf8)  // still "empty"
        let data = root.appending(path: "data").path
        let stack = try StackSeeder.seed(configFolder: config, defaults: defaults, dataRoot: data, projectName: "mediastack-test")

        #expect(stack.dataRoot == data)
        #expect(stack.puid == Int(getuid()))
        #expect(stack.timeZone == TimeZone.current.identifier)
        #expect(try StackConfig.load(from: config) == stack)
        #expect(try String(contentsOf: config.appending(path: "radarr/config.xml"), encoding: .utf8) == "<Config/>")
        #expect(try String(contentsOf: config.appending(path: "compose.yml"), encoding: .utf8) == stack.composeYAML())
        for folder in StackSeeder.dataFolders {
            #expect(FileManager.default.fileExists(atPath: "\(data)/\(folder)"))
        }
    }

    @Test func refusesFolderWithContent() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        try "{}".write(to: root.appending(path: "mediastack.json"), atomically: true, encoding: .utf8)
        #expect(throws: SeedError("\(root.path) is not empty")) {
            try StackSeeder.seed(configFolder: root, defaults: root, dataRoot: "/tmp/x")
        }
    }

    @Test func refusesEmptyOrRelativeDataRootsBeforeTouchingAnything() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appending(path: "config")
        for bad in ["", "Medias", "/"] {
            #expect(throws: SeedError("choose a data folder (got \"\(bad)\")")) {
                try StackSeeder.seed(configFolder: config, defaults: root, dataRoot: bad)
            }
        }
        #expect(throws: SeedError.self) {
            try StackSeeder.seed(configFolder: config, defaults: root, dataRoot: "/tmp/x", mediaRoot: "relative", downloadsRoot: "/tmp/d")
        }
        #expect(!FileManager.default.fileExists(atPath: config.path))
    }
}

@Suite struct ConfigLocationTests {
    // Inside the app the named suite equal to its own bundle identifier read nil, which sent the
    // installed app to onboarding with a valid stored folder. Only the choice is tested: no reads/writes.
    @Test func appUsesStandardDefaultsOtherProcessesUseTheAppSuite() {
        #expect(ConfigLocation.defaults(bundleIdentifier: ConfigLocation.defaultsSuite) === UserDefaults.standard)
        let other = ConfigLocation.defaults(bundleIdentifier: "com.example.mediastackctl")
        #expect(other != nil)
        #expect(other !== UserDefaults.standard)
        #expect(ConfigLocation.defaults(bundleIdentifier: nil) !== UserDefaults.standard)
    }
}

@Suite struct ToolPathTests {
    // An app launched by launchd has only the system folders on PATH; docker then failed to find
    // docker-credential-osxkeychain during updates.
    @Test func launchdPathGainsDockerHelperFolders() {
        let path = ProcessRunner.toolPath(executable: "/usr/local/bin/docker", current: "/usr/bin:/bin:/usr/sbin:/sbin",
                                          home: "/Users/u").split(separator: ":").map(String.init)
        #expect(path.prefix(3) == ["/usr/local/bin", "/Users/u/.orbstack/bin", "/opt/homebrew/bin"])
        #expect(path.contains("/usr/bin") && path.contains("/sbin"))
        #expect(Set(path).count == path.count)
    }
}
