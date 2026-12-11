import Foundation

public enum ConnectionStatus: Sendable, Equatable { case ok, mismatch, error(String) }

/// One setting that makes a service point at another. `expected`/`actual` are display-safe (never a secret).
public struct ConnectionCheck: Sendable, Equatable, Identifiable {
    public var id: String
    public var serviceID: String
    public var title: String
    public var expected: String
    public var actual: String
    public var status: ConnectionStatus
    public var fixable: Bool

    public init(id: String, serviceID: String, title: String, expected: String, actual: String,
                status: ConnectionStatus, fixable: Bool) {
        self.id = id
        self.serviceID = serviceID
        self.title = title
        self.expected = expected
        self.actual = actual
        self.status = status
        self.fixable = fixable
    }
}

/// Audits how the stack's services point at each other (in-network names, ports, API keys) and repairs mismatches.
/// Expected values derive from `mediastack.json`: service ids are the in-network host names, container ports the ports.
public struct ConnectionAuditor: Sendable {
    public var configFolder: URL
    public var stack: StackConfig
    public var http: any HTTPClient
    public var applier: SettingsApplier

    public init(configFolder: URL, stack: StackConfig, http: any HTTPClient = URLSessionHTTPClient(),
                applier: SettingsApplier) {
        self.configFolder = configFolder
        self.stack = stack
        self.http = http
        self.applier = applier
    }

    // MARK: Audit

    public func audit() async -> [ConnectionCheck] {
        var checks: [ConnectionCheck] = []
        for arr in arrs { checks += await auditArr(arr) }
        if let prowlarr = spec("prowlarr") { checks += await auditProwlarr(prowlarr) }
        if spec("seerr") != nil { checks += await auditSeerr() }
        if case .conflict(let bots) = stack.telegramBot(configFolder: configFolder) {
            checks.append(check("telegram.conflict", "telegram", "Telegram bot", expected: "different bot tokens",
                                actual: bots.map(\.displayName).joined(separator: " and ") + " share one token",
                                ok: false, fixable: false))
        }
        if spec("teleseerr") != nil { checks += auditEnv(Self.teleseerrEnv()) }
        if spec(TelegramBot.overseerrBot.rawValue) != nil { checks += auditOverseerrBot() }
        if spec("unpackerr") != nil { checks += auditEnv(Self.unpackerrEnv()) }
        return checks
    }

    private func auditArr(_ arr: ContainerSpec) async -> [ConnectionCheck] {
        guard let api = arrAPI(arr) else { return [unreachable(arr, "cannot read \(arr.id)/config.xml")] }
        var checks: [ConnectionCheck] = []
        do {
            for client in try await getArray(api, "downloadclient") where client["implementation"] as? String == "Transmission" {
                let actual = "\(Self.field(client, "host") ?? ""):\(Self.intField(client, "port") ?? 0)"
                checks.append(check("\(arr.id).downloadclient.\(client["id"] ?? 0)", arr.id,
                                    "\(arr.name) → Transmission (\(client["name"] ?? ""))", expected: transmissionHost, actual: actual))
            }
            // Only Torznab indexers that point into the stack; external ones (e.g. a Usenet indexer) are not ours.
            let indexerPrefix = spec("prowlarr") != nil ? "http://prowlarr:\(containerPort("prowlarr") ?? 9696)/"
                : "http://jackett:\(containerPort("jackett") ?? 9117)/"
            for indexer in try await getArray(api, "indexer") where indexer["implementation"] as? String == "Torznab" {
                let base = Self.field(indexer, "baseUrl") ?? ""
                guard Self.pointsIntoStack(base, stackHosts: ["prowlarr", "jackett", "127.0.0.1", "localhost"]) else { continue }
                checks.append(check("\(arr.id).indexer.\(indexer["id"] ?? 0)", arr.id, "\(arr.name) indexer \(indexer["name"] ?? "")",
                                    expected: indexerPrefix + "…", actual: base, ok: base.hasPrefix(indexerPrefix),
                                    fixable: false))   // Prowlarr's application sync owns these
            }
            for notification in try await getArray(api, "notification") where notification["implementation"] as? String == "PlexServer" {
                let actual = "\(Self.field(notification, "host") ?? ""):\(Self.intField(notification, "port") ?? 0)"
                checks.append(check("\(arr.id).notification.\(notification["id"] ?? 0)", arr.id,
                                    "\(arr.name) → Plex (\(notification["name"] ?? ""))", expected: Self.plexHost, actual: actual))
            }
        } catch {
            checks.append(unreachable(arr, "\(error)"))
        }
        return checks
    }

