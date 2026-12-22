import SwiftUI

struct TerminalSettingsSection: View {
    @ObservedObject var manager: TerminalManager
    @ObservedObject private var preferences: TerminalPreferences

    init(manager: TerminalManager) {
        self.manager = manager
        self.preferences = manager.preferences
    }

    var body: some View {
        Group {
            appearanceSettings.id("appearance")
                .onChange(of: preferences.fontSize) { _, _ in manager.applyPreferences() }
                .onChange(of: preferences.fontFamily) { _, _ in manager.applyPreferences() }
                .onChange(of: preferences.lineHeight) { _, _ in manager.applyPreferences() }
                .onChange(of: preferences.cursorShape) { _, _ in manager.applyPreferences() }
                .onChange(of: preferences.cursorBlinks) { _, _ in manager.applyPreferences() }
                .onChange(of: preferences.theme) { _, _ in manager.applyPreferences() }
                .onChange(of: preferences.scrollbackLines) { _, _ in manager.applyPreferences() }
                .onChange(of: preferences.customBackgroundColor) { _, _ in manager.applyPreferences() }
                .onChange(of: preferences.customForegroundColor) { _, _ in manager.applyPreferences() }
                .onChange(of: preferences.customCursorColor) { _, _ in manager.applyPreferences() }
                .onChange(of: preferences.customSelectionColor) { _, _ in manager.applyPreferences() }
                .onChange(of: preferences.copySelectionAutomatically) { _, _ in manager.applyPreferences() }
            sessionSettings.id("session")
            interactionSettings.id("interaction")
        }
    }

