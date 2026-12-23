import Carbon.HIToolbox
import Foundation

/// A description of the displayed keys, never a registration or an executable command.
struct ShortcutReference {
    enum Scope: String, CaseIterable { case global = "全局", application = "应用内" }

    struct Combination: Hashable {
        let modifiers: UInt32
        let key: String

        private static let namedModifiers = [(controlKey, "⌃", "Control"), (optionKey, "⌥", "Option"),
                                             (shiftKey, "⇧", "Shift"), (cmdKey, "⌘", "Command")]

        var display: String {
            let symbols = Self.namedModifiers.compactMap { modifiers & UInt32($0.0) != 0 ? $0.1 : nil }.joined()
            return symbols + (symbols.isEmpty || key.count == 1 ? "" : " ") + key
        }

        var spokenName: String {
            let names = Self.namedModifiers.compactMap { modifiers & UInt32($0.0) != 0 ? $0.2 : nil }
            return (names + [key]).joined(separator: " + ")
        }

        init(_ shortcut: AppGlobalShortcut) {
            modifiers = shortcut.modifiers
            key = Self.keyName(shortcut.keyLabel) ?? shortcut.keyLabel
        }

        init(modifiers: UInt32, key: String) {
            self.modifiers = modifiers
            self.key = key
        }

        // A recorded key may have a localized label. Keep the user's layout and
        // only normalize known aliases, including the names stored by settings.
        static func keyName(_ label: String) -> String? {
            let name = label.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            switch name {
            case "space", "spacebar", "空格", "空格键", "␣": return "Space"
            case "enter", "return", "↩", "⏎", "回车": return "Return"
            case "escape", "esc", "⎋", "\u{1b}": return "Esc"
            case "del", "delete", "backspace", "⌫": return "Delete"
            case "forwarddelete", "forward delete", "⌦": return "Forward Delete"
            case "tab", "⇥": return "Tab"
            case "up", "up arrow", "uparrow", "↑": return "↑"
            case "down", "down arrow", "downarrow", "↓": return "↓"
            case "left", "left arrow", "leftarrow", "←": return "←"
            case "right", "right arrow", "rightarrow", "→": return "→"
            case "home", "end": return name.capitalized
            case "pageup", "page up": return "Page Up"
            case "pagedown", "page down": return "Page Down"
            case "comma": return ","
            case "plus": return "+"
            case "minus": return "-"
            default:
                if name.count == 1 { return name.uppercased() }
                if name.first == "f", let number = Int(name.dropFirst()), (1...20).contains(number),
                   name == "f\(number)" { return name.uppercased() }
                return nil
            }
        }
    }

    enum Query: Equatable {
        case all, name([String]), combination(Combination), invalid

        private static let modifiers: [String: Int] = [
            "⌘": cmdKey, "cmd": cmdKey, "command": cmdKey,
            "⌥": optionKey, "opt": optionKey, "alt": optionKey, "option": optionKey,
            "⌃": controlKey, "ctrl": controlKey, "control": controlKey,
            "⇧": shiftKey, "shift": shiftKey
        ]