    private func auditProwlarr(_ prowlarr: ContainerSpec) async -> [ConnectionCheck] {
        guard let api = servarrAPI(prowlarr, version: "v1") else { return [unreachable(prowlarr, "cannot read prowlarr/config.xml")] }
        var checks: [ConnectionCheck] = []
        do {
            let applications = try await getArray(api, "applications")
            let prowlarrURL = "http://prowlarr:\(containerPort("prowlarr") ?? 9696)"
            for arr in arrs {
                let expectedBase = inNetworkURL(arr)
                let matching = applications.filter { URL(string: Self.field($0, "baseUrl") ?? "")?.host() == arr.id }
                guard matching.count == 1, let app = matching.first else {
                    checks.append(check("prowlarr.app.\(arr.id)", "prowlarr", "Prowlarr → \(arr.name)",
                                        expected: "one application for \(expectedBase)", actual: "\(matching.count) found",
                                        ok: false, fixable: false))
                    continue
                }
                let base = Self.field(app, "baseUrl") ?? ""
                let url = Self.field(app, "prowlarrUrl") ?? ""
                let storedKey = Self.field(app, "apiKey")
                let keyMasked = storedKey?.allSatisfy { $0 == "*" } == true
                let keyMatches = Self.secretMatches(storedKey, arrKey(arr.id))
                let ok = base == expectedBase && url == prowlarrURL && keyMatches
                // Prowlarr hides stored keys: say so rather than claim a match it could not check.
                let keyText = keyMasked ? "API key hidden by Prowlarr (not compared)" : (keyMatches ? "key matches" : "API key differs from \(arr.name)'s")
                checks.append(check("prowlarr.app.\(arr.id)", "prowlarr", "Prowlarr → \(arr.name)",
                                    expected: "\(expectedBase), Prowlarr at \(prowlarrURL), \(arr.name)'s API key",
                                    actual: "\(base), \(url), \(keyText)",
                                    ok: ok))
            }
            if let flaresolverr = spec("flaresolverr") {
                let expected = "\(inNetworkURL(flaresolverr))/"
                let proxies = try await getArray(api, "indexerProxy").filter { $0["implementation"] as? String == "FlareSolverr" }
                let actual = proxies.map { Self.field($0, "host") ?? "" }
                checks.append(check("prowlarr.flaresolverr", "prowlarr", "Prowlarr → FlareSolverr proxy", expected: expected,
                                    actual: actual.isEmpty ? "missing" : actual.joined(separator: ", "),
                                    ok: actual.contains(expected), fixable: !proxies.isEmpty))
            }
        } catch {
            checks.append(unreachable(prowlarr, "\(error)"))
        }
        return checks
    }

