import SwiftUI
import UniformTypeIdentifiers

nonisolated enum PetSettingsTab: String, CaseIterable {
    case alerts = "提醒", shortcuts = "快捷操作", focus = "专注与休息", appearance = "外观与声音", general = "通用"
}

nonisolated enum PetAlertGroup: String, CaseIterable {
    case schedule = "日历与提醒事项", files = "文件与整理", clipboard = "更多剪贴板识别"
    case system = "系统状态", devices = "设备与连接", tasks = "寸空间工具", developer = "开发与服务"
    case ai = "AI 与 Codex", messages = "快捷指令消息"
    case shortcuts = "主动操作", focus = "专注与计时", wellness = "日常陪伴"
    case character = "角色与个性", ambience = "宠物动作", outfit = "天气与节日"

    static let frequent: [PetAlertKind] = [.downloads, .screenshots, .clipboard]

    var tab: PetSettingsTab {
        switch self {
        case .shortcuts: .shortcuts
        case .focus, .wellness: .focus
        case .character, .ambience, .outfit: .appearance
        default: .alerts
        }
    }

    var kinds: [PetAlertKind] {
        switch self {
        case .schedule: [.calendar, .reminders]
        case .files: [.duplicates, .screenshotClutter, .desktopClutter, .downloadBacklog, .largeDownloads]
        case .clipboard: [.qr, .multiline, .code]
        case .system: [.battery, .unplugged, .disk, .externalSpace, .cpu, .memory, .thermal]
        case .devices: [.volume, .network, .wifiRestored, .headphones, .headphoneBattery, .microphone, .camera, .display]
        case .tasks: [.runner, .terminal, .fileSync, .autoArchive, .remoteFiles, .transferProgress, .transferNearEnd, .servers, .sshRecovered, .xen, .updates]
        case .developer: [.serviceReady, .portConflict, .dependencyInstall, .pythonReady, .docker, .git, .githubActions]
        case .ai: [.aiChat, .aiApproval, .aiActivity, .codex]
        case .messages: [.wechat, .qq, .feishu, .messages]
        case .shortcuts: [.drop, .manual]
        case .focus: [.focus, .countdown, .workSummary]
        case .wellness: [.breakTime, .water, .eyes, .stretch, .morning, .lateNight]
        case .character: [.nickname, .personality, .dailyPet, .customPet]
        case .ambience: [.petting, .multiTap, .randomIdle, .walk, .dock, .music, .idle, .night]
        case .outfit: [.weatherRain, .weatherSun, .christmas, .springFestival, .birthday]
        }
    }

    var symbol: String {
        switch self {
        case .schedule: "calendar"
        case .files: "folder"
        case .clipboard: "clipboard"
        case .system: "macbook"
        case .devices: "headphones"
        case .tasks: "square.grid.2x2"
        case .developer: "terminal"
        case .ai: "sparkles"
        case .messages: "bubble.left.and.bubble.right"
        case .shortcuts: "hand.tap"
        case .focus: "timer"
        case .wellness: "heart"
        case .character, .ambience: "pawprint"
        case .outfit: "sun.max"
        }
    }
}

