import Foundation
import Security

/// Random secrets for a fresh stack. Injected so tests get deterministic keys.
public struct FreshStackKeys: Sendable {
    /// Returns `count` random bytes.
    public var randomBytes: @Sendable (Int) -> [UInt8]

    public init(randomBytes: @escaping @Sendable (Int) -> [UInt8]) {
        self.randomBytes = randomBytes
    }

    /// `SecRandomCopyBytes`.
    public static let system = FreshStackKeys { count in
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
            fatalError("SecRandomCopyBytes failed")
        }
        return bytes
    }

    /// 32 lowercase hex characters (the Servarr API key format).
    public func apiKey() -> String {
        randomBytes(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Letters and digits only, so it survives env files, YAML and URLs unquoted.
    public func password(length: Int) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        var result = ""
        while result.count < length {
            // Rejection sampling keeps every character equally likely (248 = 4 × 62).
            for byte in randomBytes(length) where byte < 248 && result.count < length {
                result.append(alphabet[Int(byte) % alphabet.count])
            }
        }
        return result
    }
}

/// What a fresh stack offers and what the user still does by hand.
public struct FreshStackSummary: Sendable, Equatable {
    public struct Link: Sendable, Equatable {
        public var id: String
        public var name: String
        public var url: URL
    }

    public var links: [Link]
    public var transmissionUser: String
    public var transmissionPassword: String
    /// One login for the Radarr, Sonarr and Prowlarr web UIs (`webui.env`, set by `StackWirer`).
    public var webUser: String
    public var webPassword: String
    public var nextSteps: [String]

    /// Built from the config folder (logins live in `transmission.env` and `webui.env`).
    public static func load(configFolder: URL, stack: StackConfig) -> FreshStackSummary {
        let transmission = try? EnvFile.load(configFolder.appending(path: TransmissionLogin.envFile))
        let web = try? EnvFile.load(configFolder.appending(path: WebLogin.envFile))
        let links = stack.serviceDefinitions(configFolder: configFolder).compactMap { service in
            service.webURL.map { Link(id: service.id, name: service.name, url: $0) }
        }
        return FreshStackSummary(links: links, transmissionUser: transmission?["USER"] ?? "",
                                 transmissionPassword: transmission?["PASS"] ?? "",
                                 webUser: web?[WebLogin.userKey] ?? "", webPassword: web?[WebLogin.passwordKey] ?? "",
                                 nextSteps: nextSteps(stack: stack))
    }

    static func nextSteps(stack: StackConfig) -> [String] {
        func port(_ id: String) -> Int? { stack.containers.first { $0.id == id && $0.enabled }?.webPort }
        var steps: [String] = []
        if let seerr = port("seerr") {
            steps.append("Seerr (http://127.0.0.1:\(seerr)): sign in with Plex, then pick the Plex libraries and add "
                         + "Radarr/Sonarr (hosts radarr, radarr4k, sonarr, sonarr4k; API keys in each app's Settings › General).")
        }
        if let prowlarr = port("prowlarr") {
            steps.append("Prowlarr (http://127.0.0.1:\(prowlarr)): add indexers; give Cloudflare-protected ones the "
                         + "flaresolverr tag. They sync to Radarr and Sonarr automatically.")
        }
        let arrs = (["prowlarr"] + StackWirer.arrOrder).compactMap { id in
            stack.containers.first { $0.id == id && $0.enabled }.flatMap { spec in
                spec.webPort.map { "\(spec.name) http://127.0.0.1:\($0)" }
            }
        }
        if !arrs.isEmpty {
            steps.append("Radarr, Sonarr and Prowlarr: sign in with the web login (\(arrs.joined(separator: ", "))).")
        }
        if let tautulli = port("tautulli") {
            steps.append("Tautulli (http://127.0.0.1:\(tautulli)): sign in with Plex in its setup wizard.")
        }
        if let maintainerr = port("maintainerr") {
            steps.append("Maintainerr (http://127.0.0.1:\(maintainerr)): connect Plex, Seerr, Radarr and Sonarr before adding rules.")
        }
        return steps
    }

    /// Printable lines (includes the passwords).
    public var lines: [String] {
        var lines = ["Services:"]
        lines += links.map { "  \($0.name): \($0.url.absoluteString)" }
        if !webUser.isEmpty {
            lines.append("Web login (Radarr, Sonarr, Prowlarr): \(webUser) / \(webPassword)")
        }
        if !transmissionUser.isEmpty {
            lines.append("Transmission login: \(transmissionUser) / \(transmissionPassword)")
        }
        lines.append("Next steps:")
        lines += nextSteps.map { "  - \($0)" }
        return lines
    }
}

