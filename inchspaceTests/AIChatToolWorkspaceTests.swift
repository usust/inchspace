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
        func stream(messages: [TerminalAIProviderMessage]) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { $0.finish(throwing: TerminalAIError.invalidResponse) }
        }
        func streamTools(messages: [TerminalAIProviderMessage], tools: [AIChatToolSchema]) -> AsyncThrowingStream<AIChatToolEvent, Error> {
            AsyncThrowingStream { continuation in
                if messages.last?.role == "tool" { continuation.yield(.text("运行中心暂无任务。")) }
                else { continuation.yield(.calls([.init(id: "summary", name: AIChatTool.tasks.rawValue, arguments: "{}")])) }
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

    func testNativeCardBlocksReturnAndRequiresDistinctApprovalsInCompactAndWideWindows() async throws {
        let suite = "AIChatToolWorkspace.\(UUID())"
        let folder = URL.temporaryDirectory.appending(path: suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = TerminalAISettings(defaults: defaults, keyStore: Keys())
        try settings.apply(.init(service: .ollama, baseURL: TerminalAIService.ollama.defaultBaseURL, model: "test"), apiKeyDraft: "")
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
        chat.mode = .readOnly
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
