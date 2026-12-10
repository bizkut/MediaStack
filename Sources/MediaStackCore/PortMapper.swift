import Darwin
import Foundation
import os

private let portmapLog = Logger(subsystem: "local.media.MediaStack", category: "portmap")

/// C strings from getifaddrs/inet_ntop without the deprecated `String(cString:)` overloads.
func string(fromCChars chars: [CChar]) -> String {
    let bytes = chars.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
}

func string(fromCChars pointer: UnsafePointer<CChar>) -> String {
    let bytes = UnsafeBufferPointer(start: pointer, count: strlen(pointer)).map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
}

// Router port forwarding for the stack: NAT-PMP first, UPnP IGD as the fallback. Transmission's
// own UPnP cannot reach the router from inside Docker (the request comes from the container's
// address), so MediaStack creates the mapping from the Mac.
//
// Everything that touches the network goes through `DatagramTransport`, `HTTPClient` or
// `NetworkLocator`, so unit tests inject fakes and never reach a real router.

public enum PortMapperError: Error, Equatable, CustomStringConvertible {
    case network(String)
    case timeout
    case gateway(String)
    case natpmp(code: Int)
    case upnp(code: Int, message: String)
    case protocolViolation(String)

    public var description: String {
        switch self {
        case .network(let message): message
        case .timeout: "no answer from the router"
        case .gateway(let message): message
        case .natpmp(let code): "NAT-PMP error \(code) (\(Self.natpmpMessage(code)))"
        case .upnp(let code, let message): "UPnP error \(code): \(message)"
        case .protocolViolation(let message): "unexpected router answer: \(message)"
        }
    }

    static func natpmpMessage(_ code: Int) -> String {
        switch code {
        case 1: "unsupported version"
        case 2: "not authorized or refused"
        case 3: "network failure"
        case 4: "out of resources"
        case 5: "unsupported opcode"
        default: "unknown result"
        }
    }
}

// MARK: - Datagrams

public struct Datagram: Sendable, Equatable {
    public var bytes: [UInt8]
    public var host: String
    public var port: UInt16

    public init(bytes: [UInt8], host: String, port: UInt16) {
        self.bytes = bytes
        self.host = host
        self.port = port
    }
}

public protocol DatagramTransport: Sendable {
    /// Sends to `host:port`; a multicast destination (SSDP) needs no special setup for sending.
    func send(_ bytes: [UInt8], to host: String, port: UInt16) async throws
    func receive(timeout: Duration) async throws -> Datagram
    func close()
}

/// BSD-socket UDP transport (IPv4) bound to an ephemeral port on all interfaces.
public final class UDPTransport: DatagramTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32 = -1

    public init() {}

    deinit { close() }

    private func open() throws -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        if descriptor >= 0 { return descriptor }
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else {
            throw PortMapperError.network("socket: \(String(cString: strerror(errno)))")
        }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: INADDR_ANY)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            let message = String(cString: strerror(errno))
            Darwin.close(fd)
            throw PortMapperError.network("bind: \(message)")
        }
        descriptor = fd
        return fd
    }

    public func send(_ bytes: [UInt8], to host: String, port: UInt16) async throws {
        let fd = try open()
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else {
            throw PortMapperError.network("not an IPv4 address: \(host)")
        }
        let sent = bytes.withUnsafeBytes { buffer in
            withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, buffer.baseAddress, buffer.count, 0, $0,
                           socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == bytes.count else {
            throw PortMapperError.network("sendto: \(String(cString: strerror(errno)))")
        }
    }

    public func receive(timeout: Duration) async throws -> Datagram {
        let fd = try open()
        var pollDescriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let milliseconds = Int32(max(1.0, (timeout.timeInterval * 1000).rounded()))
        let ready = poll(&pollDescriptor, 1, milliseconds)
        if ready == 0 { throw PortMapperError.timeout }
        if ready < 0 {
            if errno == EINTR { throw PortMapperError.timeout }
            throw PortMapperError.network("poll: \(String(cString: strerror(errno)))")
        }
        var buffer = [UInt8](repeating: 0, count: 4096)
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let count = buffer.withUnsafeMutableBytes { bytes in
            withUnsafeMutablePointer(to: &storage) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, bytes.baseAddress, bytes.count, 0, $0, &length)
                }
            }
        }
        guard count >= 0 else {
            throw PortMapperError.network("recvfrom: \(String(cString: strerror(errno)))")
        }
        var host = ""
        var port: UInt16 = 0
        if storage.ss_family == sa_family_t(AF_INET) {
            withUnsafePointer(to: storage) { pointer in
                pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { address in
                    var raw = address.pointee.sin_addr
                    var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &raw, &text, socklen_t(INET_ADDRSTRLEN)) != nil {
                        host = string(fromCChars: text)
                    }
                    port = address.pointee.sin_port.bigEndian
                }
            }
        } else if storage.ss_family == sa_family_t(AF_INET6) {
            withUnsafePointer(to: storage) { pointer in
                pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { address in
                    var raw = address.pointee.sin6_addr
                    var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    if inet_ntop(AF_INET6, &raw, &text, socklen_t(INET6_ADDRSTRLEN)) != nil {
                        host = string(fromCChars: text)
                    }
                    port = address.pointee.sin6_port.bigEndian
                }
            }
        }
        return Datagram(bytes: Array(buffer.prefix(Int(count))), host: host, port: port)
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if descriptor >= 0 {
            Darwin.close(descriptor)
            descriptor = -1
        }
    }
}

