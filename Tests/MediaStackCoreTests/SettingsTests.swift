import Foundation
import Synchronization
import Testing
@testable import MediaStackCore

// MARK: - Helpers

private func temporaryFolder(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "mediastack-\(label)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func posixMode(_ url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
}

private func decodedObject(_ data: Data) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private let composePrefix = "\(testDocker) compose -p mediastack -f /cfg/compose.yml"

private let envText = """
# MediaStack settings

# group one
A=1
B="hello world"
C="has # hash"
EMPTY=
""" + "\n"

private let liveTunnelYAML = """
# Locally-managed Cloudflare Tunnel "mediastack" (created by MediaStack setup).
tunnel: 11111111-2222-3333-4444-555555555555
credentials-file: /etc/cloudflared/11111111-2222-3333-4444-555555555555.json
metrics: 0.0.0.0:20241
no-autoupdate: true
ingress:
  - hostname: bot.example.com
    service: http://teleseerr:3000
  - service: http_status:404
""" + "\n"

private let transmissionJSON = """
{
  "rpc-username": "u",
  "rpc-password": "hash",
  "rpc-authentication-required": true,
  "rpc-whitelist-enabled": false,
  "rpc-whitelist": "127.0.0.1",
  "peer-port": 51413,
  "ratio-limit": 2.5,
  "idle-seeding-limit": 30,
  "download-dir": "/data/Downloads",
  "incomplete-dir": "/data/Downloads/incomplete",
  "watch-dir": "/data/Downloads/watch",
  "unknown-flag": true,
  "unknown-nested": {"a": [1, 2], "b": null}
}
"""

/// Writes `cloudflared-admin/cert.pem` with a base64 JSON token block, wrapped like cloudflared writes it.
private func writeCertToken(_ root: URL, zone: String = "Z", token: String = "T") throws {
    let json = try JSONSerialization.data(withJSONObject: ["zoneID": zone, "accountID": String(repeating: "A", count: 150), "apiToken": token])
    let pem = "-----BEGIN ARGO TUNNEL TOKEN-----\n\(json.base64EncodedString(options: .lineLength64Characters))\n-----END ARGO TUNNEL TOKEN-----\n"
    let folder = root.appending(path: "cloudflared-admin")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data(pem.utf8).write(to: folder.appending(path: "cert.pem"))
}

// MARK: - EnvFile

@Suite struct EnvFileTests {
    @Test func roundTripKeepsCommentsBlankLinesAndOrder() throws {
        let env = EnvFile(text: envText)
        #expect(env.text == envText)
        #expect(env.keys == ["A", "B", "C", "EMPTY"])
        #expect(env["A"] == "1")
        #expect(env["B"] == "hello world")
        #expect(env["C"] == "has # hash")
        #expect(env["EMPTY"] == "")
        #expect(env["MISSING"] == nil)
    }

    @Test func settingAKeyEditsInPlaceRemovingItDeletesTheLineAndNewKeysAppend() throws {
        var env = EnvFile(text: envText)
        env["A"] = "9"
        #expect(env.text.hasPrefix("# MediaStack settings\n\n# group one\nA=9\n"))
        #expect(env.keys == ["A", "B", "C", "EMPTY"])
        env["B"] = "x y"
        #expect(env.text.contains("B=\"x y\""))
        env["C"] = nil
        #expect(env["C"] == nil)
        #expect(!env.text.contains("C="))
        env["MISSING"] = nil   // removing an absent key is a no-op
        #expect(env.keys == ["A", "B", "EMPTY"])
        env["NEW"] = "v#1"
        #expect(env.keys.last == "NEW")
        #expect(env["NEW"] == "v#1")
        #expect(env.text.hasSuffix("NEW=\"v#1\"\n"))
    }

    @Test func duplicateKeysCollapseToOneLine() throws {
        var env = EnvFile(text: "X=1\nY=2\nX=3\n")
        #expect(env["X"] == "1")
        env["X"] = "9"
        #expect(env.text == "X=9\nY=2\n")
        env["X"] = nil
        #expect(env.text == "Y=2\n")
    }

    @Test func writeIsPrivateAndLoadsBack() throws {
        let folder = try temporaryFolder("env")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "teleseerr.env")
        var env = EnvFile(text: envText)
        env["NEW"] = "v"
        try env.write(to: url)
        #expect(try EnvFile.load(url) == env)
        #expect(try String(contentsOf: url, encoding: .utf8) == env.text)
        #expect(try posixMode(url) == 0o600)
        #expect(env.text.hasSuffix("\n"))

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        try env.write(to: url)
        #expect(try posixMode(url) == 0o600)
    }
}

// MARK: - TunnelConfig

@Suite struct TunnelConfigTests {
    @Test func roundTripsTheLiveFileByteForByte() throws {
        let config = try TunnelConfig(yaml: liveTunnelYAML)
        #expect(config.tunnelID == "11111111-2222-3333-4444-555555555555")
        #expect(config.credentialsFile == "/etc/cloudflared/11111111-2222-3333-4444-555555555555.json")
        #expect(config.metrics == "0.0.0.0:20241")
        #expect(config.noAutoupdate)
        #expect(config.routes == [TunnelRoute(hostname: "bot.example.com", service: "http://teleseerr:3000")])
        #expect(config.yaml == liveTunnelYAML)

        let folder = try temporaryFolder("tunnel")
        defer { try? FileManager.default.removeItem(at: folder) }
        try config.write(configFolder: folder)
        let url = folder.appending(path: "cloudflared/config.yml")
        #expect(try String(contentsOf: url, encoding: .utf8) == liveTunnelYAML)
        #expect(try posixMode(url) == 0o600)
        #expect(try TunnelConfig.load(configFolder: folder) == config)
    }

    @Test func addingAndRemovingRoutesKeepsTheCatchAllLast() throws {
        var config = try TunnelConfig(yaml: liveTunnelYAML)
        config.routes.append(TunnelRoute(hostname: "seerr.example.com", service: "http://seerr:5055"))
        config.routes.append(TunnelRoute(hostname: "radarr.example.com", service: "http://radarr:7878"))
        let yaml = config.yaml
        #expect(yaml.hasSuffix("  - service: http_status:404\n"))
        #expect(yaml.components(separatedBy: "http_status:404").count == 2)   // written exactly once
        let seerr = try #require(yaml.range(of: "seerr.example.com"))
        let radarr = try #require(yaml.range(of: "radarr.example.com"))
        #expect(seerr.lowerBound < radarr.lowerBound)
        #expect(try TunnelConfig(yaml: yaml) == config)

        config.routes.removeAll { $0.hostname == "seerr.example.com" }
        #expect(!config.yaml.contains("seerr.example.com"))
        #expect(config.yaml.hasSuffix("  - service: http_status:404\n"))
        #expect(try TunnelConfig(yaml: config.yaml) == config)
    }

