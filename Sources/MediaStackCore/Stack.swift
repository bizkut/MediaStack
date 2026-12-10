import Foundation

public struct PortMapping: Codable, Sendable, Equatable {
    public var host: Int
    public var container: Int
    /// "tcp" or "udp".
    public var proto: String
    /// Bind address on the host; nil = all interfaces.
    public var hostIP: String?
    /// Keep a router mapping for this port (NAT-PMP/UPnP); nil/false = not forwarded.
    public var routerForward: Bool?

    public init(host: Int, container: Int, proto: String = "tcp", hostIP: String? = nil,
                routerForward: Bool? = nil) {
        self.host = host
        self.container = container
        self.proto = proto
        self.hostIP = hostIP
        self.routerForward = routerForward
    }
}

/// A build context that compose fetches itself (a git repository URL, optionally `#ref[:subdirectory]`)
/// instead of a folder in the config folder.
public struct RemoteBuildContext: Sendable, Equatable {
    /// URL without the `#` fragment.
    public var repository: String
    /// Branch, tag or commit after `#` (without the `:subdirectory`); nil = the default branch.
    public var ref: String?

    /// nil for local contexts (paths relative to the config folder).
    public init?(_ context: String) {
        guard context.contains("://") || context.hasPrefix("git@") else { return nil }
        let parts = context.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        repository = String(parts[0])
        let ref = parts.count > 1
            ? parts[1].split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)[0] : ""
        self.ref = ref.isEmpty ? nil : String(ref)
    }

    /// `github.com/owner/repo@abc1234`: no scheme or `.git`, commit SHAs shortened to 7 characters.
    public var summary: String {
        var name = repository
        if let scheme = name.range(of: "://") {
            name = String(name[scheme.upperBound...])
        } else if name.hasPrefix("git@") {
            name = String(name.dropFirst(4)).replacingOccurrences(of: ":", with: "/")
        }
        if name.hasSuffix(".git") { name.removeLast(4) }
        guard let ref else { return name }
        let isCommit = (ref.count == 40 || ref.count == 64) && ref.allSatisfy(\.isHexDigit)
        return "\(name)@\(isCommit ? String(ref.prefix(7)) : ref)"
    }
}

/// One container of the stack, as stored in `mediastack.json`.
public struct ContainerSpec: Codable, Sendable, Equatable, Identifiable {
    /// Compose service name and container name.
    public var id: String
    public var name: String
    public var group: ServiceGroup
    public var image: String
    /// Build context: a folder with a `Dockerfile` relative to the config folder, or a git URL compose fetches
    /// (`RemoteBuildContext`); nil = pulled from a registry. Built services are tagged `image` locally,
    /// rebuilt only on request and never checked for registry updates.
    public var build: String?
    public var ports: [PortMapping]
    /// Host port used for health checks and the web UI; nil = none.
    public var webPort: Int?
    /// Path of the web UI on `webPort`; nil = no web UI.
    public var webPath: String?
    /// Container path where `config/<id>` is mounted; nil = no config folder.
    public var configMount: String?
    /// Mount the data folder at `/data`.
    public var mountsData: Bool
    public var environment: [String: String]
    /// Secrets file relative to the config folder (compose `env_file`), e.g. `teleseerr.env`.
    public var envFile: String?
    /// Overrides the image's command.
    public var command: [String]?
    /// More bind mounts, compose syntax (`~/Library/Logs/Plex Media Server:/plex-logs:ro`).
    public var extraVolumes: [String]?
    /// Run as the stack's PUID:PGID (images without linuxserver-style PUID handling).
    public var runAsStackUser: Bool?
    public var initProcess: Bool
    /// Paths in `apiKey` are relative to the config folder; nil = healthy while running.
    public var health: HealthCheck?
    public var enabled: Bool

    public init(id: String, name: String, group: ServiceGroup, image: String, build: String? = nil, ports: [PortMapping], webPort: Int?,
                webPath: String? = "", configMount: String? = "/config", mountsData: Bool,
                environment: [String: String] = [:], envFile: String? = nil, command: [String]? = nil,
                extraVolumes: [String]? = nil,
                runAsStackUser: Bool? = nil, initProcess: Bool = false, health: HealthCheck?, enabled: Bool = true) {
        self.id = id
        self.name = name
        self.group = group
        self.image = image
        self.build = build
        self.ports = ports
        self.webPort = webPort
        self.webPath = webPath
        self.configMount = configMount
        self.mountsData = mountsData
        self.environment = environment
        self.envFile = envFile
        self.command = command
        self.extraVolumes = extraVolumes
        self.runAsStackUser = runAsStackUser
        self.initProcess = initProcess
        self.health = health
        self.enabled = enabled
    }