struct PetAlertSettings: View {
    @ObservedObject var sink: PetAlertSink
    @ObservedObject var mail: PetMailAlerts
    var tab = PetSettingsTab.alerts
    @State private var expanded = Set<PetAlertGroup>()
    @State private var showsExclusions = false
    @State private var error: String?
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.sectionGap) {
            switch tab {
            case .alerts: alertSections
            case .shortcuts:
                groupCard(.shortcuts)
                PetShortcutSettings(sink: sink)
            case .focus:
                groupCard(.focus)
                groupCard(.wellness)
            case .appearance: groupsCard("个性与互动")
            case .general:
                PetPresetSettings(sink: sink, mail: mail)
                AppSection("气泡与免打扰") { preferences }
            }
        }
        .sheet(isPresented: $showsExclusions) { PetExcludedApps(sink: sink) }
        .alert("无法选择文件夹", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("知道了", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    static func search(_ key: String) -> (kinds: [PetAlertKind], mail: Bool) {
        guard !key.isEmpty else { return (PetAlertGroup.frequent, true) }
        let mail = [PetMailSettings.title, "Apple Mail", "iCloud", "Outlook", "邮箱"].contains {
            $0.localizedCaseInsensitiveContains(key)
        }
        let kinds = PetAlertKind.allCases.filter { kind in
            if kind.title.localizedCaseInsensitiveContains(key) || kind.hint.localizedCaseInsensitiveContains(key) { return true }
            switch kind {
            case .drop: return PetDropAction.allCases.contains { $0.rawValue.localizedCaseInsensitiveContains(key) }
            case .clipboard: return PetClipboardType.allCases.contains { $0.rawValue.localizedCaseInsensitiveContains(key) }
            default: return false
            }
        }
        return (kinds, mail)
    }

    @ViewBuilder private var alertSections: some View {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let (found, mailMatch) = Self.search(key)
        AppSection(key.isEmpty ? "常用提醒" : "搜索结果", action: {
            HStack {
                if key.isEmpty { Text(stateText).font(.callout).foregroundStyle(.secondary).lineLimit(1) }
                TextField("搜索全部功能", text: $query).textFieldStyle(.roundedBorder).frame(width: 136)
                if !query.isEmpty { Button("清除", systemImage: "xmark.circle.fill") { query = "" }.labelStyle(.iconOnly).buttonStyle(.plain) }
            }
        }) {
            AppCard {
                VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                    rows(found)
                    if mailMatch {
                        if !found.isEmpty { Divider() }
                        PetMailSettings(alerts: mail, quiet: sink.quiet || sink.focused)
                    } else if found.isEmpty {
                        Text("没有匹配的功能").foregroundStyle(.secondary).frame(maxWidth: .infinity)
                    }
                }
            }
        }
        if key.isEmpty { groupsCard("更多提醒") }
    }

    private func groupCard(_ group: PetAlertGroup) -> some View {
        AppSection(group.rawValue) {
            AppCard { VStack(alignment: .leading, spacing: AppTokens.rowGap) { rows(group.kinds) } }
        }
    }

    private func groupsCard(_ title: String) -> some View {
        let groups = PetAlertGroup.allCases.filter { $0.tab == tab }
        return AppSection(title) {
            AppCard {
                VStack(spacing: AppTokens.inlineGap) {
                    ForEach(groups, id: \.self) { group in
                        if group != groups.first { Divider() }
                        section(group)
                    }
                }
            }
        }
    }

    private var stateText: String {
        if !sink.visible { return "放到桌面后开始提醒" }
        if sink.quiet { return "免打扰中" }
        if sink.focused { return "专注中" }
        return "已开启 \(sink.enabled.count + (mail.isEnabled ? 1 : 0)) 项"
    }

    private func section(_ group: PetAlertGroup) -> some View {
        let count = sink.enabled.intersection(group.kinds).count
        let needsSetup = group.kinds.contains { sink.statuses[$0] != nil }
        return VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            Button {
                if expanded.contains(group) { expanded.remove(group) } else { expanded.insert(group) }
            } label: {
                HStack(spacing: AppTokens.rowGap) {
                    AppIconTile(symbol: group.symbol)
                    Text(group.rawValue).font(.headline)
                    Spacer()
                    if needsSetup { Image(systemName: "info.circle").foregroundStyle(.orange).accessibilityLabel("请查看状态") }
                    Text("\(count) / \(group.kinds.count)").monospacedDigit().foregroundStyle(.secondary)
                    Image(systemName: "chevron.right").font(.callout.weight(.medium)).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(expanded.contains(group) ? 90 : 0))
                }.frame(minHeight: AppTokens.minRowHeight).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityValue(expanded.contains(group) ? "已展开" : "已收起")
            if expanded.contains(group) {
                if group == .messages {
                    Text("在「快捷指令」中添加「让桌面宠物显示消息」，指定来源和摘要。需要由你已有的自动化传入消息，寸空间无法读取其他应用的系统通知。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button("打开快捷指令") {
                        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.shortcuts") {
                            NSWorkspace.shared.open(app)
                        }
                    }
                }
                VStack(alignment: .leading, spacing: AppTokens.rowGap) { rows(group.kinds) }
                    .padding(.leading, AppTokens.cardPadding).padding(.vertical, AppTokens.inlineGap)
            }
        }
    }

    @ViewBuilder private func rows(_ kinds: [PetAlertKind]) -> some View {
        ForEach(kinds, id: \.self) { kind in
            if kind != kinds.first { Divider() }
            HStack(spacing: AppTokens.rowGap) {
                AppIconTile(symbol: kind.symbol)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(kind.title).font(.headline)
                        if sink.enabled.contains(kind) {
                            Text(sink.stateText(for: kind)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text(kind.hint).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let message = sink.statuses[kind] {
                        HStack {
                            Text(message).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                            Button("重试") { sink.restart(kind) }.buttonStyle(.link)
                        }
                    }
                    if sink.enabled.contains(kind) { options(kind) }
                }
                Spacer(minLength: 4)
                Toggle(kind.title, isOn: Binding(get: { sink.enabled.contains(kind) }, set: { sink.setEnabled(kind, $0) }))
                    .labelsHidden().toggleStyle(.switch).accessibilityIdentifier("desktopPet.alerts.\(kind.rawValue)")
            }.frame(minHeight: AppTokens.minRowHeight)
        }
    }

    @ViewBuilder private func options(_ kind: PetAlertKind) -> some View {
        if let source = kind.petFolder, source != .desktopClutter {
            let folder = try? sink.folder(source)
            HStack(spacing: AppTokens.inlineGap) {
                Image(systemName: "folder").foregroundStyle(.secondary)
                Text(folder.map(folderName) ?? "位置不可用").lineLimit(1).help(folder?.path ?? "")
                Button("选择文件夹…") { chooseFolder(source) }.buttonStyle(.link)
                if sink.hasFolder(source) {
                    Button("恢复默认") { try? sink.setFolder(nil, for: source) }.buttonStyle(.link)
                }
            }.font(.callout)
        }
        switch kind {
        case .drop: PetDropOptions(sink: sink)
        case .screenshotClutter, .desktopClutter, .downloadBacklog, .largeDownloads:
            PetFolderLimitOptions(kind: kind, sink: sink)
        case .clipboard, .qr, .code, .multiline, .manual:
            if kind == .clipboard { PetClipboardOptions(sink: sink) }
            Button("排除应用…（\(sink.excludedApps.count)）") { showsExclusions = true }.buttonStyle(.link).font(.callout)
        case .servers, .git, .githubActions, .docker, .serviceReady, .portConflict, .dependencyInstall, .pythonReady:
            PetDeveloperOptions(kind: kind, sink: sink)
        case .nickname, .personality, .dailyPet, .customPet, .petting, .multiTap, .randomIdle, .weatherRain, .weatherSun, .christmas, .springFestival, .birthday:
            PetStyleOptions(kind: kind, sink: sink)
        case .dock:
            Toggle("跟随前台窗口边缘（需辅助功能权限）", isOn: $sink.options.dockToWindow).font(.callout)
            if sink.options.dockToWindow, !AXIsProcessTrusted(),
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                Link("打开辅助功能设置", destination: url).font(.callout)
            }
        case .focus, .countdown:
            PetTimerOptions(sink: sink, clock: sink.companion, kind: kind)
        case .eyes: interval($sink.options.eyeMinutes)
        case .water: interval($sink.options.waterMinutes)
        case .stretch: interval($sink.options.stretchMinutes)
        case .breakTime:
            Stepper("每 \(sink.breakMinutes) 分钟", value: $sink.breakMinutes, in: 5...180, step: 5).fixedSize()
        default: EmptyView()
        }
    }

    private func interval(_ minutes: Binding<Int>) -> some View {
        Stepper("每 \(minutes.wrappedValue) 分钟", value: minutes, in: 5...180, step: 5).fixedSize()
    }

    private func folderName(_ url: URL) -> String {
        if url.path == URL.downloadsDirectory.path { return "下载" }
        if url.path == URL.desktopDirectory.path { return "桌面" }
        return url.lastPathComponent
    }

    private func chooseFolder(_ kind: PetAlertKind) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = kind == .downloads ? "选择浏览器保存下载文件的位置。" : "请选择 Mac 截图实际保存的位置。"
        panel.prompt = "选择"
        panel.directoryURL = try? sink.folder(kind)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do { try sink.setFolder(url, for: kind) } catch { self.error = error.localizedDescription }
        }
    }

    private var preferences: some View {
        AppCard {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                HStack {
                    Text("气泡停留时间")
                    Spacer()
                    Stepper("\(sink.seconds) 秒", value: $sink.seconds, in: 3...60).monospacedDigit().fixedSize()
                }
                Divider()
                PetSettingToggle("优先显示会议、到期事项和重要故障", isOn: $sink.options.prioritize)
                PetSettingToggle("合并下载完成提醒", isOn: $sink.options.merge)
                PetSettingToggle("合并截图提醒", isOn: $sink.options.mergeScreenshots)
                PetSettingToggle("按账户合并同时到达的邮件", isOn: $sink.options.mergeMail)
                PetSettingToggle("在宠物旁标记错过的提醒", isOn: $sink.options.keepMissed)
                if sink.options.keepMissed {
                    Text("点击圆点查看最近 10 分钟内超时的 8 条提醒。仅留在内存中，跳过剪贴板、手动操作和已关闭的提醒。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if !sink.missed.isEmpty { Button("清空错过的提醒") { sink.clearMissed() } }
                }
                PetSettingToggle("隐私模式 · 只显示图标", isOn: $sink.options.privateMode)
                Divider()
                HStack {
                    Text("临时静音")
                    Spacer()
                    if let end = sink.mutedUntil {
                        Text("至 \(end.formatted(date: .omitted, time: .shortened))").foregroundStyle(.secondary)
                        Button("取消静音") { sink.mute(until: nil) }
                    } else {
                        Menu("静音时长") {
                            ForEach(PetMuteDuration.allCases, id: \.self) { value in
                                Button(value.rawValue) { sink.mute(until: value.end()) }
                            }
                        }.fixedSize()
                    }
                }
                HStack {
                    Text("全屏时暂停提醒")
                    Spacer()
                    Toggle("全屏时暂停提醒", isOn: $sink.schedule.fullScreen).labelsHidden()
                }
                Divider()
                HStack {
                    Text("定时免打扰")
                    Spacer()
                    Toggle("定时免打扰", isOn: $sink.schedule.enabled).labelsHidden()
                }
                if sink.schedule.enabled {
                    HStack {
                        DatePicker("开始", selection: time($sink.schedule.start), displayedComponents: .hourAndMinute)
                        DatePicker("结束", selection: time($sink.schedule.end), displayedComponents: .hourAndMinute)
                        if sink.schedule.start >= sink.schedule.end {
                            Text(sink.schedule.start == sink.schedule.end ? "全天" : "次日").foregroundStyle(.secondary)
                        }
                    }
                }
                Text("免打扰期间跳过新提醒。收起宠物会停止监听，保留开关设置。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.toggleStyle(.switch)
        }
    }

    private func time(_ value: Binding<Int>) -> Binding<Date> {
        Binding(get: {
            Calendar.current.date(bySettingHour: value.wrappedValue / 60, minute: value.wrappedValue % 60,
                                  second: 0, of: Date()) ?? Date()
        }, set: { date in
            let components = Calendar.current.dateComponents([.hour, .minute], from: date)
            value.wrappedValue = (components.hour ?? 0) * 60 + (components.minute ?? 0)
        })
    }
}

private struct PetExcludedApps: View {
    @ObservedObject var sink: PetAlertSink
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            Text("排除应用").font(.title2.bold())
            Text("跳过常见密码管理器、安全输入和标记为私密的内容。其他应用按复制时的前台应用或剪贴板提供的来源判断。敏感内容可能无法全部识别。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            List(sink.excludedApps.sorted(), id: \.self) { identifier in
                HStack {
                    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 28, height: 28)
                        Text(url.deletingPathExtension().lastPathComponent)
                    } else { Text(identifier) }
                    Spacer()
                    Button("移除", systemImage: "minus.circle") { _ = sink.excludedApps.remove(identifier) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("从排除名单移除")
                }.help(identifier)
            }.frame(height: 220).overlay {
                if sink.excludedApps.isEmpty { Text("尚未额外排除应用").foregroundStyle(.secondary) }
            }
            HStack {
                Button("添加应用…", action: select)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(AppTokens.compactMargin).frame(width: AppTokens.sheetCompact)
    }

    private func select() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = true
        panel.directoryURL = .applicationDirectory
        panel.prompt = "排除"
        panel.begin { response in
            guard response == .OK else { return }
            sink.excludedApps.formUnion(panel.urls.compactMap { Bundle(url: $0)?.bundleIdentifier })
        }
    }
}
