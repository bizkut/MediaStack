import Foundation
import Observation

public enum OverallHealth: Sendable, Equatable {
    case ok, warning, error

    /// Worst state wins: anything stopped/crashed/unknown is an error, starting/degraded a warning.
    public init(_ states: some Sequence<ServiceState>) {
        var result = OverallHealth.ok
        for state in states {
            switch state {
            case .running: continue
            case .starting, .degraded: if result == .ok { result = .warning }
            case .stopped, .crashed, .unknown: self = .error; return
            }
        }
        self = result
    }
}

/// Posts user-visible notifications (UNUserNotificationCenter in the app).
public protocol Notifier: Sendable {
    /// `image` is JPEG data shown next to the text.
    func post(identifier: String, title: String, body: String, image: Data?) async
}

extension Notifier {
    public func post(identifier: String, title: String, body: String) async {
        await post(identifier: identifier, title: title, body: body, image: nil)
    }
}

public struct NoNotifier: Notifier {
    public init() {}
    public func post(identifier: String, title: String, body: String, image: Data?) async {}
}

/// Remembers which release was already announced per service, across launches.
public protocol UpdateLedger: Sendable {
    func announcedRelease(for serviceID: String) -> String?
    func recordAnnounced(_ release: String, for serviceID: String)
    /// The last completed update check, so a relaunch does not query every registry again.
    func lastCheck() -> (date: Date, results: [String: UpdateInfo])?
    func recordCheck(_ date: Date, results: [String: UpdateInfo])
}

extension UpdateLedger {
    public func lastCheck() -> (date: Date, results: [String: UpdateInfo])? { nil }
    public func recordCheck(_ date: Date, results: [String: UpdateInfo]) {}
}

public struct UserDefaultsLedger: UpdateLedger, @unchecked Sendable {
    private let defaults: UserDefaults
    private let key = "announcedReleases"

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func announcedRelease(for serviceID: String) -> String? {
        (defaults.dictionary(forKey: key) as? [String: String])?[serviceID]
    }

    public func recordAnnounced(_ release: String, for serviceID: String) {
        var all = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        all[serviceID] = release
        defaults.set(all, forKey: key)
    }

    private struct SavedCheck: Codable { var date: Date; var results: [String: UpdateInfo] }
    private let checkKey = "lastUpdateCheck"

    public func lastCheck() -> (date: Date, results: [String: UpdateInfo])? {
        guard let data = defaults.data(forKey: checkKey),
              let saved = try? JSONDecoder().decode(SavedCheck.self, from: data) else { return nil }
        return (saved.date, saved.results)
    }

    public func recordCheck(_ date: Date, results: [String: UpdateInfo]) {
        if let data = try? JSONEncoder().encode(SavedCheck(date: date, results: results)) {
            defaults.set(data, forKey: checkKey)
        }
    }
}

/// UI state: latest status per service, polling, in-flight actions, and updates.
@MainActor @Observable
public final class ServiceStore {
    public private(set) var services: [ServiceDefinition]
    public private(set) var statuses: [String: ServiceStatus] = [:]
    public private(set) var busy: Set<String> = []
    public var lastError: String?
    /// Service shown in the Control Panel (set by the UI and by notification clicks).
    public var selection: String?

    public private(set) var updates: [String: UpdateInfo] = [:]
    public private(set) var updating: Set<String> = []
    public private(set) var updateLogs: [String: [String]] = [:]
    public private(set) var checkingForUpdates = false
    public private(set) var lastUpdateCheck: Date?

    private let checker: StatusChecker
    private let controller: ServiceController
    private let updateChecker: UpdateChecker
    private let updater: ServiceUpdater
    private let notifier: any Notifier
    private let ledger: any UpdateLedger
    private var pollInterval: Duration = .seconds(30)
    private var pollTask: Task<Void, Never>?
    private var updateCheckTask: Task<Void, Never>?