        init(_ text: String) {
            var remaining = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                .replacingOccurrences(of: "\u{FE0E}", with: "").replacingOccurrences(of: "\u{FE0F}", with: "")
            guard !remaining.isEmpty else { self = .all; return }
            var flags: UInt32 = 0
            while let first = remaining.first {
                let token = Self.modifiers[String(first)] != nil ? String(first)
                    : String(remaining.prefix { !$0.isWhitespace && $0 != "+" && Self.modifiers[String($0)] == nil })
                guard let modifier = Self.modifiers[token] else { break }
                guard flags & UInt32(modifier) == 0 else { self = .invalid; return }
                flags |= UInt32(modifier)
                remaining = remaining.dropFirst(token.count).trimmingCharacters(in: .whitespacesAndNewlines)
                if remaining.hasPrefix("+") {
                    if remaining == "+", token.count == 1 { break } // The plus key in ⌘+.
                    remaining = remaining.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            // A single Chinese character is still a useful action-name search.
            if let key = Combination.keyName(remaining),
               flags != 0 || key.count > 1 || key.first?.isASCII == true || "↑↓←→".contains(key) {
                self = .combination(Combination(modifiers: flags, key: key))
            } else if flags != 0 || remaining.contains(where: { $0 == "+" || Self.modifiers[String($0)] != nil }) {
                self = .invalid
            } else {
                self = .name(remaining.split(whereSeparator: \.isWhitespace).map(String.init))
            }
        }
    }

    struct Entry: Identifiable {
        let id: String
        let scope: Scope
        let title: String
        let combination: Combination?
        let unavailable: Bool
        var display: String { combination?.display ?? "直接键入" }

        func matches(_ query: Query) -> Bool {
            switch query {
            case .all: return true
            case .invalid: return false
            case .combination(let key): return combination == key
            case .name(let words):
                let text = scope.rawValue + " " + title + (combination == nil ? " " + display : "")
                return words.allSatisfy { text.localizedCaseInsensitiveContains($0) }
            }
        }
    }

    let entries: [Entry]
    private let uses: [Combination: [Entry]]

    init(global: AppGlobalShortcut, opensLaunchpad: Bool, globalUnavailable: Bool,
         translation: TranslationShortcuts, captureAvailable: Bool, selectionAvailable: Bool,
         tools: [String: AppGlobalShortcut], unavailableTools: Set<String>) {
        var rows = [Entry]()
        func add(_ id: String, _ title: String, _ shortcut: AppGlobalShortcut, unavailable: Bool) {
            rows.append(Entry(id: id, scope: .global, title: title, combination: Combination(shortcut), unavailable: unavailable))
        }
        add("window", opensLaunchpad ? "全局唤起启动台" : "全局显示或隐藏窗口", global, unavailable: globalUnavailable)
        for action in TranslationShortcuts.Action.allCases {
            add("translate." + action.rawValue, action.rawValue, translation[action],
                unavailable: action == .capture ? !captureAvailable : !selectionAvailable)
        }
        for trigger in ToolTrigger.choices {
            guard let key = tools[trigger.id] else { continue }
            // The translation page is a separate action from taking a screenshot.
            let title = if case .tool = trigger { "打开工具 · " + trigger.title } else { trigger.title }
            add("trigger." + trigger.id, title, key, unavailable: unavailableTools.contains(trigger.id))
        }
        entries = rows + Self.applicationEntries
        var grouped = [Combination: [Entry]]()
        for entry in entries {
            if let key = entry.combination { grouped[key, default: []].append(entry) }
        }
        uses = grouped
    }

    func results(for query: Query, unavailableOnly: Bool) -> [Entry] {
        entries.filter { (!unavailableOnly || $0.unavailable) && $0.matches(query) }
    }

    /// A shared combination can have different meanings on different pages.
    /// Keep those contexts available even when a name or status hides a row.
    func uses(of entry: Entry) -> [Entry] {
        guard let key = entry.combination else { return [] }
        return uses[key] ?? []
    }

    private static let applicationEntries: [Entry] = {
        func item(_ title: String, _ key: String?, _ modifiers: Int = 0) -> Entry {
            Entry(id: "app." + title, scope: .application, title: title,
                  combination: key.map { Combination(modifiers: UInt32(modifiers), key: $0) }, unavailable: false)
        }
        return [
            item("打开启动台", "L", shiftKey | cmdKey),
            item("搜索工具和资源", "P", shiftKey | cmdKey),
            item("搜索工具和资源（终端除外）", "K", cmdKey),
            item("总览 · 搜索工具和资源", "F", cmdKey),
            item("选择上一条搜索结果", "↑"), item("选择下一条搜索结果", "↓"),
            item("打开搜索结果", "Return"), item("取消搜索", "Esc"),
            item("启动台 · 直接筛选收藏", nil), item("启动台 · 筛选收藏", "F", cmdKey),
            item("启动台 · 取起或放置入口", "Space"),
            item("显示或隐藏侧栏", "S", controlKey | cmdKey),
            item("显示或隐藏检查器", "I", optionKey | cmdKey),
            item("当前工具 · 新建", "N", cmdKey), item("当前工具 · 刷新", "R", cmdKey), item("当前工具 · 搜索", "F", cmdKey),
            item("全选可见项", "A", cmdKey), item("清除选择", "A", shiftKey | cmdKey),
            item("列表 · 执行所选项目", "Return"), item("列表 · 清除选择", "Esc"),
            item("删除所选", "Delete"), item("复制对象", "D", cmdKey),
            item("终端 · 新建会话", "N", cmdKey), item("终端 · 查找历史", "F", cmdKey),
            item("终端 · 清除屏幕", "K", cmdKey), item("终端 · 左右分屏", "D", cmdKey),
            item("终端 · 上下分屏", "D", shiftKey | cmdKey), item("终端 · 显示或隐藏 AI 助手", "I", optionKey | cmdKey),
            item("打开设置", ",", cmdKey), item("关闭窗口", "W", cmdKey)
        ]
    }()
}
