import Foundation
import Synchronization
import Testing
@testable import MediaStackCore

private func tempFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "mediastack-fresh-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Deterministic keys: every call continues one byte counter, so keys differ but are reproducible.
private func countingKeys() -> FreshStackKeys {
    let counter = Mutex<UInt8>(0)
    return FreshStackKeys { count in
        counter.withLock { value in
            (0..<count).map { _ in
                value &+= 1
                return value
            }
        }
    }
}

private func mode(_ url: URL) throws -> Int {
    (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
}

private func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

private func xmlValue(_ tag: String, in xml: String) -> String? {
    guard let open = xml.range(of: "<\(tag)>"), let close = xml.range(of: "</\(tag)>", range: open.upperBound..<xml.endIndex) else {
        return nil
    }
    return String(xml[open.upperBound..<close.lowerBound])
}

private let servarrIDs = ["radarr", "radarr4k", "sonarr", "sonarr4k", "prowlarr"]

@Suite struct FreshStackSeederTests {
    @Test func seedWritesEverySettingsFileWithGeneratedKeysPortsAndModes() throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appending(path: "config")
        let data = root.appending(path: "data")

        let summary = try FreshStackSeeder.seed(configFolder: config, dataRoot: data.path, projectName: "mediastack-test")

        let stack = try StackConfig.load(from: config)
        #expect(stack.projectName == "mediastack-test")
        #expect(stack.dataRoot == data.path)
        #expect(stack.puid == Int(getuid()) && stack.pgid == Int(getgid()))
        #expect(stack.timeZone == TimeZone.current.identifier)
        let ids = Set(stack.containers.map(\.id))
        #expect(ids.isSuperset(of: ["seerr", "prowlarr", "flaresolverr", "transmission", "radarr", "radarr4k", "sonarr",
                                    "sonarr4k", "recyclarr", "unpackerr", "tautulli", "maintainerr"]))
        #expect(ids.isDisjoint(with: ["teleseerr", "cloudflared", TelegramBot.overseerrBot.rawValue]))
        #expect(try text(config.appending(path: StackConfig.composeFileName)) == stack.composeYAML())

        var keys: [String] = []
        for id in servarrIDs {
            let url = config.appending(path: "\(id)/config.xml")
            let xml = try text(url)
            #expect(try mode(url) == 0o600)
            let key = try #require(ServarrConfig.apiKey(fromXML: xml))
            #expect(key.count == 32 && key.allSatisfy { "0123456789abcdef".contains($0) })
            keys.append(key)
            let presetPort = try #require(stack.containers.first { $0.id == id }?.ports.first?.container)
            #expect(xmlValue("Port", in: xml) == String(presetPort))
            #expect(xmlValue("BindAddress", in: xml) == "*")
            // Forms from the first start (with "None" the web page served the API key anonymously).
            #expect(xmlValue("AuthenticationMethod", in: xml) == "Forms")
            #expect(xmlValue("AuthenticationRequired", in: xml) == "Enabled")
        }
        #expect(Set(keys).count == servarrIDs.count)
        #expect(xmlValue("Port", in: try text(config.appending(path: "radarr4k/config.xml"))) == "17878")
        #expect(xmlValue("Port", in: try text(config.appending(path: "sonarr4k/config.xml"))) == "18989")

        for secret in ["transmission/settings.json", "transmission.env", "webui.env", "recyclarr/secrets.yml", "recyclarr.env",
                       "unpackerr.env"] {
            #expect(try mode(config.appending(path: secret)) == 0o600, "\(secret)")
        }
        for plain in ["recyclarr/recyclarr.yml", "recyclarr/settings.yml"] {
            #expect(FileManager.default.fileExists(atPath: config.appending(path: plain).path), "\(plain)")
        }

        for folder in FreshStackSeeder.mediaFolders + FreshStackSeeder.downloadFolders
            + ["radarr", "radarrfourk", "sonarr", "sonarrfourk"].map({ "Downloads/completed/\($0)" }) {
            var isDirectory: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: data.appending(path: folder).path, isDirectory: &isDirectory)
                    && isDirectory.boolValue, "\(folder)")
        }

        #expect(summary.transmissionUser == "admin")
        #expect(summary.transmissionPassword.count == 20)
        #expect(summary.links.contains { $0.id == "seerr" && $0.url.absoluteString == "http://127.0.0.1:5055" })
        #expect(summary.links.contains { $0.id == "prowlarr" && $0.url.absoluteString == "http://127.0.0.1:9696" })
        #expect(summary.nextSteps.contains { $0.contains("5055") && $0.contains("Plex") })
        #expect(summary.nextSteps.contains { $0.contains("9696") && $0.contains("indexers") })
        #expect(summary.nextSteps.contains { $0.contains("sign in with the web login") && $0.contains("17878") })
        #expect(!summary.nextSteps.contains { $0.contains("create a login") })
        #expect(summary.lines.contains("Transmission login: admin / \(summary.transmissionPassword)"))
        let web = try EnvFile.load(config.appending(path: WebLogin.envFile))
        #expect(web[WebLogin.userKey] == "admin" && summary.webUser == "admin")
        #expect(summary.webPassword.count == 20 && web[WebLogin.passwordKey] == summary.webPassword)
        #expect(summary.webPassword != summary.transmissionPassword)
        #expect(summary.lines.contains("Web login (Radarr, Sonarr, Prowlarr): admin / \(summary.webPassword)"))
        #expect(FreshStackSummary.load(configFolder: config, stack: stack) == summary)
    }

    @Test func settingsFilesReferenceTheSameKeysAndPaths() throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appending(path: "config")
        try FreshStackSeeder.seed(configFolder: config, dataRoot: root.appending(path: "data").path, keys: countingKeys())
        func key(_ id: String) throws -> String {
            try #require(ServarrConfig.apiKey(fromXML: text(config.appending(path: "\(id)/config.xml"))))
        }

        let secrets = try text(config.appending(path: "recyclarr/secrets.yml"))
        #expect(secrets == "radarr_api_key: \(try key("radarr"))\nradarr4k_api_key: \(try key("radarr4k"))\n"
                + "sonarr_api_key: \(try key("sonarr"))\nsonarr4k_api_key: \(try key("sonarr4k"))\n")
        let recyclarr = try text(config.appending(path: "recyclarr/recyclarr.yml"))
        for (id, url) in [("radarr", "http://radarr:7878"), ("radarr4k", "http://radarr4k:17878"),
                          ("sonarr", "http://sonarr:8989"), ("sonarr4k", "http://sonarr4k:18989")] {
            #expect(recyclarr.contains("  \(id):\n    base_url: \(url)\n    api_key: !secret \(id)_api_key\n"))
        }
        for trashID in ["d1d67249d3890e49bc12e275d989a7e9", "64fb5f9858489bdac2af690e27c8f42f", "fd161a61e3ab826d3a22d53f935696dd",
                        "72dae194fc92bf828f32cde7744e51a1", "20e0fc959f1f1704bed501f23bdae76f", "d1498e7d189fbe6c7110ceaabb7473e6",
                        "76a5053bdb2d1e4a8f16a69a37d46c12"] {
            #expect(recyclarr.contains("- trash_id: \(trashID)"), "\(trashID)")
        }
        #expect(try text(config.appending(path: "recyclarr/settings.yml")).contains("cron: 0 4 * * *"))
        let recyclarrKey = try #require(try EnvFile.load(config.appending(path: "recyclarr.env"))["RECYCLARR_API_KEY"])
        #expect(recyclarrKey.count >= 32)

        let unpackerr = try EnvFile.load(config.appending(path: "unpackerr.env"))
        for (prefix, id, url) in [("UN_RADARR_0", "radarr", "http://radarr:7878"), ("UN_RADARR_1", "radarr4k", "http://radarr4k:17878"),
                                  ("UN_SONARR_0", "sonarr", "http://sonarr:8989"), ("UN_SONARR_1", "sonarr4k", "http://sonarr4k:18989")] {
            #expect(unpackerr["\(prefix)_URL"] == url)
            #expect(unpackerr["\(prefix)_API_KEY"] == (try key(id)))
            #expect(unpackerr["\(prefix)_PATHS_0"] == "/data/Downloads/completed")
            #expect(unpackerr["\(prefix)_PROTOCOLS"] == "torrent")
        }
        for (timing, value) in [("UN_INTERVAL", "2m"), ("UN_START_DELAY", "1m"), ("UN_RETRY_DELAY", "5m"),
                                ("UN_MAX_RETRIES", "3"), ("UN_PARALLEL", "1"), ("UN_DELETE_DELAY", "5m")] {
            #expect(unpackerr[timing] == value)
        }

        let transmissionEnv = try EnvFile.load(config.appending(path: TransmissionLogin.envFile))
        #expect(transmissionEnv["USER"] == "admin")
        let password = try #require(transmissionEnv["PASS"])
        #expect(password.count == 20 && password.allSatisfy { $0.isLetter || $0.isNumber })
        #expect(TransmissionLogin.isRequired(transmissionEnv))
        let transmission = try TransmissionSettings.load(configFolder: config)
        #expect(transmission.downloadDir == "/data/Downloads/completed")
        #expect(transmission.incompleteDir == "/data/Downloads/incomplete")
        #expect(transmission.watchDir == "/data/Downloads/watch")
        #expect(transmission.peerPort == 51413)
        #expect(transmission.ratioLimitEnabled && transmission.ratioLimit == 2)
        #expect(transmission.idleSeedingLimitEnabled && transmission.idleSeedingLimit == 30)
        let raw = try #require(try JSONSerialization.jsonObject(
            with: Data(contentsOf: config.appending(path: TransmissionSettings.relativePath))) as? [String: Any])
        #expect(raw["port-forwarding-enabled"] as? Bool == false)
    }

    @Test(arguments: ["", "relative/data", "/", "/.", "  "])
    func refusesBadDataRootsWithoutWritingAnything(dataRoot: String) throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appending(path: "config")
        #expect(throws: SeedError.self) {
            try FreshStackSeeder.seed(configFolder: config, dataRoot: dataRoot, keys: countingKeys())
        }
        #expect(!FileManager.default.fileExists(atPath: config.path))
    }

    @Test func refusesANonEmptyConfigFolderAndLeavesItAlone() throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appending(path: "config")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try "keep".write(to: config.appending(path: "notes.txt"), atomically: true, encoding: .utf8)
        let data = root.appending(path: "data")

        #expect(throws: SeedError("\(config.path) is not empty")) {
            try FreshStackSeeder.seed(configFolder: config, dataRoot: data.path, keys: countingKeys())
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: config.path) == ["notes.txt"])
        #expect(!FileManager.default.fileExists(atPath: data.path))
    }

    @Test func refusesADataRootThatCannotBeCreatedBeforeTouchingTheConfigFolder() throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let blocker = root.appending(path: "file")
        try "x".write(to: blocker, atomically: true, encoding: .utf8)
        let config = root.appending(path: "config")

        #expect(throws: (any Error).self) {
            try FreshStackSeeder.seed(configFolder: config, dataRoot: blocker.appending(path: "data").path, keys: countingKeys())
        }
        #expect(!FileManager.default.fileExists(atPath: config.path))
    }

    @Test func systemKeysAreHexAndPasswordsUseLettersAndDigits() {
        let keys = FreshStackKeys.system
        let a = keys.apiKey(), b = keys.apiKey()
        #expect(a.count == 32 && a.allSatisfy(\.isHexDigit) && a == a.lowercased())
        #expect(a != b)
        let password = keys.password(length: 24)
        #expect(password.count == 24 && password.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) })
    }

    @Test func bootstrapWithoutBundledDefaultsCreatesAFreshStack() throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let emptyDefaults = root.appending(path: "Defaults")   // the app's resource URL when nothing is bundled
        let config = root.appending(path: "config")
        let runner = ScriptedRunner { executable, arguments in
            Issue.record("unexpected command: \(executable) \(arguments)")
            return CommandResult(status: 0)
        }
        for defaults in [nil, emptyDefaults] {
            let bootstrap = StackBootstrap(runner: runner, tools: testTools, defaults: defaults, keys: countingKeys())
            #expect(!bootstrap.usesBundledDefaults)
            try? FileManager.default.removeItem(at: config)
            let stack = try bootstrap.seed(configFolder: config, dataRoot: root.appending(path: "data").path, projectName: "p")
            #expect(stack == (try StackConfig.load(from: config)))
            #expect(stack.projectName == "p")
            #expect(FileManager.default.fileExists(atPath: config.appending(path: "radarr/config.xml").path))
        }
        #expect(runner.calls.withLock { $0 }.isEmpty)
    }
}

