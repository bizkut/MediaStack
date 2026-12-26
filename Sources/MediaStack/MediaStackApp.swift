import AppKit
import MediaStackCore
import os
import SwiftUI
import ServiceManagement
import UserNotifications

@main
struct MediaStackApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store: ServiceStore
    @State private var settings: SettingsModel
    @State private var onboarding: OnboardingModel?
    private let persistsConfigLocation: Bool
    private let diskMonitor: DiskMonitorLoop?
    private let portMapper: PortMappingService?
    private let appUpdate: AppUpdateController
    private let playbackWatcher = PlexPlaybackWatcher(notifier: UserNotifier())

    init() {
        let arguments = CommandLine.arguments
        // `--register-login-item` / `--unregister-login-item`: set "Open at Login" for this bundle and exit
        // (used by scripts/install-app.sh on the /Applications copy; the General settings tab does the same).
        if arguments.contains("--register-login-item") || arguments.contains("--unregister-login-item") {
            do {
                if arguments.contains("--register-login-item") { try SMAppService.mainApp.register() }
                else { try SMAppService.mainApp.unregister() }
                print("login item status: \(SMAppService.mainApp.status.rawValue) (0 notRegistered, 1 enabled, 2 requiresApproval, 3 notFound)")
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("login item: \(error)\n".utf8))
                exit(1)
            }
        }
        // `--config FOLDER` overrides the stored config folder (used for testing safely).
        // Hidden: `--onboarding` forces the wizard, `--onboarding-home DIR` redirects Plex to a
        // throwaway home (screenshots never touch the real home, Plex or preferences domain).
        let hasConfigFlag = arguments.contains("--config")
        let configArgument = argumentValue("--config", in: arguments)
            .map { URL(fileURLWithPath: $0) }
        let forcedOnboarding = arguments.contains("--onboarding")
        let storedFolder = ConfigLocation.stored
        let storedIsStack: Bool = {
            guard let storedFolder else { return false }
            if case .stack = ConfigFolderInspection.inspect(storedFolder) { return true }
            return false
        }()
        let showOnboarding = forcedOnboarding || (!hasConfigFlag && !storedIsStack)
        Logger(subsystem: "local.media.MediaStack", category: "startup").notice("""
            args=\(arguments.dropFirst().joined(separator: " "), privacy: .public) \
            stored=\(storedFolder?.path ?? "nil", privacy: .public) \
            standard=\(UserDefaults.standard.string(forKey: ConfigLocation.key) ?? "nil", privacy: .public) \
            inspect=\(storedFolder.map { String(describing: ConfigFolderInspection.inspect($0)).prefix(80) } ?? "n/a", privacy: .public) \
            forced=\(forcedOnboarding, privacy: .public) onboarding=\(showOnboarding, privacy: .public)
            """)
        let configFolder = showOnboarding
            ? FileManager.default.temporaryDirectory.appending(path: "MediaStack-Onboarding")
            : configArgument ?? storedFolder ?? ConfigLocation.fallback
        persistsConfigLocation = !hasConfigFlag && !forcedOnboarding

        let stack: StackConfig?
        let loadError: String?
        if showOnboarding {
            stack = nil
            loadError = nil
        } else if !hasConfigFlag && storedIsStack {
            // Adopt a copied folder: compose.yml is always regenerated; PUID/PGID/time zone follow this Mac.
            do {
                let adoption = try StackAdopter().adopt(configFolder: configFolder)
                stack = adoption.stack
                loadError = nil
                if !adoption.changedFields.isEmpty {
                    NSLog("%@", "MediaStack adopted \(configFolder.path): updated "
                          + adoption.changedFields.joined(separator: ", "))
                }
            } catch {
                stack = nil
                loadError = "Cannot adopt \(configFolder.appending(path: StackConfig.fileName).path): \(error)"
            }
        } else {
            do {
                stack = try StackConfig.load(from: configFolder)
                loadError = nil
            } catch {
                stack = nil
                loadError = "Cannot load \(configFolder.appending(path: StackConfig.fileName).path): \(error)"
            }
        }

        let store = ServiceStore(services: showOnboarding ? [] : stack?.serviceDefinitions(configFolder: configFolder) ?? [],
                                 notifier: UserNotifier())
        if let loadError { store.lastError = loadError }
        if !showOnboarding {
            store.startPolling(every: .seconds(30))
            // Check upstream now and every 6 hours; installing always needs a click.
            store.startUpdateChecks()
        }
        _store = State(initialValue: store)

        // Router port forwarding only for the stored stack (never for `--config` test copies or
        // forced onboarding), and started before Settings so its status is available there.
        let portMapper: PortMappingService?
        if persistsConfigLocation && !showOnboarding, let stack {
            let service = PortMappingService()
            service.start(ports: stack.routerForwardedPorts, labels: stack.routerForwardLabels)
            portMapper = service
        } else {
            portMapper = nil
        }
        self.portMapper = portMapper

        // MediaStack's own releases: first check after 1 minute, then every 6 hours; never auto-installs.
        let appUpdate = AppUpdateController.forThisApp(testInstance: hasConfigFlag || forcedOnboarding)
        appUpdate.start()
        self.appUpdate = appUpdate

        _settings = State(initialValue: SettingsModel(configFolder: configFolder, stack: stack, store: store,
                                                      persistsConfigLocation: persistsConfigLocation,
                                                      portMapping: portMapper, appUpdate: appUpdate))

        if showOnboarding {
            let home: URL
            if let path = argumentValue("--onboarding-home", in: arguments) {
                home = URL(fileURLWithPath: path)
            } else if forcedOnboarding {
                home = FileManager.default.temporaryDirectory.appending(path: "MediaStack-Onboarding-Home")
            } else {
                home = FileManager.default.homeDirectoryForCurrentUser
            }
            // The test wizard must not quit/start the real Plex or write its preferences domain.
            let bundleID = forcedOnboarding ? "local.media.MediaStack.OnboardingTest" : PlexLink.defaultBundleID
            let plex = PlexLink(bundleID: bundleID, homeDirectory: home)
            let defaults = Bundle.main.resourceURL?.appending(path: "Defaults")
            _onboarding = State(initialValue: OnboardingModel(defaults: defaults, plex: plex,
                                                              persistsConfigLocation: persistsConfigLocation))
        } else {
            _onboarding = State(initialValue: nil)
        }

        // Low-space warnings for the config and data volumes (once per volume per day); only for the stored
        // stack, never for `--config` test copies or forced onboarding.
        if persistsConfigLocation && !showOnboarding && stack != nil {
            let loop = DiskMonitorLoop(monitor: DiskMonitor(notifier: UserNotifier()), configFolder: configFolder, stack: stack)
            loop.start()
            diskMonitor = loop
        } else {
            diskMonitor = nil
        }
        // "Someone started watching" notifications; same rule, so a test copy never posts a second one.
        if persistsConfigLocation && !showOnboarding { startPlaybackWatcher(stack) }
        // Keep Plex's preferences in the config folder: once at launch, then hourly, and only
        // while the home Plex data link points into this folder. `--config` test copies are left alone.
        if !showOnboarding && !hasConfigFlag && stack != nil {
            let folder = configFolder
            Task.detached {
                let link = PlexLink()
                while !Task.isCancelled {
                    if link.isPlexDataLinked(to: folder) {
                        _ = try? await link.exportPreferencesIfChanged(configFolder: folder)
                    }
                    try? await Task.sleep(for: .seconds(3600))
                }
            }
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarContent(store: store, appUpdate: appUpdate)
        } label: {
            MenuBarLabel(store: store, appUpdate: appUpdate)
        }
        .menuBarExtraStyle(.window)

        Window("MediaStack", id: ControlPanel.windowID) {
            if let onboarding {
                OnboardingView(model: onboarding) { folder, stack in
                    finishOnboarding(folder: folder, stack: stack)
                }
                .frame(minWidth: 760, minHeight: 580)
                .onAppear {
                    NSApp.setActivationPolicy(.regular)
                    NSApp.activate()
                }
            } else {
                ControlPanel(store: store)
                    .frame(minWidth: 760, minHeight: 460)
                    .onAppear {
                        // Window visible: Dock icon + fast polling.
                        NSApp.setActivationPolicy(.regular)
                        NSApp.activate()
                        store.startPolling(every: .seconds(5))
                    }
                    .onDisappear {
                        // Window closed: menu bar only, slow polling.
                        NSApp.setActivationPolicy(.accessory)
                        store.startPolling(every: .seconds(30))
                    }
            }
        }
        .defaultSize(width: 900, height: 620)
        // With a MenuBarExtra in the scene list SwiftUI would not show the window at launch.
        .defaultLaunchBehavior(.presented)

        Settings {
            SettingsWindow(model: settings)
        }
    }

    /// The wizard stored the folder and started the stack; swap in the real store and open the panel.
    @MainActor private func finishOnboarding(folder: URL, stack: StackConfig) {
        let store = ServiceStore(services: stack.serviceDefinitions(configFolder: folder), notifier: UserNotifier())
        store.startPolling(every: .seconds(5))
        store.startUpdateChecks()
        self.store = store
        self.settings = SettingsModel(configFolder: folder, stack: stack, store: store,
                                      persistsConfigLocation: persistsConfigLocation, appUpdate: appUpdate)
        self.onboarding = nil
        if persistsConfigLocation { startPlaybackWatcher(stack) }
        NSApp.activate(ignoringOtherApps: true)
    }

    private func startPlaybackWatcher(_ stack: StackConfig?) {
        guard stack?.plex?.enabled == true else { return }
        Task { [playbackWatcher] in await playbackWatcher.start() }
    }
}

