import Foundation
import MediaStackCore

let usage = """
    usage: mediastackctl [--config FOLDER] status [--json]
           mediastackctl [--config FOLDER] updates [--json]
           mediastackctl [--config FOLDER] update SERVICE_ID [--force]
           mediastackctl [--config FOLDER] compose
           mediastackctl [--config FOLDER] add PRESET
           mediastackctl [--config FOLDER] connections [--fix] [--json]
           mediastackctl [--config FOLDER] portmap [--json]
           mediastackctl [--config FOLDER] portmap --apply
           mediastackctl [--config FOLDER] telegram-bot [teleseerr|overseerr-bot|both|none]
           mediastackctl [--config FOLDER] init --data DATA_FOLDER [--defaults DIR] [--project NAME]
           mediastackctl [--config FOLDER] init --fresh --data DATA_FOLDER [--project NAME]
           mediastackctl [--config FOLDER] wire

    status   state of every service (exit 0 only if all are running)
    updates  compare installed images/apps with upstream (exit 0 if nothing to update, 1 otherwise)
    update   pull and recreate one service, with health check and rollback; --force runs it even
             when already up to date
    compose  (re)write compose.yml from mediastack.json and print its path
    telegram-bot  show which Telegram bots run; with an argument, apply it (teleseerr, overseerr-bot, both
             or none). Both run together only with different bot tokens: Telegram allows one poller per token.
    add      add a preset container (teleseerr, overseerr-bot, cloudflared, …) to mediastack.json and rewrite compose.yml
    connections  check how the services point at each other (exit 0 if all OK); --fix repairs fixable mismatches
    portmap  read-only router forwarding status (NAT-PMP external address, UPnP mapping entries);
             --apply maps the routerForward ports once (for scripts)
    init     create FOLDER with mediastack.json and compose.yml (never overwrites); with --defaults,
             seed an empty FOLDER with all service settings from DIR (MediaStack.app/Contents/Resources/Defaults);
             with --fresh, create a new stack in an empty FOLDER (generated keys and logins), start it and wire it
    wire     connect a running fresh stack: web login from webui.env, Arr root folders and Transmission,
             Prowlarr's FlareSolverr proxy and apps, one Recyclarr sync (idempotent, never deletes or replaces
             an existing login; exit 0 if every step worked)
    FOLDER defaults to the folder chosen in MediaStack, else \(ConfigLocation.fallback.path).
    """

func fail(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

guard let parsed = CTLArguments.parse(Array(CommandLine.arguments.dropFirst())) else { fail(usage, code: 64) }
let configFolder = parsed.configFolder ?? ConfigLocation.stored ?? ConfigLocation.fallback
let command = parsed.command
let (json, force, fix, apply, target) = (parsed.json, parsed.force, parsed.fix, parsed.apply, parsed.target)
let (dataRoot, defaultsFolder, projectName) = (parsed.dataRoot, parsed.defaultsFolder, parsed.projectName)


func printWireReport(_ report: WireReport) {
    let failed = report.steps.filter { if case .failed = $0.outcome { true } else { false } }
    print(failed.isEmpty
          ? "Wired: \(report.steps.count) steps OK."
          : "Wired with \(failed.count) failed step(s); fix them, then run `mediastackctl wire` again.")
}

func wireStack(_ stack: StackConfig) async -> WireReport {
    let wirer = StackWirer(configFolder: configFolder, stack: stack)
    return await wirer.wire { line in print(line) }
}

if command == "init" {
    guard let dataRoot else { fail("init needs --data DATA_FOLDER", code: 64) }
    let file = configFolder.appending(path: StackConfig.fileName)
    if parsed.fresh {
        guard defaultsFolder == nil else { fail("init: use either --fresh or --defaults", code: 64) }
        let summary: FreshStackSummary
        let stack: StackConfig
        do {
            summary = try FreshStackSeeder.seed(configFolder: configFolder, dataRoot: dataRoot, projectName: projectName)
            stack = try StackConfig.load(from: configFolder)
        } catch {
            fail("init failed: \(error)", code: 1)
        }
        print("Created \(file.path)")
        print("Starting the stack (docker compose up -d)…")
        do {
            try await StackBootstrap().start(configFolder: configFolder, stack: stack)
        } catch {
            fail("\(error)\nThe config folder is ready; start it later, then run `mediastackctl wire`.", code: 1)
        }
        let report = await wireStack(stack)
        printWireReport(report)
        print()
        summary.lines.forEach { print($0) }
        exit(report.succeeded ? 0 : 1)
    }
    let stack: StackConfig
    do {
        if let defaultsFolder {
            stack = try StackSeeder.seed(configFolder: configFolder, defaults: defaultsFolder, dataRoot: dataRoot,
                                         projectName: projectName)
        } else {
            guard !FileManager.default.fileExists(atPath: file.path) else { fail("\(file.path) already exists", code: 1) }
            try FileManager.default.createDirectory(at: configFolder, withIntermediateDirectories: true)
            stack = StackConfig.defaults(dataRoot: dataRoot, projectName: projectName)
            try stack.save(to: configFolder)
        }
    } catch {
        fail("init failed: \(error)", code: 1)
    }
    print(file.path)
    print(try stack.writeCompose(to: configFolder).path)
    exit(0)
}

let stack: StackConfig
do {
    stack = try StackConfig.load(from: configFolder)
} catch {
    fail("cannot load \(configFolder.appending(path: StackConfig.fileName).path): \(error)", code: 1)
}
if command == "wire" {
    let report = await wireStack(stack)
    printWireReport(report)
    exit(report.succeeded ? 0 : 1)
}
if command == "add" {
    let names = ContainerSpec.presets.map(\.id).joined(separator: ", ")
    guard let id = target, let preset = ContainerSpec.presets.first(where: { $0.id == id }) else {
        fail("add one of: \(names)", code: 64)
    }
    guard !stack.containers.contains(where: { $0.id == id }) else { fail("\(id) is already in the stack", code: 1) }
    var updated = stack
    updated.containers.append(preset)
    try updated.save(to: configFolder)
    print(try updated.writeCompose(to: configFolder).path)
    exit(0)
}
let services = stack.serviceDefinitions(configFolder: configFolder)
let checker = StatusChecker()
let updateChecker = UpdateChecker()

func printTable(_ header: [String], _ rows: [[String]]) {
    let widths = header.indices.map { column in ([header] + rows).map { $0[column].count }.max() ?? 0 }
    for row in [header] + rows {
        print(row.enumerated().map { column, cell in
            column == row.count - 1 ? cell : cell.padding(toLength: widths[column], withPad: " ", startingAt: 0)
        }.joined(separator: "  ").trimmingCharacters(in: .whitespaces))
    }
}

func encodeJSON<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    FileHandle.standardOutput.write(try encoder.encode(value))
    print()
}

