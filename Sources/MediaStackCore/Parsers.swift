import Foundation

/// `docker inspect -f '{{json .State}}' <container>`.
public struct DockerContainerState: Decodable, Sendable, Equatable {
    public var status: String
    public var running: Bool
    public var restarting: Bool
    public var exitCode: Int32
    public var startedAt: Date?

    enum CodingKeys: String, CodingKey {
        case status = "Status", running = "Running", restarting = "Restarting"
        case exitCode = "ExitCode", startedAt = "StartedAt"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try c.decode(String.self, forKey: .status)
        running = try c.decode(Bool.self, forKey: .running)
        restarting = try c.decodeIfPresent(Bool.self, forKey: .restarting) ?? false
        exitCode = try c.decodeIfPresent(Int32.self, forKey: .exitCode) ?? 0
        startedAt = try c.decodeIfPresent(String.self, forKey: .startedAt).flatMap(Self.parseDate)
    }

    public static func parse(_ json: String) throws -> DockerContainerState {
        try JSONDecoder().decode(DockerContainerState.self, from: Data(json.utf8))
    }

    /// Docker uses RFC 3339 with nanoseconds; drop the fraction. "0001-01-01T00:00:00Z" means never.
    static func parseDate(_ text: String) -> Date? {
        let trimmed = text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        guard let date = try? Date(trimmed, strategy: .iso8601), date.timeIntervalSince1970 > 0 else { return nil }
        return date
    }
}

public enum ServarrConfig {
    /// The `<ApiKey>` value of a Radarr/Sonarr `config.xml`.
    public static func apiKey(fromXML xml: String) -> String? {
        guard let match = xml.firstMatch(of: #/<ApiKey>\s*([^<\s]+)\s*</ApiKey>/#) else { return nil }
        return String(match.1)
    }
}

/// Follows a dot path (`MediaContainer.version`) into a JSON object and returns it as a string.
public func jsonValue(at path: String, in data: Data) -> String? {
    guard var node = try? JSONSerialization.jsonObject(with: data) else { return nil }
    for key in path.split(separator: ".") {
        guard let object = node as? [String: Any], let next = object[String(key)] else { return nil }
        node = next
    }
    switch node {
    case let string as String: return string
    case let number as NSNumber: return number.stringValue
    default: return nil
    }
}
