import Foundation

/// Creates a config folder from the bundled defaults (settings only, built by `scripts/make-defaults.sh`).
public enum StackSeeder {
    /// Folders the default Arr root folders and Transmission paths expect under the data folder.
    public static let dataFolders = [
        "Medias/Movies", "Medias/Movies4K", "Medias/TV", "Medias/TV4K", "Medias/Anime",
        "Downloads/completed", "Downloads/incomplete", "Downloads/watch",
    ]

    /// True when the folder is missing or holds only hidden files (e.g. `.DS_Store`).
    public static func isEmpty(_ folder: URL) -> Bool {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return entries.allSatisfy { $0.hasPrefix(".") }
    }

    @discardableResult
    public static func seed(configFolder: URL, defaults: URL, dataRoot: String,
                            projectName: String = "mediastack",
                            mediaRoot: String? = nil, downloadsRoot: String? = nil) throws -> StackConfig {
        let files = FileManager.default
        // The bundled defaults leave dataRoot empty on purpose; an empty or relative root would create
        // Medias/ and Downloads/ at the filesystem root or in the working directory.
        for root in [dataRoot, mediaRoot, downloadsRoot].compactMap({ $0 }) {
            guard root.hasPrefix("/"), root != "/" else { throw SeedError("choose a data folder (got \"\(root)\")") }
        }
        guard isEmpty(configFolder) else { throw SeedError("\(configFolder.path) is not empty") }
        guard files.fileExists(atPath: defaults.appending(path: StackConfig.fileName).path) else {
            throw SeedError("no \(StackConfig.fileName) in \(defaults.path)")
        }
        try files.createDirectory(at: configFolder, withIntermediateDirectories: true)
        for entry in try files.contentsOfDirectory(atPath: defaults.path)
        where !entry.hasPrefix(".") && entry != StackConfig.fileName {
            try files.copyItem(at: defaults.appending(path: entry), to: configFolder.appending(path: entry))
        }

        var stack = try StackConfig.load(from: defaults)
        stack.projectName = projectName
        stack.dataRoot = dataRoot
        stack.mediaRoot = mediaRoot
        stack.downloadsRoot = downloadsRoot
        stack.puid = Int(getuid())
        stack.pgid = Int(getgid())
        stack.timeZone = TimeZone.current.identifier
        try stack.save(to: configFolder)
        try stack.writeCompose(to: configFolder)

        let roots: [(String, [String])] = {
            if let mr = mediaRoot, let dr = downloadsRoot {
                return [(mr, ["Medias/Movies", "Medias/Movies4K", "Medias/TV", "Medias/TV4K", "Medias/Anime"]),
                        (dr, ["Downloads/completed", "Downloads/incomplete", "Downloads/watch"])]
            }
            return [(dataRoot, dataFolders)]
        }()
        for (root, folders) in roots {
            for folder in folders {
                try files.createDirectory(atPath: "\(root)/\(folder)", withIntermediateDirectories: true)
            }
        }
        return stack
    }

}

public struct SeedError: Error, Equatable, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}
