import AppKit
import MediaStackCore
import SwiftUI

/// Onboarding state: Docker, config folder (adopt or seed), Plex link, then start.
@MainActor @Observable
final class OnboardingModel {
    enum Step: Int, CaseIterable {
        case docker, config, plex, finish

        var title: String {
            switch self {
            case .docker: "Docker"
            case .config: "Config folder"
            case .plex: "Plex"
            case .finish: "Finish"
            }
        }
    }

    var step: Step = .docker
    var dockerStatus: DockerCheck.Status?
    var checkingDocker = false

    var configFolder: URL?
    var stack: StackConfig?
    var adoptionChanges: [String] = []
    var isNewFolder = false
    var newConfigFolder: URL?
    var newDataRoot: URL?
    var configError: String?

    var plexLinked = false
    var plexSkipped = false
    var confirmingQuitPlex = false
    var busy = false
    var log: [String] = []
    /// Set once a fresh stack (no bundled defaults) is up and wired; the Finish step then shows it.
    var freshSummary: FreshStackSummary?
    var wireReport: WireReport?
    /// The stack is running; the Finish step only offers Done.
    var started = false

    private let docker: DockerCheck
    private let adopter = StackAdopter()
    private let bootstrap: StackBootstrap
    private let plex: PlexLink
    private let persistsConfigLocation: Bool

    init(defaults: URL?, plex: PlexLink, persistsConfigLocation: Bool, docker: DockerCheck = DockerCheck()) {
        self.bootstrap = StackBootstrap(defaults: defaults)
        self.plex = plex
        self.persistsConfigLocation = persistsConfigLocation
        self.docker = docker
    }

    /// Private builds seed from the bundled defaults; public builds create and wire a fresh stack.
    var usesBundledDefaults: Bool { bootstrap.usesBundledDefaults }

    var dockerReady: Bool {
        if case .ready(_, _)? = dockerStatus { return true }
        return false
    }

    var plexInstalled: Bool { plex.isPlexInstalled }
    var isPlexRunning: Bool { plex.isPlexRunning }

    var plexDataLinkPath: String { plex.plexDataLink.path }
    func plexDataTargetPath(configFolder: URL) -> String {
        plex.plexDataTarget(configFolder: configFolder).path
    }

    // MARK: Docker

    func checkDocker() async {
        checkingDocker = true
        dockerStatus = nil
        defer { checkingDocker = false }
        let status = await docker.check()
        dockerStatus = status
        switch status {
        case .missing:
            append("Docker was not found. Install OrbStack, then retry.")
        case .notRunning(let reason):
            append("Docker is installed but not running: \(reason)")
        case .ready(let version, let engine):
            append("Docker \(version) is ready (\(engine)).")
        }
    }

    func advanceFromDocker() {
        guard dockerReady else { return }
        step = .config
    }

    // MARK: Config

    func useExisting(_ folder: URL) {
        configError = nil
        adoptionChanges = []
        switch ConfigFolderInspection.inspect(folder) {
        case .stack:
            do {
                let adoption = try adopter.adopt(configFolder: folder)
                configFolder = folder
                stack = adoption.stack
                adoptionChanges = adoption.changedFields
                isNewFolder = false
                newConfigFolder = nil
                newDataRoot = nil
                append("Using \(folder.path)")
                if adoption.changedFields.isEmpty {
                    append("This Mac's user and time zone already match; compose.yml regenerated.")
                } else {
                    append("Updated \(adoption.changedFields.joined(separator: ", ")) for this Mac; compose.yml regenerated.")
                }
            } catch {
                configFolder = nil
                stack = nil
                configError = "Cannot use \(folder.path): \(error)"
            }
        case .missing:
            configError = "\(folder.path) does not exist. Choose “Create a new one” to make a new config folder there."
        case .empty:
            configError = "\(folder.path) is empty. Choose “Create a new one” to create a new stack in it."
        case .notAStack:
            configError = "\(folder.path) is not a MediaStack folder (no \(StackConfig.fileName)). "
                + "Choose “Create a new one” to start a new stack in it."
        case .invalid(let message):
            configError = "\(folder.path) has an unreadable \(StackConfig.fileName). \(message)"
        }
    }

    func chooseNewConfig(_ folder: URL) {
        newConfigFolder = folder
        configError = nil
        append("New config folder: \(folder.path)")
    }

    func chooseNewDataRoot(_ folder: URL) {
        newDataRoot = folder
        configError = nil
        let medias = folder.appending(path: "Medias")
        let downloads = folder.appending(path: "Downloads")
        let files = FileManager.default
        let hasBoth = files.fileExists(atPath: medias.path) && files.fileExists(atPath: downloads.path)
        append(hasBoth
               ? "Data folder: \(folder.path) (Medias/ and Downloads/ already exist)"
               : "Data folder: \(folder.path) (Medias/ and Downloads/ will be created)")
    }