    private func auditSeerr() async -> [ConnectionCheck] {
        guard let api = seerrAPI() else { return [unreachableSeerr("cannot read seerr/settings.json")] }
        var checks: [ConnectionCheck] = []
        do {
            for kind in ["radarr", "sonarr"] {
                for server in try await getArray(api, "settings/\(kind)") {
                    let port = server["port"] as? Int ?? 0
                    let hostname = server["hostname"] as? String ?? ""
                    guard let target = arrs.first(where: { containerPort($0.id) == port }) else {
                        checks.append(check("seerr.\(kind).\(server["id"] ?? 0)", "seerr", "Seerr → \(server["name"] ?? kind)",
                                            expected: "a stack \(kind) port", actual: "\(hostname):\(port)", ok: false, fixable: false))
                        continue
                    }
                    let keyMatches = Self.secretMatches(server["apiKey"] as? String, arrKey(target.id))
                    let ok = hostname == target.id && keyMatches
                    checks.append(check("seerr.\(kind).\(server["id"] ?? 0)", "seerr", "Seerr → \(server["name"] ?? target.name)",
                                        expected: "\(target.id):\(port), \(target.name)'s API key",
                                        actual: "\(hostname):\(port)\(keyMatches ? "" : ", API key differs from \(target.name)'s")",
                                        ok: ok))
                }
            }
            let plex = try await getObject(api, "settings/plex")
            let actual = "\(plex["ip"] as? String ?? ""):\(plex["port"] as? Int ?? 0)"
            checks.append(check("seerr.plex", "seerr", "Seerr → Plex", expected: Self.plexHost, actual: actual))
            // Seerr posts request events to Teleseerr only; with any other bot the webhook has no receiver.
            let webhook = try await getObject(api, "settings/notifications/webhook")
            let expected = spec("teleseerr") != nil
            checks.append(check("seerr.webhook", "seerr", "Seerr → Teleseerr webhook",
                                expected: expected ? "enabled" : "disabled",
                                actual: (webhook["enabled"] as? Bool ?? false) ? "enabled" : "disabled"))
        } catch {
            checks.append(unreachableSeerr("\(error)"))
        }
        return checks
    }

    /// Expected key/value pairs of a stack env file; secrets are compared, never shown.
    struct EnvExpectation {
        var serviceID: String
        var fileName: String
        var name: String
        /// (key, expected value, secret?) built from the stack.
        var entries: (ConnectionAuditor) -> [(key: String, value: String?, secret: Bool)]
    }

    static func teleseerrEnv() -> EnvExpectation {
        EnvExpectation(serviceID: "teleseerr", fileName: TeleseerrSettings.fileName, name: "Teleseerr") { auditor in
            var entries: [(String, String?, Bool)] = []
            if let seerr = auditor.spec("seerr") {
                entries.append(("SEERR_URL", auditor.inNetworkURL(seerr), false))
                entries.append(("SEERR_API_KEY", auditor.seerrKey(), true))
            }
            for (prefix, id) in [("RADARR", "radarr"), ("RADARR_4K", "radarr4k"), ("SONARR", "sonarr"), ("SONARR_4K", "sonarr4k")] {
                guard let arr = auditor.spec(id) else { continue }
                entries.append(("TELESEERR_\(prefix)_URL", auditor.inNetworkURL(arr), false))
                entries.append(("TELESEERR_\(prefix)_API_KEY", auditor.arrKey(id), true))
            }
            if let maintainerr = auditor.spec("maintainerr") {
                entries.append(("TELESEERR_MAINTAINERR_URL", auditor.inNetworkURL(maintainerr), false))
            }
            return entries
        }
    }

    static func unpackerrEnv() -> EnvExpectation {
        EnvExpectation(serviceID: "unpackerr", fileName: "unpackerr.env", name: "Unpackerr") { auditor in
            var entries: [(String, String?, Bool)] = []
            for (kind, ids) in [("RADARR", ["radarr", "radarr4k"]), ("SONARR", ["sonarr", "sonarr4k"])] {
                for (index, id) in ids.filter({ auditor.spec($0) != nil }).enumerated() {
                    entries.append(("UN_\(kind)_\(index)_URL", auditor.inNetworkURL(auditor.spec(id)!), false))
                    entries.append(("UN_\(kind)_\(index)_API_KEY", auditor.arrKey(id), true))
                    entries.append(("UN_\(kind)_\(index)_PATHS_0", "/data/Downloads/completed", false))
                }
            }
            return entries
        }
    }

