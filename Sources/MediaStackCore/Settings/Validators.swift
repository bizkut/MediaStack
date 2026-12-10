import Foundation

public struct ValidationError: Error, Equatable, CustomStringConvertible {
    public var description: String
    public init(_ description: String) { self.description = description }
}

/// Checks a setting against the real service before it is saved. Messages never contain the secret.
public struct SettingsValidator: Sendable {
    public var http: any HTTPClient
    public var isPortFree: @Sendable (Int) -> Bool

    public init(http: any HTTPClient = URLSessionHTTPClient(),
                isPortFree: @escaping @Sendable (Int) -> Bool = { !PortProbe.isListening(port: $0) }) {
        self.http = http
        self.isPortFree = isPortFree
    }

    /// Telegram `getMe`; returns the bot username.
    public func telegramBot(token: String) async throws -> String {
        guard !token.isEmpty, let url = URL(string: "https://api.telegram.org/bot\(token)/getMe") else {
            throw ValidationError("The bot token is empty or malformed")
        }
        let response = try await send(URLRequest(url: url), service: "Telegram")
        guard response.status == 200,
              let object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
              object["ok"] as? Bool == true,
              let username = (object["result"] as? [String: Any])?["username"] as? String else {
            throw ValidationError("Telegram rejected the bot token (HTTP \(response.status))")
        }
        return username
    }

    /// GET <host>/api/v1/settings/main with the key; 200 = valid admin key.
    public func seerrAPIKey(_ key: String, seerrHostURL: URL) async throws {
        var request = URLRequest(url: seerrHostURL.appending(path: "api/v1/settings/main"))
        request.setValue(key, forHTTPHeaderField: "X-Api-Key")
        let response = try await send(request, service: "Seerr")
        guard response.status == 200 else { throw ValidationError("Seerr rejected the API key (HTTP \(response.status))") }
    }

    /// GET <host>/api/v3/system/status with the key; returns the version.
    public func servarrAPIKey(_ key: String, hostURL: URL) async throws -> String {
        var request = URLRequest(url: hostURL.appending(path: "api/v3/system/status"))
        request.setValue(key, forHTTPHeaderField: "X-Api-Key")
        let response = try await send(request, service: hostURL.host() ?? "the service")
        guard response.status == 200 else {
            throw ValidationError("\(hostURL.host() ?? "The service") rejected the API key (HTTP \(response.status))")
        }
        return (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any])?["version"] as? String ?? "?"
    }

    /// What public DNS shows for a tunnel hostname.
    public enum PublicDNSAnswer: Sendable, Equatable {
        /// A CNAME to `<tunnelID>.cfargotunnel.com` (DNS-only record).
        case tunnelCNAME
        /// Cloudflare's flattened A/AAAA addresses (proxied record): public DNS cannot show the target, so
        /// `TunnelAdmin.verifyDNSRoute` must confirm it through the Cloudflare API.
        case proxiedAddresses
    }

    /// DNS over HTTPS: `hostname` resolves publicly, and a visible CNAME points to `<tunnelID>.cfargotunnel.com`.
    /// This alone does not prove a proxied record targets this tunnel; use `TunnelAdmin.verifyDNSRoute`.
    @discardableResult
    public func tunnelDNS(hostname: String, tunnelID: String) async throws -> PublicDNSAnswer {
        var components = URLComponents(string: "https://cloudflare-dns.com/dns-query")!
        components.queryItems = [URLQueryItem(name: "name", value: hostname), URLQueryItem(name: "type", value: "A")]  // A: a CNAME chain shows up, proxied names answer with addresses
        var request = URLRequest(url: components.url!)
        request.setValue("application/dns-json", forHTTPHeaderField: "Accept")
        let response = try await send(request, service: "DNS")
        let answers = ((try? JSONSerialization.jsonObject(with: response.body) as? [String: Any])?["Answer"] as? [[String: Any]]) ?? []
        let targets = answers.filter { $0["type"] as? Int == 5 }.compactMap { $0["data"] as? String }
            .map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }
        if targets.isEmpty {
            guard answers.contains(where: { [1, 28].contains($0["type"] as? Int) }) else {
                throw ValidationError("\(hostname) is not in public DNS yet")
            }
            return .proxiedAddresses
        }
        guard targets.contains("\(tunnelID).cfargotunnel.com") else {
            throw ValidationError("\(hostname) points to \(targets.joined(separator: ", ")), not this tunnel")
        }
        return .tunnelCNAME
    }

    /// GET http://127.0.0.1:<port>/ready → 200 once cloudflared has a connection to Cloudflare.
    public func tunnelReady(metricsPort: Int) async throws {
        let response = try await send(URLRequest(url: URL(string: "http://127.0.0.1:\(metricsPort)/ready")!), service: "cloudflared")
        guard response.status == 200 else { throw ValidationError("The tunnel is not connected (HTTP \(response.status))") }
    }

    /// The port is free, or already published by this stack.
    public func port(_ port: Int, ownedPorts: Set<Int>) throws {
        guard (1...65535).contains(port) else { throw ValidationError("Port \(port) is out of range") }
        guard ownedPorts.contains(port) || isPortFree(port) else {
            throw ValidationError("Port \(port) is already used by another program")
        }
    }

    private func send(_ request: URLRequest, service: String) async throws -> HTTPResponse {
        do {
            return try await http.send(request)
        } catch {
            // URLError descriptions can include the request URL (and so a token in its path): don't forward them.
            throw ValidationError("Cannot reach \(service)")
        }
    }
}
