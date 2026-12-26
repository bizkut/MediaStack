import Foundation
import os

private let playbackLog = Logger(subsystem: "local.media.MediaStack", category: "plex-playback")

/// Posts a notification when someone starts a movie or an episode on the local Plex server.
///
/// Listens to Plex's event stream (`/:/eventsource/notifications`, a ping every 10 s) and looks new
/// sessions up in `/status/sessions` for the user, title and player.
public actor PlexPlaybackWatcher {
    /// User default behind the Settings toggle; on when unset.
    public static let enabledKey = "notifyPlexPlayback"

    /// One person watching one item on one player. Plex hands out a new session key after a server restart
    /// and, on some players, after a quality change; this stays the same.
    private struct Watch: Hashable {
        var user: String
        var player: String
        var item: String
    }

    private struct ActiveSession {
        var item: String
        var watch: Watch
    }

    private let baseURL: URL
    private let http: any HTTPClient
    private let notifier: any Notifier
    private let token: @Sendable () -> String?
    private let isEnabled: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private let retryDelay: Duration
    /// A watch that ended less than this long ago is resumed, not started.
    private let resumeGrace: TimeInterval

    private var active: [String: ActiveSession] = [:]
    private var endedAt: [Watch: Date] = [:]
    private var hasSynced = false
    private var task: Task<Void, Never>?

    public init(baseURL: URL = URL(string: "http://127.0.0.1:32400")!,
                http: any HTTPClient = URLSessionHTTPClient(),
                notifier: any Notifier,
                token: @escaping @Sendable () -> String? = { PlexPlaybackWatcher.serverToken() },
                isEnabled: @escaping @Sendable () -> Bool = {
                    UserDefaults.standard.object(forKey: PlexPlaybackWatcher.enabledKey) as? Bool ?? true
                },
                now: @escaping @Sendable () -> Date = { Date() },
                retryDelay: Duration = .seconds(10),
                resumeGrace: TimeInterval = 120) {
        self.baseURL = baseURL
        self.http = http
        self.notifier = notifier
        self.token = token
        self.isEnabled = isEnabled
        self.now = now
        self.retryDelay = retryDelay
        self.resumeGrace = resumeGrace
    }

    /// The token the local Plex server keeps in its own preferences (nil when it is not signed in).
    public static func serverToken(bundleID: String = PlexLink.defaultBundleID) -> String? {
        CFPreferencesAppSynchronize(bundleID as CFString)
        return CFPreferencesCopyAppValue("PlexOnlineToken" as CFString, bundleID as CFString) as? String
    }

    /// Listens for the rest of the app's life, reconnecting whenever Plex restarts or goes away.
    public func start() {
        guard task == nil else { return }
        task = Task {
            let config = URLSessionConfiguration.ephemeral
            // Idle limit; Plex pings every 10 s, so a silent stream is a dead one.
            config.timeoutIntervalForRequest = 45
            config.urlCache = nil
            let session = URLSession(configuration: config)
            var lastFailure: String?
            while !Task.isCancelled {
                do {
                    // URLSession hands the stream over with its first data, up to one ping (10 s) late:
                    // note what is already playing before that, or a start in between would pass for old.
                    if !hasSynced { try await sync() }
                    let (bytes, response) = try await session.bytes(
                        for: request("/:/eventsource/notifications?filters=playing"), delegate: NoRedirect.shared)
                    try Self.requireOK((response as? HTTPURLResponse)?.statusCode)
                    // After the stream is open, so nothing that starts in between is missed.
                    try await sync()
                    playbackLog.notice("listening for Plex playback")
                    lastFailure = nil
                    for try await line in bytes.lines { await receive(line: line) }
                } catch {
                    let failure = error.localizedDescription
                    if failure != lastFailure { playbackLog.notice("Plex events: \(failure, privacy: .public)") }
                    lastFailure = failure
                }
                try? await Task.sleep(for: retryDelay)
            }
        }
    }

    /// Reads the sessions playing right now. The first time they are only remembered (they started before
    /// MediaStack did); after a reconnect the ones that started meanwhile are announced.
    func sync() async throws {
        let sessions = try await fetchSessions()
        let keys = Set(sessions.map(\.sessionKey))
        for key in active.keys where !keys.contains(key) { end(key) }
        // A buffering session has not started yet: its first `playing` event announces it.
        for session in sessions where session.player?.state != "buffering" {
            await register(session, announce: hasSynced)
        }
        hasSynced = true
    }

    /// Handles one line of the event stream. Plex repeats `playing` every 10 s for each session, so a
    /// lookup that fails or comes too early is simply retried with the next one.
    func receive(line: String) async {
        guard line.hasPrefix("data:"),
              let event = try? JSONDecoder().decode(PlexEvent.self, from: Data(line.dropFirst(5).utf8))
                  .playSessionState else { return }
        switch event.state {
        case "stopped":
            end(event.sessionKey)
        case "playing" where active[event.sessionKey]?.item != event.ratingKey:
            guard let session = try? await fetchSessions().first(where: { $0.sessionKey == event.sessionKey }) else { return }
            await register(session, announce: true)
        default:
            break
        }
    }

    private func register(_ session: PlexSession, announce: Bool) async {
        let item = session.ratingKey ?? session.key ?? ""
        let watch = Watch(user: session.user?.id ?? "", player: session.player?.machineIdentifier ?? "", item: item)
        let date = now()
        endedAt = endedAt.filter { date.timeIntervalSince($0.value) < resumeGrace }
        let resumed = endedAt[watch] != nil || active.values.contains { $0.watch == watch }
        // The same session moved on to another item (trailer to movie, next episode).
        if let previous = active[session.sessionKey], previous.watch != watch { endedAt[previous.watch] = date }
        active[session.sessionKey] = ActiveSession(item: item, watch: watch)

        guard announce, !resumed, isEnabled(), let text = session.notificationText else { return }
        // Notification clicks open the service named by the identifier's last component.
        await notifier.post(identifier: "plex-playback.\(watch.user).\(watch.player).\(item).plex",
                            title: text.title, body: text.body, image: await poster(for: session))
    }

    /// The movie's or show's poster, scaled down by Plex; nil when there is none or Plex does not deliver it.
    private func poster(for session: PlexSession) async -> Data? {
        guard let path = session.posterPath else { return nil }
        var components = URLComponents()
        components.path = "/photo/:/transcode"
        components.queryItems = [
            URLQueryItem(name: "width", value: "400"), URLQueryItem(name: "height", value: "600"),
            URLQueryItem(name: "minSize", value: "1"), URLQueryItem(name: "format", value: "jpeg"),
            URLQueryItem(name: "url", value: path),
        ]
        guard let target = components.string, let response = try? await http.send(request(target)),
              response.status == 200, !response.body.isEmpty else { return nil }
        return response.body
    }

    private func end(_ sessionKey: String) {
        if let ended = active.removeValue(forKey: sessionKey) { endedAt[ended.watch] = now() }
    }

    private func fetchSessions() async throws -> [PlexSession] {
        let response = try await http.send(request("/status/sessions"))
        try Self.requireOK(response.status)
        return try JSONDecoder().decode(PlexSessions.self, from: response.body).mediaContainer.metadata ?? []
    }

    private func request(_ path: String) -> URLRequest {
        var request = URLRequest(url: URL(string: path, relativeTo: baseURL)!)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // In a header, never in the URL: URLs end up in error messages and logs.
        if let token = token() { request.setValue(token, forHTTPHeaderField: "X-Plex-Token") }
        return request
    }

    private static func requireOK(_ status: Int?) throws {
        guard status != 200 else { return }
        throw status == 401 ? URLError(.userAuthenticationRequired) : URLError(.badServerResponse)
    }
}