// MARK: - Wiring

/// In-memory Radarr/Sonarr/Prowlarr APIs keyed by host port, enough for `StackWirer`.
private final class FakeServarrs: @unchecked Sendable {
    struct Post {
        var port: Int
        var path: String
        var query: String?
        var body: [String: Any]
    }

    private let lock = NSLock()
    private var collections: [String: [[String: Any]]] = [:]
    private var statusFailures: [Int: Int]
    private let down: Set<Int>
    private let keys: [Int: String]
    private var nextID = 1
    private(set) var posts: [Post] = []
    var postCount: Int { lock.withLock { posts.count } }
    func postBodies(port: Int, path: String) -> [[String: Any]] {
        lock.withLock { posts.filter { $0.port == port && $0.path == path }.map(\.body) }
    }
    func allPosts() -> [Post] { lock.withLock { posts } }
    /// Bodies of `PUT config/host/<id>` per port.
    private(set) var hostPuts: [Int: [[String: Any]]] = [:]
    func hostPutBodies(port: Int) -> [[String: Any]] { lock.withLock { hostPuts[port] ?? [] } }
    var hostPutCount: Int { lock.withLock { hostPuts.values.map(\.count).reduce(0, +) } }
    private var hosts: [Int: [String: Any]] = [:]
    /// Ports whose `config/host` PUT answers 202 but changes nothing (readback must catch it).
    private let ignoresHostPut: Set<Int>

