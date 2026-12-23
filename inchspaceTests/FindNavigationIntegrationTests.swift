import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class FindNavigationIntegrationTests: XCTestCase {
    private func host(_ view: some View, width: CGFloat = 760) -> NSWindow {
        let controller = NSHostingController(rootView: view)
        controller.sizingOptions = []
        let window = NSWindow(contentViewController: controller)
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: width, height: 420))
        window.orderBack(nil)
        controller.view.layoutSubtreeIfNeeded()
        return window
    }

    private func find(in window: NSWindow, backwards: Bool = false) throws -> Bool {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: backwards ? [.command, .shift] : [.command], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "g", charactersIgnoringModifiers: backwards ? "G" : "g",
            isARepeat: false, keyCode: 5))
        return window.performKeyEquivalent(with: event)
    }

    func testDifferenceNavigationUsesOneDirectionPerKeyInBothLayouts() async throws {
        let diff = try await RemoteTextDifference.compare(remote: Data("a\n1\nb\n2\nc".utf8), local: Data("A\n1\nB\n2\nC".utf8))
        XCTAssertEqual(diff.hunks.count, 3)
        for width: CGFloat in [760, 260] {
            var current = 0
            let binding = Binding(get: { current }, set: { current = $0 })
            let window = host(TextDifferenceNavigation(diff: diff, current: binding), width: width)
            defer { window.close() }
            // Deliver the entire sequence before the next SwiftUI layout pass.
            for backwards in [false, true] {
                for distance in 1...4 {
                    XCTAssertEqual(try find(in: window, backwards: backwards), distance <= 2)
                    XCTAssertEqual(current, backwards ? max(0, 2 - distance) : min(2, distance))
                }
            }
        }
    }

    func testToolboxCannotNavigateAnObsoleteResultBeforeEditorRedraws() async throws {
        let model = ToolboxComparison()
        model.paste("a\n1\nb", into: .original)
        model.paste("A\n1\nB", into: .revised)
        await model.compare().value
        let window = host(ToolboxComparisonView(model: model))
        defer { window.close() }
        XCTAssertTrue(try find(in: window))
        XCTAssertEqual(model.current, 1)
        model.edit()
        XCTAssertFalse(try find(in: window))
        XCTAssertFalse(try find(in: window, backwards: true))
        XCTAssertEqual(model.current, 0)
        XCTAssertNil(model.difference)
    }

    func testChatFindMovesWithinAndAcrossMessagesWithoutReversingAtTheEnds() async throws {
        let folder = URL.temporaryDirectory.appending(path: "ChatFind.\(UUID())")
        let database = AIChatPersistence(fileURL: folder.appending(path: "chat.sqlite"))
        addTeardownBlock {
            await database.close()
            try? FileManager.default.removeItem(at: folder)
        }
        let conversation = AIChatConversation(title: "合成对话", messageCount: 2)
        try await database.save(conversation, messages: [
            AIChatMessage(sequence: 1, role: .user, content: "hit_C"),
            AIChatMessage(sequence: 2, role: .assistant, content: "hit_A hit_B")
        ])
        let matches = try await database.searchHistory("hit")
        let match = try XCTUnwrap(matches[conversation.id])
        let window = host(AIChatSearchReader(database: database, match: match, title: conversation.title,
            showingHistory: false, toggleHistory: {}, close: {}, open: { _ in XCTFail("导航不应打开对话") }))
        defer { window.close() }

        func reader(in view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, text.accessibilityIdentifier() == "aiChat.search.text" { return text }
            for child in view.subviews {
                if let text = reader(in: child) { return text }
            }
            return nil
        }
        func waitForHighlight(_ hit: String) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline {
                if let root = window.contentView, let text = reader(in: root), let storage = text.textStorage {
                    let range = (storage.string as NSString).range(of: hit)
                    if range.location != NSNotFound, storage.attribute(.underlineStyle, at: range.location, effectiveRange: nil) != nil {
                        return
                    }
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            XCTFail("未定位到 \(hit)")
            throw CancellationError()
        }
        try await waitForHighlight("hit_A")
        XCTAssertFalse(try find(in: window, backwards: true))
        XCTAssertTrue(try find(in: window))
        try await waitForHighlight("hit_B")
        XCTAssertTrue(try find(in: window))
        XCTAssertFalse(try find(in: window, backwards: true), "跨消息载入期间不能复用上一条的高亮")
        try await waitForHighlight("hit_C")
        XCTAssertFalse(try find(in: window))
        XCTAssertTrue(try find(in: window, backwards: true))
        try await waitForHighlight("hit_B")
        XCTAssertTrue(try find(in: window, backwards: true))
        try await waitForHighlight("hit_A")
    }
}
