import Foundation

public struct EnvFile: Sendable, Equatable {
    private enum Line: Sendable, Equatable {
        case blank
        case comment(String)
        case entry(key: String, value: String)
        case raw(String)
    }

    private var lines: [Line]

    public init(text: String) {
        var parsed: [Line] = []
        var components = text.components(separatedBy: "\n")
        if components.last == "" { components.removeLast() }
        for line in components {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                parsed.append(.blank)
            } else if trimmed.hasPrefix("#") {
                parsed.append(.comment(line))
            } else if let eq = line.firstIndex(of: "=") {
                let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
                var value = String(line[line.index(after: eq)...])
                if value.count >= 2 {
                    let first = value.first!, last = value.last!
                    if (first == "\"" && last == "\"") || (first == "'" && last == "'") {
                        value = String(value.dropFirst().dropLast())
                    }
                }
                parsed.append(.entry(key: key, value: value))
            } else {
                parsed.append(.raw(line))
            }
        }
        self.lines = parsed
    }

    public static func load(_ url: URL) throws -> EnvFile {
        let text = try String(contentsOf: url, encoding: .utf8)
        return EnvFile(text: text)
    }

    public var text: String {
        var out = ""
        for line in lines {
            switch line {
            case .blank: out += "\n"
            case .comment(let s): out += s + "\n"
            case .entry(let k, let v): out += "\(k)=\(quote(v))\n"
            case .raw(let s): out += s + "\n"
            }
        }
        if out.isEmpty { out = "\n" }
        if !out.hasSuffix("\n") { out += "\n" }
        return out
    }

    private func quote(_ value: String) -> String {
        if value.contains(" ") || value.contains("#") {
            return "\"\(value)\""
        }
        return value
    }

    public subscript(key: String) -> String? {
        get {
            for line in lines {
                if case .entry(let k, let v) = line, k == key { return v }
            }
            return nil
        }
        set {
            if newValue == nil {
                lines.removeAll { if case .entry(let k, _) = $0 { return k == key } ; return false }
                return
            }
            let newVal = newValue!
            var found = false
            for i in lines.indices {
                if case .entry(let k, _) = lines[i], k == key {
                    lines[i] = .entry(key: key, value: newVal)
                    found = true
                    break
                }
            }
            if !found {
                lines.append(.entry(key: key, value: newVal))
            }
            var seen = false
            lines = lines.filter { line in
                guard case .entry(let k, _) = line, k == key else { return true }
                if seen { return false }
                seen = true
                return true
            }
        }
    }

    public var keys: [String] {
        lines.compactMap { if case .entry(let k, _) = $0 { return k } ; return nil }
    }

    public func write(to url: URL) throws {
        let data = Data(text.utf8)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
