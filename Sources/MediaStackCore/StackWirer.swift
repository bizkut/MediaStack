import Foundation

/// Outcome of one wiring step.
public struct WireStep: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        case done
        case alreadyPresent
        case failed(String)
    }

    /// Stable id, e.g. `radarr.rootfolder./data/Medias/Movies`, `prowlarr.app.sonarr`, `recyclarr.sync`.
    public var id: String
    public var title: String
    public var outcome: Outcome

    public init(id: String, title: String, outcome: Outcome) {
        self.id = id
        self.title = title
        self.outcome = outcome
    }
}

public struct WireReport: Sendable, Equatable {
    public var steps: [WireStep]

    public var succeeded: Bool {
        steps.allSatisfy { if case .failed = $0.outcome { false } else { true } }
    }

    public func outcome(_ id: String) -> WireStep.Outcome? { steps.first { $0.id == id }?.outcome }
}

/// Connects the apps of a running fresh stack: the web login of each Servarr app, Arr root folders and Transmission, Prowlarr's FlareSolverr
/// proxy and Arr applications, then one Recyclarr sync. Idempotent: existing objects are reported as
/// already present and left alone; nothing is ever deleted or changed. Seerr, Tautulli, Maintainerr and
/// Plex need a Plex sign-in and are left to the user.
public struct StackWirer: Sendable {
    public typealias Sleeper = @Sendable (Duration) async throws -> Void

    public var http: any HTTPClient
    public var runner: any CommandRunner
    public var tools: StatusChecker.Tools
    public var configFolder: URL
    public var stack: StackConfig
    public var sleeper: Sleeper
    /// How long each app may take to answer `system/status`.
    public var waitTimeout: Duration
    public var pollInterval: Duration

    public init(http: any HTTPClient = URLSessionHTTPClient(timeout: .seconds(10)),
                runner: any CommandRunner = ProcessRunner(),
                tools: StatusChecker.Tools = .init(), configFolder: URL, stack: StackConfig,
                sleeper: @escaping Sleeper = { try await Task.sleep(for: $0) },
                waitTimeout: Duration = .seconds(300), pollInterval: Duration = .seconds(5)) {
        self.http = http
        self.runner = runner
        self.tools = tools
        self.configFolder = configFolder
        self.stack = stack
        self.sleeper = sleeper
        self.waitTimeout = waitTimeout
        self.pollInterval = pollInterval
    }

    static let arrOrder = ["radarr", "radarr4k", "sonarr", "sonarr4k"]

    public func wire(log: @escaping SettingsApplier.Log) async -> WireReport {
        var steps: [WireStep] = []
        func record(_ step: WireStep) {
            steps.append(step)
            switch step.outcome {
            case .done: log("\(step.title): done")
            case .alreadyPresent: log("\(step.title): already set up")
            case .failed(let reason): log("\(step.title): failed: \(reason)")
            }
        }

        let arrs = Self.arrOrder.compactMap(spec)
        var readyArrs: [ContainerSpec] = []
        for arr in arrs {
            guard let api = api(arr, version: "v3") else {
                record(WireStep(id: "\(arr.id).ready", title: "\(arr.name) API", outcome: .failed("no API key in \(arr.id)/config.xml")))
                continue
            }
            log("Waiting for \(arr.name)…")
            let ready = await waitUntilReady(api)
            record(WireStep(id: "\(arr.id).ready", title: "\(arr.name) API", outcome: ready.map { .failed($0) } ?? .done))
            guard ready == nil else { continue }
            readyArrs.append(arr)
            record(await setWebLogin(api, spec: arr))
            for folder in FreshStackSeeder.rootFolders[arr.id] ?? [] {
                record(await addRootFolder(api, arr: arr, path: "/data/Medias/\(folder)"))
            }
            if spec("transmission") != nil {
                record(await addTransmission(api, arr: arr))
            }
        }

        if let prowlarr = spec("prowlarr") {
            if let api = api(prowlarr, version: "v1") {
                log("Waiting for \(prowlarr.name)…")
                let ready = await waitUntilReady(api)
                record(WireStep(id: "prowlarr.ready", title: "Prowlarr API", outcome: ready.map { .failed($0) } ?? .done))
                if ready == nil {
                    record(await setWebLogin(api, spec: prowlarr))
                    if let flaresolverr = spec("flaresolverr") {
                        let (tagStep, tagID) = await ensureFlareSolverrTag(api)
                        record(tagStep)
                        record(await addFlareSolverrProxy(api, flaresolverr: flaresolverr, tagID: tagID))
                    }
                    for step in await addApplications(api, arrs: arrs) { record(step) }
                }
            } else {
                record(WireStep(id: "prowlarr.ready", title: "Prowlarr API", outcome: .failed("no API key in prowlarr/config.xml")))
            }
        }

        if spec("recyclarr") != nil {
            if readyArrs.isEmpty {
                record(WireStep(id: "recyclarr.sync", title: "Recyclarr sync", outcome: .failed("no Radarr or Sonarr answered")))
            } else {
                log("Running Recyclarr sync (TRaSH profiles)…")
                record(await recyclarrSync())
            }
        }
        return WireReport(steps: steps)
    }

