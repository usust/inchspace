import Foundation
import SwiftUI

struct NetworkHealthView: WorkspacePage {
    @ObservedObject var store: NetworkHealthStore
    @ObservedObject private var petSink: PetAlertSink
    @Environment(\.isEnabled) private var enabled
    @State private var sheet: Sheet?
    @State private var reviewed: NetworkProbeReview?
    @State private var clearing = false

    init(store: NetworkHealthStore, petSink: PetAlertSink? = nil) {
        self.store = store
        self.petSink = petSink ?? .shared
    }

    private enum Sheet: Identifiable {
        case confirm(automatic: Bool), settings(NetworkTarget? = nil)
        var id: String {
            switch self {
            case .confirm(let automatic): automatic ? "automatic" : "manual"
            case .settings(let target): target?.id.uuidString ?? "settings"
            }
        }
    }

    private var petEnabled: Bool { petSink.enabled.contains(.networkHealth) }
    private var canCheck: Bool {
        guard let path = store.path, !store.running, !store.reviewPending, !store.reconnecting else { return false }
        return store.enabledTargets.contains { path.connected || $0.group == .lan }
    }
    private var review: NetworkProbeReview {
        NetworkProbeReview(settings: store.settings, gateway: store.path?.gateway)
    }

    var pageContent: some View {
        ScrollViewReader { reader in
            AppPage(.dashboard) {
                overview.id("networkHealth.overview")
                groupCards
                targetList
                events
            }
            .task(id: store.revealID) {
                guard let request = store.revealID else { return }
                await Task.yield()
                guard !Task.isCancelled, store.revealID == request else { return }
                if let id = store.selection { reader.scrollTo(id, anchor: .top) }
                else { reader.scrollTo("networkHealth.overview", anchor: .top) }
            }
        }
        .appWindowToolbar(.networkHealth, subtitle: store.summary) {
            Button("桌宠提醒设置…", systemImage: "pawprint", action: openPet)
                .help("打开桌面宠物的网络异常与恢复设置")
            Button("检测设置…", systemImage: "slider.horizontal.3") { sheet = .settings() }
                .help("管理检测分组、检测频率和目标")
            Button(store.running ? "检测中" : store.reviewPending ? "等待复核" : "立即检测", systemImage: "arrow.clockwise", action: requestProbe)
                .appPrimaryToolbarAction().disabled(!canCheck)
                .help("检测所有启用的目标（⌘R）")
        }
        .appCommands {
            if enabled && sheet == nil && !clearing {
                if canCheck { AppCommand("立即检测", key: "r", action: requestProbe) }
                AppCommand("检测设置…") { sheet = .settings() }
            }
        }
        .preference(key: WorkspaceEditorPresented.self, value: sheet != nil || clearing)
        .sheet(item: $sheet) { item in
            switch item {
            case .settings(let target):
                NetworkHealthEditor(store: store, initialTarget: target) { settings in
                    reviewed = nil
                    store.save(settings)
                    sheet = nil
                }
            case .confirm(let automatic):
                NetworkProbeConfirmation(review: review, mode: automatic ? .automatic : .once) {
                    guard !store.enabledTargets.isEmpty, automatic || canCheck else { sheet = nil; return }
                    reviewed = review
                    sheet = nil
                    if automatic { store.setAutomatic(true) } else { store.checkNow() }
                } cancel: { sheet = nil }
            }
        }
        .alert("清空本次运行的网络事件？", isPresented: $clearing) {
            Button("取消", role: .cancel) {}
            Button("清空记录", role: .destructive, action: store.clearEvents)
        }
    }

    private func requestProbe() {
        guard canCheck, sheet == nil else { return }
        if store.automatic || review == reviewed { store.checkNow() }
        else { sheet = .confirm(automatic: false) }
    }

