import AppKit
import SwiftUI

struct MacCloudPanel: View {
    @ObservedObject var model: MacCloudModel
    let browse: (MacCloudPeer, MacCloudShare) -> Void
    let share: (MacCloudPeer, URL) -> Void
    let manage: () -> Void
    var network: () -> Void = {}
    let assist: (MacCloudPeer) -> Void

    var body: some View {
        AppSection("我的 Mac", action: {
            if model.enabled {
                Button("刷新设备", systemImage: "arrow.clockwise", action: model.refresh)
                    .labelStyle(.iconOnly).help("刷新 iCloud 设备和文件夹授权").disabled(model.connecting)
                Button("公网连接…", systemImage: "globe", action: network).disabled(model.snapshot == nil)
                Button("共享设置…", systemImage: "slider.horizontal.3", action: manage)
            }
        }) {
            if let message = model.message { AppBanner(message, severity: .warning) }
            if let failure = model.syncFailure { AppBanner(failure, severity: .warning) }
            if model.connecting {
                AppCard { HStack { ProgressView().controlSize(.small); Text("正在连接 iCloud 云盘…") } }
            } else if !model.enabled {
                AppCard {
                    VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                        HStack(spacing: AppTokens.rowGap) {
                            AppIconTile(symbol: "icloud", size: 44)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("让两台 Mac 自动找到彼此").font(.headline)
                                Text("在两台 Mac 上各开启一次，使用同一 Apple 账户的 iCloud 云盘即可互访。")
                                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Divider()
                        Text("云盘同步设备名称、局域网主机名、公钥和活动时间，并可传递加密的文件和私有中继配置。仅共享选定的文件夹，远程协助需单独同意。")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Button("开启我的 Mac", systemImage: "power", action: model.enable).buttonStyle(.borderedProminent)
                    }
                }
            } else if let state = model.snapshot {
                if let notice = state.syncNotice { AppBanner(notice, severity: .info) }
                AppCard {
                    VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                        HStack(spacing: AppTokens.rowGap) {
                            AppIconTile(symbol: "laptopcomputer", size: 32)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(state.name).font(.headline).lineLimit(1).truncationMode(.middle)
                                Text("本机 · \(state.keys.shortID)").font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("已共享 \(state.grants.count) 个文件夹").font(.callout).foregroundStyle(.secondary)
                        }
                        if model.syncFailure == nil, let health = state.syncHealth.lastError {
                            if let date = state.syncHealth.lastErrorAt {
                                Text("最近同步错误 · \(health) · \(date, style: .relative)")
                                    .font(.caption).foregroundStyle(.orange).lineLimit(2).help(health)
                            } else {
                                Text("最近同步错误 · \(health)")
                                    .font(.caption).foregroundStyle(.orange).lineLimit(2).help(health)
                            }
                        }
                    }
                }
                syncHealth(state.syncHealth)
                if state.peers.isEmpty {
                    AppCard {
                        AppListRow(symbol: "icloud.and.arrow.down", title: "正在等待另一台 Mac",
                                   subtitle: "在另一台 Mac 打开寸空间，开启「我的 Mac」。同步完成后，设备会自动出现在这里。") { EmptyView() }
                    }
                } else {
                    ForEach(state.peers) { peer in
                        peerCard(peer, sharedCount: state.grants.filter { $0.peer == peer.keys }.count)
                    }
                }
                HStack(spacing: AppTokens.inlineGap) {
                    if state.relay.mode == .local {
                        Label("仅局域网", systemImage: "network")
                    } else if state.relay.endpoint != nil {
                        Label(state.status.online ? "私有中继已连接" : "正在连接中继", systemImage: "globe")
                            .foregroundStyle(state.status.online ? Color.green : Color.secondary)
                    } else {
                        Label("异地协助和大文件传输需要私有中继。", systemImage: "globe")
                        Button("配置中继…", action: network).buttonStyle(.link)
                    }
                    Spacer(minLength: 0)
                }.font(.caption).foregroundStyle(.secondary)
                Text("两端需保持唤醒并运行寸空间。屏幕共享和键鼠控制需对方同意。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                HStack {
                    Button("重试", systemImage: "arrow.clockwise", action: model.refresh)
                    Button("关闭我的 Mac") { model.stop(disable: true) }
                }
            }
        }
    }

    private func peerCard(_ peer: MacCloudPeer, sharedCount: Int) -> some View {
        AppCard {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                HStack(spacing: AppTokens.rowGap) {
                    AppIconTile(symbol: "desktopcomputer", size: 44)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(peer.name).font(.headline).lineLimit(1).truncationMode(.middle)
                        Text(peer.keys.shortID).font(.caption.monospaced()).foregroundStyle(.secondary)
                        if let record = model.snapshot?.connections[peer.id] {
                            if let success = record.lastSuccess {
                                Text("上次连接 · \(record.path) · \(success, style: .relative)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if let failure = record.failureReason, let failedAt = record.lastFailure,
                               failedAt > (record.lastSuccess ?? .distantPast) {
                                Text("最近失败 · \(failure) · \(failedAt, style: .relative)")
                                    .font(.caption).foregroundStyle(.orange)
                                    .lineLimit(2).help(failure)
                            }
                        }
                    }
                    Spacer(minLength: 4)
                    TimelineView(.periodic(from: Date(), by: 60)) { timeline in
                        if model.snapshot?.status.peers.contains(peer.id) == true {
                            AppStatusBadge("在线", severity: .success, symbol: "circle.fill")
                        } else if timeline.date.timeIntervalSince(peer.seen) < 210 {
                            AppStatusBadge("最近活跃", severity: .success, symbol: "circle.fill")
                        } else {
                            Text("上次同步 \(peer.seen, style: .relative)前").font(.caption).foregroundStyle(.secondary)
                        }
                    }.help("根据对方上次更新的时间判断，云盘同步可能延迟。")
                }
                if peer.shares.isEmpty {
                    Text("对方暂未共享文件夹。请在对方的「我的 Mac」中找到本机，点「共享文件夹」。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(peer.shares) { folder in
                        HStack {
                            Image(systemName: "folder.fill").foregroundStyle(Color.accentColor)
                            Text(folder.name).lineLimit(1).truncationMode(.middle).help(folder.name)
                            Text(folder.writable ? "读写" : "只读").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("浏览文件", systemImage: "arrow.right", action: { browse(peer, folder) })
                                .buttonStyle(.borderedProminent).help("打开 \(folder.name)")
                        }
                    }
                }
                Divider()
                HStack(spacing: AppTokens.inlineGap) {
                    Button("共享文件夹…", systemImage: "folder.badge.plus") { selectFolder(for: peer) }
                    Spacer(minLength: 0)
                    if peer.localHost != nil {
                        Button("局域网屏幕共享…", systemImage: "rectangle.on.rectangle") { assist(peer) }
                            .help("需要两台 Mac 在同一局域网，并在对方单独开启屏幕共享")
                    }
                    if peer.supportsLive {
                        Button("远程协助…", systemImage: "cursorarrow.motionlines") { model.requestAssistance(peer) }
                            .buttonStyle(.borderedProminent).help("请求查看屏幕或远程控制，需对方在本机确认")
                    }
                }
                if sharedCount > 0 {
                    Text("已向对方共享 \(sharedCount) 项").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder private func syncHealth(_ health: MacCloudSyncHealth) -> some View {
        let upload: String = switch health.announcement {
        case .uploaded: "公告已上传"
        case .waiting: "公告等待上传"
        case .failed: "公告上传失败"
        case .unavailable: "本机存储可用"
        case .unknown: "公告状态未知"
        }
        HStack(spacing: AppTokens.inlineGap) {
            Label(upload, systemImage: health.announcement == .failed ? "exclamationmark.icloud" : "icloud")
                .help(health.announcementError ?? upload)
            if health.pendingRequests > 0 {
                Text("待处理 \(health.pendingRequests)")
            }
            if health.consecutiveFailures > 0 {
                Text("连续失败 \(health.consecutiveFailures) 次")
                    .foregroundStyle(health.isPersistentFailure ? Color.orange : .secondary)
            }
            if let success = health.lastSuccess {
                Text("最近同步 \(success, style: .relative)")
            }
            if !model.directoryEventsActive {
                Text("目录事件不可用，已退回定时检查")
                    .foregroundStyle(Color.orange)
            }
            Spacer(minLength: 0)
        }.font(.caption).foregroundStyle(.secondary)
    }

    private func selectFolder(for peer: MacCloudPeer) {
        let panel = NSOpenPanel()
        panel.title = "向 \(peer.name) 共享本机文件夹"
        panel.message = "下一步可选择只读或读写权限。"
        panel.prompt = "选择"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.resolvesAliases = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { share(peer, url) }
    }
}

struct MacCloudPermissionSheet: View {
    let model: MacCloudModel
    let peer: MacCloudPeer
    let url: URL
    @State private var writable = false
    @State private var saving = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AppEditorSheet("共享本机文件夹", subtitle: "与对方「我的 Mac」中的本机标识核对后再授权。", tool: .macLink) {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                LabeledContent("允许访问的 Mac", value: "\(peer.name) · \(peer.keys.shortID)").textSelection(.enabled)
                LabeledContent("文件夹", value: url.path).lineLimit(2).truncationMode(.middle).help(url.path)
                Picker("访问权限", selection: $writable) {
                    Text("只读").tag(false)
                    Text("读写").tag(true)
                }.pickerStyle(.segmented)
                Text(writable ? "对方可以浏览、下载、上传、新建、改名和永久删除文件或空文件夹。" : "对方可以浏览和下载此文件夹及子文件夹中的普通文件。")
                    .foregroundStyle(writable ? Color.orange : .secondary).font(.callout)
                if let error { AppBanner(error, severity: .error) }
            }.padding([.horizontal, .bottom], AppTokens.compactMargin).disabled(saving)
        } footer: {
            Button("取消", role: .cancel) { dismiss() }.disabled(saving)
            Button("确认共享") {
                saving = true
                Task {
                    do { try await model.share(url, writable: writable, with: peer); dismiss() }
                    catch { self.error = (error as? MacLinkError)?.message ?? "无法保存授权，请检查文件夹权限。" }
                    saving = false
                }
            }.buttonStyle(.borderedProminent).disabled(saving)
        }.interactiveDismissDisabled(saving)
    }
}

struct MacCloudSettingsSheet: View {
    @ObservedObject var model: MacCloudModel
    @Environment(\.dismiss) private var dismiss
    @State private var stopping = false

    var body: some View {
        AppEditorSheet("共享设置", subtitle: "停止共享后，对方不能再通过寸空间读取该文件夹。已下载的副本会保留。", tool: .macLink) {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                if let message = model.message { AppBanner(message, severity: .warning) }
                if let state = model.snapshot, !state.grants.isEmpty {
                    ScrollView {
                        VStack(spacing: AppTokens.rowGap) {
                            ForEach(state.grants) { grant in
                                AppListRow(symbol: "folder", title: grant.folder.name,
                                           subtitle: "\(grant.peerName) · \(grant.peer.shortID) · \(grant.folder.writable ? "读写" : "只读")") {
                                    Button("停止共享", role: .destructive) { model.revoke(grant) }
                                }
                            }
                        }
                    }.frame(height: min(252, CGFloat(state.grants.count) * 58))
                } else { Text("本机暂无可管理的共享文件夹。").foregroundStyle(.secondary) }
                Divider()
                Text("在此 Mac 关闭后，其他设备将无法通过「我的 Mac」访问本机。再次开启时会恢复同一账户下的授权。")
                    .font(.callout).foregroundStyle(.secondary)
            }.padding([.horizontal, .bottom], AppTokens.compactMargin)
        } footer: {
            Button("关闭我的 Mac…", role: .destructive) { stopping = true }
            Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
        }
        .alert("在本机关闭互联？", isPresented: $stopping) {
            Button("取消", role: .cancel) {}
            Button("关闭互联", role: .destructive) { model.stop(disable: true); dismiss() }
        }
    }
}
