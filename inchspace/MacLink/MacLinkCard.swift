import SwiftUI

struct MacLinkCard: View {
    enum Action {
        case edit, copyAddress, addLogin, remove, files, screen
        case remote(Server, String?)
    }

    let device: MacLinkDevice
    let logins: [Server]
    let isLocal: Bool
    let opening: Bool
    let action: (Action) -> Void

    var body: some View {
        if device.requiresMigration {
            AppCard {
                VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                    Label(device.title, systemImage: "exclamationmark.triangle").font(.headline).lineLimit(1)
                    Text("旧版地址已停用。请改用「我的 Mac」，或编辑设备并重新填写内网地址。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("编辑 Mac…", systemImage: "pencil") { action(.edit) }
                        Button("移除设备…", systemImage: "trash", role: .destructive) { action(.remove) }
                    }.disabled(opening)
                }
            }
        } else {
            manualCard
        }
    }

    private var manualCard: some View {
        AppCard {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                HStack(spacing: AppTokens.rowGap) {
                    AppIconTile(symbol: "desktopcomputer", size: 44)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: AppTokens.inlineGap) {
                            Text(device.name.isEmpty ? "远程 Mac" : device.name).font(.headline).lineLimit(1).truncationMode(.middle)
                            if let port = device.publicSSHPort {
                                AppStatusBadge("公网 SSH · \(port)", severity: .info, symbol: "globe").fixedSize()
                            }
                        }
                        Text(device.host).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                            .lineLimit(2).truncationMode(.middle).help(device.host)
                        if device.allowsSystemSharing && !device.share.isEmpty {
                            Text("访达共享 · \(device.share)").font(.callout).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    Menu("设备操作", systemImage: "ellipsis.circle") {
                        Button("编辑 Mac…", systemImage: "pencil") { action(.edit) }
                        Button("复制地址", systemImage: "doc.on.doc") { action(.copyAddress) }
                        Button("添加 Mac 登录…", systemImage: "person.badge.plus") { action(.addLogin) }.disabled(isLocal)
                        Divider()
                        Button("移除设备…", systemImage: "trash", role: .destructive) { action(.remove) }
                    }.labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("管理\(device.title)").disabled(opening)
                }
                if isLocal {
                    Label("此地址现在指向本机，请编辑设备地址。", systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange)
                } else if !logins.isEmpty {
                    let account = logins.count == 1 ? "\(logins[0].user) · 端口 \(logins[0].port)" : "\(logins.count) 个账户"
                    Text("远程文件 · \(account) · 按 SSH 权限访问，不受访达共享范围限制。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack(spacing: AppTokens.inlineGap) {
                    if device.allowsSystemSharing {
                        Button("在访达打开", systemImage: "folder") { action(.files) }
                            .help("通过系统文件共享访问此 Mac 的共享文件夹")
                    }
                    if logins.isEmpty {
                        Button("配置远程文件…", systemImage: "rectangle.split.2x1") { action(.addLogin) }
                            .help("添加远程登录账户，在寸空间浏览并传输文件")
                    } else if logins.count == 1, let login = logins.first {
                        Menu { directories(login) } label: {
                            Label("远程文件", systemImage: "rectangle.split.2x1")
                        } primaryAction: { action(.remote(login, "~")) }
                        .menuStyle(.button).fixedSize().help("打开 \(login.user) 的个人目录，或选择其他位置")
                    } else {
                        Menu("远程文件", systemImage: "rectangle.split.2x1") {
                            ForEach(logins) { login in
                                Section("\(login.name) · \(login.user) · 端口 \(login.port)") { directories(login) }
                            }
                        }.fixedSize().help("选择远程登录账户和起始目录")
                    }
                    Spacer(minLength: 0)
                    if device.allowsSystemSharing {
                        Button("屏幕共享…", systemImage: "rectangle.on.rectangle") { action(.screen) }
                            .help("在系统「屏幕共享」中请求远程协助")
                    } else {
                        Text("公网连接仅提供远程文件功能").font(.caption).foregroundStyle(.secondary)
                    }
                }.buttonStyle(.bordered).disabled(isLocal || opening)
            }
        }
    }

    @ViewBuilder private func directories(_ login: Server) -> some View {
        Button("个人目录", systemImage: "house") { action(.remote(login, "~")) }
        Button("下载文件夹", systemImage: "arrow.down.circle") { action(.remote(login, "~/Downloads")) }
        Button("上次访问的位置", systemImage: "clock") { action(.remote(login, nil)) }
    }
}