// MARK: - Gateway and LAN IP

public struct NetworkLocation: Sendable, Equatable {
    public var gateway: String
    public var lanIP: String

    public init(gateway: String, lanIP: String) {
        self.gateway = gateway
        self.lanIP = lanIP
    }
}

/// Default gateway and the Mac's address on the interface that route uses. Injectable for tests.
public struct NetworkLocator: Sendable {
    public var locate: @Sendable () async throws -> NetworkLocation

    public init(locate: @escaping @Sendable () async throws -> NetworkLocation) {
        self.locate = locate
    }

    public static func live(runner: any CommandRunner = ProcessRunner()) -> NetworkLocator {
        NetworkLocator {
            let result = try await runner.run("/sbin/route", ["-n", "get", "default"], timeout: .seconds(5))
            guard result.status == 0 else {
                throw PortMapperError.gateway("route -n get default failed: \(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
            guard let route = parseRoute(result.stdout) else {
                throw PortMapperError.gateway("no default route")
            }
            guard let lanIP = lanIP(for: route.interface) else {
                throw PortMapperError.gateway("no IPv4 address on \(route.interface)")
            }
            return NetworkLocation(gateway: route.gateway, lanIP: lanIP)
        }
    }

    /// `route -n get default` prints `gateway: 10.0.1.1` and `interface: en0`.
    public static func parseRoute(_ output: String) -> (gateway: String, interface: String)? {
        var gateway: String?
        var interface: String?
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ":", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "gateway": gateway = parts[1]
            case "interface": interface = parts[1]
            default: break
            }
        }
        guard let gateway, let interface, !gateway.isEmpty, !interface.isEmpty else { return nil }
        return (gateway, interface)
    }

    /// The first IPv4 address assigned to `interface` (getifaddrs).
    public static func lanIP(for interface: String) -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = pointer {
            defer { pointer = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr,
                  address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            guard string(fromCChars: entry.pointee.ifa_name) == interface else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(MemoryLayout<sockaddr_in>.size)
            if getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                return string(fromCChars: host)
            }
        }
        return nil
    }
}

// MARK: - Port forwarding backends

public enum PortForwardMethod: String, Sendable, Equatable, Codable {
    case natpmp
    case upnp
    case none
}

public struct MappedPort: Sendable, Equatable {
    public var externalPort: Int
    /// Lifetime the router granted; 0 means "no lease" (UPnP 725 retry).
    public var lifetime: Int

    public init(externalPort: Int, lifetime: Int) {
        self.externalPort = externalPort
        self.lifetime = lifetime
    }
}

public protocol PortForwardBackend: AnyObject, Sendable {
    var method: PortForwardMethod { get }
    func externalAddress() async throws -> String?
    func map(port: Int, proto: String, lifetime: Int, description: String) async throws -> MappedPort
    func unmap(port: Int, proto: String) async throws
    /// Read-only lookup of an existing mapping; nil when there is none.
    func probe(port: Int, proto: String) async throws -> MappedPort?
    func close()
}

public extension PortForwardBackend {
    func probe(port: Int, proto: String) async throws -> MappedPort? { nil }
    func close() {}
}

// MARK: - NAT-PMP (RFC 6886)

public final class NATPMPClient: PortForwardBackend, @unchecked Sendable {
    public static let port: UInt16 = 5351

    public let method = PortForwardMethod.natpmp
    private let gateway: String
    private let transport: any DatagramTransport
    private let sleep: @Sendable (Duration) async throws -> Void

    public init(gateway: String, transport: any DatagramTransport = UDPTransport(),
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.gateway = gateway
        self.transport = transport
        self.sleep = sleep
    }

    public func close() { transport.close() }

    // MARK: Requests

    /// RFC 6886 §3.2: version 0, opcode 0, nothing else (2 bytes).
    static func externalAddressRequest() -> [UInt8] {
        [0, 0]
    }

