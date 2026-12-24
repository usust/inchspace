import SwiftUI

enum PetMuteDuration: String, CaseIterable {
    case quarter = "15 分钟", hour = "1 小时", tomorrow = "到明天早上 8 点"
    func end(now: Date = Date(), calendar: Calendar = .current) -> Date {
        switch self {
        case .quarter: return now.addingTimeInterval(900)
        case .hour: return now.addingTimeInterval(3600)
        case .tomorrow:
            let day = calendar.date(byAdding: .day, value: 1, to: now) ?? now.addingTimeInterval(86400)
            return calendar.date(bySettingHour: 8, minute: 0, second: 0, of: day) ?? day
        }
    }
}

extension PetAlertSink {
    func stateText(for kind: PetAlertKind) -> String {
        guard isEnabled(kind) else { return enabled.contains(kind) ? "待放到桌面" : "已关闭" }
        if quiet { return "免打扰中" }
        if statuses[kind] != nil { return "请查看状态" }
        switch kind {
        case .networkHealth: return networkAlerts?.monitoring == true ? "等待事件" : "待开启自动监测"
        case .clipboard: return PetClipboardType.allCases.contains(where: allows) ? "已开启" : "待选择识别内容"
        case .drop: return PetDropAction.allCases.contains(where: allows) ? "已开启" : "待选择拖放操作"
        case .dock where options.dockToWindow && !AXIsProcessTrusted(): return "跟随待授权"
        case .birthday: return style.birthday == nil ? "待设置日期" : "已开启"
        case .focus, .countdown: return companion.sessions[kind] == nil ? "待开始" : "计时中"
        case .wechat, .qq, .feishu, .messages: return "等待快捷指令"
        case .weatherSun, .weatherRain: return style.place == nil ? "待选择城市" : "已开启"
        case .customPet: return style.selected == nil ? "待导入" : "已开启"
        case .githubActions, .docker, .git: return PetDeveloperTarget.load(kind, defaults: defaults) == nil ? "待配置" : "已开启"
        case .terminal, .runner, .xen, .fileSync, .aiChat, .transferProgress, .aiActivity, .remoteFiles,
             .transferNearEnd, .serviceReady, .portConflict, .dependencyInstall, .pythonReady, .sshRecovered, .aiApproval, .updates:
            return activity?.kind == kind ? "运行中" : "等待事件"
        default: return "已开启"
        }
    }

    func available(_ shortcut: PetShortcut) -> Bool {
        switch shortcut {
        case .clipboard: enabled.contains(.manual)
        case .focus: enabled.contains(.focus)
        case .countdown: enabled.contains(.countdown)
        default: true
        }
    }
}

struct PetTimerOptions: View {
    @ObservedObject var sink: PetAlertSink
    @ObservedObject var clock: PetCompanion
    let kind: PetAlertKind

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let session = clock.sessions[kind] {
                HStack {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text("\(session.resting ? "休息" : "剩余") \(session.description(at: context.date))").monospacedDigit()
                    }
                    Button("结束计时") { clock.end(kind) }
                }
            } else if kind == .focus {
                Stepper("专注 \(sink.options.focusMinutes) 分钟", value: $sink.options.focusMinutes, in: 1...180)
                Stepper("休息 \(sink.options.restMinutes) 分钟", value: $sink.options.restMinutes, in: 1...60)
                Button("开始专注") { clock.begin(.focus, minutes: sink.options.focusMinutes) }.disabled(!sink.visible)
            } else {
                Picker("时长", selection: $sink.options.countdownMinutes) {
                    ForEach([5, 10, 30, 60], id: \.self) { Text("\($0) 分").tag($0) }
                }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 240)
                Button("开始倒计时") { clock.begin(.countdown, minutes: sink.options.countdownMinutes) }.disabled(!sink.visible)
            }
            if kind == .focus {
                Toggle("专注时只显示重要提醒", isOn: $sink.options.importantOnly)
                if sink.options.importantOnly {
                    Text("保留会议、到期事项、计时结束、故障和待确认操作。普通提醒与新邮件在专注期间跳过。")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }.font(.callout).padding(.top, 4)
    }
}

struct PetSettingToggle: View {
    let title: String
    @Binding var isOn: Bool

    init(_ title: String, isOn: Binding<Bool>) {
        self.title = title
        self._isOn = isOn
    }
    var body: some View {
        HStack {
            Text(title).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Toggle(title, isOn: $isOn).labelsHidden().toggleStyle(.switch)
        }
    }
}

