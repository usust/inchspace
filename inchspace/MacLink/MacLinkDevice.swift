import Combine
import Foundation
import Network

nonisolated enum MacLinkAddress {
    /// Accept only a host. Both SSH and the system apps must interpret the same destination.
    static func normalizedHost(_ input: String) -> String? {
        var host = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...254).contains(host.utf8.count), host.utf8.allSatisfy({ (33...126).contains($0) }),
              !host.contains("%") else { return nil }
        if host.contains(":") {
            if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
            guard let ip = IPv6Address(host), !ip.isLoopback, !ip.isAny, !ip.isLinkLocal,
                  !ip.isMulticast, !ip.isIPv4Mapped else { return nil }
            return ip.debugDescription
        }
        if host.hasSuffix(".") { host.removeLast() }
        if let ip = IPv4Address(host) {
            // Network also accepts shortened and non-decimal forms of IPv4.
            let first = ip.rawValue[0]
            guard first != 127, (1..<224).contains(first), host == ip.rawValue.map(String.init).joined(separator: ".") else { return nil }
            return host
        }
        host = host.lowercased()
        guard host.utf8.count <= 253, host != "localhost", !host.hasSuffix(".localhost"),
              host.contains(where: \.isLetter) else { return nil }
        for label in host.split(separator: ".", omittingEmptySubsequences: false) {
            guard (1...63).contains(label.count), !label.hasPrefix("-"), !label.hasSuffix("-"),
                  label.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return nil }
        }
        return host
    }
}

nonisolated struct MacLinkDevice: Codable, Equatable, Identifiable {
    var id = UUID()
    var name = ""
    var host = ""
    var share = ""
    var publicSSHPort: Int? = nil
    // Decode the legacy binding so old shortcuts never become unverified manual connections.
    var tailnetNodeID: String? = nil
    var requiresMigration: Bool { tailnetNodeID != nil }

    func validated() throws -> Self {
        guard let address = MacLinkAddress.normalizedHost(host) else {
            throw MacLinkError("请填写另一台 Mac 的主机名或 IP 地址，不含协议、账户、端口和路径。")
        }
        if let publicSSHPort, !(1...65535).contains(publicSSHPort) {
            throw MacLinkError("请填写 1 到 65535 之间的 SSH 端口。")
        }
        if let tailnetNodeID {
            guard publicSSHPort == nil, (1...128).contains(tailnetNodeID.utf8.count),
                  tailnetNodeID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else {
                throw MacLinkError("旧版设备信息无效，请检查设备记录。")
            }
        }
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let prohibited = CharacterSet.controlCharacters.union(.newlines)
        guard label.count <= 64, label.rangeOfCharacter(from: prohibited) == nil else {
            throw MacLinkError("名称最多 64 个字符，不能包含换行或控制字符。")
        }
        guard share.utf8.count <= 255, share != ".", share != "..",
              share.trimmingCharacters(in: .whitespacesAndNewlines) == share,
              share.rangeOfCharacter(from: prohibited) == nil, !share.contains("/"), !share.contains("\\") else {
            throw MacLinkError("请只填一个共享文件夹名，去掉首尾空格和路径，或留空在访达中选择。")
        }
        return Self(id: id, name: label, host: address, share: publicSSHPort == nil ? share : "",
                    publicSSHPort: publicSSHPort, tailnetNodeID: tailnetNodeID)
    }

    var title: String { name.isEmpty ? (requiresMigration ? "旧版设备" : host) : name }

    var allowsSystemSharing: Bool { systemSharingHost != nil }

    /// Permit trusted LAN/VPN names without resolving them. For IP literals require a local or shared range.
    var systemSharingHost: String? {
        guard !requiresMigration, publicSSHPort == nil, let address = try? validated().host else { return nil }
        if let ip = IPv4Address(address) {
            let bytes = ip.rawValue
            switch (bytes[0], bytes[1]) {
            case (10, _), (172, 16...31), (192, 168), (169, 254), (100, 64...127): return address
            default: return nil
            }
        }
        if let ip = IPv6Address(address), !ip.isUniqueLocal { return nil }
        return address
    }

    /// Never infer that an account also works for an IP alias or a host behind a gateway.
    @MainActor func logins(in servers: [Server]) -> [Server] {
        guard !requiresMigration, let address = try? validated().host else { return [] }
        return servers.filter { server in
            server.jumpHostID == nil && (1...65535).contains(server.port) && Server.isValidMacLoginUser(server.user)
                && (publicSSHPort == nil || server.port == publicSSHPort)
                && server.host == server.host.trimmingCharacters(in: .whitespacesAndNewlines)
                && !server.host.hasPrefix("[") && MacLinkAddress.normalizedHost(server.host) == address
        }
    }

    @MainActor func logins(in manager: ServerManager) -> [Server] {
        logins(in: manager.servers).filter { server in
            guard let credential = manager.credential(for: server), credential.serverID == server.id else { return false }
            return credential.authentication != .sshKey || !credential.keyPath.isEmpty
        }
    }
}

