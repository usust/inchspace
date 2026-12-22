//
//  SettingsView.swift
//  inchspace
//

import AppKit
import Carbon.HIToolbox
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var visibilityController: AppVisibilityController
    @ObservedObject var repository: LaunchpadRepository
    @ObservedObject var updateManager: UpdateManager
    @ObservedObject var terminalManager: TerminalManager
    @AppStorage("settings.category") private var selectedCategory: SettingsTab = .general
    @State private var query = ""
    @State private var jump: SettingsSearchEntry?
    @State private var searchSelection = SettingsSearchSelection()

    private var generalSettings: some View {
        Group {
            GlobalShortcutSection(preferences: visibilityController.preferences)

            Section("窗口与驻留") {
                Toggle(isOn: Binding(
                    get: { visibilityController.preferences.hidesAfterOpen },
                    set: visibilityController.setHidesAfterOpen
                )) {
                    SettingsPreferenceLabel(
                        title: "打开项目后自动最小化窗口",
                        description: "启动应用、目录或网站后使用系统动画最小化，由你决定何时恢复窗口",
                        systemImage: "rectangle.portrait.and.arrow.forward"
                    )
                }

                Toggle(isOn: Binding(
                    get: { visibilityController.preferences.showsDockIcon },
                    set: visibilityController.setShowsDockIcon
                )) {
                    SettingsPreferenceLabel(
                        title: "显示 Dock 图标",
                        description: "关闭后，本程序将在后台运行，通过快捷键唤起",
                        systemImage: "dock.rectangle"
                    )
                }
                .disabled(visibilityController.requiresVisibleIcon && !visibilityController.preferences.showsMenuBarIcon)

                Toggle(isOn: Binding(
                    get: { visibilityController.preferences.showsMenuBarIcon },
                    set: visibilityController.setShowsMenuBarIcon
                )) {
                    SettingsPreferenceLabel(
                        title: "显示菜单栏图标",
                        description: "单击打开启动台，右键或按住 Control 单击显示菜单",
                        systemImage: "menubar.rectangle"
                    )
                }
                .disabled(visibilityController.requiresVisibleIcon && !visibilityController.preferences.showsDockIcon)

                LabeledContent {
                    Picker("窗口位置", selection: Binding(
                        get: { visibilityController.preferences.position },
                        set: visibilityController.setWindowPosition
                    )) {
                        ForEach(WindowPositionPreference.allCases) { position in
                            Text(position.title).tag(position)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                } label: {
                    SettingsPreferenceLabel(
                        title: "窗口位置",
                        description: "选择主窗口首次创建时出现的位置",
                        systemImage: "macwindow.on.rectangle"
                    )
                }
            }.id("window")

            Section("启动台分页布局") {
                Picker("每页行数", selection: Binding(
                    get: { repository.library.layout.rows },
                    set: { repository.setLayout(rows: $0, columns: repository.library.layout.columns) }
                )) {
                    ForEach(LaunchpadLayoutPreferences.rowRange, id: \.self) { Text("\($0) 行").tag($0) }
                }
                Picker("每行列数", selection: Binding(
                    get: { repository.library.layout.columns },
                    set: { repository.setLayout(rows: repository.library.layout.rows, columns: $0) }
                )) {
                    ForEach(LaunchpadLayoutPreferences.columnRange, id: \.self) { Text("\($0) 列").tag($0) }
                }
                Text("每个分类每页最多显示 \(repository.library.layout.capacity) 个快捷入口。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }.id("layout")
        }
    }

    var body: some View {
        let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let results = SettingsSearchEntry.matches(query)
        TabView(selection: $selectedCategory) {
            ForEach(SettingsTab.allCases) { category in
                Tab(category.title, systemImage: category.symbol, value: category) {
                    VStack(spacing: 0) {
                        LocalToolSearchField(prompt: "搜索设置和工具…", text: $query, findTitle: "搜索设置",
                                             onCancel: { query = "" }, onSubmit: {
                            if let result = searchSelection.selected(in: SettingsSearchEntry.matches(query)) { open(result) }
                        }, onMove: { searchSelection.move($0, in: results) })
                            .frame(maxWidth: .infinity).padding(.horizontal, 20).padding(.vertical, 8)
                        Divider()
                        ScrollViewReader { proxy in
                            Form {
                                switch category {
                                case .general: generalSettings
                                case .terminal:
                                    TerminalSettingsSection(manager: terminalManager)
                                    Text("终端助手与 AI 对话共用模型服务，可在「AI」中管理。")
                                        .font(.callout).foregroundStyle(.secondary)
                                case .ai:
                                    Text("这里的模型服务供 AI 对话、终端助手和自动归档使用。")
                                        .font(.callout).foregroundStyle(.secondary).id("providers")
                                    AIChatPermissionSettings(settings: terminalManager.aiSettings).id("assistantPermissions")
                                    TerminalAISettingsSection(settings: terminalManager.aiSettings)
                                case .backup: ConfigurationBackupSettingsSection(repository: repository, preferences: visibilityController.preferences).id("backup")
                                case .updates: UpdateSettingsSection(updateManager: updateManager).id("updates")
                                }
                            }
                            .formStyle(.grouped).frame(maxWidth: 600)
                            .disabled(searching)
                            .allowsHitTesting(!searching)
                            .accessibilityHidden(searching)
                            .task(id: category == selectedCategory && !searching ? jump?.id : nil) {
                                guard category == selectedCategory, !searching, let jump, jump.tab == category else { return }
                                await Task.yield()
                                guard !Task.isCancelled, self.jump?.id == jump.id, category == selectedCategory else { return }
                                proxy.scrollTo(jump.anchor, anchor: .top)
                                self.jump = nil
                            }
                        }
                        .overlay {
                            if searching {
                                SettingsSearchResults(results: results, selectedID: searchSelection.selected(in: results)?.id, open: open)
                            }
                        }
                    }
                }
            }
        }
        // Native Settings adds 88 pt for its title and category toolbar.
        .frame(width: 620, height: 472)
        .onChange(of: query) {
            searchSelection = SettingsSearchSelection()
            if searching { jump = nil }
        }
        .onChange(of: selectedCategory) {
            query = ""
            if jump?.tab != selectedCategory { jump = nil }
        }
        .onDisappear { query = ""; jump = nil }
    }

    private func open(_ result: SettingsSearchEntry) {
        query = ""
        if let tab = result.tab {
            selectedCategory = tab
            jump = result
        } else if let page = result.page {
            visibilityController.review(.tool(page), petQuery: result.petQuery, settingsAction: result.action)
        }
    }
}

struct SettingsPreferenceLabel: View {
    let title: String
    let description: String
    let systemImage: String

    var body: some View {
        HStack(spacing: AppTokens.inlineGap) {
            AppIconTile(symbol: systemImage, size: 24)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.medium)
                Text(description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct GlobalShortcutSection: View {
    @EnvironmentObject private var visibilityController: AppVisibilityController
    @ObservedObject var preferences: AppWindowPreferences
    @ObservedObject private var translation = ScreenTranslationController.shared
    @State private var recording: String?
    @ObservedObject private var tools = ToolShortcuts.shared
    @State private var trigger = ToolTrigger.vault

    var body: some View {
        Section("全局快捷键") {
            LabeledContent {
                GlobalShortcutRecorder(recording: $recording, shortcut: preferences.shortcut)
            } label: {
                SettingsPreferenceLabel(
                    title: "全局快捷键",
                    description: "在任何应用中唤起寸空间",
                    systemImage: "keyboard"
                )
            }

            if let message = visibilityController.shortcutRegistrationError {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            ForEach(TranslationShortcuts.Action.allCases, id: \.self) { action in
                let available = action == .capture ? translation.captureKeyAvailable : translation.selectionKeyAvailable
                LabeledContent {
                    GlobalShortcutRecorder(recording: $recording, shortcut: translation.shortcuts[action], translationAction: action)
                } label: {
                    SettingsPreferenceLabel(title: action.rawValue,
                                            description: available ? (action == .capture ? "框选屏幕上的英文" : "翻译选中的英文") : "快捷键已被占用，请修改",
                                            systemImage: action == .capture ? "camera.viewfinder" : "text.cursor")
                }
            }

            Toggle(isOn: Binding(
                get: { preferences.shortcutOpensLaunchpad },
                set: preferences.setShortcutOpensLaunchpad
            )) {
                SettingsPreferenceLabel(
                    title: "全局快捷键直达启动台",
                    description: preferences.shortcutOpensLaunchpad
                        ? "按下直接打开应用收藏，再按一次隐藏窗口。"
                        : "按下可显示或隐藏主窗口，保留当前页面。",
                    systemImage: "square.grid.3x3"
                )
            }
        }.id("shortcuts")
        Section("工具快捷键") {
            Picker("打开目标", selection: $trigger) {
                ForEach(ToolTrigger.choices) { Text($0.title).tag($0) }
            }.disabled(recording != nil)
            LabeledContent("全局按键") {
                GlobalShortcutRecorder(recording: $recording, shortcut: tools.keys[trigger.id], tool: trigger).id(trigger)
                if tools.keys[trigger.id] != nil {
                    Button("移除") { tools.clear(trigger) }.disabled(recording != nil)
                }
            }
            if tools.unavailable.contains(trigger.id) { Text("此组合当前不可用，请重新录制。").foregroundStyle(.orange) }
            Text("密码库快速查询会弹出本机窗口。其他工具只打开页面，快捷键默认留空。")
                .font(.callout).foregroundStyle(.secondary)
            ForEach(ToolTrigger.choices.filter { tools.keys[$0.id] != nil && $0 != trigger }) { action in
                Button { trigger = action } label: {
                    HStack {
                        Text(action.title)
                        Spacer()
                        if tools.unavailable.contains(action.id) { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                        Text(tools.keys[action.id]?.displayName ?? "").foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(recording != nil)
            }
        }.id("tools")
    }
}

private struct GlobalShortcutRecorder: View {
    @EnvironmentObject private var visibilityController: AppVisibilityController
    @Environment(\.isEnabled) private var isEnabled
    @Binding var recording: String?
    let shortcut: AppGlobalShortcut?
    var translationAction: TranslationShortcuts.Action? = nil
    var tool: ToolTrigger? = nil
    private var id: String { tool?.id ?? translationAction?.rawValue ?? "window" }
    private var isRecording: Bool { recording == id }
    @State private var eventMonitor: Any?
    @State private var recordingWindow: NSWindow?
    @State private var validationMessage: String?

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            HStack(spacing: 8) {
                Text(shortcut?.displayName ?? "未设置")
                    .font(.body)
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(AppTokens.surfaceInset, in: RoundedRectangle(cornerRadius: AppTokens.radiusControl, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: AppTokens.radiusControl, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10))
                    }

                Button(isRecording ? "请按新的快捷键组合" : shortcut == nil ? "录制快捷键" : "修改快捷键") {
                    if isRecording {
                        stopRecording()
                    } else {
                        startRecording()
                    }
                }.disabled(recording != nil && !isRecording)
            }

            if let validationMessage {
                Text(validationMessage)
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if isRecording {
                Text("按 Esc 取消。请同时按下 ⌘、⌥ 或 ⌃ 中的至少一个键。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            if let recordingWindow, notification.object as? NSWindow === recordingWindow { stopRecording() }
        }
        .onDisappear(perform: stopRecording)
        .onChange(of: isEnabled) { if !isEnabled { stopRecording() } }
    }

    private func startRecording() {
        guard let window = NSApp.keyWindow else { return }
        guard window.makeFirstResponder(nil) else { return }
        recordingWindow = window
        validationMessage = nil
        recording = id
        visibilityController.beginShortcutRecording()
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let recordingWindow, event.window === recordingWindow, recordingWindow.isKeyWindow else { return event }
            if (recordingWindow.firstResponder as? NSTextView)?.delegate is NSSearchField {
                stopRecording()
                return event
            }
            guard !event.isARepeat else { return nil }
            if event.keyCode == UInt16(kVK_Escape) {
                DispatchQueue.main.async { stopRecording() }
                return nil
            }
            guard let shortcut = AppGlobalShortcut.from(event) else {
                DispatchQueue.main.async {
                    validationMessage = "请同时按下 ⌘、⌥ 或 ⌃ 中的至少一个键。"
                }
                return nil
            }
            DispatchQueue.main.async {
                guard isRecording, recordingWindow.isKeyWindow else { return }
                if let tool {
                    validationMessage = ToolShortcuts.shared.assign(shortcut, to: tool, global: visibilityController.preferences.shortcut,
                                                                    translation: ScreenTranslationController.shared.shortcuts)
                } else if let translationAction {
                    validationMessage = ScreenTranslationController.shared.setShortcut(shortcut, for: translationAction,
                                                                                      global: visibilityController.preferences.shortcut)
                } else if !visibilityController.setGlobalShortcut(shortcut) {
                    validationMessage = visibilityController.shortcutRegistrationError
                } else { validationMessage = nil }
                if validationMessage == nil { stopRecording() }
            }
            return nil
        }
    }

    private func stopRecording() {
        guard isRecording else { return }
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        recordingWindow = nil
        recording = nil
        validationMessage = nil
        visibilityController.endShortcutRecording()
    }
}
