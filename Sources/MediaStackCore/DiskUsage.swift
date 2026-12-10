import Foundation

public struct DiskUsageError: Error, Equatable, CustomStringConvertible {
    public var description: String
    public init(_ description: String) { self.description = description }
}

public struct VolumeInfo: Sendable, Equatable {
    public var name: String
    public var total: Int64?
    public var available: Int64?

    public init(name: String, total: Int64?, available: Int64?) {
        self.name = name
        self.total = total
        self.available = available
    }
}

/// Resolves a path to its volume. Injectable so unit tests never touch real disks.
public struct VolumeProbe: Sendable {
    public var probe: @Sendable (URL) -> VolumeInfo?

    public init(_ probe: @escaping @Sendable (URL) -> VolumeInfo?) { self.probe = probe }

    public static let live = VolumeProbe { url in
        // A path that does not exist yet (a freshly picked folder) still belongs to its parent's volume.
        var candidate = url
        while !FileManager.default.fileExists(atPath: candidate.path) {
            let parent = candidate.deletingLastPathComponent()
            if parent.path == candidate.path { break }
            candidate = parent
        }
        guard let values = try? candidate.resourceValues(forKeys: [
            .volumeNameKey, .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
        ]) else { return nil }
        let available = values.volumeAvailableCapacityForImportantUsage
            ?? values.volumeAvailableCapacity.map(Int64.init)
        return VolumeInfo(name: values.volumeName ?? candidate.lastPathComponent,
                          total: values.volumeTotalCapacity.map(Int64.init),
                          available: available)
    }
}

/// One distinct volume, with every stack path that lives on it.
public struct VolumeUsage: Sendable, Equatable, Identifiable {
    public var name: String
    public var total: Int64?
    public var available: Int64?
    public var paths: [String]

    public init(name: String, total: Int64?, available: Int64?, paths: [String] = []) {
        self.name = name
        self.total = total
        self.available = available
        self.paths = paths
    }

    public var id: String { name }

    /// Free space as a fraction of the volume; nil when a capacity is unknown.
    public var freeFraction: Double? {
        guard let total, let available, total > 0 else { return nil }
        return Double(available) / Double(total)
    }

    public var usedFraction: Double? { freeFraction.map { 1 - $0 } }
}

/// Size of one folder from `du`, or the reason it could not be measured.
public struct FolderSize: Sendable, Equatable, Identifiable {
    public var path: String
    public var bytes: Int64?
    /// Set when `du` failed or timed out; the UI shows this instead of a size.
    public var error: String?

    public init(path: String, bytes: Int64? = nil, error: String? = nil) {
        self.path = path
        self.bytes = bytes
        self.error = error
    }

    public var id: String { path }

    /// `du -sk` reports 1024-byte blocks.
    public static func parseKilobytes(_ output: String) -> Int64? {
        guard let first = output.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).first,
              let kilobytes = Int64(first) else { return nil }
        return kilobytes
    }
}

/// One line of `docker system df --format '{{json .}}'`.
public struct DockerDiskEntry: Sendable, Equatable, Codable {
    public var type: String
    public var totalCount: Int
    public var active: Int
    public var size: String
    public var reclaimable: String

    public init(type: String, totalCount: Int = 0, active: Int = 0, size: String = "", reclaimable: String = "") {
        self.type = type
        self.totalCount = totalCount
        self.active = active
        self.size = size
        self.reclaimable = reclaimable
    }

    private enum Keys: String, CodingKey {
        case type = "Type", typeLower = "type"
        case totalCount = "TotalCount", totalCountLower = "totalCount"
        case active = "Active", activeLower = "active"
        case size = "Size", sizeLower = "size"
        case reclaimable = "Reclaimable", reclaimableLower = "reclaimable"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        func string(_ upper: Keys, _ lower: Keys) -> String? {
            (try? container.decode(String.self, forKey: upper)) ?? (try? container.decode(String.self, forKey: lower))
        }
        func integer(_ upper: Keys, _ lower: Keys) -> Int {
            if let value = try? container.decode(Int.self, forKey: upper) { return value }
            if let value = try? container.decode(Int.self, forKey: lower) { return value }
            if let text = string(upper, lower) { return Int(text) ?? 0 }
            return 0
        }
        guard let type = string(.type, .typeLower) else {
            throw DiskUsageError("docker system df entry has no Type")
        }
        self.type = type
        totalCount = integer(.totalCount, .totalCountLower)
        active = integer(.active, .activeLower)
        size = string(.size, .sizeLower) ?? ""
        reclaimable = string(.reclaimable, .reclaimableLower) ?? ""
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        try container.encode(type, forKey: .type)
        try container.encode(totalCount, forKey: .totalCount)
        try container.encode(active, forKey: .active)
        try container.encode(size, forKey: .size)
        try container.encode(reclaimable, forKey: .reclaimable)
    }
}

