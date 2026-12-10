import Foundation

/// Result of comparing one service with its upstream.
public struct UpdateInfo: Codable, Sendable, Equatable {
    public var installed: String?
    public var available: String?
    public var updateAvailable: Bool
    public var releaseURL: URL?
    /// Registry digest of the image tag (containers); differs from the running image when an update exists.
    public var remoteDigest: String?
    public var checkedAt: Date
    /// Set when the check itself failed; the other fields are then partial.
    public var error: String?
    /// Why no upstream check applies (e.g. an image built locally).
    public var note: String?
    /// The registry refused the check with HTTP 429 (rate limit); the store keeps the last good result.
    public var rateLimited: Bool?

    public init(installed: String? = nil, available: String? = nil, updateAvailable: Bool = false,
                releaseURL: URL? = nil, remoteDigest: String? = nil, checkedAt: Date, error: String? = nil,
                note: String? = nil) {
        self.note = note
        self.installed = installed
        self.available = available
        self.updateAvailable = updateAvailable
        self.releaseURL = releaseURL
        self.remoteDigest = remoteDigest
        self.checkedAt = checkedAt
        self.error = error
    }

    /// Identifies the offered release, so a notification is sent once per release.
    public var releaseKey: String? { remoteDigest ?? available }
}

/// Last known upstream image per reference, shared by every check of one app run. Two services on the
/// same image (Radarr + Radarr 4K) share one lookup, and a known tag costs only a digest request.
public final class RemoteImageCache: @unchecked Sendable {
    private let lock = NSLock()
    private var known: [String: UpdateChecker.RemoteImage] = [:]
    private var inflight: [String: Task<UpdateChecker.RemoteImage, any Error>] = [:]

    public init() {}

    func cached(_ image: String) -> UpdateChecker.RemoteImage? { lock.withLock { known[image] } }

    /// Joins a lookup already running for `image`, else starts `fetch`.
    func lookup(_ image: String, fetch: @escaping @Sendable () async throws -> UpdateChecker.RemoteImage)
        async throws -> UpdateChecker.RemoteImage {
        let task: Task<UpdateChecker.RemoteImage, any Error> = lock.withLock {
            if let running = inflight[image] { return running }
            let task = Task { try await fetch() }
            inflight[image] = task
            return task
        }
        defer { lock.withLock { if inflight[image] == task { inflight[image] = nil } } }
        let result = try await task.value
        lock.withLock { known[image] = result }
        return result
    }
}

/// Reads upstream registries and local install state. Read-only: it never pulls or installs.
public struct UpdateChecker: Sendable {
    public static let versionLabel = "org.opencontainers.image.version"
    public static let sourceLabel = "org.opencontainers.image.source"

