import SwiftUI

private typealias Relay = MacRelayDeployment

struct MacRelayDeploymentView: View {
    @ObservedObject var manager: ServerManager
    @Environment(\.dismiss) private var dismiss
    private let peers: [MacCloudPeer]
    private let onBlockChange: (String, Bool) async throws -> Void
    private let onChange: (MacRelayEndpoint?, UUID?) async throws -> Void
    @State private var current: MacRelayEndpoint?
    @State private var serverID: UUID?
    @State private var selection: UUID?
    @State private var host = ""
    @State private var port = "8443"
    @State private var speed = "100"
    @State private var creating = false
    @State private var busy = false
    @State private var notice: String?
    @State private var error: String?
    @State private var logs: [String]?
    @State private var pendingTrust: PendingHostTrust?
    @State private var check: Relay.Check?
    @State private var preview: Relay.Operation?

    init(manager: ServerManager, current: MacRelayEndpoint?, serverID: UUID?, peers: [MacCloudPeer] = [],
         onBlockChange: @escaping (String, Bool) async throws -> Void = { _, _ in },
         onChange: @escaping (MacRelayEndpoint?, UUID?) async throws -> Void) {
        self.manager = manager
        self.peers = peers
        self.onBlockChange = onBlockChange
        self.onChange = onChange
        _current = State(initialValue: current)
        _serverID = State(initialValue: serverID)
        _selection = State(initialValue: serverID.flatMap { id in manager.servers.first(where: { $0.id == id })?.id })
    }

    private var server: Server? { manager.servers.first { $0.id == selection } }

    var body: some View {
        Group {
            if let pendingTrust {
                AppTrustSheet(request: pendingTrust, confirmTitle: "信任并检查环境", cancel: { self.pendingTrust = nil }) {
                    self.pendingTrust = nil
                    do {
                        try RemoteFileService().trust(pendingTrust)
                        perform(.inspect)
                    } catch { self.error = "无法保存主机指纹，请检查本机应用数据目录权限。" }
                }
            } else if let preview, let check {
                confirmation(preview, check: check)
            } else {
                editor
            }
        }
        .interactiveDismissDisabled(busy)
        .sheet(isPresented: $creating) {
            ServerEditorView(manager: manager) { ids in selection = ids.first }
        }
        .onChange(of: selection) { reset() }
    }

