import AppKit
import Carbon.HIToolbox
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class TerminalTabSearchTests: XCTestCase {
    private enum FixtureFailure: Error { case stopBeforeLaunch }
    private var preparations = 0
    private lazy var preferences: TerminalPreferences = {
        let suite = "TerminalTabSearchTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return TerminalPreferences(defaults: defaults)
    }()

    // A fixture can reach the real first-mount guard, but can never launch a PTY.
    private func tab(_ name: String, remote: Bool = false, id: UUID = UUID()) -> TerminalSession {
        let kind = remote ? TerminalSessionKind.ssh(serverID: UUID(), endpoint: "private-endpoint.invalid") : .local(shell: "/private-shell")
        return TerminalSession(id: id, title: name, kind: kind, preferences: preferences) { [weak self] _ in
            self?.preparations += 1
            throw FixtureFailure.stopBeforeLaunch
        }
    }

    private func rows(_ sessions: [TerminalSession], current: UUID? = nil) -> [TerminalTabSearch.Row] {
        sessions.enumerated().map { .init($1, number: $0 + 1, currentID: current) }
    }

    func testFindingPendingLocalAndRemoteTabsDoesNotPrepareOrSelectThem() {
        let local = tab("local")
        let remote = tab("remote", remote: true)
        let list = rows([local, remote], current: local.id)
        var search = TerminalTabSearch(rows: list)
        XCTAssertEqual(search.selection?.id, local.id)
        XCTAssertFalse(list[0].available)
        XCTAssertFalse(list[1].available)
        for session in [local, remote] {
            search.search(session.tabTitle, in: list)
            let matches = search.filtered(list)
            XCTAssertEqual(matches.map(\.id), [session.id])
            search.move(1, in: matches)
            XCTAssertNil(search.target(in: matches))
            XCTAssertFalse(search.selection?.isAvailable(session, query: search.query) == true)
            XCTAssertFalse(session.isRunning)
        }
        XCTAssertEqual(preparations, 0)
    }

    func testFailedFirstAttemptIsSafeToRemountButNewHiddenSplitBlocksEntireTab() throws {
        for remote in [false, true] {
            let initialCount = preparations
            let session = tab("same", remote: remote)
            session.startIfNeeded()
            XCTAssertEqual(session.connectionState, .error)
            XCTAssertFalse(session.isRunning)
            XCTAssertTrue(session.canSwitchWithoutStarting)
            let original = session.activePaneID
            let target = TerminalTabSearch.Target(session)
            XCTAssertTrue(target.isAvailable(session, query: "SAME"))
            session.split(.horizontal)
            let hidden = session.activePane
            session.toggleMaximize(original)
            XCTAssertFalse(target.isAvailable(session, query: ""))
            XCTAssertFalse(rows([session]).first?.available == true)
            XCTAssertEqual(session.maximizedPaneID, original)
            XCTAssertEqual(session.activePaneID, original)
            XCTAssertEqual(preparations, initialCount + 1)
            hidden.startIfNeeded()
            XCTAssertTrue(target.isAvailable(session, query: ""))
            session.panes.forEach { $0.startIfNeeded() }
            XCTAssertEqual(preparations, initialCount + 2)
            XCTAssertEqual(session.maximizedPaneID, original)
            session.terminate()
            XCTAssertFalse(target.isAvailable(session, query: ""))
        }
    }

    func testOnlyDisplayNameMatchesAndNumbersFollowVisiblePinnedAndDraggedOrder() throws {
        let first = tab("local")
        let second = tab("private-original-title", remote: true)
        let third = tab("one")
        second.renameTab("  Alpha  窗口 ")
        second.isTabPinned = true
        second.tabColor = .blue
        second.split(.vertical)
        let tabs = [first, second, third]
        let order = TerminalTabOrder(sessions: tabs, saved: [third.id, first.id].map(\.uuidString).joined(separator: ","))
        let list = rows(order.ids.compactMap { id in tabs.first { $0.id == id } }, current: first.id)
        XCTAssertEqual(list.map(\.id), [second.id, third.id, first.id])
        let row = try XCTUnwrap(list.first)
        XCTAssertTrue(row.remote)
        XCTAssertTrue(row.pinned)
        XCTAssertEqual(row.color, .blue)
        XCTAssertEqual(row.paneCount, 2)
        XCTAssertFalse(row.details.contains("private"))
        var search = TerminalTabSearch(rows: list)
        for invalid in ["private", "endpoint", "原始", "SSH", "已固定", "蓝色", "分屏", "本机", "shell"] {
            search.search(invalid, in: list)
            XCTAssertTrue(search.filtered(list).isEmpty, invalid)
        }
        search.search("  alPHa ", in: list)
        XCTAssertEqual(search.filtered(list).map(\.number), [1])
        search.search("local", in: list)
        XCTAssertEqual(search.filtered(list).map(\.number), [3])
        search.search("窗口", in: list)
        XCTAssertEqual(search.filtered(list).map(\.id), [second.id])
        XCTAssertEqual(preparations, 0)
    }

    func testSwitchRequiresExplicitSelectionOrOneMatchAndNeverFallsBackOnChange() throws {
        let first = tab("同名")
        let second = tab("同名")
        let third = tab("服务")
        [first, second, third].forEach { $0.startIfNeeded() }
        let list = rows([first, second, third], current: third.id)
        var search = TerminalTabSearch(rows: list)
        XCTAssertEqual(search.selection?.id, third.id)
        XCTAssertNil(search.target(in: list))
        search.search("同名", in: list)
        let matches = search.filtered(list)
        XCTAssertNil(search.target(in: matches))
        search.move(-1, in: matches)
        XCTAssertEqual(search.target(in: matches)?.id, second.id)
        search.move(1, in: matches)
        XCTAssertEqual(search.target(in: matches)?.id, second.id)
        search.move(-1, in: matches)
        let chosen = try XCTUnwrap(search.target(in: matches))
        XCTAssertEqual(chosen.id, first.id)
        let reordered = search.filtered(rows([second, third, first]))
        XCTAssertEqual(search.target(in: reordered), chosen)
        XCTAssertNil(search.target(in: search.filtered(rows([second, third]))))
        XCTAssertFalse(chosen.isAvailable(nil, query: search.query))
        XCTAssertFalse(chosen.isAvailable(second, query: search.query))
        let replacement = tab("同名", id: first.id)
        replacement.startIfNeeded()
        XCTAssertFalse(chosen.isAvailable(replacement, query: search.query))
        first.renameTab("已改名")
        XCTAssertFalse(chosen.isAvailable(first, query: search.query))
        XCTAssertNil(search.target(in: search.filtered(rows([first, second, third]))))
        search.search("服务", in: list)
        XCTAssertEqual(search.target(in: search.filtered(list))?.id, third.id)
        search.search("missing", in: list)
        search.move(-1, in: search.filtered(list))
        XCTAssertNil(search.target(in: search.filtered(list)))
        search.search("", in: list)
        XCTAssertEqual(search.selection?.id, third.id)
    }

    func testEscapeDuringInitialCompositionReachesTheFieldBeforeCancellation() throws {
        var cancelled = false
        let panel = TerminalTabSearchPanel(rows: []) { _, _ in XCTFail("Unexpected switch") } cancel: { cancelled = true }
        let host = NSHostingView(rootView: panel)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 540, height: 460), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.setMarkedText("候选", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                  timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil,
                                                  characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                                  isARepeat: false, keyCode: UInt16(kVK_Escape)))
        XCTAssertFalse(window.performKeyEquivalent(with: event))
        XCTAssertFalse(cancelled)
    }

    func testNativePanelSearchHandlesMarkedTextAndConsumesReturnAndEscapeLocally() throws {
        let first = tab("开发")
        let second = tab("开发")
        let pending = tab("远程", remote: true)
        first.startIfNeeded()
        second.startIfNeeded()
        var selected: [UUID] = []
        var cancelled = 0
        let panel = TerminalTabSearchPanel(rows: rows([first, second, pending], current: first.id)) { target, _ in
            selected.append(target.id)
        } cancel: { cancelled += 1 }
        let host = NSHostingView(rootView: panel)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 540, height: 460), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(host.fittingSize.width, 540)
        XCTAssertLessThanOrEqual(host.fittingSize.height, 460)
        func findField(_ view: NSView) -> NSSearchField? {
            if let field = view as? NSSearchField { return field }
            for child in view.subviews { if let field = findField(child) { return field } }
            return nil
        }
        let field = try XCTUnwrap(findField(host))
        let editor = NSTextView()
        func setQuery(_ value: String) {
            field.stringValue = value
            _ = field.sendAction(field.action, to: field.target)
            host.layoutSubtreeIfNeeded()
        }
        func press(_ selector: Selector, consumed: Bool = true) {
            XCTAssertEqual(field.delegate?.control?(field, textView: editor, doCommandBy: selector), consumed)
            host.layoutSubtreeIfNeeded()
        }

        setQuery("开发")
        editor.setMarkedText("开", selectedRange: NSRange(location: 1, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        press(#selector(NSResponder.moveDown(_:)), consumed: false)
        press(#selector(NSResponder.insertNewline(_:)), consumed: false)
        press(#selector(NSResponder.cancelOperation(_:)), consumed: false)
        editor.unmarkText()
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertTrue(selected.isEmpty)
        press(#selector(NSResponder.moveDown(_:)))
        press(#selector(NSResponder.moveDown(_:)))
        XCTAssertTrue(selected.isEmpty)
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(selected, [second.id])
        setQuery("远程")
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(selected, [second.id])
        XCTAssertEqual(preparations, 2)
        press(#selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(field.stringValue, "")
        XCTAssertEqual(cancelled, 0)
        press(#selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(cancelled, 1)
    }
}
