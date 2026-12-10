import Foundation

public struct TunnelAdmin: Sendable {
    public var configFolder: URL
    public var stack: StackConfig
    public var runner: any CommandRunner
    public var tools: StatusChecker.Tools
    public var http: any HTTPClient

    public init(configFolder: URL, stack: StackConfig, runner: any CommandRunner = ProcessRunner(),
                tools: StatusChecker.Tools = .init(), http: any HTTPClient = URLSessionHTTPClient()) {
        self.configFolder = configFolder
        self.stack = stack
        self.runner = runner
        self.tools = tools
        self.http = http
    }

    public var hasAccountCert: Bool {
        FileManager.default.fileExists(atPath: configFolder.appendingPathComponent(TunnelConfig.adminFolder).appendingPathComponent("cert.pem").path)
    }

    private var adminPath: String { configFolder.appendingPathComponent(TunnelConfig.adminFolder).path }
    private var tunnelPath: String { configFolder.appendingPathComponent(TunnelConfig.folder).path }
    private var image: String {
        stack.containers.first(where: { $0.id == "cloudflared" })?.image ?? "docker.io/cloudflare/cloudflared:latest"
    }

    private func baseDockerArgs() -> [String] {
        ["run", "--rm",
         "-v", "\(adminPath):/cf/.cloudflared",
         "-v", "\(tunnelPath):/etc/cloudflared",
         "-e", "HOME=/cf",
         "--user", "\(stack.puid):\(stack.pgid)",
         image]
    }

    private func extractURL(_ line: String) -> URL? {
        guard let range = line.range(of: "https://") else { return nil }
        let rest = line[range.lowerBound...]
        // take until whitespace
        let urlStr = rest.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
        // trim trailing punctuation
        let cleaned = urlStr.trimmingCharacters(in: CharacterSet(charactersIn: ".,)"))
        return URL(string: cleaned)
    }

    public func login(openURL: @escaping @Sendable (URL) -> Void, log: @escaping SettingsApplier.Log) async throws {
        let args = baseDockerArgs() + ["tunnel", "login"]
        let result = try await runner.run(tools.docker, args, timeout: .seconds(300), options: .init(), onLine: { line in
            log(line)
            if let url = extractURL(line) { openURL(url) }
        })
        guard result.status == 0 else {
            let msg = [result.stderr, result.stdout].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? "exit \(result.status)"
            throw SettingsError(msg)
        }
        guard hasAccountCert else { throw SettingsError("cloudflared login did not produce cert.pem") }
    }

    public func createDNSRoute(hostname: String, tunnelID: String) async throws {
        let args = baseDockerArgs() + ["tunnel", "route", "dns", tunnelID, hostname]
        let result = try await runner.run(tools.docker, args, timeout: .seconds(120))
        guard result.status == 0 else {
            let msg = [result.stderr, result.stdout].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? "exit \(result.status)"
            throw SettingsError(msg)
        }
    }

    // MARK: cert parsing

    private struct CertToken: Decodable {
        let zoneID: String
        let accountID: String
        let apiToken: String
    }

    private func readCertToken() throws -> CertToken {
        let url = configFolder.appendingPathComponent(TunnelConfig.adminFolder).appendingPathComponent("cert.pem")
        let text = try String(contentsOf: url, encoding: .utf8)
        guard let startRange = text.range(of: "-----BEGIN ARGO TUNNEL TOKEN-----"),
              let endRange = text.range(of: "-----END ARGO TUNNEL TOKEN-----") else {
            throw SettingsError("cert.pem missing ARGO TUNNEL TOKEN")
        }
        let between = text[startRange.upperBound..<endRange.lowerBound]
        // cloudflared wraps the base64 over several lines.
        guard let data = Data(base64Encoded: String(between), options: .ignoreUnknownCharacters) else {
            throw SettingsError("invalid token block")
        }
        return try JSONDecoder().decode(CertToken.self, from: data)
    }

    /// The target of `hostname`'s CNAME record in the zone, read through the Cloudflare API (public DNS cannot
    /// show it: proxied records are flattened to Cloudflare's addresses). nil when there is no CNAME.
    public func dnsRouteTarget(hostname: String) async throws -> String? {
        let token = try readCertToken()
        var components = URLComponents(string: "https://api.cloudflare.com/client/v4/zones/\(token.zoneID)/dns_records")!
        components.queryItems = [URLQueryItem(name: "name", value: hostname), URLQueryItem(name: "type", value: "CNAME")]
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(token.apiToken)", forHTTPHeaderField: "Authorization")
        let response = try await http.send(request)
        guard response.status == 200,
              let result = (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any])?["result"] as? [[String: Any]] else {
            throw SettingsError("DNS lookup failed (HTTP \(response.status))")
        }
        return (result.first?["content"] as? String).map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }
    }

    /// The route really belongs to this tunnel: the zone's CNAME (read through the Cloudflare API) targets
    /// `<tunnelID>.cfargotunnel.com`, and the name resolves in public DNS.
    public func verifyDNSRoute(hostname: String, tunnelID: String, validator: SettingsValidator) async throws {
        let expected = "\(tunnelID).cfargotunnel.com"
        guard let target = try await dnsRouteTarget(hostname: hostname) else {
            throw SettingsError("\(hostname) has no CNAME record in the zone")
        }
        guard target == expected else { throw SettingsError("\(hostname) points to \(target), not this tunnel") }
        try await validator.tunnelDNS(hostname: hostname, tunnelID: tunnelID)
    }

    public func deleteDNSRoute(hostname: String, tunnelID: String) async throws {
        let token = try readCertToken()
        // GET records
        var comps = URLComponents(string: "https://api.cloudflare.com/client/v4/zones/\(token.zoneID)/dns_records")!
        comps.queryItems = [URLQueryItem(name: "name", value: hostname)]
        let getUrl = comps.url!
        var getReq = URLRequest(url: getUrl)
        getReq.setValue("Bearer \(token.apiToken)", forHTTPHeaderField: "Authorization")
        let getResp = try await http.send(getReq)
        guard getResp.status == 200 else { throw SettingsError("dns lookup failed") }
        guard let obj = try? JSONSerialization.jsonObject(with: getResp.body) as? [String: Any],
              let result = obj["result"] as? [[String: Any]] else {
            throw SettingsError("invalid dns response")
        }
        let expectedContent = "\(tunnelID).cfargotunnel.com"
        var targetID: String?
        for rec in result {
            let type = rec["type"] as? String
            let name = rec["name"] as? String
            let content = rec["content"] as? String
            let id = rec["id"] as? String
            if type == "CNAME", name == hostname {
                let normalized = (content ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "."))
                if normalized == expectedContent {
                    targetID = id
                } else {
                    // content differs -> refuse
                    throw SettingsError("dns record content mismatch")
                }
            }
        }
        guard let id = targetID else { throw SettingsError("no matching dns record") }
        // DELETE
        let delURL = URL(string: "https://api.cloudflare.com/client/v4/zones/\(token.zoneID)/dns_records/\(id)")!
        var delReq = URLRequest(url: delURL)
        delReq.httpMethod = "DELETE"
        delReq.setValue("Bearer \(token.apiToken)", forHTTPHeaderField: "Authorization")
        let delResp = try await http.send(delReq)
        guard delResp.status == 200 else { throw SettingsError("dns delete failed") }
    }
}
