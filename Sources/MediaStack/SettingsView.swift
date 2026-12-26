import AppKit
import MediaStackCore
import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case general, folders, services, telegram, tunnel, transmission, flaresolverr, connections

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "General"
        case .folders: "Folders"
        case .services: "Services"
        case .telegram: "Telegram"
        case .tunnel: "Tunnel"
        case .transmission: "Transmission"
        case .flaresolverr: "FlareSolverr"
        case .connections: "Connections"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .folders: "folder"
        case .services: "shippingbox"
        case .telegram: "paperplane"
        case .tunnel: "cloud"
        case .transmission: "arrow.up.arrow.down"
        case .flaresolverr: "flame"
        case .connections: "point.3.connected.trianglepath.dotted"
        }
    }

    /// `--settings-tab <raw>` exists so a test instance can open a given tab without UI scripting.
    /// `teleseerr` (the tab's former name) still opens the Telegram tab.
    static var launchSelection: SettingsTab {
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "--settings-tab"),
           arguments.indices.contains(index + 1),
           let tab = SettingsTab(rawValue: arguments[index + 1] == "teleseerr" ? "telegram" : arguments[index + 1]) {
            return tab
        }
        return .folders
    }
}

struct SettingsWindow: View {
    @Bindable var model: SettingsModel
    @State private var selection: SettingsTab = .launchSelection

    var body: some View {
        VStack(spacing: 0) {
            if model.stack == nil {
                ContentUnavailableView("Settings unavailable", systemImage: "exclamationmark.triangle",
                                       description: Text(model.loadIssues.first ?? "Cannot load the stack settings."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TabView(selection: $selection) {
                    GeneralSettings(model: model)
                        .tabItem { Label(SettingsTab.general.title, systemImage: SettingsTab.general.symbol) }
                        .tag(SettingsTab.general)
                    FoldersSettings(model: model)
                        .tabItem { Label(SettingsTab.folders.title, systemImage: SettingsTab.folders.symbol) }
                        .tag(SettingsTab.folders)
                    ServicesSettings(model: model)
                        .tabItem { Label(SettingsTab.services.title, systemImage: SettingsTab.services.symbol) }
                        .tag(SettingsTab.services)
                    TelegramSettingsView(model: model)
                        .tabItem { Label(SettingsTab.telegram.title, systemImage: SettingsTab.telegram.symbol) }
                        .tag(SettingsTab.telegram)
                    TunnelSettings(model: model)
                        .tabItem { Label(SettingsTab.tunnel.title, systemImage: SettingsTab.tunnel.symbol) }
                        .tag(SettingsTab.tunnel)
                    TransmissionSettingsView(model: model)
                        .tabItem { Label(SettingsTab.transmission.title, systemImage: SettingsTab.transmission.symbol) }
                        .tag(SettingsTab.transmission)
                    FlareSolverrSettingsView(model: model)
                        .tabItem { Label(SettingsTab.flaresolverr.title, systemImage: SettingsTab.flaresolverr.symbol) }
                        .tag(SettingsTab.flaresolverr)
                    ConnectionsSettings(model: model)
                        .tabItem { Label(SettingsTab.connections.title, systemImage: SettingsTab.connections.symbol) }
                        .tag(SettingsTab.connections)
                }
                .padding([.horizontal, .top], 8)
            }
            SettingsStatusBar(model: model)
        }
        .frame(minWidth: 900, minHeight: 560)
        .onAppear {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
        }
        .onDisappear {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(100))
                if !NSApp.windows.contains(where: { $0.isVisible && !($0 is NSPanel) }) {
                    NSApp.setActivationPolicy(.accessory)
                }
            }
        }
        .sheet(item: $model.pendingFolderChange) { change in
            FolderChangeSheet(change: change, model: model)
        }
    }
}

// MARK: - Status bar and log

struct SettingsStatusBar: View {
    var model: SettingsModel

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                if model.busy || model.checkingConnections {
                    ProgressView().controlSize(.small)
                }
                Text(model.errorText ?? model.status ?? "Ready")
                    .font(.callout)
                    .foregroundStyle(model.errorText == nil ? Color.secondary : Color.red)
                    .lineLimit(2)
                    .textSelection(.enabled)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            if !model.log.isEmpty {
                LiveLog(lines: model.log)
            }
        }
    }
}

struct LiveLog: View {
    var lines: [String]

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(index)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
            }
            .frame(height: 92)
            .background(Color(nsColor: .textBackgroundColor).opacity(0.6))
            .onChange(of: lines.count) { _, count in
                guard count > 0 else { return }
                withAnimation { proxy.scrollTo(count - 1, anchor: .bottom) }
            }
        }
    }
}

// MARK: - General (login item)

struct GeneralSettings: View {
    @Bindable var model: SettingsModel
    @AppStorage(PlexPlaybackWatcher.enabledKey) private var notifyPlexPlayback = true