    public init(services: [ServiceDefinition], checker: StatusChecker = .init(),
                controller: ServiceController = .init(), updateChecker: UpdateChecker = .init(),
                updater: ServiceUpdater? = nil, notifier: any Notifier = NoNotifier(),
                ledger: any UpdateLedger = UserDefaultsLedger()) {
        self.services = services
        self.checker = checker
        self.controller = controller
        self.updateChecker = updateChecker
        self.updater = updater ?? ServiceUpdater(controller: controller, checker: checker)
        self.notifier = notifier
        self.ledger = ledger
    }

    /// Services with a newer upstream release, in dependency order.
    public var servicesWithUpdates: [ServiceDefinition] {
        ServiceController.startOrder(services).filter { updates[$0.id]?.updateAvailable == true }
    }

    public var overall: OverallHealth {
        OverallHealth(services.map { statuses[$0.id]?.state ?? .unknown })
    }

    public func refresh() async {
        let results = await checker.check(services)
        for status in results { statuses[status.id] = status }
    }

    public func replaceServices(_ services: [ServiceDefinition]) {
        let newIDs = Set(services.map(\.id))
        self.services = services
        for id in statuses.keys where !newIDs.contains(id) { statuses.removeValue(forKey: id) }
        for id in updates.keys where !newIDs.contains(id) { updates.removeValue(forKey: id) }
        for id in busy where !newIDs.contains(id) { busy.remove(id) }
        for id in updating where !newIDs.contains(id) { updating.remove(id) }
    }

    /// Polls until `stopPolling`; changing the interval restarts the loop immediately.
    public func startPolling(every interval: Duration) {
        pollInterval = interval
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                guard let interval = self?.pollInterval else { return }
                try? await Task.sleep(for: interval)
            }
        }
    }

    public func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    public func perform(_ action: ServiceAction, on id: String) async {
        guard let service = services.first(where: { $0.id == id }), !busy.contains(id) else { return }
        busy.insert(id)
        defer { busy.remove(id) }
        do {
            try await controller.perform(action, on: service)
        } catch {
            lastError = "\(service.name): \(error)"
        }
        statuses[id] = await checker.check(service)
    }

    /// Start All in dependency order, Stop All in reverse. Continues past failures.
    public func performAll(_ action: ServiceAction) async {
        var ordered = ServiceController.startOrder(services)
        if action == .stop { ordered.reverse() }
        for service in ordered { await perform(action, on: service.id) }
    }
}

extension ServiceStore {
    /// Minimum age of the saved check before a launch queries the registries again.
    public static let relaunchCheckInterval: TimeInterval = 3600
    /// Next attempt after a registry answered HTTP 429.
    public static let rateLimitRetry: Duration = .seconds(30 * 60)

    /// Checks every updatable service against upstream. Announces each new release once.
    /// Returns true when a registry rate-limited the check (the caller retries sooner).
    @discardableResult
    public func checkForUpdates() async -> Bool {
        guard !checkingForUpdates else { return false }
        checkingForUpdates = true
        defer { checkingForUpdates = false }
        let checker = updateChecker
        let targets = services.filter { $0.updater != nil }.map { ($0, statuses[$0.id]?.version) }
        let results = await withTaskGroup(of: (String, UpdateInfo?).self) { group in
            for (service, running) in targets {
                group.addTask { (service.id, await checker.check(service, runningVersion: running)) }
            }
            var collected: [(String, UpdateInfo?)] = []
            for await result in group { collected.append(result) }
            return collected
        }
        var announce: [ServiceDefinition] = []
        var rateLimited = false
        for (id, info) in results {
            guard var info, let service = services.first(where: { $0.id == id }) else { continue }
            if info.rateLimited == true {
                rateLimited = true
                // Keep the last good answer; a busy registry is not a failed service.
                if var previous = updates[id], previous.error == nil {
                    previous.note = "Registry busy (rate limit); showing the check from "
                        + previous.checkedAt.formatted(date: .omitted, time: .shortened) + ", retrying in 30 min"
                    info = previous
                }
            }
            updates[id] = info
            if info.updateAvailable, let release = info.releaseKey, ledger.announcedRelease(for: id) != release {
                ledger.recordAnnounced(release, for: id)
                announce.append(service)
            }
        }
        let checkedAt = Date()
        lastUpdateCheck = checkedAt
        if !rateLimited { ledger.recordCheck(checkedAt, results: updates) }
        for service in ServiceController.startOrder(announce) {
            let info = updates[service.id]
            await notifier.post(
                identifier: "update-available.\(service.id)",
                title: "\(service.name) update available",
                body: [info?.installed, info?.available].compactMap { $0 }.joined(separator: " → ")
                    + " · open MediaStack to update")
        }
        return rateLimited
    }