/// `--flag VALUE`: the argument after the flag (ignored when missing).
private func argumentValue(_ flag: String, in arguments: [String]) -> String? {
    guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
    return arguments[index + 1]
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        Task { _ = try? await center.requestAuthorization(options: [.alert, .sound]) }
    }

    /// Show banners even while MediaStack is frontmost.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    /// Clicking a notification opens the Control Panel on that service
    /// (identifiers are `<kind>.<serviceID>`).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let serviceID = response.notification.request.identifier.split(separator: ".").last.map(String.init)
        await MainActor.run {
            NotificationCenter.default.post(name: .openControlPanel, object: serviceID)
        }
    }
}

extension Notification.Name {
    static let openControlPanel = Notification.Name("MediaStack.openControlPanel")
}

/// Posts macOS notifications through the user notification center.
struct UserNotifier: Notifier {
    func post(identifier: String, title: String, body: String, image: Data?) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        // Attachments come from a file, which the notification center takes over when the request is added.
        // An unreadable image only costs the picture, never the notification.
        let file = FileManager.default.temporaryDirectory.appending(path: "notification-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: file) }
        if let image, (try? image.write(to: file)) != nil,
           let attachment = try? UNNotificationAttachment(identifier: "image", url: file) {
            content.attachments = [attachment]
        }
        let center = UNUserNotificationCenter.current()
        do {
            try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
        } catch where !content.attachments.isEmpty {
            // The image is only fully checked here (`UNError.attachmentCorrupt` and the like).
            content.attachments = []
            try? await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
        } catch {}
    }
}

