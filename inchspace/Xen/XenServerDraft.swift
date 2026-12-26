import Foundation
import Network

/// Only the guest's display name and addresses belong in a new server entry.
nonisolated struct XenServerDraft: Equatable, Sendable {
    let name: String
    let addresses: [String]

    init?(vm: XenRecord, guestMetrics: [String: XenValue]) {
        guard vm.isVM else { return nil }
        name = vm.name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        addresses = Self.collectAddresses(vm: vm, guestMetrics: guestMetrics, forLogin: true)
    }

    /// The inventory also shows guest-local addresses, such as fe80::/10.
    static func reportedAddresses(vm: XenRecord, guestMetrics: [String: XenValue]) -> [String] {
        collectAddresses(vm: vm, guestMetrics: guestMetrics, forLogin: false)
    }

    private static func collectAddresses(vm: XenRecord, guestMetrics: [String: XenValue], forLogin: Bool) -> [String] {
        guard case .string(let reference) = vm["guest_metrics"], !reference.isEmpty, reference != "OpaqueRef:NULL",
              let networks = guestMetrics[reference]?.dictionary["networks"]?.dictionary else { return [] }

        var seen = Set<Data>()
        var ipv4: [String] = [], ipv6: [String] = []
        // Xen reports both legacy 0/ip and indexed 0/ipv4/0, 0/ipv6/0 keys.
        for (key, value) in networks.sorted(by: { $0.key.compare($1.key, options: [.numeric, .forcedOrdering]) == .orderedAscending }) {
            let path = key.split(separator: "/", omittingEmptySubsequences: false)
            guard path.count == 2 || (path.count == 3 && UInt(path[2]) != nil),
                  !path[0].isEmpty, ["ip", "ipv4", "ipv6"].contains(path[1].lowercased()),
                  case .string(let raw) = value else { continue }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.utf8.contains(0), !text.contains("%") else { continue }
            if let address = IPv4Address(text) {
                // Exclude 0/8, loopback, multicast and reserved/broadcast ranges.
                let first = address.rawValue[0]
                guard !forLogin || ((1..<224).contains(first) && first != 127 && !address.isLinkLocal) else { continue }
                if seen.insert(address.rawValue).inserted { ipv4.append(text) }
            } else if let address = IPv6Address(text) {
                guard !forLogin || (!address.isAny && !address.isLoopback && !address.isLinkLocal &&
                                    !address.isMulticast && !address.isIPv4Mapped) else { continue }
                if seen.insert(address.rawValue).inserted { ipv6.append(text) }
            }
        }
        return ipv4 + ipv6
    }
}
