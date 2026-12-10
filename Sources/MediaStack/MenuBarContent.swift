import AppKit
import MediaStackCore
import SwiftUI

struct MenuBarContent: View {
    var store: ServiceStore
    var appUpdate: AppUpdateController
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(store.services) { service in
                let state = store.statuses[service.id]?.state ?? .unknown
                let busy = store.busy.contains(service.id)
                HStack(spacing: 8) {
                    StatusDot(state: state)
                    Text(service.name)
                    Spacer(minLength: 16)
                    if busy {
                        ProgressView().controlSize(.small)
                    } else {
                        if let update = store.updates[service.id], update.updateAvailable {
                            Image(systemName: "arrow.down.circle.fill").foregroundStyle(.orange)
                                .help("Update available: \(update.available ?? "new image")")
                        }
                        let up = state == .running || state == .starting || state == .degraded
                        Button {
                            Task { await store.perform(up ? .stop : .start, on: service.id) }
                        } label: {
                            Image(systemName: up ? "stop.fill" : "play.fill")
                        }
                        .help(up ? "Stop \(service.name)" : "Start \(service.name)")
                    }
                    if let webURL = service.webURL {
                        Button { openURL(webURL) } label: { Image(systemName: "safari") }
                            .help("Open \(service.name) web UI")
                    }
                }
                .buttonStyle(.borderless)
            }
            if let error = store.lastError {
                Text(error).font(.caption).foregroundStyle(.red).lineLimit(3)
            }
            if !store.servicesWithUpdates.isEmpty {
                Divider()
                HStack {
                    Label("\(store.servicesWithUpdates.count) update(s) available", systemImage: "arrow.down.circle.fill")
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Update All") { confirmUpdateAll() }.disabled(!store.updating.isEmpty)
                }
            }
            if let release = appUpdate.availableUpdate {
                Divider()
                HStack {
                    if let phase = appUpdate.phase {
                        ProgressView().controlSize(.small)
                        Text("MediaStack \(release.version): \(phase.title)").foregroundStyle(.secondary)
                    } else {
                        Button("Update MediaStack to \(release.version)…") { appUpdate.confirmAndInstall() }
                    }
                    Spacer()
                }
                if let error = appUpdate.installError {
                    Text(error).font(.caption).foregroundStyle(.red).lineLimit(3)
                }
            }
            Divider()
            HStack {
                Button("Start All") { Task { await store.performAll(.start) } }
                Button("Stop All") { confirmStopAll() }
                Spacer()
                Button("Control Panel") {
                    openWindow(id: ControlPanel.windowID)
                    NSApp.activate()
                }
                Button("Disk…") {
                    store.selection = ControlPanelItem.disk
                    openWindow(id: ControlPanel.windowID)
                    NSApp.activate()
                }
                Button("Settings…") {
                    openSettings()
                    NSApp.activate(ignoringOtherApps: true)
                }
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(12)
        .frame(width: 380)
    }

    /// The menu-bar window cannot host a SwiftUI confirmation dialog reliably; use an alert.
    private func confirmStopAll() {
        let alert = NSAlert()
        alert.messageText = "Stop all services?"
        alert.informativeText = "Downloads, imports and streams in progress will be interrupted."
        alert.addButton(withTitle: "Stop All")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await store.performAll(.stop) }
    }

    private func confirmUpdateAll() {
        let alert = NSAlert()
        alert.messageText = "Update \(store.servicesWithUpdates.count) services?"
        alert.informativeText = store.servicesWithUpdates.map(\.name).joined(separator: ", ")
            + "\n\nEach service is stopped, updated and restarted in turn. A service that is not healthy after its update is rolled back."
        alert.addButton(withTitle: "Update All")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await store.updateAll() }
    }
}

