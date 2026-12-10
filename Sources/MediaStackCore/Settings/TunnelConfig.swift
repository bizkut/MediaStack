import Foundation

public struct TunnelRoute: Sendable, Equatable, Identifiable {
    public var hostname: String
    public var service: String
    public var id: String { hostname }
    public init(hostname: String, service: String) {
        self.hostname = hostname
        self.service = service
    }
}

public struct TunnelConfig: Sendable, Equatable {
    public static let folder = "cloudflared"
    public static let adminFolder = "cloudflared-admin"

    public var tunnelID: String
    public var credentialsFile: String
    public var metrics: String?
    public var noAutoupdate: Bool
    public var routes: [TunnelRoute]

    private static let leadingComment = "# Locally-managed Cloudflare Tunnel \"mediastack\" (created by MediaStack setup)."

    public init(yaml: String) throws {
        var tunnelID: String?
        var credentialsFile: String?
        var metrics: String?
        var noAutoupdate = false
        var routes: [TunnelRoute] = []
        var inIngress = false
        var currentHostname: String?
        var currentService: String?

        func flushRoute() {
            if let svc = currentService {
                if let host = currentHostname {
                    routes.append(TunnelRoute(hostname: host, service: svc))
                }
                // catch-all (no hostname) ignored as implicit
            }
            currentHostname = nil
            currentService = nil
        }

        let lines = yaml.components(separatedBy: "\n")
        for raw in lines {
            let line = raw
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if trimmed.hasPrefix("#") { continue }
            if trimmed == "ingress:" {
                inIngress = true
                continue
            }
            if inIngress {
                if trimmed.hasPrefix("- ") {
                    flushRoute()
                    let rest = String(trimmed.dropFirst(2))
                    // parse "key: value" on same line after dash
                    if let colon = rest.firstIndex(of: ":") {
                        let key = rest[..<colon].trimmingCharacters(in: .whitespaces)
                        let val = rest[rest.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        if key == "hostname" { currentHostname = val }
                        if key == "service" { currentService = val }
                    }
                } else if trimmed.hasPrefix("hostname:") || trimmed.hasPrefix("service:") {
                    if let colon = trimmed.firstIndex(of: ":") {
                        let key = trimmed[..<colon].trimmingCharacters(in: .whitespaces)
                        let val = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        if key == "hostname" { currentHostname = val }
                        if key == "service" { currentService = val }
                    }
                } else {
                    // end of ingress? a top-level key
                    if !line.hasPrefix(" ") && !line.hasPrefix("\t") {
                        flushRoute()
                        inIngress = false
                        // fall through to top-level parse below by reprocessing? handle
                    }
                }
            }
            if !inIngress {
                // top-level key: value
                if let colon = trimmed.firstIndex(of: ":") {
                    let key = trimmed[..<colon].trimmingCharacters(in: .whitespaces)
                    let val = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    switch key {
                    case "tunnel": tunnelID = val
                    case "credentials-file": credentialsFile = val
                    case "metrics": metrics = val
                    case "no-autoupdate": noAutoupdate = (val == "true")
                    default: break
                    }
                }
            }
        }
        flushRoute()

        guard let tid = tunnelID, let cf = credentialsFile else {
            throw SettingsError("unparseable tunnel config")
        }
        self.tunnelID = tid
        self.credentialsFile = cf
        self.metrics = metrics
        self.noAutoupdate = noAutoupdate
        self.routes = routes
    }

    public var yaml: String {
        var out = Self.leadingComment + "\n"
        out += "tunnel: \(tunnelID)\n"
        out += "credentials-file: \(credentialsFile)\n"
        if let m = metrics { out += "metrics: \(m)\n" }
        out += "no-autoupdate: \(noAutoupdate ? "true" : "false")\n"
        out += "ingress:\n"
        for r in routes {
            out += "  - hostname: \(r.hostname)\n"
            out += "    service: \(r.service)\n"
        }
        out += "  - service: http_status:404\n"
        return out
    }

    public static func load(configFolder: URL) throws -> TunnelConfig {
        let url = configFolder.appendingPathComponent(folder).appendingPathComponent("config.yml")
        let text = try String(contentsOf: url, encoding: .utf8)
        return try TunnelConfig(yaml: text)
    }

    public func write(configFolder: URL) throws {
        let dir = configFolder.appendingPathComponent(Self.folder)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("config.yml")
        try yaml.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
