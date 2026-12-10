import Foundation

extension StackConfig {
    public func hostURL(forInNetworkURL url: URL) -> URL? {
        guard let host = url.host, url.scheme == "http" || url.scheme == "https" else { return nil }
        let port = url.port
        guard let spec = containers.first(where: { $0.id == host }) else { return nil }
        // find port mapping whose container port matches
        let mapping: PortMapping?
        if let p = port {
            mapping = spec.ports.first(where: { $0.container == p })
        } else {
            mapping = spec.ports.first
        }
        guard let m = mapping else { return nil }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.host = "127.0.0.1"
        components?.port = m.host
        return components?.url
    }
}