    @Test func parsesAMinimalFileAndDropsTheImplicitCatchAll() throws {
        let config = try TunnelConfig(yaml: """
        tunnel: t
        credentials-file: /c
        ingress:
          - hostname: a.example.com
            service: http://a:1
          - service: http_status:404
        """)
        #expect(config.metrics == nil)
        #expect(!config.noAutoupdate)
        #expect(config.routes == [TunnelRoute(hostname: "a.example.com", service: "http://a:1")])
        let text = config.yaml
        #expect(text.contains("no-autoupdate: false\n"))
        #expect(text.hasSuffix("  - service: http_status:404\n"))
        #expect(try TunnelConfig(yaml: text) == config)
    }

    @Test func rejectsUnparseableFiles() {
        for yaml in ["", "garbage", "tunnel: t\n", "credentials-file: /c\n", "# only a comment\n"] {
            #expect(throws: SettingsError.self) { try TunnelConfig(yaml: yaml) }
        }
    }
}

// MARK: - TransmissionSettings

@Suite struct TransmissionSettingsTests {
    @Test func preservesUnknownKeysAndNumberTypes() throws {
        var settings = try TransmissionSettings(json: Data(transmissionJSON.utf8))
        #expect(settings.rpcUsername == "u")
        #expect(settings.rpcAuthenticationRequired)
        #expect(settings.rpcPasswordIsSet)
        #expect(!settings.rpcWhitelistEnabled)
        #expect(settings.rpcWhitelist == "127.0.0.1")
        #expect(settings.peerPort == 51413)
        #expect(settings.downloadDir == "/data/Downloads")
        #expect(settings.incompleteDir == "/data/Downloads/incomplete")
        #expect(settings.watchDir == "/data/Downloads/watch")

        settings.rpcUsername = "u2"
        settings.setRPCPassword("plain")
        settings.peerPort = 9091
        let object = try decodedObject(settings.jsonData())
        #expect(object["rpc-username"] as? String == "u2")
        #expect(object["rpc-password"] as? String == "plain")
        #expect(object["peer-port"] as? Int == 9091)
        // 2.5 must stay a double, 30 an integer: Transmission rejects retyped numbers.
        let ratio = try #require(object["ratio-limit"] as? NSNumber)
        #expect(CFNumberIsFloatType(ratio))
        #expect(ratio.doubleValue == 2.5)
        let idle = try #require(object["idle-seeding-limit"] as? NSNumber)
        #expect(!CFNumberIsFloatType(idle))
        #expect(idle.intValue == 30)
        #expect(object["unknown-flag"] as? Bool == true)
        let nested = try #require(object["unknown-nested"] as? [String: Any])
        #expect(nested["a"] as? [Int] == [1, 2])
        #expect(nested["b"] is NSNull)

        // A load → edit → save → load round trip keeps the unknown keys.
        let reloaded = try TransmissionSettings(json: settings.jsonData())
        #expect(reloaded.rpcUsername == "u2")
        let reloadedObject = try decodedObject(reloaded.jsonData())
        #expect(reloadedObject["unknown-flag"] as? Bool == true)
    }

    @Test func settersAndDefaults() throws {
        var settings = try TransmissionSettings(json: Data("{}".utf8))
        #expect(settings.rpcUsername == "")
        #expect(settings.rpcWhitelist == "")
        #expect(settings.downloadDir == "")
        #expect(settings.peerPort == 51413)   // Transmission's own default
        #expect(!settings.rpcAuthenticationRequired)
        #expect(!settings.rpcWhitelistEnabled)
        #expect(!settings.rpcPasswordIsSet)

        settings.rpcUsername = "admin"
        settings.rpcAuthenticationRequired = true
        settings.rpcWhitelistEnabled = true
        settings.rpcWhitelist = "192.168.*"
        settings.peerPort = 51414
        settings.downloadDir = "/data/Downloads"
        settings.incompleteDir = "/data/Downloads/incomplete"
        settings.watchDir = "/data/Downloads/watch"
        settings.setRPCPassword("secret")
        #expect(settings.rpcPasswordIsSet)

        let object = try decodedObject(settings.jsonData())
        #expect(object["rpc-username"] as? String == "admin")
        #expect(object["rpc-authentication-required"] as? Bool == true)
        #expect(object["rpc-whitelist-enabled"] as? Bool == true)
        #expect(object["rpc-whitelist"] as? String == "192.168.*")
        #expect(object["peer-port"] as? Int == 51414)
        #expect(object["download-dir"] as? String == "/data/Downloads")
        #expect(object["incomplete-dir"] as? String == "/data/Downloads/incomplete")
        #expect(object["watch-dir"] as? String == "/data/Downloads/watch")
    }

    @Test func writeIsPrivateAndRejectsNonObjects() throws {
        let folder = try temporaryFolder("transmission")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appending(path: "transmission"), withIntermediateDirectories: true)
        let settings = try TransmissionSettings(json: Data(transmissionJSON.utf8))
        try settings.write(configFolder: folder)
        #expect(try posixMode(folder.appending(path: "transmission/settings.json")) == 0o600)
        #expect(try TransmissionSettings.load(configFolder: folder).rpcUsername == "u")
        #expect(throws: SettingsError.self) { try TransmissionSettings(json: Data("[]".utf8)) }
        #expect(throws: SettingsError.self) { try TransmissionSettings(json: Data("not json".utf8)) }
    }
}

// MARK: - StackConfig.hostURL