    static func overseerrBotEnv() -> EnvExpectation {
        EnvExpectation(serviceID: TelegramBot.overseerrBot.rawValue, fileName: OverseerrBotSettings.fileName,
                       name: "Overseerr bot") { auditor in
            [(OverseerrBotSettings.Key.apiURL.rawValue,
              auditor.spec("seerr").map { "\(auditor.inNetworkURL($0))/api/v1" } ?? OverseerrBotSettings.seerrAPIURL, false),
             (OverseerrBotSettings.Key.apiKey.rawValue, auditor.seerrKey(), true)]
        }
    }

    private func auditOverseerrBot() -> [ConnectionCheck] {
        let expectation = Self.overseerrBotEnv()
        var checks = auditEnv(expectation)
        if let env = try? EnvFile.load(configFolder.appending(path: expectation.fileName)) {
            let key = OverseerrBotSettings.Key.telegramToken.rawValue
            let set = !(env[key] ?? "").isEmpty
            checks.append(check("\(expectation.serviceID).token", expectation.serviceID, "\(expectation.name) \(key)",
                                expected: "set", actual: set ? "set" : "not set", ok: set, fixable: false))
        }
        return checks
    }

    private func auditEnv(_ expectation: EnvExpectation) -> [ConnectionCheck] {
        let url = configFolder.appending(path: expectation.fileName)
        guard let env = try? EnvFile.load(url) else {
            return [check("\(expectation.serviceID).env", expectation.serviceID, "\(expectation.name) settings",
                          expected: expectation.fileName, actual: "missing", ok: false, fixable: false)]
        }
        return expectation.entries(self).map { entry in
            let actual = env[entry.key]
            let ok = entry.value != nil && actual == entry.value
            let shown = entry.secret ? (ok ? "matches" : (actual?.isEmpty ?? true ? "not set" : "differs")) : (actual ?? "not set")
            return check("\(expectation.serviceID).env.\(entry.key)", expectation.serviceID, "\(expectation.name) \(entry.key)",
                         expected: entry.secret ? "the current key" : (entry.value ?? "?"), actual: shown,
                         ok: ok, fixable: entry.value != nil)
        }
    }

    // MARK: Fix