/// The menu-bar icon. It is always alive, so it also opens the Control Panel for notification clicks.
struct MenuBarLabel: View {
    var store: ServiceStore
    var appUpdate: AppUpdateController
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    /// `--open-settings` (verification) opens the Settings window once at launch.
    @MainActor private static var openedSettingsAtLaunch = false

    /// The outline logo as a template image (macOS tints it for the menu bar).
    @MainActor private static let logo: NSImage = {
        let image = NSImage(named: "MenuBarIcon") ?? NSImage(systemSymbolName: "play.tv", accessibilityDescription: "MediaStack")!
        image.isTemplate = true
        return image
    }()

    /// Shown next to the logo only when something needs attention.
    private var badge: String? {
        if !store.servicesWithUpdates.isEmpty || appUpdate.availableUpdate != nil { return "arrow.down.circle" }
        if case .ok = store.overall { return nil }
        return store.overall.symbol
    }

    var body: some View {
        HStack(spacing: 3) {
            Image(nsImage: Self.logo)
            if let badge { Image(systemName: badge) }
        }
            .onReceive(NotificationCenter.default.publisher(for: .openControlPanel)) { note in
                if let id = note.object as? String, store.services.contains(where: { $0.id == id }) {
                    store.selection = id
                }
                openWindow(id: ControlPanel.windowID)
                NSApp.activate()
            }
            .task {
                guard ProcessInfo.processInfo.arguments.contains("--open-settings"),
                      !Self.openedSettingsAtLaunch else { return }
                Self.openedSettingsAtLaunch = true
                try? await Task.sleep(for: .seconds(1))
                NSApp.setActivationPolicy(.regular)
                openSettings()
                NSApp.activate(ignoringOtherApps: true)
            }
    }
}

extension OverallHealth {
    var symbol: String {
        switch self {
        case .ok: "play.tv"
        case .warning: "exclamationmark.triangle"
        case .error: "exclamationmark.octagon"
        }
    }
}

extension ServiceState {
    var color: Color {
        switch self {
        case .running: .green
        case .starting: .yellow
        case .degraded: .orange
        case .stopped, .crashed: .red
        case .unknown: .gray
        }
    }

    var title: String { rawValue.capitalized }
}

extension ServiceGroup {
    var title: String {
        switch self {
        case .mediaServer: "Media server"
        case .requests: "Requests"
        case .indexers: "Indexers"
        case .downloaders: "Downloaders"
        case .arr: "Arr"
        case .automation: "Automation"
        case .network: "Network"
        }
    }
}

struct StatusDot: View {
    var state: ServiceState

    var body: some View {
        Circle().fill(state.color).frame(width: 9, height: 9)
            .accessibilityLabel(state.title)
    }
}