switch command {
case "compose":
    print(try stack.writeCompose(to: configFolder).path)

case "status":
    let statuses = await checker.check(services)
    if json {
        try encodeJSON(statuses)
    } else {
        printTable(["SERVICE", "STATE", "PID", "PORT", "UPTIME", "VERSION", "DETAIL"], statuses.map { status in
            [
                status.definition.name,
                status.state.rawValue,
                status.pid.map(String.init) ?? "-",
                status.definition.port.map { "\($0)\(status.portListening ? "" : " (closed)")" } ?? "-",
                status.startedAt.map { formatUptime(status.checkedAt.timeIntervalSince($0)) } ?? "-",
                status.version ?? "-",
                status.detail,
            ]
        })
    }
    exit(statuses.allSatisfy { $0.state == .running } ? 0 : 1)

case "updates":
    let statuses = await checker.check(services)
    var results: [String: UpdateInfo] = [:]
    for service in services {
        let running = statuses.first { $0.id == service.id }?.version
        if let info = await updateChecker.check(service, runningVersion: running) { results[service.id] = info }
    }
    if json {
        try encodeJSON(results)
    } else {
        printTable(["SERVICE", "INSTALLED", "UPSTREAM", "UPDATE", "NOTE"], services.compactMap { service in
            guard let info = results[service.id] else { return nil }
            return [
                service.name,
                info.installed ?? "-",
                info.available ?? "-",
                info.updateAvailable ? "yes" : "no",
                info.note ?? info.error ?? info.remoteDigest.map { "upstream \($0.prefix(19))…" } ?? "",
            ]
        })
    }
    exit(results.values.contains { $0.updateAvailable } ? 1 : 0)

case "portmap":
    let ports = stack.routerForwardedPorts
    guard !ports.isEmpty else {
        print("No router-forwarded ports in \(configFolder.appending(path: StackConfig.fileName).path)")
        exit(0)
    }
    let mapper = PortMappingService()
    let snapshot = apply
        ? await mapper.applyOnce(ports: ports, labels: stack.routerForwardLabels)
        : await mapper.inspect(ports: ports)
    if json {
        try encodeJSON(snapshot)
    } else {
        printTable(["PORT", "PROTO", "METHOD", "EXTERNAL", "RENEWS", "DETAIL"], snapshot.ports.map { entry in
            [
                String(entry.port),
                entry.proto,
                entry.method.rawValue,
                entry.externalPort.map(String.init) ?? "-",
                entry.renewsAt.map { ISO8601DateFormatter().string(from: $0) } ?? "-",
                entry.lastError ?? entry.warning ?? "",
            ]
        })
        if let externalIP = snapshot.externalIP { print("external IP: \(externalIP)") }
        if let gateway = snapshot.gateway { print("gateway: \(gateway)") }
        if let error = snapshot.lastError { print("error: \(error)") }
    }
    exit(snapshot.ports.allSatisfy { $0.method != .none && $0.externalPort != nil } ? 0 : 1)

case "telegram-bot":
    if let target {
        let enabled: Set<TelegramBot>
        if target == "both" {
            enabled = [.teleseerr, .overseerrBot]
        } else if let bot = TelegramBot(rawValue: target) {
            enabled = bot == .none ? [] : [bot]
        } else {
            fail("unknown bot \(target); use teleseerr, overseerr-bot, both or none", code: 64)
        }
        let switcher = TelegramBotSwitcher(configFolder: configFolder)
        do {
            try await switcher.apply(enabled: enabled) { print($0) }
        } catch {
            fail("switch failed: \(error)", code: 1)
        }
        exit(0)
    }
    switch stack.telegramBot(configFolder: configFolder) {
    case .conflict(let bots):
        print("CONFLICT: \(bots.map(\.rawValue).joined(separator: " and ")) share one token (one token, one poller)")
        for bot in bots { print("\(bot.rawValue): \(await checker.check(services.first { $0.id == bot.serviceID }!).state.rawValue)") }
        exit(1)
    case .both(let bots):
        var allRunning = true
        for bot in bots {
            let status = await checker.check(services.first { $0.id == bot.serviceID }!)
            print("\(bot.rawValue): \(status.state.rawValue)\(status.detail.isEmpty ? "" : " (\(status.detail))")")
            allRunning = allRunning && status.state == .running
        }
        exit(allRunning ? 0 : 1)
    case .bot(let bot):
        guard let service = services.first(where: { $0.id == bot.serviceID }) else {
            print("none (no Telegram bot enabled)")
            exit(0)
        }
        let status = await checker.check(service)
        print("\(bot.rawValue): \(status.state.rawValue)\(status.detail.isEmpty ? "" : " (\(status.detail))")")
        exit(status.state == .running ? 0 : 1)
    }

case "connections":
    let auditor = ConnectionAuditor(configFolder: configFolder, stack: stack, applier: SettingsApplier(checker: checker))
    var checks = await auditor.audit()
    if fix {
        for check in checks where check.status == .mismatch && check.fixable {
            print("fixing: \(check.title)")
            do { try await auditor.fix(check) { print("  \($0)") } } catch { print("  failed: \(error)") }
        }
        checks = await auditor.audit()
    }
    if json {
        try encodeJSON(checks.map { ["id": $0.id, "service": $0.serviceID, "title": $0.title, "expected": $0.expected,
                                     "actual": $0.actual, "status": "\($0.status)", "fixable": "\($0.fixable)"] })
    } else {
        printTable(["STATUS", "CHECK", "EXPECTED", "ACTUAL"], checks.map { check in
            let status = switch check.status {
            case .ok: "ok"
            case .mismatch: check.fixable ? "MISMATCH (fixable)" : "MISMATCH"
            case .error(let reason): "ERROR: \(reason)"
            }
            return [status, check.title, check.expected, check.actual]
        })
    }
    exit(checks.allSatisfy { $0.status == .ok } ? 0 : 1)

default: // update
    guard let id = target, let service = services.first(where: { $0.id == id }) else {
        fail("unknown service id; one of: \(services.map(\.id).joined(separator: ", "))", code: 64)
    }
    let running = await checker.check(service).version
    guard let info = await updateChecker.check(service, runningVersion: running) else {
        fail("\(service.name) has no updater", code: 64)
    }
    if let error = info.error, info.remoteDigest == nil, info.available == nil {
        fail("update check failed: \(error)", code: 1)
    }
    if let note = info.note {
        print("\(service.name): \(note); not updated")
        exit(0)
    }
    guard info.updateAvailable || force else {
        print("\(service.name) is up to date (\(info.installed ?? "?")); use --force to run the update anyway")
        exit(0)
    }
    print("updating \(service.name): \(info.installed ?? "?") → \(info.available ?? "latest")")
    let updater = ServiceUpdater(controller: ServiceController(), checker: checker)
    do {
        try await updater.update(service, to: info) { line in print(line) }
        print("done: \(service.name) is \(await checker.check(service).version ?? "running")")
    } catch {
        fail("update failed: \(error)", code: 1)
    }
}