    public func fix(_ check: ConnectionCheck, log: SettingsApplier.Log) async throws {
        guard check.fixable else { throw SettingsError("\(check.title) cannot be fixed automatically") }
        let parts = check.id.split(separator: ".").map(String.init)
        switch (parts.first, parts.count > 1 ? parts[1] : nil) {
        case (let id?, "downloadclient"), (let id?, "notification"):
            guard let arr = spec(id), let api = arrAPI(arr), parts.count == 3 else { break }
            let resource = parts[1]
            var object = try await getObject(api, "\(resource)/\(parts[2])")
            if resource == "downloadclient" {
                Self.setField(&object, "host", "transmission")
                Self.setField(&object, "port", containerPort("transmission") ?? 9091)
            } else {
                Self.setField(&object, "host", "host.docker.internal")
                Self.setField(&object, "port", 32400)
            }
            try await send(api, "\(resource)/\(parts[2])?forceSave=true", method: "PUT", body: object)
            log("\(check.title): updated")
            return
        case ("prowlarr", "app"):
            guard let prowlarr = spec("prowlarr"), let api = servarrAPI(prowlarr, version: "v1"),
                  let arr = spec(parts[2]), let key = arrKey(arr.id) else { break }
            guard var app = try await getArray(api, "applications")
                .first(where: { URL(string: Self.field($0, "baseUrl") ?? "")?.host() == arr.id }),
                  let appID = app["id"] else { break }
            Self.setField(&app, "baseUrl", inNetworkURL(arr))
            Self.setField(&app, "prowlarrUrl", "http://prowlarr:\(containerPort("prowlarr") ?? 9696)")
            Self.setField(&app, "apiKey", key)
            try await send(api, "applications/\(appID)?forceSave=true", method: "PUT", body: app)
            log("\(check.title): updated")
            return
        case ("prowlarr", "flaresolverr"):
            guard let prowlarr = spec("prowlarr"), let api = servarrAPI(prowlarr, version: "v1"),
                  let flaresolverr = spec("flaresolverr"),
                  var proxy = try await getArray(api, "indexerProxy").first(where: { $0["implementation"] as? String == "FlareSolverr" }),
                  let proxyID = proxy["id"] else { break }
            Self.setField(&proxy, "host", "\(inNetworkURL(flaresolverr))/")
            try await send(api, "indexerProxy/\(proxyID)?forceSave=true", method: "PUT", body: proxy)
            log("\(check.title): updated")
            return
        case ("seerr", "radarr"), ("seerr", "sonarr"):
            guard let api = seerrAPI(), parts.count == 3 else { break }
            let kind = parts[1]
            guard var server = try await getArray(api, "settings/\(kind)").first(where: { "\($0["id"] ?? "")" == parts[2] }),
                  let target = arrs.first(where: { containerPort($0.id) == server["port"] as? Int }),
                  let key = arrKey(target.id) else { break }
            server["hostname"] = target.id
            server["apiKey"] = key
            server.removeValue(forKey: "id")   // read-only in Seerr's API
            try await send(api, "settings/\(kind)/\(parts[2])", method: "PUT", body: server)
            log("\(check.title): updated")
            return
        case ("seerr", "plex"):
            guard let api = seerrAPI() else { break }
            var plex = try await getObject(api, "settings/plex")
            // Seerr keeps name, machine id and libraries; they are read-only in its API and must not be sent.
            for readOnly in ["name", "machineId", "libraries"] { plex.removeValue(forKey: readOnly) }
            plex["ip"] = "host.docker.internal"
            plex["port"] = 32400
            plex["useSsl"] = false
            try await send(api, "settings/plex", method: "POST", body: plex)
            log("\(check.title): updated")
            return
        case ("seerr", "webhook"):
            guard let api = seerrAPI() else { break }
            var webhook = try await getObject(api, "settings/notifications/webhook")
            webhook["enabled"] = spec("teleseerr") != nil
            try await send(api, "settings/notifications/webhook", method: "POST", body: webhook)
            log("\(check.title): updated")
            return
        case (let id?, "env"):
            guard let expectation = [Self.teleseerrEnv(), Self.unpackerrEnv(), Self.overseerrBotEnv()].first(where: { $0.serviceID == id }),
                  let service = stack.serviceDefinitions(configFolder: configFolder).first(where: { $0.id == id }) else { break }
            let url = configFolder.appending(path: expectation.fileName)
            var env = try EnvFile.load(url)
            for entry in expectation.entries(self) where entry.value != nil && env[entry.key] != entry.value {
                env[entry.key] = entry.value
            }
            try await applier.apply(Data(env.text.utf8), to: url, service: service, mode: .recreate, log: log)
            return
        default:
            break
        }
        throw SettingsError("\(check.title): no fix available")
    }

    // MARK: Stack facts

    static let plexHost = "host.docker.internal:32400"

    var arrs: [ContainerSpec] { stack.containers.filter { $0.enabled && $0.group == .arr } }

    func spec(_ id: String) -> ContainerSpec? { stack.containers.first { $0.id == id && $0.enabled } }

    /// Container port of the service's first TCP mapping (the port other containers use).
    func containerPort(_ id: String) -> Int? {
        stack.containers.first { $0.id == id }?.ports.first { $0.proto == "tcp" }?.container
    }

    func inNetworkURL(_ spec: ContainerSpec) -> String {
        "http://\(spec.id):\(containerPort(spec.id) ?? 80)"
    }

    private var transmissionHost: String { "transmission:\(containerPort("transmission") ?? 9091)" }

    func arrKey(_ id: String) -> String? {
        guard let xml = try? String(contentsOf: configFolder.appending(path: "\(id)/config.xml"), encoding: .utf8) else { return nil }
        return ServarrConfig.apiKey(fromXML: xml)
    }