    /// `statusFailures`: how many `system/status` calls fail before the app answers; `down`: never answers;
    /// `logins`: (authenticationMethod, username) per port, default ("none", "").
    init(keys: [Int: String], statusFailures: [Int: Int] = [:], down: Set<Int> = [],
         logins: [Int: (String, String)] = [:], ignoresHostPut: Set<Int> = []) {
        self.keys = keys
        self.statusFailures = statusFailures
        self.down = down
        self.ignoresHostPut = ignoresHostPut
        for port in keys.keys {
            let (method, user) = logins[port] ?? ("none", "")
            hosts[port] = ["id": 1, "bindAddress": "*", "port": port, "authenticationMethod": method,
                           "authenticationRequired": "enabled", "username": user, "password": "",
                           "passwordConfirmation": "", "apiKey": keys[port]!]
        }
    }

    static func transmissionFields(_ kind: String) -> [[String: Any]] {
        let fields: [String: [[String: Any]]] = [
            "radarr": [["name": "host", "value": "localhost"], ["name": "port", "value": 9091], ["name": "useSsl", "value": false],
                       ["name": "urlBase", "value": "/transmission/"], ["name": "username"], ["name": "password"],
                       ["name": "movieCategory", "value": "radarr"], ["name": "addPaused", "value": false]],
            "sonarr": [["name": "host", "value": "localhost"], ["name": "port", "value": 9091], ["name": "useSsl", "value": false],
                       ["name": "urlBase", "value": "/transmission/"], ["name": "username"], ["name": "password"],
                       ["name": "tvCategory", "value": "tv-sonarr"], ["name": "addPaused", "value": false]],
        ]
        return fields[kind]!
    }