    // MARK: Steps

    /// nil = ready; otherwise the last reason it was not.
    private func waitUntilReady(_ api: API) async -> String? {
        let attempts = max(1, Int((waitTimeout / pollInterval).rounded(.up)) + 1)
        var reason = "no answer"
        for attempt in 1...attempts {
            do {
                let response = try await http.send(request(api, "system/status"))
                if response.status == 200 { return nil }
                reason = "HTTP \(response.status)"
            } catch {
                reason = "unreachable"
            }
            guard attempt < attempts else { break }
            do { try await sleeper(pollInterval) } catch { return "cancelled" }
        }
        return "\(reason) after \(waitTimeout)"
    }

    /// Replaces the seeded "no authentication" (which serves the API key to anonymous visitors) with the
    /// stack's web login. An app that already has a login keeps it.
    private func setWebLogin(_ api: API, spec: ContainerSpec) async -> WireStep {
        let id = "\(spec.id).login"
        let title = "\(spec.name) web login"
        do {
            var host = try await getObject(api, "config/host")
            let method = (host["authenticationMethod"] as? String ?? "").lowercased()
            let username = host["username"] as? String ?? ""
            if method != "none" && !username.isEmpty {
                return WireStep(id: id, title: title, outcome: .alreadyPresent)
            }
            let env: EnvFile
            do { env = try EnvFile.load(configFolder.appending(path: WebLogin.envFile)) } catch {
                throw SettingsError("no \(WebLogin.envFile) in the config folder")
            }
            guard let user = env[WebLogin.userKey], !user.isEmpty,
                  let password = env[WebLogin.passwordKey], !password.isEmpty else {
                throw SettingsError("\(WebLogin.envFile) needs \(WebLogin.userKey) and \(WebLogin.passwordKey)")
            }
            guard let hostID = host["id"] else { throw SettingsError("config/host: no id") }
            host["authenticationMethod"] = "forms"
            host["authenticationRequired"] = "enabled"
            host["username"] = user
            host["password"] = password
            host["passwordConfirmation"] = password
            _ = try await send(api, "config/host/\(hostID)", method: "PUT", body: host)
            let saved = try await getObject(api, "config/host")
            guard (saved["authenticationMethod"] as? String)?.lowercased() == "forms" else {
                throw SettingsError("config/host still reports \(saved["authenticationMethod"] as? String ?? "no") authentication")
            }
            return WireStep(id: id, title: title, outcome: .done)
        } catch {
            return WireStep(id: id, title: title, outcome: .failed(String(describing: error)))
        }
    }

    private func addRootFolder(_ api: API, arr: ContainerSpec, path: String) async -> WireStep {
        let id = "\(arr.id).rootfolder.\(path)"
        let title = "\(arr.name) root folder \(path)"
        do {
            let existing = try await getArray(api, "rootfolder")
            if existing.contains(where: { Self.samePath($0["path"] as? String, path) }) {
                return WireStep(id: id, title: title, outcome: .alreadyPresent)
            }
            _ = try await send(api, "rootfolder", method: "POST", body: ["path": path])
            return WireStep(id: id, title: title, outcome: .done)
        } catch {
            return WireStep(id: id, title: title, outcome: .failed(String(describing: error)))
        }
    }

