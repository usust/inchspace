import Foundation
import Network
import SystemConfiguration

@MainActor
final class NetworkHealthPathObserver {
    private var monitor: NWPathMonitor?

    func start(_ receive: @escaping @MainActor @Sendable (NetworkHealthPath) -> Void) {
        guard monitor == nil else { return }
        let observer = NWPathMonitor()
        monitor = observer
        observer.pathUpdateHandler = { [weak self, weak observer] path in
            let snapshot = NetworkHealthPath.read(path)
            Task { @MainActor [weak self, weak observer] in
                guard let self, let observer, self.monitor === observer else { return }
                receive(snapshot)
            }
        }
        observer.start(queue: DispatchQueue(label: "inchspace.networkHealth.path", qos: .utility))
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
    }

    isolated deinit { stop() }
}

nonisolated extension NetworkHealthPath {
    private static func global(_ entity: CFString) -> String {
        SCDynamicStoreKeyCreateNetworkGlobalEntity(nil, kSCDynamicStoreDomainState, entity) as String
    }

    private static func interface(_ name: CFString, _ entity: CFString) -> String {
        SCDynamicStoreKeyCreateNetworkInterfaceEntity(nil, kSCDynamicStoreDomainState, name, entity) as String
    }

    /// Read the route, DNS and interface information in a single dynamic-store snapshot.
    fileprivate static func read(_ path: NWPath) -> NetworkHealthPath {
        let interfaces = path.availableInterfaces.filter { path.usesInterfaceType($0.type) }
        let types = Dictionary(interfaces.map { ($0.name, $0.type) }, uniquingKeysWith: { first, _ in first })
        let keys = [kSCEntNetIPv4, kSCEntNetIPv6, kSCEntNetDNS].map(global)
        let patterns = [kSCEntNetIPv4, kSCEntNetIPv6].map { interface(kSCCompAnyRegex, $0) }
        let store = SCDynamicStoreCreate(nil, "inchspace.networkHealth" as CFString, nil, nil)
        let values = store.flatMap { SCDynamicStoreCopyMultiple($0, keys as CFArray, patterns as CFArray) as? [String: [String: Any]] } ?? [:]
        return snapshot(connected: path.status == .satisfied, types: types, values: values)
    }

    static func snapshot(connected: Bool, types: [String: NWInterface.InterfaceType], values: [String: [String: Any]]) -> Self {
        let ipv4 = values[global(kSCEntNetIPv4)] ?? [:]
        let ipv6 = values[global(kSCEntNetIPv6)] ?? [:]
        let devices = Set([ipv4, ipv6].compactMap { $0[kSCDynamicStorePropNetPrimaryInterface as String] as? String }).sorted()
        let names = devices.isEmpty && types.count == 1 ? Array(types.keys) : devices
        let interfacesUsed = Set(names.map { Self.name(of: types[$0]) }).sorted()
        func addresses(_ entity: CFString, _ key: CFString) -> [String] {
            names.flatMap { device -> [String] in
                values[interface(device as CFString, entity)]?[key as String] as? [String] ?? []
            }
        }
        let gateway = Self.localGateway(devices: devices, types: types, ipv4: ipv4[kSCPropNetIPv4Router as String] as? String,
                                        ipv6: ipv6[kSCPropNetIPv6Router as String] as? String)
        return .init(connected: connected, interface: interfacesUsed.isEmpty ? "未知" : interfacesUsed.joined(separator: "、"),
                     ipv4: addresses(kSCEntNetIPv4, kSCPropNetIPv4Addresses), ipv6: addresses(kSCEntNetIPv6, kSCPropNetIPv6Addresses),
                     gateway: gateway, dns: values[global(kSCEntNetDNS)]?[kSCPropNetDNSServerAddresses as String] as? [String] ?? [],
                     device: names.joined(separator: "、"))
    }

    private static func name(of type: NWInterface.InterfaceType?) -> String {
        switch type {
        case .wifi: "Wi-Fi"
        case .wiredEthernet: "以太网"
        case .cellular: "蜂窝网络"
        case .loopback: "本机回环"
        case .other: "其他接口"
        default: "未知"
        }
    }

    /// IPv4 and IPv6 can be routed through different interfaces. Never infer a LAN router for a tunnel.
    static func localGateway(devices: [String], types: [String: NWInterface.InterfaceType], ipv4: String?, ipv6: String?) -> String? {
        guard devices.count == 1, let device = devices.first,
              types[device] == .wifi || types[device] == .wiredEthernet else { return nil }
        if let ipv4, NetworkHealthProbe.validLocalAddress(ipv4) { return ipv4 }
        guard let ipv6 else { return nil }
        let address = ipv6.hasSuffix("%" + device) ? String(ipv6.dropLast(device.count + 1)) : ipv6
        return NetworkHealthProbe.validLocalAddress(address) ? address : nil
    }
}
