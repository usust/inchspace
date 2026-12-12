import SwiftUI

struct XenDeviceEditor: View {
    @ObservedObject var store: XenStore
    let cluster: XenCluster
    let vm: XenRecord
    @Environment(\.dismiss) private var dismiss
    @State private var networkID = ""
    @State private var saving = false
    @State private var message: String?
    var body: some View {
        AppEditorSheet("添加虚拟网卡", subtitle: vm.name, width: AppTokens.sheetCompact) {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                Picker("网络", selection: $networkID) {
                    Text("选择网络").tag("")
                    ForEach(store.state(cluster.id).records[.network] ?? []) { network in Text(network.name).tag(network.id) }
                }
                Text("设备号与 MAC 地址由服务器分配。运行中的虚拟机将尝试连接新网卡。")
                    .font(.callout).foregroundStyle(.secondary)
                if let message { AppBanner(message, severity: .error) }
            }
            .padding([.horizontal, .bottom], AppTokens.compactMargin)
        } footer: {
            Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
            Button("添加") {
                guard let network = store.state(cluster.id).records[.network]?.first(where: { $0.id == networkID }) else { return }
                saving = true; store.error = nil
                Task {
                    await store.perform(cluster.id, title: "添加虚拟网卡", record: vm) { client, identity in
                        try await client.createVIF(vm, network: network, identity: identity)
                    }
                    saving = false
                    if store.error == nil { dismiss() } else { message = store.error }
                }
            }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(networkID.isEmpty || saving)
        }.interactiveDismissDisabled(saving)

        .task { await store.refresh(cluster.id, kind: .network) }
    }
}

struct XenNetworkEditor: View {
    @ObservedObject var store: XenStore
    let cluster: XenCluster
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var mtu = 1500
    @State private var saving = false
    @State private var message: String?
    var body: some View {
        AppEditorSheet("创建网络", subtitle: cluster.name, width: AppTokens.sheetCompact) {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                TextField("名称", text: $name)
                TextField("MTU", value: $mtu, format: .number)
                Text("创建资源池内部网络。物理接口、VLAN 和 Bond 配置仍受保护。")
                    .font(.callout).foregroundStyle(.secondary)
                if let message { AppBanner(message, severity: .error) }
            }
            .padding([.horizontal, .bottom], AppTokens.compactMargin)
        } footer: {
            Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
            Button("创建") {
                guard let pool = store.state(cluster.id).records[.pool]?.first else { return }
                saving = true; store.error = nil
                Task {
                    await store.perform(cluster.id, title: "创建网络", record: pool) { client, identity in
                        try await client.createNetwork(name: name, mtu: mtu, identity: identity)
                    }
                    await store.refresh(cluster.id, kind: .network)
                    saving = false
                    if store.error == nil { dismiss() } else { message = store.error }
                }
            }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }.interactiveDismissDisabled(saving)

    }
}