    private func schema(port: Int, resource: String) -> [[String: Any]]? {
        switch (port, resource) {
        case (9696, "indexerProxy/schema"):
            return [["implementation": "Http", "fields": [["name": "host"]], "presets": []],
                    ["implementation": "FlareSolverr", "configContract": "FlareSolverrSettings", "tags": [],
                     "fields": [["name": "host", "value": "http://localhost:8191/"], ["name": "requestTimeout", "value": 60]],
                     "presets": []]]
        case (9696, "applications/schema"):
            return ["Radarr", "Sonarr", "Lidarr"].map { name in
                ["implementation": name, "configContract": "\(name)Settings", "syncLevel": "fullSync", "enable": true, "tags": [],
                 "fields": [["name": "prowlarrUrl", "value": "http://localhost:9696"],
                            ["name": "baseUrl", "value": "http://localhost:7878"], ["name": "apiKey"],
                            ["name": "syncCategories", "value": [2000]]],
                 "presets": []]
            }
        case (_, "downloadclient/schema"):
            let kind = [7878, 17878].contains(port) ? "radarr" : "sonarr"
            return [["implementation": "Deluge", "fields": [], "presets": []],
                    ["implementation": "Transmission", "implementationName": "Transmission", "configContract": "TransmissionSettings",
                     "protocol": "torrent", "enable": true, "priority": 1, "removeCompletedDownloads": true,
                     "removeFailedDownloads": true, "tags": [], "fields": Self.transmissionFields(kind), "presets": []]]
        default:
            return nil
        }
    }

