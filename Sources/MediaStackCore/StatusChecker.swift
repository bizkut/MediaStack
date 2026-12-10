import AppKit
import Darwin
import Foundation

/// Finds a running GUI app by bundle ID (Plex Media Server).
public protocol RunningAppLookup: Sendable {
    func runningApp(bundleID: String) -> (pid: Int32, launchDate: Date?)?
}

public struct WorkspaceAppLookup: RunningAppLookup {
    public init() {}

    public func runningApp(bundleID: String) -> (pid: Int32, launchDate: Date?)? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first(where: { !$0.isTerminated }) else { return nil }
        return (app.processIdentifier, app.launchDate)
    }
}

/// Probes every service: process manager state, health endpoint, and port.
public struct StatusChecker: Sendable {
    public struct Tools: Sendable {
        public var docker: String
        public var open = "/usr/bin/open"
        public var osascript = "/usr/bin/osascript"

        public init(docker: String = Tools.findDocker() ?? "/usr/local/bin/docker") {
            self.docker = docker
        }

        /// Docker CLI from OrbStack, Docker Desktop or Homebrew, in that order.
        public static func findDocker(home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String? {
            ["/usr/local/bin/docker", "\(home)/.orbstack/bin/docker", "/opt/homebrew/bin/docker",
             "/Applications/Docker.app/Contents/Resources/bin/docker"]
                .first { FileManager.default.isExecutableFile(atPath: $0) }
        }
    }

    public var runner: any CommandRunner
    public var http: any HTTPClient
    public var apps: any RunningAppLookup
    public var tools: Tools
    public var processStartTime: @Sendable (Int32) -> Date?
    public var isPortListening: @Sendable (Int) -> Bool
    public var readFile: @Sendable (String) -> String?
    public var now: @Sendable () -> Date

    public init(
        runner: any CommandRunner = ProcessRunner(),
        http: any HTTPClient = URLSessionHTTPClient(),
        apps: any RunningAppLookup = WorkspaceAppLookup(),
        tools: Tools = Tools(),
        processStartTime: @escaping @Sendable (Int32) -> Date? = ProcessInspector.startTime,
        isPortListening: @escaping @Sendable (Int) -> Bool = { PortProbe.isListening(port: $0) },
        readFile: @escaping @Sendable (String) -> String? = { try? String(contentsOfFile: $0, encoding: .utf8) },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.runner = runner
        self.http = http
        self.apps = apps
        self.tools = tools
        self.processStartTime = processStartTime
        self.isPortListening = isPortListening
        self.readFile = readFile
        self.now = now
    }

    /// Checks all services concurrently; results keep the registry order.
    public func check(_ services: [ServiceDefinition]) async -> [ServiceStatus] {
        await withTaskGroup(of: (Int, ServiceStatus).self) { group in
            for (index, service) in services.enumerated() {
                group.addTask { (index, await check(service)) }
            }
            var results = [ServiceStatus?](repeating: nil, count: services.count)
            for await (index, status) in group { results[index] = status }
            return results.compactMap { $0 }
        }
    }

    public func check(_ service: ServiceDefinition) async -> ServiceStatus {
        async let process = processState(service.kind)
        async let health = health(of: service)
        let listening = service.port.map(isPortListening) ?? true
        return await ServiceStatus(definition: service, process: process, health: health,
                                   portListening: listening, checkedAt: now())
    }

    // MARK: Process state

    func processState(_ kind: ServiceKind) async -> ProcessState {
        switch kind {
        case .container(let name, _, _, _): await containerState(name: name)
        case .app(let bundleID): appState(bundleID: bundleID)
        }
    }

    func containerState(name: String) async -> ProcessState {
        do {
            let result = try await runner.run(
                tools.docker, ["inspect", "-f", "{{json .State}}", name], timeout: .seconds(10))
            guard result.status == 0 else {
                if result.stderr.contains("No such object") || result.stderr.contains("No such container") {
                    return .notLoaded
                }
                return .unavailable(firstLine(result.stderr) ?? "docker inspect exited \(result.status)")
            }
            let state = try DockerContainerState.parse(result.stdout)
            if state.restarting {
                return .waiting(crashed: true, detail: "restarting (last exit code \(state.exitCode))")
            }
            if state.running { return .running(pid: nil, startedAt: state.startedAt) }
            return .waiting(crashed: state.exitCode != 0, detail: "\(state.status), exit code \(state.exitCode)")
        } catch {
            return .unavailable("docker: \(error)")
        }
    }

    func appState(bundleID: String) -> ProcessState {
        guard let app = apps.runningApp(bundleID: bundleID) else { return .notLoaded }
        return .running(pid: app.pid, startedAt: app.launchDate ?? processStartTime(app.pid))
    }

    // MARK: Health

    func health(of service: ServiceDefinition) async -> HealthResult {
        // No check (or nothing to probe): the process state alone decides.
        guard let check = service.health, let port = service.port else { return .ok(version: nil) }
        switch check {
        case .http(let path, let accepted, let apiKeySource, let versionKey):
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)" + path)!)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if let apiKeySource {
                switch apiKey(apiKeySource) {
                case .success(let key): request.setValue(key, forHTTPHeaderField: "X-Api-Key")
                case .failure(let reason): return .failed(reason.message)
                }
            }
            do {
                let response = try await http.send(request)
                guard accepted.contains(response.status) else { return .failed("HTTP \(response.status)") }
                return .ok(version: versionKey.flatMap { jsonValue(at: $0, in: response.body) })
            } catch {
                return .failed(describe(error))
            }

        }
    }

    struct Failure: Error { var message: String }

    func apiKey(_ source: APIKeySource) -> Result<String, Failure> {
        switch source {
        case .servarrConfig(let path):
            guard let xml = readFile(path) else { return .failure(Failure(message: "cannot read \(path)")) }
            guard let key = ServarrConfig.apiKey(fromXML: xml) else {
                return .failure(Failure(message: "no <ApiKey> in \(path)"))
            }
            return .success(key)
        }
    }

    private func describe(_ error: Error) -> String {
        guard let urlError = error as? URLError else { return String(describing: error) }
        switch urlError.code {
        case .cannotConnectToHost: return "connection refused"
        case .timedOut: return "timed out"
        default: return urlError.localizedDescription
        }
    }

    private func firstLine(_ text: String) -> String? {
        text.split(separator: "\n").first.map(String.init)
    }
}

public enum ProcessInspector {
    /// Process start time from the kernel (`KERN_PROC_PID`).
    @Sendable public static func startTime(pid: Int32) -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }
}

public enum PortProbe {
    /// TCP connect to `127.0.0.1:port` with a short timeout.
    public static func isListening(port: Int, timeoutMilliseconds: Int32 = 500) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(truncatingIfNeeded: port).bigEndian)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")

        let rc = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var pollDescriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&pollDescriptor, 1, timeoutMilliseconds) == 1 else { return false }
        var socketError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length) == 0 else { return false }
        return socketError == 0
    }
}
