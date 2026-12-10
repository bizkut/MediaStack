import Foundation
import Testing
@testable import MediaStackCore

// MARK: - Fakes

/// Scripted datagrams: records what was sent and hands out queued answers (or a fixed failure).
private final class RecordingTransport: DatagramTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var incoming: [Datagram]
    private var failure: Error?
    private var sentDatagrams: [(bytes: [UInt8], host: String, port: UInt16)] = []

    init(incoming: [Datagram] = [], failure: Error? = nil) {
        self.incoming = incoming
        self.failure = failure
    }

    func send(_ bytes: [UInt8], to host: String, port: UInt16) async throws {
        lock.withLock { sentDatagrams.append((bytes, host, port)) }
    }

    func receive(timeout: Duration) async throws -> Datagram {
        try lock.withLock {
            if let failure { throw failure }
            guard !incoming.isEmpty else { throw PortMapperError.timeout }
            return incoming.removeFirst()
        }
    }

    func close() {}

    func respond(_ datagram: Datagram) {
        lock.withLock { incoming.append(datagram) }
    }

    var sent: [(bytes: [UInt8], host: String, port: UInt16)] {
        lock.withLock { sentDatagrams }
    }
}

private struct StubHTTP: HTTPClient {
    let handler: @Sendable (URLRequest) async throws -> HTTPResponse

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        try await handler(request)
    }
}

private final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [URLRequest] = []

    func record(_ request: URLRequest) {
        lock.withLock { stored.append(request) }
    }

    var requests: [URLRequest] { lock.withLock { stored } }
}

private final class FakeBackend: PortForwardBackend, @unchecked Sendable {
    let method: PortForwardMethod
    var external: String? = "203.0.113.5"
    var mapResult = MappedPort(externalPort: 51413, lifetime: 3600)
    var mapError: Error?
    private(set) var unmaps: [(port: Int, proto: String)] = []
    private(set) var maps: [(port: Int, proto: String, lifetime: Int, description: String)] = []

    init(method: PortForwardMethod) { self.method = method }

    func externalAddress() async throws -> String? { external }

    func map(port: Int, proto: String, lifetime: Int, description: String) async throws -> MappedPort {
        maps.append((port, proto, lifetime, description))
        if let mapError { throw mapError }
        return mapResult
    }

    func unmap(port: Int, proto: String) async throws {
        unmaps.append((port, proto))
    }

    func probe(port: Int, proto: String) async throws -> MappedPort? { nil }

    func close() {}
}

private final class SnapshotWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: PortMappingSnapshot?
    private var continuation: CheckedContinuation<PortMappingSnapshot, Never>?

    func record(_ snapshot: PortMappingSnapshot) {
        lock.lock()
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(returning: snapshot)
        } else {
            pending = snapshot
            lock.unlock()
        }
    }

    func next() async -> PortMappingSnapshot {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let pending {
                self.pending = nil
                lock.unlock()
                continuation.resume(returning: pending)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }
}

private actor SleepRecorder {
    private var recorded: [Duration] = []
    private var waiters: [CheckedContinuation<Duration, Never>] = []

    func note(_ duration: Duration) {
        recorded.append(duration)
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume(returning: duration) }
    }

    func first() async -> Duration {
        if let first = recorded.first { return first }
        return await withCheckedContinuation { waiters.append($0) }
    }
}

// MARK: - NAT-PMP

