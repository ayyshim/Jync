import Foundation
import Darwin

/// Discovers Android 11+ Wireless Debugging pairing and connection endpoints via Bonjour (mDNS).
public final class ADBDiscovery: NSObject, @unchecked Sendable {
    public typealias UpdateHandler = @Sendable ([ADBDiscoveredService]) -> Void

    private let pairingBrowser = NetServiceBrowser()
    private let connectBrowser = NetServiceBrowser()
    private var resolving: Set<NetService> = []
    private var discovered: [String: ADBDiscoveredService] = [:]
    private var onUpdate: UpdateHandler?

    public override init() {
        super.init()
        pairingBrowser.delegate = self
        connectBrowser.delegate = self
    }

    public func start(onUpdate: @escaping UpdateHandler) {
        self.onUpdate = onUpdate
        DispatchQueue.main.async {
            self.discovered.removeAll()
            self.pairingBrowser.searchForServices(ofType: ADBServiceKind.pairing.rawValue, inDomain: "local.")
            self.connectBrowser.searchForServices(ofType: ADBServiceKind.connect.rawValue, inDomain: "local.")
        }
    }

    public func stop() {
        DispatchQueue.main.async {
            self.pairingBrowser.stop()
            self.connectBrowser.stop()
            for service in self.resolving {
                service.stop()
            }
            self.resolving.removeAll()
        }
    }

    private func notify() {
        let sorted = discovered.values.sorted { lhs, rhs in
            if lhs.kind != rhs.kind { return lhs.kind == .connect }
            return lhs.name < rhs.name
        }
        onUpdate?(sorted)
    }

    private static func extractIPv4(from addresses: [Data]?) -> String? {
        guard let addresses else { return nil }
        for data in addresses {
            let ip: String? = data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return nil }
                let sockAddr = base.assumingMemoryBound(to: sockaddr.self)
                guard sockAddr.pointee.sa_family == sa_family_t(AF_INET) else { return nil }
                var addrIn = base.assumingMemoryBound(to: sockaddr_in.self).pointee
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &addrIn.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
                    return nil
                }
                return String(cString: buffer)
            }
            if let ip { return ip }
        }
        return nil
    }
}

extension ADBDiscovery: NetServiceBrowserDelegate {
    public func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        resolving.insert(service)
        service.delegate = self
        service.resolve(withTimeout: 5.0)
    }

    public func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        let kind: ADBServiceKind = (browser === pairingBrowser) ? .pairing : .connect
        discovered.removeValue(forKey: "\(kind.rawValue)::\(service.name)")
        if !moreComing { notify() }
    }
}

extension ADBDiscovery: NetServiceDelegate {
    public func netServiceDidResolveAddress(_ sender: NetService) {
        resolving.remove(sender)
        let kind: ADBServiceKind = sender.type.contains("pairing") ? .pairing : .connect
        let host = Self.extractIPv4(from: sender.addresses)
            ?? sender.hostName?.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            ?? ""
        guard !host.isEmpty, sender.port > 0 else { return }

        let item = ADBDiscoveredService(name: sender.name, kind: kind, host: host, port: sender.port)
        discovered[item.id] = item
        notify()
    }

    public func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        resolving.remove(sender)
    }
}
