import SwiftUI

struct MacLinkEditor: View {
    @ObservedObject var store: MacLinkStore
    let editing: Bool
    let findNearby: Bool
    let localHost: String?
    let localAddresses: [String]
    @State private var draft: MacLinkForm
    @StateObject private var discovery = MacDiscovery()
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?

    init(store: MacLinkStore, draft: MacLinkDevice, editing: Bool, findNearby: Bool, localHost: String?,
         localAddresses: [String], internet: Bool = false) {
        self.store = store
        _draft = State(initialValue: MacLinkForm(draft, internet: internet))
        self.editing = editing
        self.findNearby = findNearby
        self.localHost = localHost
        self.localAddresses = localAddresses
    }

    private var subtitle: String {
        switch draft.route {
        case .local: "在同一网络或可信 VPN 中，核对另一台 Mac 的内网地址。"
        case .publicSSH: "通过已有的 SSH 入口双向传输文件。此模式不提供访达和屏幕共享。"
        }
    }

    var body: some View {
        AppEditorSheet(editing ? "编辑 Mac" : "添加 Mac", subtitle: subtitle, tool: .macLink) {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                Picker("连接方式", selection: $draft.route) {
                    ForEach(MacLinkForm.Route.allCases, id: \.self) { route in Text(route.rawValue).tag(route) }
                }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: .infinity)
                if draft.route == .local && !editing { nearby }
                if draft.requiresMigration {
                    AppBanner("旧版地址已停用。请改用「我的 Mac」，或核对并填写新的设备地址。", severity: .info)
                }
                fields
                if let error { AppBanner(error, severity: .error) }
            }.padding([.horizontal, .bottom], AppTokens.compactMargin)
        } footer: {
            Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            Button(editing ? "保存更改" : "保存设备", action: save)
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(draft.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .onAppear { if findNearby && draft.route == .local { discovery.start(localHost: localHost) } }
        .onDisappear { discovery.stop() }
        .onChange(of: draft.route) { _, _ in discovery.stop() }
        .onChange(of: draft) { _, _ in error = nil }
    }

    @ViewBuilder private var fields: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
            switch draft.route {
            case .local:
                GridRow {
                    Text("主机名或 IP")
                    TextField("例如 studio.local 或 192.168.1.8", text: $draft.localHost)
                }
            case .publicSSH:
                GridRow {
                    Text("域名或 IP")
                    TextField("例如 home.example.com，不含端口", text: $draft.publicHost)
                }
                GridRow {
                    Text("SSH 端口")
                    TextField("1–65535", text: $draft.port).frame(width: 96)
                }
            }
            GridRow {
                Text("设备名称")
                TextField("可选，例如书房的 Mac", text: $draft.name)
            }
            if draft.route != .publicSSH {
                GridRow {
                    Text("访达共享名")
                    TextField("可选，留空时由访达选择共享卷", text: $draft.share)
                }
            }
        }.textFieldStyle(.roundedBorder)
        Group {
            switch draft.route {
            case .local: Text("只填共享文件夹的名称，例如「工作资料」。双栏传输和屏幕共享分别使用独立的权限。")
            case .publicSSH: Text("对方的远程登录须已能从外网访问。建议使用 SSH 密钥，首次连接请核对主机指纹。请勿将文件共享或屏幕共享端口直接开放到公网。")
            }
        }.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var nearby: some View {
        HStack {
            if discovery.searching {
                ProgressView().controlSize(.small)
                Text("正在查找附近的共享服务…").font(.callout)
                Spacer()
                Button("停止查找") { discovery.stop() }
            } else {
                Button("查找附近设备", systemImage: "bonjour") { discovery.start(localHost: localHost) }
                Text("两台 Mac 使用同一 Apple 账户时，可直接使用「我的 Mac」。")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        if let message = discovery.message {
            Text(message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        if !discovery.results.isEmpty {
            ScrollView {
                VStack(spacing: AppTokens.inlineGap) {
                    ForEach(discovery.results) { item in
                        let saved = store.devices.contains { $0.host == item.host && $0.publicSSHPort == nil }
                        HStack(spacing: AppTokens.rowGap) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.name).font(.headline).lineLimit(1)
                                Text(item.host).font(.callout.monospaced()).textSelection(.enabled)
                                    .lineLimit(1).truncationMode(.middle).help(item.host)
                                Text(item.serviceSummary).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(saved ? "已添加" : "填入地址") {
                                discovery.stop()
                                draft.localHost = item.host
                                if draft.name.isEmpty && item.name != item.host { draft.name = item.name }
                            }.disabled(saved)
                        }
                    }
                }.padding(AppTokens.rowGap)
            }.frame(height: 128).background(AppTokens.surfaceInset, in: .rect(cornerRadius: AppTokens.radiusControl))
            Text("附近结果也可能来自其他设备，请在保存前核对主机名。").font(.caption).foregroundStyle(.secondary)
        }
        Divider()
    }

    private func save() {
        do {
            let device = try draft.device()
            guard !localAddresses.contains(device.host) else { throw MacLinkError("这是本机地址，请填写另一台 Mac 的地址。") }
            try store.save(device)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