@Suite struct StackURLTests {
    @Test func mapsInNetworkURLsToThePublishedHostPorts() throws {
        let stack = StackConfig.defaults(dataRoot: "/data")
        #expect(stack.hostURL(forInNetworkURL: URL(string: "http://seerr:5055")!)?.absoluteString
                == "http://127.0.0.1:5055")
        #expect(stack.hostURL(forInNetworkURL: URL(string: "http://radarr4k:17878/api/v3/system/status")!)?.absoluteString
                == "http://127.0.0.1:17878/api/v3/system/status")
        #expect(stack.hostURL(forInNetworkURL: URL(string: "http://radarr/")!)?.absoluteString
                == "http://127.0.0.1:7878/")
        #expect(stack.hostURL(forInNetworkURL: URL(string: "https://prowlarr:9696/api")!)?.absoluteString
                == "https://127.0.0.1:9696/api")
        // Unmapped container port, unknown service, non-HTTP scheme: no host URL.
        #expect(stack.hostURL(forInNetworkURL: URL(string: "http://radarr:9999")!) == nil)
        #expect(stack.hostURL(forInNetworkURL: URL(string: "http://unknown:1234")!) == nil)
        #expect(stack.hostURL(forInNetworkURL: URL(string: "ftp://radarr:7878")!) == nil)
    }
}

// MARK: - SettingsValidator

