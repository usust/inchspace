import Foundation
import Network

nonisolated enum BitwardenError: LocalizedError, Equatable {
    case notInstalled, invalidInput, invalidServer, command, timeout, tooLarge, locked, invalidResponse, changed, restricted, noPassword
    case login, unlock, authentication, copy, keychain

    var errorDescription: String? {
        switch self {
        case .notInstalled: "未找到 Bitwarden CLI。"
        case .invalidInput: "请检查输入长度和内容，不能包含换行或控制字符。"
        case .invalidServer: "请输入完整的 HTTPS 服务器地址，不含账号、密码、查询参数或片段。"
        case .command: "Bitwarden CLI 未能完成操作。请检查安装和登录状态后重试。"
        case .timeout: "Bitwarden 响应超时，请重试。"
        case .tooLarge: "返回的数据过多，请缩小搜索范围。"
        case .locked: "密码库会话已失效，请重新解锁。"
        case .invalidResponse: "无法识别 Bitwarden 的返回内容，请检查 CLI 版本。"
        case .changed: "登录项已发生变化，请重新搜索后选择。"
        case .restricted: "此项需要重新输入主密码或限制了密码查看，请在 Bitwarden 客户端中操作。"
        case .noPassword: "此登录项没有密码或当前账号无权查看。请在 Bitwarden 客户端中核对。"
        case .login: "未完成登录，请检查服务器、账号和验证方式后重试。"
        case .unlock: "未能解锁，请检查主密码。如果登录已失效，请重新登录。"
        case .authentication: "未完成 Mac 身份验证，没有显示或复制密码。"
        case .copy: "未能写入剪贴板，请重试。"
        case .keychain: "无法访问本机钥匙串。可手动解锁，稍后再开启自动解锁。"
        }
    }
}

nonisolated struct BitwardenAccount: Equatable, Codable, Sendable {
    let email: String
    let server: String
    var userID: String? = nil
}

/// The local workspace and chat card retain only this summary, never a raw CLI item.
nonisolated struct BitwardenLogin: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let username: String
    let host: String?
    let revision: String?
    let restricted: Bool
    let website: URL?

    init(id: UUID, name: String, username: String, host: String?, revision: String?, restricted: Bool, website: URL? = nil) {
        self.id = id
        self.name = name
        self.username = username
        self.host = host
        self.revision = revision
        self.restricted = restricted
        self.website = website
    }
}

/// Only the local UI can access the vault. Model tools never receive this capability or its results.
@MainActor
protocol BitwardenVault {
    func account() async throws -> BitwardenAccount?
    func prepareLogin(server: String) async throws -> BitwardenLoginConfiguration
    func unlock(_ masterPassword: String) async throws
    func sync() async throws
    func search(_ query: String) async throws -> [BitwardenLogin]
    func password(for item: BitwardenLogin) async throws -> String
    func lock()
    func logout() async throws
}

@MainActor protocol BitwardenRestorableVault: BitwardenVault {
    var hasRememberedSession: Bool { get }
    func restoreSession(for account: BitwardenAccount) async throws -> Bool
    func rememberSession(_ enabled: Bool, for account: BitwardenAccount) async throws
    func endApplicationSession()
}

@MainActor
final class BitwardenCLI: BitwardenRestorableVault {
    static let shared = BitwardenCLI(memory: BitwardenSessionMemory())
    private let configuration: () throws -> BitwardenLoginConfiguration
    private let memory: BitwardenSessionMemory?
    private var identity: BitwardenAccount?
    private var client: BitwardenProcess?
    private var session: String?
    private var pendingLock: Task<Void, Never>?
    private var generation = 0

    init(memory: BitwardenSessionMemory? = nil,
         configuration: @escaping () throws -> BitwardenLoginConfiguration = BitwardenLoginConfiguration.installed) {
        self.memory = memory
        self.configuration = configuration
    }

    private struct Status: Decodable {
        let status: String
        let userEmail: String?
        let serverUrl: String?
        let userId: String?

        var account: BitwardenAccount? {
            guard let email = userEmail, !email.isEmpty else { return nil }
            return BitwardenAccount(email: email, server: serverUrl ?? "https://bitwarden.com", userID: userId)
        }
    }

