import SwiftUI

struct FileSyncInstallerView: View {
    @Environment(\.dismiss) private var dismiss
    let server: Server
    let credential: SSHCredential?
    let remoteDirectory: String
    let onInstalled: () -> Void
    @State private var installing = false
    @State private var installed = false
    @State private var log = ""
    @State private var pendingTrust: PendingHostTrust?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("安装实时同步后台服务").font(.title2.bold())
            LabeledContent("目标服务器", value: "\(server.name) · \(server.endpoint)")
            LabeledContent("监听目录", value: remoteDirectory)
            LabeledContent("服务运行用户", value: server.user)
            Text("将上传 Linux AMD64 安装包，安装到 /usr/local/bin，并为该目录创建 systemd 服务，立即启动并启用开机启动。已有同目录服务会更新并重启。")
                .font(.callout)
            Text("需要目标服务器运行 systemd、已安装 rsync，并使用 root 或免密 sudo。服务不开放网络端口；Mac 通过 SSH 订阅事件。")
                .font(.caption).foregroundStyle(.secondary)
            if installing { ProgressView("正在上传并安装…") }
            if !log.isEmpty {
                ScrollView { Text(log).font(.system(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(height: 170)
            }
            if let trust = pendingTrust {
                Text(trust.changed ? "服务器身份已改变，请核对指纹后继续：" : "首次连接，请核对服务器指纹：").foregroundStyle(.orange)
                Text(trust.fingerprint).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                Button("信任此指纹并继续安装") {
                    do { try RemoteFileService().trust(trust); pendingTrust = nil; install() }
                    catch { log = error.localizedDescription }
                }
            }
            HStack {
                Spacer()
                Button(installed ? "完成" : "关闭") { dismiss() }.disabled(installing)
                if !installed && pendingTrust == nil {
                    Button("安装并启动服务", action: install).buttonStyle(.borderedProminent).disabled(installing)
                }
            }
        }.padding(24).frame(width: 620)
            .interactiveDismissDisabled(installing)
    }

    private func install() {
        guard !installing else { return }
        guard remoteDirectory.hasPrefix("/"), !remoteDirectory.contains(where: { $0.isNewline || $0 == "\0" }) else {
            log = "请输入有效的远程绝对目录。"; return
        }
        guard server.jumpHostID == nil else { log = "暂不支持通过跳板机安装。"; return }
        guard let archive = FileSyncWatcherDownload.resourceURL else { log = "软件中缺少监听程序安装包，请重新构建软件。"; return }
        installing = true; log = "正在验证服务器身份并连接…"
        Task {
            let service = RemoteFileService(controlSuffix: "i" + String(UUID().uuidString.prefix(7)))
            defer { service.disconnect(); installing = false }
            do {
                _ = try await service.connect(server: server, credential: credential)
                log = "正在上传安装包，并创建 systemd 后台服务…"
                log = try await service.installWatcher(archive: archive, remoteDirectory: remoteDirectory, cancellation: CancellableProcess())
                installed = true
                onInstalled()
            } catch {
                switch error {
                case RemoteFileError.hostNotTrusted(let trust), RemoteFileError.hostKeyChanged(let trust): pendingTrust = trust
                default: break
                }
                log = error.localizedDescription
            }
        }
    }
}
