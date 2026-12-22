import Foundation

/// The model sees a catalog of domain fields. Only the application decides which live owner
/// or AppStorage key backs a field, including in windows that have never been mounted.
@MainActor
enum AIChatPreferenceFields {
    static func make(repository: LaunchpadRepository, terminal: TerminalManager,
                     visibility: AppVisibilityController, updates: UpdateManager?,
                     defaults: UserDefaults = .standard) -> [AIConfigField] {
        let live = defaults === UserDefaults.standard
        var fields = windowFields(visibility) + layoutFields(repository, defaults: defaults)
        fields += shortcutFields(visibility, translation: live ? .shared : ScreenTranslationController(defaults: defaults),
                                 tools: live ? .shared : ToolShortcuts(defaults: defaults))
        fields += terminalFields(terminal)
        fields += petFields(live ? .shared : DesktopPetController(defaults: defaults))
        fields += otherFields(archive: live ? .shared : ArchiveViewModel(defaults: defaults),
                              vault: live ? .shared : BitwardenStore(defaults: defaults), updates: updates)
        return fields
    }

    static func flag(_ key: String, _ title: String, _ initial: Bool, risk: String? = nil, privateValue: Bool = false,
                     get: @escaping () -> Bool, set: @escaping (Bool) throws -> Void) -> AIConfigField {
        AIConfigField(key, title, .bool, reset: .bool(initial), risk: risk, privateValue: privateValue,
                      read: { .bool(get()) }, write: { value in
            guard case .bool(let enabled) = value else { throw AIChatToolError.invalidCall }
            try set(enabled)
        })
    }

    static func integer(_ key: String, _ title: String, _ initial: Int, _ range: ClosedRange<Int>,
                        step: Int = 1, choices: [Int]? = nil, risk: String? = nil, privateValue: Bool = false,
                        get: @escaping () throws -> Int, set: @escaping (Int) throws -> Void) -> AIConfigField {
        func parse(_ value: AIConfigValue) throws -> Int {
            guard case .int(let number) = value, range.contains(number),
                  (number - range.lowerBound).isMultiple(of: step), choices?.contains(number) != false
            else { throw AIChatToolError.invalidCall }
            return number
        }
        return AIConfigField(key, title, .int(range), reset: .int(initial), risk: risk, privateValue: privateValue,
                             validate: { _ = try parse($0) }, read: { .int(try get()) }, write: { try set(parse($0)) })
    }

    static func choice<T: RawRepresentable>(_ key: String, _ title: String, _ initial: T, _ choices: [T],
                                             risk: String? = nil, get: @escaping () -> T,
                                             set: @escaping (T) throws -> Void) -> AIConfigField where T.RawValue == String {
        let names = choices.map(\.rawValue)
        return AIConfigField(key, title, .choice(names), reset: .string(initial.rawValue), risk: risk,
                             read: { .string(get().rawValue) }, write: { value in
            guard case .string(let name) = value, names.contains(name), let item = T(rawValue: name)
            else { throw AIChatToolError.invalidCall }
            try set(item)
        })
    }

    /// Use a closed parser for public text. Local user-supplied strings are private by default.
    static func text(_ key: String, _ title: String, _ initial: String, _ length: Int,
                     risk: String? = nil, privateValue: Bool = true, valid: @escaping (String) -> Bool = { _ in true },
                     get: @escaping () throws -> String, set: @escaping (String) throws -> Void) -> AIConfigField {
        func parse(_ value: AIConfigValue) throws -> String {
            guard case .string(let text) = value, text.count <= length,
                  text.rangeOfCharacter(from: .controlCharacters) == nil, valid(text)
            else { throw AIChatToolError.invalidCall }
            return text
        }
        return AIConfigField(key, title, .text(length), reset: .string(initial), risk: risk, privateValue: privateValue,
                             validate: { _ = try parse($0) }, read: {
            let text = try get()
            // Values persisted outside this interface must also satisfy the public grammar.
            guard text.count <= length, text.rangeOfCharacter(from: .controlCharacters) == nil,
                  valid(text) else { throw AIChatToolError.unavailable }
            return .string(text)
        }, write: { try set(parse($0)) })
    }

    private static func windowFields(_ visibility: AppVisibilityController) -> [AIConfigField] {
        let preferences = visibility.preferences
        return [
            flag("window.hidesAfterOpen", "打开启动台项目后自动最小化窗口", true,
                 get: { preferences.hidesAfterOpen }, set: visibility.setHidesAfterOpen),
            flag("window.showsDockIcon", "显示 Dock 图标", true,
                 get: { preferences.showsDockIcon }, set: { value in
                     visibility.setShowsDockIcon(value)
                     guard preferences.showsDockIcon == value else { throw AIChatToolError.unavailable }
                 }),
            flag("window.showsMenuBarIcon", "显示菜单栏图标", true,
                 get: { preferences.showsMenuBarIcon }, set: { value in
                     visibility.setShowsMenuBarIcon(value)
                     guard preferences.showsMenuBarIcon == value else { throw AIChatToolError.unavailable }
                 }),
            choice("window.position", "首次创建主窗口时的位置", .lastPosition, WindowPositionPreference.allCases,
                   get: { preferences.position }, set: visibility.setWindowPosition),
            flag("window.shortcutOpensLaunchpad", "全局快捷键直达启动台", true,
                 get: { preferences.shortcutOpensLaunchpad }, set: preferences.setShortcutOpensLaunchpad)
        ]
    }