    func createNewStack() {
        guard let config = newConfigFolder, let data = newDataRoot else { return }
        configError = nil
        guard data.path != "/" else {
            configError = "Choose a folder other than the filesystem root as the data folder."
            return
        }
        switch ConfigFolderInspection.inspect(config) {
        case .missing, .empty:
            break
        case .stack:
            configError = "\(config.path) already contains a MediaStack. Use “Use an existing MediaStack folder” instead."
            return
        case .notAStack:
            configError = "\(config.path) is not empty and is not a MediaStack folder. Choose an empty or new folder."
            return
        case .invalid(let message):
            configError = "\(config.path) has an unreadable \(StackConfig.fileName). \(message)"
            return
        }
        do {
            append("Seeding \(config.path)…")
            let stack = try bootstrap.seed(configFolder: config, dataRoot: data.path)
            configFolder = config
            self.stack = stack
            isNewFolder = true
            adoptionChanges = []
            append(usesBundledDefaults
                   ? "Seeded a new stack in \(config.path) (project \(stack.projectName))."
                   : "Created a fresh stack in \(config.path) (project \(stack.projectName)) with new keys and logins.")
        } catch {
            configError = "Cannot create the stack: \(error)"
        }
    }

    var canCreateNewStack: Bool { newConfigFolder != nil && newDataRoot != nil }

    func advanceFromConfig() {
        guard stack != nil else { return }
        step = plexInstalled ? .plex : .finish
    }

    // MARK: Plex

    func linkPlex() async {
        guard let configFolder, stack != nil else { return }
        busy = true
        configError = nil
        defer { busy = false }
        do {
            if plex.isPlexRunning {
                append("Quitting Plex…")
                try await plex.quitPlex()
                append("Plex quit.")
            }
            let target = plex.plexDataTarget(configFolder: configFolder)
            append("Linking \(plex.plexDataLink.path) → \(target.path)…")
            switch try plex.link(configFolder: configFolder) {
            case .unchanged:
                append("Plex data was already linked to this folder.")
            case .linked:
                append("Linked Plex data into the config folder.")
            case .movedExistingData(let aside):
                append("Moved the old Plex data to \(aside.path) (nothing deleted).")
            case .replacedSymlink(let previous):
                append("Replaced a Plex data link that pointed at \(previous).")
            }
            let imported = try await plex.importPreferencesIfMissing(configFolder: configFolder)
            append(imported
                   ? "Imported \(configFolder.appending(path: "plex/Preferences.plist").path)."
                   : "Local Plex preferences already exist; nothing imported.")
            try await plex.startPlex()
            append("Plex started.")
            plexLinked = true
            plexSkipped = false
            step = .finish
        } catch {
            configError = "Plex setup failed: \(error)"
            append("Plex setup failed: \(error)")
        }
    }

    func skipPlex() {
        plexSkipped = true
        plexLinked = false
        append("Plex setup skipped.")
        step = .finish
    }

    // MARK: Finish

    /// Saves the location, starts the stack and, for a fresh stack, wires it. Returns true when the
    /// window can close right away (an adopted or bundled-defaults stack); a fresh stack stays on the
    /// Finish step to show its logins and next steps.
    func finish() async -> Bool {
        guard let configFolder, let stack else { return false }
        busy = true
        configError = nil
        defer { busy = false }
        do {
            if persistsConfigLocation {
                ConfigLocation.store(configFolder)
                append("Saved \(configFolder.path) as the config folder.")
            }
            append("Starting the stack with docker compose up -d…")
            try await bootstrap.start(configFolder: configFolder, stack: stack)
            append("MediaStack is running.")
        } catch {
            configError = "Cannot start the stack: \(error)"
            append("Cannot start the stack: \(error)")
            return false
        }
        guard isNewFolder, !usesBundledDefaults else { return true }
        started = true
        append("Connecting the apps (this can take a few minutes on the first start)…")
        let wirer = StackWirer(tools: bootstrap.tools, configFolder: configFolder, stack: stack)
        let report = await wirer.wire { line in
            Task { @MainActor in self.append(line) }
        }
        wireReport = report
        freshSummary = FreshStackSummary.load(configFolder: configFolder, stack: stack)
        append(report.succeeded
               ? "All apps are connected."
               : "Some steps failed; run `mediastackctl wire` once the apps are up to retry them.")
        return false
    }

    func back() {
        guard !started else { return }
        switch step {
        case .docker: break
        case .config: step = .docker
        case .plex: step = .config
        case .finish: step = plexInstalled ? .plex : .config
        }
        configError = nil
    }

    private func append(_ line: String) {
        log.append(line)
    }
}