@Suite struct SettingsValidatorTests {
    @Test func telegramBotReturnsTheUsernameAndNeverLeaksTheToken() async throws {
        let token = "123456:secret-token-value"
        let accepted = FakeHTTP { request in
            #expect(request.url?.absoluteString == "https://api.telegram.org/bot\(token)/getMe")
            return HTTPResponse(status: 200, body: Data(#"{"ok":true,"result":{"id":1,"username":"mediabot"}}"#.utf8))
        }
        #expect(try await SettingsValidator(http: accepted).telegramBot(token: token) == "mediabot")

        let rejected = FakeHTTP { _ in HTTPResponse(status: 401, body: Data(#"{"ok":false}"#.utf8)) }
        do {
            _ = try await SettingsValidator(http: rejected).telegramBot(token: token)
            Issue.record("expected the token to be rejected")
        } catch let error as ValidationError {
            #expect(error.description == "Telegram rejected the bot token (HTTP 401)")
            #expect(!error.description.contains(token))
            #expect(!String(describing: error).contains("secret-token-value"))
        } catch {
            Issue.record("unexpected error \(error)")
        }

        // A URL that contains the token must never come back through the error text.
        let unreachable = FakeHTTP { _ in throw URLError(.cannotConnectToHost) }
        do {
            _ = try await SettingsValidator(http: unreachable).telegramBot(token: token)
            Issue.record("expected the request to fail")
        } catch let error as ValidationError {
            #expect(error.description == "Cannot reach Telegram")
            #expect(!error.description.contains("secret-token-value"))
        } catch {
            Issue.record("unexpected error \(error)")
        }

        let noHTTP = FakeHTTP { _ in
            Issue.record("an empty token must not be sent")
            return HTTPResponse(status: 200)
        }
        await #expect(throws: ValidationError.self) {
            _ = try await SettingsValidator(http: noHTTP).telegramBot(token: "")
        }
        #expect(noHTTP.requests.withLock { $0 }.isEmpty)
    }

    @Test func seerrAndServarrKeysAreCheckedWithTheAPIKeyHeader() async throws {
        let seerrKey = "seerr-key-value"
        let seerr = FakeHTTP { request in
            #expect(request.url?.absoluteString == "http://127.0.0.1:5055/api/v1/settings/main")
            #expect(request.value(forHTTPHeaderField: "X-Api-Key") == seerrKey)
            return HTTPResponse(status: 200)
        }
        try await SettingsValidator(http: seerr).seerrAPIKey(seerrKey, seerrHostURL: URL(string: "http://127.0.0.1:5055")!)

        let rejectedSeerr = FakeHTTP { _ in HTTPResponse(status: 401) }
        do {
            try await SettingsValidator(http: rejectedSeerr)
                .seerrAPIKey(seerrKey, seerrHostURL: URL(string: "http://127.0.0.1:5055")!)
            Issue.record("expected the key to be rejected")
        } catch let error as ValidationError {
            #expect(error.description == "Seerr rejected the API key (HTTP 401)")
            #expect(!error.description.contains(seerrKey))
        } catch {
            Issue.record("unexpected error \(error)")
        }

        let servarrKey = "radarr-key-value"
        let servarr = FakeHTTP { request in
            #expect(request.url?.absoluteString == "http://127.0.0.1:7878/api/v3/system/status")
            #expect(request.value(forHTTPHeaderField: "X-Api-Key") == servarrKey)
            return HTTPResponse(status: 200, body: Data(#"{"version":"5.14.0.9383"}"#.utf8))
        }
        #expect(try await SettingsValidator(http: servarr)
            .servarrAPIKey(servarrKey, hostURL: URL(string: "http://127.0.0.1:7878")!) == "5.14.0.9383")
        // A reachable instance without a version label still validates.
        #expect(try await SettingsValidator(http: FakeHTTP { _ in HTTPResponse(status: 200, body: Data("{}".utf8)) })
            .servarrAPIKey(servarrKey, hostURL: URL(string: "http://127.0.0.1:7878")!) == "?")

        let rejectedServarr = FakeHTTP { _ in HTTPResponse(status: 401) }
        do {
            _ = try await SettingsValidator(http: rejectedServarr)
                .servarrAPIKey(servarrKey, hostURL: URL(string: "http://127.0.0.1:7878")!)
            Issue.record("expected the key to be rejected")
        } catch let error as ValidationError {
            #expect(error.description == "127.0.0.1 rejected the API key (HTTP 401)")
            #expect(!error.description.contains(servarrKey))
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test func tunnelDNSAcceptsOnlyThisTunnelsCNAME() async throws {
        let matching = FakeHTTP { request in
            #expect(request.url?.absoluteString == "https://cloudflare-dns.com/dns-query?name=tv.example.com&type=A")
            #expect(request.value(forHTTPHeaderField: "Accept") == "application/dns-json")
            return HTTPResponse(status: 200, body: Data("""
            {"Status":0,"Answer":[{"name":"tv.example.com.","type":5,"data":"other.cfargotunnel.com."},
                                  {"name":"tv.example.com.","type":5,"data":"tunnel-id.cfargotunnel.com."}]}
            """.utf8))
        }
        try await SettingsValidator(http: matching).tunnelDNS(hostname: "tv.example.com", tunnelID: "tunnel-id")

        let mismatch = FakeHTTP { _ in
            HTTPResponse(status: 200, body: Data(#"{"Answer":[{"type":5,"data":"other.cfargotunnel.com."}]}"#.utf8))
        }
        do {
            try await SettingsValidator(http: mismatch).tunnelDNS(hostname: "tv.example.com", tunnelID: "tunnel-id")
            Issue.record("expected the CNAME to be rejected")
        } catch let error as ValidationError {
            #expect(error.description == "tv.example.com points to other.cfargotunnel.com, not this tunnel")
        } catch {
            Issue.record("unexpected error \(error)")
        }

        // Proxied records are flattened: public DNS shows Cloudflare's addresses; only verifyDNSRoute can tie them to the tunnel.
        let flattened = FakeHTTP { _ in
            HTTPResponse(status: 200, body: Data(#"{"Answer":[{"type":1,"data":"192.0.2.1"}]}"#.utf8))
        }
        #expect(try await SettingsValidator(http: flattened).tunnelDNS(hostname: "tv.example.com", tunnelID: "tunnel-id") == .proxiedAddresses)
        let absent = FakeHTTP { _ in HTTPResponse(status: 200, body: Data(#"{"Status":3}"#.utf8)) }
        do {
            try await SettingsValidator(http: absent).tunnelDNS(hostname: "tv.example.com", tunnelID: "tunnel-id")
            Issue.record("expected a missing record to be rejected")
        } catch let error as ValidationError {
            #expect(error.description == "tv.example.com is not in public DNS yet")
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test func tunnelReadinessAndPortOwnership() async throws {
        let ready = FakeHTTP { request in
            #expect(request.url?.absoluteString == "http://127.0.0.1:20241/ready")
            return HTTPResponse(status: 200)
        }
        try await SettingsValidator(http: ready).tunnelReady(metricsPort: 20241)

        let down = FakeHTTP { _ in HTTPResponse(status: 503) }
        do {
            try await SettingsValidator(http: down).tunnelReady(metricsPort: 20241)
            Issue.record("expected the tunnel to be reported disconnected")
        } catch let error as ValidationError {
            #expect(error.description == "The tunnel is not connected (HTTP 503)")
        } catch {
            Issue.record("unexpected error \(error)")
        }

        let noHTTP = FakeHTTP { _ in
            Issue.record("the port checks must not send HTTP")
            return HTTPResponse(status: 500)
        }
        let free = SettingsValidator(http: noHTTP, isPortFree: { _ in true })
        try free.port(8080, ownedPorts: [])
        // A port this stack publishes is fine even though something listens on it.
        let taken = SettingsValidator(http: noHTTP, isPortFree: { port in port != 8080 })
        try taken.port(8080, ownedPorts: [8080])
        do {
            try taken.port(8080, ownedPorts: [])
            Issue.record("expected the port to be reported in use")
        } catch let error as ValidationError {
            #expect(error.description == "Port 8080 is already used by another program")
        } catch {
            Issue.record("unexpected error \(error)")
        }
        #expect(throws: ValidationError.self) { try free.port(0, ownedPorts: []) }
        #expect(throws: ValidationError.self) { try free.port(65_536, ownedPorts: []) }
        try free.port(1, ownedPorts: [])
        try free.port(65_535, ownedPorts: [])
    }
}

// MARK: - SettingsApplier

@Suite struct SettingsApplierTests {
    @Test func runsTheExactComposeCommandForEachMode() async throws {
        let folder = try temporaryFolder("applier-modes")
        defer { try? FileManager.default.removeItem(at: folder) }
        let modes: [(ApplyMode, String, [String])] = [
            (.recreate, "recreate", ["\(composePrefix) up -d --force-recreate radarr"]),
            (.restart, "restart", ["\(composePrefix) restart radarr"]),
            (.stopWriteStart, "stop-write-start",
             ["\(composePrefix) stop radarr", "\(composePrefix) up -d radarr"]),
        ]
        for (mode, name, expected) in modes {
            let file = folder.appending(path: "\(name).xml")
            try Data("old".utf8).write(to: file)
            let runner = ScriptedRunner { _, _ in CommandResult(status: 0) }
            let applier = SettingsApplier(runner: runner, tools: testTools, isHealthy: { _ in true },
                                          healthTimeout: .milliseconds(50), healthPollInterval: .milliseconds(10))
            try await applier.apply(Data("new".utf8), to: file, service: testService("radarr"), mode: mode, log: { _ in })
            #expect(runner.calls.withLock { $0 } == expected, "\(name)")
            #expect(try String(contentsOf: file, encoding: .utf8) == "new")
            #expect(try posixMode(file) == 0o600)
            #expect(!FileManager.default.fileExists(atPath: file.path + ".mediastack-backup"))
        }
    }

    @Test func stopWriteStartStopsTheContainerBeforeTheFileChangesAndStartsItAfter() async throws {
        let folder = try temporaryFolder("applier-order")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "settings.json")
        try Data("old".utf8).write(to: file)
        let observed = Mutex<[(String, String?)]>([])
        let runner = ScriptedRunner { _, arguments in
            let content = try? String(contentsOf: file, encoding: .utf8)
            observed.withLock { $0.append((arguments.joined(separator: " "), content)) }
            return CommandResult(status: 0)
        }
        let applier = SettingsApplier(runner: runner, tools: testTools, isHealthy: { _ in true },
                                      healthTimeout: .milliseconds(50), healthPollInterval: .milliseconds(10))
        try await applier.apply(Data("new".utf8), to: file, service: testService("transmission"),
                                mode: .stopWriteStart, log: { _ in })
        #expect(runner.calls.withLock { $0 } == [
            "\(testDocker) compose -p mediastack -f /cfg/compose.yml stop transmission",
            "\(testDocker) compose -p mediastack -f /cfg/compose.yml up -d transmission",
        ])
        let seen = observed.withLock { $0 }
        #expect(seen.count == 2)
        #expect(seen[0].0 == "compose -p mediastack -f /cfg/compose.yml stop transmission")
        #expect(seen[0].1 == "old")   // still stopped with the old file
        #expect(seen[1].0 == "compose -p mediastack -f /cfg/compose.yml up -d transmission")
        #expect(seen[1].1 == "new")   // only now the new file
    }

    @Test func unhealthyChangeRestoresTheOriginalFileAndRunsTheModeAgain() async throws {
        let folder = try temporaryFolder("applier-rollback")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "config.xml")
        try Data("old".utf8).write(to: file)
        let observed = Mutex<[String?]>([])
        let runner = ScriptedRunner { _, _ in
            observed.withLock { $0.append(try? String(contentsOf: file, encoding: .utf8)) }
            return CommandResult(status: 0)
        }
        let applier = SettingsApplier(runner: runner, tools: testTools, isHealthy: { _ in false },
                                      healthTimeout: .milliseconds(40), healthPollInterval: .milliseconds(10))
        do {
            try await applier.apply(Data("new".utf8), to: file, service: testService("radarr"),
                                    mode: .recreate, log: { _ in })
            Issue.record("expected the health check to fail")
        } catch let error as SettingsError {
            #expect(error.rolledBack)
            #expect(error.description.contains("failed its health check"))
            #expect(error.description.contains("restored"))
        } catch {
            Issue.record("unexpected error \(error)")
        }
        #expect(runner.calls.withLock { $0 } == [
            "\(composePrefix) up -d --force-recreate radarr",
            "\(composePrefix) up -d --force-recreate radarr",
        ])
        // The retried mode ran with the restored file, not the rejected one.
        #expect(observed.withLock { $0 } == ["new", "old"])
        #expect(try String(contentsOf: file, encoding: .utf8) == "old")
        #expect(try posixMode(file) == 0o600)
        #expect(!FileManager.default.fileExists(atPath: file.path + ".mediastack-backup"))
    }

    @Test func aFailedCommandAlsoRestoresTheOriginalFile() async throws {
        let folder = try temporaryFolder("applier-command-failure")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "config.xml")
        try Data("old".utf8).write(to: file)
        let runner = ScriptedRunner { _, _ in CommandResult(status: 1, stderr: "compose: boom") }
        let applier = SettingsApplier(runner: runner, tools: testTools, isHealthy: { _ in true },
                                      healthTimeout: .milliseconds(50), healthPollInterval: .milliseconds(10))
        do {
            try await applier.apply(Data("new".utf8), to: file, service: testService("radarr"),
                                    mode: .restart, log: { _ in })
            Issue.record("expected the command to fail")
        } catch let error as SettingsError {
            #expect(error.rolledBack)
            #expect(error.description.contains("compose: boom"))
            #expect(error.description.contains("restored"))
        } catch {
            Issue.record("unexpected error \(error)")
        }
        #expect(try String(contentsOf: file, encoding: .utf8) == "old")
        #expect(runner.calls.withLock { $0 } == [
            "\(composePrefix) restart radarr",
            "\(composePrefix) restart radarr",
        ])
        #expect(!FileManager.default.fileExists(atPath: file.path + ".mediastack-backup"))
    }

    @Test func aNonContainerServiceIsRefusedBeforeTheFileOrABackupIsTouched() async throws {
        let folder = try temporaryFolder("applier-app-service")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "settings.json")
        try Data("old".utf8).write(to: file)
        let runner = ScriptedRunner { _, _ in CommandResult(status: 0) }
        let applier = SettingsApplier(runner: runner, tools: testTools, isHealthy: { _ in true },
                                      healthTimeout: .milliseconds(50), healthPollInterval: .milliseconds(10))
        do {
            try await applier.apply(Data("new".utf8), to: file, service: testService("plex"),
                                    mode: .restart, log: { _ in })
            Issue.record("expected a non-container service to be refused")
        } catch let error as SettingsError {
            #expect(error.description == "not a container service")
            #expect(!error.rolledBack)
        } catch {
            Issue.record("unexpected error \(error)")
        }
        #expect(try String(contentsOf: file, encoding: .utf8) == "old")
        #expect(!FileManager.default.fileExists(atPath: file.path + ".mediastack-backup"))
        #expect(runner.calls.withLock { $0 }.isEmpty)
    }

    @Test func stopWriteStartRollbackStopsAgainBeforeRestoringTheOldFile() async throws {
        let folder = try temporaryFolder("applier-stop-rollback")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "settings.json")
        try Data("old".utf8).write(to: file)
        let observed = Mutex<[String?]>([])
        let runner = ScriptedRunner { _, _ in
            observed.withLock { $0.append(try? String(contentsOf: file, encoding: .utf8)) }
            return CommandResult(status: 0)
        }
        let applier = SettingsApplier(runner: runner, tools: testTools, isHealthy: { _ in false },
                                      healthTimeout: .milliseconds(40), healthPollInterval: .milliseconds(10))
        do {
            try await applier.apply(Data("new".utf8), to: file, service: testService("transmission"),
                                    mode: .stopWriteStart, log: { _ in })
            Issue.record("expected the health check to fail")
        } catch let error as SettingsError {
            #expect(error.rolledBack)
        } catch {
            Issue.record("unexpected error \(error)")
        }
        let prefix = "\(testDocker) compose -p mediastack -f /cfg/compose.yml"
        #expect(runner.calls.withLock { $0 } == [
            "\(prefix) stop transmission",
            "\(prefix) up -d transmission",
            "\(prefix) stop transmission",   // stopped again before the file is put back
            "\(prefix) up -d transmission",
        ])
        #expect(observed.withLock { $0 } == ["old", "new", "new", "old"])
        #expect(try String(contentsOf: file, encoding: .utf8) == "old")
        #expect(!FileManager.default.fileExists(atPath: file.path + ".mediastack-backup"))
    }

    @Test func rollbackRemovesAFileThatDidNotExistBefore() async throws {
        let folder = try temporaryFolder("applier-new-file")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "new.xml")
        let applier = SettingsApplier(runner: ScriptedRunner { _, _ in CommandResult(status: 0) },
                                      tools: testTools, isHealthy: { _ in false },
                                      healthTimeout: .milliseconds(40), healthPollInterval: .milliseconds(10))
        do {
            try await applier.apply(Data("new".utf8), to: file, service: testService("radarr"),
                                    mode: .recreate, log: { _ in })
            Issue.record("expected the health check to fail")
        } catch let error as SettingsError {
            #expect(error.rolledBack)
        } catch {
            Issue.record("unexpected error \(error)")
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(!FileManager.default.fileExists(atPath: file.path + ".mediastack-backup"))
    }

    @Test func applyStackFailureRestoresBothConfigurationFiles() async throws {
        let folder = try temporaryFolder("apply-stack")
        defer { try? FileManager.default.removeItem(at: folder) }
        let previous = StackConfig.defaults(dataRoot: "/old-data")
        try previous.save(to: folder)
        try previous.writeCompose(to: folder)
        let stackFile = folder.appending(path: "mediastack.json")
        let composeFile = folder.appending(path: "compose.yml")
        let originalStack = try Data(contentsOf: stackFile)
        let originalCompose = try Data(contentsOf: composeFile)

        var updated = previous
        updated.projectName = "mediastack-next"
        updated.dataRoot = "/new-data"
        let runner = ScriptedRunner { _, _ in CommandResult(status: 0) }
        let applier = SettingsApplier(runner: runner, tools: testTools, isHealthy: { _ in false },
                                      healthTimeout: .milliseconds(40), healthPollInterval: .milliseconds(10))
        do {
            try await applier.applyStack(updated, previous: previous, configFolder: folder,
                                         changed: ["radarr"], log: { _ in })
            Issue.record("expected the health check to fail")
        } catch let error as SettingsError {
            #expect(error.rolledBack)
            #expect(error.description == "service unhealthy: radarr")
        } catch {
            Issue.record("unexpected error \(error)")
        }
        #expect(try Data(contentsOf: stackFile) == originalStack)
        #expect(try Data(contentsOf: composeFile) == originalCompose)
        #expect(!FileManager.default.fileExists(atPath: stackFile.path + ".mediastack-backup"))
        #expect(!FileManager.default.fileExists(atPath: composeFile.path + ".mediastack-backup"))
        #expect(runner.calls.withLock { $0 } == [
            "\(testDocker) compose -p mediastack-next -f \(composeFile.path) up -d --remove-orphans",
            "\(testDocker) compose -p mediastack -f \(composeFile.path) up -d --remove-orphans",
        ])
    }