    public var http: any HTTPClient
    public var runner: any CommandRunner
    public var tools: StatusChecker.Tools
    public var homebrewPrefix: String
    public var architecture: String
    public var directoryEntries: @Sendable (String) -> [String]
    public var now: @Sendable () -> Date
    public var cache: RemoteImageCache
    public init(
        http: any HTTPClient = URLSessionHTTPClient(timeout: .seconds(20)),
        runner: any CommandRunner = ProcessRunner(),
        tools: StatusChecker.Tools = .init(),
        homebrewPrefix: String = "/opt/homebrew",
        architecture: String = "arm64",
        directoryEntries: @escaping @Sendable (String) -> [String] = {
            (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? []
        },
        now: @escaping @Sendable () -> Date = { Date() },
        cache: RemoteImageCache = RemoteImageCache()
    ) {
        self.http = http
        self.runner = runner
        self.tools = tools
        self.homebrewPrefix = homebrewPrefix
        self.architecture = architecture
        self.directoryEntries = directoryEntries
        self.now = now
        self.cache = cache
    }

    struct Failure: Error, CustomStringConvertible { var description: String }

    /// HTTP 429 from a registry or its token service.
    struct RateLimited: Error, CustomStringConvertible {
        var host: String
        var description: String { "\(host) is rate-limiting checks (HTTP 429); MediaStack retries in 30 minutes" }
    }

    /// `runningVersion` is what the service's own API reports (fallback for display).
    /// Returns nil for services without an updater.
    public func check(_ service: ServiceDefinition, runningVersion: String?) async -> UpdateInfo? {
        guard let updater = service.updater else { return nil }
        var info = UpdateInfo(checkedAt: now())
        do {
            switch updater {
            case .containerImage(let image):
                guard case .container(let name, _, _, _) = service.kind else {
                    throw Failure(description: "containerImage updater needs a container service")
                }
                try await container(name: name, image: image, runningVersion: runningVersion, into: &info)
            case .localBuild(let context):
                info.note = RemoteBuildContext(context).map { "built from \($0.summary)" } ?? "built locally from \(context)"
            case .homebrewCask(let token):
                info.installed = installedCask(token)
                try await cask(token, into: &info)
                if let installed = info.installed.flatMap(VersionNumber.init),
                   let available = info.available.flatMap(VersionNumber.init) {
                    info.updateAvailable = available > installed
                } else if info.installed == nil {
                    info.error = "\(token) is not installed with Homebrew; Plex updates itself"
                }
            }
        } catch let limited as RateLimited {
            info.error = limited.description
            info.rateLimited = true
        } catch {
            info.error = String(describing: error)
        }
        return info
    }

    // MARK: Containers

    private func container(name: String, image: String, runningVersion: String?, into info: inout UpdateInfo) async throws {
        let inspect = try await runner.run(tools.docker, ["inspect", "-f", "{{.Image}}", name], timeout: .seconds(10))
        guard inspect.status == 0 else { throw Failure(description: "container \(name) not found") }
        let imageID = inspect.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let local = try await localImage(imageID)
        info.installed = local.version ?? runningVersion

        let remote = try await remoteImage(image)
        info.remoteDigest = remote.digest
        info.available = remote.version
        info.releaseURL = remote.source
        // OrbStack (containerd store): image ID == index digest. Docker Desktop: the index digest
        // shows up in RepoDigests.
        info.updateAvailable = imageID != remote.digest && !local.repoDigests.contains { $0.hasSuffix("@\(remote.digest)") }
    }

    func localImage(_ id: String) async throws -> (version: String?, repoDigests: [String]) {
        let result = try await runner.run(
            tools.docker, ["image", "inspect", "-f", "{{json .RepoDigests}}\n{{json .Config.Labels}}", id],
            timeout: .seconds(10))
        guard result.status == 0 else { throw Failure(description: "image \(id) not found") }
        let lines = result.stdout.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let digests = (try? JSONDecoder().decode([String].self, from: Data((lines.first ?? "[]").utf8))) ?? []
        let labels = lines.count > 1
            ? (try? JSONDecoder().decode([String: String]?.self, from: Data(lines[1].utf8))) ?? nil : nil
        return (labels?[Self.versionLabel], digests)
    }

    struct RemoteImage: Sendable, Equatable { var digest: String; var version: String?; var source: URL? }

    static let manifestAccept = [
        "application/vnd.oci.image.index.v1+json",
        "application/vnd.docker.distribution.manifest.list.v2+json",
        "application/vnd.oci.image.manifest.v1+json",
        "application/vnd.docker.distribution.manifest.v2+json",
    ].joined(separator: ", ")

    /// Tag digest plus labels of this architecture's image config. A tag seen before costs a token and
    /// one digest-only (HEAD) request; labels are fetched only when the digest changed.
    func remoteImage(_ image: String) async throws -> RemoteImage {
        try await cache.lookup(image) { [self] in
            let reference = try ImageReference(image)
            let token = try await pullToken(reference)
            if let known = cache.cached(image) {
                let head = try await registry(reference, "manifests/\(reference.tag)", token: token,
                                              accept: Self.manifestAccept, method: "HEAD")
                if head.header("Docker-Content-Digest") == known.digest { return known }
            }
            return try await fetchRemoteImage(image, reference: reference, token: token)
        }
    }

    private func fetchRemoteImage(_ image: String, reference: ImageReference, token: String) async throws -> RemoteImage {
        let accept = Self.manifestAccept
        let tagResponse = try await registry(reference, "manifests/\(reference.tag)", token: token, accept: accept)
        guard let digest = tagResponse.header("Docker-Content-Digest") else {
            throw Failure(description: "registry gave no digest for \(image)")
        }
        var manifest = try json(tagResponse.body)
        if let manifests = manifest["manifests"] as? [[String: Any]] {
            guard let platform = manifests.first(where: {
                let p = $0["platform"] as? [String: Any]
                return p?["os"] as? String == "linux" && p?["architecture"] as? String == architecture
            }), let child = platform["digest"] as? String else {
                throw Failure(description: "\(image) has no linux/\(architecture) image")
            }
            manifest = try json(try await registry(reference, "manifests/\(child)", token: token, accept: accept).body)
        }
        guard let configDigest = (manifest["config"] as? [String: Any])?["digest"] as? String else {
            throw Failure(description: "no image config for \(image)")
        }
        let config = try json(try await registry(reference, "blobs/\(configDigest)", token: token, accept: "*/*").body)
        let labels = (config["config"] as? [String: Any])?["Labels"] as? [String: String] ?? [:]
        return RemoteImage(digest: digest, version: labels[Self.versionLabel],
                           source: labels[Self.sourceLabel].flatMap(URL.init(string:)))
    }

    private func pullToken(_ reference: ImageReference) async throws -> String {
        let response = try await get(reference.tokenURL)
        guard let token = try json(response.body)["token"] as? String else {
            throw Failure(description: "no pull token from \(reference.registry)")
        }
        return token
    }

    private func registry(_ reference: ImageReference, _ path: String, token: String, accept: String,
                          method: String = "GET") async throws -> HTTPResponse {
        var request = URLRequest(url: URL(string: "https://\(reference.apiHost)/v2/\(reference.repository)/\(path)")!)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        let response = try await http.send(request)
        if response.status == 429 { throw RateLimited(host: reference.registry) }
        // Blobs redirect to storage; follow once (the client does not follow redirects).
        if (300..<400).contains(response.status), let location = response.header("Location").flatMap(URL.init(string:)) {
            let redirected = try await http.send(URLRequest(url: location))
            if redirected.status == 429 { throw RateLimited(host: location.host ?? reference.registry) }
            guard redirected.status == 200 else { throw Failure(description: "\(path): HTTP \(redirected.status)") }
            return redirected
        }
        guard response.status == 200 else { throw Failure(description: "\(reference.repository) \(path): HTTP \(response.status)") }
        return response
    }

    // MARK: Plex cask

    private func cask(_ token: String, into info: inout UpdateInfo) async throws {
        let response = try await get("https://formulae.brew.sh/api/cask/\(token).json")
        guard let version = try json(response.body)["version"] as? String else {
            throw Failure(description: "no version for cask \(token)")
        }
        info.available = version
        info.releaseURL = URL(string: "https://formulae.brew.sh/cask/\(token)")
    }

    /// Highest version directory in `Caskroom/<token>`.
    func installedCask(_ token: String) -> String? {
        directoryEntries("\(homebrewPrefix)/Caskroom/\(token)")
            .filter { !$0.hasPrefix(".") }
            .max { (VersionNumber($0) ?? VersionNumber("0")!) < (VersionNumber($1) ?? VersionNumber("0")!) }
    }

    // MARK: HTTP helpers

    private func get(_ url: String) async throws -> HTTPResponse {
        var request = URLRequest(url: URL(string: url)!)
        request.setValue("MediaStack", forHTTPHeaderField: "User-Agent")
        let response = try await http.send(request)
        if response.status == 429 { throw RateLimited(host: request.url?.host ?? url) }
        guard response.status == 200 else {
            throw Failure(description: "\(request.url?.host ?? url) answered HTTP \(response.status)")
        }
        return response
    }

    private func json(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure(description: "unexpected JSON")
        }
        return object
    }
}

