import AppKit
import MediaStackCore

/// MediaStack's own updates: wiring for this bundle plus the AppKit side (confirmation, quitting).
extension AppUpdateController {
    /// `MSUpdateRepository` (`owner/name`) in Info.plist names the GitHub repository. Test instances
    /// (`--config`, forced onboarding) and copies run outside an app bundle never check.
    static func forThisApp(testInstance: Bool) -> AppUpdateController {
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let repository = (bundle.object(forInfoDictionaryKey: "MSUpdateRepository") as? String)?
            .trimmingCharacters(in: .whitespaces)
        let disabledReason: String? = if testInstance {
            "Update checks are off for test instances (--config)."
        } else if bundle.bundleURL.pathExtension != "app" {
            "Update checks are off: MediaStack is not running from an app bundle."
        } else if repository?.isEmpty ?? true {
            "Update checks are off: this build names no update repository (MSUpdateRepository)."
        } else {
            nil
        }
        guard disabledReason == nil, let repository, let identifier = bundle.bundleIdentifier else {
            return AppUpdateController(currentVersion: version, checker: nil, installer: nil,
                                       disabledReason: disabledReason ?? "Update checks are off for this copy.")
        }
        return AppUpdateController(
            currentVersion: version,
            checker: AppReleaseChecker(repository: repository, currentVersion: version),
            installer: AppUpdateInstaller(currentBundle: bundle.bundleURL, bundleIdentifier: identifier),
            notifier: UserNotifier())
    }

    /// Asks first (the app quits and reopens), then installs; quits when the helper has taken over.
    func confirmAndInstall() {
        guard let release = availableUpdate, !installing else { return }
        if let problem = installProblem {
            let alert = NSAlert()
            alert.messageText = "MediaStack cannot update itself"
            alert.informativeText = problem
            alert.runModal()
            return
        }
        let alert = NSAlert()
        alert.messageText = "Install MediaStack \(release.version) and relaunch?"
        alert.informativeText = """
            MediaStack downloads and verifies the update, quits, replaces itself and opens again. \
            The containers and Plex keep running.

            On builds without a developer signature, macOS may ask again for Local Network permission.
            """
        alert.addButton(withTitle: "Install & Relaunch")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            if await install() { NSApp.terminate(nil) }
        }
    }
}
