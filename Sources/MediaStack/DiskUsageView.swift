import AppKit
import MediaStackCore
import SwiftUI

enum ControlPanelItem {
    /// Synthetic Control Panel selection for the Disk page; service ids are never this.
    static let disk = "__disk"
}

/// State for the Disk page: volume space, folder sizes (on demand) and Docker's usage.
@MainActor @Observable
final class DiskModel {
    let configFolder: URL
    private(set) var stack: StackConfig?
    private(set) var volumes: [VolumeUsage] = []
    private(set) var docker: DockerDiskUsage?
    private(set) var dockerError: String?
    private(set) var sizes: [String: FolderSize] = [:]
    private(set) var computingSizes = false
    private(set) var hasSizes = false
    private(set) var loadedDocker = false

    private let usage = DiskUsage()

    static let lowFraction = 0.05
    static let lowBytes: Int64 = 50_000_000_000

    init(configFolder: URL? = nil) {
        let folder = configFolder ?? Self.resolveConfigFolder()
        self.configFolder = folder
        stack = try? StackConfig.load(from: folder)
        refreshVolumes()
    }

    /// `--config <folder>` wins so a throwaway instance shows its own stack.
    static func resolveConfigFolder() -> URL {
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "--config"), arguments.indices.contains(index + 1) {
            return URL(fileURLWithPath: arguments[index + 1])
        }
        return ConfigLocation.stored ?? ConfigLocation.fallback
    }

    // MARK: Paths

    var mediasFolder: URL? {
        guard let stack else { return nil }
        if let mediaRoot = stack.mediaRoot { return URL(fileURLWithPath: mediaRoot) }
        return URL(fileURLWithPath: stack.dataRoot).appending(path: "Medias")
    }

    var downloadsFolder: URL? {
        guard let stack else { return nil }
        if let downloadsRoot = stack.downloadsRoot { return URL(fileURLWithPath: downloadsRoot) }
        return URL(fileURLWithPath: stack.dataRoot).appending(path: "Downloads")
    }

    var volumePaths: [URL] {
        var paths = [configFolder]
        if let stack { paths.append(URL(fileURLWithPath: stack.dataRoot)) }
        if let mediasFolder { paths.append(mediasFolder) }
        if let downloadsFolder { paths.append(downloadsFolder) }
        return paths
    }

    var mediaSubfolders: [URL] { Self.subfolders(of: mediasFolder) }
    var downloadSubfolders: [URL] { Self.subfolders(of: downloadsFolder) }

    private static func subfolders(of root: URL?) -> [URL] {
        guard let root else { return [] }
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        let folders = contents.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
        return folders.isEmpty ? [root] : folders.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    // MARK: Loading

    func refreshVolumes() {
        volumes = usage.volumes(for: volumePaths)
    }

    func refresh() async {
        refreshVolumes()
        do {
            docker = try await usage.dockerDiskUsage()
            dockerError = nil
        } catch {
            docker = nil
            dockerError = "\(error)"
        }
        loadedDocker = true
    }

    /// `du` can take minutes on a large library, so this only runs when the user asks.
    func computeSizes() async {
        guard !computingSizes else { return }
        computingSizes = true
        defer { computingSizes = false }
        let results = await usage.folderSizes(mediaSubfolders + downloadSubfolders)
        var updated: [String: FolderSize] = [:]
        for result in results { updated[result.path] = result }
        sizes = updated
        hasSizes = true
    }

    func size(for url: URL) -> FolderSize? { sizes[url.path] }
}

struct DiskUsageView: View {
    @State private var model = DiskModel()

