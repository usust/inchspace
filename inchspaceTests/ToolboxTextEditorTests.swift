import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class ToolboxTextEditorTests: XCTestCase {
    private let insertion = NSRange(location: NSNotFound, length: 0)

    func testTypingLiteralCSVPreservesQuotesDashesAndLineEndings() throws {
        let host = Host("id,body\n1,")
        defer { host.window.close() }
        let editor = try host.editor()
        XCTAssertEqual(editor.accessibilityLabel(), "输入")
        XCTAssertFalse(editor.isRichText)
        XCTAssertFalse(editor.drawsBackground)
        XCTAssertFalse(editor.isAutomaticQuoteSubstitutionEnabled)
        XCTAssertFalse(editor.isAutomaticDashSubstitutionEnabled)
        XCTAssertFalse(editor.isAutomaticTextReplacementEnabled)
        XCTAssertFalse(editor.smartInsertDeleteEnabled)
        host.window.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: host.text.utf16.count, length: 0))
        for character in #""ok, yes -- ""quoted""""# {
            editor.insertText(String(character), replacementRange: insertion)
        }
        editor.insertText("\r\n2,\"a\tb\"", replacementRange: insertion)
        XCTAssertEqual(host.text, "id,body\n1,\"ok, yes -- \"\"quoted\"\"\"\r\n2,\"a\tb\"")
        let output = try ToolboxDelimitedText.convert(host.text, format: .csv, firstRowAsKeys: true)
        let rows = try JSONDecoder().decode([[String: String]].self, from: Data(output.json.utf8))
        XCTAssertEqual(rows, [["id": "1", "body": "ok, yes -- \"quoted\""], ["id": "2", "body": "a\tb"]])
    }

    func testCompositionSurvivesRefreshAndOnlyCommitsFinalText() throws {
        let host = Host("已有")
        defer { host.window.close() }
        let editor = try host.editor()
        editor.setSelectedRange(NSRange(location: 2, length: 0))
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: insertion)
        host.refresh()
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertEqual(editor.string, "已有ni")
        XCTAssertEqual(host.text, "已有")
        editor.insertText("你", replacementRange: insertion)
        XCTAssertEqual(host.text, "已有你")
        editor.setMarkedText("hao", selectedRange: NSRange(location: 3, length: 0), replacementRange: insertion)
        editor.unmarkText()
        XCTAssertEqual(host.text, "已有你hao")
    }

    func testUTF8SelectionAndPrivateUndoSurviveOnlyTheCurrentDraft() throws {
        let host = Host("café")
        defer { host.window.close() }
        let editor = try host.editor()
        let selection = NSRange(location: 3, length: 1)
        editor.setSelectedRange(selection)
        host.refresh()
        XCTAssertEqual(editor.selectedRange(), selection)
        editor.insertText("e\u{301}", replacementRange: insertion)
        XCTAssertTrue(host.text.utf8.elementsEqual("cafe\u{301}".utf8))
        let undo = try XCTUnwrap(editor.undoManager)
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        XCTAssertTrue(host.text.utf8.elementsEqual("café".utf8))
        undo.redo()
        XCTAssertTrue(host.text.utf8.elementsEqual("cafe\u{301}".utf8))
        host.text = "café"
        host.refresh()
        XCTAssertTrue(editor.string.utf8.elementsEqual(host.text.utf8))
        XCTAssertFalse(undo.canUndo)
        host.id = UUID()
        host.refresh()
        XCTAssertFalse(try host.editor().undoManager === undo)
        editor.insertText("过期输入", replacementRange: insertion)
        XCTAssertEqual(host.text, "café")
    }

    func testDisabledAndExternallyReplacedDraftRejectPendingEdits() throws {
        let host = Host("old")
        defer { host.window.close() }
        let editor = try host.editor()
        host.text = "changed elsewhere"
        editor.insertText("late", replacementRange: insertion)
        XCTAssertEqual(host.text, "changed elsewhere")
        host.refresh()
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: insertion)
        host.enabled = false
        host.refresh()
        XCTAssertFalse(editor.isEditable)
        XCTAssertFalse(editor.isSelectable)
        XCTAssertFalse(editor.hasMarkedText())
        XCTAssertEqual(host.text, "changed elsewhere")
        XCTAssertEqual(editor.string, host.text)
        host.enabled = true
        host.refresh()
        XCTAssertTrue(editor.isEditable)
        XCTAssertTrue(editor.isSelectable)
    }

    func testLongMultilineEntryRevealsTheInsertionPoint() throws {
        let host = Host("")
        defer { host.window.close() }
        let editor = try host.editor()
        host.window.makeFirstResponder(editor)
        let text = String(repeating: "line\tvalue\r\n", count: 150)
        editor.insertText(text, replacementRange: insertion)
        host.refresh()
        XCTAssertEqual(editor.selectedRange().location, text.utf16.count)
        XCTAssertGreaterThan(editor.frame.height, editor.visibleRect.height)
        XCTAssertGreaterThan(editor.visibleRect.minY, 0)
        XCTAssertGreaterThanOrEqual(editor.visibleRect.maxY, editor.frame.maxY - 5)
        XCTAssertEqual(host.text, text)
    }

    @MainActor private final class Host {
        let window: NSWindow
        private let view = NSHostingView(rootView: AnyView(EmptyView()))
        var text: String
        var enabled = true
        var id = UUID()

        init(_ text: String) {
            _ = NSApplication.shared
            self.text = text
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 160),
                              styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            refresh()
        }

        func refresh() {
            let binding = Binding(get: { [weak self] in self?.text ?? "" }, set: { [weak self] in self?.text = $0 })
            view.rootView = AnyView(ToolboxTextEditor(text: binding, label: "输入").disabled(!enabled).id(id))
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        }

        func editor() throws -> NSTextView {
            func find(in view: NSView) -> NSTextView? {
                if let editor = view as? NSTextView { return editor }
                for child in view.subviews {
                    if let editor = find(in: child) { return editor }
                }
                return nil
            }
            return try XCTUnwrap(find(in: view))
        }
    }
}
