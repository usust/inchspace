import SwiftUI

struct MacRelaySettingsView: View {
    @ObservedObject var model: MacCloudModel
    let manager: ServerManager
    @Environment(\.dismiss) private var dismiss
    @State private var deploying = false
    @State private var removing = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        AppEditorSheet("公网连接", subtitle: "每台 Mac 可以独立选择连接方式", width: AppTokens.sheetWide, tool: .macLink) {
            if let state = model.snapshot {
                Form {
                    Section {
                        Picker("传输方式", selection: Binding(get: { state.relay.mode }, set: { choice in
                            perform { try await model.choose(choice) }
                        })) {
                            ForEach(MacRelayMode.allCases, id: \.self) { mode in
                                Text(mode.title).tag(mode).disabled(mode == .relay && state.relay.endpoint == nil)
                            }
                        }.pickerStyle(.segmented)
                        Text(state.relay.mode.help).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Section("私有中继") {
                        if let endpoint = state.relay.endpoint {
                            LabeledContent("信令服务器") {
                                Text("\(endpoint.host):\(endpoint.port)").font(.body.monospaced()).textSelection(.enabled)
                                if state.relay.mode == .local { AppStatusBadge("已暂停", severity: .neutral) }
                                else if state.status.online { AppStatusBadge("已连接", severity: .success) }
                                else { AppStatusBadge("未连接", severity: .warning) }
                            }
                            if let issuer = state.relay.issuer {
                                LabeledContent("配置来源", value: state.peers.first { $0.id == issuer }?.name ?? String(issuer.prefix(12)).uppercased())
                            }
                            if let message = state.status.message { Text(message).foregroundStyle(.orange) }
                        } else {
                            Text("在任意一台 Mac 上部署一次。其他开启「我的 Mac」的设备会通过当前 iCloud 云盘自动获得各自的接入凭证。")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        HStack {
                            Button(state.relay.endpoint == nil ? "部署私有中继…" : "管理中继…", systemImage: "server.rack") {
                                deploying = true
                            }.buttonStyle(.borderedProminent)
                            Spacer()
                            if state.relay.endpoint != nil {
                                Button("移除配置…", role: .destructive) { removing = true }
                            } else {
                                Text("SSH 登录信息只保存在部署用的 Mac 上").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if !state.peers.isEmpty {
                        Section {
                            ForEach(state.peers) { peer in
                                Toggle(isOn: Binding(get: { !state.relay.blocked.contains(peer.id) }, set: { allow in
                                    perform { try await model.setBlocked(!allow, peerID: peer.id) }
                                })) {
                                    Text(peer.name).lineLimit(1)
                                    Text(peer.keys.shortID).font(.caption.monospaced()).foregroundStyle(.secondary)
                                }
                            }
                        } header: { Text("允许通过公网实时连接的设备") } footer: {
                            Text("关闭后，本机停止与该设备建立 WebRTC 连接。要禁用设备的中继凭证，请在「管理中继」中撤销。文件夹权限在「共享设置」管理。")
                        }
                    }
                }.formStyle(.grouped).frame(height: 425).disabled(busy)
                .sheet(isPresented: $deploying) {
                    let accountDevice = state.keys.id
                    MacRelayDeploymentView(manager: manager, current: state.relay.endpoint, serverID: state.relay.serverID,
                                           peers: state.peers, onBlockChange: { peer, blocked in
                        guard model.snapshot?.keys.id == accountDevice else { throw MacCloudDrive.changed }
                        try await model.setBlocked(blocked, peerID: peer, onServer: true)
                    }) { endpoint, id in
                        try await model.deployRelay(endpoint, serverID: id, localID: accountDevice)
                    }.id(accountDevice)
                }
                .alert("移除私有中继配置？", isPresented: $removing) {
                    Button("取消", role: .cancel) {}
                    Button("移除配置", role: .destructive) {
                        perform { try await model.deployRelay(nil, serverID: nil, localID: state.keys.id) }
                    }
                } message: {
                    Text(state.relay.distributes ? "同时通知其他设备移除此配置。服务器继续运行，若需停止服务请使用「管理中继」。" : "此 Mac 将断开中继，其他设备不受影响。部署方再次同步新配置后可恢复。")
                }
            } else { AppBanner("请先在本机开启「我的 Mac」。", severity: .warning) }
            if let error { AppBanner(error, severity: .error).padding(.horizontal) }
        } footer: {
            if busy { ProgressView().controlSize(.small) }
            Button("完成") { dismiss() }.keyboardShortcut(.defaultAction).disabled(busy)
        }.interactiveDismissDisabled(busy)
    }

    private func perform(_ change: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true
        error = nil
        Task {
            do { try await change() }
            catch { self.error = (error as? MacLinkError)?.message ?? "保存失败，请确认 iCloud 状态和本机空间。" }
            busy = false
        }
    }
}
