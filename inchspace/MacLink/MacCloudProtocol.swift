import CryptoKit
import Foundation
import Security

nonisolated struct MacCloudShare: Codable, Sendable, Identifiable, Equatable {
    let id: UUID
    let name: String
    let writable: Bool
}

nonisolated struct MacFileRequest: Codable, Sendable, Equatable {
    enum Action: String, Codable, Sendable { case list, download, upload, createFolder, rename, delete }
    var action: Action
    var shareID: UUID
    var path: [String] = []
    var name: String?
    var revision: String?
    var data: Data?
    var chunk: MacFileChunk?
    var checksum: Data?
    var operationID: UUID? = nil
    static let maxBytes = 32 * 1024 * 1024
    var mutating: Bool { action != .list && action != .download }
}

nonisolated struct MacFileChunk: Codable, Sendable, Equatable {
    static let bytes = 2 * 1024 * 1024
    static let maximum: Int64 = 32 * 1024 * 1024 * 1024
    let offset: Int64
    let total: Int64
    let digest: Data
}

nonisolated struct MacFileEntry: Codable, Sendable, Identifiable, Equatable {
    let name: String
    let directory: Bool
    let size: Int64
    let modified: Date
    let revision: String
    var id: String { name }
}

nonisolated struct MacFileReply: Codable, Sendable, Equatable {
    var entries: [MacFileEntry] = []
    var data: Data?
    var error: String?
    var received: Int64?
    var checksum: Data?
}

nonisolated struct MacPeerKeys: Codable, Sendable, Equatable, Identifiable {
    let signing: Data
    let agreement: Data
    var id: String { SHA256.hash(data: signing + agreement).map { String(format: "%02x", $0) }.joined() }
    var shortID: String { String(id.prefix(12)).uppercased() }
}

nonisolated struct MacCloudPeer: Sendable, Identifiable, Equatable {
    let keys: MacPeerKeys
    let name: String
    let seen: Date
    let shares: [MacCloudShare]
    var localHost: String? = nil
    var ticket: MacRelayTicket? = nil
    var supportsLive = false
    var route: MacRouteAdvertisement? = nil
    var id: String { keys.id }
    var supportsOperationQuery: Bool { route?.version == MacRouteAdvertisement.currentVersion && route?.operationQuery == true }
}

nonisolated enum MacRouteTransport: String, Codable, Hashable, Sendable {
    case local, relay, cloud
}

/// A recipient-specific, versioned description of stable routing preferences.
/// Availability still comes from the live transport state; this value must not
/// be used as an authorization decision.
nonisolated struct MacRouteAdvertisement: Codable, Equatable, Sendable {
    static let currentVersion = 1
    var version = currentVersion
    var transports: Set<MacRouteTransport> = []
    var mode = MacRelayMode.automatic
    var relayConfigured = false
    var relayOnline = false
    var operationQuery = false
    var blocked = false

    var isSupported: Bool { version == Self.currentVersion }

    private enum CodingKeys: String, CodingKey {
        case version, transports, mode, relayConfigured, relayOnline, operationQuery, blocked
    }

    init(version: Int = MacRouteAdvertisement.currentVersion,
         transports: Set<MacRouteTransport> = [], mode: MacRelayMode = .automatic,
         relayConfigured: Bool = false, relayOnline: Bool = false,
         operationQuery: Bool = false, blocked: Bool = false) {
        self.version = version
        self.transports = transports
        self.mode = mode
        self.relayConfigured = relayConfigured
        self.relayOnline = relayOnline
        self.operationQuery = operationQuery
        self.blocked = blocked
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        guard version == Self.currentVersion else {
            transports = []
            mode = .automatic
            relayConfigured = false
            relayOnline = false
            operationQuery = false
            blocked = false
            return
        }
        transports = try container.decodeIfPresent(Set<MacRouteTransport>.self, forKey: .transports) ?? []
        mode = try container.decodeIfPresent(MacRelayMode.self, forKey: .mode) ?? .automatic
        relayConfigured = try container.decodeIfPresent(Bool.self, forKey: .relayConfigured) ?? false
        relayOnline = try container.decodeIfPresent(Bool.self, forKey: .relayOnline) ?? false
        operationQuery = try container.decodeIfPresent(Bool.self, forKey: .operationQuery) ?? false
        blocked = try container.decodeIfPresent(Bool.self, forKey: .blocked) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(transports, forKey: .transports)
        try container.encode(mode, forKey: .mode)
        try container.encode(relayConfigured, forKey: .relayConfigured)
        try container.encode(relayOnline, forKey: .relayOnline)
        try container.encode(operationQuery, forKey: .operationQuery)
        try container.encode(blocked, forKey: .blocked)
    }
}

nonisolated struct MacCloudCall: Codable, Sendable {
    let issued: Date
    let request: MacFileRequest
    static let lifetime: TimeInterval = 100
    func isCurrent(at now: Date) -> Bool { (-20...Self.lifetime).contains(now.timeIntervalSince(issued)) }
}