@Suite struct NATPMPTests {
    private func successResponse(opcode: UInt8, externalPort: UInt16, lifetime: UInt32,
                                 internalPort: UInt16 = 51413) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 16)
        bytes[0] = 0
        bytes[1] = opcode | 0x80
        writeUInt16(&bytes, 8, internalPort)
        writeUInt16(&bytes, 10, externalPort)
        writeUInt32(&bytes, 12, lifetime)
        return bytes
    }

    private func client(_ transport: RecordingTransport, gateway: String = "10.0.1.1") -> NATPMPClient {
        NATPMPClient(gateway: gateway, transport: transport, sleep: { _ in })
    }

    @Test func udpMapRequestBytesFollowRFC6886() async throws {
        let transport = RecordingTransport(incoming: [
            Datagram(bytes: successResponse(opcode: 1, externalPort: 51413, lifetime: 3600),
                     host: "10.0.1.1", port: 5351),
        ])
        let mapping = try await client(transport).map(proto: "udp", internalPort: 51413,
                                                     externalPort: 51413, lifetime: 3600)
        #expect(mapping == MappedPort(externalPort: 51413, lifetime: 3600))
        #expect(transport.sent.count == 1)
        #expect(transport.sent[0].bytes == [0, 1, 0, 0, 0xc8, 0xd5, 0xc8, 0xd5, 0, 0, 0x0e, 0x10])
        #expect(transport.sent[0].host == "10.0.1.1")
        #expect(transport.sent[0].port == 5351)
    }

    @Test func tcpMapRequestUsesOpcodeTwo() async throws {
        let transport = RecordingTransport(incoming: [
            Datagram(bytes: successResponse(opcode: 2, externalPort: 51413, lifetime: 7200),
                     host: "10.0.1.1", port: 5351),
        ])
        _ = try await client(transport).map(proto: "tcp", internalPort: 51413,
                                            externalPort: 51413, lifetime: 7200)
        #expect(transport.sent[0].bytes == [0, 2, 0, 0, 0xc8, 0xd5, 0xc8, 0xd5, 0, 0, 0x1c, 0x20])
    }

    @Test func unmapIsAMapWithZeroLifetime() async throws {
        let transport = RecordingTransport()
        transport.respond(Datagram(bytes: successResponse(opcode: 2, externalPort: 51413, lifetime: 0),
                                   host: "10.0.1.1", port: 5351))
        try await client(transport).unmap(port: 51413, proto: "tcp")
        #expect(transport.sent[0].bytes == [0, 2, 0, 0, 0xc8, 0xd5, 0xc8, 0xd5, 0, 0, 0, 0])
    }

    @Test func assignedExternalPortMayDiffer() async throws {
        let transport = RecordingTransport(incoming: [
            Datagram(bytes: successResponse(opcode: 2, externalPort: 60000, lifetime: 3600),
                     host: "10.0.1.1", port: 5351),
        ])
        let mapping = try await client(transport).map(proto: "tcp", internalPort: 51413,
                                                      externalPort: 51413, lifetime: 3600)
        #expect(mapping.externalPort == 60000)
        #expect(mapping.lifetime == 3600)
    }

    @Test func nonzeroResultCodeThrows() async throws {
        var errorAnswer = [UInt8](repeating: 0, count: 8)
        errorAnswer[0] = 0
        errorAnswer[1] = 0x81
        writeUInt16(&errorAnswer, 2, 2)
        let transport = RecordingTransport(incoming: [
            Datagram(bytes: errorAnswer, host: "10.0.1.1", port: 5351),
        ])
        do {
            _ = try await client(transport).map(proto: "udp", internalPort: 51413,
                                                externalPort: 51413, lifetime: 3600)
            Issue.record("expected a NAT-PMP error")
        } catch let error as PortMapperError {
            #expect(error == .natpmp(code: 2))
        }
    }

    @Test func externalAddressParsesIPv4() async throws {
        var answer = [UInt8](repeating: 0, count: 12)
        answer[0] = 0
        answer[1] = 0x80
        answer[8] = 203
        answer[9] = 0
        answer[10] = 113
        answer[11] = 9
        let transport = RecordingTransport(incoming: [
            Datagram(bytes: answer, host: "10.0.1.1", port: 5351),
        ])
        let address = try await client(transport).externalAddress()
        #expect(address == "203.0.113.9")
        #expect(transport.sent[0].bytes == [0, 0])   // RFC 6886 §3.2: exactly version + opcode
    }

    @Test func timeoutExhaustsRetries() async throws {
        let transport = RecordingTransport(failure: PortMapperError.timeout)
        do {
            _ = try await client(transport).map(proto: "udp", internalPort: 51413,
                                                externalPort: 51413, lifetime: 3600)
            Issue.record("expected a timeout")
        } catch let error as PortMapperError {
            #expect(error == .timeout)
        }
        #expect(transport.sent.count == 3)
    }
}

// MARK: - UPnP

