import Synchronization
import XCTest
@testable import inchspace

nonisolated final class AIChatStoreTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let suite = "AIChatStoreTests.\(UUID().uuidString)"
    private var requests: [ChatStreamProbe] = []
}

@MainActor
extension AIChatStoreTests {
    func testMultiTurnContextSurvivesRelaunchAndIncludesOlderUnloadedPages() async throws {
        let store = try await launch()
        let chat = try XCTUnwrap(store.selected)
        var expected: [String] = []
        // Cross both the request builder's 32-message page and the visible 50-message page.
        for turn in 1...27 {
            let question = turn == 1 ? "我在写 SwiftUI 应用。\n目标平台是 macOS" : "问题 \(turn)"
            let request = try await send(question, in: chat, store: store)
            expected.append(question)
            XCTAssertEqual(request.messages.first?.role, "system")
            XCTAssertEqual(request.messages.dropFirst().map(\.role), expected.indices.map { $0.isMultiple(of: 2) ? "user" : "assistant" })
            XCTAssertEqual(request.contents, expected)
            let answer = "回答 \(turn)"
            try await finish(request, answer, in: chat)
            expected.append(answer)
        }
        XCTAssertEqual(chat.info.title, "我在写 SwiftUI 应用")
        store.rename(chat, to: "  应用设计  ")
        store.togglePin(chat)
        store.updateDraft("帮我设计首页", in: chat)
        store.newChat()
        let other = try XCTUnwrap(store.selected)
        store.updateDraft("另一条草稿", in: other)
        store.select(chat)
        try await waitUntil { !chat.needsPage }
        await store.prepareForTermination()
        XCTAssertNil(store.writes.error)

        let reopened = try await launch()
        let resumed = try XCTUnwrap(reopened.selected)
        XCTAssertEqual(resumed.id, chat.id)
        XCTAssertEqual(resumed.info.title, "应用设计")
        XCTAssertTrue(resumed.info.isPinned)
        XCTAssertEqual(resumed.info.draft, "帮我设计首页")
        XCTAssertEqual(reopened.sessions.first { $0.id == other.id }?.info.draft, "另一条草稿")
        XCTAssertTrue(resumed.hasOlder)
        let request = try await begin(in: resumed) { reopened.send(resumed) }
        XCTAssertEqual(request.contents, expected + ["帮我设计首页"])
        try await finish(request, "首页方案", in: resumed)
        await reopened.loadPage(in: resumed)
        XCTAssertEqual(resumed.messages.map(\.content), expected + ["帮我设计首页", "首页方案"])
        let hits = try await reopened.search("SwiftUI")
        XCTAssertEqual(hits, [chat.id])
    }

    func testConcurrentStreamsRemainIndependentAcrossSelectionAndDuplicateSends() async throws {
        let store = try await launch()
        let first = try XCTUnwrap(store.selected)
        let a = try await send("甲问", in: first, store: store)
        a.output.yield("甲")
        try await waitUntil { first.messages.last?.content == "甲" }
        store.newChat()
        let second = try XCTUnwrap(store.selected)
        let b = try await send("乙问", in: second, store: store)
        XCTAssertEqual(b.contents, ["乙问"])
        store.updateDraft("乙追问", in: second)
        store.send(second)
        store.regenerate(second)
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(second.info.messageCount, 2)
        XCTAssertEqual(second.info.draft, "乙追问")
        b.output.yield("乙")
        try await waitUntil { second.messages.last?.content == "乙" }
        try await finish(a, "答", in: first)
        XCTAssertTrue(second.info.isGenerating)
        store.select(first)
        try await waitUntil { !first.needsPage }
        XCTAssertEqual(first.messages.map(\.content), ["甲问", "甲答"])
        try await finish(b, "答", in: second)
        store.select(second)
        try await waitUntil { !second.needsPage }
        XCTAssertEqual(second.messages.map(\.content), ["乙问", "乙答"])
        let followup = try await begin(in: second) { store.send(second) }
        XCTAssertEqual(followup.contents, ["乙问", "乙答", "乙追问"])
        try await finish(followup, "乙答二", in: second)
        await store.flush()
        XCTAssertNil(store.writes.error)
    }