    private func addTransmission(_ api: API, arr: ContainerSpec) async -> WireStep {
        let id = "\(arr.id).downloadclient"
        let title = "\(arr.name) download client Transmission"
        do {
            if try await getArray(api, "downloadclient").contains(where: { $0["implementation"] as? String == "Transmission" }) {
                return WireStep(id: id, title: title, outcome: .alreadyPresent)
            }
            let env = try? EnvFile.load(configFolder.appending(path: TransmissionLogin.envFile))
            guard var client = try await getArray(api, "downloadclient/schema")
                .first(where: { $0["implementation"] as? String == "Transmission" }) else {
                throw SettingsError("no Transmission in downloadclient/schema")
            }
            client.removeValue(forKey: "presets")
            client["name"] = "Transmission"
            client["enable"] = true
            client["priority"] = 1
            client["removeCompletedDownloads"] = true
            client["removeFailedDownloads"] = true
            client["tags"] = [Int]()
            ConnectionAuditor.setField(&client, "host", "transmission")
            ConnectionAuditor.setField(&client, "port", containerPort("transmission") ?? 9091)
            ConnectionAuditor.setField(&client, "useSsl", false)
            ConnectionAuditor.setField(&client, "urlBase", "/transmission/")
            ConnectionAuditor.setField(&client, "username", env?["USER"] ?? "")
            ConnectionAuditor.setField(&client, "password", env?["PASS"] ?? "")
            for field in ["movieCategory", "tvCategory"] {
                ConnectionAuditor.setField(&client, field, FreshStackSeeder.category(arrID: arr.id))
            }
            _ = try await send(api, "downloadclient?forceSave=true", method: "POST", body: client)
            return WireStep(id: id, title: title, outcome: .done)
        } catch {
            return WireStep(id: id, title: title, outcome: .failed(String(describing: error)))
        }
    }

    private func ensureFlareSolverrTag(_ api: API) async -> (WireStep, Int?) {
        let id = "prowlarr.tag.flaresolverr"
        let title = "Prowlarr tag flaresolverr"
        do {
            if let tag = try await getArray(api, "tag").first(where: { $0["label"] as? String == "flaresolverr" }),
               let tagID = tag["id"] as? Int {
                return (WireStep(id: id, title: title, outcome: .alreadyPresent), tagID)
            }
            let created = try await send(api, "tag", method: "POST", body: ["label": "flaresolverr"])
            guard let tagID = (try? JSONSerialization.jsonObject(with: created) as? [String: Any])?["id"] as? Int else {
                throw SettingsError("tag: no id in response")
            }
            return (WireStep(id: id, title: title, outcome: .done), tagID)
        } catch {
            return (WireStep(id: id, title: title, outcome: .failed(String(describing: error))), nil)
        }
    }

    private func addFlareSolverrProxy(_ api: API, flaresolverr: ContainerSpec, tagID: Int?) async -> WireStep {
        let id = "prowlarr.indexerproxy.flaresolverr"
        let title = "Prowlarr FlareSolverr proxy"
        do {
            if try await getArray(api, "indexerProxy").contains(where: { $0["implementation"] as? String == "FlareSolverr" }) {
                return WireStep(id: id, title: title, outcome: .alreadyPresent)
            }
            guard let tagID else { throw SettingsError("the flaresolverr tag is missing") }
            guard var proxy = try await getArray(api, "indexerProxy/schema")
                .first(where: { $0["implementation"] as? String == "FlareSolverr" }) else {
                throw SettingsError("no FlareSolverr in indexerProxy/schema")
            }
            proxy.removeValue(forKey: "presets")
            proxy["name"] = "FlareSolverr"
            proxy["tags"] = [tagID]
            ConnectionAuditor.setField(&proxy, "host", "\(inNetworkURL(flaresolverr))/")
            _ = try await send(api, "indexerProxy?forceSave=true", method: "POST", body: proxy)
            return WireStep(id: id, title: title, outcome: .done)
        } catch {
            return WireStep(id: id, title: title, outcome: .failed(String(describing: error)))
        }
    }

    private func addApplications(_ api: API, arrs: [ContainerSpec]) async -> [WireStep] {
        let existing: [[String: Any]]
        let schema: [[String: Any]]
        do {
            existing = try await getArray(api, "applications")
            schema = try await getArray(api, "applications/schema")
        } catch {
            return arrs.map {
                WireStep(id: "prowlarr.app.\($0.id)", title: "Prowlarr app \($0.name)", outcome: .failed(String(describing: error)))
            }
        }
        var steps: [WireStep] = []
        for arr in arrs {
            let id = "prowlarr.app.\(arr.id)"
            let title = "Prowlarr app \(arr.name)"
            if existing.contains(where: { URL(string: ConnectionAuditor.field($0, "baseUrl") ?? "")?.host() == arr.id }) {
                steps.append(WireStep(id: id, title: title, outcome: .alreadyPresent))
                continue
            }
            do {
                guard let key = arrKey(arr.id) else { throw SettingsError("no API key in \(arr.id)/config.xml") }
                let implementation = arr.id.hasPrefix("radarr") ? "Radarr" : "Sonarr"
                guard var app = schema.first(where: { $0["implementation"] as? String == implementation }) else {
                    throw SettingsError("no \(implementation) in applications/schema")
                }
                app.removeValue(forKey: "presets")
                app["name"] = arr.name.replacingOccurrences(of: " ", with: "-")
                app["enable"] = true
                // Radarr 4K only receives indexers (set them interactive-only there by hand).
                app["syncLevel"] = arr.id == "radarr4k" ? "addOnly" : "fullSync"
                app["tags"] = [Int]()
                ConnectionAuditor.setField(&app, "prowlarrUrl", "http://prowlarr:\(containerPort("prowlarr") ?? 9696)")
                ConnectionAuditor.setField(&app, "baseUrl", inNetworkURL(arr))
                ConnectionAuditor.setField(&app, "apiKey", key)
                _ = try await send(api, "applications?forceSave=true", method: "POST", body: app)
                steps.append(WireStep(id: id, title: title, outcome: .done))
            } catch {
                steps.append(WireStep(id: id, title: title, outcome: .failed(String(describing: error))))
            }
        }
        return steps
    }

