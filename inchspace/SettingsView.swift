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

    private var generalSettings: some View {
        Group {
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
            }

            GlobalShortcutSection(preferences: visibilityController.preferences)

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
            }
        }
    }

    var body: some View {
        TabView(selection: $selectedCategory) {
            ForEach(SettingsTab.allCases) { category in
                Tab(category.title, systemImage: category.symbol, value: category) {
                    Form {
                        switch category {
                        case .general: generalSettings
                        case .terminal: TerminalSettingsSection(manager: terminalManager)
                        case .ai: TerminalAISettingsSection(settings: terminalManager.aiSettings)
                        case .backup: ConfigurationBackupSettingsSection(repository: repository, preferences: visibilityController.preferences)
                        case .updates: UpdateSettingsSection(updateManager: updateManager)
                        }
                    }
                    .formStyle(.grouped)
                    .frame(maxWidth: 600)
                }
            }
        }
        // Native Settings adds 88 pt for its title and category toolbar.
        .frame(width: 620, height: 472)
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

    var body: some View {
        Section("全局快捷键") {
            LabeledContent {
                GlobalShortcutRecorder()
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
        }
    }
}

private struct GlobalShortcutRecorder: View {
    @EnvironmentObject private var visibilityController: AppVisibilityController
    @State private var isRecording = false
    @State private var eventMonitor: Any?
    @State private var recordingWindow: NSWindow?
    @State private var validationMessage: String?

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            HStack(spacing: 8) {
                Text(visibilityController.preferences.shortcut.displayName)
                    .font(.body)
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(AppTokens.surfaceInset, in: RoundedRectangle(cornerRadius: AppTokens.radiusControl, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: AppTokens.radiusControl, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10))
                    }

                Button(isRecording ? "请按新的快捷键组合" : "修改快捷键") {
                    if isRecording {
                        stopRecording()
                    } else {
                        startRecording()
                    }
                }
            }

            if let validationMessage {
                Text(validationMessage)
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if isRecording {
                Text("按 Esc 取消；快捷键需包含 Command、Option、Control 或 Shift")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            if let recordingWindow, notification.object as? NSWindow === recordingWindow { stopRecording() }
        }
        .onDisappear(perform: stopRecording)
    }

    private func startRecording() {
        guard let window = NSApp.keyWindow else { return }
        recordingWindow = window
        validationMessage = nil
        isRecording = true
        visibilityController.beginShortcutRecording()
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let recordingWindow, event.window === recordingWindow, recordingWindow.isKeyWindow else { return event }
            guard !event.isARepeat else { return nil }
            if event.keyCode == UInt16(kVK_Escape) {
                DispatchQueue.main.async { stopRecording() }
                return nil
            }
            guard let shortcut = AppGlobalShortcut.from(event) else {
                DispatchQueue.main.async {
                    validationMessage = "请同时按下至少一个修饰键"
                }
                return nil
            }
            DispatchQueue.main.async {
                guard isRecording, recordingWindow.isKeyWindow else { return }
                if visibilityController.setGlobalShortcut(shortcut) {
                    validationMessage = nil
                    stopRecording()
                } else {
                    validationMessage = visibilityController.shortcutRegistrationError
                }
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
        isRecording = false
        visibilityController.endShortcutRecording()
    }
}