private struct PlexEvent: Decodable {
    struct PlaySessionState: Decodable {
        var sessionKey: String
        var ratingKey: String?
        var state: String
    }

    var playSessionState: PlaySessionState?

    enum CodingKeys: String, CodingKey { case playSessionState = "PlaySessionStateNotification" }
}

private struct PlexSessions: Decodable {
    struct Container: Decodable {
        /// Missing when nothing is playing.
        var metadata: [PlexSession]?
        enum CodingKeys: String, CodingKey { case metadata = "Metadata" }
    }

    var mediaContainer: Container
    enum CodingKeys: String, CodingKey { case mediaContainer = "MediaContainer" }
}

private struct PlexSession: Decodable {
    struct User: Decodable {
        var id: String?
        var title: String?
    }

    struct Player: Decodable {
        var machineIdentifier: String?
        var title: String?
        var product: String?
        var state: String?
    }

    var sessionKey: String
    var ratingKey: String?
    var key: String?
    var type: String?
    var title: String?
    var year: Int?
    var thumb: String?
    var grandparentTitle: String?
    var grandparentThumb: String?
    var parentIndex: Int?
    var index: Int?
    var user: User?
    var player: Player?

    enum CodingKeys: String, CodingKey {
        case sessionKey, ratingKey, key, type, title, year, thumb, grandparentTitle, grandparentThumb, parentIndex, index
        case user = "User"
        case player = "Player"
    }

    /// An episode's own thumb is a still frame; the show's is its poster.
    var posterPath: String? { grandparentThumb ?? thumb }

    /// Nil for anything but movies and episodes (music, photos, trailers and pre-rolls).
    var notificationText: (title: String, body: String)? {
        let name: String
        var lines: [String] = []
        switch type {
        case "movie":
            name = (title ?? "a movie") + (year.map { " (\($0))" } ?? "")
        case "episode":
            name = grandparentTitle ?? "a show"
            let number = [parentIndex.map { "S\($0)" }, index.map { "E\($0)" }].compactMap { $0 }.joined(separator: " ")
            lines.append([number, title ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
        default:
            return nil
        }
        if let device = [player?.title, player?.product].compactMap({ $0 }).first(where: { !$0.isEmpty }) {
            lines.append("On \(device)")
        }
        return ("\(user?.title ?? "Someone") started watching \(name)",
                lines.filter { !$0.isEmpty }.joined(separator: "\n"))
    }
}