    private var sessionSettings: some View {
        Section("会话") {
            LabeledContent {
                Picker("默认 Shell", selection: $preferences.shellOverride) {
                    Text("系统默认（\(URL(fileURLWithPath: preferences.resolvedShell).lastPathComponent)）").tag("")
                    ForEach(availableShells, id: \.self) { shell in
                        Text(shell).tag(shell)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            } label: {
                SettingsPreferenceLabel(
                    title: "默认 Shell",
                    description: "本地终端优先使用当前 macOS 用户的登录 Shell",
                    systemImage: "terminal"
                )
            }

            LabeledContent {
                Picker("启动目录", selection: $preferences.startupDirectory) {
                    ForEach(TerminalStartupDirectory.allCases) { directory in
                        Text(directory.title).tag(directory)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            } label: {
                SettingsPreferenceLabel(
                    title: "启动目录",
                    description: "选择新建本地终端时使用的工作目录",
                    systemImage: "folder"
                )
            }

            if preferences.startupDirectory == .custom {
                LabeledContent("自定义目录") {
                    TextField("~/Projects", text: $preferences.customDirectory)
                        .textFieldStyle(.roundedBorder)
                        .frame(minWidth: 160, idealWidth: 240, maxWidth: 360)
                }
            }

            Toggle(isOn: $preferences.cleanShellStartup) {
                SettingsPreferenceLabel(
                    title: "干净启动新会话",
                    description: "跳过 zsh/bash 启动脚本和历史文件。需要加载 nvm 等工具时，请关闭此项并新建会话。",
                    systemImage: "sparkles"
                )
            }

            LabeledContent {
                Picker("回滚行数", selection: $preferences.scrollbackLines) {
                    Text("1,000 行").tag(1_000)
                    Text("10,000 行").tag(10_000)
                    Text("50,000 行").tag(50_000)
                }
                .labelsHidden()
                .pickerStyle(.menu)
            } label: {
                SettingsPreferenceLabel(
                    title: "回滚缓冲区",
                    description: "每个会话独立保存历史输出",
                    systemImage: "text.line.last.and.arrowtriangle.forward"
                )
            }

            Toggle(isOn: $preferences.inheritWorkingDirectory) {
                SettingsPreferenceLabel(
                    title: "分屏继承当前目录",
                    description: "通过 OSC 7 获取目录；不会解析 Shell Prompt",
                    systemImage: "arrow.triangle.branch"
                )
            }
        }
    }

    private var appearanceSettings: some View {
        Section("外观") {
            TerminalThemeChooser(preferences: preferences)

            LabeledContent {
                Picker("Prompt", selection: $preferences.promptStyle) {
                    ForEach(TerminalPromptStyle.allCases) { style in Text(style.title).tag(style) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            } label: {
                SettingsPreferenceLabel(
                    title: "Shell Prompt",
                    description: "新会话生效；双行样式分开显示身份、路径与输入位置",
                    systemImage: "chevron.right"
                )
            }

            if preferences.promptStyle == .custom {
                LabeledContent("自定义 Prompt") {
                    TextField("❯ ", text: $preferences.customPrompt)
                        .textFieldStyle(.roundedBorder)
                        .frame(minWidth: 160, idealWidth: 240, maxWidth: 360)
                }
            }

            LabeledContent {
                Picker("字体", selection: $preferences.fontFamily) {
                    Text("SF Mono").tag("SF Mono")
                    Text("Menlo").tag("Menlo")
                }
                .labelsHidden()
                .pickerStyle(.menu)
            } label: {
                SettingsPreferenceLabel(
                    title: "字体",
                    description: "优先使用 SF Mono，缺失时自动回退到系统等宽字体",
                    systemImage: "textformat"
                )
            }

            LabeledContent {
                HStack(spacing: 8) {
                    Text("\(Int(preferences.fontSize)) pt").foregroundStyle(.secondary)
                    Stepper("字号", value: $preferences.fontSize, in: 12...18, step: 1).labelsHidden()
                }
            } label: {
                SettingsPreferenceLabel(
                    title: "字体大小",
                    description: "支持 12–18 pt，默认 14 pt",
                    systemImage: "textformat.size"
                )
            }

            LabeledContent {
                HStack(spacing: 8) {
                    Text(String(format: "%.2f×", preferences.lineHeight)).foregroundStyle(.secondary)
                    Stepper("行高", value: $preferences.lineHeight, in: 1.0...1.5, step: 0.05).labelsHidden()
                }
            } label: {
                SettingsPreferenceLabel(
                    title: "行高",
                    description: "调整 Cell 垂直间距，不影响中文宽字符对齐",
                    systemImage: "arrow.up.and.down.text.horizontal"
                )
            }

            LabeledContent {
                HStack(spacing: 12) {
                    Picker("光标", selection: $preferences.cursorShape) {
                        ForEach(TerminalCursorShape.allCases) { shape in Text(shape.title).tag(shape) }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    Toggle("闪烁", isOn: $preferences.cursorBlinks)
                        .toggleStyle(.switch)
                }
            } label: {
                SettingsPreferenceLabel(
                    title: "光标",
                    description: "光标由 Terminal Cell Grid 定位",
                    systemImage: "cursorarrow.rays"
                )
            }

            if preferences.theme == .custom {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    colorField("背景", text: $preferences.customBackgroundColor)
                    colorField("前景", text: $preferences.customForegroundColor)
                    colorField("光标", text: $preferences.customCursorColor)
                    colorField("选区", text: $preferences.customSelectionColor)
                }
            }
        }
    }

    private var interactionSettings: some View {
        Section("交互") {
            Toggle(isOn: $preferences.copySelectionAutomatically) {
                SettingsPreferenceLabel(
                    title: "选择后自动复制",
                    description: "鼠标完成文本选择时写入系统剪贴板",
                    systemImage: "doc.on.doc"
                )
            }

            Toggle(isOn: $preferences.confirmBeforeClosing) {
                SettingsPreferenceLabel(
                    title: "关闭运行中终端前确认",
                    description: "避免意外结束终端中的进程",
                    systemImage: "exclamationmark.shield"
                )
            }

            Toggle(isOn: $preferences.automaticallyReconnect) {
                SettingsPreferenceLabel(
                    title: "自动重新连接远程终端",
                    description: "SSH 意外断开后等待三秒尝试重新连接",
                    systemImage: "arrow.clockwise"
                )
            }
        }
    }

    private var availableShells: [String] {
        ["/bin/zsh", "/bin/bash", "/opt/homebrew/bin/fish", "/usr/local/bin/fish"]
            .filter { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func colorField(_ title: String, text: Binding<String>) -> some View {
        GridRow {
            Text(title)
            TextField("#RRGGBB", text: text)
                .font(.system(.body, design: .monospaced))
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 120, idealWidth: 150, maxWidth: 240)
        }
    }
}

struct TerminalThemeChooser: View {
    @ObservedObject var preferences: TerminalPreferences
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("终端主题", selection: $preferences.theme) {
                    ForEach(TerminalThemePreference.allCases) { theme in Text(theme.title).tag(theme) }
                }
                Spacer(minLength: 10)
                Button("应用推荐外观") { preferences.applyRecommendedAppearance() }
                    .buttonStyle(.bordered)
            }
            let appearance = TerminalAppearance(
                theme: preferences.theme, resolvedDark: colorScheme == .dark, preferences: preferences
            )
            VStack(alignment: .leading, spacing: 8) {
                Text("user@mac  ~/Projects")
                    .foregroundStyle(Color(nsColor: appearance.foreground))
                Text("❯ python --version")
                    .foregroundStyle(Color(nsColor: appearance.cursor))
                Text("Python 3.12.8")
                    .foregroundStyle(Color(nsColor: appearance.foreground))
            }
            .font(.custom(preferences.fontFamily, size: preferences.fontSize))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(Color(nsColor: appearance.background), in: RoundedRectangle(cornerRadius: AppTokens.radiusCard))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("终端配色与字体预览")
            Text("配色立即生效；推荐外观同时启用双行提示符和 1.20 倍行高。提示符在新会话中生效。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