    @Test func applyStackKeepsTheNewFilesWhenEverythingIsHealthy() async throws {
        let folder = try temporaryFolder("apply-stack-ok")
        defer { try? FileManager.default.removeItem(at: folder) }
        let previous = StackConfig.defaults(dataRoot: "/old-data")
        try previous.save(to: folder)
        try previous.writeCompose(to: folder)
        var updated = previous
        updated.projectName = "mediastack-next"
        updated.dataRoot = "/new-data"

        let runner = ScriptedRunner { _, _ in CommandResult(status: 0) }
        let applier = SettingsApplier(runner: runner, tools: testTools, isHealthy: { _ in true },
                                      healthTimeout: .milliseconds(50), healthPollInterval: .milliseconds(10))
        try await applier.applyStack(updated, previous: previous, configFolder: folder,
                                     changed: ["radarr"], log: { _ in })
        let stackFile = folder.appending(path: "mediastack.json")
        let composeFile = folder.appending(path: "compose.yml")
        #expect(try StackConfig.load(from: folder) == updated)
        #expect(try String(contentsOf: composeFile, encoding: .utf8) == updated.composeYAML())
        #expect(!FileManager.default.fileExists(atPath: stackFile.path + ".mediastack-backup"))
        #expect(!FileManager.default.fileExists(atPath: composeFile.path + ".mediastack-backup"))
        #expect(runner.calls.withLock { $0 } == [
            "\(testDocker) compose -p mediastack-next -f \(composeFile.path) up -d --remove-orphans",
        ])
    }
}

