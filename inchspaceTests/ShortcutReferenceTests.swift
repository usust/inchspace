import AppKit
import Carbon.HIToolbox
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class ShortcutReferenceTests: XCTestCase {
    private typealias Query = ShortcutReference.Query

    private func key(_ flags: Int, _ code: Int, _ label: String) -> AppGlobalShortcut {
        .init(keyCode: UInt32(code), modifiers: UInt32(flags), keyLabel: label)
    }

    private func reference(global: AppGlobalShortcut? = nil, opensLaunchpad: Bool = true,
                           globalUnavailable: Bool = false, captureAvailable: Bool = true, selectionAvailable: Bool = true,
                           tools: [String: AppGlobalShortcut] = [:], failed: Set<String> = []) -> ShortcutReference {
        ShortcutReference(global: global ?? .defaultShortcut, opensLaunchpad: opensLaunchpad, globalUnavailable: globalUnavailable,
                          translation: .init(), captureAvailable: captureAvailable, selectionAvailable: selectionAvailable,
                          tools: tools, unavailableTools: failed)
    }

    func testLegacyReferenceIsSplitIntoIndividuallySearchableActions() {
        let model = reference()
        let byDisplay = Dictionary(grouping: model.entries, by: \.display)
        XCTAssertEqual(model.entries.count, Set(model.entries.map(\.id)).count)
        XCTAssertEqual(model.entries.prefix(3).map(\.title), ["全局唤起启动台", "截图翻译", "划词翻译"])
        XCTAssertEqual(Set(byDisplay.keys), ["⌥ Space", "⌃⌥S", "⌃⌥D", "⇧⌘L", "⇧⌘P", "⌘K", "↑", "↓", "Return", "Esc",
                                             "直接键入", "⌘F", "⌃⌘S", "⌥⌘I", "⌘N", "⌘R", "⌘A", "⇧⌘A", "Delete", "⌘D",
                                             "⌘,", "⌘W", "Space", "⇧⌘D"])
        for entry in model.entries {
            let results = model.results(for: Query(entry.display), unavailableOnly: false)
            XCTAssertEqual(results.map(\.id), byDisplay[entry.display]?.map(\.id), entry.display)
        }
        XCTAssertEqual(model.results(for: Query("  \t "), unavailableOnly: false).count, model.entries.count)
        XCTAssertEqual(model.results(for: Query("图"), unavailableOnly: false).map(\.title), ["截图翻译"])
        XCTAssertEqual(model.results(for: Query("全局 翻译"), unavailableOnly: false).map(\.title), ["截图翻译", "划词翻译"])
        XCTAssertEqual(model.results(for: Query("终端 历史"), unavailableOnly: false).map(\.title), ["终端 · 查找历史"])
        XCTAssertTrue(model.results(for: Query("cmd+Q"), unavailableOnly: false).isEmpty)
    }

    func testAliasOrderAndEquivalentSymbolsPreserveExactlyOneKeyAndAllModifiers() {
        let examples = [
            "⇧⌘P": ["Cmd+Shift+p", "SHIFT + command + P", "  ⇧  ⌘ p  ", "⌘⇧P", "shift ⌘p"],
            "⌃⌥⇧⌘J": ["alt+CONTROL+command+shift+j", "ctrl opt shift cmd J", "⌥+⇧+⌘+⌃+j"],
            "⌘,": ["CMD+,", "command comma"], "⌘+": ["cmd++", "cmd+plus"],
            "⌥ Space": ["option+space", "ALT+空格", "opt+spacebar", "⌥␣"],
            "⇧⌘↩": ["cmd+shift+return", "shift command enter", "⇧⌘回车"],
            "←": ["left", "left arrow"], "⌥↑": ["option+up", "opt + up arrow"],
            "Esc": ["escape", "⎋"], "Return": ["↩", "Enter", "⏎", "↩︎", "↩️"], "Delete": ["⌫", "backspace"],
            "⌥ Forward Delete": ["opt+forward delete", "alt+forwarddelete", "⌥⌦"],
            "⌃ Page Down": ["ctrl+pagedown", "control page down"], "⌥ F12": ["option+f12", "opt F12"]
        ]
        for (display, aliases) in examples {
            guard case .combination = Query(display) else { return XCTFail(display) }
            for alias in aliases { XCTAssertEqual(Query(alias), Query(display), alias) }
        }
        XCTAssertNotEqual(Query("cmd+f"), Query("cmd+shift+f"))
        XCTAssertNotEqual(Query("⌥delete"), Query("⌥forward delete"))
        XCTAssertNotEqual(Query("⌘,"), Query("⌘."))
        XCTAssertNotEqual(Query("↑"), Query("↓"))
    }

    func testMalformedCombinationNeverFallsThroughToPartialTitleOrKeyMatching() {
        let model = reference()
        for term in ["⌘", "cmd", "cmd+", "⌘⌘F", "command+cmd+f", "⌘FF", "⌘搜索", "cmd + F + D", "F+cmd", "F⌘",
                     "bad+cmd+f", "ctrl+opt++f", "⌥⌘ ", "cmd+f12x", "cmd+F1 F2", "cmd+F0003", "cmd+shift+settings"] {
            XCTAssertEqual(Query(term), .invalid, term)
            XCTAssertTrue(model.results(for: Query(term), unavailableOnly: false).isEmpty, term)
        }
        for term in ["f", "s", "k", "w", "d", "f12", "↩︎↩︎"] {
            XCTAssertTrue(model.results(for: Query(term), unavailableOnly: false).isEmpty, term)
        }
    }

    func testOverlappingUsesAreContextualAndRemainDiscoverableWithFilters() throws {
        let model = reference(global: key(cmdKey, kVK_ANSI_F, "f"), globalUnavailable: true, tools: [
            ToolTrigger.search.id: key(cmdKey | shiftKey, kVK_ANSI_F, "F")
        ])
        let matches = model.results(for: Query("cmd+f"), unavailableOnly: false)
        XCTAssertEqual(matches.map(\.title), ["全局唤起启动台", "总览 · 搜索工具和资源", "启动台 · 筛选收藏", "当前工具 · 搜索", "终端 · 查找历史"])
        XCTAssertEqual(model.results(for: Query("⇧⌘F"), unavailableOnly: false).map(\.title), [ToolTrigger.search.title])
        let unavailable = model.results(for: Query("⌘f"), unavailableOnly: true)
        XCTAssertEqual(unavailable.map(\.title), ["全局唤起启动台"])
        XCTAssertEqual(model.uses(of: try XCTUnwrap(unavailable.first)).map(\.id), matches.map(\.id))
        let narrowed = model.results(for: Query("清除屏幕"), unavailableOnly: false)
        let uses = model.uses(of: try XCTUnwrap(narrowed.first))
        XCTAssertEqual(uses.map(\.title), ["搜索工具和资源（终端除外）", "终端 · 清除屏幕"])
        XCTAssertTrue(uses.allSatisfy { !$0.unavailable })
        let restored = reference(global: key(cmdKey | optionKey, kVK_ANSI_B, "B"))
        XCTAssertTrue(restored.results(for: .all, unavailableOnly: true).isEmpty)
        XCTAssertEqual(restored.results(for: Query("cmd+option+b"), unavailableOnly: false).count, 1)
    }

    func testReadOnlyConfiguredActionsAndStatusAreIndependentOfStoredPreferences() throws {
        let suite = "ShortcutReferenceTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let tools: [String: AppGlobalShortcut] = [
            ToolTrigger.search.id: key(optionKey, kVK_ForwardDelete, "Forwarddelete"),
            ToolTrigger.vault.id: key(optionKey, kVK_Delete, "Delete"),
            ToolTrigger.tool(.terminal).id: key(controlKey, kVK_DownArrow, "Down"),
            ToolTrigger.tool(.screenTranslation).id: key(controlKey | optionKey, kVK_ANSI_K, "K"),
            "removed-action": key(controlKey, kVK_ANSI_A, "A")
        ]
        let stored = try JSONEncoder().encode(tools)
        defaults.set(stored, forKey: ToolShortcuts.storageKey)
        let loaded = ToolShortcuts(defaults: defaults)
        let model = reference(opensLaunchpad: false, captureAvailable: false, tools: loaded.keys,
                              failed: [ToolTrigger.search.id, "removed-action"])
        XCTAssertEqual(model.results(for: .all, unavailableOnly: true).map(\.title), ["截图翻译", ToolTrigger.search.title])
        XCTAssertEqual(model.results(for: Query("⌥⌦"), unavailableOnly: true).map(\.title), [ToolTrigger.search.title])
        XCTAssertEqual(model.results(for: Query("⌥⌫"), unavailableOnly: false).map(\.title), [ToolTrigger.vault.title])
        XCTAssertEqual(model.results(for: Query("ctrl+↓"), unavailableOnly: false).map(\.title), ["打开工具 · 终端"])
        XCTAssertEqual(model.results(for: Query("截图翻译"), unavailableOnly: false).map(\.title), ["截图翻译", "打开工具 · 截图翻译"])
        XCTAssertEqual(model.results(for: Query("opt+space"), unavailableOnly: false).map(\.title), ["全局显示或隐藏窗口"])
        XCTAssertEqual(model.entries.filter { $0.scope == .global }.count, 7)
        let replaced = reference(selectionAvailable: false)
        XCTAssertEqual(replaced.results(for: .all, unavailableOnly: true).map(\.title), ["划词翻译"])
        XCTAssertTrue(replaced.results(for: Query("⌥⌫"), unavailableOnly: false).isEmpty)
        XCTAssertEqual(defaults.data(forKey: ToolShortcuts.storageKey), stored)
    }

    func testEscapeDoesNotBypassTheSearchFieldDuringInitialComposition() throws {
        var dismissed = false
        let panel = ShortcutReferencePanel(reference: reference()) { dismissed = true }
        let host = NSHostingView(rootView: panel)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 480, height: 440), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.setMarkedText("候选", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        // AppKit tries key equivalents before the field delegate sees cancelOperation:.
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                  timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil,
                                                  characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                                  isARepeat: false, keyCode: UInt16(kVK_Escape)))
        XCTAssertFalse(window.performKeyEquivalent(with: event))
        XCTAssertFalse(dismissed)
    }

    func testNativePanelHandlesCompositionReturnEscapeAndParentStatusChanges() throws {
        var dismissed = 0
        let view = ShortcutReferencePanel(reference: reference()) { dismissed += 1 }
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 480, height: 440), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.fittingSize.width, 480, accuracy: 1)
        XCTAssertEqual(host.fittingSize.height, 440, accuracy: 1)
        func findField(_ view: NSView) -> NSSearchField? {
            if let field = view as? NSSearchField { return field }
            for child in view.subviews { if let field = findField(child) { return field } }
            return nil
        }
        let field = try XCTUnwrap(findField(host))
        XCTAssertNil(field.recentsAutosaveName)
        XCTAssertEqual(field.maximumRecents, 0)
        let editor = NSTextView()
        func press(_ selector: Selector, consumed: Bool = true) {
            XCTAssertEqual(field.delegate?.control?(field, textView: editor, doCommandBy: selector), consumed)
            host.layoutSubtreeIfNeeded()
        }
        field.stringValue = "cmd+f"
        _ = field.sendAction(field.action, to: field.target)
        host.layoutSubtreeIfNeeded()
        editor.setMarkedText("查", selectedRange: NSRange(location: 1, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        press(#selector(NSResponder.insertNewline(_:)), consumed: false)
        press(#selector(NSResponder.cancelOperation(_:)), consumed: false)
        editor.unmarkText()
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(dismissed, 0)
        host.rootView = ShortcutReferencePanel(reference: reference(globalUnavailable: true)) { dismissed += 1 }
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(field.stringValue, "cmd+f")
        press(#selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(field.stringValue, "")
        XCTAssertEqual(dismissed, 0)
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(dismissed, 0)
        press(#selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(dismissed, 1)
    }
}
