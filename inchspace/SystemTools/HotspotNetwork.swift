import Foundation
import SystemConfiguration

nonisolated struct HotspotInterface: Equatable {
    enum Kind { case wifi, upstream, other }

    let device: String
    let name: String
    let kind: Kind

    var label: String { name == device ? device : "\(name)（\(device)）" }
}

nonisolated struct HotspotNetwork {
    struct RouteDiagram: Equatable {
        var guestPorts: [HotspotInterface] = []
        var uplink: HotspotInterface?
        var hasBothRoles: Bool { guestPorts.count == 1 && uplink != nil }
    }

    enum Advice: Equatable {
        case offline, noWiFi, singleWiFi, checkSource
        case configure(source: HotspotInterface, outlets: [HotspotInterface])
    }

    let hasNetworkPath: Bool
    let primaryDevices: [String]
    let interfaces: [HotspotInterface]

    var radios: [HotspotInterface] { interfaces.filter { $0.kind == .wifi } }

    var sources: [HotspotInterface] {
        primaryDevices.map { device in
            interfaces.first { $0.device == device } ?? HotspotInterface(device: device, name: device, kind: .other)
        }
    }

    var advice: Advice {
        guard hasNetworkPath else { return .offline }
        guard !radios.isEmpty else { return .noWiFi }
        guard sources.count == 1, let source = sources.first, source.kind != .other else { return .checkSource }
        let outlets = radios.filter { $0.device != source.device }
        guard !outlets.isEmpty else { return .singleWiFi }
        return .configure(source: source, outlets: outlets)
    }

    /// The guest ports are suggested roles, not a report of an active hotspot.
    func routeDiagram(previewUplink: String? = nil) -> RouteDiagram {
        if let previewUplink, radios.count > 1, let source = radios.first(where: { $0.device == previewUplink }) {
            return RouteDiagram(guestPorts: radios.filter { $0.device != source.device }, uplink: source)
        }
        switch advice {
        case let .configure(source, outlets): return RouteDiagram(guestPorts: outlets, uplink: source)
        case .singleWiFi, .noWiFi: return RouteDiagram(uplink: sources.count == 1 ? sources.first : nil)
        case .offline, .checkSource: return RouteDiagram()
        }
    }

    @concurrent static func read(hasNetworkPath: Bool) async -> Self? {
        guard let store = SCDynamicStoreCreate(nil, "inchspace.hotspot" as CFString, nil, nil),
              let hardware = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return nil }

        // IPv4 and IPv6 can have different default routes, particularly with a VPN.
        let keys = [kSCEntNetIPv4, kSCEntNetIPv6].map {
            SCDynamicStoreKeyCreateNetworkGlobalEntity(nil, kSCDynamicStoreDomainState, $0)
        }
        guard let globals = SCDynamicStoreCopyMultiple(store, keys as CFArray, nil) as? [String: Any] else { return nil }
        let devices = keys.compactMap { key in
            (globals[key as String] as? [String: Any])?[kSCDynamicStorePropNetPrimaryInterface as String] as? String
        }

        var serviceNames: [String: String] = [:]
        if let prefs = SCPreferencesCreate(nil, "inchspace.hotspot" as CFString, nil),
           let set = SCNetworkSetCopyCurrent(prefs), let services = SCNetworkSetCopyServices(set) as? [SCNetworkService] {
            for service in services where SCNetworkServiceGetEnabled(service) {
                if let interface = SCNetworkServiceGetInterface(service),
                   let device = SCNetworkInterfaceGetBSDName(interface) as String?,
                   let name = SCNetworkServiceGetName(service) as String? {
                    serviceNames[device] = name
                }
            }
        }

        let interfaces = hardware.compactMap { interface -> HotspotInterface? in
            guard let device = SCNetworkInterfaceGetBSDName(interface) as String? else { return nil }
            let name = serviceNames[device] ?? (SCNetworkInterfaceGetLocalizedDisplayName(interface) as String?) ?? device
            let kind: HotspotInterface.Kind
            switch SCNetworkInterfaceGetInterfaceType(interface) {
            case kSCNetworkInterfaceTypeIEEE80211: kind = .wifi
            case kSCNetworkInterfaceTypeEthernet, kSCNetworkInterfaceTypeWWAN, kSCNetworkInterfaceTypeFireWire: kind = .upstream
            default: kind = .other
            }
            return HotspotInterface(device: device, name: name, kind: kind)
        }
        return Self(hasNetworkPath: hasNetworkPath, primaryDevices: Set(devices).sorted(), interfaces: interfaces)
    }
}
