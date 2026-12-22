import SwiftUI

struct ServerManagerView: View {
    @ObservedObject var manager: ServerManager
    @ObservedObject var xenStore: XenStore
    var dependencies = ServerDependencies()
    let openSFTP: (Server) -> Void

    var body: some View {
        ServerDashboardView(manager: manager, xenStore: xenStore, dependencies: dependencies, openSFTP: openSFTP)
    }
}

struct ServerFilesButton: View {
    let server: Server
    let openSFTP: (Server) -> Void

    var body: some View {
        Button("打开 SFTP 文件", systemImage: "folder") { openSFTP(server) }
            .help("打开\(server.name)的 SFTP 文件")
    }
}

struct ServerDetailPanel: View {
    let server: Server
    let credential: SSHCredential?
    let group: ServerGroup?
    let tags: [ServerTag]
    let status: ServerStatus
    let lastConnectedAt: Date?
    let connect: () -> Void
    let openSFTP: (Server) -> Void
    let refresh: () -> Void
    let edit: () -> Void
    let copyConfiguration: () -> Void
    let inspect: () -> Void
    let delete: () -> Void
    var body: some View {
        Form {
            Section(server.name) {
                LabeledContent("状态") { ServerStatusLabel(status: status) }
                detailRow("系统", status.detectedSystem?.title ?? "等待检测")
                detailRow("地址", server.host)
                detailRow("SSH 用户", server.user)
                detailRow("端口", String(server.port))
                detailRow("认证", credential?.authentication.title ?? "未配置")
                if let group { detailRow("分组", group.name) }
                if !tags.isEmpty { detailRow("标签", tags.map(\.name).joined(separator: " · ")) }
                detailRow("最近连接", lastConnectedAt?.formatted() ?? "尚无记录")
            }
            Section("资源占用") {
                resource("CPU", status.cpuPercent)
                resource("内存", status.memoryPercent)
                resource("磁盘", status.diskPercent)
                if let date = status.checkedAt { detailRow("最近检测", date.formatted()) }
                Button("检测连接状态", systemImage: "arrow.clockwise", action: refresh)
                    .disabled(status.availability == .checking).help(status.availability == .checking ? "正在检测该服务器" : "获取最新状态和资源占用")
            }
            if !server.notes.isEmpty {
                Section("备注") { Text(server.notes).textSelection(.enabled) }
            }
            Section {
                Button("打开终端", systemImage: "terminal", action: connect)
                ServerFilesButton(server: server, openSFTP: openSFTP)
                Button("查看关联项…", systemImage: "point.3.connected.trianglepath.dotted", action: inspect)
                Button("编辑服务器…", systemImage: "pencil", action: edit)
                Button("复制 SSH 配置", systemImage: "doc.on.doc", action: copyConfiguration)
                Menu("更多操作") { Button("删除服务器…", role: .destructive, action: delete) }
            }
        }.formStyle(.grouped)
    }

    private func detailRow(_ title: String, _ value: String) -> some View {
        LabeledContent(title) { Text(value).textSelection(.enabled).multilineTextAlignment(.trailing) }
    }

    private func resource(_ title: String, _ value: Double?) -> some View {
        LabeledContent(title) {
            if let value { Text(value / 100, format: .percent.precision(.fractionLength(0))).monospacedDigit() }
            else { Text("暂无数据").foregroundStyle(.secondary) }
        }
    }
}

struct ServerStatusLabel: View {
    let status: ServerStatus
    var body: some View {
        if let checkedAt = status.checkedAt, let expires = status.expiresAt {
            TimelineView(.explicit([checkedAt, expires])) { context in
                // An already expired snapshot can first render at its original timeline entry.
                if status.isStale(at: max(context.date, .now)) {
                    AppStatusBadge("待复检", severity: .unknown, symbol: "clock")
                } else {
                    badge
                }
            }
            .help("上次检测 · \(checkedAt.formatted()) · \(status.availability.title)")
        } else {
            badge
        }
    }

    private var badge: some View {
        AppStatusBadge(status.availability.title, severity: severity, symbol: status.availability == .offline ? "wifi.slash" : nil)
    }

    private var severity: AppSeverity {
        switch status.availability {
        case .online: .success
        case .checking: .inProgress
        case .offline: .neutral
        case .connectionFailed, .error: .error
        case .unknown: .unknown
        }
    }
}

#if DEBUG
struct ServerManagerView_Previews: PreviewProvider {
    static var previews: some View {
        ServerManagerView(manager: ServerManager(), xenStore: XenStore(), openSFTP: { _ in }).frame(width: 1200, height: 800)
    }
}
#endif