    private var loginToggle: Binding<Bool> {
        Binding(get: { model.launchAtLoginOn },
                set: { model.setLaunchAtLogin($0) })
    }

    var body: some View {
        Form {
            Section("Startup") {
                Toggle("Open MediaStack at login", isOn: loginToggle)
                LabeledContent("Status", value: model.launchAtLoginStatusText)
                if model.launchAtLoginNeedsApproval {
                    HStack {
                        Text("macOS needs this login item approved before it will start MediaStack.")
                            .font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Open Login Items Settings…") { model.openLoginItemsSettings() }
                    }
                }
                if let error = model.launchAtLoginError {
                    Text(error).font(.callout).foregroundStyle(.red)
                }
                if !model.runningFromApplications {
                    Label("MediaStack is running from \(model.bundlePath). Login items point at the app bundle, so install (or copy) MediaStack to /Applications before enabling this.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
            }

            Section("Menu bar") {
                Text("MediaStack lives in the menu bar. Closing the Control Panel keeps the menu bar icon and the status checks running; Quit stops them (the containers and Plex keep running).")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if model.savedStack?.plex?.enabled == true {
                Section("Notifications") {
                    Toggle("Notify when someone starts watching on Plex", isOn: $notifyPlexPlayback)
                }
            }

            if let update = model.appUpdate {
                AppUpdateSection(update: update)
            }
        }
        .formStyle(.grouped)
    }
}

/// Settings › General › MediaStack updates.
struct AppUpdateSection: View {
    var update: AppUpdateController

    var body: some View {
        Section("MediaStack updates") {
            LabeledContent("This version", value: update.currentVersion)
            if let reason = update.disabledReason {
                Text(reason).font(.callout).foregroundStyle(.secondary)
            } else {
                LabeledContent("Latest release") {
                    if let available = update.availableUpdate {
                        Text("\(available.version) available").foregroundStyle(.orange)
                    } else if let latest = update.latest {
                        Text("\(latest.version) · up to date")
                    } else if update.noRelease {
                        Text("No published release yet")
                    } else {
                        Text("Not checked yet").foregroundStyle(.secondary)
                    }
                }
                LabeledContent("Last checked") {
                    Text(update.lastChecked?.formatted(date: .abbreviated, time: .shortened) ?? "Never")
                }
                if let note = update.rateLimitNote {
                    Label(note, systemImage: "clock").font(.callout).foregroundStyle(.secondary)
                }
                if let error = update.checkError {
                    Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                }
                if let release = update.availableUpdate ?? update.latest, !release.notes.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Release notes (\(release.version))").font(.callout.bold())
                            Spacer()
                            if let page = release.pageURL { Link("Open on GitHub", destination: page).font(.callout) }
                        }
                        ScrollView {
                            Text(release.notes)
                                .font(.callout)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(height: 140)
                    }
                }
                HStack {
                    if let phase = update.phase {
                        ProgressView().controlSize(.small)
                        Text(phase.title).foregroundStyle(.secondary)
                    } else if update.checking {
                        ProgressView().controlSize(.small)
                        Text("Checking…").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Check Now") { Task { await update.checkNow() } }
                        .disabled(update.checking || update.installing)
                    if update.availableUpdate != nil {
                        Button("Install & Relaunch…") { update.confirmAndInstall() }
                            .disabled(update.installing)
                    }
                }
                if let error = update.installError {
                    Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                }
                Text("MediaStack never installs updates by itself. Installing quits MediaStack, replaces it in place and opens it again; the containers and Plex keep running. On builds without a developer signature, macOS may ask again for Local Network permission.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Folders (§4b)

struct FoldersSettings: View {
    @Bindable var model: SettingsModel

    var body: some View {
        Form {
            Section("Config folder") {
                LabeledContent("Location") {
                    Text(model.configFolder.path)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack {
                    Text("Holds \(StackConfig.fileName), \(StackConfig.composeFileName), every service's settings and Plex's data. Moving it keeps the folder portable.")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Change…") { chooseConfigFolder() }.disabled(model.busy)
                }
            }

            if let stack = model.stack {
                Section("Data folder") {
                    if stack.mediaRoot != nil || stack.downloadsRoot != nil {
                        splitRows(stack)
                    } else {
                        LabeledContent("Data folder") {
                            Text(stack.dataRoot).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                        }
                        HStack {
                            Text("Contains Medias/ and Downloads/, mounted at /data in the containers.")
                                .font(.callout).foregroundStyle(.secondary)
                            Spacer()
                            Button("Change…") { chooseDataRoot() }.disabled(model.busy)
                            Button("Use separate Medias/Downloads folders…") { splitFolders(stack) }
                                .disabled(model.busy)
                        }
                    }

                    if !stack.hardlinksPossible {
                        Label("Medias and Downloads are on separate folders: imports copy files instead of hardlinking. Seeding uses extra disk space and time.",
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.callout)
                    }

                    if stack.mediaRoot != nil || stack.downloadsRoot != nil {
                        Button("Combine into one data folder…") { combineFolders(stack) }.disabled(model.busy)
                    }
                }
            }

            Section("Notes") {
                Text("Plex is native and stores host paths. When the Medias location changes, MediaStack quits Plex, backs up and remaps its library database, then starts it again.")
                    .font(.callout).foregroundStyle(.secondary)
                ForEach(model.loadIssues, id: \.self) { issue in
                    Label(issue, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange)
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private func splitRows(_ stack: StackConfig) -> some View {
        let medias = stack.mediaRoot ?? stack.dataRoot.appending("/Medias")
        let downloads = stack.downloadsRoot ?? stack.dataRoot.appending("/Downloads")
        LabeledContent("Medias") {
            HStack {
                Text(medias).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Change…") { chooseMediaFolder() }.disabled(model.busy)
            }
        }
        LabeledContent("Downloads") {
            HStack {
                Text(downloads).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Change…") { chooseDownloadsFolder() }.disabled(model.busy)
            }
        }
    }

    // MARK: Picking

    private func chooseConfigFolder() {
        guard let url = FolderPicker.choose(title: "Choose the config folder",
                                            message: "The stack's settings and Plex data move here.",
                                            directory: model.configFolder.deletingLastPathComponent()) else { return }
        model.prepareConfigFolderChange(to: url)
    }

    private func chooseDataRoot() {
        guard var stack = model.stack,
              let url = FolderPicker.choose(title: "Choose the data folder",
                                            message: "It must contain Medias/ and Downloads/.",
                                            directory: URL(fileURLWithPath: stack.dataRoot)) else { return }
        stack.dataRoot = url.path
        stack.mediaRoot = nil
        stack.downloadsRoot = nil
        model.prepareDataFolderChange(stack, summary: "New data folder: \(url.path)")
    }

    private func chooseMediaFolder() {
        guard var stack = model.stack,
              let url = FolderPicker.choose(title: "Choose the Medias folder",
                                            message: "Movies, TV shows and other media live here.",
                                            directory: URL(fileURLWithPath: stack.mediaRoot ?? stack.dataRoot)) else { return }
        if stack.downloadsRoot == nil {
            stack.downloadsRoot = stack.dataRoot.appending("/Downloads")
        }
        if stack.mediaRoot == nil {
            stack.mediaRoot = stack.dataRoot.appending("/Medias")
        }
        stack.mediaRoot = url.path
        model.prepareDataFolderChange(stack, summary: "New Medias folder: \(url.path)")
    }

    private func chooseDownloadsFolder() {
        guard var stack = model.stack,
              let url = FolderPicker.choose(title: "Choose the Downloads folder",
                                            message: "Transmission's downloads and imports live here.",
                                            directory: URL(fileURLWithPath: stack.downloadsRoot ?? stack.dataRoot)) else { return }
        if stack.mediaRoot == nil {
            stack.mediaRoot = stack.dataRoot.appending("/Medias")
        }
        if stack.downloadsRoot == nil {
            stack.downloadsRoot = stack.dataRoot.appending("/Downloads")
        }
        stack.downloadsRoot = url.path
        model.prepareDataFolderChange(stack, summary: "New Downloads folder: \(url.path)")
    }

    private func splitFolders(_ stack: StackConfig) {
        guard let media = FolderPicker.choose(title: "Choose the Medias folder",
                                              message: "Movies, TV shows and other media live here.",
                                              directory: URL(fileURLWithPath: stack.dataRoot)),
              let downloads = FolderPicker.choose(title: "Choose the Downloads folder",
                                                  message: "Transmission's downloads and imports live here.",
                                                  directory: URL(fileURLWithPath: stack.dataRoot)) else { return }
        var updated = stack
        updated.mediaRoot = media.path
        updated.downloadsRoot = downloads.path
        model.prepareDataFolderChange(updated, summary: "Medias: \(media.path)\nDownloads: \(downloads.path)")
    }

    private func combineFolders(_ stack: StackConfig) {
        guard let url = FolderPicker.choose(title: "Choose the data folder",
                                            message: "It must contain Medias/ and Downloads/ (they can be created there).",
                                            directory: URL(fileURLWithPath: stack.dataRoot)) else { return }
        var updated = stack
        updated.dataRoot = url.path
        updated.mediaRoot = nil
        updated.downloadsRoot = nil
        model.prepareDataFolderChange(updated, summary: "New data folder: \(url.path)")
    }
}

enum FolderPicker {
    @MainActor
    static func choose(title: String, message: String, directory: URL?) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.message = message
        panel.prompt = "Choose"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = directory
        return panel.runModal() == .OK ? panel.url : nil
    }
}

struct FolderChangeSheet: View {
    let change: FolderChange
    @Bindable var model: SettingsModel
    @State private var copy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(change.title).font(.title2.bold())
            Text(change.explanation)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if change.allowsCopy {
                Toggle("Copy the folder instead of moving it", isOn: $copy)
            }
            HStack {
                Spacer()
                Button("Cancel") { model.pendingFolderChange = nil }
                    .keyboardShortcut(.cancelAction)
                Button(change.confirmLabel) {
                    Task { await model.applyPendingFolderChange(copy: copy) }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 540)
    }
}

// MARK: - Services (§4a Stack)

struct ServicesSettings: View {
    @Bindable var model: SettingsModel

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 0) {
                    HStack(spacing: 10) {
                        Text("On").frame(width: 36, alignment: .leading)
                        Text("Service").frame(width: 140, alignment: .leading)
                        Text("Host ports").frame(maxWidth: .infinity, alignment: .leading)
                        Text("Image").frame(width: 320, alignment: .leading)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    Divider()
                    ForEach(model.stack?.containers ?? []) { spec in
                        ServiceEditRow(model: model, spec: spec)
                        Divider()
                    }
                }
            }
            HStack {
                Text(model.changedServiceIDs.isEmpty
                     ? "Changes to enabled, host ports or image tags are applied with docker compose."
                     : "Changed: \(model.changedServiceIDs.joined(separator: ", "))")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button("Revert") { model.revertStackChanges() }
                    .disabled(!model.hasStackChanges || model.busy)
                Button("Apply") { Task { await model.applyStackChanges() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.hasStackChanges || model.busy)
            }
            .padding(12)
        }
    }
}

struct ServiceEditRow: View {
    @Bindable var model: SettingsModel
    var spec: ContainerSpec

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Toggle("", isOn: enabled)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .frame(width: 36, alignment: .leading)
            Text(spec.name)
                .font(.callout)
                .frame(width: 140, alignment: .leading)
            HStack(spacing: 8) {
                if spec.ports.isEmpty {
                    Text("None").font(.caption).foregroundStyle(.tertiary)
                } else {
                    ForEach(Array(spec.ports.enumerated()), id: \.offset) { index, mapping in
                        HStack(spacing: 4) {
                            TextField("Host", value: hostPort(index), format: .number.grouping(.never))
                                .textFieldStyle(.roundedBorder)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 62)
                                .labelsHidden()
                            Text("→ \(String(mapping.container))/\(mapping.proto)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .fixedSize()
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            TextField("Image", text: image)
                .textFieldStyle(.roundedBorder)
                .frame(width: 320)
                .labelsHidden()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .opacity(spec.enabled ? 1 : 0.55)
    }

    private var enabled: Binding<Bool> {
        Binding(get: { model.spec(spec.id)?.enabled ?? false },
                set: { model.setEnabled($0, id: spec.id) })
    }

    private func hostPort(_ index: Int) -> Binding<Int> {
        Binding(get: { model.spec(spec.id)?.ports[index].host ?? 0 },
                set: { model.setHostPort($0, id: spec.id, index: index) })
    }

    private var image: Binding<String> {
        Binding(get: { model.spec(spec.id)?.image ?? "" },
                set: { model.setImage($0, id: spec.id) })
    }
}

// MARK: - Telegram

/// Which Telegram bots run (both only with different tokens), plus the ticked bots' settings.
struct TelegramSettingsView: View {
    @Bindable var model: SettingsModel
    @State private var confirmSwitch = false

    var body: some View {
        // One scrollbar for the whole tab: every section is laid out at full height inside it, so with
        // both bots ticked the two settings forms no longer shrink into their own small scrollers.
        ScrollView {
            VStack(spacing: 0) {
                Form {
                    Section("Telegram bots") {
                        LabeledContent("Running now", value: currentText)
                        Toggle("Teleseerr", isOn: botBinding(.teleseerr))
                        Toggle("Overseerr bot", isOn: botBinding(.overseerrBot))
                        HStack {
                            Text("Both can run together when they use different bot tokens; Telegram allows one poller per token.")
                                .font(.callout).foregroundStyle(.secondary)
                            Spacer()
                            Button("Apply…") { confirmSwitch = true }
                                .disabled(model.busy || model.telegramBotsChoice == Set(model.telegramBotSelection?.bots ?? []))
                        }
                    }
                }
                .formStyle(.grouped)
                .fixedSize(horizontal: false, vertical: true)
                if model.telegramBotsChoice.contains(.teleseerr) {
                    TeleseerrSettingsView(model: model).fixedSize(horizontal: false, vertical: true)
                }
                if model.telegramBotsChoice.contains(.overseerrBot) {
                    OverseerrBotSettingsView(model: model).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .confirmationDialog("Apply the Telegram bots?", isPresented: $confirmSwitch) {
            Button("Apply") { Task { await model.applyTelegramBots() } }
        } message: {
            Text("Telegram bots: \(TelegramBotSwitcher.names(model.telegramBotsChoice)). "
                 + (model.telegramBotsChoice.isEmpty
                    ? "Both bots are stopped and Seerr's webhook is turned off."
                    : "Both can run together only with different bot tokens; Seerr's webhook stays on only for "
                      + "Teleseerr. The first Overseerr bot start builds its image."))
        }
    }

    private func botBinding(_ bot: TelegramBot) -> Binding<Bool> {
        Binding(get: { model.telegramBotsChoice.contains(bot) },
                set: { on in
                    if on { model.telegramBotsChoice.insert(bot) } else { model.telegramBotsChoice.remove(bot) }
                })
    }

    private var currentText: String {
        switch model.telegramBotSelection {
        case .bot(let bot)?: bot.displayName
        case .both(let bots)?: bots.map(\.displayName).joined(separator: " and ")
        case .conflict(let bots)?: "Conflict: \(bots.map(\.displayName).joined(separator: " and ")) share one token"
        case nil: "–"
        }
    }
}

struct OverseerrBotSettingsView: View {
    @Bindable var model: SettingsModel

    var body: some View {
        Form {
            Section("Overseerr bot") {
                LabeledContent("Overseerr bot token") {
                    HStack(spacing: 6) {
                        if model.revealedOverseerrBotKeys.contains(.telegramToken) {
                            TextField("", text: binding(.telegramToken)).labelsHidden().textFieldStyle(.roundedBorder)
                        } else {
                            SecureField("", text: binding(.telegramToken)).labelsHidden().textFieldStyle(.roundedBorder)
                        }
                        Button {
                            model.toggleReveal(.telegramToken)
                        } label: {
                            Image(systemName: model.revealedOverseerrBotKeys.contains(.telegramToken) ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless)
                        .help(model.revealedOverseerrBotKeys.contains(.telegramToken) ? "Hide" : "Reveal")
                    }
                }
                LabeledContent("Password") {
                    SecureField("", text: binding(.password)).labelsHidden().textFieldStyle(.roundedBorder)
                }
                if model.overseerrBotValue(.password).isEmpty {
                    Label("No password: anyone who finds the bot can use it.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                LabeledContent("Seerr API URL", value: OverseerrBotSettings.seerrAPIURL)
                Text("The Seerr API key is kept in sync by Connections › Fix.").font(.callout).foregroundStyle(.secondary)
            }
            Section {
                HStack {
                    Text("Saved to \(OverseerrBotSettings.fileName); the bot is recreated only when it is running.")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Apply") { Task { await model.saveOverseerrBot() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.busy)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func binding(_ key: OverseerrBotSettings.Key) -> Binding<String> {
        Binding(get: { model.overseerrBotValue(key) }, set: { model.setOverseerrBot($0, key: key) })
    }
}

struct TeleseerrSettingsView: View {
    @Bindable var model: SettingsModel

    var body: some View {
        if model.teleseerr == nil {
            SettingsUnavailable(message: "teleseerr.env is missing or unreadable.", model: model)
        } else {
            Form {
                Section("Teleseerr") {
                    field(.botToken, "Teleseerr bot token", secret: true)
                    checkRow("Check token", busy: model.checkingTelegram, result: model.telegramCheck) {
                        Task { await model.checkTelegram() }
                    }
                    field(.adminUserID, "Admin Telegram user ID")
                    field(.adminSeerrUserID, "Admin Seerr user ID")
                    field(.miniAppURL, "Mini App URL")
                    field(.webhookSecret, "Webhook secret", secret: true)
                }
                Section("Seerr") {
                    field(.seerrURL, "URL (in-network, e.g. http://seerr:5055)")
                    field(.seerrAPIKey, "API key", secret: true)
                    checkRow("Check key", busy: model.checkingSeerr, result: model.seerrCheck) {
                        Task { await model.checkSeerr() }
                    }
                    LabeledContent("Allow insecure HTTP") {
                        Toggle("", isOn: Binding(
                            get: { model.teleseerr?[.allowInsecureHTTP] == "true" },
                            set: { model.setTeleseerr($0 ? "true" : "false", key: .allowInsecureHTTP) }))
                        .labelsHidden()
                    }
                }
                Section("Radarr / Radarr 4K") {
                    field(.radarrURL, "Radarr URL")
                    field(.radarrAPIKey, "Radarr API key", secret: true)
                    field(.radarr4kURL, "Radarr 4K URL")
                    field(.radarr4kAPIKey, "Radarr 4K API key", secret: true)
                }
                Section("Sonarr / Sonarr 4K") {
                    field(.sonarrURL, "Sonarr URL")
                    field(.sonarrAPIKey, "Sonarr API key", secret: true)
                    field(.sonarr4kURL, "Sonarr 4K URL")
                    field(.sonarr4kAPIKey, "Sonarr 4K API key", secret: true)
                }
                Section {
                    HStack {
                        Text("Editing teleseerr.env directly keeps working: the file stays the source of truth.")
                            .font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Save & Recreate") { Task { await model.saveTeleseerr() } }
                            .keyboardShortcut(.defaultAction)
                            .disabled(model.busy)
                    }
                }
            }
            .formStyle(.grouped)
        }
    }

    private func field(_ key: TeleseerrSettings.Key, _ title: String, secret: Bool = false) -> some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                if secret && !model.revealedTeleseerrKeys.contains(key) {
                    SecureField("", text: binding(key))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                } else {
                    TextField("", text: binding(key))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                }
                if secret {
                    Button {
                        model.toggleReveal(key)
                    } label: {
                        Image(systemName: model.revealedTeleseerrKeys.contains(key) ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                    .help(model.revealedTeleseerrKeys.contains(key) ? "Hide" : "Reveal")
                }
            }
        }
    }

    private func binding(_ key: TeleseerrSettings.Key) -> Binding<String> {
        Binding(get: { model.teleseerr?[key] ?? "" },
                set: { model.setTeleseerr($0, key: key) })
    }

    private func checkRow(_ title: String, busy: Bool, result: String?, action: @escaping () -> Void) -> some View {
        HStack {
            Button(title, action: action)
                .disabled(busy || model.busy)
            if busy { ProgressView().controlSize(.small) }
            if let result {
                Text(result)
                    .font(.callout)
                    .foregroundStyle(result.hasSuffix("reachable.") || result.hasPrefix("Key accepted") ? .green : .orange)
                    .textSelection(.enabled)
            }
            Spacer()
        }
    }
}

// MARK: - Tunnel

struct TunnelSettings: View {
    @Bindable var model: SettingsModel

    var body: some View {
        if model.tunnel == nil {
            SettingsUnavailable(message: "cloudflared/config.yml is missing or unreadable.", model: model)
        } else {
            Form {
                Section("Status") {
                    LabeledContent("Connection") {
                        HStack(spacing: 6) {
                            if let ready = model.tunnelReady {
                                Image(systemName: ready ? "checkmark.circle.fill" : "xmark.octagon.fill")
                                    .foregroundStyle(ready ? .green : .red)
                            }
                            Text(model.tunnelStatusText).foregroundStyle(.secondary)
                            Button("Check") { Task { await model.checkTunnel() } }.disabled(model.busy)
                        }
                    }
                    LabeledContent("Account certificate") {
                        HStack(spacing: 8) {
                            Text(model.accountCertPresent ? "Installed" : "Not installed")
                                .foregroundStyle(model.accountCertPresent ? Color.secondary : Color.orange)
                            if !model.accountCertPresent {
                                Button("Sign in to Cloudflare…") { Task { await model.loginCloudflare() } }
                                    .disabled(model.busy)
                            }
                        }
                    }
                    LabeledContent("Tunnel") { Text(model.tunnel?.tunnelID ?? "?").textSelection(.enabled) }
                }

                Section("Routes") {
                    let routes = model.tunnel?.routes ?? []
                    if routes.isEmpty {
                        Text("No hostname routes.").foregroundStyle(.secondary)
                    } else {
                        ForEach(routes) { route in
                            HStack {
                                Text(route.hostname).textSelection(.enabled)
                                Text("→").foregroundStyle(.secondary)
                                Text(route.service).foregroundStyle(.secondary).textSelection(.enabled)
                                Spacer()
                                Button(role: .destructive) {
                                    Task { await model.removeTunnelRoute(route) }
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .disabled(model.busy)
                                .help("Delete the DNS record and remove this route")
                            }
                        }
                    }
                }

                Section("Add route") {
                    TextField("Hostname (e.g. media.example.com)", text: $model.newRouteHostname)
                        .textFieldStyle(.roundedBorder)
                    Picker("Service", selection: $model.newRouteServiceID) {
                        Text("Choose…").tag(String?.none)
                        ForEach(model.routeTargets) { target in
                            Text("\(target.id) → \(target.service)").tag(String?.some(target.id))
                        }
                    }
                    HStack {
                        Text("Adding a route creates the DNS CNAME and restarts cloudflared.")
                            .font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Add Route") {
                            Task { await model.addTunnelRoute(hostname: model.newRouteHostname,
                                                              serviceID: model.newRouteServiceID) }
                        }
                        .disabled(model.busy || model.newRouteHostname.trimmingCharacters(in: .whitespaces).isEmpty
                                  || model.newRouteServiceID == nil)
                    }
                }
            }
            .formStyle(.grouped)
            .task { await model.checkTunnel() }
        }
    }
}

// MARK: - Transmission

struct TransmissionSettingsView: View {
    @Bindable var model: SettingsModel

    var body: some View {
        if model.transmission == nil {
            SettingsUnavailable(message: "transmission/settings.json is missing or unreadable.", model: model)
        } else {
            Form {
                Section("RPC sign-in") {
                    LabeledContent("Username") {
                        TextField("", text: value(.username))
                            .labelsHidden().textFieldStyle(.roundedBorder)
                    }
                    LabeledContent("Password") {
                        HStack(spacing: 6) {
                            if model.revealTransmissionPassword {
                                TextField("New password", text: $model.transmissionPasswordDraft)
                                    .labelsHidden().textFieldStyle(.roundedBorder)
                            } else {
                                SecureField("New password", text: $model.transmissionPasswordDraft)
                                    .labelsHidden().textFieldStyle(.roundedBorder)
                            }
                            Button {
                                model.revealTransmissionPassword.toggle()
                            } label: {
                                Image(systemName: model.revealTransmissionPassword ? "eye.slash" : "eye")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    Text(model.transmission?.rpcPasswordIsSet == true
                         ? "A password is set (Transmission stores it hashed). Leave blank to keep it."
                         : "No password is set. Leave blank to keep it unset.")
                        .font(.callout).foregroundStyle(.secondary)
                    LabeledContent("Require sign-in") {
                        Toggle("", isOn: Binding(
                            get: { model.transmission?.rpcAuthenticationRequired ?? false },
                            set: { model.setAuthenticationRequired($0) }))
                        .labelsHidden()
                    }
                    LabeledContent("Peer port") {
                        TextField("", value: Binding(
                            get: { model.transmission?.peerPort ?? 51413 },
                            set: { model.setPeerPort($0) }), format: .number.grouping(.never))
                        .labelsHidden().textFieldStyle(.roundedBorder).frame(width: 90)
                    }
                }
                Section("Whitelist") {
                    LabeledContent("Restrict to whitelist") {
                        Toggle("", isOn: Binding(
                            get: { model.transmission?.rpcWhitelistEnabled ?? false },
                            set: { model.setWhitelistEnabled($0) }))
                        .labelsHidden()
                    }
                    LabeledContent("Allowed addresses") {
                        TextField("127.0.0.1,192.168.1.*", text: value(.whitelist))
                            .labelsHidden().textFieldStyle(.roundedBorder)
                    }
                }
                Section("Seeding") {
                    LabeledContent("Stop at ratio") {
                        HStack {
                            Toggle("", isOn: Binding(
                                get: { model.transmission?.ratioLimitEnabled ?? false },
                                set: { model.setSeeding(ratioEnabled: $0) }))
                            .labelsHidden()
                            TextField("", value: Binding(
                                get: { model.transmission?.ratioLimit ?? 2 },
                                set: { model.setSeeding(ratio: $0) }), format: .number.precision(.fractionLength(0...2)))
                            .labelsHidden().textFieldStyle(.roundedBorder).frame(width: 70)
                            .disabled(!(model.transmission?.ratioLimitEnabled ?? false))
                        }
                    }
                    LabeledContent("Stop when idle for") {
                        HStack {
                            Toggle("", isOn: Binding(
                                get: { model.transmission?.idleSeedingLimitEnabled ?? false },
                                set: { model.setSeeding(idleEnabled: $0) }))
                            .labelsHidden()
                            TextField("", value: Binding(
                                get: { model.transmission?.idleSeedingLimit ?? 30 },
                                set: { model.setSeeding(idleMinutes: $0) }), format: .number.grouping(.never))
                            .labelsHidden().textFieldStyle(.roundedBorder).frame(width: 70)
                            .disabled(!(model.transmission?.idleSeedingLimitEnabled ?? false))
                            Text("minutes")
                        }
                    }
                    Text("When a torrent stops at a limit, Radarr/Sonarr remove it and its files from Downloads/completed (Remove Completed). Library copies are hardlinks and stay.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Section("Router port forwarding") {
                    if !model.routerForwardPorts.isEmpty || model.portMappingStatus != nil {
                        LabeledContent("External IP") {
                            Text(model.portMappingStatus?.externalIP ?? "Unknown")
                                .textSelection(.enabled)
                        }
                        LabeledContent("Gateway") {
                            Text(model.portMappingStatus?.gateway ?? "Unknown")
                                .textSelection(.enabled)
                        }
                        ForEach(model.portMappingStatus?.ports ?? []) { entry in
                            LabeledContent("\(entry.proto.uppercased()) \(entry.port)") {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(methodLabel(entry.method)) · external port \(entry.externalPort.map(String.init) ?? "—")")
                                    Text("renews \(renewalText(entry))")
                                        .font(.caption).foregroundStyle(.secondary)
                                    if let error = entry.lastError {
                                        Text(error).font(.caption).foregroundStyle(.red)
                                    }
                                    if let warning = entry.warning {
                                        Text(warning).font(.caption).foregroundStyle(.orange)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        if let error = model.portMappingStatus?.lastError {
                            Text(error).font(.callout).foregroundStyle(.red)
                        }
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("MediaStack keeps the mapping on the router with NAT-PMP, falling back to UPnP.")
                                Text("Transmission's own UPnP is off: inside Docker it cannot reach the router.")
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Renew now") { Task { await model.renewPortMappings() } }
                                .disabled(model.portMapping == nil || model.portMappingBusy)
                        }
                        if model.portMapping == nil {
                            Text("Router forwarding is inactive for this copy (started only for the stored stack).")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    } else {
                        Text("No port is marked for router forwarding in mediastack.json.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Section("Folders (inside the containers)") {
                    LabeledContent("Download folder") {
                        TextField("", text: value(.downloadDir))
                            .labelsHidden().textFieldStyle(.roundedBorder)
                    }
                    LabeledContent("Incomplete folder") {
                        TextField("", text: value(.incompleteDir))
                            .labelsHidden().textFieldStyle(.roundedBorder)
                    }
                    LabeledContent("Watch folder") {
                        TextField("", text: value(.watchDir))
                            .labelsHidden().textFieldStyle(.roundedBorder)
                    }
                }
                Section {
                    HStack {
                        Text("Transmission is stopped, the file is written, then it is started again (the daemon rewrites settings.json on exit).")
                            .font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Save & Restart") { Task { await model.saveTransmission() } }
                            .keyboardShortcut(.defaultAction)
                            .disabled(model.busy)
                    }
                }
            }
            .formStyle(.grouped)
        }
    }

    private func value(_ key: TransmissionField) -> Binding<String> {
        Binding(get: { model.transmissionValue(key) },
                set: { model.setTransmissionValue($0, for: key) })
    }

    private func methodLabel(_ method: PortForwardMethod) -> String {
        switch method {
        case .natpmp: "NAT-PMP"
        case .upnp: "UPnP"
        case .none: "Not mapped"
        }
    }

    private func renewalText(_ entry: PortForwardStatus) -> String {
        guard let date = entry.renewsAt else { return "—" }
        let seconds = date.timeIntervalSinceNow
        guard seconds > 0 else { return "now" }
        let minutes = Int(seconds / 60)
        guard minutes >= 60 else { return "in \(max(1, minutes)) min" }
        return "in \(minutes / 60) h \(minutes % 60) min"
    }
}

// MARK: - FlareSolverr

struct FlareSolverrSettingsView: View {
    @Bindable var model: SettingsModel
    @State private var logLevel = "info"

    private let levels = ["debug", "info", "warning", "error"]

    var body: some View {
        Form {
            Section("Log level") {
                Picker("LOG_LEVEL", selection: $logLevel) {
                    ForEach(levels, id: \.self) { level in
                        Text(level).tag(level)
                    }
                }
                .pickerStyle(.segmented)
                Text("Stored in the flaresolverr container's environment in \(StackConfig.fileName); applying recreates the container.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section {
                HStack {
                    Text("Applying recreates FlareSolverr and waits until it is healthy.")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Apply") { Task { await model.applyFlareSolverr(logLevel: logLevel) } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.busy || logLevel == model.flareSolverrLogLevel)
                }
            }
        }
        .formStyle(.grouped)
        .task { logLevel = model.flareSolverrLogLevel }
        .onChange(of: model.flareSolverrLogLevel) { _, level in logLevel = level }
    }
}

// MARK: - Connections

struct ConnectionsSettings: View {
    var model: SettingsModel

    var body: some View {
        VStack(spacing: 0) {
            if model.connections.isEmpty {
                ContentUnavailableView("No connection checks yet", systemImage: "checklist",
                                       description: Text("Re-check asks each service how it points at the others."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(model.connections) {
                    TableColumn("") { check in
                        icon(check.status).frame(width: 16)
                    }
                    .width(22)
                    TableColumn("Check") { check in
                        Text(check.title).lineLimit(1)
                    }
                    TableColumn("Expected") { check in
                        Text(check.expected).foregroundStyle(.secondary).lineLimit(1)
                    }
                    TableColumn("Actual") { check in
                        Text(check.actual).lineLimit(1)
                    }
                    TableColumn("") { check in
                        if check.fixable {
                            Button("Fix") { Task { await model.fix(check) } }
                                .disabled(model.busy)
                        }
                    }
                    .width(52)
                }
            }
            HStack {
                Text(summary).font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Re-check") { Task { await model.refreshConnections() } }
                    .disabled(model.busy || model.checkingConnections)
                Button("Fix All (\(model.connections.filter(\.fixable).count))") {
                    Task { await model.fixAll() }
                }
                .disabled(model.busy || !model.connections.contains(where: \.fixable))
            }
            .padding(12)
        }
        .task {
            if model.connections.isEmpty && !model.checkingConnections {
                await model.refreshConnections()
            }
        }
    }

    private var summary: String {
        let failing = model.connections.filter { $0.status != .ok }.count
        return failing == 0
            ? "\(model.connections.count) checks, all OK."
            : "\(failing) of \(model.connections.count) checks need attention."
    }

    private func icon(_ status: ConnectionStatus) -> some View {
        switch status {
        case .ok:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .mismatch:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .error:
            Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        }
    }
}

// MARK: - Shared

struct SettingsUnavailable: View {
    var message: String
    var model: SettingsModel

    var body: some View {
        ContentUnavailableView {
            Label("Cannot load settings", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("Reload") { model.reloadSettings() }
        }
    }
}

