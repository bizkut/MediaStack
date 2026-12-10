import Foundation

/// "2d 3h", "4h 12m", "5m 9s".
public func formatUptime(_ seconds: TimeInterval) -> String {
    let total = max(0, Int(seconds))
    let days = total / 86_400, hours = total % 86_400 / 3_600, minutes = total % 3_600 / 60
    if days > 0 { return "\(days)d \(hours)h" }
    if hours > 0 { return "\(hours)h \(minutes)m" }
    return "\(minutes)m \(total % 60)s"
}

/// What the process manager (launchd, Docker, LaunchServices) says.
public enum ProcessState: Sendable, Equatable {
    /// launchd job not bootstrapped, container missing, or app not running.
    case notLoaded
    /// `pid` is nil for containers: their pid lives inside OrbStack's Linux VM.
    case running(pid: Int32?, startedAt: Date?)
    /// Loaded but not running (launchd "spawn scheduled"/"not running", container exited/restarting).
    /// `crashed` is true when the last run ended with a non-zero exit or a signal.
    case waiting(crashed: Bool, detail: String)
    /// The probe itself failed (e.g. OrbStack not running, launchctl timed out).
    case unavailable(String)
}

public enum HealthResult: Sendable, Equatable {
    case ok(version: String?)
    case failed(String)
}

public enum ServiceState: String, Codable, Sendable, CaseIterable {
    case running, starting, degraded, stopped, crashed, unknown
}

public struct ServiceStatus: Sendable, Equatable, Identifiable {
    public var definition: ServiceDefinition
    public var process: ProcessState
    public var health: HealthResult
    public var portListening: Bool
    public var state: ServiceState
    public var checkedAt: Date

    public var id: String { definition.id }

    public var pid: Int32? {
        if case .running(let pid, _) = process { return pid }
        return nil
    }

    public var startedAt: Date? {
        if case .running(_, let startedAt) = process { return startedAt }
        return nil
    }

    public var version: String? {
        if case .ok(let version) = health { return version }
        return nil
    }

    /// One-line explanation for anything that isn't plainly running.
    public var detail: String {
        switch (process, health) {
        case (.notLoaded, _):
            switch definition.kind {
            case .container: "no container"
            case .app: "not running"
            }
        case (.waiting(_, let detail), _): detail
        case (.unavailable(let reason), _): reason
        case (.running, .failed(let reason)): reason
        case (.running, .ok): ""
        }
    }

    public init(definition: ServiceDefinition, process: ProcessState, health: HealthResult,
                portListening: Bool, checkedAt: Date, startupGrace: TimeInterval = ServiceStatus.startupGrace) {
        self.definition = definition
        self.process = process
        self.health = health
        self.portListening = portListening
        self.checkedAt = checkedAt
        state = Self.derive(process: process, health: health, now: checkedAt, startupGrace: startupGrace)
    }

    /// A service whose process is up but whose health check fails is "starting" for this long,
    /// then "degraded".
    public static let startupGrace: TimeInterval = 60

    public static func derive(process: ProcessState, health: HealthResult, now: Date,
                              startupGrace: TimeInterval) -> ServiceState {
        switch process {
        case .running(_, let startedAt):
            if case .ok = health { return .running }
            guard let startedAt else { return .starting }
            return now.timeIntervalSince(startedAt) < startupGrace ? .starting : .degraded
        case .waiting(let crashed, _):
            return crashed ? .crashed : .stopped
        case .notLoaded:
            return .stopped
        case .unavailable:
            return .unknown
        }
    }
}

extension ServiceStatus: Encodable {
    enum CodingKeys: String, CodingKey {
        case id, name, state, pid, startedAt, port, portListening, healthy, version, detail
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(definition.id, forKey: .id)
        try c.encode(definition.name, forKey: .name)
        try c.encode(state, forKey: .state)
        try c.encodeIfPresent(pid, forKey: .pid)
        try c.encodeIfPresent(startedAt, forKey: .startedAt)
        try c.encodeIfPresent(definition.port, forKey: .port)
        try c.encode(portListening, forKey: .portListening)
        if case .ok = health { try c.encode(true, forKey: .healthy) } else { try c.encode(false, forKey: .healthy) }
        try c.encodeIfPresent(version, forKey: .version)
        try c.encode(detail, forKey: .detail)
    }
}
