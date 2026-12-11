import AppKit
import Foundation
import MediaStackCore
import ServiceManagement

/// A service a tunnel route can point at: `http://<id>:<containerPort>`.
struct RouteTarget: Identifiable, Hashable {
    var id: String
    var service: String
}

/// A folder move waiting for the user to confirm it in a sheet.
struct FolderChange: Identifiable {
    enum Action {
        case moveConfig(to: URL)
        case changeData(to: StackConfig)
    }

    let id = UUID()
    var title: String
    var explanation: String
    var confirmLabel: String
    var allowsCopy = false
    var action: Action
}

/// Settings for the parts of the stack that have no GUI elsewhere (§4a) and the folder
/// locations (§4b). The files in the config folder stay the source of truth.
@MainActor @Observable
final class SettingsModel {
    let store: ServiceStore
    /// False when launched with `--config` (test instance): never overwrite the stored location.
    let persistsConfigLocation: Bool
    /// Live router port forwarding, shared with the app; nil for test instances/onboarding.
    let portMapping: PortMappingService?
    /// MediaStack's own updates (General tab); nil when the caller has none.
    let appUpdate: AppUpdateController?

    private(set) var configFolder: URL
    /// Working copy edited by the UI; `savedStack` is what is on disk.
    var stack: StackConfig?
    private(set) var savedStack: StackConfig?

    var teleseerr: TeleseerrSettings?
    /// `overseerr-bot.env`; nil when missing (created on Apply).
    var overseerrBot: EnvFile?
    /// Bots ticked in the Telegram tab (applied together).
    var telegramBotsChoice: Set<TelegramBot> = []
    var transmission: TransmissionSettings?
    var tunnel: TunnelConfig?

    var connections: [ConnectionCheck] = []
    var log: [String] = []
    var busy = false
    var status: String?
    var errorText: String?
    var loadIssues: [String] = []
    var pendingFolderChange: FolderChange?

    // Login item (SMAppService.mainApp).
    var launchAtLoginError: String?

    // Tunnel form/status.
    var newRouteHostname = ""
    var newRouteServiceID: String?
    var tunnelReady: Bool?
    var tunnelStatusText = "Not checked"
    var accountCertPresent = false

    // Secret reveal state (never persisted, never logged).
    var revealedTeleseerrKeys: Set<TeleseerrSettings.Key> = []
    var revealedOverseerrBotKeys: Set<OverseerrBotSettings.Key> = []
    var revealTransmissionPassword = false
    var transmissionPasswordDraft = ""

    // Async check state.
    var checkingConnections = false
    var checkingTelegram = false
    var checkingSeerr = false
    var telegramCheck: String?
    var seerrCheck: String?

    // Router port forwarding (Transmission tab).
    var portMappingStatus: PortMappingSnapshot?
    var portMappingBusy = false

    init(configFolder: URL, stack: StackConfig?, store: ServiceStore, persistsConfigLocation: Bool,
         portMapping: PortMappingService? = nil, appUpdate: AppUpdateController? = nil) {
        self.configFolder = configFolder
        self.stack = stack
        self.savedStack = stack
        self.store = store
        self.persistsConfigLocation = persistsConfigLocation
        self.portMapping = portMapping
        self.appUpdate = appUpdate
        if stack == nil {
            loadIssues = ["Cannot read \(configFolder.appending(path: StackConfig.fileName).path)"]
        }
        reloadSettings()
        if let portMapping {
            portMappingStatus = portMapping.status
            portMapping.onChange = { [weak self] snapshot in
                Task { @MainActor [weak self] in self?.portMappingStatus = snapshot }
            }
        }
    }

    // MARK: Launch at login

    var launchAtLoginStatus: SMAppService.Status { SMAppService.mainApp.status }

    var launchAtLoginOn: Bool {
        switch launchAtLoginStatus {
        case .enabled, .requiresApproval: true
        case .notRegistered, .notFound: false
        @unknown default: false
        }
    }

    var launchAtLoginNeedsApproval: Bool { launchAtLoginStatus == .requiresApproval }