/// The one web login of the Servarr apps in a fresh stack, kept in `webui.env` (mode 600).
public enum WebLogin {
    public static let envFile = "webui.env"
    public static let userKey = "WEBUI_USER"
    public static let passwordKey = "WEBUI_PASS"
    public static let defaultUser = "admin"
}

/// Creates a working stack from scratch (no bundled defaults): `mediastack.json`, `compose.yml`, the data
/// folders and the settings files the apps read on first start, all with freshly generated keys.
/// `StackWirer` connects the apps once they run.
public enum FreshStackSeeder {
    public static let mediaFolders = ["Medias/Movies", "Medias/Movies4K", "Medias/TV", "Medias/TV4K", "Medias/Anime"]
    public static let downloadFolders = ["Downloads/completed", "Downloads/incomplete", "Downloads/watch"]
    public static let transmissionUser = "admin"

    /// Transmission category of each Arr (Arr categories allow only a-z and '-'). Transmission puts a
    /// category's downloads in `Downloads/completed/<category>`.
    public static func category(arrID: String) -> String {
        arrID.replacingOccurrences(of: "4k", with: "fourk")
    }

    /// Root folders under `/data/Medias` per Arr.
    public static let rootFolders: [String: [String]] = [
        "radarr": ["Movies"], "radarr4k": ["Movies4K"], "sonarr": ["TV", "Anime"], "sonarr4k": ["TV4K"],
    ]

    /// Servarr apps whose `config.xml` is written up front (API key and port).
    static let servarrIDs = ["radarr", "radarr4k", "sonarr", "sonarr4k", "prowlarr"]

    /// The default stack plus the automation and statistics presets; no Telegram bots or tunnel.
    public static func stack(dataRoot: String, projectName: String) -> StackConfig {
        var stack = StackConfig.defaults(dataRoot: dataRoot, projectName: projectName)
        for preset in [ContainerSpec.recyclarr, .unpackerr, .tautulli, .maintainerr]
        where !stack.containers.contains(where: { $0.id == preset.id }) {
            stack.containers.append(preset)
        }
        stack.containers.removeAll { ["teleseerr", "cloudflared", TelegramBot.overseerrBot.rawValue].contains($0.id) }
        return stack
    }

    @discardableResult
    public static func seed(configFolder: URL, dataRoot: String, projectName: String = "mediastack",
                            keys: FreshStackKeys = .system) throws -> FreshStackSummary {
        let files = FileManager.default
        let root = dataRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard root.hasPrefix("/"), URL(fileURLWithPath: root).standardizedFileURL.path != "/" else {
            throw SeedError("choose a data folder (got \"\(dataRoot)\")")
        }
        guard StackSeeder.isEmpty(configFolder) else { throw SeedError("\(configFolder.path) is not empty") }

        // Data folders first: an unusable data root must fail before the config folder is touched.
        let stack = Self.stack(dataRoot: root, projectName: projectName)
        let arrIDs = stack.containers.filter { $0.enabled && $0.group == .arr }.map(\.id)
        for folder in mediaFolders + downloadFolders + arrIDs.map({ "Downloads/completed/\(category(arrID: $0))" }) {
            try files.createDirectory(atPath: "\(root)/\(folder)", withIntermediateDirectories: true)
        }

        try files.createDirectory(at: configFolder, withIntermediateDirectories: true)
        for spec in stack.containers where spec.enabled && spec.configMount != nil {
            try files.createDirectory(at: configFolder.appending(path: spec.id), withIntermediateDirectories: true)
        }
        try stack.save(to: configFolder)
        try stack.writeCompose(to: configFolder)

        var apiKeys: [String: String] = [:]
        for id in servarrIDs {
            guard let spec = stack.containers.first(where: { $0.id == id && $0.enabled }),
                  let port = spec.ports.first(where: { $0.proto == "tcp" })?.container else { continue }
            let key = keys.apiKey()
            apiKeys[id] = key
            try writeSecret(servarrConfigXML(spec: spec, port: port, apiKey: key),
                            to: configFolder.appending(path: "\(id)/config.xml"))
        }

        if let transmission = stack.containers.first(where: { $0.id == "transmission" && $0.enabled }) {
            let peerPort = transmission.ports.first { $0.container != transmission.webPort }?.container ?? 51413
            try writeSecret(transmissionSettingsJSON(peerPort: peerPort),
                            to: configFolder.appending(path: TransmissionSettings.relativePath))
            var env = EnvFile(text: "# Transmission sign-in (the image turns RPC authentication on when USER and PASS are set).\n")
            env["USER"] = transmissionUser
            env["PASS"] = keys.password(length: 20)
            try env.write(to: configFolder.appending(path: TransmissionLogin.envFile))
        }

        if servarrIDs.contains(where: { apiKeys[$0] != nil }) {
            var env = EnvFile(text: "# Web login for Radarr, Sonarr and Prowlarr (MediaStack sets it in each app on first start).\n")
            env[WebLogin.userKey] = WebLogin.defaultUser
            env[WebLogin.passwordKey] = keys.password(length: 20)
            try env.write(to: configFolder.appending(path: WebLogin.envFile))
        }

        let inNetwork = Dictionary(uniqueKeysWithValues: stack.containers.compactMap { spec in
            spec.ports.first { $0.proto == "tcp" }.map { (spec.id, "http://\(spec.id):\($0.container)") }
        })
        let arrsWithKeys = arrIDs.filter { apiKeys[$0] != nil && inNetwork[$0] != nil }

        if stack.containers.contains(where: { $0.id == "recyclarr" && $0.enabled }) {
            try write(recyclarrYAML(arrIDs: arrsWithKeys, urls: inNetwork),
                      to: configFolder.appending(path: "recyclarr/recyclarr.yml"))
            try writeSecret(arrsWithKeys.map { "\($0)_api_key: \(apiKeys[$0]!)" }.joined(separator: "\n") + "\n",
                            to: configFolder.appending(path: "recyclarr/secrets.yml"))
            try write(recyclarrSettingsYAML, to: configFolder.appending(path: "recyclarr/settings.yml"))
            var env = EnvFile(text: "# Recyclarr server API key (the CLI inside the container uses it automatically).\n")
            env["RECYCLARR_API_KEY"] = keys.apiKey() + keys.apiKey()
            try env.write(to: configFolder.appending(path: "recyclarr.env"))
        }

        if stack.containers.contains(where: { $0.id == "unpackerr" && $0.enabled }) {
            var env = EnvFile(text: unpackerrHeader)
            for (kind, ids) in [("RADARR", ["radarr", "radarr4k"]), ("SONARR", ["sonarr", "sonarr4k"])] {
                for (index, id) in ids.filter(arrsWithKeys.contains).enumerated() {
                    env["UN_\(kind)_\(index)_URL"] = inNetwork[id]
                    env["UN_\(kind)_\(index)_API_KEY"] = apiKeys[id]
                    env["UN_\(kind)_\(index)_PATHS_0"] = "/data/Downloads/completed"
                    env["UN_\(kind)_\(index)_PROTOCOLS"] = "torrent"
                }
            }
            try env.write(to: configFolder.appending(path: "unpackerr.env"))
        }

        return FreshStackSummary.load(configFolder: configFolder, stack: stack)
    }