struct PetShortcutSettings: View {
    @ObservedObject var sink: PetAlertSink

    var body: some View {
        AppSection("鼠标操作") {
            AppCard {
                VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                    gesture("单击", $sink.options.tap)
                    gesture("双击", $sink.options.doubleTap)
                    Divider()
                    PetSettingToggle("拖动调整宠物位置", isOn: $sink.options.drag)
                    PetSettingToggle("悬停显示设备和任务状态", isOn: $sink.options.hoverInfo)
                }.toggleStyle(.switch)
            }
        }
        AppSection("右键菜单") {
            AppCard {
                VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), alignment: .leading)], alignment: .leading,
                              spacing: AppTokens.inlineGap) {
                        ForEach(PetShortcut.allCases.filter { $0 != .none }, id: \.self) { item in
                            Toggle(item.rawValue, isOn: Binding(get: { sink.options.menu.contains(item) }, set: { value in
                                if value { sink.options.menu.insert(item) } else { sink.options.menu.remove(item) }
                            })).toggleStyle(.checkbox)
                        }
                    }
                    Text("手动识别、专注与倒计时需要先开启对应功能。收藏读取寸空间中固定的工具。取消所有勾选后将隐藏右键菜单。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func gesture(_ title: String, _ selection: Binding<PetShortcut>) -> some View {
        HStack {
            Text(title)
            Spacer()
            if !sink.available(selection.wrappedValue) { Text("需先开启对应功能").font(.caption).foregroundStyle(.secondary) }
            Picker(title, selection: selection) {
                ForEach(PetShortcut.gestures, id: \.self) { item in Text(item.rawValue).tag(item).disabled(!sink.available(item)) }
            }.labelsHidden().frame(width: 170)
        }
    }
}

enum PetPreset: String, CaseIterable {
    case companion = "纯陪伴", office = "办公", developer = "开发", design = "设计", focus = "专注", custom = "自定义"
    var mail: Bool { self == .office }
    var sources: Set<PetAlertKind> {
        switch self {
        case .companion: [.idle, .night, .petting, .randomIdle]
        case .office: [.downloads, .calendar, .reminders, .breakTime, .water, .drop, .manual]
        case .developer: [.drop, .manual, .runner, .terminal, .fileSync, .portConflict, .serviceReady, .aiApproval, .transferProgress, .sshRecovered]
        case .design: [.screenshots, .downloads, .drop, .manual, .screenshotClutter, .eyes]
        case .focus: [.focus, .countdown, .calendar, .eyes, .water, .workSummary]
        case .custom: []
        }
    }

    func apply(to sink: PetAlertSink, mail: PetMailAlerts) {
        guard self != .custom else { return }
        let desired = sources
        for kind in PetAlertKind.allCases where !desired.contains(kind) { sink.setEnabled(kind, false) }
        for kind in PetAlertKind.allCases where desired.contains(kind) { sink.setEnabled(kind, true) }
        if mail.isEnabled != self.mail { mail.setEnabled(self.mail) }
        sink.options.importantOnly = self == .focus
    }
}

struct PetPresetSettings: View {
    @ObservedObject var sink: PetAlertSink
    @ObservedObject var mail: PetMailAlerts
    @State private var choice = PetPreset.custom
    @State private var confirm = false

    var body: some View {
        AppSection("快速配置") {
            AppCard {
                VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                    Picker("预设", selection: $choice) {
                        ForEach(PetPreset.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented)
                    if choice == .custom {
                        Text("已开启 \(sink.enabled.count + (mail.isEnabled ? 1 : 0)) 项。各页可单独调整，选择预设后可先查看将启用的功能。")
                            .foregroundStyle(.secondary)
                    } else {
                        let names = (choice.mail ? [PetMailSettings.title] : []) + PetAlertKind.allCases.filter(choice.sources.contains).map(\.title)
                        Text(names.joined(separator: "、")).fixedSize(horizontal: false, vertical: true)
                        Text("应用后会关闭列表外的提醒与动作。已设置的文件夹、外观和快捷操作偏好会保留，首次启用可能需要系统授权。")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Button("应用「\(choice.rawValue)」配置…") { confirm = true }
                    }
                }.font(.callout)
            }
        }.confirmationDialog("替换当前功能开关？", isPresented: $confirm, titleVisibility: .visible) {
            Button("应用「\(choice.rawValue)」") { choice.apply(to: sink, mail: mail); choice = .custom }
            Button("取消", role: .cancel) {}
        }
    }
}
