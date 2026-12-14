import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class AIChatWorkspaceTests: XCTestCase {
    func testHistoryDateBoundariesAndPinnedOverride() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 1)))
        for (offset, expected) in [(0, AIChatGroup.today), (1, .yesterday), (2, .week), (6, .week), (7, .older)] {
            var chat = AIChatConversation()
            chat.updatedAt = try XCTUnwrap(calendar.date(byAdding: .day, value: -offset, to: now))
            XCTAssertEqual(AIChatGroup.group(for: chat, now: now, calendar: calendar), expected)
            chat.isPinned = true
            XCTAssertEqual(AIChatGroup.group(for: chat, now: now, calendar: calendar), .pinned)
        }
    }

    func testComposerStaysUsableInCompactDarkAndWideLightWorkspaces() async throws {
        let suite = "AIChatWorkspaceTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = URL.temporaryDirectory.appending(path: suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let settings = TerminalAISettings(defaults: defaults, keyStore: EmptyKeys())
        let store = AIChatStore(database: AIChatPersistence(fileURL: directory.appending(path: "chat.sqlite")))
        await store.start(settings: settings)
        let chat = try XCTUnwrap(store.selected)
        let page = AIChatView(store: store, settings: settings).defaultAppStorage(defaults)
        let host = NSHostingView(rootView: page)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 568),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentView = host
        defer { window.close() }
        for (width, height, appearance) in [(720, 568, NSAppearance.Name.darkAqua), (1050, 788, .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(NSSize(width: width, height: height))
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            let editor = try XCTUnwrap(window.firstResponder as? AIChatTextEditor.Editor)
            let rect = editor.convert(editor.visibleRect, to: host)
            XCTAssertTrue(host.bounds.contains(rect))
            XCTAssertGreaterThan(rect.width, 500)
            XCTAssertLessThan(rect.width, AppTokens.formWidth)
            XCTAssertTrue(editor.isEditable)
            editor.insertText("我的问题", replacementRange: editor.selectedRange())
            let draft = chat.info.draft
            XCTAssertFalse(draft.isEmpty)
            store.send(chat)
            XCTAssertEqual(chat.info.messageCount, 0)
            XCTAssertEqual(chat.info.draft, draft)
        }
        try settings.apply(.init(service: .ollama, baseURL: TerminalAIService.ollama.defaultBaseURL, model: "test"), apiKeyDraft: "")
        XCTAssertEqual(store.model(for: chat)?.name, "test")
        XCTAssertFalse(chat.info.draft.isEmpty)
        await store.prepareForTermination()
    }

    func testScrollFollowsLatestUntilPageUpAndStreamSurvivesToolChange() async throws {
        let suite = "AIChatScroll.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = URL.temporaryDirectory.appending(path: suite)
        let settings = TerminalAISettings(defaults: defaults, keyStore: EmptyKeys())
        try settings.apply(.init(service: .ollama, baseURL: TerminalAIService.ollama.defaultBaseURL, model: "test"), apiKeyDraft: "")
        let provider = TestStream()
        let store = AIChatStore(database: AIChatPersistence(fileURL: directory.appending(path: "chat.sqlite"))) { _ in provider }
        addTeardownBlock {
            provider.channel.continuation.finish()
            await store.prepareForTermination()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        @Bindable var route = Route()
        let shell = AppNavigationShell(selection: $route.current) { destination in
            if destination == .aiChat { AIChatView(store: store, settings: settings) }
            else { Text(destination.title) }
        }.defaultAppStorage(defaults)
        let controller = NSHostingController(rootView: shell)
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.setContentSize(NSSize(width: 1120, height: 680))
        window.orderBack(nil)
        defer { window.close() }
        controller.view.layoutSubtreeIfNeeded()
        try await waitForLayout { window.firstResponder is AIChatTextEditor.Editor }
        let input = try XCTUnwrap(window.firstResponder as? AIChatTextEditor.Editor)
        let chat = try XCTUnwrap(store.selected)
        input.insertText("生成长文", replacementRange: input.selectedRange())
        input.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36)))
        let task = try XCTUnwrap(chat.generation?.task)
        let output = provider.channel.continuation
        output.yield(String(repeating: "## 标题\n\n第一段。\n\n第二段。\n\n", count: 14))
        // Allow the empty-state transition and the first Markdown layout to settle before paging.
        try await Task.sleep(for: .milliseconds(350))
        try await waitForLayout { self.atBottom(controller.view) }
        let scroll = try XCTUnwrap(transcript(in: controller.view))
        scroll.pageUp(nil)
        try await waitForLayout { (scroll.documentView?.frame.height ?? 0) - scroll.documentVisibleRect.maxY > 70 }
        // Let the AppKit page-scroll animation finish before measuring the reading position.
        try await Task.sleep(for: .milliseconds(400))
        let before = scroll.documentVisibleRect.minY
        let height = try XCTUnwrap(scroll.documentView).frame.height
        output.yield(String(repeating: "\n\n追加段落", count: 16))
        try await waitForLayout { (scroll.documentView?.frame.height ?? 0) > height + 80 }
        XCTAssertEqual(scroll.documentVisibleRect.minY, before, accuracy: 5)

        route.current = .runner
        try await waitForLayout { self.transcript(in: controller.view) == nil }
        output.yield("\n\n后台继续生成。")
        try await waitForLayout { chat.messages.last?.content.hasSuffix("后台继续生成。") == true }
        XCTAssertTrue(chat.info.isGenerating)
        route.current = .aiChat
        try await waitForLayout { self.atBottom(controller.view) }
        output.yield("\n\n| 列一 | 列二 |\n|---|---|\n" + String(repeating: "| A | B |\n", count: 12))
        output.finish()
        await task.value
        XCTAssertEqual(chat.messages.last?.state, .complete)
        try await Task.sleep(for: .milliseconds(300))
        try await waitForLayout { self.atBottom(controller.view) }
    }

    @Observable final class Route { var current = SidebarDestination.aiChat }

    private nonisolated struct TestStream: TerminalAIProvider {
        let channel = AsyncThrowingStream<String, Error>.makeStream()
        func stream(messages: [TerminalAIProviderMessage]) -> AsyncThrowingStream<String, Error> { channel.stream }
    }

    private func transcript(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, scroll.frame.width > 500, scroll.frame.height > 250 { return scroll }
        for child in view.subviews {
            if let scroll = transcript(in: child) { return scroll }
        }
        return nil
    }

    private func atBottom(_ view: NSView) -> Bool {
        guard let scroll = transcript(in: view), let doc = scroll.documentView,
              doc.frame.height > scroll.documentVisibleRect.height + 200 else { return false }
        return abs(scroll.documentVisibleRect.maxY - doc.frame.maxY) < 8
    }

    private func waitForLayout(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("等待界面更新超时", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private struct EmptyKeys: TerminalAIKeyStore {
        func apiKey(account: String) throws -> String { "" }
        func saveAPIKey(_ key: String, account: String) throws { XCTFail() }
        func deleteAPIKey(account: String) throws { XCTFail() }
    }
}