    // MARK: Files

    private static func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func writeSecret(_ text: String, to url: URL) throws {
        try write(text, to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Same shape as a configured Servarr `config.xml`. Authentication is Forms from the first start even
    /// though no user exists yet: every page then redirects to the login, so `/initialize.json` never hands
    /// the API key to an anonymous visitor. `StackWirer` creates the `webui.env` user once the API answers.
    static func servarrConfigXML(spec: ContainerSpec, port: Int, apiKey: String) -> String {
        let branch = switch spec.id {
        case "prowlarr": "master"
        case let id where id.hasPrefix("radarr"): spec.image.hasSuffix(":nightly") ? "nightly" : "master"
        default: "main"
        }
        let sslPort = spec.id == "prowlarr" ? 6969 : 9898
        return """
            <Config>
              <LogLevel>info</LogLevel>
              <BindAddress>*</BindAddress>
              <EnableSsl>False</EnableSsl>
              <SslCertPath></SslCertPath>
              <Port>\(port)</Port>
              <UrlBase></UrlBase>
              <ApiKey>\(apiKey)</ApiKey>
              <AuthenticationMethod>Forms</AuthenticationMethod>
              <Branch>\(branch)</Branch>
              <UpdateMechanism>Docker</UpdateMechanism>
              <SslPort>\(sslPort)</SslPort>
              <LaunchBrowser>False</LaunchBrowser>
              <SslCertPassword></SslCertPassword>
              <InstanceName>\(spec.name)</InstanceName>
              <AuthenticationRequired>Enabled</AuthenticationRequired>
              <AllowedHosts></AllowedHosts>
              <TrustedNetworks></TrustedNetworks>
              <SslKeyPath></SslKeyPath>
            </Config>

            """
    }

    /// Paths are inside the container (`/data` = the data folder). Transmission keeps keys it does not know
    /// from its own defaults.
    static func transmissionSettingsJSON(peerPort: Int) throws -> String {
        let settings: [String: Any] = [
            "download-dir": "/data/Downloads/completed",
            "incomplete-dir": "/data/Downloads/incomplete",
            "incomplete-dir-enabled": true,
            "watch-dir": "/data/Downloads/watch",
            "watch-dir-enabled": true,
            "watch-dir-force-generic": false,
            "peer-port": peerPort,
            "port-forwarding-enabled": false,
            "ratio-limit": 2.0,
            "ratio-limit-enabled": true,
            "idle-seeding-limit": 30,
            "idle-seeding-limit-enabled": true,
            "rpc-url": "/transmission/",
            "rpc-whitelist": "",
            "rpc-whitelist-enabled": false,
            "rpc-host-whitelist": "",
            "rpc-host-whitelist-enabled": false,
            "umask": "002",
        ]
        let data = try JSONSerialization.data(withJSONObject: settings,
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    static let recyclarrSettingsYAML = """
        # Recyclarr v9 server settings (managed by MediaStack).
        server:
          schedule:
            cron: 0 4 * * *
          logging:
            format: text

        """

    /// TRaSH-guide profiles per instance: (quality definition, [(trash_id, comment)], [(group trash_id, comment)]).
    private static let recyclarrProfiles: [String: (type: String, profiles: [(String, String)], groups: [(String, String)])] = [
        "radarr": ("movie",
                   [("d1d67249d3890e49bc12e275d989a7e9", "HD Bluray + WEB")],
                   [("f8bf8eab4617f12dfdbd16303d8da245", "[Optional] Golden Rule HD"),
                    ("a3ac6af01d78e4f21fcb75f601ac96df", "[Unwanted] Unwanted Formats")]),
        "radarr4k": ("movie",
                     [("64fb5f9858489bdac2af690e27c8f42f", "UHD Bluray + WEB"),
                      ("fd161a61e3ab826d3a22d53f935696dd", "Remux + WEB 2160p (movies kept as remuxes)")],
                     [("ff204bbcecdd487d1cefcefdbf0c278d", "[Optional] Golden Rule UHD"),
                      ("a3ac6af01d78e4f21fcb75f601ac96df", "[Unwanted] Unwanted Formats")]),
        "sonarr": ("series",
                   [("72dae194fc92bf828f32cde7744e51a1", "WEB-1080p"),
                    ("20e0fc959f1f1704bed501f23bdae76f", "[Anime] Remux-1080p (Anime root folder)")],
                   [("158188097a58d7687dee647e04af0da3", "[Optional] Golden Rule HD"),
                    ("85fae4a2294965b75710ef2989c850eb", "[Streaming Services] HD/UHD boost"),
                    ("59c3af66780d08332fdc64e68297098f", "[Unwanted] Unwanted Formats")]),
        "sonarr4k": ("series",
                     [("d1498e7d189fbe6c7110ceaabb7473e6", "WEB-2160p"),
                      ("76a5053bdb2d1e4a8f16a69a37d46c12", "Remux + WEB 2160p (series kept as remuxes)")],
                     [("e3f37512790f00d0e89e54fe5e790d1c", "[Optional] Golden Rule UHD"),
                      ("85fae4a2294965b75710ef2989c850eb", "[Streaming Services] HD/UHD boost"),
                      ("59c3af66780d08332fdc64e68297098f", "[Unwanted] Unwanted Formats")]),
    ]

    static func recyclarrYAML(arrIDs: [String], urls: [String: String]) -> String {
        var lines = [
            "# yaml-language-server: $schema=https://schemas.recyclarr.dev/v9/config-schema.json",
            "# TRaSH-guide profiles for the MediaStack Arrs (managed by MediaStack). API keys: secrets.yml.",
            "# The non-4K pair only gets 1080p profiles; 2160p profiles go to the 4K pair.",
        ]
        for kind in ["radarr", "sonarr"] {
            let ids = arrIDs.filter { $0.hasPrefix(kind) && recyclarrProfiles[$0] != nil && urls[$0] != nil }
            guard !ids.isEmpty else { continue }
            lines += ["", "\(kind):"]
            for (offset, id) in ids.enumerated() {
                let instance = recyclarrProfiles[id]!
                if offset > 0 { lines.append("") }
                lines += [
                    "  \(id):",
                    "    base_url: \(urls[id]!)",
                    "    api_key: !secret \(id)_api_key",
                    "    quality_definition:",
                    "      type: \(instance.type)",
                    "    quality_profiles:",
                ]
                for (trashID, comment) in instance.profiles {
                    lines += ["      - trash_id: \(trashID)  # \(comment)",
                              "        reset_unmatched_scores:",
                              "          enabled: true"]
                }
                lines += ["    custom_format_groups:", "      add:"]
                lines += instance.groups.map { "        - trash_id: \($0.0)  # \($0.1)" }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static let unpackerrHeader = """
        # Unpackerr settings (secrets). Managed by MediaStack; see https://unpackerr.zip/docs/install/configuration
        UN_INTERVAL=2m
        UN_START_DELAY=1m
        UN_RETRY_DELAY=5m
        UN_MAX_RETRIES=3
        UN_PARALLEL=1
        # Extracted files are removed this long after the Arr imported them; the original archives keep seeding.
        UN_DELETE_DELAY=5m

        """
}
