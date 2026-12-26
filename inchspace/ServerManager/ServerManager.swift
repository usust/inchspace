import AppKit
import Combine
import Foundation
import SwiftUI

@MainActor
final class ServerManager: ObservableObject {
    typealias ProbeCommand = @MainActor (String, [String], [String: String]?) async throws -> ProcessResult

    // Each saved connection keeps its own checks and terminal callbacks until its configuration changes.
    private final class ConnectionState {
        var pendingCheck: UUID?
        var wasOnline = false
    }

    var terminalConnectionHandler: ((Server) -> Void)?
    @Published private(set) var servers: [Server] = []
    @Published private(set) var groups: [ServerGroup] = []
    @Published private(set) var tags: [ServerTag] = []
    @Published private(set) var credentials: [SSHCredential] = []
    @Published private(set) var history: [ConnectionHistory] = []
    @Published private(set) var favoriteServerIDs: Set<UUID> = []
    @Published private(set) var detectedSystems: [UUID: ServerSystemIdentity] = [:]
    @Published private(set) var statuses: [UUID: ServerStatus] = [:]
    @Published var requestedServerReview: UUID?
    private var connections: [UUID: ConnectionState] = [:]
    private let runProbe: ProbeCommand
    @Published var presentedError: ServerPresentedError?
    @Published var periodicChecksEnabled: Bool {
        didSet {
            UserDefaults.standard.set(periodicChecksEnabled, forKey: Self.periodicChecksKey)
            configurePeriodicChecks()
        }
    }

    private static let periodicChecksKey = "serverManager.periodicChecksEnabled"
    private let persistence: ServerPersistence
    private let credentialStore: SSHCredentialStore
    private(set) var loadFailed = false
    private var periodicTask: Task<Void, Never>?
    @Published private(set) var didBootstrap = false

    init(persistence: ServerPersistence = ServerPersistence(), credentialStore: SSHCredentialStore? = nil,
         runProbe: @escaping ProbeCommand = { executable, arguments, environment in
             try await OpenSSHProcess.run(executable: executable, arguments: arguments, input: Data(),
                                          environment: environment ?? AppEnvironmentStore.shared.environment(),
                                          timeout: .seconds(15), outputLimit: 256 * 1024)
         }) {
        self.persistence = persistence
        self.credentialStore = credentialStore ?? SSHCredentialStore()
        self.runProbe = runProbe
        periodicChecksEnabled = UserDefaults.standard.bool(forKey: Self.periodicChecksKey)
        do {
            let library = try persistence.loadOrMigrate()
            servers = library.servers
            groups = library.groups.sorted { $0.order < $1.order }
            tags = library.tags
            credentials = library.credentials
            history = library.history
            favoriteServerIDs = Set(library.favoriteServerIDs)
            detectedSystems = library.detectedSystems
        } catch {
            loadFailed = true
            presentedError = ServerPresentedError(error)
        }
    }

    deinit { periodicTask?.cancel() }