    static func mapRequest(proto: String, internalPort: Int, externalPort: Int, lifetime: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 12)
        bytes[0] = 0
        bytes[1] = proto.lowercased() == "udp" ? 1 : 2
        writeUInt16(&bytes, 4, UInt16(clamping: internalPort))
        writeUInt16(&bytes, 6, UInt16(clamping: externalPort))
        writeUInt32(&bytes, 8, UInt32(clamping: lifetime))
        return bytes
    }

    // MARK: Operations

    public func externalAddress() async throws -> String? {
        let response = try await exchange(Self.externalAddressRequest(), opcode: 0)
        guard response.count >= 8 else { throw PortMapperError.protocolViolation("short external address answer") }
        try Self.checkResult(response)
        guard response.count >= 12 else { throw PortMapperError.protocolViolation("short external address answer") }
        let bytes = Array(response[8..<min(response.count, 24)])
        if bytes.count == 4 {
            return bytes.map { String($0) }.joined(separator: ".")
        }
        return Self.ipv6String(bytes)
    }

    public func map(port: Int, proto: String, lifetime: Int, description: String) async throws -> MappedPort {
        try await map(proto: proto, internalPort: port, externalPort: port, lifetime: lifetime)
    }

    public func map(proto: String, internalPort: Int, externalPort: Int, lifetime: Int) async throws -> MappedPort {
        let opcode: UInt8 = proto.lowercased() == "udp" ? 1 : 2
        let request = Self.mapRequest(proto: proto, internalPort: internalPort,
                                      externalPort: externalPort, lifetime: lifetime)
        let response = try await exchange(request, opcode: opcode)
        guard response.count >= 8 else { throw PortMapperError.protocolViolation("short map answer") }
        try Self.checkResult(response)
        guard response.count >= 16 else { throw PortMapperError.protocolViolation("short map answer") }
        let mapped = Int(readUInt16(response, 10))
        let granted = Int(readUInt32(response, 12))
        // Deletion (lifetime 0) may echo external port 0; a real mapping must have one.
        if lifetime > 0 && mapped == 0 {
            throw PortMapperError.protocolViolation("gateway assigned no external port")
        }
        return MappedPort(externalPort: mapped > 0 ? mapped : externalPort, lifetime: granted)
    }

    public func unmap(port: Int, proto: String) async throws {
        _ = try await map(proto: proto, internalPort: port, externalPort: port, lifetime: 0)
    }

    // `map(proto:internalPort:...)` vs unmap: `map` with lifetime 0 is the RFC's delete.
    public func unmap(proto: String, internalPort: Int, externalPort: Int) async throws {
        _ = try await map(proto: proto, internalPort: internalPort, externalPort: externalPort, lifetime: 0)
    }

    // MARK: Wire

    /// Retries at 250 ms and 500 ms (bounded to ~2 s), per RFC 6886 section 3.
    private func exchange(_ request: [UInt8], opcode: UInt8) async throws -> [UInt8] {
        var lastError: Error = PortMapperError.timeout
        for (index, delay) in [Duration.zero, .milliseconds(250), .milliseconds(500)].enumerated() {
            if delay > .zero { try? await sleep(delay) }
            do {
                try await transport.send(request, to: gateway, port: Self.port)
                let datagram = try await transport.receive(
                    timeout: [.milliseconds(250), .milliseconds(500), .seconds(1)][min(index, 2)])
                try Self.checkHeader(datagram.bytes, expectedOpcode: opcode)
                return datagram.bytes
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    static func checkHeader(_ bytes: [UInt8], expectedOpcode: UInt8) throws {
        guard bytes.count >= 8 else { throw PortMapperError.protocolViolation("answer too short") }
        guard bytes[0] == 0 else { throw PortMapperError.protocolViolation("unsupported NAT-PMP version \(bytes[0])") }
        guard bytes[1] == expectedOpcode | 0x80 else {
            throw PortMapperError.protocolViolation("opcode \(bytes[1]) for request \(expectedOpcode)")
        }
    }

    static func checkResult(_ bytes: [UInt8]) throws {
        let code = Int(readUInt16(bytes, 2))
        guard code == 0 else { throw PortMapperError.natpmp(code: code) }
    }

    private static func ipv6String(_ bytes: [UInt8]) -> String {
        stride(from: 0, to: bytes.count, by: 2).map {
            String(format: "%02x%02x", bytes[$0], bytes[$0 + 1])
        }.joined(separator: ":")
    }
}

/// Big-endian helpers shared with the UPnP client.
func readUInt16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
    guard bytes.count >= offset + 2 else { return 0 }
    return UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
}

func readUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
    guard bytes.count >= offset + 4 else { return 0 }
    return UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16
        | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
}

func writeUInt16(_ bytes: inout [UInt8], _ offset: Int, _ value: UInt16) {
    bytes[offset] = UInt8(value >> 8)
    bytes[offset + 1] = UInt8(value & 0xff)
}

