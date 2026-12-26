import CryptoKit
import Foundation
import Network

/// No SSH credentials enter the transport. Only the Mac that deployed the server
/// holds its access key. Each other Mac receives its own derived token via HPKE.
nonisolated struct MacRelayEndpoint: Codable, Equatable, Sendable {
    let host: String
    let port: Int
    let pin: String
    let token: String

    func validated() throws -> Self {
        guard let ip = IPv4Address(host), host == ip.rawValue.map(String.init).joined(separator: "."),
              Self.supported(ip), (1024...65535).contains(port), port != 3478,
              Self.hex(pin) != nil, Self.hex(token) != nil else {
            throw MacLinkError("中继地址或凭证无效。请检查公网 IPv4 地址、端口和服务版本。")
        }
        return self
    }

    static func supported(_ ip: IPv4Address) -> Bool {
        let b = ip.rawValue
        switch (b[0], b[1]) {
        case (0, _), (10, _), (100, 64...127), (127, _), (169, 254), (172, 16...31),
             (192, 168), (198, 18...19), (224..., _): return false
        default: return true
        }
    }

    private static func hex(_ text: String) -> Data? {
        let bytes = Array(text.utf8)
        guard bytes.count == 64, bytes.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        func value(_ c: UInt8) -> UInt8 { c < 58 ? c - 48 : c - 87 }
        return Data(stride(from: 0, to: 64, by: 2).map { value(bytes[$0]) << 4 | value(bytes[$0 + 1]) })
    }

    func credential(for id: String) throws -> Self {
        guard let bytes = Self.hex(token), MacNearbyChannel.serviceName(id) != nil else {
            throw MacLinkError("设备标识或中继密钥无效。")
        }
        let auth = HMAC<SHA256>.authenticationCode(for: Data(("inchspace-relay/1/" + id).utf8), using: SymmetricKey(data: bytes))
        return Self(host: host, port: port, pin: pin, token: auth.map { String(format: "%02x", $0) }.joined())
    }
}

nonisolated enum MacRelayMode: String, Codable, Sendable, CaseIterable {
    case automatic, local, relay
    var title: String {
        switch self {
        case .automatic: "自动选择"
        case .local: "仅局域网"
        case .relay: "强制中继"
        }
    }
    var help: String {
        switch self {
        case .automatic: "优先局域网，异地尝试 P2P 直连和私有中继。小文件还可通过 iCloud 云盘传输。"
        case .local: "文件和远程协助仅通过局域网传输。设备发现和权限更新仍使用 iCloud 云盘。"
        case .relay: "文件和远程协助都通过私有中继传输。适合测试中继或直连受限的网络。"
        }
    }
}

nonisolated struct MacRelayTicket: Codable, Equatable, Sendable {
    var endpoint: MacRelayEndpoint?
    let issued: Date
}

nonisolated struct MacRelayOptions: Codable, Equatable, Sendable {
    var mode = MacRelayMode.automatic
    var serverID: UUID?
    var endpoint: MacRelayEndpoint?
    var issuer: String?
    var issued = Date.distantPast
    var blocked: Set<String> = []
    var revoked: Set<String> = []
    var distributes: Bool { serverID != nil }

    func configuration(localID: String) throws -> MacRelayEndpoint? {
        guard mode != .local, let endpoint else { return nil }
        return try distributes ? endpoint.credential(for: localID) : endpoint
    }

    func tickets(for peers: [MacCloudPeer]) throws -> [(MacPeerKeys, MacRelayTicket)] {
        guard distributes else { return [] }
        return try peers.map { peer in
            let endpoint = revoked.contains(peer.id) ? nil : try endpoint?.credential(for: peer.id)
            return (peer.keys, MacRelayTicket(endpoint: endpoint, issued: issued))
        }
    }

    mutating func update(from peers: [MacCloudPeer], now: Date) throws -> Bool {
        guard (!distributes || endpoint == nil), mode != .local else { return false }
        let candidates = peers.filter { peer in
            guard let ticket = peer.ticket, ticket.issued > issued, ticket.issued <= now.addingTimeInterval(60),
                  !blocked.contains(peer.id) else { return false }
            if let issuer, endpoint != nil { return issuer == peer.id }
            return (try? ticket.endpoint?.validated()) != nil
        }
        guard let peer = candidates.max(by: { ($0.ticket?.issued ?? .distantPast) < ($1.ticket?.issued ?? .distantPast) }),
              let ticket = peer.ticket else { return false }
        endpoint = try ticket.endpoint?.validated()
        serverID = nil
        revoked = []
        issued = ticket.issued
        issuer = peer.id
        if endpoint == nil { mode = .automatic }
        return true
    }
}

nonisolated struct MacRelayStatus: Equatable, Sendable {
    var online = false
    var peers: Set<String> = []
    var routes: [String: String] = [:]
    var message: String?
}