    var launchAtLoginStatusText: String {
        switch launchAtLoginStatus {
        case .enabled: "On"
        case .requiresApproval: "Waiting for approval in System Settings › General › Login Items"
        case .notRegistered: "Off"
        case .notFound: "Not available for this copy of the app"
        @unknown default: "Unknown"
        }
    }

    /// Login items must point at the installed copy; a build run from a checkout still registers
    /// its own path, which is why the UI warns when it is not in /Applications.
    var runningFromApplications: Bool { Bundle.main.bundlePath.hasPrefix("/Applications/") }

    var bundlePath: String { Bundle.main.bundlePath }

    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginError = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            launchAtLoginError = error.localizedDescription
        }
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    // MARK: Loading

    /// Re-reads every settings file. Hand edits are picked up; missing files are reported.
    func reloadSettings() {
        loadIssues = []
        if stack == nil {
            loadIssues.append("Cannot read \(configFolder.appending(path: StackConfig.fileName).path)")
        }
        do {
            teleseerr = TeleseerrSettings(env: try EnvFile.load(configFolder.appending(path: TeleseerrSettings.fileName)))
        } catch {
            teleseerr = nil
            loadIssues.append("\(TeleseerrSettings.fileName): \(error)")
        }
        overseerrBot = try? EnvFile.load(configFolder.appending(path: OverseerrBotSettings.fileName))
        telegramBotsChoice = Set(savedStack?.enabledTelegramBots ?? [])
        do {
            var loaded = try TransmissionSettings.load(configFolder: configFolder)
            // The image resets rpc-authentication-required from USER/PASS on each start; show that truth.
            let env = (try? EnvFile.load(configFolder.appending(path: TransmissionLogin.envFile))) ?? EnvFile(text: "")
            loaded.rpcAuthenticationRequired = TransmissionLogin.isRequired(env)
            transmission = loaded
        } catch {
            transmission = nil
            loadIssues.append("\(TransmissionSettings.relativePath): \(error)")
        }
        do {
            tunnel = try TunnelConfig.load(configFolder: configFolder)
        } catch {
            tunnel = nil
            loadIssues.append("\(TunnelConfig.folder)/config.yml: \(error)")
        }
        accountCertPresent = FileManager.default.fileExists(
            atPath: configFolder.appending(path: TunnelConfig.adminFolder).appending(path: "cert.pem").path)
    }

    /// Re-read only the tunnel files (a failed route change must not discard unsaved form edits).
    private func reloadTunnel() {
        tunnel = try? TunnelConfig.load(configFolder: configFolder)
        accountCertPresent = FileManager.default.fileExists(
            atPath: configFolder.appending(path: TunnelConfig.adminFolder).appending(path: "cert.pem").path)
    }

    var applier: SettingsApplier { SettingsApplier(checker: StatusChecker()) }

    var logSink: SettingsApplier.Log {
        { [weak self] line in
            Task { @MainActor in self?.appendLog(line) }
        }
    }

    // MARK: Progress and errors

    private func begin(_ label: String) {
        busy = true
        errorText = nil
        status = label
        log.removeAll()
        appendLog(label)
    }

    private func succeed(_ message: String) {
        status = message
        appendLog(message)
    }

    private func fail(_ error: Error) {
        let text = Self.describe(error)
        errorText = text
        status = nil
        appendLog("Failed: \(text)")
    }

    private func appendLog(_ line: String) {
        log.append(line)
        if log.count > 400 { log.removeFirst(log.count - 400) }
    }

    /// Error text for the UI; a rolled-back apply says the previous settings are back.
    static func describe(_ error: Error) -> String {
        if let error = error as? SettingsError {
            if error.rolledBack {
                return error.description.localizedCaseInsensitiveContains("restored")
                    ? error.description
                    : "\(error.description) The previous settings were restored."
            }
            return error.description
        }
        if let error = error as? ValidationError { return error.description }
        if let error = error as? RelocatorError { return error.description }
        return "\(error)"
    }

    // MARK: Stack editing

    func spec(_ id: String) -> ContainerSpec? {
        stack?.containers.first { $0.id == id }
    }

    func setEnabled(_ enabled: Bool, id: String) {
        update(id) { $0.enabled = enabled }
    }

    func setImage(_ image: String, id: String) {
        update(id) { $0.image = image }
    }

    func setHostPort(_ port: Int, id: String, index: Int) {
        update(id) { spec in
            guard spec.ports.indices.contains(index) else { return }
            spec.ports[index].host = port
        }
    }

    private func update(_ id: String, _ body: (inout ContainerSpec) -> Void) {
        guard var stack, let index = stack.containers.firstIndex(where: { $0.id == id }) else { return }
        body(&stack.containers[index])
        self.stack = stack
    }

    /// Containers whose enabled flag, image or published ports differ from disk.
    var changedServiceIDs: [String] {
        guard let stack, let savedStack else { return [] }
        let before = Dictionary(uniqueKeysWithValues: savedStack.containers.map { ($0.id, $0) })
        let afterIDs = Set(stack.containers.map(\.id))
        var changed: [String] = []
        for spec in stack.containers {
            guard let old = before[spec.id] else { changed.append(spec.id); continue }
            if old.enabled != spec.enabled || old.image != spec.image
                || old.ports != spec.ports || old.environment != spec.environment {
                changed.append(spec.id)
            }
        }
        for spec in savedStack.containers where !afterIDs.contains(spec.id) { changed.append(spec.id) }
        return changed
    }

    var hasStackChanges: Bool { !changedServiceIDs.isEmpty }

    func revertStackChanges() {
        guard let savedStack else { return }
        stack = savedStack
        errorText = nil
        status = "Changes reverted."
    }

    func applyStackChanges() async {
        guard !busy, let draft = stack, let previous = savedStack else { return }
        let changed = changedServiceIDs
        guard !changed.isEmpty else { status = "No changes to apply."; return }
        begin("Applying changes to \(changed.joined(separator: ", "))…")
        defer { busy = false }
        do {
            try validatePorts(draft: draft, changed: changed)
            try await applier.applyStack(draft, previous: previous, configFolder: configFolder,
                                         changed: changed, log: logSink)
            savedStack = draft
            store.replaceServices(draft.serviceDefinitions(configFolder: configFolder))
            succeed("Stack updated: \(changed.joined(separator: ", ")).")
        } catch {
            stack = previous
            fail(error)
        }
    }

    /// Ports must be free or already published by this stack; never clash with another container.
    private func validatePorts(draft: StackConfig, changed: [String]) throws {
        let changedSet = Set(changed)
        // Ports already published by the stack (any container) are legitimate to keep.
        let ownedPorts = Set((savedStack ?? draft).containers.flatMap { $0.ports.map(\.host) })
        let validator = SettingsValidator()
        var seen: [Int: String] = [:]
        for spec in draft.containers where changedSet.contains(spec.id) {
            if spec.enabled, spec.image.trimmingCharacters(in: .whitespaces).isEmpty {
                throw ValidationError("\(spec.name): the image is empty")
            }
            for mapping in spec.ports {
                if let owner = draft.containers.first(where: {
                    $0.id != spec.id && !changedSet.contains($0.id) && $0.ports.contains { $0.host == mapping.host }
                }) {
                    throw ValidationError("\(spec.name): port \(mapping.host) is already used by \(owner.name)")
                }
                if let other = seen[mapping.host], other != spec.id {
                    throw ValidationError("\(spec.name): port \(mapping.host) is also used by another changed service")
                }
                try validator.port(mapping.host, ownedPorts: ownedPorts)
                seen[mapping.host] = spec.id
            }
        }
    }

    // MARK: Folders

    func makeRelocator() -> StackRelocator {
        let persists = persistsConfigLocation
        return StackRelocator(storeConfig: { url in
            if persists { ConfigLocation.store(url) }
        })
    }

    func prepareConfigFolderChange(to destination: URL) {
        guard destination.standardizedFileURL != configFolder.standardizedFileURL else {
            status = "That is the current config folder."
            return
        }
        pendingFolderChange = FolderChange(
            title: "Move the config folder?",
            explanation: """
                The stack is stopped and the folder is moved to:
                \(destination.path)

                Plex is quit during the move and restarted afterwards; its data symlink is re-pointed. \
                The app stores the new location and starts the stack again. Downloads, imports and \
                streams in progress are interrupted.
                """,
            confirmLabel: "Move Folder",
            allowsCopy: true,
            action: .moveConfig(to: destination))
    }

    func prepareDataFolderChange(_ new: StackConfig, summary: String) {
        var explanation = """
            Every container that mounts the data folder is recreated. Plex is quit while its library \
            database is remapped to the new paths, then started again.
            """
        if !new.hardlinksPossible {
            explanation += """


                Medias and Downloads are on separate folders: imports copy files instead of hardlinking. \
                Seeding a download uses extra disk space and time.
                """
        }
        explanation += "\n\n" + summary
        pendingFolderChange = FolderChange(
            title: "Change the data folders?",
            explanation: explanation,
            confirmLabel: "Change Folders",
            action: .changeData(to: new))
    }

    func applyPendingFolderChange(copy: Bool) async {
        guard let change = pendingFolderChange, !busy, let current = stack else { return }
        pendingFolderChange = nil
        switch change.action {
        case .moveConfig(let destination):
            begin("Moving the config folder to \(destination.path)…")
            defer { busy = false }
            do {
                try await makeRelocator().moveConfigFolder(from: configFolder, to: destination,
                                                          stack: current, copy: copy, log: logSink)
                let reloaded = try StackConfig.load(from: destination)
                configFolder = destination
                stack = reloaded
                savedStack = reloaded
                store.replaceServices(reloaded.serviceDefinitions(configFolder: destination))
                store.lastError = nil
                reloadSettings()
                succeed("Config folder is now \(destination.path).")
            } catch {
                fail(error)
            }
        case .changeData(let draft):
            begin("Changing the data folders…")
            defer { busy = false }
            do {
                try await makeRelocator().changeDataFolders(new: draft, previous: current,
                                                            configFolder: configFolder, log: logSink)
                stack = draft
                savedStack = draft
                store.replaceServices(draft.serviceDefinitions(configFolder: configFolder))
                succeed("Data folders updated; data-mounting containers were recreated.")
            } catch {
                fail(error)
            }
        }
    }

    // MARK: Teleseerr

    func setTeleseerr(_ value: String, key: TeleseerrSettings.Key) {
        guard var settings = teleseerr else { return }
        settings[key] = value
        teleseerr = settings
        telegramCheck = nil
        seerrCheck = nil
    }

    func toggleReveal(_ key: OverseerrBotSettings.Key) {
        if revealedOverseerrBotKeys.contains(key) { revealedOverseerrBotKeys.remove(key) }
        else { revealedOverseerrBotKeys.insert(key) }
    }

    func toggleReveal(_ key: TeleseerrSettings.Key) {
        if revealedTeleseerrKeys.contains(key) { revealedTeleseerrKeys.remove(key) }
        else { revealedTeleseerrKeys.insert(key) }
    }

    func checkTelegram() async {
        guard !checkingTelegram, let token = teleseerr?[.botToken], !token.isEmpty else {
            telegramCheck = "Enter the bot token first."
            return
        }
        checkingTelegram = true
        telegramCheck = nil
        defer { checkingTelegram = false }
        do {
            let username = try await SettingsValidator().telegramBot(token: token)
            telegramCheck = "Bot @\(username) is reachable."
        } catch {
            telegramCheck = Self.describe(error)
        }
    }

    func checkSeerr() async {
        guard !checkingSeerr, let settings = teleseerr else { return }
        guard let key = settings[.seerrAPIKey], !key.isEmpty else {
            seerrCheck = "Enter the Seerr API key first."
            return
        }
        guard let string = settings[.seerrURL], let url = URL(string: string) else {
            seerrCheck = "SEERR_URL is not a URL."
            return
        }
        guard let host = stack?.hostURL(forInNetworkURL: url) else {
            seerrCheck = "SEERR_URL must be this stack's Seerr (e.g. http://seerr:5055)."
            return
        }
        checkingSeerr = true
        seerrCheck = nil
        defer { checkingSeerr = false }
        do {
            try await SettingsValidator().seerrAPIKey(key, seerrHostURL: host)
            seerrCheck = "Key accepted by Seerr at \(host.absoluteString)."
        } catch {
            seerrCheck = Self.describe(error)
        }
    }

    func saveTeleseerr() async {
        guard !busy, let settings = teleseerr, let stack else { return }
        guard let service = stack.serviceDefinitions(configFolder: configFolder).first(where: { $0.id == "teleseerr" }) else {
            errorText = "Teleseerr is not in the stack."
            return
        }
        begin("Saving Teleseerr settings…")
        defer { busy = false }
        do {
            try await applier.apply(Data(settings.env.text.utf8),
                                    to: configFolder.appending(path: TeleseerrSettings.fileName),
                                    service: service, mode: .recreate, log: logSink)
            succeed("Teleseerr settings saved; the container was recreated.")
        } catch {
            fail(error)
        }
    }

    // MARK: Telegram bot

    /// The bots enabled on disk, with a conflict only when two share a token.
    var telegramBotSelection: TelegramBotSelection? { savedStack?.telegramBot(configFolder: configFolder) }

    func applyTelegramBots() async {
        guard !busy else { return }
        let target = telegramBotsChoice
        let names = TelegramBotSwitcher.names(target)
        begin("Applying the Telegram bots (\(names))…")
        defer { busy = false }
        do {
            try await TelegramBotSwitcher(configFolder: configFolder).apply(enabled: target, log: logSink)
            succeed("Telegram bots: \(names).")
        } catch {
            fail(error)
        }
        if let reloaded = try? StackConfig.load(from: configFolder) {
            stack = reloaded
            savedStack = reloaded
        }
        reloadSettings()
        await store.refresh()
    }

    func overseerrBotValue(_ key: OverseerrBotSettings.Key) -> String { overseerrBot?[key.rawValue] ?? "" }

    func setOverseerrBot(_ value: String, key: OverseerrBotSettings.Key) {
        var env = overseerrBot ?? EnvFile(text: "")
        env[key.rawValue] = value
        overseerrBot = env
    }

    /// Writes `overseerr-bot.env` (600); recreates the bot only when it is enabled.
    func saveOverseerrBot() async {
        guard !busy, let stack else { return }
        var env = overseerrBot ?? EnvFile(text: "")
        env[OverseerrBotSettings.Key.apiURL.rawValue] = OverseerrBotSettings.seerrAPIURL
        for key in OverseerrBotSettings.Key.allCases where env[key.rawValue] == nil { env[key.rawValue] = "" }
        let url = configFolder.appending(path: OverseerrBotSettings.fileName)
        begin("Saving Overseerr bot settings…")
        defer { busy = false }
        do {
            if let service = stack.serviceDefinitions(configFolder: configFolder)
                .first(where: { $0.id == TelegramBot.overseerrBot.rawValue }) {
                try await applier.apply(Data(env.text.utf8), to: url, service: service, mode: .recreate, log: logSink)
                succeed("Overseerr bot settings saved; the container was recreated.")
            } else {
                try env.write(to: url)
                succeed("Overseerr bot settings saved (the bot is not running).")
            }
            overseerrBot = env
        } catch {
            fail(error)
        }
    }

    // MARK: Transmission

    /// Ports the stack forwards on the router (enabled containers only).
    var routerForwardPorts: [(port: Int, proto: String)] {
        stack?.routerForwardedPorts ?? []
    }

    func renewPortMappings() async {
        guard let portMapping, !portMappingBusy else { return }
        portMappingBusy = true
        defer { portMappingBusy = false }
        portMappingStatus = await portMapping.renewNow()
    }

    func transmissionValue(_ key: TransmissionField) -> String {
        guard let settings = transmission else { return "" }
        switch key {
        case .username: return settings.rpcUsername
        case .whitelist: return settings.rpcWhitelist
        case .downloadDir: return settings.downloadDir
        case .incompleteDir: return settings.incompleteDir
        case .watchDir: return settings.watchDir
        }
    }

    func setTransmissionValue(_ value: String, for key: TransmissionField) {
        guard var settings = transmission else { return }
        switch key {
        case .username: settings.rpcUsername = value
        case .whitelist: settings.rpcWhitelist = value
        case .downloadDir: settings.downloadDir = value
        case .incompleteDir: settings.incompleteDir = value
        case .watchDir: settings.watchDir = value
        }
        transmission = settings
    }

    func setPeerPort(_ value: Int) {
        guard var settings = transmission else { return }
        settings.peerPort = value
        transmission = settings
    }

    func setWhitelistEnabled(_ value: Bool) {
        guard var settings = transmission else { return }
        settings.rpcWhitelistEnabled = value
        transmission = settings
    }
    func setSeeding(ratioEnabled: Bool? = nil, ratio: Double? = nil, idleEnabled: Bool? = nil, idleMinutes: Int? = nil) {
        guard var settings = transmission else { return }
        if let ratioEnabled { settings.ratioLimitEnabled = ratioEnabled }
        if let ratio { settings.ratioLimit = max(0, ratio) }
        if let idleEnabled { settings.idleSeedingLimitEnabled = idleEnabled }
        if let idleMinutes { settings.idleSeedingLimit = max(1, idleMinutes) }
        transmission = settings
    }

    func setAuthenticationRequired(_ value: Bool) {
        guard var settings = transmission else { return }
        settings.rpcAuthenticationRequired = value
        transmission = settings
    }

    func saveTransmission() async {
        guard !busy, var settings = transmission, let stack else { return }
        guard let service = stack.serviceDefinitions(configFolder: configFolder).first(where: { $0.id == "transmission" }) else {
            errorText = "Transmission is not in the stack."
            return
        }
        if !transmissionPasswordDraft.isEmpty { settings.setRPCPassword(transmissionPasswordDraft) }
        // Sign-in is decided by USER/PASS in transmission.env (the image overrides settings.json).
        let envURL = configFolder.appending(path: TransmissionLogin.envFile)
        let oldEnv = (try? EnvFile.load(envURL)) ?? EnvFile(text: "")
        let newEnv: EnvFile
        do {
            newEnv = try TransmissionLogin.updated(oldEnv, required: settings.rpcAuthenticationRequired,
                                                   username: settings.rpcUsername, newPassword: transmissionPasswordDraft)
        } catch {
            fail(error)
            return
        }
        begin("Saving Transmission settings…")
        defer { busy = false }
        do {
            try newEnv.write(to: envURL)
            let data = try settings.jsonData()
            // stop → write settings.json → `up -d`, which also recreates the container for a changed env file.
            try await applier.apply(data, to: configFolder.appending(path: TransmissionSettings.relativePath),
                                    service: service, mode: .stopWriteStart, log: logSink)
            transmission = settings
            transmissionPasswordDraft = ""
            succeed("Transmission settings saved; the container was stopped, updated and started.")
        } catch {
            try? oldEnv.write(to: envURL)
            fail(error)
        }
    }

    // MARK: FlareSolverr

    var flareSolverrLogLevel: String {
        stack?.containers.first { $0.id == "flaresolverr" }?.environment["LOG_LEVEL"] ?? "info"
    }

    func applyFlareSolverr(logLevel: String) async {
        guard !busy, let current = stack,
              var draft = stack,
              let index = draft.containers.firstIndex(where: { $0.id == "flaresolverr" }) else {
            errorText = "FlareSolverr is not in the stack."
            return
        }
        guard draft.containers[index].environment["LOG_LEVEL"] != logLevel else {
            status = "FlareSolverr already logs at \(logLevel)."
            return
        }
        draft.containers[index].environment["LOG_LEVEL"] = logLevel
        begin("Applying FlareSolverr LOG_LEVEL=\(logLevel)…")
        defer { busy = false }
        do {
            try await applier.applyStack(draft, previous: current, configFolder: configFolder,
                                         changed: ["flaresolverr"], log: logSink)
            stack = draft
            savedStack = draft
            store.replaceServices(draft.serviceDefinitions(configFolder: configFolder))
            succeed("FlareSolverr recreated with LOG_LEVEL=\(logLevel).")
        } catch { fail(error) }
    }

    // MARK: Tunnel

    var tunnelMetricsPort: Int {
        if let metrics = tunnel?.metrics,
           let last = metrics.split(separator: ":").last,
           let port = Int(last) {
            return port
        }
        return stack?.containers.first { $0.id == "cloudflared" }?.ports.first?.host ?? 20241
    }

    var routeTargets: [RouteTarget] {
        (stack?.containers ?? []).compactMap { spec in
            guard spec.enabled, let port = spec.ports.first(where: { $0.proto == "tcp" }) else { return nil }
            return RouteTarget(id: spec.id, service: "http://\(spec.id):\(port.container)")
        }
    }

    func checkTunnel() async {
        tunnelReady = nil
        tunnelStatusText = "Checking…"
        do {
            try await SettingsValidator().tunnelReady(metricsPort: tunnelMetricsPort)
            tunnelReady = true
            tunnelStatusText = "Connected to Cloudflare."
        } catch {
            tunnelReady = false
            tunnelStatusText = Self.describe(error)
        }
    }

    func addTunnelRoute(hostname rawHostname: String, serviceID: String?) async {
        guard !busy, let config = tunnel, let stack else { return }
        let hostname = rawHostname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hostname.isEmpty, !hostname.contains(" "), !hostname.contains("://") else {
            errorText = "Enter a bare hostname such as media.example.com."
            return
        }
        guard config.routes.allSatisfy({ $0.hostname != hostname }) else {
            errorText = "\(hostname) already has a route."
            return
        }
        guard let serviceID, let target = routeTargets.first(where: { $0.id == serviceID }) else {
            errorText = "Choose the service the hostname should reach."
            return
        }
        begin("Adding \(hostname) → \(target.service)…")
        defer { busy = false }
        let admin = TunnelAdmin(configFolder: configFolder, stack: stack)
        do {
            try await admin.createDNSRoute(hostname: hostname, tunnelID: config.tunnelID)
        } catch {
            fail(error)
            return
        }
        var updated = config
        updated.routes.append(TunnelRoute(hostname: hostname, service: target.service))
        do {
            try await applyTunnel(updated, stack: stack)   // restores the previous config.yml itself on failure
        } catch {
            // Compensate: the DNS record must not outlive a route that was not applied.
            reloadTunnel()
            do {
                try await admin.deleteDNSRoute(hostname: hostname, tunnelID: config.tunnelID)
                fail(error)
            } catch let cleanup {
                errorText = "\(error). The DNS record for \(hostname) could not be removed (\(cleanup)); delete it in Cloudflare."
            }
            return
        }
        tunnel = updated
        newRouteHostname = ""
        newRouteServiceID = nil
        // The route is live from here on; verification only reports.
        do {
            try await admin.verifyDNSRoute(hostname: hostname, tunnelID: config.tunnelID, validator: SettingsValidator())
            succeed("Added \(hostname) → \(target.service); cloudflared restarted; DNS verified.")
        } catch let error as ValidationError {
            succeed("Added \(hostname) → \(target.service); cloudflared restarted. \(error.description) — check again in a minute.")
        } catch {
            errorText = "Added \(hostname) → \(target.service), but its DNS record could not be verified: \(error)"
        }
    }

    func removeTunnelRoute(_ route: TunnelRoute) async {
        guard !busy, let config = tunnel, let stack else { return }
        begin("Removing \(route.hostname)…")
        defer { busy = false }
        let admin = TunnelAdmin(configFolder: configFolder, stack: stack)
        var updated = config
        updated.routes.removeAll { $0.hostname == route.hostname }
        // Config first: if it fails, the route and its DNS record both stay as they were.
        do {
            try await applyTunnel(updated, stack: stack)
        } catch {
            reloadTunnel()
            fail(error)
            return
        }
        tunnel = updated
        do {
            try await admin.deleteDNSRoute(hostname: route.hostname, tunnelID: config.tunnelID)
            succeed("Removed \(route.hostname); cloudflared restarted.")
        } catch {
            errorText = "Removed \(route.hostname) from the tunnel, but its DNS record could not be deleted (\(error)); delete it in Cloudflare."
        }
    }

    private func applyTunnel(_ config: TunnelConfig, stack: StackConfig) async throws {
        guard let service = stack.serviceDefinitions(configFolder: configFolder).first(where: { $0.id == "cloudflared" }) else {
            throw SettingsError("cloudflared is not in the stack")
        }
        try await applier.apply(Data(config.yaml.utf8),
                                to: configFolder.appending(path: TunnelConfig.folder).appending(path: "config.yml"),
                                service: service, mode: .restart, log: logSink)
    }

    func loginCloudflare() async {
        guard !busy, let stack else { return }
        begin("Signing in to Cloudflare…")
        defer { busy = false }
        let admin = TunnelAdmin(configFolder: configFolder, stack: stack)
        let sink = logSink
        // The login URL carries a one-time token: open it, never show it in the log.
        let redactedLog: SettingsApplier.Log = { line in
            sink(line.contains("https://") ? "Opened the Cloudflare sign-in page in your browser." : line)
        }
        do {
            try await admin.login(openURL: { url in
                Task { @MainActor in NSWorkspace.shared.open(url) }
            }, log: redactedLog)
            accountCertPresent = admin.hasAccountCert
            succeed("Signed in; the account certificate is installed.")
        } catch {
            fail(error)
        }
    }

    // MARK: Connections

    func refreshConnections() async {
        guard !checkingConnections, let stack else { return }
        checkingConnections = true
        defer { checkingConnections = false }
        errorText = nil
        let auditor = ConnectionAuditor(configFolder: configFolder, stack: stack, applier: applier)
        connections = await auditor.audit()
        status = connections.allSatisfy { $0.status == .ok }
            ? "All \(connections.count) connection checks pass."
            : "\(connections.filter { $0.status != .ok }.count) of \(connections.count) connection checks need attention."
    }

    func fix(_ check: ConnectionCheck) async {
        guard !busy, let stack else { return }
        begin("Fixing \(check.title)…")
        defer { busy = false }
        let auditor = ConnectionAuditor(configFolder: configFolder, stack: stack, applier: applier)
        do {
            try await auditor.fix(check, log: logSink)
            succeed("\(check.title): fixed.")
        } catch {
            fail(error)
        }
        checkingConnections = true
        connections = await ConnectionAuditor(configFolder: configFolder, stack: stack, applier: applier).audit()
        checkingConnections = false
    }

    func fixAll() async {
        guard !busy, let stack else { return }
        begin("Fixing every fixable connection…")
        defer { busy = false }
        let auditor = ConnectionAuditor(configFolder: configFolder, stack: stack, applier: applier)
        var fixed = 0
        var failures: [String] = []
        for check in connections where check.fixable {
            do {
                try await auditor.fix(check, log: logSink)
                fixed += 1
            } catch {
                failures.append("\(check.title): \(Self.describe(error))")
            }
        }
        checkingConnections = true
        connections = await ConnectionAuditor(configFolder: configFolder, stack: stack, applier: applier).audit()
        checkingConnections = false
        if failures.isEmpty {
            succeed("Fixed \(fixed) connection(s).")
        } else {
            errorText = "Fixed \(fixed); \(failures.count) failed.\n" + failures.joined(separator: "\n")
            status = nil
        }
    }
}

/// Editable Transmission fields (everything else stays in its web UI).
enum TransmissionField: String, CaseIterable, Identifiable {
    case username, whitelist, downloadDir, incompleteDir, watchDir

    var id: String { rawValue }

    var title: String {
        switch self {
        case .username: "RPC username"
        case .whitelist: "RPC whitelist (comma-separated IPs)"
        case .downloadDir: "Download folder"
        case .incompleteDir: "Incomplete folder"
        case .watchDir: "Watch folder"
        }
    }
}