@Suite struct UPnPTests {
    private let descriptionXML = """
    <?xml version="1.0"?>
    <root xmlns="urn:schemas-upnp-org:device-1-0">
      <device>
        <deviceType>urn:schemas-upnp-org:device:InternetGatewayDevice:1</deviceType>
        <deviceList><device><deviceType>urn:schemas-upnp-org:device:WANDevice:1</deviceType>
          <deviceList><device><deviceType>urn:schemas-upnp-org:device:WANConnectionDevice:1</deviceType>
            <serviceList>
              <service>
                <serviceType>urn:schemas-upnp-org:service:WANPPPConnection:1</serviceType>
                <controlURL>/ctl/ppp</controlURL>
              </service>
              <service>
                <serviceType>urn:schemas-upnp-org:service:WANIPConnection:1</serviceType>
                <controlURL>ctl/ip</controlURL>
              </service>
            </serviceList>
          </device></deviceList>
        </device></deviceList>
      </device>
    </root>
    """

    private var ssdpAnswer: Datagram {
        let text = "HTTP/1.1 200 OK\r\nCACHE-CONTROL: max-age=120\r\n"
            + "LOCATION: http://10.0.1.1:5000/root/desc.xml\r\nST: urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\n\r\n"
        return Datagram(bytes: Array(text.utf8), host: "10.0.1.1", port: 1900)
    }

    @Test func ssdpAnswerLocationIsParsed() {
        let location = UPnPIGDClient.parseSSDPLocation(ssdpAnswer.bytes)
        #expect(location?.absoluteString == "http://10.0.1.1:5000/root/desc.xml")
        #expect(UPnPIGDClient.parseSSDPLocation(Array("NOTIFY * HTTP/1.1\r\n\r\n".utf8)) == nil)
    }

    @Test func descriptionPicksWANIPConnectionAndJoinsRelativeControlURL() {
        let location = URL(string: "http://10.0.1.1:5000/root/desc.xml")!
        let found = UPnPIGDClient.parseDescription(Data(descriptionXML.utf8), location: location)
        #expect(found?.serviceType == "urn:schemas-upnp-org:service:WANIPConnection:1")
        #expect(found?.url.absoluteString == "http://10.0.1.1:5000/root/ctl/ip")
    }

    @Test func descriptionAcceptsAbsoluteControlURL() {
        let xml = descriptionXML.replacingOccurrences(of: "ctl/ip", with: "http://192.168.1.1:7000/control")
        let found = UPnPIGDClient.parseDescription(Data(xml.utf8),
                                                   location: URL(string: "http://10.0.1.1:5000/root/desc.xml")!)
        #expect(found?.url.absoluteString == "http://192.168.1.1:7000/control")
    }

    private func client(transport: RecordingTransport, log: RequestLog,
                        control: @escaping @Sendable (URLRequest) -> HTTPResponse) -> UPnPIGDClient {
        let xml = descriptionXML
        let http = StubHTTP { request in
            log.record(request)
            guard let url = request.url else { return HTTPResponse(status: 400) }
            if url.path == "/root/desc.xml" {
                return HTTPResponse(status: 200, body: Data(xml.utf8))
            }
            return control(request)
        }
        return UPnPIGDClient(lanIP: "10.0.1.46", http: http, transport: transport, sleep: { _ in })
    }