    private func openPet() {
        WorkspaceRoute.request(.desktopPet) { PetSettingsRequest.shared.query = PetAlertKind.networkHealth.title }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: AppTokens.rowGap) { connection; Spacer(minLength: 0); switches }
                VStack(alignment: .leading, spacing: AppTokens.inlineGap) { connection; switches }
            }
            if let path = store.path {
                DisclosureGroup("本机网络详情") {
                    Grid(alignment: .leading, horizontalSpacing: AppTokens.cardPadding, verticalSpacing: 6) {
                        pathField("网络接口", path.device)
                        pathField("IPv4", path.ipv4.joined(separator: "、"))
                        pathField("IPv6", path.ipv6.joined(separator: "、"))
                        pathField("默认网关", path.gateway ?? "无法确定唯一的局域网网关")
                        pathField("DNS", path.dns.joined(separator: "、"))
                        pathField("最近变化", store.pathChangedAt?.formatted(date: .abbreviated, time: .standard) ?? "—")
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                }.font(.callout)
            }
            if petEnabled && (!petSink.visible || !store.automatic) {
                HStack {
                    Text("显示网络气泡需要开启自动监测并将宠物放到桌面。")
                    if !petSink.visible { Button("桌宠设置…", action: openPet).buttonStyle(.link) }
                }.font(.callout).foregroundStyle(.secondary)
            }
            if store.reconnecting {
                Label("正在重新连接，网络稳定后会复核状态。", systemImage: "arrow.triangle.2.circlepath")
                    .font(.callout).foregroundStyle(.secondary)
            } else if store.enabledTargets.isEmpty {
                AppBanner("当前没有启用的检测目标。", severity: .info, actionTitle: "配置目标…") { sheet = .settings() }
            } else if store.path == nil {
                Text("正在读取本机网络路径，请稍候。")
                    .font(.callout).foregroundStyle(.secondary)
            } else if store.path?.connected == false && !store.enabledTargets.contains(where: { $0.group == .lan }) {
                Text("当前没有可用的上网路径。已启用的公网和外网目标需要联网后才能检测。")
                    .font(.callout).foregroundStyle(.secondary)
            } else if store.lastCheck == nil && !store.running && !store.automatic {
                Text("点「立即检测」核对地址并测一次。开启自动监测后，收起窗口也会继续检测。")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var connection: some View {
        HStack(spacing: AppTokens.inlineGap) {
            if let path = store.path {
                AppStatusBadge(path.connected ? "\(path.interface) 已连接" : "暂无上网路径",
                               severity: path.connected ? .success : .neutral)
            } else { AppStatusBadge("路径待确认", severity: .unknown) }
            if let date = store.lastCheck {
                Text("最近检测 \(date.formatted(date: .omitted, time: .standard))")
                    .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                    .help(date.formatted(date: .long, time: .standard))
            }
        }.fixedSize()
    }

    private var switches: some View {
        NetworkMonitoringControls(store: store, petSink: petSink) { sheet = .confirm(automatic: true) }
    }

    private func pathField(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(verbatim: value.isEmpty ? "未知" : value).textSelection(.enabled).privacySensitive()
        }
    }

    private var groupCards: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: AppTokens.rowGap) { cards }
            VStack(spacing: AppTokens.rowGap) { cards }
        }
    }

    private var cards: some View {
        ForEach(NetworkGroup.allCases) { group in
            let targets = store.enabledTargets.filter { $0.group == group }
            let title = store.settings.name(for: group)
            let status = store.status(for: group)
            let statusTitle = targets.count > 1 && status == .failed ? "目标均异常" : status.title
            let primary = store.overviewTarget(in: targets)
            let samples = primary.map { store.samples(for: $0.id) } ?? []
            let replies = targets.compactMap { store.samples(for: $0.id).last }
            let pending = targets.count - replies.count + replies.count(where: \.isInconclusive)
            Button {
                if let primary { store.reveal(primary.id) }
                else if !store.settings.isEnabled(group) { sheet = .settings() }
                else { addTarget(in: group) }
            } label: {
                VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                    HStack {
                        Label(title, systemImage: group.symbol).font(.headline).lineLimit(1).help(title)
                        Spacer(minLength: 0)
                        AppStatusBadge(statusTitle, severity: status.severity).fixedSize()
                    }
                    if let primary {
                        HStack(spacing: 8) {
                            Text(NetworkTrendStats.ms(samples.last?.milliseconds))
                                .font(.title.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                            Spacer(minLength: 0)
                            if samples.count > 1 {
                                NetworkTrendGraph(stats: NetworkTrendStats(samples), compact: true)
                                    .frame(maxWidth: 76, maxHeight: 30).accessibilityHidden(true)
                            }
                        }.frame(height: 32)
                        Text("\(primary.name) · \(primary.method.metric)")
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1).help(primary.name)
                        HStack {
                            if replies.isEmpty { Text("\(targets.count) 个检测目标") }
                            else if pending > 0 { Text("\(replies.count(where: \.success))/\(targets.count) 成功 · \(pending) 待确认") }
                            else { Text("\(replies.count(where: \.success))/\(targets.count) 个目标成功") }
                            Spacer()
                            Image(systemName: "chevron.forward").accessibilityHidden(true)
                        }.monospacedDigit().font(.caption).foregroundStyle(.secondary)
                    } else {
                        Label(store.settings.isEnabled(group) ? "添加目标…" : "编辑分组…", systemImage: "plus.circle")
                            .foregroundStyle(Color.accentColor).frame(height: 74)
                    }
                }
                .padding(AppTokens.cardPadding).frame(minWidth: 200, maxWidth: .infinity, alignment: .leading).appSurface()
            }
            .buttonStyle(AppCardButtonStyle())
            .accessibilityHint(targets.isEmpty ? "配置分组或添加目标" : "查看主要目标详情和趋势")
        }
    }

    private func addTarget(in group: NetworkGroup) {
        guard store.settings.targets.count < 24 else { sheet = .settings(); return }
        sheet = .settings(store.settings.newTarget(in: group))
    }

    private var targetList: some View {
        AppSection("检测目标") {
            Button("添加目标…", systemImage: "plus") { addTarget(in: .lan) }
                .disabled(store.settings.targets.count >= 24)
        } content: {
            if !store.settings.targets.isEmpty {
                VStack(spacing: 0) {
                    ForEach(store.settings.targets) { target in
                        if target.id != store.settings.targets.first?.id { Divider() }
                        targetRow(target).id(target.id)
                    }
                }.padding(.horizontal, AppTokens.rowGap).appSurface()
            }
        }
    }

    private func targetRow(_ target: NetworkTarget) -> some View {
        let samples = store.samples(for: target.id)
        let active = target.enabled && store.settings.isEnabled(target.group)
        let status = active ? store.status(for: target.id) : .paused
        let selected = store.selection == target.id
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: AppTokens.rowGap) {
                Button {
                    store.selection = selected ? nil : target.id
                } label: {
                    HStack(spacing: AppTokens.inlineGap) {
                        Image(systemName: selected ? "chevron.down" : "chevron.forward")
                            .font(.caption).foregroundStyle(.secondary).frame(width: 14)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: target.name).fontWeight(.medium).lineLimit(1).help(target.name)
                            Text(subtitle(for: target, expanded: selected))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            if active, let failure = samples.last?.failure {
                                Text(NetworkTrendStats.reason(failure)).font(.callout).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if active, let date = store.nextAllowedCheck(for: target) {
                                Text("服务限流，\(date.formatted(date: .abbreviated, time: .standard)) 后可重试。")
                                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 0)
                        Text(NetworkTrendStats.ms(samples.last?.milliseconds)).monospacedDigit().fixedSize()
                        AppStatusBadge(active ? status.title : "已停用", severity: status.severity).fixedSize()
                    }
                    .frame(minHeight: AppTokens.minRowHeight).padding(.vertical, 5).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityHint(selected ? "收起检测详情" : "展开检测详情和延迟趋势")
                .accessibilityAddTraits(selected ? .isSelected : [])
                Button("编辑 \(target.name)", systemImage: "pencil") { sheet = .settings(target) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("编辑检测目标")
            }
            if selected {
                NetworkTrendDetail(target: target, samples: samples, lastSuccess: store.lastSuccess(for: target.id),
                                   recentAverage: store.recentAverage(for: target.id))
                    .padding(.bottom, AppTokens.rowGap)
            }
        }
        .padding(.horizontal, 8)
        .background(selected ? Color.accentColor.opacity(0.06) : .clear, in: .rect(cornerRadius: AppTokens.radiusControl))
    }

    private func subtitle(for target: NetworkTarget, expanded: Bool) -> String {
        let group = store.settings.name(for: target.group)
        let method = target.method == .https ? "HTTPS" : "Ping"
        let destination = target.method == .gateway ? store.path?.gateway ?? "自动识别网关" : target.address
        return expanded ? "\(group) · \(method)" : "\(group) · \(method) · \(destination)"
    }

    private var events: some View {
        AppSection("最近网络事件") {
            if !store.events.isEmpty { Button("清空记录…") { clearing = true } }
        } content: {
            if store.events.isEmpty {
                Text("暂无异常记录。自动监测期间，最多保留本次运行的 50 条事件。")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(store.events) { event in
                        if store.events.first?.id != event.id { Divider() }
                        eventRow(event)
                    }
                }.padding(.horizontal, AppTokens.cardPadding).appSurface()
            }
        }
    }

    private func eventRow(_ event: NetworkHealthEvent) -> some View {
        let finished = event.end != nil
        let state = event.resolved ? "已恢复" : finished ? "已停止" : "持续中"
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(event.title).fontWeight(.medium)
                Spacer()
                AppStatusBadge(state, severity: event.resolved ? .success : finished ? .neutral : .warning).fixedSize()
            }
            Text(event.detail).font(.callout).foregroundStyle(.secondary)
            let start = event.start.formatted(date: .abbreviated, time: .standard)
            let end = event.end?.formatted(date: .abbreviated, time: .standard) ?? "现在"
            TimelineView(.periodic(from: .now, by: finished ? 86400 : 5)) { context in
                let duration = Duration.seconds(max(0, event.duration(at: context.date))).formatted(.time(pattern: .hourMinuteSecond))
                Text("\(event.group?.title ?? "本机") · \(start) 至 \(end) · 持续 \(duration)")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }.padding(.vertical, AppTokens.rowGap).accessibilityElement(children: .combine)
    }
}