func writeUInt32(_ bytes: inout [UInt8], _ offset: Int, _ value: UInt32) {
    bytes[offset] = UInt8((value >> 24) & 0xff)
    bytes[offset + 1] = UInt8((value >> 16) & 0xff)
    bytes[offset + 2] = UInt8((value >> 8) & 0xff)
    bytes[offset + 3] = UInt8(value & 0xff)
}

// MARK: - UPnP IGD

public final class UPnPIGDClient: PortForwardBackend, @unchecked Sendable {
    public static let igdDeviceTypes = [
        "urn:schemas-upnp-org:device:InternetGatewayDevice:1",
        "urn:schemas-upnp-org:device:InternetGatewayDevice:2",
    ]
    public static let ssdpAddress = "239.255.255.250"
    public static let ssdpPort: UInt16 = 1900

    public let method = PortForwardMethod.upnp
    private let lanIP: String
    private let http: any HTTPClient
    private let transport: any DatagramTransport
    private let sleep: @Sendable (Duration) async throws -> Void
    private let lock = NSLock()
    private var control: (url: URL, serviceType: String)?

    public init(lanIP: String, http: any HTTPClient = URLSessionHTTPClient(),
                transport: any DatagramTransport = UDPTransport(),
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.lanIP = lanIP
        self.http = http
        self.transport = transport
        self.sleep = sleep
    }

    public func close() { transport.close() }

    // MARK: Discovery

    public func externalAddress() async throws -> String? {
        let values = try await soap(action: "GetExternalIPAddress", arguments: [])
        return values["NewExternalIPAddress"]
    }

    public func map(port: Int, proto: String, lifetime: Int, description: String) async throws -> MappedPort {
        try await addPortMapping(port: port, proto: proto, description: description, lifetime: lifetime)
    }

    public func unmap(port: Int, proto: String) async throws {
        do {
            _ = try await soap(action: "DeletePortMapping", arguments: [
                ("NewRemoteHost", ""),
                ("NewExternalPort", String(port)),
                ("NewProtocol", proto.uppercased()),
            ])
        } catch PortMapperError.upnp(let code, _) where code == 714 || code == 718 {
            // No such entry already: the mapping is gone.
        }
    }

    public func addPortMapping(port: Int, proto: String, description: String, lifetime: Int) async throws -> MappedPort {
        func arguments(lease: Int) -> [(String, String)] {
            [
                ("NewRemoteHost", ""),
                ("NewExternalPort", String(port)),
                ("NewProtocol", proto.uppercased()),
                ("NewInternalPort", String(port)),
                ("NewInternalClient", lanIP),
                ("NewEnabled", "1"),
                ("NewPortMappingDescription", description),
                ("NewLeaseDuration", String(lease)),
            ]
        }
        do {
            _ = try await soap(action: "AddPortMapping", arguments: arguments(lease: lifetime))
            return MappedPort(externalPort: port, lifetime: lifetime)
        } catch PortMapperError.upnp(let code, _) where code == 725 && lifetime > 0 {
            // Routers that refuse a non-zero lease (725 OnlyPermanentLeasesSupported).
            _ = try await soap(action: "AddPortMapping", arguments: arguments(lease: 0))
            return MappedPort(externalPort: port, lifetime: 0)
        }
    }

    public func getSpecificPortMappingEntry(port: Int, proto: String) async throws -> MappedPort? {
        do {
            let values = try await soap(action: "GetSpecificPortMappingEntry", arguments: [
                ("NewRemoteHost", ""),
                ("NewExternalPort", String(port)),
                ("NewProtocol", proto.uppercased()),
            ])
            guard values["NewEnabled"] != "0" else { return nil }
            return MappedPort(externalPort: port, lifetime: Int(values["NewLeaseDuration"] ?? "") ?? 0)
        } catch PortMapperError.upnp(let code, _) where code == 714 {
            return nil
        }
    }

    public func probe(port: Int, proto: String) async throws -> MappedPort? {
        try await getSpecificPortMappingEntry(port: port, proto: proto)
    }

    func endpoints() async throws -> (url: URL, serviceType: String) {
        if let control = lock.withLock({ control }) { return control }
        let location = try await discoverLocation()
        let request = URLRequest(url: location)
        let response = try await http.send(request)
        guard response.status == 200 else {
            throw PortMapperError.gateway("IGD description returned HTTP \(response.status)")
        }
        guard let found = Self.parseDescription(response.body, location: location) else {
            throw PortMapperError.gateway("no WANIPConnection or WANPPPConnection service in the IGD description")
        }
        lock.withLock { control = found }
        return found
    }

