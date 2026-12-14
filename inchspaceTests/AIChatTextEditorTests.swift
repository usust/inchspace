import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class AIChatTextEditorTests: XCTestCase {
    func testReturnAndShiftReturnUseTheCurrentSelectionAndIgnoreKeyRepeat() throws {
        let draft = Draft("abc")
        let editor = makeEditor(draft)
        editor.setSelectedRange(NSRange(location: 1, length: 1))
        editor.keyDown(with: try key(36, modifiers: .shift))
        XCTAssertEqual(draft.text, "a\nc")
        XCTAssertEqual(draft.submissions, 0)
        editor.keyDown(with: try key(36))
        editor.keyDown(with: try key(36, isRepeat: true))
        XCTAssertEqual(draft.submissions, 1)
        editor.keyDown(with: try key(53))
        XCTAssertEqual(draft.cancellations, 1)
        draft.text = "  \n"
        editor.update(draft.composer, enabled: true)
        editor.keyDown(with: try key(76))
        XCTAssertEqual(draft.submissions, 1)
    }

    func testMarkedTextSurvivesViewUpdateAndReturnDoesNotSubmit() throws {
        let draft = Draft("测试")
        let editor = makeEditor(draft)
        let insertion = NSRange(location: NSNotFound, length: 0)
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: insertion)
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertTrue(draft.isComposing)
        editor.update(draft.composer, enabled: true)
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertEqual(editor.string, "测试ni")
        XCTAssertEqual(draft.text, "测试")
        editor.insertText("你", replacementRange: insertion)
        XCTAssertEqual(draft.text, "测试你")
        XCTAssertFalse(draft.isComposing)
        editor.setMarkedText("hao", selectedRange: NSRange(location: 3, length: 0), replacementRange: insertion)
        XCTAssertTrue(draft.isComposing)
        editor.keyDown(with: try key(36))
        XCTAssertEqual(draft.submissions, 0)
    }

    func testUnmarkingEnablesDraftActionsAndPublishesCommittedText() {
        let draft = Draft("已有草稿")
        let editor = makeEditor(draft)
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(draft.isComposing)
        XCTAssertEqual(draft.text, "已有草稿")
        editor.unmarkText()
        XCTAssertFalse(draft.isComposing)
        XCTAssertEqual(draft.text, "已有草稿ni")
    }

    func testFirstInputAndImmediateReturnUseCurrentDraftBeforeViewRefresh() async throws {
        _ = NSApplication.shared
        let suite = "AIChatInput.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = URL.temporaryDirectory.appending(path: suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let settings = TerminalAISettings(defaults: defaults, keyStore: EmptyKeys())
        try settings.apply(.init(service: .ollama, baseURL: TerminalAIService.ollama.defaultBaseURL, model: "test"), apiKeyDraft: "")
        var attempts = 0
        let store = AIChatStore(database: AIChatPersistence(fileURL: directory.appending(path: "chat.sqlite"))) { _ in
            attempts += 1
            throw URLError(.notConnectedToInternet)
        }
        await store.start(settings: settings)
        let chat = try XCTUnwrap(store.selected)
        let host = NSHostingView(rootView: AIChatConversationView(store: store, chat: chat, settings: settings, focusRequest: 0))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        let editor = try XCTUnwrap(window.firstResponder as? AIChatTextEditor.Editor)
        editor.insertText("一段代码", replacementRange: editor.selectedRange())
        editor.keyDown(with: try key(36))
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(chat.info.draft, "一段代码")
        await store.prepareForTermination()
    }

    func testExternalChangesPlaceCursorAtEndAndUndoIsPrivate() {
        let draft = Draft("a")
        let editor = makeEditor(draft)
        XCTAssertFalse(editor.isRichText)
        XCTAssertFalse(editor.isAutomaticQuoteSubstitutionEnabled)
        XCTAssertFalse(editor.isAutomaticDashSubstitutionEnabled)
        XCTAssertNotNil(editor.undoManager)
        XCTAssertFalse(editor.undoManager === makeEditor(Draft("")).undoManager)
        editor.insertNewline(nil)
        XCTAssertTrue(editor.undoManager?.canUndo == true)
        draft.text = "新的草稿 📝"
        editor.update(draft.composer, enabled: true)
        XCTAssertEqual(editor.string, draft.text)
        XCTAssertEqual(editor.selectedRange().location, draft.text.utf16.count)
        XCTAssertFalse(editor.undoManager?.canUndo == true)
    }

    func testEditorGrowsWithWrappingAndStopsAtScrollLimit() {
        let height = AIChatTextEditor.Editor.height
        XCTAssertEqual(height("", 300), 44)
        XCTAssertGreaterThan(height("a\nb\n", 300), 44)
        let line = String(repeating: "多行文本", count: 8)
        XCTAssertGreaterThan(height(line, 100), height(line, 500))
        XCTAssertEqual(height(String(repeating: "一行代码\n", count: 1_000), 300), 168)
    }

    func testRestoringLongDraftFocusesAndRevealsTheInsertionPoint() throws {
        _ = NSApplication.shared
        let draft = Draft(String(repeating: "一行代码\n", count: 200))
        draft.isFocused = true
        let host = NSHostingView(rootView: draft.composer.frame(width: 320, height: 240))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let editor = try XCTUnwrap(window.firstResponder as? AIChatTextEditor.Editor)
        let scroll = try XCTUnwrap(editor.enclosingScrollView)
        XCTAssertEqual(scroll.frame.height, 168)
        XCTAssertGreaterThan(editor.frame.height, scroll.frame.height)
        XCTAssertEqual(editor.visibleRect.maxY, editor.frame.height, accuracy: 4)
    }

    private func makeEditor(_ draft: Draft) -> AIChatTextEditor.Editor {
        _ = NSApplication.shared
        let editor = AIChatTextEditor.Editor(frame: NSRect(x: 0, y: 0, width: 300, height: 44))
        editor.configure()
        editor.update(draft.composer, enabled: true)
        return editor
    }

    private func key(_ code: UInt16, modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false) throws -> NSEvent {
        let characters = code == 53 ? "\u{1B}" : "\r"
        return try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                             windowNumber: 0, context: nil, characters: characters,
                                             charactersIgnoringModifiers: characters, isARepeat: isRepeat, keyCode: code))
    }

    private struct EmptyKeys: TerminalAIKeyStore {
        func apiKey(account: String) throws -> String { "" }
        func saveAPIKey(_ key: String, account: String) throws { XCTFail() }
        func deleteAPIKey(account: String) throws { XCTFail() }
    }

    @MainActor
    private final class Draft {
        var text: String
        var isFocused = false
        var isComposing = false
        var submissions = 0
        var cancellations = 0
        init(_ text: String) { self.text = text }

        var composer: AIChatTextEditor {
            AIChatTextEditor(text: Binding(get: { self.text }, set: { self.text = $0 }), placeholder: "输入问题",
                             isFocused: Binding(get: { self.isFocused }, set: { self.isFocused = $0 }),
                             isComposing: Binding(get: { self.isComposing }, set: { self.isComposing = $0 }),
                             onSubmit: { self.submissions += 1 }, onCancel: { self.cancellations += 1 })
        }
    }
}
