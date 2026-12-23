import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class FindNavigationShortcutsTests: XCTestCase {
    func testDirectionDependsOnShiftAndStopsAtBothEnds() throws {
        let window = makeWindow()
        defer { window.close() }
        var index = 0
        let host = NSHostingView(rootView: FindNavigationShortcuts { direction in
            guard (0...2).contains(index + direction) else { return false }
            index += direction
            return true
        })
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(host.performKeyEquivalent(with: try key(window, [.command, .shift])))
        XCTAssertTrue(host.performKeyEquivalent(with: try key(window, .command)))
        XCTAssertEqual(index, 1)
        XCTAssertTrue(host.performKeyEquivalent(with: try key(window, [.command, .capsLock], "G")))
        XCTAssertFalse(host.performKeyEquivalent(with: try key(window, .command)))
        XCTAssertEqual(index, 2)
        for character in ["G", "g"] {
            XCTAssertTrue(host.performKeyEquivalent(with: try key(window, [.command, .shift], character)))
        }
        XCTAssertEqual(index, 0)
    }

    func testIgnoresOtherShortcutsAndInactiveControls() throws {
        let window = makeWindow()
        let other = makeWindow()
        defer { window.close(); other.close() }
        var calls = 0
        let action: (Int) -> Bool = { _ in calls += 1; return true }
        let host = NSHostingView(rootView: FindNavigationShortcuts(move: action).disabled(false))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        for modifiers: NSEvent.ModifierFlags in [[], .shift, [.command, .option], [.command, .control], [.command, .function]] {
            XCTAssertFalse(host.performKeyEquivalent(with: try key(window, modifiers)))
        }
        XCTAssertFalse(host.performKeyEquivalent(with: try key(window, .command, "f")))
        XCTAssertFalse(host.performKeyEquivalent(with: try key(other, .command)))
        let event = try key(window, .command)
        host.isHidden = true
        XCTAssertFalse(host.performKeyEquivalent(with: event))
        host.isHidden = false
        for (enabled, disabled) in [(true, true), (false, false), (true, false)] {
            host.rootView = FindNavigationShortcuts(enabled: enabled, move: action).disabled(disabled)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.performKeyEquivalent(with: event), enabled && !disabled)
        }
        XCTAssertEqual(calls, 1)
    }

    func testCompositionBlocksNavigationUntilMarkedTextIsCommitted() throws {
        let window = makeWindow()
        defer { window.close() }
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 30))
        let shortcuts = FindNavigationShortcuts.KeyView()
        var moves: [Int] = []
        shortcuts.move = { moves.append($0); return true }
        window.contentView?.addSubview(editor)
        window.contentView?.addSubview(shortcuts)
        XCTAssertTrue(window.makeFirstResponder(editor))
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertFalse(shortcuts.performKeyEquivalent(with: try key(window, .command)))
        XCTAssertFalse(shortcuts.performKeyEquivalent(with: try key(window, [.command, .shift])))
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertEqual(editor.string, "ni")
        editor.unmarkText()
        XCTAssertTrue(shortcuts.performKeyEquivalent(with: try key(window, .command)))
        XCTAssertEqual(moves, [1])
    }

    private func makeWindow() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 50),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    private func key(_ window: NSWindow, _ modifiers: NSEvent.ModifierFlags, _ character: String = "g") throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                     windowNumber: window.windowNumber, context: nil, characters: character,
                                     charactersIgnoringModifiers: character, isARepeat: false, keyCode: 5))
    }
}