    @Test func addPortMappingSendsExpectedSOAPBody() async throws {
        let transport = RecordingTransport(incoming: [ssdpAnswer])
        let log = RequestLog()
        let upnp = client(transport: transport, log: log) { _ in HTTPResponse(status: 200) }
        let mapping = try await upnp.addPortMapping(port: 51413, proto: "tcp",
                                                    description: "MediaStack transmission 51413/tcp",
                                                    lifetime: 3600)
        #expect(mapping == MappedPort(externalPort: 51413, lifetime: 3600))
        let control = try #require(log.requests.last)
        #expect(control.url?.absoluteString == "http://10.0.1.1:5000/root/ctl/ip")
        #expect(control.httpMethod == "POST")
        #expect(control.value(forHTTPHeaderField: "SOAPAction")?.contains("AddPortMapping") == true)
        let body = String(decoding: try #require(control.httpBody), as: UTF8.self)
        #expect(body.contains("<NewRemoteHost></NewRemoteHost>"))
        #expect(body.contains("<NewExternalPort>51413</NewExternalPort>"))
        #expect(body.contains("<NewProtocol>TCP</NewProtocol>"))
        #expect(body.contains("<NewInternalPort>51413</NewInternalPort>"))
        #expect(body.contains("<NewInternalClient>10.0.1.46</NewInternalClient>"))
        #expect(body.contains("<NewEnabled>1</NewEnabled>"))
        #expect(body.contains("<NewPortMappingDescription>MediaStack transmission 51413/tcp</NewPortMappingDescription>"))
        #expect(body.contains("<NewLeaseDuration>3600</NewLeaseDuration>"))
    }

    @Test func leaseRejectedWith725RetriesWithZero() async throws {
        let transport = RecordingTransport(incoming: [ssdpAnswer])
        let log = RequestLog()
        let fault = """
        <?xml version="1.0"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><s:Fault>
        <faultcode>s:Client</faultcode><faultstring>UPnPError</faultstring><detail>
        <UPnPError xmlns="urn:schemas-upnp-org:control-1-0"><errorCode>725</errorCode>
        <errorDescription>OnlyPermanentLeasesSupported</errorDescription></UPnPError>
        </detail></s:Fault></s:Body></s:Envelope>
        """
        let counter = RequestLog()
        let xml = descriptionXML
        let http = StubHTTP { request in
            log.record(request)
            if request.url?.path == "/root/desc.xml" {
                return HTTPResponse(status: 200, body: Data(xml.utf8))
            }
            counter.record(request)
            if counter.requests.count == 1 {
                return HTTPResponse(status: 500, body: Data(fault.utf8))
            }
            return HTTPResponse(status: 200)
        }
        let upnp = UPnPIGDClient(lanIP: "10.0.1.46", http: http, transport: transport, sleep: { _ in })
        let mapping = try await upnp.addPortMapping(port: 51413, proto: "udp",
                                                    description: "MediaStack transmission 51413/udp",
                                                    lifetime: 3600)
        #expect(mapping == MappedPort(externalPort: 51413, lifetime: 0))
        let bodies = counter.requests.compactMap { $0.httpBody }.map { String(decoding: $0, as: UTF8.self) }
        #expect(bodies.count == 2)
        #expect(bodies[0].contains("<NewLeaseDuration>3600</NewLeaseDuration>"))
        #expect(bodies[1].contains("<NewLeaseDuration>0</NewLeaseDuration>"))
    }

    @Test func soapFaultIsSurfaced() async throws {
        let transport = RecordingTransport(incoming: [ssdpAnswer])
        let log = RequestLog()
        let fault = """
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><s:Fault>
        <faultstring>UPnPError</faultstring><detail><UPnPError><errorCode>718</errorCode>
        <errorDescription>ConflictInMappingEntry</errorDescription></UPnPError></detail>
        </s:Fault></s:Body></s:Envelope>
        """
        let upnp = client(transport: transport, log: log) { _ in
            HTTPResponse(status: 500, body: Data(fault.utf8))
        }
        do {
            _ = try await upnp.addPortMapping(port: 51413, proto: "tcp", description: "x", lifetime: 3600)
            Issue.record("expected a UPnP fault")
        } catch let error as PortMapperError {
            #expect(error == .upnp(code: 718, message: "UPnPError"))
        }
    }
}

// MARK: - Service

@Suite struct PortMappingServiceTests {
    private let locator = NetworkLocator {
        NetworkLocation(gateway: "10.0.1.1", lanIP: "10.0.1.46")
    }
    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func natpmpSuccessMapsPort() async throws {
        let natpmp = FakeBackend(method: .natpmp)
        let service = PortMappingService(locator: locator,
                                         natpmpFactory: { _ in natpmp },
                                         upnpFactory: { _ in nil },
                                         clock: { self.fixedNow },
                                         sleeper: { _ in try await Task.sleep(for: .seconds(3600)) })
        let waiter = SnapshotWaiter()
        service.onChange = waiter.record
        service.start(ports: [(port: 51413, proto: "tcp")], labels: ["51413/tcp": "transmission"])
        let snapshot = await waiter.next()
        service.stop()
        let entry = try #require(snapshot.ports.first)
        #expect(entry.method == .natpmp)
        #expect(entry.externalPort == 51413)
        #expect(entry.expiresAt == fixedNow.addingTimeInterval(3600))
        #expect(entry.renewsAt == fixedNow.addingTimeInterval(1800))
        #expect(snapshot.externalIP == "203.0.113.5")
        #expect(snapshot.gateway == "10.0.1.1")
        #expect(natpmp.maps.count == 1)
        #expect(natpmp.maps[0].description == "MediaStack transmission 51413/tcp")
        #expect(natpmp.maps[0].lifetime == 3600)
    }

