import Foundation

public struct TeleseerrSettings: Sendable, Equatable {
    public static let fileName = "teleseerr.env"

    public enum Key: String, CaseIterable, Sendable {
        case botToken = "TELEGRAM_BOT_TOKEN"
        case seerrURL = "SEERR_URL"
        case seerrAPIKey = "SEERR_API_KEY"
        case allowInsecureHTTP = "TELESEERR_ALLOW_INSECURE_HTTP"
        case adminUserID = "TELESEERR_ADMIN_USER_ID"
        case adminSeerrUserID = "TELESEERR_ADMIN_SEERR_USER_ID"
        case miniAppURL = "TELESEERR_MINI_APP_URL"
        case webhookSecret = "TELESEERR_WEBHOOK_SECRET"
        case radarrURL = "TELESEERR_RADARR_URL"
        case radarrAPIKey = "TELESEERR_RADARR_API_KEY"
        case radarr4kURL = "TELESEERR_RADARR_4K_URL"
        case radarr4kAPIKey = "TELESEERR_RADARR_4K_API_KEY"
        case sonarrURL = "TELESEERR_SONARR_URL"
        case sonarrAPIKey = "TELESEERR_SONARR_API_KEY"
        case sonarr4kURL = "TELESEERR_SONARR_4K_URL"
        case sonarr4kAPIKey = "TELESEERR_SONARR_4K_API_KEY"

        public var isSecret: Bool {
            switch self {
            case .botToken, .seerrAPIKey, .webhookSecret, .radarrAPIKey, .radarr4kAPIKey, .sonarrAPIKey, .sonarr4kAPIKey:
                return true
            default:
                return false
            }
        }
    }

    public var env: EnvFile
    public init(env: EnvFile) { self.env = env }

    public subscript(key: Key) -> String? {
        get { env[key.rawValue] }
        set { env[key.rawValue] = newValue }
    }

    public static func template() -> TeleseerrSettings {
        // Blank template: all keys present, secrets empty, in-network URLs filled.
        var env = EnvFile(text: "")
        for k in Key.allCases {
            env[k.rawValue] = ""
        }
        // Fill in-network URLs
        env[Key.seerrURL.rawValue] = "http://seerr:5055"
        env[Key.radarrURL.rawValue] = "http://radarr:7878"
        env[Key.radarr4kURL.rawValue] = "http://radarr4k:17878"
        env[Key.sonarrURL.rawValue] = "http://sonarr:8989"
        env[Key.sonarr4kURL.rawValue] = "http://sonarr4k:18989"
        env[Key.allowInsecureHTTP.rawValue] = "false"
        return TeleseerrSettings(env: env)
    }
}