    func account() async throws -> BitwardenAccount? {
        await pendingLock?.value
        try Task.checkCancellation()
        let version = generation
        let process = BitwardenProcess(configuration: try configuration())
        let data = try await process.run(["status"])
        guard let status = try? JSONDecoder().decode(Status.self, from: data) else { throw BitwardenError.invalidResponse }
        try Task.checkCancellation()
        guard version == generation else { throw CancellationError() }
        client = process
        // An account check on its own never authorizes a read.
        session = nil
        identity = nil
        switch status.status {
        case "unauthenticated":
            memory?.forget()
            return nil
        case "locked", "unlocked":
            guard let account = status.account else { throw BitwardenError.invalidResponse }
            identity = account
            return account
        default: throw BitwardenError.invalidResponse
        }
    }

    private static func validSession(_ key: String) -> Bool {
        guard key.utf8.count <= 256, let bytes = Data(base64Encoded: key) else { return false }
        return [32, 64].contains(bytes.count)
    }

    var hasRememberedSession: Bool { memory?.enabled == true }

    func restoreSession(for account: BitwardenAccount) async throws -> Bool {
        guard let client, let memory, identity == account, session == nil else { return false }
        let version = generation
        guard let key = try await memory.load(for: account) else { return false }
        guard version == generation, identity == account else { throw CancellationError() }
        guard Self.validSession(key) else { memory.forget(); return false }
        // Verify the saved, app-issued grant with the official CLI before exposing a ready UI.
        let data = try await client.run(["status"], session: key)
        try Task.checkCancellation()
        guard version == generation, memory.enabled, identity == account else { throw CancellationError() }
        guard let status = try? JSONDecoder().decode(Status.self, from: data),
              status.status == "unlocked", status.account == account else {
            memory.forget()
            return false
        }
        session = key
        return true
    }

    func rememberSession(_ enabled: Bool, for account: BitwardenAccount) async throws {
        guard let memory else { throw BitwardenError.keychain }
        if !enabled { try await memory.forget()?.value; return }
        guard let session, identity == account else { throw BitwardenError.locked }
        let version = generation
        try await memory.remember(session, for: account)
        guard version == generation, self.session == session else {
            memory.forget()
            throw CancellationError()
        }
    }

    func prepareLogin(server: String) async throws -> BitwardenLoginConfiguration {
        guard let client else { throw BitwardenError.notInstalled }
        guard let components = URLComponents(string: server), components.scheme == "https",
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              let host = components.host, !host.isEmpty, components.url != nil,
              !server.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) })
        else { throw BitwardenError.invalidServer }
        _ = try await client.run(["config", "server", server, "--quiet"])
        return client.configuration
    }

    func unlock(_ masterPassword: String) async throws {
        await pendingLock?.value
        try Task.checkCancellation()
        guard let client else { throw BitwardenError.notInstalled }
        let version = generation
        do {
            let raw = try await client.run(["unlock", "--raw", "--passwordfile", "/dev/stdin"], input: masterPassword)
            let key = String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.validSession(key) else { throw BitwardenError.invalidResponse }
            try Task.checkCancellation()
            guard version == generation else { throw CancellationError() }
            session = key
        } catch BitwardenError.command { throw BitwardenError.unlock }
    }

    private func read(_ arguments: [String]) async throws -> Data {
        guard let client, let session else { throw BitwardenError.locked }
        let version = generation
        do {
            let data = try await client.run(arguments, session: session)
            try Task.checkCancellation()
            guard generation == version else { throw CancellationError() }
            return data
        } catch BitwardenError.command {
            try Task.checkCancellation()
            guard generation == version else { throw CancellationError() }
            let status = try await client.run(["status"], session: session)
            try Task.checkCancellation()
            guard generation == version else { throw CancellationError() }
            guard (try? JSONDecoder().decode(Status.self, from: status))?.status == "unlocked" else {
                lock()
                throw BitwardenError.locked
            }
            throw BitwardenError.command
        }
    }

    func sync() async throws { _ = try await read(["sync", "--quiet"]) }

    func search(_ query: String) async throws -> [BitwardenLogin] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, term.utf8.count <= 512, term.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw BitwardenError.invalidInput
        }
        let version = generation
        let data = try await read(["list", "items", "--search=\(term)"])
        let items = try await BitwardenItems.matches(in: data)
        try Task.checkCancellation()
        guard generation == version else { throw CancellationError() }
        return items
    }

    func password(for item: BitwardenLogin) async throws -> String {
        guard !item.restricted else { throw BitwardenError.restricted }
        let data = try await read(["get", "item", item.id.uuidString.lowercased()])
        return try BitwardenItems.password(in: data, matching: item)
    }

    func lock() {
        generation &+= 1
        let shouldLock = session != nil || hasRememberedSession
        memory?.forget()
        guard let client, shouldLock else { return }
        session = nil
        // Drop local access synchronously. Don't let a delayed CLI lock revoke the next unlock.
        pendingLock = Task { _ = try? await client.run(["lock", "--quiet"]) }
    }

    func endApplicationSession() {
        guard hasRememberedSession else { lock(); return }
        generation &+= 1
        session = nil
        identity = nil
        client = nil
    }

    func logout() async throws {
        lock()
        await pendingLock?.value
        guard let client else { throw BitwardenError.notInstalled }
        _ = try await client.run(["logout", "--quiet"])
    }
}

