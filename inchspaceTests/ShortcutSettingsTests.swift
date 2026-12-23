import Carbon.HIToolbox
import XCTest
@testable import inchspace

@MainActor final class ShortcutSettingsTests: XCTestCase {
    func testGlobalTriggersCannotInterceptToolAndWindowCommands() {
        for (modifiers, code) in [(cmdKey, kVK_ANSI_D), (cmdKey, kVK_ANSI_E), (cmdKey, kVK_ANSI_9),
                                  (cmdKey | shiftKey, kVK_ANSI_D), (cmdKey | shiftKey, kVK_ANSI_Equal),
                                  (cmdKey | shiftKey, kVK_ANSI_RightBracket), (cmdKey | shiftKey, kVK_ANSI_W),
                                  (cmdKey | optionKey, kVK_ANSI_I), (cmdKey | controlKey, kVK_ANSI_S)] {
            XCTAssertNotNil(ToolShortcuts.reserved(.init(keyCode: UInt32(code), modifiers: UInt32(modifiers), keyLabel: "另一个键盘布局")))
        }
        XCTAssertNil(ToolShortcuts.reserved(.init(keyCode: UInt32(kVK_ANSI_D), modifiers: UInt32(optionKey | cmdKey), keyLabel: "D")))
    }

    func testTriggerConflictsAndIndependentSettings() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let tools = ToolShortcuts(defaults: defaults)
        let translations = TranslationShortcuts()
        let custom = AppGlobalShortcut(keyCode: UInt32(kVK_ANSI_J), modifiers: UInt32(controlKey | optionKey), keyLabel: "J")
        XCTAssertTrue(tools.keys.isEmpty)
        XCTAssertTrue(ToolTrigger.choices.contains(.tool(.projects)))
        XCTAssertTrue(ToolTrigger.choices.contains(.tool(.toolbox)))
        XCTAssertEqual(Set(ToolTrigger.choices.map(\.id)).count, ToolTrigger.choices.count)
        XCTAssertNil(tools.assign(custom, to: .vault, global: .defaultShortcut, translation: translations))
        for key in [custom, translations.capture, translations.selection, AppGlobalShortcut.defaultShortcut,
                    AppGlobalShortcut(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(cmdKey), keyLabel: "C"),
                    AppGlobalShortcut(keyCode: UInt32(kVK_ANSI_J), modifiers: UInt32(shiftKey), keyLabel: "J")] {
            XCTAssertNotNil(tools.assign(key, to: .search, global: .defaultShortcut, translation: translations))
        }
        let restored = ToolShortcuts(defaults: defaults)
        XCTAssertEqual(restored.keys, [ToolTrigger.vault.id: custom])
        restored.clear(.vault)
        XCTAssertTrue(ToolShortcuts(defaults: defaults).keys.isEmpty)
    }

    func testSettingsKeyboardSelectionFollowsTheVisibleResult() throws {
        var selection = SettingsSearchSelection()
        let results = SettingsSearchEntry.matches("快捷键")
        XCTAssertGreaterThanOrEqual(results.count, 2)
        XCTAssertEqual(selection.selected(in: results)?.id, results.first?.id)
        XCTAssertTrue(selection.move(-1, in: results))
        XCTAssertEqual(selection.selected(in: results)?.id, results.first?.id)
        XCTAssertTrue(selection.move(1, in: results))
        XCTAssertEqual(selection.selected(in: results)?.id, results.dropFirst().first?.id)
        XCTAssertTrue(selection.move(200, in: results))
        XCTAssertEqual(selection.selected(in: results)?.id, results.last?.id)
        XCTAssertEqual(selection.selected(in: SettingsSearchEntry.matches("运行历史"))?.action, .runnerHistory)
        XCTAssertFalse(selection.move(1, in: []))
        XCTAssertNil(selection.selected(in: []))
    }

    func testSearchIncludesNestedSettingsAndToolActions() {
        for page in [SidebarDestination.overview, .runner, .desktopPet, .bitwarden] {
            let first = SettingsSearchEntry.matches(page.title).first
            XCTAssertEqual(first?.page, page)
            XCTAssertEqual(first?.title, page.title)
            XCTAssertNil(first?.action)
            XCTAssertNil(first?.petQuery)
        }
        XCTAssertEqual(SettingsSearchEntry.matches("密码库快速查询").first?.anchor, "tools")
        XCTAssertEqual(SettingsSearchEntry.matches("运行历史").first?.action, .runnerHistory)
        for term in ["按任务排查失败", "失败排查", "启动失败", "运行失败"] {
            XCTAssertEqual(SettingsSearchEntry.matches(term).first?.action, .runnerHistory, term)
        }
        for term in ["任务搜索", "搜索任务", "任务状态", "任务分组"] {
            let entry = SettingsSearchEntry.matches(term).first
            XCTAssertEqual(entry?.target, .tool(.runner), term)
            XCTAssertEqual(entry?.action, .runnerDashboard, term)
            XCTAssertEqual(entry?.title, "任务搜索", term)
        }
        XCTAssertEqual(SettingsSearchEntry.matches("按语言查找应用").first?.target, .tool(.appLanguage))
        XCTAssertEqual(SettingsSearchEntry.matches("项目关联对比").first?.target, .tool(.projects))
        XCTAssertEqual(SettingsSearchEntry.matches("绑定 Python 环境").first?.action, .runnerDashboard)
        XCTAssertEqual(SettingsSearchEntry.matches("自定义总览").first?.action, .overviewLayout)
        XCTAssertEqual(SettingsSearchEntry.matches("覆盖或删除前保护本地文件").first?.page, .fileSync)
        XCTAssertEqual(SettingsSearchEntry.matches("永不整理此文件夹").first?.page, .autoArchive)
        XCTAssertTrue(SettingsSearchEntry.matches("全局快捷键").contains { $0.anchor == "shortcuts" })
        XCTAssertTrue(SettingsSearchEntry.matches("密码库 浮窗").contains { $0.anchor == "tools" })
        XCTAssertTrue(SettingsSearchEntry.matches("分屏继承").contains { $0.tab == .terminal && $0.anchor == "session" })
        XCTAssertTrue(SettingsSearchEntry.matches("最近输出").contains { $0.tab == .ai && $0.anchor == "safety" })
        XCTAssertTrue(SettingsSearchEntry.matches("排除应用").contains { $0.page == .desktopPet && $0.petQuery == "排除应用" })
        XCTAssertTrue(SettingsSearchEntry.matches("自动解锁").contains { $0.page == .bitwarden })
        XCTAssertTrue(SettingsSearchEntry.matches("自动解锁").contains { $0.hint?.contains("解锁设置") == true })
        XCTAssertTrue(SettingsSearchEntry.matches("JSON").contains { $0.page == .toolbox })
        XCTAssertTrue(SettingsSearchEntry.matches("  ").isEmpty)
    }
}