    /// Teleseerr (Telegram bot + Mini App for Seerr). Secrets and settings live in `teleseerr.env`.
    public static let teleseerr = ContainerSpec(
        id: "teleseerr", name: "Teleseerr", group: .requests, image: "ghcr.io/nikamura/teleseerr:latest",
        ports: [PortMapping(host: 3000, container: 3000, hostIP: "127.0.0.1")], webPort: 3000, webPath: nil,
        configMount: "/app/data", mountsData: false, envFile: "teleseerr.env",
        health: .http(path: "/health", acceptedStatus: [200], apiKey: nil, versionKey: "frontendVersion"))

    /// Cloudflare Tunnel connector for a locally-managed tunnel; `cloudflared/config.yml` holds the routes.
    public static let cloudflared = ContainerSpec(
        id: "cloudflared", name: "Cloudflare Tunnel", group: .network, image: "docker.io/cloudflare/cloudflared:latest",
        ports: [PortMapping(host: 20241, container: 20241, hostIP: "127.0.0.1")], webPort: 20241, webPath: nil,
        configMount: "/etc/cloudflared", mountsData: false,
        command: ["tunnel", "--config", "/etc/cloudflared/config.yml", "run"], runAsStackUser: true,
        health: .http(path: "/ready", acceptedStatus: [200], apiKey: nil, versionKey: nil))

    /// Prowlarr: indexers in one place, synced to every Radarr/Sonarr (replaces Jackett).
    public static let prowlarr = ContainerSpec(
        id: "prowlarr", name: "Prowlarr", group: .indexers, image: "lscr.io/linuxserver/prowlarr:latest",
        ports: [PortMapping(host: 9696, container: 9696)], webPort: 9696, mountsData: false,
        health: .http(path: "/api/v1/system/status", acceptedStatus: [200],
                      apiKey: .servarrConfig(path: "prowlarr/config.xml"), versionKey: "version"))

    /// Recyclarr (v9 server): TRaSH-guide profiles, custom formats and sizes for the Arrs; schedule in
    /// `recyclarr/settings.yml`, instances in `recyclarr/recyclarr.yml`, server API key in `recyclarr.env`.
    /// Pinned to the major tag so a breaking release never arrives through an update.
    public static let recyclarr = ContainerSpec(
        id: "recyclarr", name: "Recyclarr", group: .automation, image: "ghcr.io/recyclarr/recyclarr:9",
        ports: [], webPort: nil, webPath: nil, mountsData: false, envFile: "recyclarr.env",
        runAsStackUser: true, health: nil)

    /// Tautulli: Plex statistics and history; reads Plex's logs read-only.
    public static let tautulli = ContainerSpec(
        id: "tautulli", name: "Tautulli", group: .mediaServer, image: "lscr.io/linuxserver/tautulli:latest",
        ports: [PortMapping(host: 8181, container: 8181)], webPort: 8181, mountsData: false,
        extraVolumes: ["~/Library/Logs/Plex Media Server:/plex-logs:ro"],
        health: .http(path: "/status", acceptedStatus: [200], apiKey: nil, versionKey: nil))

    /// Maintainerr: rule-based library cleanup (no rules until the user defines them).
    public static let maintainerr = ContainerSpec(
        id: "maintainerr", name: "Maintainerr", group: .automation, image: "ghcr.io/maintainerr/maintainerr:latest",
        ports: [PortMapping(host: 6246, container: 6246, hostIP: "127.0.0.1")], webPort: 6246, configMount: "/opt/data", mountsData: false,
        runAsStackUser: true,
        health: .http(path: "/api/app/status", acceptedStatus: [200], apiKey: nil, versionKey: "version"))

    /// Unpackerr: extracts RAR releases in the downloads folder for the Arrs; settings in `unpackerr.env`.
    public static let unpackerr = ContainerSpec(
        id: "unpackerr", name: "Unpackerr", group: .automation, image: "docker.io/golift/unpackerr:latest",
        ports: [], webPort: nil, webPath: nil, configMount: nil, mountsData: true, envFile: "unpackerr.env",
        runAsStackUser: true, health: nil)

