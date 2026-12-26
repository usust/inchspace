import AppKit
import SwiftUI

struct MacSharingGuide: View {
    let addresses: [String]
    let openSettings: () -> Void
    let copy: (String) -> Void
    @State private var selection: Service = .files
    @State private var showKeys = false
    @State private var fingerprints: [String]?

    private enum Service: String, CaseIterable {
        case files = "文件共享", login = "远程登录", screen = "屏幕共享"

        var details: String {
            switch self {
            case .files: "在「文件共享」中添加文件夹，为指定用户选择「只读」或「读与写」。在另一台 Mac 点「在访达打开」，用获准的账户登录。"
            case .login: "在「远程登录」中只允许指定账户。此权限也允许 SSH 终端登录。另一台 Mac 可添加该账户，在寸空间双栏传输和编辑文件。"
            case .screen: "只允许可信用户访问本机，或按需接受屏幕共享请求。远程协助结束后断开会话，临时开启的共享请在系统设置中关闭。"
            }
        }
    }

    var body: some View {
        AppSection("手动连接与系统共享", action: {
            Button("打开共享设置…", systemImage: "gearshape", action: openSettings)
                .help("打开「系统设置 → 通用 → 共享」，由你选择服务和用户")
        }) {
            AppCard {
                VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                    if let preferred = addresses.first {
                        HStack(spacing: AppTokens.inlineGap) {
                            Text("本机地址").foregroundStyle(.secondary)
                            Text(preferred).font(.body.monospaced()).textSelection(.enabled)
                                .lineLimit(1).truncationMode(.middle).help(preferred)
                            Spacer(minLength: 0)
                            Button("复制地址", systemImage: "doc.on.doc") { copy(preferred) }
                            if addresses.count > 1 {
                                Menu("其他地址") {
                                    ForEach(addresses.dropFirst(), id: \.self) { address in
                                        Button(address) { copy(address) }
                                    }
                                }.fixedSize().help("复制当前网络接口的 IP 地址")
                            }
                        }
                    } else {
                        Text("暂未获取本机地址，请在系统共享设置中查看。").foregroundStyle(.secondary)
                    }
                    Divider()
                    Picker("共享方式", selection: $selection) {
                        ForEach(Service.allCases, id: \.self) { service in Text(service.rawValue).tag(service) }
                    }.pickerStyle(.segmented).labelsHidden()
                    Text(selection.details).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if selection == .login {
                        DisclosureGroup("查看本机短用户名和 SSH 主机指纹", isExpanded: $showKeys) {
                            VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                                Text("当前账户  \(NSUserName())").font(.callout.monospaced())
                                if let fingerprints {
                                    if fingerprints.isEmpty {
                                        Text("未找到本机主机公钥。请检查远程登录，待首次连接时再展开核对。")
                                    } else {
                                        ForEach(fingerprints, id: \.self) { value in Text(value).font(.caption.monospaced()) }
                                        Text("另一台 Mac 上的验证窗口应显示相同算法和指纹。若不同，请取消连接。")
                                    }
                                } else { ProgressView().controlSize(.small) }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                            .textSelection(.enabled).font(.callout).privacySensitive()
                        }
                        .task(id: showKeys) {
                            fingerprints = nil
                            guard showKeys else { return }
                            let values = await MacLinkLocal.fingerprints()
                            if !Task.isCancelled { fingerprints = values }
                        }
                    }
                }
            }
            Text("以上开关适用于手动连接，切换说明不会开启共享。「我的 Mac」传输文件无需开启这些系统服务。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onChange(of: selection) { _, _ in showKeys = false }
    }
}