    /// Checks every `interval`. A check saved less than an hour ago is shown at launch instead of
    /// querying every registry again (relaunches); a rate-limited check is retried after 30 minutes.
    public func startUpdateChecks(every interval: Duration = .seconds(6 * 3600)) {
        updateCheckTask?.cancel()
        var firstDelay: Duration = .zero
        if let saved = ledger.lastCheck() {
            for service in services where service.updater != nil {
                if let info = saved.results[service.id] { updates[service.id] = info }
            }
            lastUpdateCheck = saved.date
            let age = Date().timeIntervalSince(saved.date)
            if age >= 0, age < Self.relaunchCheckInterval {
                firstDelay = .seconds(Self.relaunchCheckInterval - age)
            }
        }
        updateCheckTask = Task { [weak self] in
            if firstDelay > .zero { try? await Task.sleep(for: firstDelay) }
            await self?.refresh()
            while !Task.isCancelled {
                let limited = await self?.checkForUpdates() ?? false
                try? await Task.sleep(for: limited ? Self.rateLimitRetry : interval)
            }
        }
    }

    /// Installs the checked release for one service. Only ever called from a user action.
    public func update(_ id: String, force: Bool = false) async {
        guard let service = services.first(where: { $0.id == id }), !busy.contains(id),
              let info = updates[id], info.updateAvailable || force else { return }
        busy.insert(id)
        updating.insert(id)
        updateLogs[id] = []
        defer {
            busy.remove(id)
            updating.remove(id)
        }
        let target = info.available ?? info.remoteDigest ?? "latest"
        appendLog(id, "updating \(service.name) \(info.installed ?? "?") → \(target)")
        do {
            try await updater.update(service, to: info) { [weak self] line in
                await self?.appendLog(id, line)
            }
            appendLog(id, "done")
            await notifier.post(identifier: "update-done.\(id)", title: "\(service.name) updated",
                                body: "Now running \(target).")
        } catch {
            let rolledBack = (error as? UpdateError)?.rolledBack == true
            appendLog(id, "failed: \(error)")
            lastError = "\(service.name) update failed: \(error)"
            await notifier.post(identifier: "update-failed.\(id)",
                                title: rolledBack ? "\(service.name) update rolled back" : "\(service.name) update failed",
                                body: "\(error)")
        }
        statuses[id] = await checker.check(service)
        if let refreshed = await updateChecker.check(service, runningVersion: statuses[id]?.version),
           refreshed.rateLimited != true {
            updates[id] = refreshed
            if let lastUpdateCheck { ledger.recordCheck(lastUpdateCheck, results: updates) }
        }
    }

    /// Updates every service with an available update, one at a time in dependency order.
    public func updateAll() async {
        for service in servicesWithUpdates { await update(service.id) }
    }

    private func appendLog(_ id: String, _ line: String) {
        updateLogs[id, default: []].append(line)
        if updateLogs[id]!.count > 500 { updateLogs[id]!.removeFirst(updateLogs[id]!.count - 500) }
    }
}