    /// Overseerr Request via Telegram Bot (LetsGoDude, v4): polls Telegram with the same bot token as
    /// Teleseerr, so only one of the two may be enabled. No arm64 image upstream: built from its source,
    /// pinned to one upstream commit (GPL-3.0; fetched by docker at build time, not part of MediaStack).
    public static let overseerrBot = ContainerSpec(
        id: TelegramBot.overseerrBot.rawValue, name: "Overseerr Telegram Bot", group: .requests,
        image: "mediastack/overseerr-telegram-bot:local",
        build: "https://github.com/LetsGoDude/OverseerrRequestViaTelegramBot.git#ba78824a84ffbbcdd5beda51d3d16e735c24d4db",
        ports: [], webPort: nil, webPath: nil, configMount: "/app/data", mountsData: false,
        envFile: "overseerr-bot.env", runAsStackUser: true, health: nil, enabled: false)

    public static let presets = [teleseerr, overseerrBot, cloudflared, prowlarr, recyclarr, tautulli, maintainerr, unpackerr]
}

public struct PlexSpec: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var bundleID: String
    /// Homebrew cask used for updates; nil = Plex updates itself.
    public var caskToken: String?

    public init(enabled: Bool = true, bundleID: String = "com.plexapp.plexmediaserver",
                caskToken: String? = "plex-media-server") {
        self.enabled = enabled
        self.bundleID = bundleID
        self.caskToken = caskToken
    }
}

