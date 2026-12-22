import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class RadixCalculatorViewTests: XCTestCase {
    func testFocusedFieldAcceptsReturnEqualsAndNewInputAfterKeypadResult() throws {
        let calculator = RadixCalculator()
        let window = makeWindow(calculator)
        defer { window.close() }
        settle(window)
        let register = calculator.register

        func type(_ text: String) throws {
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            if text == "\r" { editor.insertNewline(nil) }
            else { editor.insertText(text, replacementRange: editor.selectedRange()) }
            settle(window)
            XCTAssertEqual(editor.string, register.expression)
        }

        try type("12+33")
        try type("\r")
        XCTAssertEqual(register.expression, "45")
        try type("+2")
        try type("=")
        XCTAssertEqual(register.expression, "47")
        try type("9")
        XCTAssertEqual(register.expression, "9")
        register.press("+")
        settle(window)
        try type("3")
        register.press("=")
        settle(window)
        XCTAssertEqual(register.expression, "12")
        XCTAssertEqual(register.history.map(\.result), ["12", "47", "45"])
        try type("8")
        XCTAssertEqual(register.expression, "8")
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertFalse(editor.isAutomaticDataDetectionEnabled)
        XCTAssertFalse(editor.isAutomaticDashSubstitutionEnabled)
        editor.insertText("+2", replacementRange: editor.selectedRange())
        editor.insertNewline(nil)
        settle(window)
        XCTAssertEqual(register.history.first?.result, "10")
        XCTAssertEqual(editor.string, "10")
        try type("=")
        XCTAssertEqual(editor.string, "10")
        XCTAssertEqual(register.history.count, 4)
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        settle(window)
        XCTAssertEqual(editor.string, "")
        XCTAssertEqual(register.expression, "")
        try type("9-2")
        editor.setSelectedRange(NSRange(location: 0, length: 1))
        try type("7")
        XCTAssertEqual(register.expression, "7-2")
        XCTAssertEqual(editor.selectedRange().location, 1)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        settle(window)
        XCTAssertEqual(editor.string, "5")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 1, length: 0))
    }

    func testAllThreeModesRemainUsableAtNarrowAndWideContentWidths() throws {
        let calculator = RadixCalculator()
        calculator.register.load(.max, width: 64, signed: false, radix: 16)
        calculator.precision = 128
        calculator.fractionInput = "0.1"
        calculator.rawInput = "0xFFFFFFFFFFFFFFFF"
        let window = makeWindow(calculator)
        defer { window.close() }
        let root = try XCTUnwrap(window.contentView)
        for page in RadixCalculator.Page.allCases {
            calculator.page = page
            for width: CGFloat in [625, 720, 960, 1120] {
                window.setContentSize(NSSize(width: width, height: 568))
                settle(window)
                XCTAssertEqual(root.bounds.width, width, accuracy: 1)
                let scroll = try XCTUnwrap(descendants(root).compactMap { $0 as? NSScrollView }.first)
                let document = try XCTUnwrap(scroll.documentView)
                XCTAssertLessThanOrEqual(document.bounds.width, width + 1, page.rawValue)
                let picker = try XCTUnwrap(descendants(root).compactMap { $0 as? NSSegmentedControl }.first)
                XCTAssertEqual(picker.label(forSegment: picker.selectedSegment), page.rawValue)
            }
        }
        XCTAssertEqual(calculator.register.bits, .max)
    }

    private func makeWindow(_ calculator: RadixCalculator) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 568),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentView = NSHostingView(rootView: RadixCalculatorView(calculator: calculator))
        return window
    }

    private func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }

    private func settle(_ window: NSWindow) {
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        window.contentView?.layoutSubtreeIfNeeded()
    }
}