// MARK: - TunnelAdmin

@Suite struct TunnelAdminTests {
    private func adminCommand(_ folder: URL, image: String, _ tail: String) -> String {
        "\(testDocker) run --rm"
        + " -v \(folder.path)/cloudflared-admin:/cf/.cloudflared"
        + " -v \(folder.path)/cloudflared:/etc/cloudflared"
        + " -e HOME=/cf --user 501:20 \(image) \(tail)"
    }

    private func adminStack(image: String? = nil) -> StackConfig {
        var stack = StackConfig.defaults(dataRoot: "/data")
        stack.puid = 501
        stack.pgid = 20
        var cloudflared = ContainerSpec.cloudflared
        if let image { cloudflared.image = image }
        stack.containers.append(cloudflared)
        return stack
    }

    @Test func createDNSRouteRunsCloudflaredWithTheAccountCertAndStackUser() async throws {
        let folder = try temporaryFolder("tunnel-route")
        defer { try? FileManager.default.removeItem(at: folder) }
        let runner = ScriptedRunner { _, _ in CommandResult(status: 0) }
        let admin = TunnelAdmin(configFolder: folder, stack: adminStack(image: "example/cloudflared:test"),
                                runner: runner, tools: testTools)
        #expect(!admin.hasAccountCert)

        try await admin.createDNSRoute(hostname: "tv.example.com", tunnelID: "11111111")
        let expected = adminCommand(folder, image: "example/cloudflared:test",
                                    "tunnel route dns 11111111 tv.example.com")
        #expect(runner.calls.withLock { $0 } == [expected])

        try writeCertToken(folder)
        #expect(admin.hasAccountCert)
    }