nonisolated struct MacLinkError: LocalizedError {
    enum Kind { case general, driveUnavailable, accountChanged }
    enum Code: String, Codable, Hashable, Sendable {
        case general, peerOffline, localOnly, peerLocalOnly, forcedRelay, blockedByPeer, blockedLocally
        case relayUnavailable, syncIncomplete, cloudFallbackUnavailable, timeout
        case routeUnavailable, routeConflict, peerUnsupported, operationUnknown
        case operationNotExecuted, expiredAnnouncement
    }
    let message: String
    let kind: Kind
    let code: Code?
    init(_ message: String, kind: Kind = .general, code: Code? = nil) {
        self.message = message
        self.kind = kind
        self.code = code
    }
    var errorDescription: String? { message }
}

/// Device shortcuts are independent of login credentials and the lifetime of mounted volumes.
@MainActor
final class MacLinkStore: ObservableObject {
    @Published private(set) var devices: [MacLinkDevice] = []
    @Published private(set) var loadFailed = false
    let file: URL

    init(file: URL = URL.applicationSupportDirectory.appending(path: "vip.lylab.inchspace/mac-link.json")) {
        self.file = file
        reload()
    }

    func reload() {
        do {
            let saved = try JSONDecoder().decode([MacLinkDevice].self, from: Data(contentsOf: file))
            let validated = try saved.map { try $0.validated() }
            try checkUnique(validated)
            devices = validated
            loadFailed = false
        } catch CocoaError.fileReadNoSuchFile {
            devices = []
            loadFailed = false
        } catch {
            devices = []
            loadFailed = true
        }
    }

    func save(_ draft: MacLinkDevice) throws {
        let device = try draft.validated()
        var updated = devices
        if let index = updated.firstIndex(where: { $0.id == device.id }) { updated[index] = device }
        else { updated.append(device) }
        try checkUnique(updated)
        try persist(updated)
    }

    private func checkUnique(_ devices: [MacLinkDevice]) throws {
        var ids = Set<UUID>()
        var nodes = Set<String>()
        // Legacy shortcuts reserve their host until migrated. Public SSH identifies a specific forwarded port.
        var portsByHost = [String: Set<Int?>]()
        for device in devices {
            guard ids.insert(device.id).inserted else { throw CocoaError(.fileReadCorruptFile) }
            if let node = device.tailnetNodeID, !nodes.insert(node).inserted {
                throw MacLinkError("此旧版设备已保存，请在设备列表中编辑原记录。")
            }
            guard portsByHost[device.host, default: []].insert(device.publicSSHPort).inserted else {
                if let port = device.publicSSHPort {
                    throw MacLinkError("此地址的 SSH 端口 \(port) 已保存，请在设备列表中编辑原记录。")
                }
                throw MacLinkError("此地址已保存，请在设备列表中编辑原记录。")
            }
        }
    }

    func remove(_ device: MacLinkDevice) throws {
        try persist(devices.filter { $0 != device })
    }

    private func persist(_ updated: [MacLinkDevice]) throws {
        guard !loadFailed else { throw MacLinkError("设备列表读取失败，请先修复原文件。") }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PrivateFile.writeAtomically(JSONEncoder().encode(updated), to: file)
        devices = updated
    }
}
