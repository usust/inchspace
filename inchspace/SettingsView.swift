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
    @Binding var selectedCategory: SettingsTab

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

                Toggle(isOn: Binding(
                    get: { visibilityController.preferences.showsMenuBarIcon },
                    set: visibilityController.setShowsMenuBarIcon
                )) {
                    SettingsPreferenceLabel(
                        title: "显示菜单栏图标",
                        description: "通过菜单栏快速访问程序",
                        systemImage: "menubar.rectangle"
                    )
                }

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

            Section("启动台布局") {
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
                Text("每页最多 \(repository.library.layout.capacity) 个入口。调整窗口大小只改变间距，不改变行列数。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("全局快捷键") {
                LabeledContent {
                    GlobalShortcutRecorder()
                } label: {
                    SettingsPreferenceLabel(
                        title: "全局快捷键",
                        description: "在任何应用中快速显示或隐藏主窗口",
                        systemImage: "keyboard"
                    )
                }

                if let message = visibilityController.shortcutRegistrationError {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    private var categoryNavigation: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                ForEach(SettingsTab.allCases) { category in
                    Button {
                        selectedCategory = category
                    } label: {
                        Label(category.title, systemImage: category.symbol)
                            .font(.system(size: 13, weight: selectedCategory == category ? .semibold : .regular))
                            .fixedSize()
                            .padding(.horizontal, 12)
                            .frame(height: 32)
                            .foregroundStyle(selectedCategory == category ? Color.accentColor : .primary)
                            .background(selectedCategory == category ? Color.accentColor.opacity(0.14) : .clear, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selectedCategory == category ? .isSelected : [])
                }
            }
            .padding(4)
            .background(.quaternary.opacity(0.45), in: Capsule())
            Picker("设置分类", selection: $selectedCategory) {
                ForEach(SettingsTab.allCases) { category in
                    Label(category.title, systemImage: category.symbol).tag(category)
                }
            }
            .pickerStyle(.menu)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("设置分类")
    }

    private var settingsForm: some View {
        Form {
            if selectedCategory == .general {
                generalSettings
            }
            if selectedCategory == .terminal {
                TerminalSettingsSection(manager: terminalManager)
            }
            TerminalAISettingsSection(
                settings: terminalManager.aiSettings,
                isVisible: selectedCategory == .ai
            )
            if selectedCategory == .updates {
                UpdateSettingsSection(updateManager: updateManager)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .frame(maxWidth: 780)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                AppFeatureTitle("设置")
                Spacer(minLength: 12)
                categoryNavigation
            }
            .appFeatureHeaderBackground()

            ZStack(alignment: .top) {
                // Keep provider and credential edits alive when visiting another category.
                settingsForm
                    .opacity(selectedCategory == .backup ? 0 : 1)
                    .allowsHitTesting(selectedCategory != .backup)
                    .disabled(selectedCategory == .backup)
                    .accessibilityHidden(selectedCategory == .backup)
                if selectedCategory == .backup {
                    ScrollView {
                        ConfigurationBackupSettingsSection(repository: repository, preferences: visibilityController.preferences)
                            .padding(AppLayout.pagePadding)
                            .frame(maxWidth: 820)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .navigationTitle("设置")
    }
}

struct SettingsPreferenceLabel: View {
    let title: String
    let description: String
    let systemImage: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(.tint)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 3)
    }
}

private struct GlobalShortcutRecorder: View {
    @EnvironmentObject private var visibilityController: AppVisibilityController
    @State private var isRecording = false
    @State private var eventMonitor: Any?
    @State private var validationMessage: String?

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            HStack(spacing: 8) {
                Text(visibilityController.preferences.shortcut.displayName)
                    .font(.body)
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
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
        .onDisappear(perform: stopRecording)
    }

    private func startRecording() {
        validationMessage = nil
        isRecording = true
        visibilityController.beginShortcutRecording()
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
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
                if visibilityController.setGlobalShortcut(shortcut) {
                    validationMessage = nil
                    stopRecording()
                } else {
                    validationMessage = "该快捷键可能已被系统或其他应用占用"
                }
            }
            return nil
        }
    }

    private func stopRecording() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        isRecording = false
        visibilityController.endShortcutRecording()
    }
}
