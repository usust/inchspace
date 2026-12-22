import AppKit
import Carbon.HIToolbox
import Combine

/// Extra triggers are deliberately unassigned on new installs. They only open local UI.
enum ToolTrigger: Hashable, Identifiable {
    case vault, search, tool(SidebarDestination)
    var id: String {
        switch self { case .vault: "quickVault"; case .search: "search"; case .tool(let page): "tool." + page.rawValue }
    }
    var title: String {
        switch self { case .vault: "密码库快速查询"; case .search: "全局搜索"; case .tool(let page): page.title }
    }
    static var choices: [Self] { [.vault, .search] + SidebarDestination.allCases.map(Self.tool) }

    func open() {
        switch self {
        case .vault: BitwardenQuickPanel.shared.toggle()
        case .search: AppVisibilityController.shared.openSearch()
        case .tool(let page): AppVisibilityController.shared.review(.tool(page))
        }
    }
}

@MainActor
final class ToolShortcuts: ObservableObject {
    static let shared = ToolShortcuts()
    static let storageKey = "navigation.toolShortcuts"
    @Published private(set) var keys: [String: AppGlobalShortcut] = [:]
    @Published private(set) var unavailable = Set<String>()
    private let defaults: UserDefaults
    private var managers: [String: GlobalHotKeyManager] = [:]
    private var active = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        guard let data = defaults.data(forKey: Self.storageKey),
              let saved = try? JSONDecoder().decode([String: AppGlobalShortcut].self, from: data) else { return }
        for trigger in ToolTrigger.choices {
            guard let key = saved[trigger.id], key.hasActivationModifier, key.keyCode <= 127,
                  !key.opensLaunchpadInApp, keys.values.allSatisfy({ !$0.usesSameKeys(as: key) }) else { continue }
            keys[trigger.id] = key
        }
    }

    func owner(_ key: AppGlobalShortcut, except action: ToolTrigger? = nil) -> String? {
        ToolTrigger.choices.first { $0 != action && keys[$0.id]?.usesSameKeys(as: key) == true }?.title
    }

    // Compare physical keys rather than translated labels, including both ways to type ⌘+.
    private static let menuKeys: [UInt32: Set<Int>] = [
        UInt32(cmdKey): [kVK_ANSI_A, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F, kVK_ANSI_G,
                         kVK_ANSI_H, kVK_ANSI_K, kVK_ANSI_L, kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_Q,
                         kVK_ANSI_R, kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X,
                         kVK_ANSI_Z, kVK_ANSI_Comma, kVK_ANSI_Minus, kVK_ANSI_Equal, kVK_ANSI_Grave,
                         kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                         kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9],
        UInt32(cmdKey | shiftKey): [kVK_ANSI_A, kVK_ANSI_D, kVK_ANSI_G, kVK_ANSI_W, kVK_ANSI_Z,
                                    kVK_ANSI_LeftBracket, kVK_ANSI_RightBracket, kVK_ANSI_Equal],
        UInt32(cmdKey | optionKey): [kVK_ANSI_H, kVK_ANSI_I],
        UInt32(cmdKey | controlKey): [kVK_ANSI_S, kVK_ANSI_F]
    ]

    static func reserved(_ key: AppGlobalShortcut) -> String? {
        if key.opensLaunchpadInApp { return "应用内打开启动台" }
        if key.modifiers == UInt32(cmdKey | shiftKey) && key.keyCode == UInt32(kVK_ANSI_P) { return "应用内搜索工具和资源" }
        if menuKeys[key.modifiers]?.contains(Int(key.keyCode)) == true {
            return "常用菜单命令"
        }
        return nil
    }

    func assign(_ key: AppGlobalShortcut, to action: ToolTrigger, global: AppGlobalShortcut,
                translation: TranslationShortcuts) -> String? {
        guard key.hasActivationModifier else { return "请同时按下 ⌘、⌥ 或 ⌃ 中的至少一个键。" }
        if let conflict = Self.reserved(key) ?? owner(key, except: action) { return "该快捷键已用于\(conflict)。" }
        if key.usesSameKeys(as: global) { return "该快捷键已用于唤起寸空间。" }
        if let other = TranslationShortcuts.Action.allCases.first(where: { translation[$0].usesSameKeys(as: key) }) {
            return "该快捷键已用于\(other.rawValue)。"
        }
        if active && !manager(for: action).register(key) { return "该快捷键已被系统或其他应用占用。" }
        unavailable.remove(action.id)
        keys[action.id] = key
        persist()
        return nil
    }

    func clear(_ action: ToolTrigger) {
        managers.removeValue(forKey: action.id)?.suspend()
        keys.removeValue(forKey: action.id)
        unavailable.remove(action.id)
        persist()
    }

    func suspend() { managers.values.forEach { $0.suspend() } }
    func start() { active = true; resume() }
    func resume() {
        guard active else { return }
        var failed = Set<String>()
        for action in ToolTrigger.choices {
            guard let key = keys[action.id] else { continue }
            guard Self.reserved(key) == nil, key.reservedAction == nil,
                  !key.usesSameKeys(as: AppVisibilityController.shared.preferences.shortcut),
                  manager(for: action).register(key) else { failed.insert(action.id); continue }
        }
        unavailable = failed
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(keys) { defaults.set(data, forKey: Self.storageKey) }
    }

    private func manager(for action: ToolTrigger) -> GlobalHotKeyManager {
        if let existing = managers[action.id] { return existing }
        let index = ToolTrigger.choices.firstIndex(of: action) ?? ToolTrigger.choices.count
        let manager = GlobalHotKeyManager(identifier: UInt32(100 + index))
        manager.action = { action.open() }
        managers[action.id] = manager
        return manager
    }
}
