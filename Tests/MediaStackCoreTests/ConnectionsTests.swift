import Foundation
import Synchronization
import Testing
@testable import MediaStackCore

// Fixture API keys. The auditor must compare these, never show them.
private let radarrKey = "radarr-key"
private let radarr4kKey = "radarr4k-key"
private let sonarrKey = "sonarr-key"
private let sonarr4kKey = "sonarr4k-key"
private let seerrKey = "seerr-key"
private let allSecrets = [radarrKey, radarr4kKey, sonarrKey, sonarr4kKey, seerrKey]

private let arrIDs = ["radarr", "radarr4k", "sonarr", "sonarr4k"]
private let arrKeys = ["radarr": radarrKey, "radarr4k": radarr4kKey, "sonarr": sonarrKey, "sonarr4k": sonarr4kKey]
private let arrPorts = ["radarr": 7878, "radarr4k": 17878, "sonarr": 8989, "sonarr4k": 18989]

// MARK: - Fixtures

private func temporaryFolder(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "mediastack-\(label)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func write(_ text: String, to folder: URL, path: String) throws {
    let url = folder.appending(path: path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

private func writeArrConfig(id: String, key: String = "", to folder: URL) throws {
    let resolved = key.isEmpty ? arrKeys[id]! : key
    try write("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<Config><ApiKey>\(resolved)</ApiKey></Config>",
              to: folder, path: "\(id)/config.xml")
}

private let prowlarrKey = "prowlarr-key"

private func writeProwlarrConfig(to folder: URL) throws {
    try writeArrConfig(id: "prowlarr", key: prowlarrKey, to: folder)
}

private func writeSeerrSettings(to folder: URL) throws {
    try write("{\"main\":{\"apiKey\":\"\(seerrKey)\"}}", to: folder, path: "seerr/settings.json")
}

/// The stack under test: `StackConfig.defaults` trimmed to `ids`, plus any preset not in the defaults
/// (teleseerr, unpackerr, cloudflared).
private func stack(_ ids: [String]) -> StackConfig {
    let defaults = StackConfig.defaults(dataRoot: "/data")
    let extraPresets = ContainerSpec.presets.filter { preset in !defaults.containers.contains { $0.id == preset.id } }
    var config = defaults
    config.containers = (defaults.containers + extraPresets).filter { ids.contains($0.id) }
    return config
}

private func applier(healthy: Bool = true, runner: any CommandRunner = FakeRunner([:])) -> SettingsApplier {
    SettingsApplier(runner: runner, tools: testTools, isHealthy: { _ in healthy },
                    healthTimeout: .milliseconds(50), healthPollInterval: .milliseconds(10))
}

private func json(_ text: String) -> HTTPResponse { HTTPResponse(status: 200, body: Data(text.utf8)) }

private func merge(_ routes: [String: HTTPResponse]...) -> [String: HTTPResponse] {
    routes.reduce(into: [:]) { result, next in result.merge(next) { _, latest in latest } }
}

/// Routes by `"METHOD url"`; an unexpected request fails the test. `FakeHTTP` records every request.
private func routedHTTP(_ routes: [String: HTTPResponse]) -> FakeHTTP {
    FakeHTTP { request in
        let key = "\(request.httpMethod ?? "GET") \(request.url?.absoluteString ?? "")"
        guard let response = routes[key] else {
            Issue.record("unexpected request: \(key)")
            return HTTPResponse(status: 404)
        }
        return response
    }
}

private func transmissionClientObject(host: String, port: Int, id: Int = 1) -> String {
    """
    {"id":\(id),"name":"Transmission","implementation":"Transmission","enable":true,
     "fields":[{"name":"host","value":"\(host)"},{"name":"port","value":\(port)},
               {"name":"urlBase","value":"/transmission/"},{"name":"category","value":""}]}
    """
}

private func transmissionClients(host: String, port: Int = 9091, id: Int = 1) -> String {
    "[\(transmissionClientObject(host: host, port: port, id: id))]"
}

private func torznabIndexer(id: Int, name: String, baseURL: String, implementation: String = "Torznab") -> String {
    """
    [{"id":\(id),"name":"\(name)","implementation":"\(implementation)",
      "fields":[{"name":"baseUrl","value":"\(baseURL)"}]}]
    """
}

private func plexNotifications(host: String = "host.docker.internal", port: Int = 32400, id: Int = 3) -> String {
    """
    [{"id":\(id),"name":"Plex","implementation":"PlexServer",
      "fields":[{"name":"host","value":"\(host)"},{"name":"port","value":\(port)}]}]
    """
}

/// The three API lists every Arr is audited for.
private func arrRoutes(id: String, downloadClients: String = "[]", indexers: String = "[]",
                       notifications: String = "[]") -> [String: HTTPResponse] {
    let port = arrPorts[id]!
    return [
        "GET http://127.0.0.1:\(port)/api/v3/downloadclient": json(downloadClients),
        "GET http://127.0.0.1:\(port)/api/v3/indexer": json(indexers),
        "GET http://127.0.0.1:\(port)/api/v3/notification": json(notifications),
    ]
}

private func prowlarrApplication(id: Int, name: String, baseURL: String, apiKey: String,
                                 prowlarrURL: String = "http://prowlarr:9696") -> String {
    """
    {"id":\(id),"name":"\(name)","implementation":"Radarr",
     "fields":[{"name":"baseUrl","value":"\(baseURL)"},
               {"name":"prowlarrUrl","value":"\(prowlarrURL)"},
               {"name":"apiKey","value":"\(apiKey)"}]}
    """
}

private func allProwlarrApplications() -> String {
    let applications = arrIDs.enumerated().map { index, id in
        prowlarrApplication(id: 10 + index, name: id, baseURL: "http://\(id):\(arrPorts[id]!)", apiKey: arrKeys[id]!)
    }
    return "[" + applications.joined(separator: ",") + "]"
}

private func flaresolverrProxy(host: String = "http://flaresolverr:8191/") -> String {
    """
    [{"id":1,"name":"FlareSolverr","implementation":"FlareSolverr",
      "fields":[{"name":"host","value":"\(host)"}]}]
    """
}

private func prowlarrRoutes(applications: String, proxies: String = flaresolverrProxy()) -> [String: HTTPResponse] {
    [
        "GET http://127.0.0.1:9696/api/v1/applications": json(applications),
        "GET http://127.0.0.1:9696/api/v1/indexerProxy": json(proxies),
    ]
}

private func seerrServer(id: Int, name: String, hostname: String, port: Int, apiKey: String) -> String {
    """
    {"id":\(id),"name":"\(name)","hostname":"\(hostname)","port":\(port),"apiKey":"\(apiKey)",
     "useSsl":false,"baseUrl":"","activeProfileId":3,"activeProfileName":"HD - 1080p","is4k":false}
    """
}

private func allSeerrServers(_ kind: String) -> String {
    let ids = kind == "radarr" ? ["radarr", "radarr4k"] : ["sonarr", "sonarr4k"]
    let base = kind == "radarr" ? 1 : 3
    let servers = ids.enumerated().map { index, id in
        seerrServer(id: base + index, name: id, hostname: id, port: arrPorts[id]!, apiKey: arrKeys[id]!)
    }
    return "[" + servers.joined(separator: ",") + "]"
}

private func plexSettings(ip: String = "host.docker.internal", port: Int = 32400, useSsl: Bool = false) -> String {
    """
    {"ip":"\(ip)","port":\(port),"name":"Plex","machineId":"machine-1","useSsl":\(useSsl),
     "externalUrl":"","libraries":[{"id":"1","name":"Movies"}]}
    """
}

private func seerrRoutes(radarr: String, sonarr: String, plex: String, webhookEnabled: Bool = false) -> [String: HTTPResponse] {
    [
        "GET http://127.0.0.1:5055/api/v1/settings/notifications/webhook":
            json("{\"enabled\":\(webhookEnabled),\"types\":4062,\"options\":{\"webhookUrl\":\"http://teleseerr:3000/webhook/x\"}}"),
        "GET http://127.0.0.1:5055/api/v1/settings/radarr": json(radarr),
        "GET http://127.0.0.1:5055/api/v1/settings/sonarr": json(sonarr),
        "GET http://127.0.0.1:5055/api/v1/settings/plex": json(plex),
    ]
}

/// Every env key `audit()` expects when the whole stack is enabled, with the values it expects.
private func writeExpectedEnv(to folder: URL) throws {
    try write("""
    # TeleSeerr settings
    SEERR_URL=http://seerr:5055
    SEERR_API_KEY=\(seerrKey)
    TELESEERR_RADARR_URL=http://radarr:7878
    TELESEERR_RADARR_API_KEY=\(radarrKey)
    TELESEERR_RADARR_4K_URL=http://radarr4k:17878
    TELESEERR_RADARR_4K_API_KEY=\(radarr4kKey)
    TELESEERR_SONARR_URL=http://sonarr:8989
    TELESEERR_SONARR_API_KEY=\(sonarrKey)
    TELESEERR_SONARR_4K_URL=http://sonarr4k:18989
    TELESEERR_SONARR_4K_API_KEY=\(sonarr4kKey)
    """, to: folder, path: "teleseerr.env")
    try write("""
    UN_RADARR_0_URL=http://radarr:7878
    UN_RADARR_0_API_KEY=\(radarrKey)
    UN_RADARR_0_PATHS_0=/data/Downloads/completed
    UN_RADARR_1_URL=http://radarr4k:17878
    UN_RADARR_1_API_KEY=\(radarr4kKey)
    UN_RADARR_1_PATHS_0=/data/Downloads/completed
    UN_SONARR_0_URL=http://sonarr:8989
    UN_SONARR_0_API_KEY=\(sonarrKey)
    UN_SONARR_0_PATHS_0=/data/Downloads/completed
    UN_SONARR_1_URL=http://sonarr4k:18989
    UN_SONARR_1_API_KEY=\(sonarr4kKey)
    UN_SONARR_1_PATHS_0=/data/Downloads/completed
    """, to: folder, path: "unpackerr.env")
}

private func check(_ checks: [ConnectionCheck], _ id: String) throws -> ConnectionCheck {
    try #require(checks.first { $0.id == id })
}

// MARK: - Tests

@Suite struct ConnectionsTests {
    @Test func auditIsAllGreenWhenEverySettingPointsAtTheStack() async throws {
        let folder = try temporaryFolder("green")
        defer { try? FileManager.default.removeItem(at: folder) }
        for id in arrIDs { try writeArrConfig(id: id, to: folder) }
        try writeProwlarrConfig(to: folder)
        try writeSeerrSettings(to: folder)
        try writeExpectedEnv(to: folder)

        let routes = merge(
            arrRoutes(id: "radarr", downloadClients: transmissionClients(host: "transmission"),
                      indexers: torznabIndexer(id: 5, name: "Prowlarr", baseURL: "http://prowlarr:9696/1/"),
                      notifications: plexNotifications()),
            arrRoutes(id: "radarr4k", downloadClients: transmissionClients(host: "transmission"),
                      indexers: torznabIndexer(id: 5, name: "Prowlarr", baseURL: "http://prowlarr:9696/2/"),
                      notifications: plexNotifications()),
            arrRoutes(id: "sonarr", downloadClients: transmissionClients(host: "transmission"),
                      indexers: torznabIndexer(id: 5, name: "Prowlarr", baseURL: "http://prowlarr:9696/3/"),
                      notifications: plexNotifications()),
            arrRoutes(id: "sonarr4k", downloadClients: transmissionClients(host: "transmission"),
                      indexers: torznabIndexer(id: 5, name: "Prowlarr", baseURL: "http://prowlarr:9696/4/"),
                      notifications: plexNotifications()),
            prowlarrRoutes(applications: allProwlarrApplications()),
            seerrRoutes(radarr: allSeerrServers("radarr"), sonarr: allSeerrServers("sonarr"), plex: plexSettings(),
                        webhookEnabled: true)
        )

        let stackConfig = stack(["seerr", "prowlarr", "flaresolverr", "transmission",
                                 "radarr", "radarr4k", "sonarr", "sonarr4k", "teleseerr", "unpackerr"])
        let auditor = ConnectionAuditor(configFolder: folder, stack: stackConfig, http: routedHTTP(routes), applier: applier())
        let checks = await auditor.audit()

        let failing = checks.filter { $0.status != .ok }
        #expect(failing.isEmpty, "\(failing)")
        let ids = checks.map(\.id)
        #expect(ids.count == 45)
        #expect(Set(ids).count == ids.count)
        #expect(ids.contains("radarr4k.downloadclient.1"))
        #expect(ids.contains("sonarr.indexer.5"))
        #expect(ids.contains("prowlarr.app.sonarr4k"))
        #expect(ids.contains("prowlarr.flaresolverr"))
        #expect(ids.contains("seerr.radarr.2"))
        #expect(ids.contains("seerr.plex"))
        #expect(ids.contains("teleseerr.env.SEERR_API_KEY"))
        #expect(ids.contains("unpackerr.env.UN_SONARR_1_API_KEY"))
        for row in checks {
            for secret in allSecrets {
                #expect(!row.expected.contains(secret), "expected leaked in \(row.id)")
                #expect(!row.actual.contains(secret), "actual leaked in \(row.id)")
            }
        }
    }

    @Test func wrongTransmissionHostIsAFixableMismatchAndTheFixSendsTheWholeObject() async throws {
        let folder = try temporaryFolder("transmission-fix")
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeArrConfig(id: "radarr", to: folder)

        let stale = transmissionClientObject(host: "localhost", port: 9090)
        let http = routedHTTP(merge(
            arrRoutes(id: "radarr", downloadClients: transmissionClients(host: "localhost", port: 9090)),
            [
                "GET http://127.0.0.1:7878/api/v3/downloadclient/1": json(stale),
                "PUT http://127.0.0.1:7878/api/v3/downloadclient/1?forceSave=true": json("{}"),
            ]
        ))
        let auditor = ConnectionAuditor(configFolder: folder, stack: stack(["radarr", "transmission"]),
                                        http: http, applier: applier())
        let checks = await auditor.audit()
        let row = try check(checks, "radarr.downloadclient.1")
        #expect(row.status == .mismatch)
        #expect(row.fixable)
        #expect(row.expected == "transmission:9091")
        #expect(row.actual == "localhost:9090")

        try await auditor.fix(row, log: { _ in })

        let puts = http.requests.withLock { $0 }.filter { $0.httpMethod == "PUT" }
        #expect(puts.count == 1)
        let put = try #require(puts.first)
        #expect(put.url?.absoluteString == "http://127.0.0.1:7878/api/v3/downloadclient/1?forceSave=true")
        #expect(put.value(forHTTPHeaderField: "X-Api-Key") == radarrKey)
        #expect(put.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let body = try #require(put.httpBody)
        let sent = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let original = try #require(try JSONSerialization.jsonObject(with: Data(stale.utf8)) as? [String: Any])

        // The full object goes back: every other top-level key and field is unchanged.
        #expect(Set(sent.keys) == Set(original.keys))
        for key in original.keys where key != "fields" {
            #expect(NSDictionary(dictionary: ["value": original[key]!]).isEqual(to: ["value": sent[key]!]),
                    "field \(key) changed")
        }
        let sentFields = try #require(sent["fields"] as? [[String: Any]])
        let originalFields = try #require(original["fields"] as? [[String: Any]])
        #expect(sentFields.map { $0["name"] as? String } == originalFields.map { $0["name"] as? String })
        for (before, after) in zip(originalFields, sentFields) {
            switch before["name"] as? String {
            case "host":
                #expect(before["value"] as? String == "localhost")
                #expect(after["value"] as? String == "transmission")
            case "port":
                #expect(before["value"] as? Int == 9090)
                #expect(after["value"] as? Int == 9091)
            default:
                #expect(NSDictionary(dictionary: before).isEqual(to: after))
            }
        }
        #expect(sent["enable"] as? Bool == true)
        #expect(sent["name"] as? String == "Transmission")
    }

    @Test func nonTorznabAndExternalIndexersAreNotChecked() async throws {
        let folder = try temporaryFolder("indexers")
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeArrConfig(id: "radarr", to: folder)

        let indexers = """
        [{"id":1,"name":"NZBgeek","implementation":"Newznab",
          "fields":[{"name":"baseUrl","value":"https://api.nzbgeek.info/"}]},
         {"id":2,"name":"External Torznab","implementation":"Torznab",
          "fields":[{"name":"baseUrl","value":"https://api.nzbgeek.info/torznab"}]}]
        """
        let http = routedHTTP(arrRoutes(id: "radarr", indexers: indexers))
        let auditor = ConnectionAuditor(configFolder: folder, stack: stack(["radarr", "transmission"]),
                                        http: http, applier: applier())
        let checks = await auditor.audit()
        #expect(checks.isEmpty, "\(checks.map(\.id))")
    }

    @Test func aTorznabIndexerStillPointingAtJackettIsAMismatchThatCannotBeAutoFixed() async throws {
        let folder = try temporaryFolder("jackett")
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeArrConfig(id: "radarr", to: folder)
        try writeProwlarrConfig(to: folder)

        let jackettURL = "http://jackett:9117/api/v2.0/indexers/all/results/torznab/"
        let http = routedHTTP(merge(
            arrRoutes(id: "radarr", indexers: torznabIndexer(id: 9, name: "Jackett", baseURL: jackettURL)),
            prowlarrRoutes(applications: "[\(prowlarrApplication(id: 10, name: "Radarr", baseURL: "http://radarr:7878", apiKey: radarrKey))]")
        ))
        let auditor = ConnectionAuditor(configFolder: folder, stack: stack(["radarr", "transmission", "prowlarr"]),
                                        http: http, applier: applier())
        let checks = await auditor.audit()
        let row = try check(checks, "radarr.indexer.9")
        #expect(row.status == .mismatch)
        #expect(!row.fixable)
        #expect(row.expected == "http://prowlarr:9696/…")
        #expect(row.actual == jackettURL)
        // Prowlarr's application sync owns indexers, so there is deliberately no fix.
        await #expect(throws: SettingsError.self) { try await auditor.fix(row, log: { _ in }) }
    }

    @Test func prowlarrApplicationsAreMatchedByExactServiceHost() async throws {
        let folder = try temporaryFolder("prowlarr-match")
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeArrConfig(id: "radarr", to: folder)
        try writeArrConfig(id: "radarr4k", to: folder)
        try writeProwlarrConfig(to: folder)

        // The Radarr 4K application mistakenly points its baseUrl at Radarr.
        let crossed = merge(
            arrRoutes(id: "radarr"),
            arrRoutes(id: "radarr4k"),
            prowlarrRoutes(applications: "["
                + prowlarrApplication(id: 10, name: "Radarr", baseURL: "http://radarr:7878", apiKey: radarrKey) + ","
                + prowlarrApplication(id: 11, name: "Radarr 4K", baseURL: "http://radarr:7878", apiKey: radarr4kKey) + "]")
        )
        let auditor = ConnectionAuditor(configFolder: folder, stack: stack(["radarr", "radarr4k", "prowlarr"]),
                                        http: routedHTTP(crossed), applier: applier())
        let checks = await auditor.audit()
        let radarr = try check(checks, "prowlarr.app.radarr")
        #expect(radarr.status == .mismatch)
        #expect(radarr.actual == "2 found")
        #expect(!radarr.fixable)
        let radarr4k = try check(checks, "prowlarr.app.radarr4k")
        #expect(radarr4k.status == .mismatch)
        #expect(radarr4k.actual == "0 found")
        #expect(radarr4k.expected == "one application for http://radarr4k:17878")

        // Correct hosts with a wrong base URL is a mismatch, not a silent cross-match.
        let wrongPort = merge(
            arrRoutes(id: "radarr"),
            arrRoutes(id: "radarr4k"),
            prowlarrRoutes(applications: "["
                + prowlarrApplication(id: 10, name: "Radarr", baseURL: "http://radarr:7878", apiKey: radarrKey) + ","
                + prowlarrApplication(id: 11, name: "Radarr 4K", baseURL: "http://radarr4k:7878", apiKey: radarr4kKey) + "]")
        )
        let second = await ConnectionAuditor(configFolder: folder, stack: stack(["radarr", "radarr4k", "prowlarr"]),
                                             http: routedHTTP(wrongPort), applier: applier()).audit()
        let row = try check(second, "prowlarr.app.radarr4k")
        #expect(row.status == .mismatch)
        #expect(row.actual.hasPrefix("http://radarr4k:7878, http://prowlarr:9696"))
    }

    @Test func prowlarrApplicationFixSendsCorrectedFields() async throws {
        let folder = try temporaryFolder("prowlarr-fix")
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeArrConfig(id: "radarr", to: folder)
        try writeProwlarrConfig(to: folder)

        let application = prowlarrApplication(id: 10, name: "Radarr", baseURL: "http://radarr:9999", apiKey: "stale")
        let http = routedHTTP(merge(
            arrRoutes(id: "radarr"),
            prowlarrRoutes(applications: "[\(application)]"),
            ["PUT http://127.0.0.1:9696/api/v1/applications/10?forceSave=true": json("{}")]
        ))
        let auditor = ConnectionAuditor(configFolder: folder, stack: stack(["radarr", "prowlarr"]),
                                        http: http, applier: applier())
        let row = try check(await auditor.audit(), "prowlarr.app.radarr")
        #expect(row.status == .mismatch)
        #expect(row.fixable)

        try await auditor.fix(row, log: { _ in })

        let put = try #require(http.requests.withLock { $0 }.first { $0.httpMethod == "PUT" })
        #expect(put.url?.absoluteString == "http://127.0.0.1:9696/api/v1/applications/10?forceSave=true")
        let body = try #require(put.httpBody)
        let sent = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let fields = try #require(sent["fields"] as? [[String: Any]])
        func field(_ name: String) -> Any? { fields.first { $0["name"] as? String == name }?["value"] }
        #expect(field("baseUrl") as? String == "http://radarr:7878")
        #expect(field("prowlarrUrl") as? String == "http://prowlarr:9696")
        #expect(field("apiKey") as? String == radarrKey)
        #expect(sent["id"] as? Int == 10)
        #expect(sent["name"] as? String == "Radarr")
    }

    @Test func maskedAPIKeysAreNotMismatches() async throws {
        let folder = try temporaryFolder("masked")
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeArrConfig(id: "radarr", to: folder)
        try writeProwlarrConfig(to: folder)
        try writeSeerrSettings(to: folder)

        let http = routedHTTP(merge(
            arrRoutes(id: "radarr"),
            prowlarrRoutes(applications: "[\(prowlarrApplication(id: 10, name: "Radarr", baseURL: "http://radarr:7878", apiKey: "********"))]"),
            seerrRoutes(radarr: "[\(seerrServer(id: 1, name: "Radarr", hostname: "radarr", port: 7878, apiKey: "********"))]",
                        sonarr: "[]", plex: plexSettings())
        ))
        let checks = await ConnectionAuditor(configFolder: folder,
                                             stack: stack(["radarr", "prowlarr", "seerr"]),
                                             http: http, applier: applier()).audit()
        let app = try check(checks, "prowlarr.app.radarr")
        #expect(app.status == .ok)
        #expect(app.actual.contains("API key hidden by Prowlarr (not compared)"))   // never claims a match it could not check
        #expect(!app.actual.contains("*"))
        let server = try check(checks, "seerr.radarr.1")
        #expect(server.status == .ok)
        #expect(server.actual == "radarr:7878")
    }

    @Test func seerrServerFixRemovesTheReadOnlyIDAndCorrectsHostAndKey() async throws {
        let folder = try temporaryFolder("seerr-server")
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeArrConfig(id: "radarr", to: folder)
        try writeSeerrSettings(to: folder)

        let stale = seerrServer(id: 7, name: "Radarr", hostname: "old-radarr", port: 7878, apiKey: "stale-key")
        let http = routedHTTP(merge(
            arrRoutes(id: "radarr"),
            seerrRoutes(radarr: "[\(stale)]", sonarr: "[]", plex: plexSettings()),
            ["PUT http://127.0.0.1:5055/api/v1/settings/radarr/7": json("{}")]
        ))
        let auditor = ConnectionAuditor(configFolder: folder, stack: stack(["radarr", "seerr"]),
                                        http: http, applier: applier())
        let row = try check(await auditor.audit(), "seerr.radarr.7")
        #expect(row.status == .mismatch)
        #expect(row.fixable)
        #expect(row.expected == "radarr:7878, Radarr's API key")
        #expect(row.actual == "old-radarr:7878, API key differs from Radarr's")
        #expect(!row.expected.contains("stale-key"))
        #expect(!row.actual.contains("stale-key"))

        try await auditor.fix(row, log: { _ in })

        let put = try #require(http.requests.withLock { $0 }.first { $0.httpMethod == "PUT" })
        #expect(put.url?.absoluteString == "http://127.0.0.1:5055/api/v1/settings/radarr/7")
        #expect(put.value(forHTTPHeaderField: "X-Api-Key") == seerrKey)
        let body = try #require(put.httpBody)
        let sent = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(sent["hostname"] as? String == "radarr")
        #expect(sent["apiKey"] as? String == radarrKey)
        #expect(sent["id"] == nil)
        #expect(sent["port"] as? Int == 7878)
        #expect(sent["useSsl"] as? Bool == false)
        #expect(sent["activeProfileId"] as? Int == 3)
        #expect(sent["name"] as? String == "Radarr")
        #expect(!String(decoding: body, as: UTF8.self).contains("stale-key"))
    }

    @Test func seerrPlexFixDropsTheFieldsItsAPIDoesNotAccept() async throws {
        let folder = try temporaryFolder("seerr-plex")
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeSeerrSettings(to: folder)

        let http = routedHTTP(merge(
            seerrRoutes(radarr: "[]", sonarr: "[]", plex: plexSettings(ip: "127.0.0.1", useSsl: true)),
            ["POST http://127.0.0.1:5055/api/v1/settings/plex": json("{}")]
        ))
        let auditor = ConnectionAuditor(configFolder: folder, stack: stack(["seerr"]), http: http, applier: applier())
        let row = try check(await auditor.audit(), "seerr.plex")
        #expect(row.status == .mismatch)
        #expect(row.expected == "host.docker.internal:32400")
        #expect(row.actual == "127.0.0.1:32400")

        try await auditor.fix(row, log: { _ in })

        let post = try #require(http.requests.withLock { $0 }.first { $0.httpMethod == "POST" })
        #expect(post.url?.absoluteString == "http://127.0.0.1:5055/api/v1/settings/plex")
        let body = try #require(post.httpBody)
        let sent = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(sent["ip"] as? String == "host.docker.internal")
        #expect(sent["port"] as? Int == 32400)
        #expect(sent["useSsl"] as? Bool == false)
        #expect(sent["name"] == nil)
        #expect(sent["machineId"] == nil)
        #expect(sent["libraries"] == nil)
        #expect(sent["externalUrl"] as? String == "")
    }

    @Test func teleseerrEnvKeyMismatchIsSecretSafeAndTheFixRewritesTheFile() async throws {
        let folder = try temporaryFolder("teleseerr-fix")
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeArrConfig(id: "radarr", to: folder)
        try writeSeerrSettings(to: folder)
        try write("""
        # TeleSeerr
        SEERR_URL=http://seerr:5055
        SEERR_API_KEY=stale-seerr-key
        TELESEERR_RADARR_URL=http://radarr:7878
        TELESEERR_RADARR_API_KEY=\(radarrKey)
        """, to: folder, path: "teleseerr.env")

        let http = routedHTTP(merge(
            arrRoutes(id: "radarr"),
            seerrRoutes(radarr: "[\(seerrServer(id: 1, name: "Radarr", hostname: "radarr", port: 7878, apiKey: radarrKey))]",
                        sonarr: "[]", plex: plexSettings())
        ))
        let runner = ScriptedRunner { _, _ in CommandResult(status: 0) }
        let auditor = ConnectionAuditor(configFolder: folder, stack: stack(["radarr", "seerr", "teleseerr"]),
                                        http: http, applier: applier(runner: runner))
        let checks = await auditor.audit()
        let row = try check(checks, "teleseerr.env.SEERR_API_KEY")
        #expect(row.status == .mismatch)
        #expect(row.fixable)
        #expect(row.expected == "the current key")
        #expect(row.actual == "differs")
        for other in checks {
            #expect(!other.expected.contains("stale-seerr-key"))
            #expect(!other.actual.contains("stale-seerr-key"))
        }

        try await auditor.fix(row, log: { _ in })

        let envURL = folder.appending(path: "teleseerr.env")
        let text = try String(contentsOf: envURL, encoding: .utf8)
        #expect(text.hasPrefix("# TeleSeerr\n"))
        #expect(text.contains("SEERR_API_KEY=\(seerrKey)"))
        #expect(text.contains("TELESEERR_RADARR_API_KEY=\(radarrKey)"))
        #expect(!text.contains("stale-seerr-key"))
        let mode = (try FileManager.default.attributesOfItem(atPath: envURL.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o600)
        #expect(runner.calls.withLock { $0 } == [
            "\(testDocker) compose -p mediastack -f \(folder.path)/compose.yml up -d --force-recreate teleseerr",
        ])
    }

    @Test func unreachableArrIsOneErrorRowAndDoesNotThrow() async throws {
        let folder = try temporaryFolder("unreachable")
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeArrConfig(id: "radarr", to: folder)

        let http = FakeHTTP { _ in throw URLError(.cannotConnectToHost) }
        let checks = await ConnectionAuditor(configFolder: folder, stack: stack(["radarr"]),
                                             http: http, applier: applier()).audit()
        #expect(checks.count == 1)
        let row = try #require(checks.first)
        #expect(row.id == "radarr.api")
        #expect(row.serviceID == "radarr")
        #expect(row.expected == "reachable")
        #expect(!row.fixable)
        guard case .error(let reason) = row.status else {
            Issue.record("expected .error, got \(row.status)")
            return
        }
        #expect(!reason.isEmpty)
        #expect(!reason.contains(radarrKey))
    }

    @Test func aMissingConfigXMLIsAnErrorRowWithoutAnyRequest() async throws {
        let folder = try temporaryFolder("no-key")
        defer { try? FileManager.default.removeItem(at: folder) }
        let http = FakeHTTP { _ in
            Issue.record("no request may be sent without an API key")
            return HTTPResponse(status: 500)
        }
        let checks = await ConnectionAuditor(configFolder: folder, stack: stack(["radarr"]),
                                             http: http, applier: applier()).audit()
        #expect(checks.count == 1)
        #expect(checks.first?.actual == "cannot read radarr/config.xml")
        #expect(checks.first?.status == .error("cannot read radarr/config.xml"))
        #expect(http.requests.withLock { $0 }.isEmpty)
    }
}

// MARK: - Telegram bots

private func enabling(_ config: StackConfig, _ ids: [String]) -> StackConfig {
    var copy = config
    for index in copy.containers.indices where ids.contains(copy.containers[index].id) { copy.containers[index].enabled = true }
    return copy
}

private let botToken = "123:bot-token"

@Suite struct TelegramBotConnectionsTests {
    private func seerrOnly(webhookEnabled: Bool) -> [String: HTTPResponse] {
        seerrRoutes(radarr: "[]", sonarr: "[]", plex: plexSettings(), webhookEnabled: webhookEnabled)
    }

    @Test func overseerrBotEnvIsAuditedSecretSafeAndTeleseerrIsNotWhenDisabled() async throws {
        let folder = try temporaryFolder("obot")
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeSeerrSettings(to: folder)
        try write("OVERSEERR_API_URL=http://seerr:5055\nOVERSEERR_API_KEY=old-key\nTELEGRAM_TOKEN=\nPASSWORD=\n",
                  to: folder, path: "overseerr-bot.env")
        let config = enabling(stack(["seerr", "teleseerr", "overseerr-bot"]), ["overseerr-bot"])
        var teleseerrOff = config
        teleseerrOff.containers[teleseerrOff.containers.firstIndex { $0.id == "teleseerr" }!].enabled = false
        let auditor = ConnectionAuditor(configFolder: folder, stack: teleseerrOff,
                                        http: routedHTTP(seerrOnly(webhookEnabled: false)), applier: applier())
        let checks = await auditor.audit()

        #expect(!checks.contains { $0.serviceID == "teleseerr" })
        let url = try check(checks, "overseerr-bot.env.OVERSEERR_API_URL")
        #expect(url.status == .mismatch && url.fixable && url.expected == "http://seerr:5055/api/v1")
        let key = try check(checks, "overseerr-bot.env.OVERSEERR_API_KEY")
        #expect(key.status == .mismatch && key.fixable && key.actual == "differs")
        let token = try check(checks, "overseerr-bot.token")
        #expect(token.status == .mismatch && !token.fixable && token.actual == "not set")
        #expect(try check(checks, "seerr.webhook").status == .ok)
        #expect(!checks.contains { $0.id == "telegram.conflict" })
        for row in checks { #expect(!row.actual.contains(seerrKey) && !row.expected.contains(seerrKey)) }
    }

    @Test func overseerrBotEnvFixWritesTheURLAndKeyAndRecreatesTheBot() async throws {
        let folder = try temporaryFolder("obot-fix")
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeSeerrSettings(to: folder)
        try write("OVERSEERR_API_URL=http://seerr:5055\nOVERSEERR_API_KEY=old-key\nTELEGRAM_TOKEN=\(botToken)\nPASSWORD=pw\n",
                  to: folder, path: "overseerr-bot.env")
        let compose = "\(testDocker) compose -p mediastack -f \(folder.path)/compose.yml"
        let runner = FakeRunner(["\(compose) up -d --force-recreate overseerr-bot": CommandResult(status: 0)])
        let auditor = ConnectionAuditor(configFolder: folder, stack: enabling(stack(["seerr", "overseerr-bot"]), ["overseerr-bot"]),
                                        http: routedHTTP(seerrOnly(webhookEnabled: false)), applier: applier(runner: runner))
        try await auditor.fix(try check(await auditor.audit(), "overseerr-bot.env.OVERSEERR_API_KEY")) { _ in }

        let env = try EnvFile.load(folder.appending(path: "overseerr-bot.env"))
        #expect(env["OVERSEERR_API_URL"] == "http://seerr:5055/api/v1")
        #expect(env["OVERSEERR_API_KEY"] == seerrKey)
        #expect(env["TELEGRAM_TOKEN"] == botToken && env["PASSWORD"] == "pw")
        #expect(runner.calls.withLock { $0 } == ["\(compose) up -d --force-recreate overseerr-bot"])
        #expect(await auditor.audit().allSatisfy { $0.status == .ok })
    }

    @Test func bothBotsEnabledIsAFailingConflictAndTheWebhookIsExpectedOnForTeleseerr() async throws {
        let folder = try temporaryFolder("conflict")
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeSeerrSettings(to: folder)
        // Both bots are configured with the same token.
        try write("TELEGRAM_BOT_TOKEN=\(botToken)\n", to: folder, path: "teleseerr.env")
        try write("TELEGRAM_TOKEN=\(botToken)\n", to: folder, path: "overseerr-bot.env")
        let auditor = ConnectionAuditor(configFolder: folder,
                                        stack: enabling(stack(["seerr", "teleseerr", "overseerr-bot"]), ["overseerr-bot"]),
                                        http: routedHTTP(seerrOnly(webhookEnabled: false)), applier: applier())
        let checks = await auditor.audit()
        let conflict = try check(checks, "telegram.conflict")
        #expect(conflict.status == .mismatch && !conflict.fixable)
        let webhook = try check(checks, "seerr.webhook")
        #expect(webhook.status == .mismatch && webhook.expected == "enabled" && webhook.fixable)
    }

    @Test func bothBotsWithDifferentTokensAreNotAConflict() async throws {
        let folder = try temporaryFolder("distinct")
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeSeerrSettings(to: folder)
        try write("TELEGRAM_BOT_TOKEN=\(botToken)\n", to: folder, path: "teleseerr.env")
        try write("TELEGRAM_TOKEN=other-token\n", to: folder, path: "overseerr-bot.env")
        let auditor = ConnectionAuditor(configFolder: folder,
                                        stack: enabling(stack(["seerr", "teleseerr", "overseerr-bot"]), ["overseerr-bot"]),
                                        http: routedHTTP(seerrOnly(webhookEnabled: true)), applier: applier())
        let checks = await auditor.audit()
        #expect(!checks.contains { $0.id == "telegram.conflict" })
    }

    @Test func webhookFixPostsTheWholeObjectWithOnlyEnabledChanged() async throws {
        let folder = try temporaryFolder("webhook-fix")
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeSeerrSettings(to: folder)
        let http = routedHTTP(merge(seerrOnly(webhookEnabled: true),
                                    ["POST http://127.0.0.1:5055/api/v1/settings/notifications/webhook": json("{}")]))
        let auditor = ConnectionAuditor(configFolder: folder, stack: stack(["seerr"]), http: http, applier: applier())
        try await auditor.fix(try check(await auditor.audit(), "seerr.webhook")) { _ in }
        let post = try #require(http.requests.withLock { $0 }.last)
        let data = try #require(post.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["enabled"] as? Bool == false)
        #expect(body["types"] as? Int == 4062)
        #expect((body["options"] as? [String: Any])?["webhookUrl"] as? String == "http://teleseerr:3000/webhook/x")
    }
}