public struct DockerDiskUsage: Sendable, Equatable {
    public var entries: [DockerDiskEntry]

    public init(entries: [DockerDiskEntry]) { self.entries = entries }

    public func entry(_ type: String) -> DockerDiskEntry? { entries.first { $0.type == type } }

    public var images: DockerDiskEntry? { entry("Images") }
    public var containers: DockerDiskEntry? { entry("Containers") }
    public var volumes: DockerDiskEntry? { entry("Volumes") ?? entry("Local Volumes") }
    public var buildCache: DockerDiskEntry? { entry("Build Cache") }

    public static func parse(_ output: String) throws -> DockerDiskUsage {
        var entries: [DockerDiskEntry] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            guard let data = line.data(using: .utf8) else {
                throw DiskUsageError("docker system df returned non-UTF-8 output")
            }
            do {
                entries.append(try JSONDecoder().decode(DockerDiskEntry.self, from: data))
            } catch {
                throw DiskUsageError("unexpected docker system df output: \(line)")
            }
        }
        return DockerDiskUsage(entries: entries)
    }
}

/// Volume space, folder sizes and Docker's own disk usage. Read-only.
public struct DiskUsage: Sendable {
    public var runner: any CommandRunner
    public var tools: StatusChecker.Tools
    public var volumeProbe: VolumeProbe
    public var duTimeout: Duration
    public var dockerTimeout: Duration

    public init(runner: any CommandRunner = ProcessRunner(), tools: StatusChecker.Tools = .init(),
                volumeProbe: VolumeProbe = .live,
                duTimeout: Duration = .seconds(120), dockerTimeout: Duration = .seconds(60)) {
        self.runner = runner
        self.tools = tools
        self.volumeProbe = volumeProbe
        self.duTimeout = duTimeout
        self.dockerTimeout = dockerTimeout
    }

    /// Distinct volumes for the paths, in first-seen order, with all their paths.
    public func volumes(for paths: [URL]) -> [VolumeUsage] {
        var order: [String] = []
        var byName: [String: VolumeUsage] = [:]
        for path in paths {
            guard let info = volumeProbe.probe(path) else { continue }
            if var existing = byName[info.name] {
                existing.paths.append(path.path)
                byName[info.name] = existing
            } else {
                order.append(info.name)
                byName[info.name] = VolumeUsage(name: info.name, total: info.total,
                                                available: info.available, paths: [path.path])
            }
        }
        return order.compactMap { byName[$0] }
    }

    /// `du -sk` per folder, concurrently. Failures and timeouts become error rows rather than
    /// failing the whole report: one unreadable folder must not hide the others.
    public func folderSizes(_ urls: [URL]) async -> [FolderSize] {
        await withTaskGroup(of: (Int, FolderSize).self) { group in
            for (index, url) in urls.enumerated() {
                group.addTask { (index, await self.folderSize(url)) }
            }
            var results = [FolderSize?](repeating: nil, count: urls.count)
            for await (index, size) in group { results[index] = size }
            return results.compactMap { $0 }
        }
    }

    func folderSize(_ url: URL) async -> FolderSize {
        do {
            let result = try await runner.run("/usr/bin/du", ["-sk", url.path], timeout: duTimeout)
            guard result.status == 0 else {
                let message = result.stderr.split(separator: "\n").first.map(String.init)
                    ?? "du exited \(result.status)"
                return FolderSize(path: url.path, error: message)
            }
            guard let kilobytes = FolderSize.parseKilobytes(result.stdout) else {
                return FolderSize(path: url.path, error: "unexpected du output: \(result.stdout.prefix(80))")
            }
            return FolderSize(path: url.path, bytes: kilobytes * 1024)
        } catch {
            return FolderSize(path: url.path, error: "\(error)")
        }
    }

    public func dockerDiskUsage() async throws -> DockerDiskUsage {
        let result = try await runner.run(
            tools.docker, ["system", "df", "--format", "{{json .}}"], timeout: dockerTimeout)
        guard result.status == 0 else {
            let message = result.stderr.split(separator: "\n").first.map(String.init)
                ?? "docker system df exited \(result.status)"
            throw DiskUsageError(message)
        }
        return try DockerDiskUsage.parse(result.stdout)
    }
}