    private var editor: some View {
        AppEditorSheet("私有中继", subtitle: "使用自己的 Linux 服务器连接异地的 Mac", width: AppTokens.sheetWide, tool: .macLink) {
            Form {
                Section {
                    Picker("SSH 登录", selection: $selection) {
                        Text("选择服务器").tag(nil as UUID?)
                        ForEach(manager.servers) { item in
                            Text("\(item.name) · \(item.endpoint)").tag(Optional(item.id))
                        }
                    }
                    HStack {
                        Button("新建 SSH 登录…", systemImage: "plus") { creating = true }
                        Spacer()
                        Button(check == nil ? "检查环境" : "刷新状态") { perform(.inspect) }.disabled(server == nil)
                    }
                    if let result = check?.inspection {
                        LabeledContent("已通过检查", value: "Linux \(result.arch.rawValue.uppercased()) · systemd \(result.systemd)")
                    }
                } footer: {
                    if check == nil {
                        Text("支持 Linux AMD64、ARM64 和 systemd 247 以上版本。需启用 SSH、SFTP，并有 root 或免密 sudo 权限。检查只读取环境和服务状态。")
                    }
                }
                if let check {
                    if let details = check.inspection.details { management(check, details: details) }
                    else {
                        Section("首次安装") {
                            TextField("公网 IPv4", text: $host, prompt: Text("服务器对外提供服务的地址"))
                            TextField("信令端口 · TCP", text: $port)
                            LabeledContent("TURN 端口 · TCP / UDP", value: "3478")
                            TextField("限速 · Mbps", text: $speed)
                            Text("服务器位于 NAT 后时，请使用对外映射的固定地址。安装前请核对云安全组和防火墙。")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }.formStyle(.grouped).frame(height: 420).disabled(busy)
            if let error { AppBanner(error, severity: .error).padding(.horizontal) }
            else if let notice { AppBanner(notice, severity: .success).padding(.horizontal) }
        } footer: {
            if busy { ProgressView().controlSize(.small); Text("正在通过 SSH 操作…"); Spacer() }
            Button("完成") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
            if let result = check?.inspection {
                Button(result.state == .empty ? "预览安装…" : "预览更新…") {
                    if result.state == .empty {
                        do {
                            preview = .install(try .init(host: host.trimmingCharacters(in: .whitespacesAndNewlines),
                                                         port: Int(port) ?? 0, mbps: Int(speed) ?? 0))
                        } catch { self.error = error.localizedDescription }
                    } else { preview = .update }
                }.buttonStyle(.borderedProminent).disabled(busy)
            }
        }
    }

    @ViewBuilder private func management(_ check: Relay.Check, details: Relay.Details) -> some View {
        Section("中继服务 · \(details.version)") {
            LabeledContent("\(details.host):\(details.port)") {
                switch check.inspection.state {
                case .running: AppStatusBadge("运行中", severity: .success)
                case .stopped: AppStatusBadge("已停止", severity: .neutral)
                default: AppStatusBadge("健康检查异常", severity: .warning)
                }
            }
            LabeledContent("TURN · TCP / UDP", value: String(details.turnPort))
            LabeledContent("开机启动", value: check.inspection.enabled ? "开启" : "关闭")
            if check.inspection.state == .running {
                LabeledContent("在线设备 / TURN 分配", value: "\(details.online) / \(details.allocations)")
                LabeledContent("已接收 / 发送", value: "\(bytes(details.rx)) / \(bytes(details.tx))")
                LabeledContent("运行时间 / 丢弃包", value: "\(details.uptime) 秒 / \(details.dropped)")
            }
            HStack {
                if check.inspection.state == .stopped { Button("启动") { perform(.start) } }
                else {
                    Button("重启…") { preview = .restart }
                    Button("停止…") { preview = .stop }
                }
                Button("最近日志") { perform(.logs) }
                Spacer()
                Button(check.manages(current, serverID: serverID) ? "重新同步接入配置…" : "使用此中继…") { preview = .info }
            }
            HStack {
                TextField("限速 · Mbps", text: $speed)
                Button("应用…") {
                    do {
                        let value = Int(speed) ?? 0
                        try Relay.validateRate(value)
                        preview = .rate(value)
                    } catch { self.error = error.localizedDescription }
                }.disabled(Int(speed) == details.mbps)
            }
            Button("卸载中继…", role: .destructive) { preview = .uninstall }
        }
        if let logs {
            Section("最近 30 条日志中的服务事件") {
                Text(logs.isEmpty ? "未找到服务事件。" : logs.joined(separator: " → ")).textSelection(.enabled)
            }
        }
        if check.manages(current, serverID: serverID) {
            let devices = Set(peers.map(\.id)).union(details.blocked ?? []).sorted()
            Section {
                if devices.isEmpty { Text("尚无其他设备。").foregroundStyle(.secondary) }
                ForEach(devices, id: \.self) { id in
                    let denied = details.blocked?.contains(id) == true
                    HStack {
                        Text(deviceName(id)).lineLimit(1)
                        Spacer()
                        Button(denied ? "恢复接入…" : "撤销接入…") { preview = .access(deviceID: id, blocked: !denied) }
                    }
                }
            } header: { Text("此中继的设备权限") } footer: {
                Text("撤销后，该设备无法通过此中继连接任何 Mac。局域网和 iCloud 文件共享权限不受影响。")
            }
        }
    }

    private func deviceName(_ id: String) -> String {
        let name = peers.first { $0.id == id }?.name ?? "未发现的设备"
        return "\(name) · \(id.prefix(12).uppercased())"
    }

    private func bytes(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .file)
    }

    private func confirmation(_ action: Relay.Operation, check: Relay.Check) -> some View {
        let details = check.inspection.details
        return AppEditorSheet("确认变更", width: AppTokens.sheetWide, tool: .macLink) {
            Form {
                Section("目标服务器") {
                    LabeledContent(check.login.server.name, value: check.login.server.endpoint)
                    if let details { LabeledContent("已安装中继", value: "\(details.host):\(details.port) · \(details.version)") }
                }
                Section("本次变更") {
                    switch action {
                    case .install(let settings):
                        LabeledContent("新建中继", value: "\(settings.host):\(settings.port) · \(settings.mbps) Mbps")
                        Text("在服务器本地生成 TLS 证书和接入密钥。")
                        packageChanges(port: settings.port, turnPort: settings.turnPort)
                    case .update:
                        Text("替换现有程序和服务文件，保留证书、接入密钥、端口与限速。重启时已有连接会短暂中断。")
                        if let details { packageChanges(port: details.port, turnPort: details.turnPort) }
                    case .restart:
                        Text("重启后会重新检查服务状态。所有设备的中继连接会短暂中断，流量统计将重新开始。")
                    case .stop:
                        Text("停止服务会断开当前中继连接。开机启动设置保持不变。")
                    case .rate(let value):
                        Text("将中继限速改为 \(value) Mbps。正在运行的服务会重启，已有连接会短暂中断。")
                    case .access(let deviceID, let blocked):
                        LabeledContent("设备", value: deviceName(deviceID))
                        Text(blocked ? "撤销该设备在此中继上的全部接入权限，已签发的凭据将无法连接。" : "恢复该设备使用此中继的权限。之前签发给该设备的凭据也将重新生效。")
                        Text("正在运行的服务会重启，所有设备的中继连接会短暂中断。此操作不会更改文件夹共享权限。")
                    case .uninstall:
                        Text("停止服务并取消开机启动，永久移除程序、服务文件和配置中的证书与密钥。所有使用此中继的 Mac 都将无法继续连接它。服务器系统日志将保留。")
                        if check.manages(current, serverID: serverID) { Text("同时移除本机保存的接入配置。") }
                    default: EmptyView()
                    }
                    if action == .info || action == .update || check.inspection.state == .empty {
                        Text("通过已验证的 SSH 读取中继接入配置，保存到本机并用于已授权的 Mac。现有接入配置会被替换。SSH 凭据仅保留在本机。")
                    }
                }
            }.formStyle(.grouped).frame(height: 420)
        } footer: {
            Button("返回") { preview = nil }.keyboardShortcut(.cancelAction)
            if action == .uninstall {
                Button("确认卸载", role: .destructive) { perform(action) }
            } else {
                Button(action.confirmTitle) { perform(action) }.buttonStyle(.borderedProminent)
            }
        }
    }

    @ViewBuilder private func packageChanges(port: Int, turnPort: Int) -> some View {
        Text("上传并校验随应用提供的安装包，以 systemd 动态用户启动中继并启用开机启动。启动检查失败时尝试回滚。")
        Text("/usr/local/bin/inchspace-relay\n/etc/inchspace-relay/config.json\n/etc/systemd/system/inchspace-relay.service")
            .font(.callout.monospaced()).textSelection(.enabled)
        Text("请确保 TCP \(port) 和 TCP / UDP \(turnPort) 可从公网访问。寸空间不会修改防火墙或安全组。")
    }

    private func reset() {
        check = nil
        preview = nil
        logs = nil
        error = nil
        notice = nil
        host = ""
        port = "8443"
        speed = "100"
    }

    private func perform(_ operation: Relay.Operation) {
        guard !busy else { return }
        preview = nil
        notice = nil
        error = nil
        guard let server else { error = "请选择 SSH 登录。"; return }
        let previous = check
        busy = true
        Task {
            let service = RemoteFileService()
            defer { service.disconnect(); busy = false }
            do {
                let login = try Relay.Login(server: server, credential: manager.credential(for: server))
                if operation != .inspect, previous?.login != login { throw Relay.stale }
                _ = try await service.connect(server: server, credential: login.credential)
                guard let hostID = service.verifiedTransferHostID, self.server == server,
                      manager.credential(for: server) == login.credential else { throw Relay.stale }
                if operation != .inspect {
                    guard let previous else { throw Relay.stale }
                    try previous.authorize(login, verifiedHostID: hostID)
                    if case .access = operation, !previous.manages(current, serverID: serverID) { throw Relay.stale }
                }
                let result = try await service.performRelayOperation(operation, after: previous?.inspection,
                                                                     on: server, verifiedHostID: hostID)
                switch result {
                case .logs(let events): logs = events
                case .endpoint(let value): await save(value, id: server.id)
                case .inspection(let snapshot):
                    check = Relay.Check(login: login, hostID: hostID, inspection: snapshot)
                    speed = String(snapshot.details?.mbps ?? 100)
                    logs = nil
                    if snapshot.state == .empty, host.isEmpty {
                        host = (try? Relay.Settings(host: server.host, port: 8443, mbps: 100))?.host ?? ""
                    }
                    switch operation {
                    case .install, .update:
                        do {
                            let credentials = try await service.performRelayOperation(.info, after: snapshot, on: server, verifiedHostID: hostID)
                            guard case .endpoint(let value) = credentials else { throw Relay.invalidReply }
                            await save(value, id: server.id)
                        } catch { self.error = "中继已启动，但读取接入配置失败，请刷新状态后重新同步。" }
                    case .uninstall:
                        if previous?.manages(current, serverID: serverID) == true { await save(nil, id: nil) }
                        else { notice = "已卸载所选服务器上的中继。" }
                    case .access(let deviceID, let blocked):
                        guard check?.manages(current, serverID: serverID) == true else { throw Relay.stale }
                        do {
                            try await onBlockChange(deviceID, blocked)
                            notice = blocked ? "已撤销该设备的中继接入权限。" : "已恢复该设备的中继接入权限。"
                        } catch { self.error = "服务器上的设备权限已更新，但本机配置同步失败。" }
                    case .start, .restart, .stop, .rate: notice = "服务状态已更新。"
                    default: break
                    }
                }
            } catch {
                check = nil
                logs = nil
                switch error {
                case RemoteFileError.hostNotTrusted(let trust), RemoteFileError.hostKeyChanged(let trust): pendingTrust = trust
                case let value as MacLinkError: self.error = value.message
                case RemoteFileError.authenticationFailed, RemoteFileError.timeout, RemoteFileError.permissionDenied:
                    self.error = error.localizedDescription
                default: self.error = "无法确认操作结果，请检查 SSH 凭据、SFTP 和网络后重新检查环境。"
                }
            }
        }
    }

    private func save(_ endpoint: MacRelayEndpoint?, id: UUID?) async {
        do {
            try await onChange(endpoint, id)
            current = endpoint
            serverID = id
            notice = endpoint == nil ? "已卸载中继并移除接入配置。" : "已保存中继接入配置。"
        } catch {
            self.error = endpoint == nil ? "中继已卸载，但本机配置移除失败，请在互联设置中移除。" : "无法保存接入配置，请重新同步。"
        }
    }
}

private extension MacRelayDeployment.Operation {
    var confirmTitle: String {
        switch self {
        case .install: "安装并启动"
        case .update: "更新并重启"
        case .restart: "确认重启"
        case .stop: "确认停止"
        case .rate: "应用限速"
        case .access(_, let blocked): blocked ? "确认撤销" : "确认恢复"
        default: "同步接入配置"
        }
    }
}