    func testStreamCheckpointPersistsShortBurstEvenWhenNoMoreTokensArrive() async throws {
        let store = try await launch()
        let chat = try XCTUnwrap(store.selected)
        let request = try await send("等待下一段", in: chat, store: store)
        request.output.yield("短")
        request.output.yield("片段")
        try await waitUntil { chat.messages.last?.content == "短片段" }

        // An independent reader sees only committed rows. Do not trigger a save by stopping or exporting.
        let reader = AIChatPersistence(fileURL: directory.appending(path: "chat.sqlite"))
        try await Task.sleep(for: .seconds(1))
        let deadline = ContinuousClock.now + .seconds(3)
        var saved = try await reader.messages(in: chat.id, limit: 1).last
        while saved?.content != "短片段", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
            saved = try await reader.messages(in: chat.id, limit: 1).last
        }
        XCTAssertTrue(chat.info.isGenerating)
        XCTAssertEqual(saved?.state, .generating)
        XCTAssertEqual(saved?.id, chat.messages.last?.id)
        XCTAssertEqual(saved?.content, "短片段")
        try await finish(request, "结束", in: chat)
        await store.flush()
        let completed = try await reader.messages(in: chat.id, limit: 1).last
        XCTAssertEqual(completed?.state, .complete)
        XCTAssertEqual(completed?.content, "短片段结束")
    }

    func testFollowUpKeepsCodeWhitespaceButExcludesStoppedFailedAndBlankReplies() async throws {
        let store = try await launch()
        let chat = try XCTUnwrap(store.selected)
        store.updateDraft(" \t\n", in: chat)
        store.send(chat)
        XCTAssertTrue(requests.isEmpty)
        XCTAssertTrue(chat.messages.isEmpty)

        let code = "    if value:\n        print(value)  \n\t"
        let answer = "    print(value)\n"
        let valid = try await send(code, in: chat, store: store)
        XCTAssertEqual(valid.contents, [code])
        try await finish(valid, answer, in: chat)
        let stopped = try await send("中途停止", in: chat, store: store)
        stopped.output.yield("被停止的片段")
        try await waitUntil { chat.messages.last?.content == "被停止的片段" }
        store.stop(chat)
        let failed = try await send("连接失败", in: chat, store: store)
        failed.output.yield("失败前的片段")
        failed.output.finish(throwing: URLError(.networkConnectionLost))
        try await waitUntil { !chat.info.isGenerating }
        let blank = try await send("空白回答", in: chat, store: store)
        try await finish(blank, " \t\n", in: chat)
        XCTAssertEqual(chat.messages.filter { $0.role == .assistant }.map(\.state), [.complete, .stopped, .failed, .failed])
        let next = try await send("继续解释", in: chat, store: store)
        XCTAssertEqual(next.contents, [code, answer, "继续解释"])
        try await finish(next, "解释完成", in: chat)
        await store.flush()
    }

    func testStopRetryAfterPartialErrorAndRegenerateReplaceOnlyTheLastAnswer() async throws {
        let store = try await launch()
        let chat = try XCTUnwrap(store.selected)
        let stopped = try await send("需要重试", in: chat, store: store)
        let originalID = chat.messages.first?.id
        stopped.output.yield("已收到")
        try await waitUntil { chat.messages.last?.content == "已收到" }
        store.stop(chat)
        XCTAssertEqual(chat.messages.last?.state, .stopped)
        XCTAssertEqual(chat.messages.last?.content, "已收到")
        let failed = try await begin(in: chat) { store.regenerate(chat) }
        stopped.output.yield("过期回复")
        stopped.output.finish()
        XCTAssertEqual(failed.contents, ["需要重试"])
        failed.output.yield("连接中断前")
        failed.output.yield("最后一段")
        failed.output.finish(throwing: URLError(.networkConnectionLost))
        try await waitUntil { !chat.info.isGenerating }
        XCTAssertEqual(chat.messages.last?.state, .failed)
        XCTAssertNotNil(chat.messages.last?.error)
        XCTAssertEqual(chat.messages.last?.content, "连接中断前最后一段")
        let retry = try await begin(in: chat) { store.regenerate(chat) }
        XCTAssertEqual(retry.contents, ["需要重试"])
        try await finish(retry, "成功", in: chat)
        let regeneration = try await begin(in: chat) { store.regenerate(chat) }
        XCTAssertEqual(regeneration.contents, ["需要重试"])
        try await finish(regeneration, "最终回答", in: chat)
        XCTAssertEqual(chat.messages.first?.id, originalID)
        XCTAssertEqual(chat.info.messageCount, 2)
        XCTAssertNil(chat.messages.last?.error)
        let next = try await send("继续", in: chat, store: store)
        XCTAssertEqual(next.contents, ["需要重试", "最终回答", "继续"])
        try await finish(next, "下一轮", in: chat)
        await store.flush()
        let persisted = try await store.database.messages(in: chat.id)
        XCTAssertEqual(persisted.map(\.content), ["需要重试", "最终回答", "继续", "下一轮"])
    }

    func testDeletingGeneratingChatCancelsItsStreamAndDoesNotRecreateIt() async throws {
        let store = try await launch()
        let deleted = try XCTUnwrap(store.selected)
        let request = try await send("将被删除", in: deleted, store: store)
        request.output.yield("部分回答")
        try await waitUntil { deleted.messages.last?.content == "部分回答" }
        store.updateDraft("延迟保存的草稿", in: deleted)
        let task = try XCTUnwrap(deleted.generation?.task)
        store.delete(deleted)
        XCTAssertTrue(task.isCancelled)
        request.output.yield("晚到的内容")
        request.output.finish()
        await task.value
        await store.flush()
        let reopened = try await launch()
        XCTAssertEqual(reopened.sessions.count, 1)
        let current = try XCTUnwrap(reopened.selected)
        XCTAssertNotEqual(current.id, deleted.id)
        XCTAssertTrue(current.info.isBlank)
        let deletedMessages = try await reopened.database.messages(in: deleted.id)
        XCTAssertTrue(deletedMessages.isEmpty)
    }

    func testTerminationPreservesPartialAnswerAndDraftButExcludesIncompleteTurnFromContext() async throws {
        let store = try await launch()
        let chat = try XCTUnwrap(store.selected)
        let previous = try await send("完整问题", in: chat, store: store)
        try await finish(previous, "完整回答", in: chat)
        let active = try await send("未完成问题", in: chat, store: store)
        active.output.yield("未完成回答")
        try await waitUntil { chat.messages.last?.content == "未完成回答" }
        store.updateDraft("保留的草稿", in: chat)
        await store.prepareForTermination()
        XCTAssertNil(store.writes.error)

        let relaunched = try await launch()
        let restored = try XCTUnwrap(relaunched.selected)
        XCTAssertFalse(restored.info.isGenerating)
        XCTAssertEqual(restored.messages.last?.state, .interrupted)
        XCTAssertEqual(restored.messages.last?.content, "未完成回答")
        XCTAssertEqual(restored.info.draft, "保留的草稿")
        let next = try await begin(in: restored) { relaunched.send(restored) }
        XCTAssertEqual(next.contents, ["完整问题", "完整回答", "保留的草稿"])
        try await finish(next, "下一条", in: restored)
        await relaunched.flush()
    }

    func testSwitchingModelPreservesDefaultsAndChangedDestinationsRequireConsent() async throws {
        let store = try await launch()
        let settings = try XCTUnwrap(store.service?.settings)
        let chat = try XCTUnwrap(store.selected)
        let first = try await send("本地问题", in: chat, store: store)
        try await finish(first, "本地回答", in: chat)
        let local = try XCTUnwrap(settings.providerProfiles.first { $0.id == settings.activeProviderID })
        let alternate = try XCTUnwrap(AIChatModel(profile: local, model: "local-b"))
        let hosted = try XCTUnwrap(AIChatModel(profile: local, model: "hosted:cloud"))
        XCTAssertEqual(store.choose(alternate, in: chat), .applied)
        XCTAssertEqual(settings.model, "local-a")
        XCTAssertEqual(store.choose(hosted, in: chat), .needsConfirmation)
        XCTAssertEqual(chat.info.model, alternate)
        let second = try await send("换个模型", in: chat, store: store)
        XCTAssertEqual(second.model, alternate)
        try await finish(second, "另一个回答", in: chat)
        XCTAssertEqual(chat.messages.compactMap(\.model), ["local-a", "local-b"])

        var cloud = TerminalAIProviderProfile(name: "远程", configuration: .init(
            service: .custom, baseURL: "https://one.example/v1", model: "remote"
        ))
        try settings.saveProvider(cloud, apiKeyDraft: "")
        let remote = try XCTUnwrap(AIChatModel(profile: cloud))
        XCTAssertEqual(store.choose(remote, in: chat), .needsConfirmation)
        XCTAssertEqual(chat.info.model, alternate)
        XCTAssertEqual(store.choose(remote, in: chat, sharingHistory: true), .applied)
        let third = try await send("已同意携带历史", in: chat, store: store)
        XCTAssertEqual(third.contents, ["本地问题", "本地回答", "换个模型", "另一个回答", "已同意携带历史"])
        try await finish(third, "远程回答", in: chat)
        cloud.configuration.baseURL = "https://two.example/v1"
        try settings.saveProvider(cloud, apiKeyDraft: "")
        let changed = try XCTUnwrap(AIChatModel(profile: cloud))
        XCTAssertTrue(store.service?.unavailableReason(for: remote)?.contains("服务地址") == true)
        XCTAssertNil(store.service?.unavailableReason(for: changed))
        store.updateDraft("地址变更后保留草稿", in: chat)
        store.send(chat)
        XCTAssertEqual(requests.count, 3)
        XCTAssertNotNil(chat.inputError)
        XCTAssertEqual(chat.info.draft, "地址变更后保留草稿")
        XCTAssertEqual(store.choose(remote, in: chat, sharingHistory: true), .unavailable)
        XCTAssertEqual(store.choose(changed, in: chat), .needsConfirmation)
        store.newChat(model: changed)
        let blank = try XCTUnwrap(store.selected)
        let fresh = try await send("不携带历史", in: blank, store: store)
        XCTAssertEqual(fresh.contents, ["不携带历史"])
        try await finish(fresh, "全新回答", in: blank)
        await store.flush()
    }

    func testDefaultChangesKeepConversationModelButChangedServiceDoesNotRebind() async throws {
        let store = try await launch()
        let service = try XCTUnwrap(store.service)
        let chat = try XCTUnwrap(store.selected)
        let model = try XCTUnwrap(store.model(for: chat))
        var profile = try XCTUnwrap(service.settings.providerProfiles.first { $0.id == model.providerID })
        profile.configuration.model = "replacement-default"
        profile.configuration.baseURL += "/"
        try service.settings.saveProvider(profile, apiKeyDraft: "")
        XCTAssertNil(service.unavailableReason(for: model))
        XCTAssertEqual(store.model(for: chat), model)
        let sent = try await send("保留当前模型", in: chat, store: store)
        XCTAssertEqual(sent.model, model)
        try await finish(sent, "好", in: chat)

        profile.configuration.service = .custom
        try service.settings.saveProvider(profile, apiKeyDraft: "")
        XCTAssertTrue(service.unavailableReason(for: model)?.contains("服务类型") == true)
        XCTAssertFalse(service.isAvailable(model))
        let changed = try XCTUnwrap(AIChatModel(profile: profile))
        XCTAssertEqual(store.choose(changed, in: chat), .needsConfirmation)
        XCTAssertEqual(store.model(for: chat), model)
        profile.id = UUID().uuidString
        let missing = try XCTUnwrap(AIChatModel(profile: profile))
        XCTAssertTrue(service.unavailableReason(for: missing)?.contains("移除") == true)
        XCTAssertEqual(store.choose(missing, in: chat), .unavailable)
        XCTAssertEqual(requests.count, 1)
        await store.prepareForTermination()
    }

    func testContextBudgetTrimsOldPairsButKeepsLocalMessagesAndOversizedDraft() async throws {
        let store = try await launch()
        let chat = try XCTUnwrap(store.selected)
        let first = try await send("第一轮", in: chat, store: store)
        let longAnswer = String(repeating: "历史", count: 1_000)
        try await finish(first, longAnswer, in: chat)
        let second = try await send("第二轮", in: chat, store: store)
        try await finish(second, "第二个回答", in: chat)
        var model = try XCTUnwrap(chat.info.model)
        model.contextWindow = 1_024
        XCTAssertEqual(store.choose(model, in: chat), .applied)
        let last = try await send("第三轮", in: chat, store: store)
        XCTAssertEqual(last.contents, ["第二轮", "第二个回答", "第三轮"])
        try await finish(last, "第三个回答", in: chat)
        XCTAssertEqual(chat.messages.last?.historyTrimmed, true)
        store.updateDraft(longAnswer, in: chat)
        store.send(chat)
        XCTAssertNotNil(chat.inputError)
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(chat.info.draft, longAnswer)
        await store.flush()
        let persisted = try await store.database.messages(in: chat.id)
        XCTAssertEqual(persisted.map(\.content), ["第一轮", longAnswer, "第二轮", "第二个回答", "第三轮", "第三个回答"])
    }

    func testSwitchingWhileStreamingKeepsTheOriginalModelAndManualTitle() async throws {
        let store = try await launch()
        let chat = try XCTUnwrap(store.selected)
        store.newChat()
        XCTAssertTrue(store.selected === chat)
        store.rename(chat, to: "工作笔记")
        let request = try await send("第一问", in: chat, store: store)
        let local = try XCTUnwrap(chat.info.model)
        let profile = try XCTUnwrap(store.service?.settings.providerProfiles.first { $0.id == local.providerID })
        let other = try XCTUnwrap(AIChatModel(profile: profile, model: "local-b"))
        XCTAssertEqual(store.choose(other, in: chat), .applied)
        try await finish(request, "第一答", in: chat)
        XCTAssertEqual(chat.messages.last?.model, local.name)
        XCTAssertEqual(chat.info.title, "工作笔记")
        let next = try await send("继续", in: chat, store: store)
        XCTAssertEqual(next.model, other)
        XCTAssertEqual(next.contents, ["第一问", "第一答", "继续"])
        try await finish(next, "第二答", in: chat)
        store.newChat()
        XCTAssertEqual(store.selected?.info.model, local)
        let hits = try await store.search("工作笔记")
        XCTAssertEqual(hits, [chat.id])
        await store.prepareForTermination()
    }

    // MARK: - Real store and database, controllable network boundary

    private func launch() async throws -> AIChatStore {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { [directory, suite] in
            try? FileManager.default.removeItem(at: directory)
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        let settings = TerminalAISettings(defaults: defaults, keyStore: ChatTestKeyStore())
        if settings.model.isEmpty {
            try settings.apply(.init(service: .ollama, baseURL: TerminalAIService.ollama.defaultBaseURL, model: "local-a"), apiKeyDraft: "")
        }
        let store = AIChatStore(database: AIChatPersistence(fileURL: directory.appending(path: "chat.sqlite"))) { [weak self] model in
            let request = ChatStreamProbe(model)
            self?.requests.append(request)
            return request
        }
        await store.start(settings: settings)
        XCTAssertNil(store.startError)
        return store
    }

    private func send(_ question: String, in chat: AIChatSession, store: AIChatStore) async throws -> ChatStreamProbe {
        store.updateDraft(question, in: chat)
        let request = try await begin(in: chat) { store.send(chat) }
        XCTAssertTrue(chat.info.draft.isEmpty)
        XCTAssertEqual(chat.messages.dropLast().last?.content, question)
        return request
    }

    private func begin(in chat: AIChatSession, _ action: () -> Void) async throws -> ChatStreamProbe {
        let index = requests.count
        action()
        XCTAssertTrue(chat.info.isGenerating)
        XCTAssertEqual(chat.messages.last?.state, .generating)
        try await waitUntil { self.requests.count > index && !self.requests[index].messages.isEmpty }
        return requests[index]
    }

    private func finish(_ request: ChatStreamProbe, _ text: String, in chat: AIChatSession) async throws {
        request.output.yield(text)
        request.output.finish()
        try await waitUntil { !chat.info.isGenerating }
    }

    private func waitUntil(file: StaticString = #filePath, line: UInt = #line, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate() {
            guard ContinuousClock.now < deadline else {
                XCTFail("等待会话状态改变超时", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

private nonisolated final class ChatStreamProbe: TerminalAIProvider {
    let model: AIChatModel
    private let payload = Mutex<[TerminalAIProviderMessage]>([])
    private let channel = AsyncThrowingStream<String, Error>.makeStream()
    var output: AsyncThrowingStream<String, Error>.Continuation { channel.continuation }
    var messages: [TerminalAIProviderMessage] { payload.withLock { $0 } }
    var contents: [String] { messages.dropFirst().map(\.content) }

    init(_ model: AIChatModel) { self.model = model }

    func stream(messages: [TerminalAIProviderMessage]) -> AsyncThrowingStream<String, Error> {
        payload.withLock { $0 = messages }
        return channel.stream
    }
}

private struct ChatTestKeyStore: TerminalAIKeyStore {
    func apiKey(account: String) throws -> String { "" }
    func saveAPIKey(_ key: String, account: String) throws { XCTFail("测试不应写入密钥") }
    func deleteAPIKey(account: String) throws { XCTFail("测试不应删除密钥") }
}