/// Remembers the last day each volume was announced, across launches.
public protocol DiskUsageLedger: Sendable {
    func lastNoticeDay(for volume: String) -> String?
    func recordNoticeDay(_ day: String, for volume: String)
}

public struct UserDefaultsDiskLedger: DiskUsageLedger, @unchecked Sendable {
    private let defaults: UserDefaults
    private let key = "diskNoticeDays"

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func lastNoticeDay(for volume: String) -> String? {
        (defaults.dictionary(forKey: key) as? [String: String])?[volume]
    }

    public func recordNoticeDay(_ day: String, for volume: String) {
        var all = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        all[volume] = day
        defaults.set(all, forKey: key)
    }
}

/// Watches the stack's volumes and posts at most one low-space notification per volume per day.
public struct DiskMonitor: Sendable {
    public var usage: DiskUsage
    public var notifier: any Notifier
    public var ledger: any DiskUsageLedger
    /// Alert below this fraction of the volume's capacity (0.05 = 5 %).
    public var minimumFraction: Double
    /// Alert below this many free bytes (50 GB).
    public var minimumFreeBytes: Int64
    public var calendar: Calendar
    public var now: @Sendable () -> Date

    public init(usage: DiskUsage = DiskUsage(), notifier: any Notifier = NoNotifier(),
                ledger: any DiskUsageLedger = UserDefaultsDiskLedger(),
                minimumFraction: Double = 0.05, minimumFreeBytes: Int64 = 50_000_000_000,
                calendar: Calendar = .current, now: @escaping @Sendable () -> Date = { Date() }) {
        self.usage = usage
        self.notifier = notifier
        self.ledger = ledger
        self.minimumFraction = minimumFraction
        self.minimumFreeBytes = minimumFreeBytes
        self.calendar = calendar
        self.now = now
    }

    /// Checks the volumes behind `paths` and posts one notification per low volume per day.
    @discardableResult
    public func check(paths: [URL]) async -> [VolumeUsage] {
        let volumes = usage.volumes(for: paths)
        let day = Self.dayKey(now(), calendar: calendar)
        for volume in volumes {
            guard let available = volume.available else { continue }
            let lowFraction = volume.freeFraction.map { $0 < minimumFraction } ?? false
            let lowBytes = available < minimumFreeBytes
            guard lowFraction || lowBytes else { continue }
            guard ledger.lastNoticeDay(for: volume.name) != day else { continue }
            ledger.recordNoticeDay(day, for: volume.name)
            let free = Self.formatBytes(available)
            let total = volume.total.map(Self.formatBytes) ?? "an unknown total"
            await notifier.post(
                identifier: "disk-low.\(volume.name)",
                title: "Low disk space on \(volume.name)",
                body: "Only \(free) free of \(total). Delete or move media to free space.")
        }
        return volumes
    }

    static func dayKey(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    public static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// Runs `DiskMonitor.check` at launch and hourly without blocking the app; usable as a stored
/// property so the app can start it once (`start()`) and let it live for the session.
public final class DiskMonitorLoop: @unchecked Sendable {
    private let monitor: DiskMonitor
    private let paths: [URL]
    private let interval: Duration
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    /// Watches the config folder and every data root in the stack.
    public init(monitor: DiskMonitor = DiskMonitor(), configFolder: URL, stack: StackConfig?,
                interval: Duration = .seconds(3600)) {
        self.monitor = monitor
        var paths = [configFolder]
        if let stack {
            paths.append(URL(fileURLWithPath: stack.dataRoot))
            if let mediaRoot = stack.mediaRoot { paths.append(URL(fileURLWithPath: mediaRoot)) }
            if let downloadsRoot = stack.downloadsRoot { paths.append(URL(fileURLWithPath: downloadsRoot)) }
        }
        self.paths = paths
        self.interval = interval
    }

    public func start() {
        lock.lock()
        defer { lock.unlock() }
        guard task == nil else { return }
        let (monitor, paths, interval) = (self.monitor, self.paths, self.interval)
        task = Task {
            while !Task.isCancelled {
                await monitor.check(paths: paths)
                try? await Task.sleep(for: interval)
            }
        }
    }

    public func stop() {
        lock.withLock {
            task?.cancel()
            task = nil
        }
    }
}