    private static func layoutFields(_ repository: LaunchpadRepository, defaults: UserDefaults) -> [AIConfigField] {
        let layout = LaunchpadLayoutPreferences()
        func readLayout() throws -> LaunchpadLayoutPreferences {
            guard let snapshot = try? repository.configurationSnapshot() else { throw AIChatToolError.unavailable }
            return snapshot.layout
        }
        func save(rows: Int? = nil, columns: Int? = nil) throws {
            let current = try readLayout()
            do {
                try repository.saveEdit {
                    repository.setLayout(rows: rows ?? current.rows, columns: columns ?? current.columns)
                }
            } catch { throw AIChatToolError.executionFailed }
        }
        let moduleIDs = OverviewModule.allCases.map(\.rawValue)
        let toolIDs = SidebarDestination.allCases.filter { $0.section != nil }.map(\.rawValue)
        func modules() -> OverviewModules { OverviewModules(rawValue: defaults.string(forKey: OverviewModules.storageKey) ?? "") }
        func saveModules(_ value: OverviewModules) { defaults.set(value.rawValue, forKey: OverviewModules.storageKey) }
        var result = [
            integer("launchpad.rows", "启动台每页行数", layout.rows, LaunchpadLayoutPreferences.rowRange,
                    get: { try readLayout().rows }, set: { try save(rows: $0) }),
            integer("launchpad.columns", "启动台每行列数", layout.columns, LaunchpadLayoutPreferences.columnRange,
                    get: { try readLayout().columns }, set: { try save(columns: $0) }),
            flag("sidebar.chatHistoryVisible", "宽窗口显示 AI 对话历史侧栏", true,
                 get: { defaults.object(forKey: "aiChat.historyVisible") as? Bool ?? true },
                 set: { defaults.set($0, forKey: "aiChat.historyVisible") }),
            flag("overview.showFavorites", "总览显示收藏", false,
                 get: { defaults.bool(forKey: "overview.showFavorites") },
                 set: { defaults.set($0, forKey: "overview.showFavorites") }),
            text("sidebar.pinnedTools", "侧栏收藏工具完整有序列表，逗号分隔，清空用 none。可选 \(toolIDs.joined(separator: ","))",
                 "none", 512, privateValue: false, valid: { raw in
                     raw == "none" || (!raw.isEmpty && PinnedTools(rawValue: raw).rawValue == raw)
                 }, get: {
                     let raw = PinnedTools(rawValue: defaults.string(forKey: PinnedTools.storageKey) ?? "").rawValue
                     return raw.isEmpty ? "none" : raw
                 }, set: { defaults.set($0 == "none" ? "" : $0, forKey: PinnedTools.storageKey) }),
            text("overview.order", "总览模块完整顺序，逗号分隔 \(moduleIDs.joined(separator: ","))",
                 moduleIDs.joined(separator: ","), 180, privateValue: false, valid: { raw in
                     OverviewModules(rawValue: raw).order.map(\.rawValue).joined(separator: ",") == raw
                 }, get: { modules().order.map(\.rawValue).joined(separator: ",") }, set: {
                     var next = modules()
                     next.order = OverviewModules(rawValue: $0).order
                     saveModules(next)
                 })
        ]
        for module in OverviewModule.allCases {
            result.append(flag("overview.show\(module.rawValue.capitalized)", "总览显示\(module.title)", true,
                               get: { !modules().hidden.contains(module) }, set: { show in
                var next = modules()
                if show { next.hidden.remove(module) } else { next.hidden.insert(module) }
                guard !next.visible.isEmpty else { throw AIChatToolError.unavailable }
                saveModules(next)
            }))
        }
        return result
    }

    private static func otherFields(archive: ArchiveViewModel, vault: BitwardenStore, updates: UpdateManager?) -> [AIConfigField] {
        let vaultRisk = "更改密码库的锁定规则可能降低本机保护。不会解锁密码库或读取登录项。"
        var result = [
            choice("archive.browserLayout", "自动归档的浏览布局（列表或图标）", .list, [ArchiveBrowserLayout.list, .icons],
                   get: { archive.browserLayout }, set: { archive.browserLayout = $0 }),
            flag("bitwarden.lockOnSuspend", "密码库在锁屏或睡眠时锁定", false, risk: vaultRisk, privateValue: true,
                 get: { vault.lockOnSuspend }, set: { vault.lockOnSuspend = $0 }),
            integer("bitwarden.idleMinutes", "密码库闲置锁定分钟数（仅 0、5、15、60，0 表示关闭）", 0, 0...60,
                    choices: [0, 5, 15, 60], risk: vaultRisk, privateValue: true,
                    get: { vault.idleMinutes }, set: { vault.idleMinutes = $0 })
        ]
        if let updates, updates.isConfigured {
            result.append(AIConfigField("updates.automatic", "自动检查软件更新", .bool,
                                        risk: "启用后将定期联网查询可用版本。关闭后停止定期检查。",
                                        read: { .bool(updates.automaticallyChecksForUpdates) }, write: { value in
                guard case .bool(let enabled) = value, updates.isConfigured else { throw AIChatToolError.unavailable }
                updates.setAutomaticallyChecksForUpdates(enabled)
            }))
        }
        return result
    }
}