    @Test func loginStreamsTheAuthorizationURLAndRequiresTheCert() async throws {
        let folder = try temporaryFolder("tunnel-login")
        defer { try? FileManager.default.removeItem(at: folder) }
        let certURL = folder.appending(path: "cloudflared-admin/cert.pem")
        let opened = Mutex<[URL]>([])
        let logged = Mutex<[String]>([])
        let runner = ScriptedRunner { _, _ in
            try? FileManager.default.createDirectory(at: certURL.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? Data("cert".utf8).write(to: certURL)
            return CommandResult(status: 0, stdout: """
            Please open https://dash.cloudflare.com/argotunnel?callback=abc.
            Waiting for login...
            """)
        }
        let admin = TunnelAdmin(configFolder: folder, stack: adminStack(), runner: runner, tools: testTools)
        try await admin.login(openURL: { url in opened.withLock { $0.append(url) } },
                              log: { line in logged.withLock { $0.append(line) } })
        #expect(opened.withLock { $0 } == [URL(string: "https://dash.cloudflare.com/argotunnel?callback=abc")!])
        #expect(logged.withLock { $0 }.contains { $0.contains("dash.cloudflare.com") })
        #expect(admin.hasAccountCert)
        let expected = adminCommand(folder, image: "docker.io/cloudflare/cloudflared:latest", "tunnel login")
        #expect(runner.calls.withLock { $0 } == [expected])
    }

    @Test func loginFailsWhenCloudflaredDoesNotProduceACertificate() async throws {
        let folder = try temporaryFolder("tunnel-login-fail")
        defer { try? FileManager.default.removeItem(at: folder) }
        let runner = ScriptedRunner { _, _ in CommandResult(status: 0, stdout: "https://dash.cloudflare.com/x\n") }
        let admin = TunnelAdmin(configFolder: folder, stack: adminStack(), runner: runner, tools: testTools)
        do {
            try await admin.login(openURL: { _ in }, log: { _ in })
            Issue.record("expected a missing certificate to fail")
        } catch let error as SettingsError {
            #expect(error.description == "cloudflared login did not produce cert.pem")
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test func deleteDNSRouteRefusesACNAMEWhoseContentDiffers() async throws {
        let folder = try temporaryFolder("dns-refuse")
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeCertToken(folder, zone: "Z", token: "T")
        let http = FakeHTTP { request in
            #expect(request.httpMethod == "GET")
            #expect(request.url?.absoluteString == "https://api.cloudflare.com/client/v4/zones/Z/dns_records?name=tv.example.com")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer T")
            return HTTPResponse(status: 200, body: Data("""
            {"result":[{"id":"123","type":"CNAME","name":"tv.example.com","content":"other.cfargotunnel.com"}]}
            """.utf8))
        }
        let runner = ScriptedRunner { _, _ in CommandResult(status: 0) }
        let admin = TunnelAdmin(configFolder: folder, stack: StackConfig.defaults(dataRoot: "/data"),
                                runner: runner, tools: testTools, http: http)
        do {
            try await admin.deleteDNSRoute(hostname: "tv.example.com", tunnelID: "tid")
            Issue.record("expected a differing record to be refused")
        } catch let error as SettingsError {
            #expect(error.description == "dns record content mismatch")
        } catch {
            Issue.record("unexpected error \(error)")
        }
        #expect(http.requests.withLock { $0 }.count == 1)   // no DELETE
        #expect(runner.calls.withLock { $0 }.isEmpty)       // the cert never reaches the connector's CLI
    }

    @Test func deleteDNSRouteDeletesOnlyTheMatchingCNAMEWithTheCertToken() async throws {
        let folder = try temporaryFolder("dns-delete")
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeCertToken(folder, zone: "Z", token: "T")
        let http = FakeHTTP { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer T")
            switch request.httpMethod {
            case "GET":
                #expect(request.url?.absoluteString == "https://api.cloudflare.com/client/v4/zones/Z/dns_records?name=tv.example.com")
                return HTTPResponse(status: 200, body: Data("""
                {"result":[
                  {"id":"999","type":"A","name":"tv.example.com","content":"192.0.2.1"},
                  {"id":"124","type":"CNAME","name":"other.example.com","content":"other.cfargotunnel.com"},
                  {"id":"123","type":"CNAME","name":"tv.example.com","content":"tid.cfargotunnel.com."}]}
                """.utf8))
            case "DELETE":
                #expect(request.url?.absoluteString == "https://api.cloudflare.com/client/v4/zones/Z/dns_records/123")
                return HTTPResponse(status: 200, body: Data(#"{"success":true}"#.utf8))
            default:
                Issue.record("unexpected method \(request.httpMethod ?? "")")
                return HTTPResponse(status: 400)
            }
        }
        let admin = TunnelAdmin(configFolder: folder, stack: StackConfig.defaults(dataRoot: "/data"),
                                runner: ScriptedRunner { _, _ in CommandResult(status: 0) },
                                tools: testTools, http: http)
        try await admin.deleteDNSRoute(hostname: "tv.example.com", tunnelID: "tid")
        let requests = http.requests.withLock { $0 }
        #expect(requests.map { $0.httpMethod } == ["GET", "DELETE"])
        #expect(requests[1].url?.absoluteString == "https://api.cloudflare.com/client/v4/zones/Z/dns_records/123")
    }

    @Test func deleteDNSRouteNeedsAMatchingCNAMEAndTheAccountToken() async throws {
        let folder = try temporaryFolder("dns-no-record")
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeCertToken(folder)
        // A same-named A record is never deleted.
        let http = FakeHTTP { _ in
            HTTPResponse(status: 200, body: Data("""
            {"result":[{"id":"999","type":"A","name":"tv.example.com","content":"192.0.2.1"}]}
            """.utf8))
        }
        let admin = TunnelAdmin(configFolder: folder, stack: StackConfig.defaults(dataRoot: "/data"),
                                runner: ScriptedRunner { _, _ in CommandResult(status: 0) },
                                tools: testTools, http: http)
        do {
            try await admin.deleteDNSRoute(hostname: "tv.example.com", tunnelID: "tid")
            Issue.record("expected the missing CNAME to fail")
        } catch let error as SettingsError {
            #expect(error.description == "no matching dns record")
        } catch {
            Issue.record("unexpected error \(error)")
        }
        #expect(http.requests.withLock { $0 }.count == 1)

        // Without the token block in cert.pem the API must not be called at all.
        let bare = try temporaryFolder("dns-bare-cert")
        defer { try? FileManager.default.removeItem(at: bare) }
        try FileManager.default.createDirectory(at: bare.appending(path: "cloudflared-admin"),
                                                withIntermediateDirectories: true)
        try Data("-----BEGIN CERTIFICATE-----\nnothing\n-----END CERTIFICATE-----\n".utf8)
            .write(to: bare.appending(path: "cloudflared-admin/cert.pem"))
        let untouched = FakeHTTP { _ in
            Issue.record("the API must not be called without a token")
            return HTTPResponse(status: 200)
        }
        let bareAdmin = TunnelAdmin(configFolder: bare, stack: StackConfig.defaults(dataRoot: "/data"),
                                    runner: ScriptedRunner { _, _ in CommandResult(status: 0) },
                                    tools: testTools, http: untouched)
        await #expect(throws: SettingsError.self) {
            try await bareAdmin.deleteDNSRoute(hostname: "tv.example.com", tunnelID: "tid")
        }
        #expect(untouched.requests.withLock { $0 }.isEmpty)
    }

    /// Zone API answers with `zoneTarget` (nil = no CNAME); public DNS answers with `publicAnswer` JSON.
    private func verifyAdmin(_ folder: URL, zoneTarget: String?, publicAnswer: String) throws -> TunnelAdmin {
        try writeCertToken(folder, zone: "Z", token: "T")
        let http = FakeHTTP { request in
            let url = request.url!.absoluteString
            if url.hasPrefix("https://api.cloudflare.com/") {
                #expect(url == "https://api.cloudflare.com/client/v4/zones/Z/dns_records?name=tv.example.com&type=CNAME")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer T")
                let result = zoneTarget.map { #"[{"id":"1","type":"CNAME","name":"tv.example.com","content":"\#($0)"}]"# } ?? "[]"
                return HTTPResponse(status: 200, body: Data(#"{"result":\#(result)}"#.utf8))
            }
            return HTTPResponse(status: 200, body: Data(publicAnswer.utf8))
        }
        return TunnelAdmin(configFolder: folder, stack: StackConfig.defaults(dataRoot: "/data"),
                           runner: ScriptedRunner { _, _ in CommandResult(status: 0) }, tools: testTools, http: http)
    }

    @Test func verifyDNSRouteNeedsTheZoneCNAMEAndPublicResolution() async throws {
        let folder = try temporaryFolder("dns-verify")
        defer { try? FileManager.default.removeItem(at: folder) }
        let proxied = #"{"Answer":[{"type":1,"data":"104.21.0.1"}]}"#
        let validator = { (admin: TunnelAdmin) in SettingsValidator(http: admin.http) }

        // Proxied record targeting this tunnel: passes.
        let good = try verifyAdmin(folder, zoneTarget: "tid.cfargotunnel.com.", publicAnswer: proxied)
        try await good.verifyDNSRoute(hostname: "tv.example.com", tunnelID: "tid", validator: validator(good))

        // Resolving publicly is not enough: the zone's CNAME must target this tunnel.
        let other = try verifyAdmin(folder, zoneTarget: "other.cfargotunnel.com", publicAnswer: proxied)
        await #expect(throws: SettingsError("tv.example.com points to other.cfargotunnel.com, not this tunnel")) {
            try await other.verifyDNSRoute(hostname: "tv.example.com", tunnelID: "tid", validator: validator(other))
        }
        let none = try verifyAdmin(folder, zoneTarget: nil, publicAnswer: proxied)
        await #expect(throws: SettingsError("tv.example.com has no CNAME record in the zone")) {
            try await none.verifyDNSRoute(hostname: "tv.example.com", tunnelID: "tid", validator: validator(none))
        }

        // Right target but not yet public.
        let pending = try verifyAdmin(folder, zoneTarget: "tid.cfargotunnel.com", publicAnswer: #"{"Status":3}"#)
        await #expect(throws: ValidationError("tv.example.com is not in public DNS yet")) {
            try await pending.verifyDNSRoute(hostname: "tv.example.com", tunnelID: "tid", validator: validator(pending))
        }
    }
}

// MARK: - TeleseerrSettings

@Suite struct TeleseerrSettingsTests {
    @Test func templateHasEveryKeyAndMarksOnlySecrets() {
        let template = TeleseerrSettings.template()
        for key in TeleseerrSettings.Key.allCases {
            #expect(template[key] != nil, "missing \(key.rawValue)")
        }
        #expect(template[.seerrURL] == "http://seerr:5055")
        #expect(template[.radarr4kURL] == "http://radarr4k:17878")
        #expect(template[.botToken] == "")
        #expect(TeleseerrSettings.Key.botToken.isSecret)
        #expect(TeleseerrSettings.Key.seerrAPIKey.isSecret)
        #expect(TeleseerrSettings.Key.sonarr4kAPIKey.isSecret)
        #expect(!TeleseerrSettings.Key.seerrURL.isSecret)
        #expect(!TeleseerrSettings.Key.adminUserID.isSecret)

        var edited = template
        edited[.botToken] = "123:abc"
        #expect(edited.env[TeleseerrSettings.Key.botToken.rawValue] == "123:abc")
        edited[.botToken] = nil
        #expect(edited[.botToken] == nil)
    }
}

@Suite struct TransmissionSeedingTests {
    // Transmission's own file may hold the ratio as 2 (int) or 2.5 (double); both must read back,
    // and edits must keep every other key.
    @Test func seedingLimitsReadBothNumberFormsAndRoundTrip() throws {
        let json = #"{"ratio-limit": 2, "ratio-limit-enabled": false, "idle-seeding-limit": 45, "idle-seeding-limit-enabled": false, "peer-port": 51413, "x-unknown": "kept"}"#
        var settings = try TransmissionSettings(json: Data(json.utf8))
        #expect(settings.ratioLimit == 2.0)
        #expect(settings.idleSeedingLimit == 45)
        settings.ratioLimitEnabled = true
        settings.ratioLimit = 1.5
        settings.idleSeedingLimitEnabled = true
        let reread = try TransmissionSettings(json: settings.jsonData())
        #expect(reread.ratioLimitEnabled && reread.idleSeedingLimitEnabled)
        #expect(reread.ratioLimit == 1.5)
        #expect(reread.idleSeedingLimit == 45)
        #expect(String(decoding: try reread.jsonData(), as: UTF8.self).contains("\"x-unknown\" : \"kept\""))
    }
}

@Suite struct TransmissionLoginTests {
    // The linuxserver image turns sign-in off at every start unless USER and PASS are set, so the
    // "Require sign-in" switch must produce exactly that env, keep other keys, and never lose the password.
    @Test func signInIsDrivenByUserAndPass() throws {
        let base = EnvFile(text: "TZ=Europe/Berlin\n")
        let on = try TransmissionLogin.updated(base, required: true, username: "admin", newPassword: "s3cret")
        #expect(on["USER"] == "admin" && on["PASS"] == "s3cret" && on["TZ"] == "Europe/Berlin")
        #expect(TransmissionLogin.isRequired(on))
        let kept = try TransmissionLogin.updated(on, required: true, username: "admin", newPassword: "")
        #expect(kept["PASS"] == "s3cret")
        let off = try TransmissionLogin.updated(on, required: false, username: "admin", newPassword: "")
        #expect(off["USER"] == nil && off["PASS"] == nil && off["TZ"] == "Europe/Berlin")
        #expect(!TransmissionLogin.isRequired(off))
        #expect(throws: TransmissionLogin.MissingPassword.self) {
            try TransmissionLogin.updated(base, required: true, username: "admin", newPassword: "")
        }
    }
}