    @Test func upnpFallbackWhenNATPMPSilent() async throws {
        let natpmp = FakeBackend(method: .natpmp)
        natpmp.mapError = PortMapperError.timeout
        let upnp = FakeBackend(method: .upnp)
        let service = PortMappingService(locator: locator,
                                         natpmpFactory: { _ in natpmp },
                                         upnpFactory: { _ in upnp },
                                         clock: { self.fixedNow },
                                         sleeper: { _ in try await Task.sleep(for: .seconds(3600)) })
        let waiter = SnapshotWaiter()
        service.onChange = waiter.record
        service.start(ports: [(port: 51413, proto: "tcp"), (port: 51413, proto: "udp")])
        let snapshot = await waiter.next()
        service.stop()
        #expect(snapshot.ports.map(\.method) == [.upnp, .upnp])
        #expect(upnp.maps.count == 2)
        // NAT-PMP is attempted once, then skipped for the remaining ports.
        #expect(natpmp.maps.count == 1)
    }

    @Test func renewalIsScheduledAtHalfLifetime() async throws {
        let natpmp = FakeBackend(method: .natpmp)
        let sleeps = SleepRecorder()
        let service = PortMappingService(locator: locator,
                                         natpmpFactory: { _ in natpmp },
                                         upnpFactory: { _ in nil },
                                         clock: { self.fixedNow },
                                         sleeper: { duration in
                                             await sleeps.note(duration)
                                             throw CancellationError()
                                         })
        service.start(ports: [(port: 51413, proto: "tcp")])
        let delay = await sleeps.first()
        #expect(delay == .seconds(1800))
    }

    @Test func zeroLeaseRenewsAfterThirtyMinutes() async throws {
        let upnp = FakeBackend(method: .upnp)
        upnp.mapResult = MappedPort(externalPort: 51413, lifetime: 0)
        let natpmp = FakeBackend(method: .natpmp)
        natpmp.mapError = PortMapperError.timeout
        let sleeps = SleepRecorder()
        let service = PortMappingService(locator: locator,
                                         natpmpFactory: { _ in natpmp },
                                         upnpFactory: { _ in upnp },
                                         clock: { self.fixedNow },
                                         sleeper: { duration in
                                             await sleeps.note(duration)
                                             throw CancellationError()
                                         })
        service.start(ports: [(port: 51413, proto: "udp")])
        let delay = await sleeps.first()
        #expect(delay == .seconds(1800))
    }

    @Test func stopDoesNotDeleteMappings() async throws {
        let natpmp = FakeBackend(method: .natpmp)
        let service = PortMappingService(locator: locator,
                                         natpmpFactory: { _ in natpmp },
                                         upnpFactory: { _ in nil },
                                         clock: { self.fixedNow },
                                         sleeper: { _ in try await Task.sleep(for: .seconds(3600)) })
        let waiter = SnapshotWaiter()
        service.onChange = waiter.record
        service.start(ports: [(port: 51413, proto: "tcp")])
        _ = await waiter.next()
        service.stop()
        #expect(natpmp.unmaps.isEmpty)
        #expect(service.status.ports.first?.method == .natpmp)
    }

