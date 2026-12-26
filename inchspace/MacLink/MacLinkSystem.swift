import AppKit
import SystemConfiguration

/// A successful handoff means that macOS accepted the request. The system app handles
/// authentication, permission prompts and the lifetime of the connection.
nonisolated enum MacLinkRequest: Equatable {
    case files(MacLinkDevice)
    case screen(MacLinkDevice)
    case settings

    var applicationID: String {
        switch self {
        case .files: "com.apple.finder"
        case .screen: "com.apple.ScreenSharing"
        case .settings: "com.apple.systempreferences"
        }
    }

    var url: URL? {
        var components = URLComponents()
        let device: MacLinkDevice
        switch self {
        case .files(let target):
            device = target
            components.scheme = "smb"
            if !device.share.isEmpty { components.path = "/" + device.share }
        case .screen(let target):
            device = target
            components.scheme = "vnc"
        case .settings:
            return URL(string: "x-apple.systempreferences:com.apple.Sharing-Settings.extension")
        }
        guard let address = device.systemSharingHost else { return nil }
        components.host = address.contains(":") ? "[\(address)]" : address
        return components.url
    }

    var handoff: String {
        switch self {
        case .files: "已请求访达打开共享，请在访达中完成连接。"
        case .screen: "已请求屏幕共享，请在系统应用中完成连接。"
        case .settings: "请在「系统设置 → 通用 → 共享」中选择服务和允许的用户。"
        }
    }

    var failure: String {
        switch self {
        case .files(let device) where !device.allowsSystemSharing,
             .screen(let device) where !device.allowsSystemSharing:
            "访达和屏幕共享仅适用于可信的内网地址。公网 SSH 请使用「远程文件」。"
        case .files: "无法打开共享。请核对地址，或在访达按 ⌘K 连接服务器。"
        case .screen: "无法启动屏幕共享。请在「应用程序 → 实用工具 → 屏幕共享」中连接。"
        case .settings: "请手动打开「系统设置 → 通用 → 共享」。"
        }
    }

    @MainActor
    func open() async throws {
        guard let url, let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: applicationID) else {
            throw MacLinkError(failure)
        }
        _ = try await NSWorkspace.shared.open([url], withApplicationAt: app, configuration: .init())
    }
}

nonisolated enum MacLinkLocal {
    static var host: String? {
        guard let label = SCDynamicStoreCopyLocalHostName(nil) as String? else { return nil }
        return MacLinkAddress.normalizedHost(label + ".local")
    }

    static func addresses(host: String?, path: NetworkHealthPath?) -> [String] {
        var result = [String]()
        for value in [host].compactMap({ $0 }) + (path?.ipv4 ?? []) + (path?.ipv6 ?? []) {
            if let normalized = MacLinkAddress.normalizedHost(value), !result.contains(normalized) {
                result.append(normalized)
            }
        }
        return result
    }

    /// Match the fingerprint shown by the SFTP trust sheet. Only ask ssh-keygen about
    /// the public host keys, never the account's identity files or private keys.
    static func fingerprints() async -> [String] {
        var result = [String]()
        for key in ["ed25519", "ecdsa", "rsa"] {
            guard !Task.isCancelled else { break }
            let path = "/etc/ssh/ssh_host_\(key)_key.pub"
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)), !data.isEmpty,
                  let reply = try? await OpenSSHProcess.run(executable: "/usr/bin/ssh-keygen", arguments: ["-lf", "-", "-E", "sha256"],
                                                             input: data, timeout: .seconds(3), outputLimit: 4096),
                  reply.status == 0, let value = reply.output.split(separator: " ").dropFirst().first,
                  value.hasPrefix("SHA256:") else { continue }
            let algorithm = SFTPConnection.algorithmLabel(for: String(decoding: data, as: UTF8.self))
            result.append("\(algorithm)  \(value)")
        }
        return result
    }
}