    private func recyclarrSync() async -> WireStep {
        let id = "recyclarr.sync"
        let title = "Recyclarr sync"
        do {
            let result = try await runner.run(tools.docker, ["exec", stack.containerName("recyclarr"), "recyclarr", "sync"],
                                              timeout: .seconds(900))
            guard result.status == 0 else {
                let message = [result.stderr, result.stdout]
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty }?.split(separator: "\n").last.map(String.init) ?? "exit status \(result.status)"
                return WireStep(id: id, title: title, outcome: .failed(message))
            }
            return WireStep(id: id, title: title, outcome: .done)
        } catch {
            return WireStep(id: id, title: title, outcome: .failed(String(describing: error)))
        }
    }

    // MARK: Stack facts

    private func spec(_ id: String) -> ContainerSpec? { stack.containers.first { $0.id == id && $0.enabled } }

    private func containerPort(_ id: String) -> Int? {
        stack.containers.first { $0.id == id }?.ports.first { $0.proto == "tcp" }?.container
    }

    private func inNetworkURL(_ spec: ContainerSpec) -> String { "http://\(spec.id):\(containerPort(spec.id) ?? 80)" }

    private func arrKey(_ id: String) -> String? {
        guard let xml = try? String(contentsOf: configFolder.appending(path: "\(id)/config.xml"), encoding: .utf8) else { return nil }
        return ServarrConfig.apiKey(fromXML: xml)
    }

    static func samePath(_ a: String?, _ b: String) -> Bool {
        guard let a else { return false }
        func trimmed(_ path: String) -> String { path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path }
        return trimmed(a) == trimmed(b)
    }

    // MARK: HTTP

    private struct API { var base: String; var key: String }

    private func api(_ spec: ContainerSpec, version: String) -> API? {
        guard let port = spec.webPort, let key = arrKey(spec.id) else { return nil }
        return API(base: "http://127.0.0.1:\(port)/api/\(version)", key: key)
    }

    private func request(_ api: API, _ path: String, method: String = "GET", body: [String: Any]? = nil) throws -> URLRequest {
        var request = URLRequest(url: URL(string: "\(api.base)/\(path)")!)
        request.httpMethod = method
        request.setValue(api.key, forHTTPHeaderField: "X-Api-Key")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func perform(_ api: API, _ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> Data {
        let response: HTTPResponse
        do { response = try await http.send(try request(api, path, method: method, body: body)) } catch {
            throw SettingsError("unreachable")
        }
        guard (200..<300).contains(response.status) else {
            // Servarr validation errors are JSON arrays of {propertyName, errorMessage}; never echo the body (it may hold keys).
            let messages = ((try? JSONSerialization.jsonObject(with: response.body)) as? [[String: Any]])?
                .compactMap { $0["errorMessage"] as? String } ?? []
            let detail = messages.isEmpty ? "" : ": " + messages.joined(separator: "; ")
            throw SettingsError("\(method) \(path.split(separator: "?")[0]): HTTP \(response.status)\(detail)")
        }
        return response.body
    }

    private func getObject(_ api: API, _ path: String) async throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: try await perform(api, path)) as? [String: Any] else {
            throw SettingsError("\(path): unexpected response")
        }
        return object
    }

    private func getArray(_ api: API, _ path: String) async throws -> [[String: Any]] {
        guard let array = try JSONSerialization.jsonObject(with: try await perform(api, path)) as? [[String: Any]] else {
            throw SettingsError("\(path): unexpected response")
        }
        return array
    }

    private func send(_ api: API, _ path: String, method: String, body: [String: Any]) async throws -> Data {
        try await perform(api, path, method: method, body: body)
    }
}