    /// SSDP M-SEARCH, then the first LOCATION header of a 200 answer.
    func discoverLocation() async throws -> URL {
        for deviceType in Self.igdDeviceTypes {
            let request = Self.ssdpRequest(deviceType: deviceType)
            try await transport.send(request, to: Self.ssdpAddress, port: Self.ssdpPort)
            for _ in 0..<4 {
                do {
                    let answer = try await transport.receive(timeout: .seconds(1))
                    if let location = Self.parseSSDPLocation(answer.bytes) { return location }
                } catch {
                    break
                }
            }
            try? await sleep(.milliseconds(50))
        }
        throw PortMapperError.gateway("no UPnP Internet Gateway Device answered")
    }

    static func ssdpRequest(deviceType: String) -> [UInt8] {
        let text = """
        M-SEARCH * HTTP/1.1\r
        HOST: \(ssdpAddress):\(ssdpPort)\r
        MAN: "ssdp:discover"\r
        MX: 2\r
        ST: \(deviceType)\r
        \r
        """
        return Array(text.utf8)
    }

    /// First `LOCATION:` header of an HTTP 200 SSDP answer.
    public static func parseSSDPLocation(_ bytes: [UInt8]) -> URL? {
        let text = String(decoding: bytes, as: UTF8.self)
        let lines = text.components(separatedBy: "\r\n").flatMap { $0.components(separatedBy: "\n") }
        guard let status = lines.first, status.contains("200") else { return nil }
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard name == "location" else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let url = URL(string: value) { return url }
        }
        return nil
    }

    /// Picks the WANIPConnection (preferred) or WANPPPConnection service and resolves its control URL.
    public static func parseDescription(_ data: Data, location: URL) -> (url: URL, serviceType: String)? {
        let parser = DescriptionParser()
        let xml = XMLParser(data: data)
        xml.delegate = parser
        xml.parse()
        let preferred = parser.services.first { $0["serviceType"]?.contains("WANIPConnection") == true }
        let service = preferred ?? parser.services.first { $0["serviceType"]?.contains("WANPPPConnection") == true }
        guard let service, let type = service["serviceType"], let reference = service["controlURL"],
              !reference.isEmpty, let url = resolveURL(reference, against: location) else { return nil }
        return (url, type)
    }

    /// RFC 3986 relative resolution against the IGD description URL.
    public static func resolveURL(_ reference: String, against location: URL) -> URL? {
        if let url = URL(string: reference), url.scheme != nil { return url }
        guard let scheme = location.scheme, let host = location.host else { return nil }
        let port = location.port.map { ":\($0)" } ?? ""
        let origin = "\(scheme)://\(host)\(port)"
        if reference.hasPrefix("/") {
            return URL(string: origin + reference)
        }
        var basePath = location.path
        if let slash = basePath.lastIndex(of: "/") {
            basePath = String(basePath[...slash])
        } else {
            basePath = "/"
        }
        if basePath.isEmpty { basePath = "/" }
        return URL(string: origin + basePath + reference)
    }

    // MARK: SOAP

    static func soapEnvelope(serviceType: String, action: String, arguments: [(String, String)]) -> String {
        let body = arguments.map { name, value in
            "<\(name)>\(xmlEscape(value))</\(name)>"
        }.joined()
        return """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" \
        s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>\
        <u:\(action) xmlns:u="\(xmlEscape(serviceType))">\(body)</u:\(action)>\
        </s:Body></s:Envelope>
        """
    }

    static func xmlEscape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private func soap(action: String, arguments: [(String, String)]) async throws -> [String: String] {
        let endpoint = try await endpoints()
        var request = URLRequest(url: endpoint.url)
        request.httpMethod = "POST"
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(endpoint.serviceType)#\(action)\"", forHTTPHeaderField: "SOAPAction")
        let envelope = Self.soapEnvelope(serviceType: endpoint.serviceType, action: action, arguments: arguments)
        request.httpBody = Data(envelope.utf8)
        let response = try await http.send(request)
        let values = Self.parseSOAPResponse(response.body)
        if response.status != 200 || values["errorCode"] != nil || values["faultstring"] != nil {
            let code = Int(values["errorCode"] ?? "") ?? -1
            let message = values["faultstring"] ?? "HTTP \(response.status)"
            throw PortMapperError.upnp(code: code, message: message)
        }
        return values
    }

    static func parseSOAPResponse(_ data: Data) -> [String: String] {
        let parser = SOAPResponseParser()
        let xml = XMLParser(data: data)
        xml.delegate = parser
        xml.parse()
        return parser.values
    }
}

// MARK: - XML delegates

private final class DescriptionParser: NSObject, XMLParserDelegate {
    private(set) var services: [[String: String]] = []
    private var current: [String: String]?
    private var text = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = Self.localName(elementName)
        if name == "service" { current = [:] }
        text = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        let name = Self.localName(elementName)
        if var service = current {
            if ["serviceType", "controlURL"].contains(name) {
                service[name] = text.trimmingCharacters(in: .whitespacesAndNewlines)
                current = service
            }
            if name == "service" {
                services.append(service)
                current = nil
            }
        }
        text = ""
    }

    private static func localName(_ name: String) -> String {
        name.split(separator: ":").last.map(String.init) ?? name
    }
}