nonisolated struct MacOperationQuery: Codable, Sendable, Equatable {
    let issued: Date
    let originalIssued: Date?
    let request: MacFileRequest

    static let lifetime: TimeInterval = MacCloudCall.lifetime
    func isCurrent(at now: Date) -> Bool { (-20...Self.lifetime).contains(now.timeIntervalSince(issued)) }

    init(issued: Date = Date(), originalIssued: Date? = nil, request: MacFileRequest) {
        self.issued = issued
        self.originalIssued = originalIssued
        var metadata = request
        metadata.data = nil
        metadata.checksum = nil
        self.request = metadata
    }
}

nonisolated enum MacOperationState: String, Codable, Sendable {
    case executed, notExecuted, inProgress, failed, unknown
}

nonisolated struct MacOperationStatus: Codable, Sendable, Equatable {
    var state: MacOperationState
    var received: Int64?
    var reply: MacFileReply?
}

/// Both transports carry the same authenticated, recipient-specific bytes. Only routing data is visible.
nonisolated struct MacCloudPacket: Codable, Sendable {
    let from: String
    let id: UUID
    let encapsulatedKey: Data
    let ciphertext: Data
    static let maxSize = 36 * 1024 * 1024
    enum Kind: String, Codable {
        case call, reply, shares, relayTicket, settings, assist, assistReply
        case route, operationQuery, operationStatus, diagnostics
    }
    var purpose: Kind? = nil

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maxSize else { throw MacLinkError("传输内容超过限制。") }
        return try PropertyListDecoder().decode(Self.self, from: data)
    }
}

