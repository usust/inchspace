import Foundation

extension AIChatPreferenceFields {
    static func terminalFields(_ manager: TerminalManager) -> [AIConfigField] {
        let prefs = manager.preferences
        func update<T>(_ path: ReferenceWritableKeyPath<TerminalPreferences, T>) -> (T) -> Void {
            { value in
                prefs[keyPath: path] = value
                // The settings view's onChange hooks are absent when its window is closed.
                manager.applyPreferences()
            }
        }
        func color(_ key: String, _ title: String, _ initial: String,
                   _ path: ReferenceWritableKeyPath<TerminalPreferences, String>) -> AIConfigField {
            text("terminal.\(key)", "终端自定义\(title)色（#RRGGBB 或 #RRGGBBAA）", initial, 9,
                 privateValue: false, valid: { $0.wholeMatch(of: #/#[0-9A-Fa-f]{6}([0-9A-Fa-f]{2})?/#) != nil },
                 get: { prefs[keyPath: path] }, set: update(path))
        }
        func lineHeight(_ value: AIConfigValue) throws -> Double {
            guard case .number(let number) = value, (1.0...1.5).contains(number),
                  number == (number * 20).rounded() / 20 else { throw AIChatToolError.invalidCall }
            return number
        }
        return [
            integer("terminal.fontSize", "终端字号（pt）", 14, 12...18,
                    get: { Int(prefs.fontSize) }, set: { update(\.fontSize)(Double($0)) }),
            AIConfigField("terminal.fontFamily", "终端字体", .choice(["SF Mono", "Menlo"]), reset: .string("SF Mono"),
                          read: {
                guard ["SF Mono", "Menlo"].contains(prefs.fontFamily) else { throw AIChatToolError.unavailable }
                return .string(prefs.fontFamily)
            }, write: {
                guard case .string(let name) = $0, ["SF Mono", "Menlo"].contains(name) else { throw AIChatToolError.invalidCall }
                update(\.fontFamily)(name)
            }),
            AIConfigField("terminal.lineHeight", "终端行高倍数（步长 0.05）", .number(1...1.5), reset: .number(1.2),
                          validate: { _ = try lineHeight($0) }, read: { .number((prefs.lineHeight * 100).rounded() / 100) },
                          write: { update(\.lineHeight)(try lineHeight($0)) }),
            choice("terminal.theme", "终端主题", .inchspace, TerminalThemePreference.allCases,
                   get: { prefs.theme }, set: update(\.theme)),
            choice("terminal.cursorShape", "终端光标形状", .block, TerminalCursorShape.allCases,
                   get: { prefs.cursorShape }, set: update(\.cursorShape)),
            flag("terminal.cursorBlinks", "终端光标闪烁", true, get: { prefs.cursorBlinks }, set: update(\.cursorBlinks)),
            color("customBackgroundColor", "背景", "#1E1E1E", \.customBackgroundColor),
            color("customForegroundColor", "前景", "#E6E6E6", \.customForegroundColor),
            color("customCursorColor", "光标", "#0A84FF", \.customCursorColor),
            color("customSelectionColor", "选区", "#0A84FF59", \.customSelectionColor),
            integer("terminal.scrollbackLines", "终端回滚行数（仅 1000、10000、50000）", 10_000, 1_000...50_000,
                    choices: [1_000, 10_000, 50_000], risk: "减少回滚行数会丢弃超出新上限的历史输出。",
                    get: { prefs.scrollbackLines }, set: update(\.scrollbackLines)),
            choice("terminal.promptStyle", "新终端的提示符样式", .contextual, TerminalPromptStyle.allCases,
                   get: { prefs.promptStyle }, set: { style in
                       guard style != .custom || safePrompt(prefs.customPrompt) else { throw AIChatToolError.unavailable }
                       prefs.promptStyle = style
                   }),
            text("terminal.customPrompt", "新终端的自定义纯文本提示符", "❯ ", 80,
                 valid: safePrompt, get: { prefs.customPrompt }, set: { prefs.customPrompt = $0 }),
            shellField(prefs),
            choice("terminal.startupDirectory", "新终端的启动目录模式（自定义目录为空或无效时回退个人目录）", .home, TerminalStartupDirectory.allCases,
                   risk: "更改后新终端会在另一个本机目录启动。关闭干净启动时，该目录可能影响 Shell 启动脚本读取的本机环境。",
                   get: { prefs.startupDirectory }, set: { prefs.startupDirectory = $0 }),
            text("terminal.customDirectory", "新终端的自定义本机目录（绝对路径或 ~/ 开头）", "", 1024,
                 risk: "切换新终端的工作目录时可能加载该目录的本机环境。", valid: { path in
                     path.isEmpty || (path.hasPrefix("/") || path.hasPrefix("~/")) && !path.hasPrefix("//")
                 }, get: { prefs.customDirectory }, set: { path in
                     if !path.isEmpty {
                         let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
                         let info = try? url.resourceValues(forKeys: [.isDirectoryKey, .volumeIsLocalKey])
                         guard info?.isDirectory == true, info?.volumeIsLocal == true else { throw AIChatToolError.unavailable }
                     }
                     prefs.customDirectory = path
                 }),
            flag("terminal.cleanShellStartup", "干净启动新终端会话", true,
                 risk: "关闭后新终端可执行本机 Shell 启动脚本并加载历史。",
                 get: { prefs.cleanShellStartup }, set: { prefs.cleanShellStartup = $0 }),
            flag("terminal.inheritWorkingDirectory", "终端分屏继承当前目录", true,
                 get: { prefs.inheritWorkingDirectory }, set: { prefs.inheritWorkingDirectory = $0 }),
            flag("terminal.copySelectionAutomatically", "终端选择后自动复制", true,
                 risk: "开启后选中的终端文本会写入系统剪贴板。",
                 get: { prefs.copySelectionAutomatically }, set: update(\.copySelectionAutomatically)),
            flag("terminal.confirmBeforeClosing", "关闭运行中终端前确认", true,
                 risk: "关闭确认后可能意外结束运行中的进程。",
                 get: { prefs.confirmBeforeClosing }, set: { prefs.confirmBeforeClosing = $0 }),
            flag("terminal.automaticallyReconnect", "自动重新连接远程终端", false,
                 risk: "开启后 SSH 意外断开将自动重新连接服务器。",
                 get: { prefs.automaticallyReconnect }, set: { prefs.automaticallyReconnect = $0 })
        ]
    }

    // PS1 and PROMPT are interpreted by the user's shell. Only literal text is suitable here.
    private static func safePrompt(_ prompt: String) -> Bool {
        prompt.count <= 80 && prompt.rangeOfCharacter(from: .controlCharacters.union(.init(charactersIn: "$`\\%!"))) == nil
    }

    private static func shellField(_ preferences: TerminalPreferences) -> AIConfigField {
        // Same executable choices as TerminalSettingsSection, without accepting a model-supplied path.
        let shells = [("system", ""), ("zsh", "/bin/zsh"), ("bash", "/bin/bash"),
                      ("homebrewFish", "/opt/homebrew/bin/fish"), ("localFish", "/usr/local/bin/fish")]
            .filter { $0.1.isEmpty || FileManager.default.isExecutableFile(atPath: $0.1) }
        return AIConfigField("terminal.shell", "默认 Shell（新会话生效）", .choice(shells.map(\.0)), reset: .string("system"),
                             risk: "更改后新建本地终端会运行选中的 Shell，可能执行该 Shell 的本机启动脚本。", read: {
            guard let shell = shells.first(where: { $0.1 == preferences.shellOverride }) else { throw AIChatToolError.unavailable }
            return .string(shell.0)
        }, write: { value in
            guard case .string(let name) = value, let shell = shells.first(where: { $0.0 == name }),
                  shell.1.isEmpty || FileManager.default.isExecutableFile(atPath: shell.1) else { throw AIChatToolError.unavailable }
            preferences.shellOverride = shell.1
        })
    }
}