    func handle(_ request: URLRequest) throws -> HTTPResponse {
        let url = try #require(request.url)
        let port = try #require(url.port)
        guard !down.contains(port) else { throw URLError(.cannotConnectToHost) }
        #expect(request.value(forHTTPHeaderField: "X-Api-Key") == keys[port], "API key for \(port)")
        let resource = url.path.split(separator: "/").dropFirst(2).joined(separator: "/")
        return lock.withLock {
            if resource == "system/status" {
                if let left = statusFailures[port], left > 0 {
                    statusFailures[port] = left - 1
                    return HTTPResponse(status: 503)
                }
                return json(["version": "1.0"])
            }
            if resource == "config/host" { return json(hosts[port] ?? [:]) }
            if resource == "config/host/1", request.httpMethod == "PUT" {
                let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]) ?? [:]
                hostPuts[port, default: []].append(body)
                if !ignoresHostPut.contains(port) { hosts[port] = body }
                return json(body)
            }
            if request.httpMethod == "POST" {
                let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]) ?? [:]
                posts.append(Post(port: port, path: resource, query: url.query, body: body))
                var stored = body
                stored["id"] = nextID
                nextID += 1
                collections["\(port) \(resource)", default: []].append(stored)
                return json(stored)
            }
            if let schema = schema(port: port, resource: resource) { return json(schema) }
            return json(collections["\(port) \(resource)"] ?? [])
        }
    }

    private func json(_ value: Any) -> HTTPResponse {
        HTTPResponse(status: 200, body: (try? JSONSerialization.data(withJSONObject: value)) ?? Data())
    }
}

final class Sleeps: Sendable {
    let values = Mutex<[Duration]>([])
}