nonisolated enum BitwardenItems {
    private struct Item: Decodable {
        struct Login: Decodable {
            struct URI: Decodable { let uri: String? }
            let username: String?
            let uris: [URI]?
        }
        let type: Int
        let id: UUID
        let name: String?
        let login: Login?
        let reprompt: Int?
        let viewPassword: Bool?
        let revisionDate: String?
        let deletedDate: String?
        let archivedDate: String?

        var summary: BitwardenLogin? {
            guard type == 1, let login, deletedDate == nil, archivedDate == nil else { return nil }
            let site = login.uris?.lazy.compactMap { $0.uri.flatMap { URLComponents(string: $0) } }
                .first { $0.host != nil }
            // Official bw omits viewPassword even for normal logins. It redacts a denied
            // password to null, which the detail decoder below also refuses to return.
            return BitwardenLogin(id: id, name: name ?? "", username: login.username ?? "", host: site?.host,
                                  revision: revisionDate, restricted: reprompt != 0 || viewPassword == false,
                                  website: site.flatMap(BitwardenItems.websiteOrigin))
        }
    }

    /// Link only to the displayed vault host. Saved paths, queries and fragments may contain private data.
    private static func websiteOrigin(_ site: URLComponents) -> URL? {
        guard site.scheme?.lowercased() == "https", site.user == nil, site.password == nil,
              let host = site.encodedHost, !host.isEmpty, host.utf8.count <= 253, !host.contains("%"),
              site.rangeOfPort == nil || (1...65535).contains(site.port ?? 0) else { return nil }
        if host.hasPrefix("["), host.hasSuffix("]") {
            guard IPv6Address(String(host.dropFirst().dropLast())) != nil else { return nil }
        } else {
            guard host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                (1...63).contains(label.count) && label.first != "-" && label.last != "-" &&
                    label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
            }) else { return nil }
        }
        var origin = site
        origin.path = ""
        origin.query = nil
        origin.fragment = nil
        return origin.url
    }

    @concurrent static func matches(in data: Data) async throws -> [BitwardenLogin] {
        guard let items = try? JSONDecoder().decode([Item].self, from: data) else { throw BitwardenError.invalidResponse }
        let matches = items.compactMap(\.summary)
        guard Set(matches.map(\.id)).count == matches.count else { throw BitwardenError.invalidResponse }
        return matches.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func password(in data: Data, matching selection: BitwardenLogin) throws -> String {
        struct Detail: Decodable {
            struct Login: Decodable { let password: String? }
            let login: Login
        }
        guard let item = try? JSONDecoder().decode(Item.self, from: data), let current = item.summary else {
            throw BitwardenError.changed
        }
        guard !current.restricted else { throw BitwardenError.restricted }
        guard current == selection else { throw BitwardenError.changed }
        guard let detail = try? JSONDecoder().decode(Detail.self, from: data),
              let password = detail.login.password, !password.isEmpty else { throw BitwardenError.noPassword }
        return password
    }
}