struct OnboardingView: View {
    @Bindable var model: OnboardingModel
    var onFinish: @MainActor (URL, StackConfig) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    stepContent
                    if let error = model.configError {
                        Label(error, systemImage: "xmark.octagon.fill")
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    logView
                }
                .padding(24)
            }
            Divider()
            footer
        }
        .frame(minWidth: 760, minHeight: 580)
        .task { await model.checkDocker() }
        .confirmationDialog("Plex is running", isPresented: $model.confirmingQuitPlex) {
            Button("Quit Plex and Link", role: .destructive) {
                Task { @MainActor in await model.linkPlex() }
            }
        } message: {
            Text("Plex must quit before its data folder can be linked. It will be started again afterwards.")
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: "play.tv.fill")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 3) {
                Text("Set up MediaStack")
                    .font(.title2.weight(.semibold))
                Text("Step \(model.step.rawValue + 1) of 4 — \(model.step.title)")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 6) {
                ForEach(OnboardingModel.Step.allCases, id: \.self) { step in
                    Capsule()
                        .fill(step.rawValue <= model.step.rawValue ? Color.accentColor : Color.secondary.opacity(0.25))
                        .frame(width: step == model.step ? 26 : 9, height: 9)
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    @ViewBuilder
    private var stepContent: some View {
        switch model.step {
        case .docker: dockerStep
        case .config: configStep
        case .plex: plexStep
        case .finish: finishStep
        }
    }

    // MARK: Steps

    private var dockerStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Docker runs the apps in the stack. MediaStack uses OrbStack by default; Docker Desktop and Homebrew installs work too.")
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                if model.checkingDocker {
                    ProgressView().controlSize(.small)
                    Text("Checking Docker…")
                } else {
                    switch model.dockerStatus {
                    case .ready(let version, let engine):
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text("Docker \(version) is ready (\(engine)).")
                    case .notRunning(let reason):
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Docker is installed but not running.")
                            Text(reason).font(.callout).foregroundStyle(.secondary)
                        }
                    case .missing:
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                        Text("Docker is not installed.")
                    case nil:
                        Text("Docker has not been checked yet.")
                    }
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 12) {
                Link("Get OrbStack", destination: URL(string: "https://orbstack.dev")!)
                Button("Retry") { Task { @MainActor in await model.checkDocker() } }
                    .disabled(model.checkingDocker)
            }
            Text("Start OrbStack after installing it, then retry. The stack cannot start without a running Docker engine.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var configStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Everything MediaStack needs lives in one portable config folder: mediastack.json, compose.yml, app settings and Plex's data. Copy it to move the stack to another Mac.")
                .foregroundStyle(.secondary)

            GroupBox("Use an existing MediaStack folder") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Button("Choose Folder…") {
                            if let folder = chooseFolder(prompt: "Use This Folder") {
                                model.useExisting(folder)
                            }
                        }
                        Spacer()
                        if let folder = model.configFolder, !model.isNewFolder {
                            Text(folder.path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        }
                    }
                    if model.configFolder != nil, !model.isNewFolder {
                        if model.adoptionChanges.isEmpty {
                            Label("No changes needed: PUID, PGID and time zone already match this Mac.", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        } else {
                            Label("Updated for this Mac: \(model.adoptionChanges.joined(separator: ", ")).",
                                  systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                        if let stack = model.stack {
                            Text("Project \(stack.projectName) · data \(stack.dataRoot)")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(6)
            }

            GroupBox("Create a new one") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Button("Choose Empty Folder…") {
                            if let folder = chooseFolder(prompt: "Create Here") {
                                model.chooseNewConfig(folder)
                            }
                        }
                        Spacer()
                        if let folder = model.newConfigFolder {
                            Text(folder.path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        }
                    }
                    HStack {
                        Button("Choose Data Folder…") {
                            if let folder = chooseFolder(prompt: "Use This Data Folder") {
                                model.chooseNewDataRoot(folder)
                            }
                        }
                        Spacer()
                        if let folder = model.newDataRoot {
                            Text(folder.path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        }
                    }
                    Text("The data folder holds Medias/ and Downloads/. The two folders are created there if missing; one shared folder keeps hardlinks working.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Create Stack") { model.createNewStack() }
                            .disabled(!model.canCreateNewStack)
                        if model.isNewFolder, let folder = model.configFolder {
                            Label("Seeded \(folder.path)", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
                .padding(6)
            }
        }
    }

    private var plexStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("MediaStack can keep Plex's data inside the config folder so a copied folder carries the Plex identity and library.")
            VStack(alignment: .leading, spacing: 6) {
                Label(model.plexDataLinkPath, systemImage: "folder")
                    .textSelection(.enabled)
                Label("→", systemImage: "arrow.down")
                    .foregroundStyle(.secondary)
                    .labelStyle(.titleOnly)
                if let folder = model.configFolder {
                    Label(model.plexDataTargetPath(configFolder: folder), systemImage: "folder.fill")
                        .textSelection(.enabled)
                }
            }
            .font(.system(.callout, design: .monospaced))
            Text("If the home folder already holds real Plex data it is moved aside with a timestamp (never deleted). Plex preferences are imported from the config folder when the local ones are missing.")
                .font(.callout)
                .foregroundStyle(.secondary)
            if model.isPlexRunning {
                Label("Plex is running. Linking quits it first and starts it again afterwards.",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        }
    }

    private var finishStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(model.started ? (model.busy ? "Connecting the apps…" : "MediaStack is running.") : "MediaStack is ready to start.")
                .font(.title3.weight(.semibold))
            VStack(alignment: .leading, spacing: 8) {
                summaryRow("Docker", model.dockerReady ? "Ready" : "Not running")
                summaryRow("Config folder", model.configFolder?.path ?? "—")
                summaryRow("Data folder", model.stack?.dataRoot ?? "—")
                summaryRow("Plex", model.plexLinked ? "Linked into the config folder" : "Not set up")
            }
            if let summary = model.freshSummary {
                freshSummary(summary)
            } else if !model.started {
                Text(model.isNewFolder && !model.usesBundledDefaults
                     ? "Finish saves the config folder for future launches, brings the stack up with docker compose up -d and connects the apps to each other (root folders, Transmission, Prowlarr, TRaSH profiles)."
                     : "Finish saves the config folder for future launches and brings the stack up with docker compose up -d.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func freshSummary(_ summary: FreshStackSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let report = model.wireReport {
                if report.succeeded {
                    Label("The apps are connected, and Radarr, Sonarr and Prowlarr now require the web login.",
                          systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Label("Some connections failed (see the log). Run `mediastackctl wire` later to retry; it skips what is already set up.",
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
            if !summary.webUser.isEmpty {
                GroupBox("Web login (Radarr, Sonarr, Prowlarr)") {
                    VStack(alignment: .leading, spacing: 4) {
                        summaryRow("User", summary.webUser)
                        summaryRow("Password", summary.webPassword)
                        Text("Also in webui.env in the config folder; change it in each app's Settings › General.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(4)
                }
            }
            GroupBox("Transmission login") {
                VStack(alignment: .leading, spacing: 4) {
                    summaryRow("User", summary.transmissionUser)
                    summaryRow("Password", summary.transmissionPassword)
                    Text("Also in transmission.env in the config folder; change it in Settings › Transmission.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(4)
            }
            GroupBox("Next steps") {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(summary.nextSteps.enumerated()), id: \.offset) { _, step in
                        Text("• \(step)")
                            .font(.callout)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }
            HStack(spacing: 12) {
                ForEach(summary.links.filter { ["seerr", "prowlarr", "radarr", "sonarr", "transmission"].contains($0.id) },
                        id: \.id) { link in
                    Link(link.name, destination: link.url)
                }
            }
        }
    }

    private func summaryRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).frame(width: 110, alignment: .leading).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
        }
        .font(.callout)
    }

    private var logView: some View {
        Group {
            if !model.log.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Log").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(model.log.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .frame(height: 76)
                }
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 12) {
            if model.step != .docker && !model.started {
                Button("Back") { model.back() }
            }
            Spacer()
            if model.busy { ProgressView().controlSize(.small) }
            switch model.step {
            case .docker:
                Button("Continue") { model.advanceFromDocker() }
                    .disabled(!model.dockerReady)
                    .keyboardShortcut(.defaultAction)
            case .config:
                Button("Continue") { model.advanceFromConfig() }
                    .disabled(model.stack == nil)
                    .keyboardShortcut(.defaultAction)
            case .plex:
                Button("Skip for Now") { model.skipPlex() }
                if model.isPlexRunning {
                    Button("Link Plex Data…") { model.confirmingQuitPlex = true }
                        .disabled(model.busy)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Link Plex Data") { Task { @MainActor in await model.linkPlex() } }
                        .disabled(model.busy)
                        .keyboardShortcut(.defaultAction)
                }
            case .finish:
                if model.started {
                    Button("Done") {
                        if let folder = model.configFolder, let stack = model.stack { onFinish(folder, stack) }
                    }
                    .disabled(model.busy)
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button("Finish") {
                        Task { @MainActor in
                            if await model.finish(), let folder = model.configFolder, let stack = model.stack {
                                onFinish(folder, stack)
                            }
                        }
                    }
                    .disabled(model.busy || model.stack == nil)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
    }

    private func chooseFolder(prompt: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = prompt
        return panel.runModal() == .OK ? panel.url : nil
    }
}