/// Canonical JSON text, so request bodies compare exactly (key order aside).
private func canonical(_ value: Any) -> String {
    String(decoding: (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
}

@Suite struct StackWirerTests {
    struct Fixture {
        var root: URL
        var config: URL
        var stack: StackConfig
        var keys: [String: String]
        var keysByPort: [Int: String]
        var transmissionPassword: String
        var webPassword: String
    }

    static let ports = ["radarr": 7878, "radarr4k": 17878, "sonarr": 8989, "sonarr4k": 18989, "prowlarr": 9696]

    func makeFixture(project: String = "mediastack-test") throws -> Fixture {
        let root = try tempFolder()
        let config = root.appending(path: "config")
        let summary = try FreshStackSeeder.seed(configFolder: config, dataRoot: root.appending(path: "data").path,
                                                projectName: project, keys: countingKeys())
        var keys: [String: String] = [:]
        var byPort: [Int: String] = [:]
        for (id, port) in Self.ports {
            let key = try #require(ServarrConfig.apiKey(fromXML: text(config.appending(path: "\(id)/config.xml"))))
            keys[id] = key
            byPort[port] = key
        }
        return Fixture(root: root, config: config, stack: try StackConfig.load(from: config), keys: keys,
                       keysByPort: byPort, transmissionPassword: summary.transmissionPassword, webPassword: summary.webPassword)
    }

    func wirer(_ fixture: Fixture, http: any HTTPClient, runner: any CommandRunner,
               sleeps: Sleeps = Sleeps(), timeout: Duration = .seconds(300)) -> StackWirer {
        StackWirer(http: http, runner: runner, tools: testTools, configFolder: fixture.config, stack: fixture.stack,
                   sleeper: { duration in sleeps.values.withLock { $0.append(duration) } },
                   waitTimeout: timeout, pollInterval: .seconds(5))
    }

    private let syncOK = { (_: String, _: [String]) in CommandResult(status: 0) }

    @Test func waitsForEachAppThenWiresEverythingWithExactRequestBodies() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let servers = FakeServarrs(keys: fixture.keysByPort, statusFailures: [7878: 2, 9696: 1])
        let http = FakeHTTP { try servers.handle($0) }
        let runner = FakeRunner(["\(testDocker) exec mediastack-test-recyclarr recyclarr sync": CommandResult(status: 0)])
        let sleeps = Sleeps()
        let lines = Mutex<[String]>([])

        let report = await wirer(fixture, http: http, runner: runner, sleeps: sleeps).wire { line in
            lines.withLock { $0.append(line) }
        }

        #expect(report.succeeded, "\(report.steps.filter { $0.outcome != .done })")
        #expect(report.steps.allSatisfy { $0.outcome == .done })
        #expect(sleeps.values.withLock { $0 } == [.seconds(5), .seconds(5), .seconds(5)])
        #expect(Set(report.steps.map(\.id)) == [
            "radarr.ready", "radarr.login", "radarr.rootfolder./data/Medias/Movies", "radarr.downloadclient",
            "radarr4k.login", "sonarr.login", "sonarr4k.login", "prowlarr.login",
            "radarr4k.ready", "radarr4k.rootfolder./data/Medias/Movies4K", "radarr4k.downloadclient",
            "sonarr.ready", "sonarr.rootfolder./data/Medias/TV", "sonarr.rootfolder./data/Medias/Anime", "sonarr.downloadclient",
            "sonarr4k.ready", "sonarr4k.rootfolder./data/Medias/TV4K", "sonarr4k.downloadclient",
            "prowlarr.ready", "prowlarr.tag.flaresolverr", "prowlarr.indexerproxy.flaresolverr",
            "prowlarr.app.radarr", "prowlarr.app.radarr4k", "prowlarr.app.sonarr", "prowlarr.app.sonarr4k",
            "recyclarr.sync",
        ])
        #expect(lines.withLock { $0 }.contains("Radarr root folder /data/Medias/Movies: done"))
        let login: [String: Any] = [
            "id": 1, "bindAddress": "*", "port": 17878, "apiKey": fixture.keys["radarr4k"]!,
            "authenticationMethod": "forms", "authenticationRequired": "enabled", "username": "admin",
            "password": fixture.webPassword, "passwordConfirmation": fixture.webPassword,
        ]
        #expect(servers.hostPutBodies(port: 17878).map(canonical) == [canonical(login)])
        for port in Self.ports.values {
            #expect(servers.hostPutBodies(port: port).count == 1, "\(port)")
        }
        #expect(http.requests.withLock { $0 }.filter { $0.httpMethod == "PUT" }.allSatisfy { $0.url?.path.hasSuffix("/config/host/1") == true })
        #expect(report.steps.firstIndex { $0.id == "prowlarr.login" }! < report.steps.firstIndex { $0.id == "prowlarr.tag.flaresolverr" }!)
        #expect(report.steps.firstIndex { $0.id == "radarr.login" }! < report.steps.firstIndex { $0.id == "radarr.downloadclient" }!)

        #expect(servers.postBodies(port: 7878, path: "rootfolder").map(canonical) == [canonical(["path": "/data/Medias/Movies"])])
        #expect(servers.postBodies(port: 8989, path: "rootfolder").map(canonical)
                == [canonical(["path": "/data/Medias/TV"]), canonical(["path": "/data/Medias/Anime"])])
        #expect(servers.postBodies(port: 18989, path: "rootfolder").map(canonical) == [canonical(["path": "/data/Medias/TV4K"])])

        let radarr4kClient: [String: Any] = [
            "implementation": "Transmission", "implementationName": "Transmission", "configContract": "TransmissionSettings",
            "protocol": "torrent", "name": "Transmission", "enable": true, "priority": 1,
            "removeCompletedDownloads": true, "removeFailedDownloads": true, "tags": [],
            "fields": [["name": "host", "value": "transmission"], ["name": "port", "value": 9091], ["name": "useSsl", "value": false],
                       ["name": "urlBase", "value": "/transmission/"], ["name": "username", "value": "admin"],
                       ["name": "password", "value": fixture.transmissionPassword],
                       ["name": "movieCategory", "value": "radarrfourk"], ["name": "addPaused", "value": false]],
        ]
        #expect(servers.postBodies(port: 17878, path: "downloadclient").map(canonical) == [canonical(radarr4kClient)])
        let sonarrCategory = try #require(servers.postBodies(port: 8989, path: "downloadclient").first?["fields"] as? [[String: Any]])
        #expect(sonarrCategory.first { $0["name"] as? String == "tvCategory" }?["value"] as? String == "sonarr")
        #expect(servers.allPosts().filter { $0.path == "downloadclient" }.allSatisfy { $0.query == "forceSave=true" })

        #expect(servers.postBodies(port: 9696, path: "tag").map(canonical) == [canonical(["label": "flaresolverr"])])
        let tagID = try #require(servers.allPosts().firstIndex { $0.path == "tag" }).advanced(by: 1)
        let proxy: [String: Any] = [
            "implementation": "FlareSolverr", "configContract": "FlareSolverrSettings", "name": "FlareSolverr", "tags": [tagID],
            "fields": [["name": "host", "value": "http://flaresolverr:8191/"], ["name": "requestTimeout", "value": 60]],
        ]
        #expect(servers.postBodies(port: 9696, path: "indexerProxy").map(canonical) == [canonical(proxy)])

        func app(_ name: String, _ implementation: String, _ syncLevel: String, _ baseURL: String, _ key: String) -> [String: Any] {
            ["implementation": implementation, "configContract": "\(implementation)Settings", "name": name, "enable": true,
             "syncLevel": syncLevel, "tags": [],
             "fields": [["name": "prowlarrUrl", "value": "http://prowlarr:9696"], ["name": "baseUrl", "value": baseURL],
                        ["name": "apiKey", "value": key], ["name": "syncCategories", "value": [2000]]]]
        }
        #expect(servers.postBodies(port: 9696, path: "applications").map(canonical) == [
            canonical(app("Radarr", "Radarr", "fullSync", "http://radarr:7878", fixture.keys["radarr"]!)),
            canonical(app("Radarr-4K", "Radarr", "addOnly", "http://radarr4k:17878", fixture.keys["radarr4k"]!)),
            canonical(app("Sonarr", "Sonarr", "fullSync", "http://sonarr:8989", fixture.keys["sonarr"]!)),
            canonical(app("Sonarr-4K", "Sonarr", "fullSync", "http://sonarr4k:18989", fixture.keys["sonarr4k"]!)),
        ])
        #expect(servers.allPosts().filter { ["indexerProxy", "applications"].contains($0.path) }
            .allSatisfy { $0.query == "forceSave=true" })
        #expect(runner.calls.withLock { $0 } == ["\(testDocker) exec mediastack-test-recyclarr recyclarr sync"])
    }

    @Test func secondRunFindsEverythingPresentAndPostsNothing() async throws {
        let fixture = try makeFixture(project: "mediastack")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let servers = FakeServarrs(keys: fixture.keysByPort)
        let http = FakeHTTP { try servers.handle($0) }
        let runner = FakeRunner(["\(testDocker) exec recyclarr recyclarr sync": CommandResult(status: 0)])
        let first = await wirer(fixture, http: http, runner: runner).wire { _ in }
        #expect(first.succeeded)
        let postsAfterFirst = servers.postCount

        let second = await wirer(fixture, http: http, runner: runner).wire { _ in }

        #expect(servers.postCount == postsAfterFirst)
        #expect(servers.hostPutCount == 5)
        #expect(http.requests.withLock { $0 }.allSatisfy { $0.httpMethod != "DELETE" })
        #expect(http.requests.withLock { $0 }.filter { $0.httpMethod == "PUT" }.count == 5)
        for step in second.steps {
            if step.id.hasSuffix(".ready") || step.id == "recyclarr.sync" {
                #expect(step.outcome == .done, "\(step.id)")
            } else {
                #expect(step.outcome == .alreadyPresent, "\(step.id)")
            }
        }
        #expect(second.steps.count == first.steps.count)
        #expect(runner.calls.withLock { $0 }.count == 2)
    }

    @Test func oneUnreachableAppFailsAloneAndTheRestIsWired() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let servers = FakeServarrs(keys: fixture.keysByPort, down: [8989])
        let http = FakeHTTP { try servers.handle($0) }
        let runner = FakeRunner(["\(testDocker) exec mediastack-test-recyclarr recyclarr sync": CommandResult(status: 0)])
        let sleeps = Sleeps()

        let report = await wirer(fixture, http: http, runner: runner, sleeps: sleeps, timeout: .seconds(10)).wire { _ in }

        #expect(!report.succeeded)
        guard case .failed(let reason)? = report.outcome("sonarr.ready") else {
            Issue.record("sonarr.ready should fail")
            return
        }
        #expect(reason.contains("unreachable"))
        // 10 s at 5 s intervals: three attempts, two sleeps.
        #expect(sleeps.values.withLock { $0 }.count == 2)
        #expect(!report.steps.contains { $0.id.hasPrefix("sonarr.") && $0.id != "sonarr.ready" })
        #expect(servers.allPosts().allSatisfy { $0.port != 8989 })
        for id in ["radarr.downloadclient", "radarr4k.downloadclient", "sonarr4k.rootfolder./data/Medias/TV4K",
                   "prowlarr.indexerproxy.flaresolverr", "prowlarr.app.radarr", "recyclarr.sync"] {
            #expect(report.outcome(id) == .done, "\(id)")
        }
    }

    @Test func recyclarrFailureIsReportedWithItsLastLine() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let servers = FakeServarrs(keys: fixture.keysByPort)
        let runner = ScriptedRunner { executable, arguments in
            #expect(executable == testDocker)
            #expect(arguments == ["exec", "mediastack-test-recyclarr", "recyclarr", "sync"])
            return CommandResult(status: 1, stderr: "starting\nNo such container: mediastack-test-recyclarr\n")
        }
        let report = await wirer(fixture, http: FakeHTTP { try servers.handle($0) }, runner: runner).wire { _ in }
        #expect(report.outcome("recyclarr.sync") == .failed("No such container: mediastack-test-recyclarr"))
        #expect(report.outcome("radarr.downloadclient") == .done)
    }

    @Test func anExistingLoginIsNeverReplaced() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let servers = FakeServarrs(keys: fixture.keysByPort, logins: [8989: ("forms", "someone"), 9696: ("basic", "owner")])
        let runner = FakeRunner(["\(testDocker) exec mediastack-test-recyclarr recyclarr sync": CommandResult(status: 0)])
        let report = await wirer(fixture, http: FakeHTTP { try servers.handle($0) }, runner: runner).wire { _ in }

        #expect(report.outcome("sonarr.login") == .alreadyPresent)
        #expect(report.outcome("prowlarr.login") == .alreadyPresent)
        #expect(servers.hostPutBodies(port: 8989).isEmpty)
        #expect(servers.hostPutBodies(port: 9696).isEmpty)
        #expect(report.outcome("radarr.login") == .done)
        #expect(report.succeeded)
    }

    @Test func aMissingWebLoginFileFailsOnlyTheLoginSteps() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try FileManager.default.removeItem(at: fixture.config.appending(path: WebLogin.envFile))
        let servers = FakeServarrs(keys: fixture.keysByPort)
        let runner = FakeRunner(["\(testDocker) exec mediastack-test-recyclarr recyclarr sync": CommandResult(status: 0)])
        let report = await wirer(fixture, http: FakeHTTP { try servers.handle($0) }, runner: runner).wire { _ in }

        #expect(servers.hostPutCount == 0)
        for step in report.steps {
            if step.id.hasSuffix(".login") {
                #expect(step.outcome == .failed("no webui.env in the config folder"), "\(step.id)")
            } else {
                #expect(step.outcome == .done, "\(step.id)")
            }
        }
        #expect(report.steps.filter { $0.id.hasSuffix(".login") }.count == 5)
    }

    @Test func aLoginTheAppDidNotKeepFailsTheReadback() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let servers = FakeServarrs(keys: fixture.keysByPort, ignoresHostPut: [7878])
        let runner = FakeRunner(["\(testDocker) exec mediastack-test-recyclarr recyclarr sync": CommandResult(status: 0)])
        let report = await wirer(fixture, http: FakeHTTP { try servers.handle($0) }, runner: runner).wire { _ in }

        #expect(servers.hostPutBodies(port: 7878).count == 1)
        #expect(report.outcome("radarr.login") == .failed("config/host still reports none authentication"))
        #expect(report.outcome("radarr.downloadclient") == .done)
        #expect(report.outcome("radarr4k.login") == .done)
    }

    @Test func validationErrorsAreReportedWithoutEchoingTheBody() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let servers = FakeServarrs(keys: fixture.keysByPort)
        let http = FakeHTTP { request in
            if request.httpMethod == "POST", request.url?.port == 7878, request.url?.path == "/api/v3/rootfolder" {
                let body = try JSONSerialization.data(withJSONObject: [["propertyName": "Path", "errorMessage": "Folder is not writable"]])
                return HTTPResponse(status: 400, body: body)
            }
            return try servers.handle(request)
        }
        let runner = FakeRunner(["\(testDocker) exec mediastack-test-recyclarr recyclarr sync": CommandResult(status: 0)])
        let report = await wirer(fixture, http: http, runner: runner).wire { _ in }
        #expect(report.outcome("radarr.rootfolder./data/Medias/Movies")
                == .failed("POST rootfolder: HTTP 400: Folder is not writable"))
        #expect(report.outcome("radarr.downloadclient") == .done)
    }
}

@Suite struct FreshCommandLineTests {
    @Test func initFreshAndWireParse() throws {
        let fresh = try #require(CTLArguments.parse(["--config", "/tmp/c", "init", "--fresh", "--data", "/tmp/d", "--project", "p"]))
        #expect(fresh.command == "init" && fresh.fresh && fresh.dataRoot == "/tmp/d" && fresh.projectName == "p")
        #expect(fresh.defaultsFolder == nil)
        let plain = try #require(CTLArguments.parse(["init", "--data", "/tmp/d", "--defaults", "/tmp/D"]))
        #expect(!plain.fresh && plain.defaultsFolder?.path == "/tmp/D")
        #expect(try #require(CTLArguments.parse(["wire"])).command == "wire")
        #expect(CTLArguments.parse(["wire", "radarr"]) == nil)
    }
}