private final class SOAPResponseParser: NSObject, XMLParserDelegate {
    private(set) var values: [String: String] = [:]
    private var text = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        text = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty { values[name] = value }
        text = ""
    }
}

// MARK: - Status

public struct PortForwardStatus: Sendable, Equatable, Codable, Identifiable {
    public var port: Int
    public var proto: String
    public var method: PortForwardMethod
    public var externalPort: Int?
    public var expiresAt: Date?
    /// When the service will renew or re-verify this mapping.
    public var renewsAt: Date?
    public var lastError: String?
    public var warning: String?

    public var id: String { "\(proto)/\(port)" }

    public init(port: Int, proto: String, method: PortForwardMethod = .none,
                externalPort: Int? = nil, expiresAt: Date? = nil, renewsAt: Date? = nil,
                lastError: String? = nil, warning: String? = nil) {
        self.port = port
        self.proto = proto
        self.method = method
        self.externalPort = externalPort
        self.expiresAt = expiresAt
        self.renewsAt = renewsAt
        self.lastError = lastError
        self.warning = warning
    }
}

public struct PortMappingSnapshot: Sendable, Equatable, Codable {
    public var ports: [PortForwardStatus]
    public var externalIP: String?
    public var gateway: String?
    public var lastError: String?
    public var updatedAt: Date?

    public init(ports: [PortForwardStatus] = [], externalIP: String? = nil, gateway: String? = nil,
                lastError: String? = nil, updatedAt: Date? = nil) {
        self.ports = ports
        self.externalIP = externalIP
        self.gateway = gateway
        self.lastError = lastError
        self.updatedAt = updatedAt
    }
}

// MARK: - Service

/// Keeps the router mappings for the forwarded ports alive: NAT-PMP first, UPnP per port.
/// Renews at half the granted lifetime (a zero-lease UPnP mapping is re-verified every 30 minutes)
/// and retries failures with backoff (1, 2, 5, then 10 minutes).
public final class PortMappingService: @unchecked Sendable {
    public typealias Port = (port: Int, proto: String)
    public typealias BackendFactory = @Sendable (NetworkLocation) -> (any PortForwardBackend)?

    public static let zeroLeaseReverify: Duration = .seconds(1800)

    private let locator: NetworkLocator
    private let natpmpFactory: BackendFactory
    private let upnpFactory: BackendFactory
    private let clock: @Sendable () -> Date
    private let sleeper: @Sendable (Duration) async throws -> Void
    private let lifetime: Int
    private let retryDelays: [Duration]

    private let lock = NSLock()
    private var ports: [Port] = []
    private var labels: [String: String] = [:]
    private var statuses: [PortForwardStatus] = []
    private var externalIP: String?
    private var gateway: String?
    private var lastError: String?
    private var updatedAt: Date?
    private var task: Task<Void, Never>?
    private var retryIndex = 0
    private var changeHandler: (@Sendable (PortMappingSnapshot) -> Void)?

    public init(locator: NetworkLocator = .live(),
                natpmpFactory: @escaping BackendFactory = { NATPMPClient(gateway: $0.gateway) },
                upnpFactory: @escaping BackendFactory = { UPnPIGDClient(lanIP: $0.lanIP) },
                clock: @escaping @Sendable () -> Date = { Date() },
                sleeper: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                lifetime: Int = 3600,
                retryDelays: [Duration] = [.seconds(60), .seconds(120), .seconds(300), .seconds(600)]) {
        self.locator = locator
        self.natpmpFactory = natpmpFactory
        self.upnpFactory = upnpFactory
        self.clock = clock
        self.sleeper = sleeper
        self.lifetime = lifetime
        self.retryDelays = retryDelays
    }

    public var onChange: (@Sendable (PortMappingSnapshot) -> Void)? {
        get { lock.withLock { changeHandler } }
        set { lock.withLock { changeHandler = newValue } }
    }

    public var status: PortMappingSnapshot { snapshot() }

    public func snapshot() -> PortMappingSnapshot {
        lock.withLock {
            PortMappingSnapshot(ports: statuses, externalIP: externalIP, gateway: gateway,
                                lastError: lastError, updatedAt: updatedAt)
        }
    }