struct NetworkMonitoringControls: View {
    @ObservedObject var store: NetworkHealthStore
    @ObservedObject var petSink: PetAlertSink
    let requestAutomatic: () -> Void

    var body: some View {
        HStack(spacing: AppTokens.cardPadding) {
            if store.paused && !store.automatic { Text("已暂停").foregroundStyle(.secondary).font(.callout) }
            Toggle(store.automatic ? "自动监测 · 每 \(store.settings.interval) 秒" : "自动监测", isOn: Binding(get: { store.automatic }, set: { value in
                if value { requestAutomatic() }
                else { store.setAutomatic(false) }
            }))
            .disabled(!store.automatic && store.enabledTargets.isEmpty)
            .help("每 \(store.settings.interval) 秒检测已启用的目标")
            Toggle("桌宠提醒", isOn: Binding(get: { petSink.enabled.contains(.networkHealth) }, set: { petSink.setEnabled(.networkHealth, $0) }))
                .accessibilityLabel("桌宠提醒").help("通过桌面宠物提醒网络异常与恢复")
        }.toggleStyle(.switch).controlSize(.small).fixedSize()
    }
}

extension NetworkGroup {
    var symbol: String {
        switch self {
        case .lan: "desktopcomputer"
        case .internet: "globe"
        case .external: "network"
        }
    }
}

private extension NetworkHealthStatus {
    var severity: AppSeverity {
        switch self {
        case .normal: .success
        case .slow, .partial, .recovering: .warning
        case .failed: .error
        case .checking: .inProgress
        case .paused: .neutral
        case .unknown, .unconfigured: .unknown
        }
    }
}
