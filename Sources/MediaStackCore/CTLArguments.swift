import Foundation

/// Parsed `mediastackctl` command line.
public struct CTLArguments: Sendable, Equatable {
    public static let commands = ["status", "updates", "update", "compose", "init", "add", "connections", "portmap",
                                  "telegram-bot", "wire"]

    public var command: String
    public var configFolder: URL?
    public var json = false
    public var force = false
    public var fix = false
    public var apply = false
    /// `init --fresh`: a new stack without bundled defaults (generated keys, wired by `wire`).
    public var fresh = false
    /// Service id (`update`), preset (`add`) or bot (`telegram-bot`).
    public var target: String?
    public var dataRoot: String?
    public var defaultsFolder: URL?
    public var projectName = "mediastack"

    public init(command: String) { self.command = command }

    /// nil = invalid (print usage).
    public static func parse(_ arguments: [String]) -> CTLArguments? {
        var arguments = arguments[...]
        var command: String?
        var parsed = CTLArguments(command: "")
        func value() -> String? { arguments.isEmpty ? nil : arguments.removeFirst() }
        while let argument = arguments.first {
            arguments.removeFirst()
            switch argument {
            case "--json": parsed.json = true
            case "--force": parsed.force = true
            case "--fix": parsed.fix = true
            case "--apply": parsed.apply = true
            case "--fresh": parsed.fresh = true
            case "--config":
                guard let path = value() else { return nil }
                parsed.configFolder = URL(fileURLWithPath: path)
            case "--data":
                guard let path = value() else { return nil }
                parsed.dataRoot = path
            case "--defaults":
                guard let path = value() else { return nil }
                parsed.defaultsFolder = URL(fileURLWithPath: path)
            case "--project":
                guard let name = value() else { return nil }
                parsed.projectName = name
            case let word where command == nil && commands.contains(word):
                command = word
            default:
                guard ["update", "add", "telegram-bot"].contains(command), parsed.target == nil,
                      !argument.hasPrefix("-") else { return nil }
                if command == "telegram-bot", TelegramBot(rawValue: argument) == nil { return nil }
                parsed.target = argument
            }
        }
        guard let command else { return nil }
        parsed.command = command
        return parsed
    }
}