    /// Starts mapping and renewing. Calling it twice is a no-op.
    public func start(ports: [Port], labels: [String: String] = [:]) {
        let started: Task<Void, Never>? = lock.withLock {
            guard task == nil else { return nil }
            self.ports = ports.map { Port(port: $0.port, proto: $0.proto.lowercased()) }
            portmapLog.notice("starting with \(ports.count, privacy: .public) router-forwarded port(s)")
            self.labels = labels
            statuses = self.ports.map { PortForwardStatus(port: $0.port, proto: $0.proto) }
            retryIndex = 0
            task = nil
            let newTask = Task { [weak self] in
                guard let self else { return }
                while !Task.isCancelled {
                    let delay = await self.refresh()
                    guard !Task.isCancelled else { break }
                    do { try await self.sleeper(delay) } catch { break }
                }
            }
            task = newTask
            return newTask
        }
        _ = started
    }

    /// Cancels renewal; the router mappings stay (Transmission keeps running when the app quits).
    public func stop() {
        lock.withLock {
            task?.cancel()
            task = nil
        }
    }

    /// One mapping pass for scripts (`mediastackctl portmap --apply`).
    @discardableResult
    public func applyOnce(ports: [Port], labels: [String: String] = [:]) async -> PortMappingSnapshot {
        stop()
        lock.withLock {
            self.ports = ports.map { Port(port: $0.port, proto: $0.proto.lowercased()) }
            self.labels = labels
            statuses = self.ports.map { PortForwardStatus(port: $0.port, proto: $0.proto) }
            retryIndex = 0
        }
        _ = await refresh()
        return snapshot()
    }

    /// Read-only check (`mediastackctl portmap`): discovery, NAT-PMP external address and
    /// GetSpecificPortMappingEntry. Creates no mapping.
    public func inspect(ports: [Port]) async -> PortMappingSnapshot {
        stop()
        let now = clock()
        var gateway: String?
        var externalIP: String?
        var lastError: String?
        var location: NetworkLocation?
        do {
            let found = try await locator.locate()
            location = found
            gateway = found.gateway
        } catch {
            lastError = "network: \(error)"
        }

        var natpmp: (any PortForwardBackend)?
        if let location, let backend = natpmpFactory(location) {
            natpmp = backend
            externalIP = try? await backend.externalAddress()
        }

        var upnp: (any PortForwardBackend)?
        if let location, let backend = upnpFactory(location) {
            upnp = backend
            if externalIP == nil { externalIP = try? await backend.externalAddress() }
        }

        var results: [PortForwardStatus] = []
        for port in ports {
            let proto = port.proto.lowercased()
            var entry = PortForwardStatus(port: port.port, proto: proto)
            if let upnp {
                if let mapped = try? await upnp.probe(port: port.port, proto: proto) {
                    entry.method = .upnp
                    entry.externalPort = mapped.externalPort
                    if mapped.lifetime > 0 {
                        entry.expiresAt = now.addingTimeInterval(TimeInterval(mapped.lifetime))
                    }
                }
            }
            if entry.method == .none, natpmp != nil {
                // NAT-PMP has no "read mapping" opcode; report the reachable gateway but no port.
                entry.method = .natpmp
            }
            if entry.method == .none, lastError == nil, location != nil {
                entry.lastError = "no mapping found"
            }
            results.append(entry)
        }
        natpmp?.close()
        upnp?.close()

        lock.withLock {
            self.ports = ports.map { Port(port: $0.port, proto: $0.proto.lowercased()) }
            statuses = results
            self.externalIP = externalIP
            self.gateway = gateway
            self.lastError = lastError
            updatedAt = now
            retryIndex = 0
        }
        emit()
        return snapshot()
    }

    /// Deletes every mapping this service created, then forgets them.
    public func removeAll() async {
        stop()
        let previous = lock.withLock { statuses }
        guard !previous.isEmpty else { return }
        var location: NetworkLocation?
        do { location = try await locator.locate() } catch { location = nil }
        let natpmp = location.flatMap(natpmpFactory)
        let upnp = location.flatMap(upnpFactory)
        for entry in previous where entry.method != .none {
            let backend = entry.method == .natpmp ? natpmp : upnp
            try? await backend?.unmap(port: entry.port, proto: entry.proto)
        }
        natpmp?.close()
        upnp?.close()
        lock.withLock {
            statuses = previous.map { entry in
                var cleared = entry
                cleared.method = .none
                cleared.externalPort = nil
                cleared.expiresAt = nil
                cleared.renewsAt = nil
                cleared.lastError = nil
                cleared.warning = nil
                return cleared
            }
            self.ports = []
        }
        emit()
    }

    /// Re-maps immediately (the Settings "Renew now" button).
    @discardableResult
    public func renewNow() async -> PortMappingSnapshot {
        let current = lock.withLock { ports }
        guard !current.isEmpty else { return snapshot() }
        _ = await refresh()
        return snapshot()
    }

    // MARK: Loop internals

