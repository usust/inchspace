import Foundation
import Network

nonisolated struct NetworkHealthPath: Equatable, Sendable {
    var connected = false
    var interface = "未知"
    var ipv4: [String] = []
    var ipv6: [String] = []
    var gateway: String?
    var dns: [String] = []
    var device = ""
}

nonisolated enum NetworkGroup: String, Codable, Sendable, CaseIterable, Identifiable {
    case lan, internet, external
    var id: Self { self }
    var title: String {
        switch self {
        case .lan: "内网"
        case .internet: "公网"
        case .external: "外网"
        }
    }
}

nonisolated enum NetworkMethod: String, Codable, Sendable, CaseIterable, Identifiable {
    case gateway, ping, https
    var id: Self { self }
    var title: String {
        switch self {
        case .gateway: "默认网关"
        case .ping: "内网 Ping"
        case .https: "HTTPS"
        }
    }
    var metric: String { self == .https ? "HTTPS 响应耗时" : "Ping 往返时间" }
}

nonisolated struct NetworkTarget: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var group: NetworkGroup
    var name = ""
    var method: NetworkMethod = .https
    var address = ""
    var timeout = 5
    var threshold = 500
    var enabled = true
    var alerts = true

    var destination: String { method == .gateway ? "当前网络的默认网关" : address }

    func hasSameMeasurement(as other: NetworkTarget) -> Bool {
        id == other.id && group == other.group && method == other.method && endpointKey == other.endpointKey &&
            threshold == other.threshold && timeout == other.timeout
    }

    static func defaultThreshold(for group: NetworkGroup, method: NetworkMethod) -> Int {
        method == .https ? (group == .external ? 1000 : 500) : 50
    }

    // Only store a service endpoint. Never persist URL credentials, query tokens or fragments.
    static func httpsURL(_ value: String) -> URL? {
        guard value.utf8.count <= 2048, !value.contains("\\"),
              let parts = URLComponents(string: value, encodingInvalidCharacters: false),
              parts.scheme?.lowercased() == "https", let host = parts.encodedHost, !host.isEmpty,
              !host.contains("%"), parts.rangeOfUser == nil, parts.rangeOfPassword == nil,
              parts.rangeOfQuery == nil, parts.rangeOfFragment == nil, (1...65535).contains(parts.port ?? 443) else { return nil }
        // URLComponents returns a nil port for both a missing port and a malformed one.
        if parts.port == nil, value.dropFirst("https://".count).prefix(while: { $0 != "/" }) != host { return nil }
        if host.hasPrefix("["), IPv6Address(String(host.dropFirst().dropLast())) == nil { return nil }
        return parts.url
    }

    /// Scheme, host case, default port and an omitted root slash do not distinguish endpoints.
    /// Keep the encoded path intact because paths may be case sensitive.
    var endpointKey: String {
        switch method {
        case .gateway: return "gateway"
        case .ping: return "ping:" + (IPv6Address(address)?.rawValue.base64EncodedString() ?? address)
        case .https:
            guard let parts = URLComponents(string: address), let host = parts.encodedHost else { return address }
            let path = parts.percentEncodedPath
            let canonicalHost = host.hasPrefix("[") ? IPv6Address(String(host.dropFirst().dropLast())) : nil
            let key = canonicalHost.map { "[\($0.rawValue.base64EncodedString())]" } ?? host.lowercased()
            return "https://\(key):\(parts.port ?? 443)\(path.isEmpty ? "/" : path)"
        }
    }

    static func validName(_ text: String) -> Bool {
        (1...32).contains(text.count) && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            text.rangeOfCharacter(from: .controlCharacters) == nil
    }

    var validationError: String? {
        guard Self.validName(name) else { return "请输入 1 至 32 个字符的目标名称。" }
        guard (1...30).contains(timeout), (1...30000).contains(threshold) else { return "请检查超时秒数和延迟阈值。" }
        guard method == .https || group == .lan else { return "公网和外网目标需使用 HTTPS。" }
        switch method {
        case .gateway: return address.isEmpty ? nil : "默认网关由系统提供，请清空地址。"
        case .ping: return NetworkHealthProbe.validLocalAddress(address) ? nil : "请输入单个内网 IP，不含端口或接口名。"
        case .https: return Self.httpsURL(address) == nil ? "请输入完整的 HTTPS 地址，去掉账号、密码、查询参数和片段。" : nil
        }
    }
}

nonisolated struct NetworkGroupSettings: Codable, Equatable, Sendable {
    var name: String
    var enabled = true
}

