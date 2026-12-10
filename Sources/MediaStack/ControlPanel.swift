import AppKit
import MediaStackCore
import SwiftUI

struct ControlPanel: View {
    static let windowID = "control-panel"

    @Bindable var store: ServiceStore
    @Environment(\.openSettings) private var openSettings
    @State private var confirmingStopAll = false
    @State private var confirmingUpdateAll = false
    @State private var confirmingUpdate: String?

    var body: some View {
        NavigationSplitView {
            List(selection: $store.selection) {
                ForEach(ServiceGroup.allCases, id: \.self) { group in
                    let members = store.services.filter { $0.group == group }
                    if !members.isEmpty {
                        Section(group.title) {
                            ForEach(members) { service in
                                ServiceRow(service: service, status: store.statuses[service.id],
                                           update: store.updates[service.id],
                                           updating: store.updating.contains(service.id))
                                    .tag(service.id)
                            }
                        }
                    }
                }
                Section {
                    Label("Disk", systemImage: "internaldrive")
                        .tag(ControlPanelItem.disk)
                }
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 240)
        } detail: {
            if store.selection == ControlPanelItem.disk {
                DiskUsageView()
            } else if let id = store.selection, let service = store.services.first(where: { $0.id == id }) {
                ServiceDetail(service: service, status: store.statuses[id], busy: store.busy.contains(id),
                              update: store.updates[id], updating: store.updating.contains(id),
                              updateLog: store.updateLogs[id] ?? []) { action in
                    Task { await store.perform(action, on: id) }
                } requestUpdate: {
                    confirmingUpdate = id
                }
            } else {
                ContentUnavailableView("Select a service", systemImage: "server.rack")
            }
        }
        .toolbar {
            ToolbarItemGroup {
                Button { Task { await store.performAll(.start) } } label: { Label("Start All", systemImage: "play.fill") }
                Button { confirmingStopAll = true } label: { Label("Stop All", systemImage: "stop.fill") }
                Button { Task { await store.refresh() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                Button { Task { await store.checkForUpdates() } } label: {
                    Label("Check for Updates", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(store.checkingForUpdates)
                .help(store.lastUpdateCheck.map { "Last checked \($0.formatted(.relative(presentation: .named)))" }
                      ?? "Not checked yet")
                if !store.servicesWithUpdates.isEmpty {
                    Button { confirmingUpdateAll = true } label: {
                        Label("Update All (\(store.servicesWithUpdates.count))", systemImage: "arrow.down.circle.fill")
                    }
                    .disabled(!store.updating.isEmpty)
                }
                Button {
                    openSettings()
                    NSApp.activate(ignoringOtherApps: true)
                } label: {
                    Label("Settings…", systemImage: "gearshape")
                }
                .help("Stack, folder, tunnel and connection settings")
            }
        }
        .confirmationDialog("Stop all services?", isPresented: $confirmingStopAll) {
            Button("Stop All", role: .destructive) { Task { await store.performAll(.stop) } }
        } message: {
            Text("Downloads, imports and streams in progress will be interrupted.")
        }
        .confirmationDialog("Update \(store.servicesWithUpdates.count) services?", isPresented: $confirmingUpdateAll) {
            Button("Update All") { Task { await store.updateAll() } }
        } message: {
            Text(store.servicesWithUpdates.map(\.name).joined(separator: ", ")
                 + "\n\nEach service is stopped, updated and restarted in turn. A service that is not healthy after its update is rolled back.")
        }
        .confirmationDialog(updateTitle, isPresented: Binding(get: { confirmingUpdate != nil },
                                                             set: { if !$0 { confirmingUpdate = nil } })) {
            Button("Update") {
                if let id = confirmingUpdate { Task { await store.update(id) } }
            }
        } message: {
            Text("The service is stopped during the update. If it is not healthy afterwards, the previous version is restored.")
        }
        .alert("Action failed", isPresented: Binding(get: { store.lastError != nil },
                                                     set: { if !$0 { store.lastError = nil } })) {
            Button("OK") { store.lastError = nil }
        } message: {
            Text(store.lastError ?? "")
        }
        .onAppear {
            // `--select <serviceID|__disk>` exists so the Control Panel can be screenshotted
            // on a given page without UI scripting (like `--settings-tab` for Settings).
            let arguments = ProcessInfo.processInfo.arguments
            if let index = arguments.firstIndex(of: "--select"), arguments.indices.contains(index + 1) {
                store.selection = arguments[index + 1]
            } else if store.selection == nil {
                store.selection = store.services.first?.id
            }
        }
    }

    private var updateTitle: String {
        guard let id = confirmingUpdate, let service = store.services.first(where: { $0.id == id }) else { return "Update?" }
        let info = store.updates[id]
        return "Update \(service.name) to \(info?.available ?? "the latest version")?"
    }
}

struct ServiceRow: View {
    var service: ServiceDefinition
    var status: ServiceStatus?
    var update: UpdateInfo?
    var updating: Bool

    var body: some View {
        HStack(spacing: 8) {
            StatusDot(state: status?.state ?? .unknown)
            Text(service.name)
            Spacer()
            if updating {
                ProgressView().controlSize(.small)
            } else if update?.updateAvailable == true {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(.orange)
                    .help("Update available: \(update?.available ?? "new image")")
            }
            if let version = status?.version {
                Text(version).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}

struct ServiceDetail: View {
    var service: ServiceDefinition
    var status: ServiceStatus?
    var busy: Bool
    var update: UpdateInfo?
    var updating: Bool
    var updateLog: [String]
    var act: (ServiceAction) -> Void
    var requestUpdate: () -> Void
    @Environment(\.openURL) private var openURL
    @State private var showingLogs = false

    var body: some View {
        let state = status?.state ?? .unknown
        let up = state == .running || state == .starting || state == .degraded
        Form {
            Section {
                LabeledContent("State") {
                    HStack(spacing: 6) {
                        StatusDot(state: state)
                        Text(state.title)
                        if busy { ProgressView().controlSize(.small) }
                    }
                }
                if let detail = status?.detail, !detail.isEmpty {
                    LabeledContent("Detail", value: detail)
                }
                LabeledContent("Version", value: status?.version ?? "–")
                LabeledContent("PID", value: status?.pid.map(String.init) ?? "–")
                LabeledContent("Uptime") {
                    if let started = status?.startedAt {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            Text(formatUptime(context.date.timeIntervalSince(started)))
                        }
                    } else {
                        Text("–")
                    }
                }
                LabeledContent("Port", value: service.port.map { "\($0)" + (status?.portListening == false ? " (closed)" : "") } ?? "–")
                LabeledContent("Managed by", value: service.kind.summary)
                if let webURL = service.webURL {
                    LabeledContent("Web UI") { Link(webURL.absoluteString, destination: webURL) }
                }
            }
            Section {
                HStack {
                    Button("Start") { act(.start) }.disabled(busy || up)
                    Button("Stop") { act(.stop) }.disabled(busy || !up)
                    Button("Restart") { act(.restart) }.disabled(busy)
                    Button("Logs") { showingLogs = true }
                    Spacer()
                    if let webURL = service.webURL {
                        Button("Open Web UI") { openURL(webURL) }
                    }
                }
            }
            if service.updater != nil {
                updatesSection
            }
        }
        .formStyle(.grouped)
        .navigationTitle(service.name)
        .sheet(isPresented: $showingLogs) {
            ServiceLogsView(service: service)
        }
        .onAppear {
            // `--open-logs <serviceID>` opens the log sheet for a verification screenshot.
            let arguments = ProcessInfo.processInfo.arguments
            if let index = arguments.firstIndex(of: "--open-logs"), arguments.indices.contains(index + 1),
               arguments[index + 1] == service.id {
                showingLogs = true
            }
        }
    }

    @ViewBuilder private var updatesSection: some View {
        Section("Updates") {
            LabeledContent("Installed", value: update?.installed ?? status?.version ?? "–")
            LabeledContent("Upstream") {
                HStack(spacing: 6) {
                    Text(update?.available ?? (update == nil ? "not checked yet" : "–"))
                    if let url = update?.releaseURL {
                        Link(destination: url) { Image(systemName: "arrow.up.right.square") }.help("Release notes")
                    }
                }
            }
            if let digest = update?.remoteDigest {
                LabeledContent("Upstream image", value: String(digest.prefix(19)) + "…")
            }
            if let checked = update?.checkedAt {
                LabeledContent("Checked", value: checked.formatted(.relative(presentation: .named)))
            }
            if let note = update?.note {
                LabeledContent("Updates", value: note)
            }
            if let error = update?.error {
                LabeledContent("Check failed", value: error).foregroundStyle(.red)
            }
            HStack {
                if updating {
                    ProgressView().controlSize(.small)
                    Text("Updating…").foregroundStyle(.secondary)
                } else if update?.updateAvailable == true {
                    Label("Update available", systemImage: "arrow.down.circle.fill").foregroundStyle(.orange)
                } else if update != nil, update?.error == nil, update?.note == nil {
                    Label("Up to date", systemImage: "checkmark.circle").foregroundStyle(.green)
                }
                Spacer()
                Button(update?.available.map { "Update to \($0)" } ?? "Update") { requestUpdate() }
                    .disabled(busy || updating || update?.updateAvailable != true)
            }
            if !updateLog.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(Array(updateLog.enumerated()), id: \.offset) { index, line in
                                Text(line).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading).id(index)
                            }
                        }
                    }
                    .frame(minHeight: 120, maxHeight: 220)
                    .onChange(of: updateLog.count) { _, count in proxy.scrollTo(count - 1, anchor: .bottom) }
                }
            }
        }
    }
}

extension ServiceKind {
    var summary: String {
        switch self {
        case .container(let name, _, _, let project): "Docker · \(project)/\(name)"
        case .app(let bundleID): "app · \(bundleID)"
        }
    }
}