/// `registry/repository:tag`. `lscr.io` (LinuxServer's redirector) is queried at its backing
/// registry, ghcr.io, which serves the same digests. `docker.io` is Docker Hub.
public struct ImageReference: Equatable, Sendable {
    public var registry: String
    public var repository: String
    public var tag: String

    public init(_ image: String) throws {
        guard let slash = image.firstIndex(of: "/"), image[..<slash].contains(".") else {
            throw UpdateChecker.Failure(description: "image \(image) must name its registry (e.g. ghcr.io/…)")
        }
        let host = String(image[..<slash])
        var rest = String(image[image.index(after: slash)...])
        tag = "latest"
        if let colon = rest.lastIndex(of: ":") {
            tag = String(rest[rest.index(after: colon)...])
            rest = String(rest[..<colon])
        }
        registry = host == "lscr.io" ? "ghcr.io" : host
        repository = rest
    }

    /// Host serving the registry API (Docker Hub's differs from its image name prefix).
    public var apiHost: String { registry == "docker.io" ? "registry-1.docker.io" : registry }

    /// Anonymous pull-token endpoint.
    public var tokenURL: String {
        registry == "docker.io"
            ? "https://auth.docker.io/token?service=registry.docker.io&scope=repository:\(repository):pull"
            : "https://\(registry)/token?scope=repository:\(repository):pull"
    }
}
