import Foundation

/// Numeric version for comparing upstream releases with what is installed.
/// Accepts the shapes the stack produces: `v3.5.2`, `7.1.2.11038`, `4.1.5 (004527f8d1)`,
/// `1.43.6.11212-fa660d0cd`, `1.43.6.11212,fa660d0cd`, Homebrew revisions `4.1.5_1`.
public struct VersionNumber: Comparable, Sendable, CustomStringConvertible {
    public let components: [Int]

    public init?(_ text: String) {
        var trimmed = Substring(text.trimmingCharacters(in: .whitespaces))
        if trimmed.first == "v" || trimmed.first == "V" { trimmed = trimmed.dropFirst() }
        let numeric = trimmed.prefix { $0.isNumber || $0 == "." || $0 == "_" }
        let parts = numeric.split(whereSeparator: { $0 == "." || $0 == "_" }).compactMap { Int($0) }
        guard !parts.isEmpty else { return nil }
        components = parts
    }

    public var description: String { components.map(String.init).joined(separator: ".") }

    public static func < (lhs: VersionNumber, rhs: VersionNumber) -> Bool {
        for index in 0..<max(lhs.components.count, rhs.components.count) {
            let l = index < lhs.components.count ? lhs.components[index] : 0
            let r = index < rhs.components.count ? rhs.components[index] : 0
            if l != r { return l < r }
        }
        return false
    }

    public static func == (lhs: VersionNumber, rhs: VersionNumber) -> Bool { !(lhs < rhs) && !(rhs < lhs) }
}
