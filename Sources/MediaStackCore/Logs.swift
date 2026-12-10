import Foundation

public struct LogError: Error, Equatable, CustomStringConvertible {
    public var description: String
    public init(_ description: String) { self.description = description }
}

/// Removes credentials from log lines before they reach the UI.
///
/// Docker logs routinely contain API keys, Telegram bot tokens, transmitted Authorization
/// headers and Unpackerr's one-time UI password. Nothing is redacted that is useful for
/// diagnosing a service: only secrets and long opaque hashes.
public enum LogRedactor {
    private struct Rule {
        var regex: NSRegularExpression
        var template: String
    }

    // NSRegularExpression is immutable and documented thread-safe; the array is built once.
    private static let rules: [Rule] = [
        // Telegram bot tokens: 6+ digit bot id, colon, 30+ characters.
        Rule(regex: try! NSRegularExpression(pattern: #"\b\d{6,}:[A-Za-z0-9_-]{30,}\b"#), template: "<redacted>"),
        // Unpackerr prints a one-time UI password ("Generated temporary UI password for user admin: VALUE"):
        // redact the value after the first ':'/'=' following the phrase, whatever words sit in between.
        Rule(regex: try! NSRegularExpression(pattern: #"(temporary\s+ui\s+password\b[^:=\n]*[:=]\s*)\S+"#,
                                             options: [.caseInsensitive]),
             template: "$1<redacted>"),
        // `apikey=…`, `api_key: …`, `X-Api-Key: …`, `token=…` (also inside URLs).
        Rule(regex: try! NSRegularExpression(pattern: #"((?:x-api-key|api[_-]?key|apikey|token)\s*[:=]\s*["']?)[^\s"'&,;]+"#,
                                             options: [.caseInsensitive]),
             template: "$1<redacted>"),
        Rule(regex: try! NSRegularExpression(pattern: #"(\bbearer\s+)[A-Za-z0-9._~+/=-]+"#,
                                             options: [.caseInsensitive]),
             template: "$1<redacted>"),
        // Opaque hashes: MD5/SHA-1/SHA-256 digests and infohashes are 32+ hex characters.
        Rule(regex: try! NSRegularExpression(pattern: #"\b[0-9a-fA-F]{32,}\b"#), template: "<redacted>"),
    ]

    public static func redact(_ line: String) -> String {
        var text = line
        for rule in rules {
            text = rule.regex.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: rule.template)
        }
        return text
    }
}

/// Reads the tail of a service's log. Containers use `docker logs`; Plex (a native app) uses its
/// log files from `ServiceDefinition.logs`.
public struct ServiceLogReader: Sendable {
    public var runner: any CommandRunner
    public var tools: StatusChecker.Tools
    public var timeout: Duration
    /// Returns the last lines of a log file, or nil when it cannot be read.
    public var fileTail: @Sendable (String, Int) -> [String]?

    public init(runner: any CommandRunner = ProcessRunner(), tools: StatusChecker.Tools = .init(),
                timeout: Duration = .seconds(20),
                fileTail: @escaping @Sendable (String, Int) -> [String]? = { path, lines in
                    ServiceLogReader.lastLines(ofFile: path, count: lines)
                }) {
        self.runner = runner
        self.tools = tools
        self.timeout = timeout
        self.fileTail = fileTail
    }

    /// The newest `lines` lines, oldest first (newest at the end), with secrets redacted.
    public func tail(_ service: ServiceDefinition, lines: Int) async throws -> [String] {
        let count = max(1, lines)
        let raw: [String]
        switch service.kind {
        case .container(let name, _, _, _):
            let result = try await runner.run(
                tools.docker, ["logs", "--tail", "\(count)", "--timestamps", name], timeout: timeout)
            guard result.status == 0 else {
                let message = Self.firstLine(result.stderr) ?? Self.firstLine(result.stdout) ?? "exit status \(result.status)"
                throw LogError("docker logs \(name): \(message)")
            }
            // Docker keeps the streams apart at the pipe level; return each in its own order.
            var merged = Self.lines(result.stdout) + Self.lines(result.stderr)
            if merged.count > count { merged = Array(merged.suffix(count)) }
            raw = merged
        case .app:
            var found: [String]?
            for path in service.logs {
                if let tail = fileTail(path, count) { found = tail; break }
            }
            guard let found else { throw LogError("no readable log file for \(service.name)") }
            raw = found
        }
        return raw.map(LogRedactor.redact)
    }

    private static func lines(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    private static func firstLine(_ text: String) -> String? {
        text.split(separator: "\n").first.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// Reads only the end of a large log file. Returns nil when the file does not exist or cannot
    /// be read; a tail of a file that grew while reading is only as exact as the file system allows.
    public static func lastLines(ofFile path: String, count: Int, maxBytes: Int = 16 << 20) -> [String]? {
        guard count > 0, let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        do {
            let size = try handle.seekToEnd()
            let readSize = min(size, UInt64(maxBytes))
            try handle.seek(toOffset: size - readSize)
            let data = try handle.read(upToCount: Int(readSize)) ?? Data()
            var text = String(decoding: data, as: UTF8.self)
            if readSize < size, let newline = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: newline)...])
            }
            var all = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            while all.last?.isEmpty == true { all.removeLast() }
            return Array(all.suffix(count))
        } catch {
            return nil
        }
    }
}
