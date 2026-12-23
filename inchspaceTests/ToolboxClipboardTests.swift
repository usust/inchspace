import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class ToolboxClipboardTests: XCTestCase {
    func testStrictUTF8ClipboardKeepsBOMAndLineEndings() throws {
        _ = NSApplication.shared
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let value = "\u{FEFF}first\r\nsecond\rthird\n"
        write(value, to: pasteboard)

        let pasted = try XCTUnwrap(ToolboxClipboard.text(from: pasteboard))
        XCTAssertTrue(pasted.utf8.elementsEqual(value.utf8))
    }

    func testInvalidUTF8DoesNotSilentlyChangeSourceBytes() throws {
        _ = NSApplication.shared
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setData(Data([0xC3, 0x28]), forType: .string))
        XCTAssertTrue(pasteboard.writeObjects([item]))
        XCTAssertNil(ToolboxClipboard.text(from: pasteboard))
        let host = Host("original")
        defer { host.window.close() }
        let editor = try host.editor()
        editor.selectAll(nil)
        XCTAssertFalse(editor.readSelection(from: pasteboard, type: .string))
        XCTAssertEqual(host.text, "original")
    }

    func testEditorHandlesLegacyStringTypeAndReplacesSelectionByteForByte() throws {
        let host = Host("left+right")
        defer { host.window.close() }
        let editor = try host.editor()
        XCTAssertEqual(editor.accessibilityLabel(), "输入")

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let values = [
            "\u{FEFF}A\r\nB\rC\n",
            "\u{FEFF}\u{FEFF}B\rC",
            "\u{FEFF}"
        ]
        for value in values {
            host.text = "left+right"
            host.refresh()
            let editor = try host.editor()
            editor.setSelectedRange(NSRange(location: 4, length: 1))
            // macOS rejects NSStringPboardType as a UTI when writing a test
            // item. AppKit can still pass that legacy type to the read callback,
            // so keep the actual item public UTF-8 and invoke that callback type.
            write(value, to: pasteboard)

            XCTAssertTrue(editor.readSelection(from: pasteboard,
                                               type: NSPasteboard.PasteboardType(rawValue: ToolboxClipboard.legacyStringType)))
            XCTAssertTrue(host.text.utf8.elementsEqual(("left" + value + "right").utf8))
        }
    }

    func testEditorRetainsCRLFWhenPastingPublicStringType() throws {
        let host = Host("before")
        defer { host.window.close() }
        let editor = try host.editor()
        editor.setSelectedRange(NSRange(location: 0, length: host.text.utf16.count))

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let value = "A\r\nB\rC\n"
        write(value, to: pasteboard)
        XCTAssertTrue(editor.readSelection(from: pasteboard))
        XCTAssertTrue(host.text.utf8.elementsEqual(value.utf8))
    }

    private func write(_ value: String, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        let data = Data(value.utf8)
        XCTAssertTrue(item.setData(data, forType: .string))
        XCTAssertTrue(pasteboard.writeObjects([item]))
    }

    @MainActor
    private final class Host {
        let window: NSWindow
        private let view = NSHostingView(rootView: AnyView(EmptyView()))
        var text: String
        private var id = UUID()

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
            let binding = Binding(get: { [weak self] in self?.text ?? "" },
                                  set: { [weak self] in self?.text = $0 })
            view.rootView = AnyView(ToolboxTextEditor(text: binding, label: "输入").id(id))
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
