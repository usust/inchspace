import SwiftUI

struct XenClusterEditor: View {
    @ObservedObject var store: XenStore
    @Environment(\.dismiss) private var dismiss
    @State private var cluster: XenCluster
    @State private var password = ""
    @State private var message: String?
    @State private var advanced = false
    private let isEditing: Bool
    let saved: (XenCluster) -> Void

    init(store: XenStore, cluster: XenCluster? = nil, saved: @escaping (XenCluster) -> Void) {
        self.store = store
        _cluster = State(initialValue: cluster ?? XenCluster(name: "", address: "https://"))
        isEditing = cluster != nil
        self.saved = saved
    }
    var body: some View {
        AppEditorSheet(isEditing ? "编辑 Xen 集群" : "添加 Xen 集群", subtitle: "XCP-ng / XenServer", width: AppTokens.sheetCompact) {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                Form {
                    TextField("名称", text: $cluster.name)
                    TextField("管理地址", text: $cluster.address, prompt: Text("https://192.168.1.10"))
                        .autocorrectionDisabled()
                    TextField("用户名", text: $cluster.username)
                    SecureField(isEditing ? "密码（留空保留）" : "密码", text: $password)
                    DisclosureGroup("高级选项", isExpanded: $advanced) {
                        Toggle("启动 inchspace 时连接", isOn: $cluster.connectsOnLaunch)
                        Toggle("断线后尝试重新连接", isOn: $cluster.reconnectsAutomatically)
                        Toggle("允许不受信任的服务器证书", isOn: $cluster.allowsUntrustedCertificate)
                        if cluster.allowsUntrustedCertificate {
                            Text("仅对此连接生效。请确认管理地址来自可信网络。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if cluster.address.lowercased().hasPrefix("http:") {
                        Text("HTTP 会以明文传输管理凭据。建议使用 HTTPS。")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
                if let message { AppBanner(message, severity: .error) }
            }
            .frame(minHeight: 290)
            .padding([.horizontal, .bottom], AppTokens.compactMargin)
        } footer: {
            Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            Button(isEditing ? "保存" : "添加并连接") {
                do {
                    try store.save(cluster, password: isEditing && password.isEmpty ? nil : password)
                    saved(cluster)
                    dismiss()
                } catch { message = error.localizedDescription }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(cluster.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (!isEditing && password.isEmpty))
        }

    }
}
