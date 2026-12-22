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
        await scrollUpOnePage(scroll)
        try await waitForLayout { (scroll.documentView?.frame.height ?? 0) - scroll.documentVisibleRect.maxY > 70 }
        let before = scroll.documentVisibleRect.minY
        let height = try XCTUnwrap(scroll.documentView).frame.height
        output.yield(String(repeating: "\n\n追加段落", count: 16))
        try await waitForLayout { (scroll.documentView?.frame.height ?? 0) > height + 80 }
        XCTAssertEqual(scroll.documentVisibleRect.minY, before, accuracy: 5)

        // A new row has a different identity from a streaming update. Neither
        // event may pull a reader away from the paragraph they paged up to.
        let expanded = try XCTUnwrap(scroll.documentView).frame.height
        chat.messages.append(AIChatMessage(sequence: 3, role: .user, content: "新增内容"))
        try await waitForLayout { (scroll.documentView?.frame.height ?? 0) > expanded + 20 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(scroll.documentVisibleRect.minY, before, accuracy: 5)
        chat.messages.removeLast()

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

    func testRecreatingMainWindowKeepsActiveAssistantStreamAndWorkspaceSources() async throws {
        let suite = "WorkspaceReopen.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = URL.temporaryDirectory.appending(path: suite)
        defaults.set(SidebarDestination.overview.rawValue, forKey: "navigation.destination")
        defaults.set(directory.path, forKey: "remoteFiles.lastLocalPath")
        let settings = TerminalAISettings(defaults: defaults, keyStore: EmptyKeys())
        try settings.apply(.init(service: .ollama, baseURL: TerminalAIService.ollama.defaultBaseURL, model: "test"), apiKeyDraft: "")
        let provider = ToolStream()
        let store = AIChatStore(database: AIChatPersistence(fileURL: directory.appending(path: "chat.sqlite"))) { _ in provider }
        let previous = AppVisibilityController.shared.workspaceSources
        let previousRepository = PetAlertSink.shared.repository
        defer {
            AppVisibilityController.shared.workspaceSources = previous
            PetAlertSink.shared.repository = previousRepository
            PetTaskSources.shared.attach(servers: previous?.servers, files: previous?.remote.active, chat: previous?.chat)
        }
        addTeardownBlock {
            provider.channel.continuation.finish()
            await store.prepareForTermination()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        await store.start(settings: settings)
        let chat = try XCTUnwrap(store.selected)
        let persistence = RunnerPersistence(fileURL: directory.appending(path: "tasks.json"))
        let runner = RunnerStore(persistence: persistence)
        let sync = FileSyncStore(fileURL: directory.appending(path: "sync.json"))
        let root = ContentView(
            repository: LaunchpadRepository(persistence: LaunchpadPersistenceService(fileURL: directory.appending(path: "layout.json"))),
            runnerStore: runner, xenStore: XenStore(persistence: XenPersistence(url: directory.appending(path: "xen.json")),
                                                   alerts: XenAlertCenter(url: directory.appending(path: "alerts.json"))),
            serverManager: ServerManager(persistence: ServerPersistence(fileURL: directory.appending(path: "servers.json"), legacyPersistence: persistence)),
            terminalManager: TerminalManager(preferences: TerminalPreferences(defaults: defaults), aiSettings: settings),
            aiChat: store, remoteFiles: RemoteFileWorkspace(defaults: defaults, recoveryDirectory: directory), fileSyncStore: sync,
            pythonEnvironmentStore: PythonEnvironmentStore(fileURL: directory.appending(path: "python.json")),
            projects: ProjectStore(url: directory.appending(path: "projects.json")),
            environmentService: EnvironmentVariableService(homeDirectory: directory, processEnvironment: [:], updatesEnvironmentStore: false),
            pageCounts: AIChatPageCounts()
        ).defaultAppStorage(defaults).environmentObject(AppVisibilityController(preferences: AppWindowPreferences(defaults: defaults)))
        func mount() -> NSWindow {
            let controller = NSHostingController(rootView: root)
            controller.sizingOptions = []
            let window = NSWindow(contentViewController: controller)
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            window.setContentSize(NSSize(width: 1000, height: 620))
            controller.view.layoutSubtreeIfNeeded()
            return window
        }
        let first = mount()
        defer { first.close() }
        try await waitForLayout { store.toolExecutor != nil }
        let executor = try XCTUnwrap(store.toolExecutor)
        store.updateDraft("测试对话", in: chat)
        store.send(chat)
        let stream = try XCTUnwrap(chat.generation?.task)
        provider.channel.continuation.yield(.text("第一段"))
        try await waitForLayout { chat.messages.last?.content == "第一段" }
        first.contentViewController = nil
        AppVisibilityController.shared.workspaceSources = nil
        let reopened = mount()
        defer { reopened.close() }
        try await waitForLayout { AppVisibilityController.shared.workspaceSources?.runner === runner }
        XCTAssertTrue(AppVisibilityController.shared.workspaceSources?.sync === sync)
        XCTAssertTrue(store.toolExecutor === executor)
        provider.channel.continuation.yield(.text("第二段"))
        provider.channel.continuation.finish()
        await stream.value
        XCTAssertEqual(chat.messages.last?.state, .complete)
        XCTAssertEqual(chat.messages.last?.content, "第一段第二段")
    }

    func testSearchJumpLoadsMultipleOlderPagesAndDiscardsObsoleteDestinations() async throws {
        let suite = "ChatSearchJump.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = URL.temporaryDirectory.appending(path: suite)
        let database = AIChatPersistence(fileURL: directory.appending(path: "chat.sqlite"))
        let store = AIChatStore(database: database)
        addTeardownBlock {
            await store.prepareForTermination()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let rows = (1...461).map { AIChatMessage(sequence: $0, role: .user, content: "测试消息 \($0)") }
        let saved = AIChatConversation(title: "跨页定位", messageCount: rows.count)
        try await database.save(saved, messages: rows)
        await store.start(settings: TerminalAISettings(defaults: defaults, keyStore: EmptyKeys()))
        let old = try XCTUnwrap(store.selected)
        store.updateDraft("保留草稿", in: old)
        store.newChat()
        let other = try XCTUnwrap(store.selected)
        store.openSearchHit(old, sequence: 42)
        let stale = try XCTUnwrap(old.pendingJump)
        store.openSearchHit(old, sequence: 2)
        let current = try XCTUnwrap(old.pendingJump)
        let previous = await store.resolveJump(stale, in: old)
        XCTAssertNil(previous)
        let result = await store.resolveJump(current, in: old)
        XCTAssertEqual(result, rows[1].id)
        XCTAssertEqual(old.messages.map(\.sequence), Array(1...461))
        XCTAssertEqual(old.info.draft, "保留草稿")
        store.select(other)
        XCTAssertNil(old.pendingJump)
        let obsolete = await store.resolveJump(current, in: old)
        XCTAssertNil(obsolete)
        XCTAssertTrue(store.selected === other)
    }

    func testSearchReaderRevealsAnUnloadedHitAndPreservesDraftScrollAndLiveStream() async throws {
        let suite = "AIChatSearch.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = URL.temporaryDirectory.appending(path: suite)
        let settings = TerminalAISettings(defaults: defaults, keyStore: EmptyKeys())
        try settings.apply(.init(service: .ollama, baseURL: TerminalAIService.ollama.defaultBaseURL, model: "test"), apiKeyDraft: "")
        let provider = TestStream()
        let database = AIChatPersistence(fileURL: directory.appending(path: "chat.sqlite"))
        let store = AIChatStore(database: database) { _ in provider }
        addTeardownBlock {
            provider.channel.continuation.finish()
            await store.prepareForTermination()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let archived = AIChatConversation(title: "已保存的记录", messageCount: 104)
        var messages = (1...104).map { sequence in
            AIChatMessage(sequence: sequence, role: sequence.isMultiple(of: 2) ? .assistant : .user, content: "消息 \(sequence)")
        }
        messages[5].content = String(repeating: "过去的段落。\n", count: 140) + "目标关键词"
        try await database.save(archived, messages: messages)
        await store.start(settings: settings)
        let old = try XCTUnwrap(store.selected)
        store.newChat()
        let active = try XCTUnwrap(store.selected)
        store.updateDraft("生成内容", in: active)
        store.send(active)
        let output = provider.channel.continuation
        output.yield(String(repeating: "后台回答。\n\n", count: 55))
        store.updateDraft("保留我的草稿", in: active)
        let host = NSHostingController(rootView: AIChatView(store: store, settings: settings).defaultAppStorage(defaults))
        let window = NSWindow(contentViewController: host)
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1050, height: 650))
        defer { window.close() }
        host.view.layoutSubtreeIfNeeded()
        try await waitForLayout { self.atBottom(host.view) }
        let scroll = try XCTUnwrap(transcript(in: host.view))
        await scrollUpOnePage(scroll)
        try await waitForLayout { (scroll.documentView?.frame.height ?? 0) - scroll.documentVisibleRect.maxY > 70 }
        let offset = scroll.documentVisibleRect.minY

        func find<T: NSView>(_ root: NSView, _ type: T.Type, where match: (T) -> Bool) -> T? {
            if let value = root as? T, match(value) { return value }
            for child in root.subviews {
                if let value = find(child, type, where: match) { return value }
            }
            return nil
        }
        func reader() -> NSTextView? {
            find(host.view, NSTextView.self) { $0.accessibilityIdentifier() == "aiChat.search.text" }
        }
        let field = try XCTUnwrap(find(host.view, NSSearchField.self) { $0.placeholderString == "搜索历史对话" })
        let delegate = try XCTUnwrap(field.delegate)
        field.stringValue = "目标关键词"
        delegate.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: field))
        let editor = NSTextView()
        _ = delegate.control?(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        try await waitForLayout { reader() != nil }
        let text = try XCTUnwrap(reader())
        let position = NSRange(try XCTUnwrap(text.string.range(of: "目标关键词")), in: text.string)
        XCTAssertNotNil(text.textStorage?.attribute(.backgroundColor, at: position.location, effectiveRange: nil))
        XCTAssertFalse(text.isEditable)
        try await waitForLayout { text.visibleRect.minY > 100 }
        XCTAssertTrue(old.messages.isEmpty)
        XCTAssertTrue(store.selected === active)
        output.yield("继续写入。")
        try await waitForLayout { active.messages.last?.content.hasSuffix("继续写入。") == true }
        _ = delegate.control?(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        try await waitForLayout { reader() == nil }
        XCTAssertTrue(active.info.isGenerating)
        XCTAssertTrue(store.selected === active)
        XCTAssertEqual(active.info.draft, "保留我的草稿")
        XCTAssertTrue(transcript(in: host.view) === scroll)
        XCTAssertEqual(scroll.documentVisibleRect.minY, offset, accuracy: 5)
        store.openSearchHit(old, sequence: 6)
        try await waitForLayout { old.pendingJump == nil && old.messages.first?.sequence == 1 }
        XCTAssertEqual(old.messages[5].id, messages[5].id)
        XCTAssertTrue(store.selected === old)
        XCTAssertTrue(active.info.isGenerating)
        XCTAssertEqual(active.info.draft, "保留我的草稿")
        XCTAssertFalse(atBottom(host.view))
    }

    @Observable final class Route { var current = SidebarDestination.aiChat }

    private nonisolated struct TestStream: TerminalAIProvider {
        let channel = AsyncThrowingStream<String, Error>.makeStream()
        func stream(messages: [TerminalAIProviderMessage]) -> AsyncThrowingStream<String, Error> { channel.stream }
    }

    private nonisolated struct ToolStream: AIChatToolProvider {
        let channel = AsyncThrowingStream<AIChatToolEvent, Error>.makeStream()
        func stream(messages: [TerminalAIProviderMessage]) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { $0.finish(throwing: AIChatToolError.unsupported) }
        }
        func streamTools(messages: [TerminalAIProviderMessage], tools: [AIChatToolSchema]) -> AsyncThrowingStream<AIChatToolEvent, Error> {
            channel.stream
        }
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

    // AppKit's animated pageUp can stall when the display is asleep. Move the
    // clip view one page and send the live-scroll phases SwiftUI observes.
    private func scrollUpOnePage(_ scroll: NSScrollView) async {
        let center = NotificationCenter.default
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        await Task.yield()
        let clip = scroll.contentView
        let distance = scroll.documentVisibleRect.height - scroll.verticalPageScroll
        let origin = clip.bounds.origin
        clip.scroll(to: NSPoint(x: origin.x, y: origin.y - distance))
        scroll.reflectScrolledClipView(clip)
        center.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        await Task.yield()
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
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