    func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true
        configurePeriodicChecks()
        // The initial results are shared with the overview even if the server page disappears.
        await Task { await refreshAllStatus(automatic: true) }.value
    }

    func credential(for server: Server) -> SSHCredential? {
        credentials.first { $0.id == server.credentialID }
    }

    func group(for server: Server) -> ServerGroup? {
        groups.first { $0.id == server.groupID }
    }

    func tags(for server: Server) -> [ServerTag] {
        server.tagIDs.compactMap { id in tags.first { $0.id == id } }
    }

    func lastConnection(for server: Server) -> Date? {
        history.filter { $0.serverID == server.id && $0.result == .opened }
            .max(by: { $0.connectedAt < $1.connectedAt })?.connectedAt
    }

    func add(_ server: Server, credential: SSHCredential, password: String?) {
        do { try saveServer(server, credential: credential, password: password, adding: true) }
        catch { presentedError = ServerPresentedError(error) }
    }

    func update(_ server: Server, credential: SSHCredential, password: String?) {
        do { try saveServer(server, credential: credential, password: password, adding: false) }
        catch { presentedError = ServerPresentedError(error) }
    }

    @discardableResult
    func saveServer(_ draft: Server, credential: SSHCredential, password: String?, adding: Bool,
                    tagNames: [String]? = nil) throws -> Server {
        var updated = library
        var server = draft
        if let tagNames {
            server.tagIDs = []
            for rawName in tagNames {
                let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let existing = updated.tags.first { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
                let tag = existing ?? ServerTag(name: name)
                if existing == nil { updated.tags.append(tag) }
                if !server.tagIDs.contains(tag.id) { server.tagIDs.append(tag.id) }
            }
        }
        var connectionChanged = false
        if adding {
            updated.servers.append(server)
            updated.credentials.append(credential)
        } else {
            guard let index = updated.servers.firstIndex(where: { $0.id == server.id }) else {
                throw ServerPresentedError("这台服务器已移除，无法保存更改。")
            }
            let previous = updated.servers[index]
            connectionChanged = previous.savedConnection(in: [server]) == nil || self.credential(for: previous) != credential
                || (credential.authentication == .password && password != nil)
            updated.servers[index] = server
            if let index = updated.credentials.firstIndex(where: { $0.id == credential.id }) {
                updated.credentials[index] = credential
            } else {
                updated.credentials.append(credential)
            }
        }
        if credential.authentication == .password, let password {
            try save(updated, changingPasswordFor: server.id, to: password)
        } else {
            try save(updated)
        }
        if connectionChanged { invalidateConnection(server.id) }
        tags = updated.tags
        credentials = updated.credentials
        servers = updated.servers
        return server
    }

    private func persistDuplicate(of source: Server) throws {
        var copy = source
        copy.id = UUID()
        copy.name += " 副本"
        copy.createdAt = Date()
        copy.updatedAt = copy.createdAt
        var credential = self.credential(for: source) ?? SSHCredential(serverID: source.id, authentication: .agent)
        credential.id = UUID()
        credential.serverID = copy.id
        copy.credentialID = credential.id
        do {
            let password = credential.authentication == .password ? try credentialStore.storedPassword(source.id) : nil
            try saveServer(copy, credential: credential, password: password, adding: true)
        } catch {
            throw ServerPresentedError("\(source.name) · \(error.localizedDescription)")
        }
    }

    var configurationFileURL: URL { persistence.fileURL }

    enum AssetAction {
        case duplicate, delete, favorite(Bool), move(UUID?), check
    }

    func apply(_ action: AssetAction, to server: Server) async throws {
        if case .check = action {
            await refreshStatus(for: server)
            if let result = statuses[server.id]?.availability, result == .error || result == .connectionFailed {
                throw ServerPresentedError("\(server.name) · \(result.title)")
            }
        } else {
            try editAsset(action, server: server)
        }
    }

    private func editAsset(_ action: AssetAction, server: Server) throws {
        guard let index = servers.firstIndex(where: { $0.id == server.id }) else { throw AppBatchSkip("\(server.name) · 服务器已移除") }
        var updated = library
        switch action {
        case .duplicate: return try persistDuplicate(of: servers[index])
        case .delete:
            updated.servers.remove(at: index)
            updated.credentials.removeAll { $0.serverID == server.id }
            updated.history.removeAll { $0.serverID == server.id }
            updated.favoriteServerIDs.removeAll { $0 == server.id }
            updated.detectedSystems[server.id] = nil
        case .favorite(let enabled):
            guard isFavorite(server) != enabled else { return }
            updated.favoriteServerIDs.removeAll { $0 == server.id }
            if enabled { updated.favoriteServerIDs.append(server.id) }
        case .move(let groupID):
            guard groupID == nil || groups.contains(where: { $0.id == groupID }) else { throw ServerPresentedError("目标分组已移除") }
            updated.servers[index].groupID = groupID
            updated.servers[index].updatedAt = Date()
        case .check: return
        }
        do {
            if case .delete = action { try save(updated, changingPasswordFor: server.id, to: nil) }
            else { try save(updated) }
        }
        catch { throw ServerPresentedError("\(server.name) · \(error.localizedDescription)") }
        servers = updated.servers
        favoriteServerIDs = Set(updated.favoriteServerIDs)
        if case .delete = action {
            credentials = updated.credentials
            history = updated.history
            detectedSystems = updated.detectedSystems
            invalidateConnection(server.id)
        }
    }

    private func applySingle(_ action: AssetAction, server: Server) {
        do { try editAsset(action, server: server) }
        catch { presentedError = ServerPresentedError(error) }
    }

    func duplicate(_ server: Server) { applySingle(.duplicate, server: server) }
    func delete(_ server: Server) { applySingle(.delete, server: server) }
    func isFavorite(_ server: Server) -> Bool { favoriteServerIDs.contains(server.id) }
    func toggleFavorite(_ server: Server) { applySingle(.favorite(!isFavorite(server)), server: server) }
    func setFavorite(_ enabled: Bool, for server: Server) throws { try editAsset(.favorite(enabled), server: server) }
    func move(_ server: Server, to groupID: UUID?) { applySingle(.move(groupID), server: server) }

    /// Persist one name change, new root group or empty-group removal before
    /// publishing. Never remove child groups or silently ungroup their servers.
    func saveGroupMetadata(_ id: UUID, name: String?, creating: Bool = false) throws {
        var updated = library
        if let name {
            guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !groups.contains(where: { $0.id != id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame })
            else { throw ServerPresentedError("请填写未使用的分组名。") }
            if creating, !groups.contains(where: { $0.id == id }) {
                updated.groups.append(.init(id: id, name: name, order: groups.count))
            } else if !creating, let index = groups.firstIndex(where: { $0.id == id }) {
                updated.groups[index].name = name
            } else { throw ServerPresentedError("服务器分组已变化。") }
        } else {
            guard !creating, groups.contains(where: { $0.id == id }), !groups.contains(where: { $0.parentID == id }),
                  !servers.contains(where: { $0.groupID == id }) else { throw ServerPresentedError("只能移除空分组。") }
            updated.groups.removeAll { $0.id == id }
            for index in updated.groups.indices { updated.groups[index].order = index }
        }
        try save(updated)
        groups = updated.groups
    }

    @discardableResult
    func createGroup(named rawName: String, parentID: UUID? = nil) -> ServerGroup? {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let group = ServerGroup(name: name, parentID: parentID, order: groups.count)
        groups.append(group)
        persist()
        return group
    }

    func renameGroup(_ group: ServerGroup, to rawName: String) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = groups.firstIndex(where: { $0.id == group.id }) else { return }
        groups[index].name = name
        persist()
    }

    func deleteGroup(_ group: ServerGroup) {
        let descendants = descendantGroupIDs(of: group.id).union([group.id])
        groups.removeAll { descendants.contains($0.id) }
        for index in servers.indices where servers[index].groupID.map(descendants.contains) == true {
            servers[index].groupID = nil
        }
        persist()
    }

    func moveGroups(fromOffsets: IndexSet, toOffset: Int) {
        groups.move(fromOffsets: fromOffsets, toOffset: toOffset)
        for index in groups.indices { groups[index].order = index }
        persist()
    }

    func moveGroup(_ movingID: UUID, before targetID: UUID) {
        guard movingID != targetID,
              let source = groups.firstIndex(where: { $0.id == movingID }),
              let destination = groups.firstIndex(where: { $0.id == targetID }) else { return }
        let moving = groups.remove(at: source)
        let adjustedDestination = source < destination ? destination - 1 : destination
        groups.insert(moving, at: adjustedDestination)
        for index in groups.indices { groups[index].order = index }
        persist()
    }

    func deleteTag(_ tag: ServerTag) {
        tags.removeAll { $0.id == tag.id }
        for index in servers.indices { servers[index].tagIDs.removeAll { $0 == tag.id } }
        persist()
    }

    private func connectionState(for id: UUID) -> ConnectionState {
        if let state = connections[id] { return state }
        let state = ConnectionState()
        connections[id] = state
        return state
    }

    private func invalidateConnection(_ id: UUID) {
        let dependents = servers.filter { $0.jumpHostID == id }.map(\.id)
        for affected in [id] + dependents {
            connections[affected] = nil
            statuses[affected] = nil
        }
    }

    func terminalFailureHandler(for server: Server) -> (() -> Void)? {
        guard server.savedConnection(in: servers) != nil else { return nil }
        let id = server.id
        let state = connectionState(for: id)
        return { [weak self, weak state] in
            guard let self, let state, self.connections[id] === state else { return }
            state.pendingCheck = nil
            self.statuses[id] = ServerStatus(availability: .connectionFailed, detectedSystem: self.detectedSystems[id], checkedAt: Date())
        }
    }

    func refreshAllStatus(automatic: Bool = false) async {
        // A background check of another server can also open its SSH gateway.
        let excluded = Set(servers.filter { automatic && $0.skipsAutomaticChecks == true }.map(\.id))
        await withTaskGroup(of: Void.self) { group in
            for server in servers where !excluded.contains(server.id) {
                if let gateway = server.jumpHostID, excluded.contains(gateway) { continue }
                group.addTask { await self.refreshStatus(for: server) }
            }
        }
    }

    func refreshStatus(for server: Server) async {
        guard !Task.isCancelled, let server = server.savedConnection(in: servers) else { return }
        let serverID = server.id
        let state = connectionState(for: serverID)
        let checkID = UUID()
        state.pendingCheck = checkID
        let previous = statuses[serverID]
        statuses[serverID] = ServerStatus(availability: .checking, detectedSystem: detectedSystems[serverID])
        var status = await check(server, checkID: checkID)
        guard connections[serverID] === state, state.pendingCheck == checkID else { return }
        state.pendingCheck = nil
        guard !Task.isCancelled else {
            statuses[serverID] = previous?.availability == .checking ? nil : previous
            return
        }
        status.checkedAt = Date()
        if let detectedSystem = status.detectedSystem {
            if detectedSystems[serverID] != detectedSystem {
                detectedSystems[serverID] = detectedSystem
                persist()
            }
        } else {
            status.detectedSystem = detectedSystems[serverID]
        }
        statuses[serverID] = status
        // A failed probe is inconclusive. Alert only on an observed online → offline transition.
        if status.availability == .online { state.wasOnline = true }
        if status.availability == .offline, state.wasOnline, let current = server.savedConnection(in: servers) {
            state.wasOnline = false
            notifyServerOffline(current)
        }
    }

    func connect(to server: Server) {
        guard let terminalConnectionHandler else {
            presentedError = ServerPresentedError("终端模块尚未准备就绪，请稍后重试。")
            return
        }
        terminalConnectionHandler(server)
    }

    func recordTerminalConnection(_ server: Server) {
        recordConnection(server.id, result: .opened)
    }

    func copySSHCommand(for server: Server) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(sshCommand(for: server), forType: .string)
    }

    func copyConfiguration(for server: Server) {
        let alias = server.name.lowercased().replacingOccurrences(of: " ", with: "-")
        var lines = [
            "Host \(alias)",
            "  HostName \(server.host)",
            "  User \(server.user)",
            "  Port \(server.port)",
            "  ServerAliveInterval \(server.keepAliveInterval)"
        ]
        if let credential = credential(for: server), credential.authentication == .sshKey, !credential.keyPath.isEmpty {
            lines.append("  IdentityFile \(credential.keyPath)")
        }
        if let jumpHostID = server.jumpHostID, let jump = servers.first(where: { $0.id == jumpHostID }) {
            lines.append("  ProxyJump \(jump.user)@\(jump.host):\(jump.port)")
        }
        let configuration = lines.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(configuration, forType: .string)
    }

    func importSSHConfiguration(from url: URL) {
        do {
            let data = try Data(contentsOf: url)
            guard let source = String(data: data, encoding: .utf8) else {
                throw SSHConfigurationImportError.invalidEncoding
            }

            let imported = Self.parseSSHConfiguration(source).filter { entry in
                !servers.contains {
                    $0.name.localizedCaseInsensitiveCompare(entry.alias) == .orderedSame
                        || ($0.host.localizedCaseInsensitiveCompare(entry.host) == .orderedSame
                            && $0.user == entry.user
                            && $0.port == entry.port)
                }
            }

            guard !imported.isEmpty else {
                throw SSHConfigurationImportError.noNewHosts
            }

            for entry in imported {
                let serverID = UUID()
                let credentialID = UUID()
                let keyPath = entry.identityFile.map {
                    NSString(string: $0).expandingTildeInPath
                } ?? ""
                let authentication: ServerAuthentication = keyPath.isEmpty ? .agent : .sshKey
                let credential = SSHCredential(
                    id: credentialID,
                    serverID: serverID,
                    authentication: authentication,
                    keyPath: keyPath
                )
                let server = Server(
                    id: serverID,
                    name: entry.alias,
                    host: entry.host,
                    user: entry.user,
                    port: entry.port,
                    credentialID: credentialID
                )
                servers.append(server)
                credentials.append(credential)
            }
            try save(library)
        } catch {
            presentedError = ServerPresentedError(error)
        }
    }

    private static func parseSSHConfiguration(_ source: String) -> [SSHConfigurationEntry] {
        var results: [SSHConfigurationEntry] = []
        var aliases: [String] = []
        var values: [String: String] = [:]

        func finishBlock() {
            guard !aliases.isEmpty else { return }
            for alias in aliases where !alias.contains("*") && !alias.contains("?") && !alias.hasPrefix("!") {
                let host = values["hostname"] ?? alias
                let user = values["user"] ?? NSUserName()
                let port = Int(values["port"] ?? "22") ?? 22
                guard !host.isEmpty, !user.isEmpty, (1...65535).contains(port) else { continue }
                results.append(SSHConfigurationEntry(
                    alias: alias,
                    host: host,
                    user: user,
                    port: port,
                    identityFile: values["identityfile"]
                ))
            }
        }

        for rawLine in source.components(separatedBy: .newlines) {
            let line = rawLine.split(separator: "#", maxSplits: 1).first.map(String.init)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !line.isEmpty else { continue }
            let parts = line.split(whereSeparator: \Character.isWhitespace).map(String.init)
            guard let directive = parts.first?.lowercased(), parts.count > 1 else { continue }
            if directive == "host" {
                finishBlock()
                aliases = Array(parts.dropFirst())
                values = [:]
            } else if !aliases.isEmpty, ["hostname", "user", "port", "identityfile"].contains(directive) {
                values[directive] = parts.dropFirst().joined(separator: " ")
            }
        }
        finishBlock()
        return results
    }

    private func check(_ server: Server, checkID: UUID) async -> ServerStatus {
        do {
            // Only direct connections can be tested from this Mac with nc. An open port alone
            // says nothing about whether the saved account can log in.
            if server.jumpHostID == nil {
                let arguments = ["-z", "-G", String(max(1, min(server.connectionTimeout, 10))), server.host, String(server.port)]
                let port = try await runProbe("/usr/bin/nc", arguments, nil)
                guard port.status == 0 else { return ServerStatus(availability: .offline) }
            }
            guard connections[server.id]?.pendingCheck == checkID,
                  let credential = credential(for: server), credential.serverID == server.id else {
                return ServerStatus(availability: .error)
            }
            let jump = server.jumpHostID.flatMap { id in servers.first { $0.id == id } }
            let connection = try SSHConnectionManager.prepare(server: server, credential: credential,
                                                               jumpHost: jump, forProbe: true) { id in
                guard let password = try credentialStore.storedPassword(id) else {
                    throw ServerPresentedError("未找到该服务器的密码。")
                }
                return password
            }
            defer { connection.resource.finish() }
            func probe(_ command: String) async throws -> ProcessResult {
                try await runProbe("/usr/bin/ssh", connection.arguments + [command], connection.environment)
            }

            let unixProbe = "kernel=$(uname -s 2>/dev/null || printf unknown); os=unknown; like=none; if [ -r /etc/os-release ]; then os=$(awk -F= '$1==\"ID\"{gsub(/\"/,\"\",$2); print $2; exit}' /etc/os-release); like=$(awk -F= '$1==\"ID_LIKE\"{gsub(/\"/,\"\",$2); print $2; exit}' /etc/os-release | tr ' ' ','); fi; printf '__INCHSPACE_OS__|%s|%s|%s\\n' \"$kernel\" \"$os\" \"$like\"; cpu=$(awk 'NR==1 {idle=$5+$6; total=0; for(i=2;i<=NF;i++) total+=$i; if(total>0) printf \"%.1f\", (total-idle)*100/total}' /proc/stat 2>/dev/null); mem=$(awk '/MemTotal/{t=$2}/MemAvailable/{a=$2} END{if(t>0) printf \"%.1f\", (t-a)*100/t}' /proc/meminfo 2>/dev/null); disk=$(df -P / 2>/dev/null | awk 'NR==2 {gsub(/%/,\"\",$5); print $5}'); printf '__INCHSPACE_METRICS__|%s|%s|%s\\n' \"$cpu\" \"$mem\" \"$disk\""
            let unix = try await probe(unixProbe)
            // OpenSSH reserves 255 for connection errors. Do not retry rejected credentials
            // with a different remote command.
            if unix.status == 255 { return ServerStatus(availability: .connectionFailed) }
            if unix.status == 0, let status = Self.parseUnixProbe(unix.output) { return status }

            guard connections[server.id]?.pendingCheck == checkID else { return ServerStatus(availability: .error) }
            let windowsProbe = "powershell -NoProfile -NonInteractive -Command \"$v=(Get-CimInstance Win32_OperatingSystem).Caption; Write-Output ('__INCHSPACE_WINDOWS__|' + $v)\""
            let windows = try await probe(windowsProbe)
            if windows.status == 255 { return ServerStatus(availability: .connectionFailed) }
            if windows.status == 0, windows.output.split(whereSeparator: \.isNewline).contains(where: { $0.hasPrefix("__INCHSPACE_WINDOWS__|") }) {
                return ServerStatus(availability: .online, detectedSystem: .windows)
            }
            return ServerStatus(availability: .error)
        } catch {
            return ServerStatus(availability: .error)
        }
    }

    private static func parseUnixProbe(_ output: String) -> ServerStatus? {
        let lines = output.components(separatedBy: .newlines)
        guard let osLine = lines.first(where: { $0.hasPrefix("__INCHSPACE_OS__|") }) else { return nil }
        let osValues = osLine.components(separatedBy: "|")
        guard osValues.count >= 4 else { return nil }
        let metricsLine = lines.first(where: { $0.hasPrefix("__INCHSPACE_METRICS__|") })
        let metricValues = metricsLine?.components(separatedBy: "|") ?? []
        return ServerStatus(
            availability: .online,
            detectedSystem: detectSystem(kernel: osValues[1], identifier: osValues[2], like: osValues[3]),
            cpuPercent: metricValues.count > 1 ? Double(metricValues[1]) : nil,
            memoryPercent: metricValues.count > 2 ? Double(metricValues[2]) : nil,
            diskPercent: metricValues.count > 3 ? Double(metricValues[3]) : nil
        )
    }

    static func detectSystem(kernel: String, identifier: String, like: String) -> ServerSystemIdentity {
        let id = identifier.lowercased()
        switch id {
        case "ubuntu", "pop", "elementary", "zorin": return .ubuntu
        case "debian": return .debian
        case "fedora": return .fedora
        case "centos": return .centOS
        case "rhel": return .redHat
        case "rocky": return .rockyLinux
        case "almalinux": return .almaLinux
        case "amzn": return .amazonLinux
        case "ol", "oracle": return .oracleLinux
        case "arch": return .archLinux
        case "manjaro": return .manjaro
        case "alpine": return .alpineLinux
        case "opensuse", "opensuse-leap", "opensuse-tumbleweed": return .openSUSE
        case "sles", "sles_sap": return .suseLinux
        case "kali": return .kaliLinux
        case "raspbian": return .raspberryPiOS
        case "linuxmint": return .linuxMint
        case "gentoo": return .gentoo
        case "nixos": return .nixOS
        case "void": return .voidLinux
        default: break
        }
        switch kernel.lowercased() {
        case "darwin": return .macOS
        case "freebsd": return .freeBSD
        case "openbsd": return .openBSD
        case "netbsd": return .netBSD
        case "linux":
            if like.localizedCaseInsensitiveContains("debian") { return .debian }
            if like.localizedCaseInsensitiveContains("rhel") { return .redHat }
            if like.localizedCaseInsensitiveContains("arch") { return .archLinux }
            return .linux
        default: return .unknown
        }
    }

    private func descendantGroupIDs(of id: UUID) -> Set<UUID> {
        var result = Set<UUID>()
        var pending = [id]
        while let parent = pending.popLast() {
            let children = groups.filter { $0.parentID == parent }.map(\.id)
            result.formUnion(children)
            pending.append(contentsOf: children)
        }
        return result
    }

    private func configurePeriodicChecks() {
        periodicTask?.cancel()
        guard periodicChecksEnabled else { return }
        periodicTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(ServerStatus.refreshInterval))
                guard !Task.isCancelled else { return }
                await self?.refreshAllStatus(automatic: true)
            }
        }
    }

    func sshCommand(for server: Server) -> String {
        Self.sshCommand(server: server, credential: credential(for: server), jumpHost: servers.first { $0.id == server.jumpHostID })
    }

    static func sshCommand(server: Server, credential: SSHCredential?, jumpHost: Server?) -> String {
        var arguments = ["ssh"]
        if server.port != 22 { arguments += ["-p", String(server.port)] }
        if server.connectionTimeout > 0 { arguments += ["-o", "ConnectTimeout=\(server.connectionTimeout)"] }
        if server.keepAliveInterval > 0 { arguments += ["-o", "ServerAliveInterval=\(server.keepAliveInterval)"] }
        if let credential, credential.authentication == .sshKey, !credential.keyPath.isEmpty {
            arguments += ["-i", FileSyncTask.shellQuote(credential.keyPath)]
        }
        if let jump = jumpHost {
            arguments += ["-J", FileSyncTask.shellQuote("\(jump.user)@\(jump.host):\(jump.port)")]
        }
        arguments.append(FileSyncTask.shellQuote("\(server.user)@\(server.host)"))
        return arguments.joined(separator: " ")
    }

    private func recordConnection(_ serverID: UUID, result: ConnectionHistory.Result) {
        history.insert(ConnectionHistory(serverID: serverID, result: result), at: 0)
        if history.count > 500 { history = Array(history.prefix(500)) }
        persist()
    }

    private func persist() {
        do { try save(library) }
        catch { presentedError = ServerPresentedError(error) }
    }

    private func save(_ updated: ServerLibrary, changingPasswordFor serverID: UUID? = nil, to password: String? = nil) throws {
        guard !loadFailed else {
            throw ServerPresentedError("无法读取原服务器配置，请先备份并修复配置文件后重新打开应用。")
        }
        guard let serverID else { return try persistence.save(updated) }
        let previous = try credentialStore.storedPassword(serverID)
        if let password { try credentialStore.savePassword(password, serverID) }
        else if previous != nil { try credentialStore.deletePassword(serverID) }
        else { return try persistence.save(updated) }
        do {
            try persistence.save(updated)
        } catch {
            do {
                if let previous { try credentialStore.savePassword(previous, serverID) }
                else { try credentialStore.deletePassword(serverID) }
            } catch {
                throw ServerPresentedError("服务器配置未保存，且未能恢复钥匙串中的凭据。请在连接前核对并重新保存密码。")
            }
            throw error
        }
    }

    private var library: ServerLibrary {
        ServerLibrary(
            servers: servers,
            groups: groups,
            tags: tags,
            credentials: credentials,
            history: history,
            favoriteServerIDs: Array(favoriteServerIDs),
            detectedSystems: detectedSystems
        )
    }
}

private struct SSHConfigurationEntry {
    let alias: String
    let host: String
    let user: String
    let port: Int
    let identityFile: String?
}

private enum SSHConfigurationImportError: LocalizedError {
    case invalidEncoding
    case noNewHosts

    var errorDescription: String? {
        switch self {
        case .invalidEncoding:
            "SSH 配置文件不是有效的 UTF-8 文本。"
        case .noNewHosts:
            "没有找到可导入的新 Host 条目。通配符与重复主机会被自动跳过。"
        }
    }
}