/// `config/mediastack.json`: everything needed to recreate the stack on another Mac.
/// Paths inside the config folder are relative to it; only `dataRoot` is a host path.
public struct StackConfig: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    public static let fileName = "mediastack.json"
    public static let composeFileName = "compose.yml"

    public var version: Int
    public var projectName: String
    /// Host folder with `Medias/` and `Downloads/`, mounted as `/data`.
    public var dataRoot: String
    /// Optional separate host folder for `Medias/`, mounted as `/data/Medias` (split layout).
    public var mediaRoot: String?
    /// Optional separate host folder for `Downloads/`, mounted as `/data/Downloads` (split layout).
    public var downloadsRoot: String?
    public var puid: Int
    public var pgid: Int
    public var timeZone: String
    public var containers: [ContainerSpec]
    public var plex: PlexSpec?
    /// False when Medias and Downloads are split onto separate roots (imports copy instead of hardlink).
    public var hardlinksPossible: Bool { mediaRoot != nil && downloadsRoot != nil ? false : true }
    public init(version: Int = StackConfig.currentVersion, projectName: String = "mediastack", dataRoot: String,
                mediaRoot: String? = nil, downloadsRoot: String? = nil,
                puid: Int = Int(getuid()), pgid: Int = Int(getgid()), timeZone: String = TimeZone.current.identifier,
                containers: [ContainerSpec], plex: PlexSpec? = PlexSpec()) {
        self.version = version
        self.projectName = projectName
        self.dataRoot = dataRoot
        self.mediaRoot = mediaRoot
        self.downloadsRoot = downloadsRoot
        self.puid = puid
        self.pgid = pgid
        self.timeZone = timeZone
        self.containers = containers
        self.plex = plex
    }

    // MARK: Files

    public static func load(from configFolder: URL) throws -> StackConfig {
        try JSONDecoder().decode(StackConfig.self, from: Data(contentsOf: configFolder.appending(path: fileName)))
    }

    public func save(to configFolder: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(self).write(to: configFolder.appending(path: Self.fileName), options: .atomic)
    }

    /// Writes `compose.yml` next to `mediastack.json`; returns its URL.
    @discardableResult
    public func writeCompose(to configFolder: URL) throws -> URL {
        let url = configFolder.appending(path: Self.composeFileName)
        try composeYAML().write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    // MARK: Services

    /// Published ports of enabled containers that MediaStack forwards on the router.
    /// `compose.yml` is unaffected by the flag.
    public var routerForwardedPorts: [(port: Int, proto: String)] {
        containers.filter(\.enabled).flatMap { container in
            container.ports.compactMap { port in
                port.routerForward == true ? (port: port.host, proto: port.proto) : nil
            }
        }
    }

    /// Container id per forwarded port, keyed `"port/proto"` (for the UPnP mapping description).
    public var routerForwardLabels: [String: String] {
        var labels: [String: String] = [:]
        for container in containers where container.enabled {
            for port in container.ports where port.routerForward == true {
                labels["\(port.host)/\(port.proto)"] = container.id
            }
        }
        return labels
    }

    /// The real stack keeps plain names (`radarr`); other projects (tests) prefix them so both can run at once.
    public func containerName(_ serviceID: String) -> String {
        projectName == "mediastack" ? serviceID : "\(projectName)-\(serviceID)"
    }

    /// Service definitions for status, control and updates.
    public func serviceDefinitions(configFolder: URL) -> [ServiceDefinition] {
        let root = configFolder.path
        let compose = configFolder.appending(path: Self.composeFileName).path
        var definitions: [ServiceDefinition] = []
        if let plex, plex.enabled {
            definitions.append(ServiceDefinition(
                id: "plex", name: "Plex", group: .mediaServer, kind: .app(bundleID: plex.bundleID),
                port: 32400, webURL: URL(string: "http://127.0.0.1:32400/web")!,
                health: .http(path: "/identity", acceptedStatus: [200], apiKey: nil, versionKey: "MediaContainer.version"),
                logs: [FileManager.default.homeDirectoryForCurrentUser
                    .appending(path: "Library/Logs/Plex Media Server/Plex Media Server.log").path],
                updater: plex.caskToken.map { .homebrewCask(token: $0) }))
        }
        for spec in containers where spec.enabled {
            var health = spec.health
            if case .http(let path, let accepted, .servarrConfig(let keyPath)?, let versionKey)? = health,
               !keyPath.hasPrefix("/") {
                health = .http(path: path, acceptedStatus: accepted,
                               apiKey: .servarrConfig(path: "\(root)/\(keyPath)"), versionKey: versionKey)
            }
            let webURL = spec.webPort.flatMap { port in
                spec.webPath.flatMap { URL(string: "http://127.0.0.1:\(port)\($0)") }
            }
            definitions.append(ServiceDefinition(
                id: spec.id, name: spec.name, group: spec.group,
                kind: .container(name: containerName(spec.id), service: spec.id, composeFile: compose, project: projectName),
                port: spec.webPort, webURL: webURL,
                health: health, logs: [],
                updater: spec.build.map { .localBuild(context: $0) } ?? .containerImage(image: spec.image)))
        }
        return definitions
    }

    // MARK: Compose

    /// Deterministic compose file. Config mounts are relative (`./radarr`) so the folder can move.
    public func composeYAML() -> String {
        func q(_ value: String) -> String {
            "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        var lines = [
            "# Generated by MediaStack from \(Self.fileName). Edit settings in MediaStack; this file is overwritten.",
            "name: \(q(projectName))",
            "services:",
        ]
        for spec in containers where spec.enabled {
            lines.append("  \(spec.id):")
            lines.append("    image: \(q(spec.image))")
            if let build = spec.build {
                // Folders are relative to compose.yml's folder (the config folder), so the folder can move;
                // git URLs are fetched by docker as they are.
                lines.append("    build:")
                lines.append("      context: \(q(RemoteBuildContext(build) == nil ? "./\(build)" : build))")
                lines.append("      dockerfile: \(q("Dockerfile"))")
            }
            lines.append("    container_name: \(q(containerName(spec.id)))")
            lines.append("    restart: unless-stopped")
            if spec.initProcess { lines.append("    init: true") }
            if spec.runAsStackUser == true { lines.append("    user: \(q("\(puid):\(pgid)"))") }
            if let command = spec.command {
                lines.append("    command: [\(command.map(q).joined(separator: ", "))]")
            }
            let environment = ["PUID": String(puid), "PGID": String(pgid), "TZ": timeZone]
                .merging(spec.environment) { $1 }
            lines.append("    environment:")
            for key in environment.keys.sorted() { lines.append("      \(key): \(q(environment[key]!))") }
            if let envFile = spec.envFile { lines.append("    env_file: \(q("./\(envFile)"))") }
            if !spec.ports.isEmpty {
                lines.append("    ports:")
                for port in spec.ports {
                    let host = port.hostIP.map { "\($0):\(port.host)" } ?? String(port.host)
                    let suffix = port.proto == "tcp" ? "" : "/\(port.proto)"
                    lines.append("      - \(q("\(host):\(port.container)\(suffix)"))")
                }
            }
            var volumes: [String] = []
            if let mount = spec.configMount { volumes.append("./\(spec.id):\(mount)") }
            if spec.mountsData {
                if let mr = mediaRoot, let dr = downloadsRoot {
                    volumes.append("\(mr):/data/Medias")
                    volumes.append("\(dr):/data/Downloads")
                } else {
                    volumes.append("\(dataRoot):/data")
                }
            }
            volumes += spec.extraVolumes ?? []
            if !volumes.isEmpty {
                lines.append("    volumes:")
                for volume in volumes { lines.append("      - \(q(volume))") }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Defaults

    /// The stack as tuned on the original Mac (see PLAN-native-media-stack.md §2).
    public static func defaults(dataRoot: String, projectName: String = "mediastack") -> StackConfig {
        func servarr(_ id: String, _ name: String, image: String, port: Int) -> ContainerSpec {
            ContainerSpec(
                id: id, name: name, group: .arr, image: image, ports: [PortMapping(host: port, container: port)],
                webPort: port, mountsData: true,
                health: .http(path: "/api/v3/system/status", acceptedStatus: [200],
                              apiKey: .servarrConfig(path: "\(id)/config.xml"), versionKey: "version"))
        }
        return StackConfig(projectName: projectName, dataRoot: dataRoot, containers: [
            ContainerSpec(
                id: "seerr", name: "Seerr", group: .requests, image: "ghcr.io/seerr-team/seerr:latest",
                ports: [PortMapping(host: 5055, container: 5055)], webPort: 5055, configMount: "/app/config",
                mountsData: false, environment: ["LOG_LEVEL": "info", "PORT": "5055"], initProcess: true,
                health: .http(path: "/api/v1/status", acceptedStatus: [200], apiKey: nil, versionKey: "version")),
            .prowlarr,
            ContainerSpec(
                id: "flaresolverr", name: "FlareSolverr", group: .indexers, image: "ghcr.io/flaresolverr/flaresolverr:latest",
                ports: [PortMapping(host: 8191, container: 8191, hostIP: "127.0.0.1")], webPort: 8191,
                configMount: nil, mountsData: false, environment: ["LOG_LEVEL": "info"],
                health: .http(path: "/", acceptedStatus: [200], apiKey: nil, versionKey: "version")),
            ContainerSpec(
                id: "transmission", name: "Transmission", group: .downloaders,
                image: "lscr.io/linuxserver/transmission:latest",
                // The peer port is published on the router by MediaStack (Transmission's own UPnP
                // cannot reach the router from inside Docker).
                ports: [PortMapping(host: 9091, container: 9091),
                        PortMapping(host: 51413, container: 51413, routerForward: true),
                        PortMapping(host: 51413, container: 51413, proto: "udp", routerForward: true)],
                webPort: 9091, webPath: "/transmission/web/", mountsData: true,
                // USER/PASS in transmission.env turn RPC sign-in on (the image resets it from them on
                // every start); 401 still proves it is up.
                envFile: TransmissionLogin.envFile,
                health: .http(path: "/transmission/web/", acceptedStatus: [200, 401], apiKey: nil, versionKey: nil)),
            servarr("radarr", "Radarr", image: "lscr.io/linuxserver/radarr:nightly", port: 7878),
            servarr("radarr4k", "Radarr 4K", image: "lscr.io/linuxserver/radarr:nightly", port: 17878),
            servarr("sonarr", "Sonarr", image: "lscr.io/linuxserver/sonarr:latest", port: 8989),
            servarr("sonarr4k", "Sonarr 4K", image: "lscr.io/linuxserver/sonarr:latest", port: 18989),
        ])
    }
}

/// Where MediaStack keeps the location of the config folder (shared by the app and the CLI).
public enum ConfigLocation {
    public static let defaultsSuite = "local.media.MediaStack"
    public static let key = "configFolder"
    public static let fallback = FileManager.default.homeDirectoryForCurrentUser.appending(path: "MediaStack")

    /// The app's own domain. Inside the app `UserDefaults(suiteName:)` with its own bundle identifier
    /// is unusable (it read nil while `.standard` held the value), so the app uses `.standard`;
    /// every other process (the CLI, harnesses) reads the app's domain through the named suite.
    public static func defaults(bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> UserDefaults? {
        bundleIdentifier == defaultsSuite ? .standard : UserDefaults(suiteName: defaultsSuite)
    }

    public static var stored: URL? {
        defaults()?.string(forKey: key).map { URL(fileURLWithPath: $0) }
    }

    public static func store(_ url: URL) {
        defaults()?.set(url.path, forKey: key)
    }
}
