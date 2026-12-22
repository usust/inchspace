import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class AIChatToolWorkspaceTests: XCTestCase {
    private struct Keys: TerminalAIKeyStore {
        func apiKey(account: String) throws -> String { "" }
        func saveAPIKey(_ key: String, account: String) throws { XCTFail() }
        func deleteAPIKey(account: String) throws { XCTFail() }
    }

    private nonisolated struct Provider: AIChatToolProvider {
        var tool: AIChatTool = .tasks
        var arguments = "{}"

        func stream(messages: [TerminalAIProviderMessage]) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { $0.finish(throwing: TerminalAIError.invalidResponse) }
        }
        func streamTools(messages: [TerminalAIProviderMessage], tools: [AIChatToolSchema]) -> AsyncThrowingStream<AIChatToolEvent, Error> {
            AsyncThrowingStream { continuation in
                if messages.last?.role == "tool" { continuation.yield(.text("运行中心暂无任务。")) }
                else { continuation.yield(.calls([.init(id: "summary", name: tool.rawValue, arguments: arguments)])) }
                continuation.finish()
            }
        }
    }

    private final class Executor: AIChatToolExecuting {
        var reads = 0
        func targets(for tool: AIChatTool) throws -> [AIChatToolTarget] { [] }
        func execute(_ action: AIChatToolAction, target: AIChatToolTarget?) async throws -> AIChatToolOutput {
            XCTAssertEqual(action.tool, .tasks)
            reads += 1
            return .init("任务总数 0")
        }
    }

    func testAssistantTogglesAllToolsWithOneClickAndLocksWhileGenerating() async throws {
        let chat = AIChatSession(AIChatConversation(draft: "保留草稿"))
        let toggle = AIChatAssistantToggle(chat: chat) { _ in XCTFail("切换助手不应插入示例") }
        let host = NSHostingController(rootView: toggle.padding())
        let window = NSWindow(contentViewController: host)
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }

        func click() async throws {
            // Let AppKit mount the toggle and apply any pending SwiftUI state before hit testing.
            try await Task.sleep(for: .milliseconds(100))
            host.view.layoutSubtreeIfNeeded()
            let bounds = host.view.bounds
            let point = host.view.convert(NSPoint(x: bounds.midX, y: bounds.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)))
            }
            await Task.yield()
        }
        XCTAssertEqual(chat.availableTools, AIChatTool.allCases)
        try await click()
        XCTAssertTrue(chat.availableTools.isEmpty)
        try await click()
        XCTAssertEqual(chat.availableTools, AIChatTool.allCases)
        chat.info.isGenerating = true
        try await click()
        XCTAssertTrue(chat.assistantEnabled)
        XCTAssertEqual(chat.info.draft, "保留草稿")
    }

    func testNativeCardBlocksReturnAndRequiresDistinctApprovalsInCompactAndWideWindows() async throws {
        let suite = "AIChatToolWorkspace.\(UUID())"
        let folder = URL.temporaryDirectory.appending(path: suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = TerminalAISettings(defaults: defaults, keyStore: Keys())
        try settings.apply(.init(service: .ollama, baseURL: TerminalAIService.ollama.defaultBaseURL, model: "test"), apiKeyDraft: "")
        settings.chatPermissions.askEveryTime()
        let store = AIChatStore(database: AIChatPersistence(fileURL: folder.appending(path: "chat.sqlite"))) { _ in Provider() }
        let executor = Executor()
        store.toolExecutor = executor
        store.approvalTimeout = .seconds(10)
        await store.start(settings: settings)
        addTeardownBlock {
            await store.prepareForTermination()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let chat = try XCTUnwrap(store.selected)
        let host = NSHostingController(rootView: AIChatView(store: store, settings: settings).defaultAppStorage(defaults))
        let window = NSWindow(contentViewController: host)
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 720, height: 568))
        window.appearance = NSAppearance(named: .darkAqua)
        window.orderBack(nil)
        defer { window.close() }
        host.view.layoutSubtreeIfNeeded()
        try await wait { window.firstResponder is AIChatTextEditor.Editor }
        let input = try XCTUnwrap(window.firstResponder as? AIChatTextEditor.Editor)
        XCTAssertTrue(chat.assistantEnabled)
        store.updateDraft("统计任务", in: chat)
        store.send(chat)
        try await wait { chat.approval != nil }
        let read = try XCTUnwrap(chat.approval)
        XCTAssertNil(read.preview)
        func key(_ code: UInt16, _ value: String) throws {
            input.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: value, charactersIgnoringModifiers: value,
                isARepeat: false, keyCode: code)))
        }
        try key(36, "\r")
        XCTAssertTrue(chat.approval === read)
        XCTAssertEqual(executor.reads, 0)
        // The card's trailing buttons sit above the editor. SwiftUI draws them directly,
        // so click relative to the actual AppKit text field in this isolated test window.
        func click(approve: Bool) throws {
            let rect = input.convert(input.visibleRect, to: nil)
            let point = NSPoint(x: rect.maxX - (approve ? 32 : 119), y: rect.maxY + 48)
            let time = ProcessInfo.processInfo.systemUptime
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: time,
                                               windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                                               clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
            }
            NSApp.postEvent(try event(.leftMouseUp), atStart: true)
            window.sendEvent(try event(.leftMouseDown))
        }
        try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.3))
        try click(approve: true)
        try await wait { chat.approval?.preview == "任务总数 0" }
        XCTAssertEqual(executor.reads, 1)
        try click(approve: true)
        window.setContentSize(NSSize(width: 1060, height: 788))
        window.appearance = NSAppearance(named: .aqua)
        try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.3))
        XCTAssertEqual(chat.approval?.preview, "任务总数 0")
        try click(approve: false)
        try await wait { !chat.info.isGenerating }
        XCTAssertEqual(chat.messages.last?.toolRecords?.first?.sharing, .withheld)
        XCTAssertEqual(chat.messages.last?.state, .stopped)
        store.regenerate(chat)
        try await wait { chat.approval != nil }
        try key(53, "\u{1B}")
        try await wait { chat.approval == nil && !chat.info.isGenerating }
        XCTAssertEqual(executor.reads, 1)
        XCTAssertEqual(chat.messages.last?.toolRecords?.last?.state, .cancelled)
    }

    private func wait(file: StaticString = #filePath, line: UInt = #line, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !ready() {
            guard ContinuousClock.now < deadline else {
                XCTFail("等待原生确认卡片超时", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

extension AIChatToolWorkspaceTests {
    private final class LocalVault: BitwardenVault {
        let matches = ["work", "personal"].map {
            BitwardenLogin(id: UUID(), name: "GitHub", username: "\($0)@example.test", host: "github.com",
                           revision: "1", restricted: false, website: URL(string: "https://github.com"))
        }
        var searches: [String] = []
        var reads: [UUID] = []
        var unlocks = 0
        func account() -> BitwardenAccount? { .init(email: "demo@example.test", server: "https://example.test") }
        func prepareLogin(server: String) throws -> BitwardenLoginConfiguration { throw BitwardenError.login }
        func unlock(_ masterPassword: String) throws {
            guard masterPassword == "test-master" else { throw BitwardenError.unlock }
            unlocks += 1
        }
        func search(_ query: String) throws -> [BitwardenLogin] {
            searches.append(query)
            if query == "expired" { throw BitwardenError.locked }
            return query.lowercased() == "github" ? matches : []
        }
        func password(for item: BitwardenLogin) -> String {
            reads.append(item.id)
            return "test-value-\(item.username)"
        }
        func lock() {}
        func sync() {}
        func logout() {}
    }

    @Observable fileprivate final class VaultRoute { var current = SidebarDestination.bitwarden }

    func testSwitchingBetweenBitwardenAndChatSharesOnlyTheUnlockedSession() async throws {
        let suite = "AIChatVaultNavigation.\(UUID())"
        let folder = URL.temporaryDirectory.appending(path: suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = TerminalAISettings(defaults: defaults, keyStore: Keys())
        try settings.apply(.init(service: .ollama, baseURL: TerminalAIService.ollama.defaultBaseURL, model: "test"), apiKeyDraft: "")
        let store = AIChatStore(database: AIChatPersistence(fileURL: folder.appending(path: "chat.sqlite"))) { _ in
            XCTFail("An explicit local lookup must not create a model provider")
            return Provider(tool: .openBitwarden)
        }
        store.toolExecutor = Executor()
        await store.start(settings: settings)
        addTeardownBlock {
            await store.prepareForTermination()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let chat = try XCTUnwrap(store.selected)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let vault = LocalVault()
        var authentications = 0
        let local = BitwardenStore(vault: vault, auth: BitwardenDeviceAuth { _ in authentications += 1; return true },
                                   clipboard: BitwardenClipboard(board: board), isActive: { true })
        defer { local.lock() }
        @Bindable var route = VaultRoute()
        let shell = AppNavigationShell(selection: $route.current) { destination in
            if destination == .aiChat { AIChatView(store: store, settings: settings, bitwarden: local) }
            else { BitwardenView(store: local) }
        }.defaultAppStorage(defaults)
        let host = NSHostingController(rootView: shell)
        let window = NSWindow(contentViewController: host)
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1120, height: 720))
        window.orderBack(nil)
        defer { window.close() }
        host.view.layoutSubtreeIfNeeded()
        try await wait { local.window === window && local.phase == .locked }
        local.masterPassword = "test-master"
        local.unlock()
        try await wait { local.phase == .ready }
        local.query = "GitHub"
        local.search()
        try await wait { local.results?.count == 2 }

        route.current = .aiChat
        try await wait { local.window == nil && window.firstResponder is AIChatTextEditor.Editor }
        XCTAssertNil(local.results)
        XCTAssertTrue(local.query.isEmpty)
        let editor = try XCTUnwrap(window.firstResponder as? AIChatTextEditor.Editor)
        func ask(_ question: String) throws {
            XCTAssertTrue(window.makeFirstResponder(editor))
            editor.insertText(question, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            XCTAssertEqual(chat.info.draft, question)
            editor.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                isARepeat: false, keyCode: 36)))
            XCTAssertNil(chat.approval)
            XCTAssertNil(chat.generation)
            XCTAssertTrue(chat.info.draft.isEmpty)
            let reply = try XCTUnwrap(chat.messages.last)
            XCTAssertEqual(reply.role, .assistant)
            XCTAssertEqual(reply.state, .complete)
            XCTAssertNil(reply.model)
            XCTAssertNil(reply.provider)
            XCTAssertEqual(reply.content, "")
            XCTAssertEqual(reply.toolRecords?.map(\.tool), [.openBitwarden])
            let record = try XCTUnwrap(reply.toolRecords?.first)
            XCTAssertEqual(record.state, .completed)
            XCTAssertEqual(record.id, chat.bitwardenLookup?.recordID)
            XCTAssertNil(record.summary)
            XCTAssertNil(record.sharing)
        }
        try ask("github的密码是什么")
        try await wait { local.window === window && local.results == vault.matches }
        XCTAssertEqual(vault.searches, ["GitHub", "github"])
        XCTAssertEqual(authentications, 0)
        XCTAssertTrue(vault.reads.isEmpty)
        XCTAssertNil(local.revealed)
        XCTAssertNil(board.string(forType: .string))
        local.select(vault.matches[0].id)
        local.access(.reveal)
        try await wait { local.revealed != nil }
        XCTAssertEqual(authentications, 1)
        local.access(.copy)
        try await wait { local.activity == nil }
        XCTAssertEqual(authentications, 2)
        XCTAssertEqual(board.string(forType: .string), "test-value-work@example.test")
        try ask("gitlab的密码是什么")
        try await wait { local.query == "gitlab" && local.results == [] }
        XCTAssertEqual(authentications, 2)
        XCTAssertEqual(vault.reads, [vault.matches[0].id, vault.matches[0].id])
        let exported = try await store.transcript(chat)
        let stored = try await store.database.messages(in: chat.id)
        XCTAssertEqual(stored.map(\.content), ["github的密码是什么", "", "gitlab的密码是什么", ""])
        for text in [exported, String(decoding: try JSONEncoder().encode(stored), as: UTF8.self)] {
            XCTAssertFalse(text.contains("example.test"))
            XCTAssertFalse(text.contains("test-value"))
        }

        route.current = .bitwarden
        try await wait { chat.bitwardenLookup == nil && local.window === window && local.results == nil }
        XCTAssertNil(local.selected)
        XCTAssertNil(local.revealed)
        XCTAssertTrue(local.query.isEmpty)
        XCTAssertEqual(local.phase, .ready)
        XCTAssertEqual(vault.unlocks, 1)
        local.lock()
        route.current = .aiChat
        try await wait { local.window == nil && window.firstResponder is AIChatTextEditor.Editor }
        chat.bitwardenLookup = BitwardenChatLookup()
        try await wait { local.window === window }
        XCTAssertEqual(local.phase, .locked)
        XCTAssertEqual(vault.searches, ["GitHub", "github", "gitlab"])
        XCTAssertEqual(chat.info.messageCount, 4)

        // The actual composer must keep explicit password questions off the network even while locked.
        chat.bitwardenLookup = nil
        try await wait { local.window == nil && window.firstResponder is AIChatTextEditor.Editor }
        let lockedEditor = try XCTUnwrap(window.firstResponder as? AIChatTextEditor.Editor)
        lockedEditor.insertText("GitHub 的密码是什么？", replacementRange: NSRange(location: 0, length: lockedEditor.string.utf16.count))
        lockedEditor.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36)))
        try await wait { local.window === window && !lockedEditor.isEditable }
        XCTAssertEqual(chat.bitwardenLookup?.query, "GitHub")
        XCTAssertTrue(chat.messages.last?.isLocalBitwardenReply == true)
        XCTAssertNil(chat.generation)
        XCTAssertNil(chat.approval)
        XCTAssertEqual(vault.searches.count, 3)
        local.masterPassword = "test-master"
        local.unlock()
        try await wait { local.results == vault.matches }
        XCTAssertEqual(vault.searches, ["GitHub", "github", "gitlab", "GitHub"])
        XCTAssertEqual(authentications, 2)
        XCTAssertNil(local.revealed)
        XCTAssertTrue(board.string(forType: .string) == nil)
    }

    func testDirectLookupWithoutModelCannotReplayAcrossUnlocks() async throws {
        let suite = "AIChatVaultUnlock.\(UUID())"
        let folder = URL.temporaryDirectory.appending(path: suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = TerminalAISettings(defaults: defaults, keyStore: Keys())
        let store = AIChatStore(database: AIChatPersistence(fileURL: folder.appending(path: "chat.sqlite")))
        await store.start(settings: settings)
        addTeardownBlock {
            await store.prepareForTermination()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let chat = try XCTUnwrap(store.selected)
        XCTAssertNil(store.model(for: chat))
        let vault = LocalVault()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let local = BitwardenStore(vault: vault, auth: BitwardenDeviceAuth { _ in XCTFail(); return false },
                                   clipboard: BitwardenClipboard(board: board), isActive: { true })
        defer { local.lock() }
        func unlock() async throws {
            local.masterPassword = "test-master"
            local.unlock()
            try await wait { local.phase == .ready }
        }
        func ask(_ question: String) throws -> BitwardenChatLookup {
            store.updateDraft(question, in: chat)
            store.send(chat, bitwardenUnlockID: local.unlockID)
            return try XCTUnwrap(chat.bitwardenLookup)
        }
        local.checkAccount()
        try await wait { local.phase == .locked }
        try await unlock()
        let stale = try ask("GitHub 的密码是什么？")
        // Change the unlock before SwiftUI has even mounted the card.
        local.lock()
        try await unlock()
        let host = NSHostingController(rootView: AIChatView(store: store, settings: settings, bitwarden: local).defaultAppStorage(defaults))
        let window = NSWindow(contentViewController: host)
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 720, height: 568))
        window.orderBack(nil)
        defer { window.close() }
        host.view.layoutSubtreeIfNeeded()
        try await wait { local.window === window && window.firstResponder is AIChatTextEditor.Editor }
        let editor = try XCTUnwrap(window.firstResponder as? AIChatTextEditor.Editor)
        XCTAssertFalse(stale.started)
        XCTAssertTrue(vault.searches.isEmpty)

        let current = try ask("expired的密码是什么")
        try await wait { local.phase == .locked && local.error == .locked && !editor.isEditable }
        XCTAssertTrue(chat.bitwardenLookup === current)
        try await unlock()
        try await wait { editor.isEditable }
        XCTAssertEqual(vault.searches, ["expired"])
        XCTAssertNil(local.results)
        _ = try ask("GitHub 的密码是什么？")
        try await wait { local.results == vault.matches }
        chat.assistantEnabled = false
        try await wait { chat.bitwardenLookup == nil && local.window == nil && local.results == nil }
        XCTAssertEqual(vault.searches, ["expired", "GitHub"])
        XCTAssertTrue(vault.reads.isEmpty)
    }

    func testInlineLookupUnlocksOnceAndKeepsLocalValuesOutOfChatAndExport() async throws {
        let suite = "AIChatInlineVault.\(UUID())"
        let folder = URL.temporaryDirectory.appending(path: suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = TerminalAISettings(defaults: defaults, keyStore: Keys())
        try settings.apply(.init(service: .ollama, baseURL: TerminalAIService.ollama.defaultBaseURL, model: "test"), apiKeyDraft: "")
        let store = AIChatStore(database: AIChatPersistence(fileURL: folder.appending(path: "chat.sqlite"))) { _ in
            Provider(tool: .openBitwarden, arguments: #"{"query":"github.com"}"#)
        }
        let executor = Executor()
        store.toolExecutor = executor
        await store.start(settings: settings)
        addTeardownBlock {
            await store.prepareForTermination()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let chat = try XCTUnwrap(store.selected)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let vault = LocalVault()
        let local = BitwardenStore(vault: vault, auth: BitwardenDeviceAuth { _ in true },
                                   clipboard: BitwardenClipboard(board: board), isActive: { true })
        defer { local.lock() }
        let page = AIChatView(store: store, settings: settings, bitwarden: local).defaultAppStorage(defaults)
        let host = NSHostingController(rootView: page)
        func searchField(_ view: NSView) -> NSSearchField? {
            if let field = view as? NSSearchField, field.placeholderString == "在本机搜索网站、名称或用户名" { return field }
            return view.subviews.lazy.compactMap(searchField).first
        }
        func hasSearchField(_ view: NSView) -> Bool {
            searchField(view) != nil
        }
        let window = NSWindow(contentViewController: host)
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1050, height: 790))
        window.appearance = NSAppearance(named: .aqua)
        window.orderBack(nil)
        defer { window.close() }
        host.view.layoutSubtreeIfNeeded()
        try await wait { window.firstResponder is AIChatTextEditor.Editor }
        let editor = try XCTUnwrap(window.firstResponder as? AIChatTextEditor.Editor)
        store.updateDraft("github的密码是什么", in: chat)
        store.send(chat)
        try await wait { chat.approval != nil }
        XCTAssertEqual(chat.approval?.action.bitwardenQuery, "github")
        XCTAssertNil(local.window)
        XCTAssertTrue(vault.searches.isEmpty)
        store.respond(to: try XCTUnwrap(chat.approval), in: chat, allow: true)
        try await wait { local.phase == .locked && local.window === window && !editor.isEditable }
        XCTAssertNil(window.attachedSheet)
        XCTAssertTrue(vault.searches.isEmpty)
        local.masterPassword = "test-master"
        local.unlock()
        try await wait { local.results?.count == 2 && editor.isEditable }
        XCTAssertEqual(vault.searches, ["github"])
        XCTAssertFalse(hasSearchField(host.view))
        XCTAssertEqual(chat.bitwardenLookup?.query, "github")
        XCTAssertTrue(vault.reads.isEmpty)
        XCTAssertNil(local.selected)
        XCTAssertNil(local.revealed)
        XCTAssertNil(chat.approval)
        XCTAssertFalse(chat.info.isGenerating)
        XCTAssertEqual(executor.reads, 0)
        local.select(vault.matches[1].id)
        local.access(.reveal)
        try await wait { local.revealed != nil }
        XCTAssertEqual(vault.reads, [vault.matches[1].id])
        local.copyUsername(for: vault.matches[0])
        XCTAssertNil(local.revealed)
        XCTAssertEqual(board.string(forType: .string), "work@example.test")
        local.select(vault.matches[0].id)
        local.access(.copy)
        try await wait { local.activity == nil }
        XCTAssertEqual(board.string(forType: .string), "test-value-work@example.test")
        XCTAssertNil(local.revealed)
        chat.bitwardenLookup = nil
        try await wait { local.window == nil && local.results == nil }
        XCTAssertEqual(local.phase, .ready)
        XCTAssertTrue(chat.info.draft.isEmpty)
        let exported = try await store.transcript(chat)
        let stored = try await store.database.messages(in: chat.id)
        for text in [exported, String(decoding: try JSONEncoder().encode(stored), as: UTF8.self)] {
            for value in ["example.test", "test-value", "test-master", "local-search-only", "github.com"] {
                XCTAssertFalse(text.contains(value))
            }
        }
        store.newChat()
        let empty = try XCTUnwrap(store.selected)
        try await wait { window.firstResponder is AIChatTextEditor.Editor }
        let emptyEditor = try XCTUnwrap(window.firstResponder as? AIChatTextEditor.Editor)
        empty.bitwardenLookup = BitwardenChatLookup()
        try await wait { local.window === window && searchField(host.view)?.currentEditor() != nil }
        let field = try XCTUnwrap(searchField(host.view))
        let lookupEditor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(window.firstResponder === lookupEditor)
        XCTAssertFalse(lookupEditor === emptyEditor)
        XCTAssertTrue(field.isEditable && lookupEditor.isFieldEditor)
        XCTAssertFalse(lookupEditor.isAutomaticDataDetectionEnabled)
        XCTAssertFalse(lookupEditor.isAutomaticLinkDetectionEnabled)
        XCTAssertEqual(field.maximumRecents, 0)
        XCTAssertTrue(local.query.isEmpty)
        XCTAssertNil(window.attachedSheet)
        XCTAssertEqual(vault.searches, ["github"])
        lookupEditor.insertText("local-search-only", replacementRange: lookupEditor.selectedRange())
        try await wait { local.query == "local-search-only" }
        lookupEditor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await wait { local.results == [] }
        XCTAssertEqual(vault.unlocks, 1)
        XCTAssertEqual(empty.info.messageCount, 0)
        XCTAssertTrue(empty.info.draft.isEmpty)
        store.select(chat)
        try await wait { local.window == nil && !chat.needsPage }
        XCTAssertNil(chat.bitwardenLookup)
        XCTAssertNil(empty.bitwardenLookup)
        XCTAssertEqual(local.phase, .ready)
        XCTAssertEqual(chat.bitwardenSite(forReply: 2), "github")
        XCTAssertNil(chat.bitwardenSite(forReply: 4))
        store.regenerate(chat)
        try await wait { chat.approval != nil }
        store.respond(to: try XCTUnwrap(chat.approval), in: chat, allow: true)
        try await wait { local.results?.count == 2 }
        XCTAssertEqual(vault.unlocks, 1)
        XCTAssertEqual(vault.searches, ["github", "local-search-only", "github"])
        XCTAssertFalse(hasSearchField(host.view))
        XCTAssertNil(window.attachedSheet)
        store.updateDraft("gitlab的密码是什么", in: chat)
        store.send(chat)
        try await wait { chat.approval != nil }
        XCTAssertEqual(chat.approval?.action.bitwardenQuery, "gitlab")
        store.respond(to: try XCTUnwrap(chat.approval), in: chat, allow: true)
        try await wait { local.results == [] }
        XCTAssertFalse(hasSearchField(host.view))
        XCTAssertEqual(chat.bitwardenSite(forReply: 2), "github")
        XCTAssertEqual(chat.bitwardenSite(forReply: 4), "gitlab")
        XCTAssertEqual(vault.searches, ["github", "local-search-only", "github", "gitlab"])
        XCTAssertEqual(vault.unlocks, 1)
        local.lock()
        XCTAssertNil(local.results)
        XCTAssertNil(board.string(forType: .string))
        XCTAssertEqual(local.phase, .locked)
    }
}

