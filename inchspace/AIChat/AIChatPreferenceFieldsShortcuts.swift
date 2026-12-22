import Carbon.HIToolbox
import Foundation

extension AIChatPreferenceFields {
    static func shortcutFields(_ visibility: AppVisibilityController, translation: ScreenTranslationController,
                               tools: ToolShortcuts) -> [AIConfigField] {
        let format = "（按 ctrl+opt+shift+cmd 顺序选修饰键，末尾加小写键名，如 opt+space）"
        func field(_ key: String, _ title: String, _ initial: AppGlobalShortcut,
                   get: @escaping () -> AppGlobalShortcut,
                   set: @escaping (AppGlobalShortcut) throws -> Void) -> AIConfigField {
            text("shortcuts.\(key)", title + format, Shortcut.encode(initial), 40,
                 privateValue: false, valid: { Shortcut.parse($0) != nil },
                 get: { Shortcut.encode(get()) }, set: { string in
                     guard let key = Shortcut.parse(string) else { throw AIChatToolError.invalidCall }
                     try set(key)
                 })
        }
        var result = [field("global", "全局唤起快捷键", .defaultShortcut,
                            get: { visibility.preferences.shortcut }, set: { key in
            guard visibility.setGlobalShortcut(key) else { throw AIChatToolError.unavailable }
        })]
        for action in TranslationShortcuts.Action.allCases {
            result.append(field(action == .capture ? "capture" : "selection", action.rawValue + "快捷键",
                                TranslationShortcuts()[action], get: { translation.shortcuts[action] }, set: { key in
                guard translation.setShortcut(key, for: action, global: visibility.preferences.shortcut) == nil
                else { throw AIChatToolError.unavailable }
            }))
        }
        for trigger in ToolTrigger.choices {
            let key: String
            switch trigger {
            case .search: key = "search"
            case .vault: key = "quickVault"
            case .tool(let page): key = "tool" + page.rawValue.prefix(1).uppercased() + page.rawValue.dropFirst()
            }
            result.append(text("shortcuts.\(key)", trigger.title + "快捷键，none 表示移除" + format,
                               "none", 40, privateValue: false, valid: { $0 == "none" || Shortcut.parse($0) != nil },
                               get: { tools.keys[trigger.id].map(Shortcut.encode) ?? "none" }, set: { string in
                if string == "none" { tools.clear(trigger); return }
                guard let shortcut = Shortcut.parse(string) else { throw AIChatToolError.invalidCall }
                guard tools.assign(shortcut, to: trigger, global: visibility.preferences.shortcut,
                                   translation: translation.shortcuts) == nil else { throw AIChatToolError.unavailable }
            }))
        }
        return result
    }

    /// Model-facing names describe physical keys. Labels, Carbon codes and modifiers are local,
    /// so a request cannot supply one label while registering a different combination.
    private enum Shortcut {
        static let modifiers = [("ctrl", controlKey), ("opt", optionKey), ("shift", shiftKey), ("cmd", cmdKey)]
        static let codes: [String: Int] = {
            let alphanumerics = [kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F,
                                 kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L,
                                 kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R,
                                 kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X,
                                 kVK_ANSI_Y, kVK_ANSI_Z, kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3,
                                 kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
            var values = Dictionary(uniqueKeysWithValues: zip("abcdefghijklmnopqrstuvwxyz0123456789".map(String.init), alphanumerics))
            for (index, code) in [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9,
                                  kVK_F10, kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17,
                                  kVK_F18, kVK_F19, kVK_F20].enumerated() { values["f\(index + 1)"] = code }
            return values.merging([
                "space": kVK_Space, "return": kVK_Return, "tab": kVK_Tab, "delete": kVK_Delete,
                "forwarddelete": kVK_ForwardDelete, "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp,
                "pagedown": kVK_PageDown, "left": kVK_LeftArrow, "right": kVK_RightArrow,
                "up": kVK_UpArrow, "down": kVK_DownArrow, "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal,
                "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket, "\\": kVK_ANSI_Backslash,
                ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period,
                "/": kVK_ANSI_Slash, "`": kVK_ANSI_Grave
            ], uniquingKeysWith: { first, _ in first })
        }()

        static func encode(_ key: AppGlobalShortcut) -> String {
            guard let name = codes.first(where: { UInt32($0.value) == key.keyCode })?.key else { return "" }
            let flags = modifiers.compactMap { key.modifiers & UInt32($0.1) != 0 ? $0.0 : nil }
            return (flags + [name]).joined(separator: "+")
        }

        static func parse(_ text: String) -> AppGlobalShortcut? {
            let parts = text.components(separatedBy: "+")
            guard let name = parts.last, let code = codes[name] else { return nil }
            var mask: UInt32 = 0
            for flag in parts.dropLast() {
                guard let item = modifiers.first(where: { $0.0 == flag }) else { return nil }
                mask |= UInt32(item.1)
            }
            let key = AppGlobalShortcut(keyCode: UInt32(code), modifiers: mask,
                                        keyLabel: name.count == 1 ? name.uppercased() : name.capitalized)
            guard key.hasActivationModifier, encode(key) == text, ToolShortcuts.reserved(key) == nil else { return nil }
            return key
        }
    }
}
