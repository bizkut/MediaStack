import Foundation

/// A JSON value that is `Sendable` (unlike `[String: Any]`), so settings files round-trip unknown keys.
enum JSONValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(_ any: Any) throws {
        switch any {
        case is NSNull: self = .null
        // JSONSerialization returns NSNumber for both; CFBoolean tells them apart.
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): self = .bool(number.boolValue)
        case let number as NSNumber:
            self = CFNumberIsFloatType(number) ? .double(number.doubleValue) : .int(number.intValue)
        case let string as String: self = .string(string)
        case let array as [Any]: self = .array(try array.map(JSONValue.init))
        case let object as [String: Any]: self = .object(try object.mapValues(JSONValue.init))
        default: throw SettingsError("unsupported JSON value \(type(of: any))")
        }
    }

    var any: Any {
        switch self {
        case .null: NSNull()
        case .bool(let value): value
        case .int(let value): value
        case .double(let value): value
        case .string(let value): value
        case .array(let values): values.map(\.any)
        case .object(let values): values.mapValues(\.any)
        }
    }
}

/// `transmission/settings.json`; unknown keys are preserved. Edit only while Transmission is stopped:
/// the daemon rewrites this file on exit (see `ApplyMode.stopWriteStart`).
public struct TransmissionSettings: Sendable {
    public static let relativePath = "transmission/settings.json"
    private var values: [String: JSONValue]

    public init(json: Data) throws {
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: json)
        } catch {
            throw SettingsError("settings.json is not valid JSON")
        }
        guard let object = parsed as? [String: Any] else {
            throw SettingsError("settings.json is not a JSON object")
        }
        values = try object.mapValues(JSONValue.init)
    }

    public static func load(configFolder: URL) throws -> TransmissionSettings {
        try TransmissionSettings(json: Data(contentsOf: configFolder.appending(path: relativePath)))
    }

    private func string(_ key: String) -> String {
        if case .string(let value)? = values[key] { return value }
        return ""
    }

    private func bool(_ key: String) -> Bool {
        if case .bool(let value)? = values[key] { return value }
        return false
    }

    public var rpcUsername: String {
        get { string("rpc-username") }
        set { values["rpc-username"] = .string(newValue) }
    }

    public var rpcAuthenticationRequired: Bool {
        get { bool("rpc-authentication-required") }
        set { values["rpc-authentication-required"] = .bool(newValue) }
    }

    /// Transmission replaces a plaintext password with its salted hash on the next start.
    public mutating func setRPCPassword(_ plaintext: String) {
        values["rpc-password"] = .string(plaintext)
    }

    public var rpcPasswordIsSet: Bool { !string("rpc-password").isEmpty }

    public var rpcWhitelistEnabled: Bool {
        get { bool("rpc-whitelist-enabled") }
        set { values["rpc-whitelist-enabled"] = .bool(newValue) }
    }

    public var rpcWhitelist: String {
        get { string("rpc-whitelist") }
        set { values["rpc-whitelist"] = .string(newValue) }
    }

    public var peerPort: Int {
        get { if case .int(let value)? = values["peer-port"] { value } else { 51413 } }
        set { values["peer-port"] = .int(newValue) }
    }

    public var downloadDir: String {
        get { string("download-dir") }
        set { values["download-dir"] = .string(newValue) }
    }

    public var incompleteDir: String {
        get { string("incomplete-dir") }
        set { values["incomplete-dir"] = .string(newValue) }
    }

    public var watchDir: String {
        get { string("watch-dir") }
        set { values["watch-dir"] = .string(newValue) }
    }

    /// Stop seeding at this upload ratio (Transmission writes 2 or 2.0; both read as a number).
    public var ratioLimitEnabled: Bool {
        get { bool("ratio-limit-enabled") }
        set { values["ratio-limit-enabled"] = .bool(newValue) }
    }

    public var ratioLimit: Double {
        get {
            switch values["ratio-limit"] {
            case .double(let value)?: value
            case .int(let value)?: Double(value)
            default: 2.0
            }
        }
        set { values["ratio-limit"] = .double(newValue) }
    }

    /// Stop seeding after this many minutes without uploads.
    public var idleSeedingLimitEnabled: Bool {
        get { bool("idle-seeding-limit-enabled") }
        set { values["idle-seeding-limit-enabled"] = .bool(newValue) }
    }

    public var idleSeedingLimit: Int {
        get {
            switch values["idle-seeding-limit"] {
            case .int(let value)?: value
            case .double(let value)?: Int(value)
            default: 30
            }
        }
        set { values["idle-seeding-limit"] = .int(newValue) }
    }

    public func jsonData() throws -> Data {
        try JSONSerialization.data(withJSONObject: values.mapValues(\.any),
                                   options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    public func write(configFolder: URL) throws {
        let url = configFolder.appending(path: Self.relativePath)
        try jsonData().write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// The linuxserver Transmission image rewrites `rpc-authentication-required` on every start: on when
/// the container has both `USER` and `PASS`, off otherwise. Sign-in therefore lives in `transmission.env`.
public enum TransmissionLogin {
    public static let envFile = "transmission.env"

    public struct MissingPassword: Error, CustomStringConvertible {
        public var description: String { "Enter the Transmission password to turn on sign-in." }
    }

    /// Whether the container will require sign-in with this env file.
    public static func isRequired(_ env: EnvFile) -> Bool {
        !(env["USER"] ?? "").isEmpty && !(env["PASS"] ?? "").isEmpty
    }

    /// Returns `env` with USER/PASS set (sign-in on) or removed (off). A blank `newPassword` keeps the
    /// stored one; turning sign-in on with no password anywhere throws.
    public static func updated(_ env: EnvFile, required: Bool, username: String, newPassword: String) throws -> EnvFile {
        var env = env
        guard required else {
            env["USER"] = nil
            env["PASS"] = nil
            return env
        }
        let password = newPassword.isEmpty ? (env["PASS"] ?? "") : newPassword
        guard !password.isEmpty else { throw MissingPassword() }
        env["USER"] = username.isEmpty ? "admin" : username
        env["PASS"] = password
        return env
    }
}