extension AIChatToolWorkspaceTests {
    func testOneClickOptInCompletesInitialRequestAndNextReadInCompactWindow() async throws {
        let suite = "AIChatFirstChoice.\(UUID())"
        let folder = URL.temporaryDirectory.appending(path: suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = TerminalAISettings(defaults: defaults, keyStore: Keys())
        try settings.apply(.init(service: .ollama, baseURL: TerminalAIService.ollama.defaultBaseURL, model: "test"), apiKeyDraft: "")
        let store = AIChatStore(database: AIChatPersistence(fileURL: folder.appending(path: "chat.sqlite"))) { _ in Provider() }
        let executor = Executor()
        store.toolExecutor = executor
        await store.start(settings: settings)
        addTeardownBlock {
            await store.prepareForTermination()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let chat = try XCTUnwrap(store.selected)
        let host = NSHostingController(rootView: AIChatView(store: store, settings: settings).defaultAppStorage(defaults))
        let window = NSWindow(contentViewController: host)
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 540, height: 483))
        window.orderBack(nil)
        defer { window.close() }
        try await wait { window.firstResponder is AIChatTextEditor.Editor }
        store.updateDraft("帮我查询运行中心有多少个任务", in: chat)
        store.send(chat)
        try await wait { chat.approval?.choosingPermissions == true }
        XCTAssertEqual(executor.reads, 0)
        try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.3))
        let input = try XCTUnwrap(window.firstResponder as? AIChatTextEditor.Editor)
        let rect = input.convert(input.visibleRect, to: nil)
        let point = NSPoint(x: rect.maxX - 46, y: rect.maxY + 48)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
                                            pressure: type == .leftMouseUp ? 0 : 1))
        }
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        window.sendEvent(try event(.leftMouseDown))
        try await wait { !chat.info.isGenerating }
        XCTAssertTrue(settings.chatPermissions.manages)
        XCTAssertEqual(executor.reads, 1)
        XCTAssertEqual(chat.messages.last?.toolRecords?.last?.sharing, .permitted)
        store.updateDraft("现在呢？", in: chat)
        store.send(chat)
        try await wait { !chat.info.isGenerating || chat.approval != nil }
        XCTAssertNil(chat.approval)
        XCTAssertEqual(executor.reads, 2)
        XCTAssertEqual(chat.messages.last?.state, .complete)
    }
}