    private func refresh() async -> Duration {
        let ports = lock.withLock { self.ports }
        guard !ports.isEmpty else { return .seconds(3600) }
        let now = clock()

        let location: NetworkLocation
        do {
            location = try await locator.locate()
        } catch {
            portmapLog.error("network discovery failed: \(String(describing: error), privacy: .public)")
            lock.withLock {
                gateway = nil
                lastError = "network: \(error)"
                updatedAt = now
                for index in statuses.indices {
                    statuses[index].method = .none
                    statuses[index].lastError = "network: \(error)"
                    statuses[index].externalPort = nil
                    statuses[index].expiresAt = nil
                    statuses[index].renewsAt = nil
                }
            }
            emit()
            return nextBackoff()
        }

        let natpmp = natpmpFactory(location)
        var natpmpFailed = false
        var upnp: (any PortForwardBackend)?
        var externalIP: String?
        if let natpmp { externalIP = try? await natpmp.externalAddress() }

        var updated: [PortForwardStatus] = []
        var hadError = false

        for port in ports {
            let description = description(for: port)
            if !natpmpFailed, let backend = natpmp {
                do {
                    let mapped = try await backend.map(port: port.port, proto: port.proto,
                                                       lifetime: lifetime, description: description)
                    updated.append(makeStatus(port, method: .natpmp, mapped: mapped, error: nil))
                    continue
                } catch {
                    natpmpFailed = true
                }
            }
            if upnp == nil { upnp = upnpFactory(location) }
            if let backend = upnp {
                do {
                    let mapped = try await backend.map(port: port.port, proto: port.proto,
                                                       lifetime: lifetime, description: description)
                    updated.append(makeStatus(port, method: .upnp, mapped: mapped, error: nil))
                    continue
                } catch {
                    hadError = true
                    updated.append(makeStatus(port, method: .none, mapped: nil, error: "UPnP: \(error)"))
                    continue
                }
            }
            hadError = true
            updated.append(makeStatus(port, method: .none, mapped: nil,
                                      error: "NAT-PMP and UPnP both failed"))
        }

        if externalIP == nil, let upnp { externalIP = try? await upnp.externalAddress() }
        natpmp?.close()
        upnp?.close()

        lock.withLock {
            statuses = updated
            self.externalIP = externalIP
            gateway = location.gateway
            lastError = nil
            updatedAt = now
        }
        emit()

        if hadError {
            return min(nextBackoff(), renewInterval())
        }
        lock.withLock { retryIndex = 0 }
        return renewInterval()
    }

    private func description(for port: Port) -> String {
        let label = lock.withLock { labels["\(port.port)/\(port.proto)"] }
        return ["MediaStack", label, "\(port.port)/\(port.proto)"].compactMap { $0 }.joined(separator: " ")
    }

    private func makeStatus(_ port: Port, method: PortForwardMethod, mapped: MappedPort?, error: String?) -> PortForwardStatus {
        var entry = PortForwardStatus(port: port.port, proto: port.proto, method: method)
        guard let mapped else {
            entry.lastError = error
            portmapLog.error("\(port.port, privacy: .public)/\(port.proto, privacy: .public) not mapped via \(method.rawValue, privacy: .public): \(error ?? "unknown", privacy: .public)")
            return entry
        }
        portmapLog.notice("\(port.port, privacy: .public)/\(port.proto, privacy: .public) mapped via \(method.rawValue, privacy: .public) to external \(mapped.externalPort, privacy: .public), lifetime \(mapped.lifetime, privacy: .public) s")
        let now = clock()
        let seconds = mapped.lifetime > 0 ? TimeInterval(mapped.lifetime) : TimeInterval(Self.zeroLeaseReverify.timeInterval)
        entry.externalPort = mapped.externalPort
        entry.expiresAt = now.addingTimeInterval(seconds)
        // Half the granted lifetime; a zero-lease mapping is re-verified on the whole 30 minutes.
        entry.renewsAt = now.addingTimeInterval(mapped.lifetime > 0 ? seconds / 2 : seconds)
        entry.lastError = error
        if mapped.externalPort != port.port {
            entry.warning = "The router assigned external port \(mapped.externalPort) instead of \(port.port); "
                + "Transmission announces its own port, so peers may still be unreachable."
        }
        return entry
    }

    private func renewInterval() -> Duration {
        let now = clock()
        let renewals = lock.withLock { statuses.compactMap(\.renewsAt) }
        guard let earliest = renewals.min() else { return retryDelays.last ?? .seconds(600) }
        let remaining = max(0, earliest.timeIntervalSince1970 - now.timeIntervalSince1970)
        return .seconds(remaining)
    }

    private func nextBackoff() -> Duration {
        guard !retryDelays.isEmpty else { return .seconds(600) }
        let index = lock.withLock {
            let index = min(retryIndex, retryDelays.count - 1)
            retryIndex += 1
            return index
        }
        return retryDelays[index]
    }

    private func emit() {
        let callback = lock.withLock { changeHandler }
        callback?(snapshot())
    }
}