nonisolated struct NetworkHealthSettings: Codable, Equatable, Sendable {
    var targets: [NetworkTarget] = [
        .init(group: .lan, name: "默认网关", method: .gateway, threshold: 50),
        .init(group: .internet, name: "小米网络检测", address: "https://connect.rom.miui.com/generate_204"),
        .init(group: .internet, name: "华为网络检测", address: "https://connectivitycheck.platform.hicloud.com/generate_204"),
        .init(group: .external, name: "Cloudflare", address: "https://cp.cloudflare.com/generate_204", threshold: 1000),
        .init(group: .external, name: "Google", address: "https://connectivitycheck.gstatic.com/generate_204", threshold: 1000)
    ]
    var interval = 30
    var groups = Dictionary(uniqueKeysWithValues: NetworkGroup.allCases.map { ($0, NetworkGroupSettings(name: $0.title)) })
    static var initial: Self { .init() }
    func name(for group: NetworkGroup) -> String { groups[group]?.name ?? group.title }
    func isEnabled(_ group: NetworkGroup) -> Bool { groups[group]?.enabled == true }
    var enabledTargets: [NetworkTarget] { targets.filter { $0.enabled && isEnabled($0.group) } }

    var validationError: String? {
        guard (10...3600).contains(interval) else { return "检测间隔应为 10 至 3600 秒。" }
        guard groups.count == NetworkGroup.allCases.count, groups.values.allSatisfy({ NetworkTarget.validName($0.name) }) else {
            return "每个分组都需要 1 至 32 个字符的名称。"
        }
        guard targets.count <= 24 else { return "最多可设置 24 个检测目标。" }
        guard Set(targets.map(\.id)).count == targets.count else { return "存在重复的目标标识。" }
        for target in targets {
            if let error = target.validationError { return error }
        }
        let addresses = enabledTargets.map(\.endpointKey)
        guard Set(addresses).count == addresses.count else { return "相同的地址或默认网关只能启用一次。" }
        return nil
    }
}

nonisolated enum NetworkFailure: Equatable, Sendable {
    case timeout, dns, tls, redirect, http(Int), permission, unavailable, noGateway, gatewaySilent, connection

    var isInconclusive: Bool {
        switch self {
        case .permission, .unavailable, .noGateway, .gatewaySilent: true
        default: false
        }
    }
    var title: String {
        switch self {
        case .timeout: "请求超时"
        case .dns: "域名解析失败"
        case .tls: "证书或安全连接异常"
        case .redirect: "服务返回重定向"
        case .http(429): "服务限流（HTTP 429）"
        case .http(let code): "服务返回 HTTP \(code)"
        case .permission: "网络访问权限受限"
        case .unavailable: "暂时无法检测"
        case .noGateway: "无法确定内网网关"
        case .gatewaySilent: "网关未响应，内网状态待确认"
        case .connection: "连接失败"
        }
    }
}

nonisolated struct NetworkMeasurement: Equatable, Sendable {
    var milliseconds: Double?
    var failure: NetworkFailure?
    var retryAfter: TimeInterval?
}

nonisolated struct NetworkSample: Identifiable, Equatable, Sendable {
    let id = UUID()
    let date: Date
    var milliseconds: Double?
    var failure: NetworkFailure?
    var success: Bool { milliseconds != nil && failure == nil }
    var isInconclusive: Bool { failure?.isInconclusive == true }
}

nonisolated enum NetworkHealthStatus: Equatable, Sendable {
    case unconfigured, unknown, paused, checking, normal, slow, partial, failed, recovering
    var title: String {
        switch self {
        case .unconfigured: "未配置"
        case .unknown: "待确认"
        case .paused: "已暂停"
        case .checking: "检测中"
        case .normal: "正常"
        case .slow: "延迟较高"
        case .partial: "部分异常"
        case .failed: "访问异常"
        case .recovering: "正在复核"
        }
    }
}

nonisolated struct NetworkHealthEvent: Identifiable, Equatable, Sendable {
    let id = UUID()
    let targetID: UUID?
    let start: Date
    var end: Date?
    let group: NetworkGroup?
    var title: String
    var detail: String
    var resolved = false
    func duration(at date: Date) -> TimeInterval { max(0, (end ?? date).timeIntervalSince(start)) }
}

nonisolated struct NetworkHealthNotice: Identifiable, Equatable, Sendable {
    let id: UUID
    let targetID: UUID?
    let group: NetworkGroup?
    let title: String
    let detail: String
    let offline: Bool
    let slow: Bool
}