    func seerrKey() -> String? {
        guard let data = try? Data(contentsOf: configFolder.appending(path: "seerr/settings.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (object["main"] as? [String: Any])?["apiKey"] as? String
    }

    // MARK: HTTP

    struct API { var base: String; var key: String }

    private func arrAPI(_ arr: ContainerSpec) -> API? { servarrAPI(arr, version: "v3") }

    private func servarrAPI(_ spec: ContainerSpec, version: String) -> API? {
        guard let port = spec.webPort, let key = arrKey(spec.id) else { return nil }
        return API(base: "http://127.0.0.1:\(port)/api/\(version)", key: key)
    }

    private func seerrAPI() -> API? {
        guard let port = spec("seerr")?.webPort, let key = seerrKey() else { return nil }
        return API(base: "http://127.0.0.1:\(port)/api/v1", key: key)
    }

    private func request(_ api: API, _ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> Data {
        var request = URLRequest(url: URL(string: "\(api.base)/\(path)")!)
        request.httpMethod = method
        request.setValue(api.key, forHTTPHeaderField: "X-Api-Key")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let response: HTTPResponse
        do { response = try await http.send(request) } catch { throw SettingsError("unreachable") }
        guard (200..<300).contains(response.status) else {
            throw SettingsError("\(method) \(path.split(separator: "?")[0]): HTTP \(response.status)")
        }
        return response.body
    }

    private func getArray(_ api: API, _ path: String) async throws -> [[String: Any]] {
        guard let array = try JSONSerialization.jsonObject(with: try await request(api, path)) as? [[String: Any]] else {
            throw SettingsError("\(path): unexpected response")
        }
        return array
    }

    private func getObject(_ api: API, _ path: String) async throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: try await request(api, path)) as? [String: Any] else {
            throw SettingsError("\(path): unexpected response")
        }
        return object
    }

    private func send(_ api: API, _ path: String, method: String, body: [String: Any]) async throws {
        _ = try await request(api, path, method: method, body: body)
    }

    // MARK: Servarr `fields`

    static func field(_ object: [String: Any], _ name: String) -> String? {
        (object["fields"] as? [[String: Any]])?.first { $0["name"] as? String == name }?["value"] as? String
    }

    static func intField(_ object: [String: Any], _ name: String) -> Int? {
        (object["fields"] as? [[String: Any]])?.first { $0["name"] as? String == name }?["value"] as? Int
    }

    static func setField(_ object: inout [String: Any], _ name: String, _ value: Any) {
        guard var fields = object["fields"] as? [[String: Any]],
              let index = fields.firstIndex(where: { $0["name"] as? String == name }) else { return }
        fields[index]["value"] = value
        object["fields"] = fields
    }

    /// Servarr may mask secrets in responses; a masked value cannot be compared, so it is not reported as a mismatch.
    static func secretMatches(_ actual: String?, _ expected: String?) -> Bool {
        guard let actual, let expected else { return false }
        return actual == expected || actual.allSatisfy { $0 == "*" }
    }

    static func pointsIntoStack(_ url: String, stackHosts: Set<String>) -> Bool {
        guard let host = URL(string: url)?.host() else { return false }
        return stackHosts.contains(host)
    }

    // MARK: Rows

    private func check(_ id: String, _ serviceID: String, _ title: String, expected: String, actual: String,
                       ok: Bool? = nil, fixable: Bool = true) -> ConnectionCheck {
        let passed = ok ?? (expected == actual)
        return ConnectionCheck(id: id, serviceID: serviceID, title: title, expected: expected, actual: actual,
                               status: passed ? .ok : .mismatch, fixable: !passed && fixable)
    }

    private func unreachable(_ spec: ContainerSpec, _ reason: String) -> ConnectionCheck {
        ConnectionCheck(id: "\(spec.id).api", serviceID: spec.id, title: spec.name, expected: "reachable", actual: reason,
                        status: .error(reason), fixable: false)
    }

    private func unreachableSeerr(_ reason: String) -> ConnectionCheck {
        ConnectionCheck(id: "seerr.api", serviceID: "seerr", title: "Seerr", expected: "reachable", actual: reason,
                        status: .error(reason), fixable: false)
    }
}