nonisolated struct MacCloudIdentity: Sendable {
    private let signing: Curve25519.Signing.PrivateKey
    private let agreement: Curve25519.KeyAgreement.PrivateKey
    let keys: MacPeerKeys

    init(raw: Data? = nil) throws {
        if let raw {
            guard raw.count == 64 else { throw MacLinkError("本机设备身份不可用。") }
            signing = try Curve25519.Signing.PrivateKey(rawRepresentation: raw.prefix(32))
            agreement = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw.suffix(32))
        } else {
            signing = .init()
            agreement = .init()
        }
        keys = MacPeerKeys(signing: signing.publicKey.rawRepresentation, agreement: agreement.publicKey.rawRepresentation)
    }

    static func load(account: String) throws -> Self {
        let service = (Bundle.main.bundleIdentifier ?? "vip.lylab.inchspace") + ".mac-peers.v1"
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account, kSecAttrSynchronizable as String: false]
        var result: CFTypeRef?
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecSuccess, let raw = result as? Data { return try Self(raw: raw) }
        guard status == errSecItemNotFound else { throw MacLinkError("无法读取本机身份，请解锁钥匙串后重试。") }
        let identity = try Self()
        var item = query
        item[kSecAttrLabel as String] = "寸空间 · 我的 Mac 设备身份"
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecValueData as String] = identity.signing.rawRepresentation + identity.agreement.rawRepresentation
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw MacLinkError("无法将设备身份保存到本机钥匙串。") }
        return identity
    }

    private static func info(_ kind: MacCloudPacket.Kind, from: String, to: String, id: UUID) -> Data {
        Data("inchspace.mac.v1/\(kind.rawValue)/\(from)/\(to)/\(id.uuidString)".utf8)
    }

    func seal<T: Encodable>(_ value: T, kind: MacCloudPacket.Kind, to peer: MacPeerKeys, id: UUID) throws -> Data {
        let key = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer.agreement)
        var sender = try HPKE.Sender(recipientKey: key, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                                     info: Self.info(kind, from: keys.id, to: peer.id, id: id), authenticatedBy: agreement)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(value)
        guard data.count < MacCloudPacket.maxSize - 1024 else { throw MacLinkError("传输内容超过限制。") }
        return try encoder.encode(MacCloudPacket(from: keys.id, id: id, encapsulatedKey: sender.encapsulatedKey,
                                                ciphertext: sender.seal(data), purpose: kind))
    }

    func open<T: Decodable>(_ type: T.Type, packet: MacCloudPacket, kind: MacCloudPacket.Kind,
                            from peer: MacPeerKeys, id: UUID) throws -> T {
        guard packet.from == peer.id, packet.id == id, packet.encapsulatedKey.count == 32,
              packet.purpose == nil || packet.purpose == kind else {
            throw MacLinkError("无法确认对方 Mac 的身份。")
        }
        let senderKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer.agreement)
        var recipient = try HPKE.Recipient(privateKey: agreement, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                                           info: Self.info(kind, from: peer.id, to: keys.id, id: id),
                                           encapsulatedKey: packet.encapsulatedKey, authenticatedBy: senderKey)
        return try PropertyListDecoder().decode(type, from: recipient.open(packet.ciphertext))
    }

    private struct Announcement: Codable {
        let keys: MacPeerKeys
        let name: String
        let localHost: String?
        let date: Date
        let permissions: [String: Data]
        let tickets: [String: Data]?
        let routes: [String: Data]?
        let live: Bool?
    }
    private struct Signed: Codable { let body: Data; let signature: Data }

    func announce(name: String, at date: Date, grants: [(MacPeerKeys, [MacCloudShare])], localHost: String? = nil,
                  tickets: [(MacPeerKeys, MacRelayTicket)] = [],
                  routes: [(MacPeerKeys, MacRouteAdvertisement)] = []) throws -> Data {
        guard Set(grants.map(\.0.id)).count <= 64, Set(tickets.map(\.0.id)).count <= 64,
              Set(routes.map(\.0.id)).count <= 64 else { throw MacLinkError("互联设备数量超过限制。") }
        var permissions = [String: Data]()
        for (target, shares) in grants {
            permissions[target.id] = try seal(shares, kind: .shares, to: target, id: UUID())
        }
        var encrypted = [String: Data]()
        for (target, ticket) in tickets {
            encrypted[target.id] = try seal(ticket, kind: .relayTicket, to: target, id: UUID())
        }
        var encryptedRoutes = [String: Data]()
        for (target, route) in routes where route.isSupported {
            encryptedRoutes[target.id] = try seal(route, kind: .route, to: target, id: UUID())
        }
        let body = try PropertyListEncoder().encode(Announcement(keys: keys, name: name, localHost: localHost, date: date,
                                                                 permissions: permissions, tickets: encrypted,
                                                                 routes: encryptedRoutes, live: true))
        return try PropertyListEncoder().encode(Signed(body: body, signature: signing.signature(for: body)))
    }

    /// Authenticate an announcement and return its signer and publish time even
    /// when it is older than the peer discovery window. This supports safely
    /// removing only announcements whose signature and target ID are valid.
    func verifiedAnnouncement(_ data: Data, expectedID: String, now: Date) throws -> (keys: MacPeerKeys, date: Date) {
        let decoder = PropertyListDecoder()
        let signed = try decoder.decode(Signed.self, from: data)
        let announcement = try decoder.decode(Announcement.self, from: signed.body)
        let target = announcement.keys
        let signer = try Curve25519.Signing.PublicKey(rawRepresentation: target.signing)
        guard target.agreement.count == 32, target.id == expectedID, target.id != keys.id,
              signer.isValidSignature(signed.signature, for: signed.body),
              announcement.date <= now.addingTimeInterval(60),
              Self.validLabel(announcement.name) else { throw MacLinkError("设备信息无效或已过期。") }
        return (target, announcement.date)
    }

    /// True only after the complete signature, target identity and safe clock
    /// checks pass and the signed publish time is beyond the 30-day peer
    /// discovery window. No recipient-specific payload is decrypted.
    func isExpiredPeerAnnouncement(_ data: Data, expectedID: String, now: Date) -> Bool {
        guard let announcement = try? verifiedAnnouncement(data, expectedID: expectedID, now: now) else { return false }
        return announcement.date < now.addingTimeInterval(-30 * 86400)
    }

    func peer(_ data: Data, expectedID: String, now: Date) throws -> MacCloudPeer {
        let decoder = PropertyListDecoder()
        let signed = try decoder.decode(Signed.self, from: data)
        let announcement = try decoder.decode(Announcement.self, from: signed.body)
        let target = announcement.keys
        let signer = try Curve25519.Signing.PublicKey(rawRepresentation: target.signing)
        guard target.agreement.count == 32, target.id == expectedID, target.id != keys.id,
              signer.isValidSignature(signed.signature, for: signed.body),
              announcement.date <= now.addingTimeInterval(60),
              Self.validLabel(announcement.name) else {
            throw MacLinkError("设备信息无效。")
        }
        guard announcement.date >= now.addingTimeInterval(-30 * 86400) else {
            throw MacLinkError("设备信息已过期。", code: .expiredAnnouncement)
        }
        var shares: [MacCloudShare] = []
        if let value = announcement.permissions[keys.id] {
            let packet = try MacCloudPacket.decode(value)
            shares = try open([MacCloudShare].self, packet: packet, kind: .shares, from: target, id: packet.id)
            guard shares.count <= 64, Set(shares.map(\.id)).count == shares.count,
                  shares.allSatisfy({ Self.validLabel($0.name) }) else { throw MacLinkError("共享信息无效。") }
        }
        var ticket: MacRelayTicket?
        if let data = announcement.tickets?[keys.id], let packet = try? MacCloudPacket.decode(data) {
            ticket = try? open(MacRelayTicket.self, packet: packet, kind: .relayTicket, from: target, id: packet.id)
        }
        var route: MacRouteAdvertisement?
        if let data = announcement.routes?[keys.id], let packet = try? MacCloudPacket.decode(data),
           let value = try? open(MacRouteAdvertisement.self, packet: packet, kind: .route, from: target, id: packet.id),
           value.isSupported {
            route = value
        }
        let host = announcement.localHost.flatMap(MacLinkAddress.normalizedHost)
        return MacCloudPeer(keys: target, name: announcement.name, seen: announcement.date, shares: shares,
                            localHost: host?.hasSuffix(".local") == true ? host : nil, ticket: ticket,
                            supportsLive: announcement.live == true, route: route)
    }

    static func validLabel(_ text: String) -> Bool {
        (1...255).contains(text.utf8.count) && text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }
}