    var body: some View {
        Form {
            volumesSection
            dockerSection
            foldersSection
        }
        .formStyle(.grouped)
        .navigationTitle("Disk")
        .toolbar {
            Button { Task { await model.refresh() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .help("Re-read volume space and Docker usage")
        }
        .task { await model.refresh() }
    }

    // MARK: Volumes

    private var volumesSection: some View {
        Section("Volumes") {
            if model.volumes.isEmpty {
                Text("Could not read volume information for \(model.configFolder.path).")
                    .foregroundStyle(.secondary)
            }
            ForEach(model.volumes) { volume in
                VolumeRow(volume: volume)
            }
        }
    }

    // MARK: Folders

    private var foldersSection: some View {
        Section {
            if model.stack == nil {
                Text("No stack settings in \(model.configFolder.path); folder sizes are unavailable.")
                    .foregroundStyle(.secondary)
            } else {
                folderRows("Medias", folders: model.mediaSubfolders)
                folderRows("Downloads", folders: model.downloadSubfolders)
            }
        } header: {
            HStack {
                Text("Folders")
                Spacer()
                if model.computingSizes {
                    ProgressView().controlSize(.small)
                }
                Button(model.hasSizes ? "Recalculate Sizes" : "Calculate Sizes") {
                    Task { await model.computeSizes() }
                }
                .disabled(model.computingSizes || model.stack == nil)
                .help("Runs du on each folder; large libraries can take a while")
            }
        } footer: {
            Text(model.hasSizes
                 ? "Sizes are measured on disk with du; they include every file below each folder."
                 : "Sizes are not calculated automatically: du can be slow on a large library.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func folderRows(_ title: String, folders: [URL]) -> some View {
        if folders.isEmpty {
            LabeledContent(title, value: "folder not found")
                .foregroundStyle(.secondary)
        } else {
            ForEach(folders, id: \.path) { folder in
                LabeledContent(folder.lastPathComponent) {
                    if let size = model.size(for: folder) {
                        if let error = size.error {
                            Text(error).foregroundStyle(.orange).lineLimit(1)
                        } else {
                            Text(DiskMonitor.formatBytes(size.bytes ?? 0)).monospacedDigit()
                        }
                    } else {
                        Text(model.hasSizes ? "–" : "not calculated").foregroundStyle(.secondary)
                    }
                }
                .help(folder.path)
            }
        }
    }

    // MARK: Docker

    @ViewBuilder private var dockerSection: some View {
        Section("Docker") {
            if let error = model.dockerError {
                Text(error).foregroundStyle(.orange)
            } else if let docker = model.docker {
                dockerRow("Images", entry: docker.images)
                dockerRow("Containers", entry: docker.containers)
                dockerRow("Volumes", entry: docker.volumes)
                dockerRow("Build cache", entry: docker.buildCache)
            } else if !model.loadedDocker {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Reading docker system df…").foregroundStyle(.secondary)
                }
            }
        }
    }

    private func dockerRow(_ title: String, entry: DockerDiskEntry?) -> some View {
        LabeledContent(title) {
            if let entry {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(entry.size.isEmpty ? "–" : entry.size).monospacedDigit()
                    Text("\(entry.active) of \(entry.totalCount) active · \(entry.reclaimable) reclaimable")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("–").foregroundStyle(.secondary)
            }
        }
    }
}

private struct VolumeRow: View {
    let volume: VolumeUsage

    private var isLow: Bool {
        if let fraction = volume.freeFraction, fraction < DiskModel.lowFraction { return true }
        if let available = volume.available, available < DiskModel.lowBytes { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(volume.name, systemImage: "internaldrive")
                    .font(.callout.weight(.medium))
                Spacer()
                if let free = volume.available, let total = volume.total {
                    Text("\(DiskMonitor.formatBytes(free)) free of \(DiskMonitor.formatBytes(total))")
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(isLow ? Color.red : Color.secondary)
                } else {
                    Text("capacity unknown").font(.callout).foregroundStyle(.secondary)
                }
            }
            if let used = volume.usedFraction {
                ProgressView(value: used)
                    .tint(isLow ? .red : .accentColor)
            }
            Text(volume.paths.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
        }
        .padding(.vertical, 2)
    }
}
