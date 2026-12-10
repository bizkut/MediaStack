import Foundation

public enum ServiceGroup: String, Codable, Sendable, CaseIterable {
    case mediaServer, requests, indexers, downloaders, arr, automation, network
}

/// How the service is run, and therefore how it is probed and controlled.
public enum ServiceKind: Codable, Sendable, Equatable {
    /// Container `name`, defined as compose `service` in `composeFile` (project `project`).
    case container(name: String, service: String, composeFile: String, project: String)
    /// A native macOS app identified by bundle ID (Plex Media Server).
    case app(bundleID: String)
}

/// Where a Radarr/Sonarr API key comes from.
public enum APIKeySource: Codable, Sendable, Equatable {
    /// `<ApiKey>` element of a Servarr `config.xml`.
    case servarrConfig(path: String)
}

public enum HealthCheck: Codable, Sendable, Equatable {
    /// GET `http://127.0.0.1:<port><path>`; healthy if the status is in `acceptedStatus`.
    /// `versionKey` is a dot path into a JSON body (e.g. `MediaContainer.version`).
    case http(path: String, acceptedStatus: [Int], apiKey: APIKeySource?, versionKey: String?)
}

/// Where a service's upstream version comes from and how MediaStack installs it.
/// Nothing is ever installed without the user pressing Update.
public enum UpdaterKind: Codable, Sendable, Equatable {
    /// The container's image tag (mutable, e.g. `:latest`): updates are detected by registry digest,
    /// the readable version comes from the image's `org.opencontainers.image.version` label.
    case containerImage(image: String)
    case homebrewCask(token: String)
    /// Image built from a context folder in the config folder (relative path): no registry to check;
    /// rebuilt only on explicit request.
    case localBuild(context: String)
}

public struct ServiceDefinition: Codable, Sendable, Identifiable, Equatable {
    public var id: String
    public var name: String
    public var group: ServiceGroup
    public var kind: ServiceKind
    /// Host port probed for health and shown in the UI; nil = the service exposes none.
    public var port: Int?
    /// nil = no web UI.
    public var webURL: URL?
    /// nil = healthy whenever the process/container runs.
    public var health: HealthCheck?
    /// Log files, most useful first. Containers use `docker logs` instead.
    public var logs: [String]
    /// How upstream updates are found and installed; nil = not updatable from MediaStack.
    public var updater: UpdaterKind?

    public init(id: String, name: String, group: ServiceGroup, kind: ServiceKind, port: Int?,
                webURL: URL?, health: HealthCheck?, logs: [String], updater: UpdaterKind? = nil) {
        self.id = id
        self.name = name
        self.group = group
        self.kind = kind
        self.port = port
        self.webURL = webURL
        self.health = health
        self.logs = logs
        self.updater = updater
    }
}