    @Test func removeAllDeletesMappings() async throws {
        let natpmp = FakeBackend(method: .natpmp)
        let service = PortMappingService(locator: locator,
                                         natpmpFactory: { _ in natpmp },
                                         upnpFactory: { _ in nil },
                                         clock: { self.fixedNow },
                                         sleeper: { _ in try await Task.sleep(for: .seconds(3600)) })
        let waiter = SnapshotWaiter()
        service.onChange = waiter.record
        service.start(ports: [(port: 51413, proto: "tcp"), (port: 51413, proto: "udp")])
        _ = await waiter.next()
        await service.removeAll()
        #expect(natpmp.unmaps.count == 2)
        #expect(natpmp.unmaps.map(\.proto) == ["tcp", "udp"])
        #expect(service.status.ports.allSatisfy { $0.method == .none && $0.externalPort == nil })
    }

    @Test func differentExternalPortWarns() async throws {
        let natpmp = FakeBackend(method: .natpmp)
        natpmp.mapResult = MappedPort(externalPort: 60000, lifetime: 3600)
        let service = PortMappingService(locator: locator,
                                         natpmpFactory: { _ in natpmp },
                                         upnpFactory: { _ in nil },
                                         clock: { self.fixedNow },
                                         sleeper: { _ in try await Task.sleep(for: .seconds(3600)) })
        let waiter = SnapshotWaiter()
        service.onChange = waiter.record
        service.start(ports: [(port: 51413, proto: "tcp")])
        let snapshot = await waiter.next()
        service.stop()
        let entry = try #require(snapshot.ports.first)
        #expect(entry.externalPort == 60000)
        #expect(entry.warning?.contains("60000") == true)
    }
}

// MARK: - Model

@Suite struct RouterForwardModelTests {
    @Test func absentRouterForwardDecodesAsNil() throws {
        let json = Data(#"[{"host":51413,"container":51413,"proto":"tcp"}]"#.utf8)
        let ports = try JSONDecoder().decode([PortMapping].self, from: json)
        #expect(ports == [PortMapping(host: 51413, container: 51413)])
        #expect(ports[0].routerForward == nil)
    }

    @Test func explicitRouterForwardDecodes() throws {
        let json = Data(#"[{"host":51413,"container":51413,"proto":"udp","routerForward":true}]"#.utf8)
        let ports = try JSONDecoder().decode([PortMapping].self, from: json)
        #expect(ports[0].routerForward == true)
    }

    @Test func nilRouterForwardIsNotEncoded() throws {
        let data = try JSONEncoder().encode(PortMapping(host: 1, container: 1))
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("routerForward"))
    }

    @Test func composeIsUnaffectedByTheFlag() {
        var cleared = StackConfig.defaults(dataRoot: "/data")
        for container in cleared.containers.indices {
            for port in cleared.containers[container].ports.indices {
                cleared.containers[container].ports[port].routerForward = nil
            }
        }
        let flagged = StackConfig.defaults(dataRoot: "/data")
        #expect(flagged.composeYAML() == cleared.composeYAML())
    }

    @Test func defaultsForwardThePeerPorts() {
        let stack = StackConfig.defaults(dataRoot: "/data")
        let ports = stack.routerForwardedPorts
        #expect(ports.count == 2)
        #expect(ports[0].port == 51413 && ports[0].proto == "tcp")
        #expect(ports[1].port == 51413 && ports[1].proto == "udp")
    }

    @Test func labelsMapForwardedPortsToContainers() {
        let labels = StackConfig.defaults(dataRoot: "/data").routerForwardLabels
        #expect(labels["51413/tcp"] == "transmission")
        #expect(labels["51413/udp"] == "transmission")
    }

    @Test func forwardedPortsSkipDisabledContainers() {
        var stack = StackConfig.defaults(dataRoot: "/data")
        let index = stack.containers.firstIndex { $0.id == "transmission" }!
        stack.containers[index].enabled = false
        #expect(stack.routerForwardedPorts.isEmpty)
    }

    @Test func defaultRouteIsParsed() {
        let output = """
           route to: default
        destination: default
               mask: default
            gateway: 10.0.1.1
          interface: en0
              flags: <UP,GATEWAY,DONE,STATIC,PRCLONING,GLOBAL>
        """
        let route = NetworkLocator.parseRoute(output)
        #expect(route?.gateway == "10.0.1.1")
        #expect(route?.interface == "en0")
        #expect(NetworkLocator.parseRoute("no route here") == nil)
    }
}
