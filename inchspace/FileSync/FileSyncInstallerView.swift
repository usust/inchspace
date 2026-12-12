import SwiftUI

struct FileSyncInstallerView: View {
    let server: Server
    let credential: SSHCredential?
    let remoteDirectory: String
    let close: () -> Void
    let onInstalled: () -> Void
    @State private var installing = false
    @State private var installed = false
    @State private var log = ""
    @State private var pendingTrust: PendingHostTrust?

    var body: some View {
        Group {
            if let trust = pendingTrust {
                AppTrustSheet(request: trust, confirmTitle: "信任并安装", cancel: { pendingTrust = nil }, confirm: {
                    do { try RemoteFileService().trust(trust); pendingTrust = nil; install() }
                    catch { pendingTrust = nil; log = error.localizedDescription }
                })
            } else {
                AppEditorSheet(installed ? "安装完成" : installing ? "正在安装" : "安装同步监听程序", width: AppTokens.sheetWide, tool: .fileSync) {
                    Form {
                        Section("安装目标") {
                            LabeledContent("服务器", value: "\(server.name) · \(server.endpoint)")
                            LabeledContent("监听目录", value: remoteDirectory)
                            LabeledContent("运行用户", value: server.user)
                        }
                        Section("安装内容") {
                            Text("上传 Linux AMD64 安装包到 /usr/local/bin，为目录创建 systemd 服务并启用开机启动。同目录的已有服务会更新并重启。")
                            Text("需要 systemd、rsync、root 或免密 sudo。Mac 通过 SSH 订阅事件。")
                        }
                        if installing { ProgressView("正在验证、上传并安装…") }
                        if !log.isEmpty { Section("安装记录") { Text(log).font(.callout.monospaced()).textSelection(.enabled) } }
                    }.formStyle(.grouped).frame(height: 360)
                } footer: {
                    Button(installed ? "完成" : "返回任务", action: close).keyboardShortcut(.cancelAction).disabled(installing)
                    if !installed { Button("安装并启动", action: install).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(installing) }
                }
            }
        }.interactiveDismissDisabled(installing)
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
