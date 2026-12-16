import Foundation
import Synchronization
import XCTest
@testable import inchspace

@MainActor
final class AIChatToolRunTests: XCTestCase {
    private let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private let provider = ToolScript()
    private let executor = RecordingExecutor()
    private let suite = "AIChatToolRun.\(UUID())"

    private func launch(remote: Bool = false, provider: (any AIChatToolProvider)? = nil) async throws
        -> (AIChatStore, AIChatSession) {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = TerminalAISettings(defaults: defaults, keyStore: NoToolKeys())
        try settings.apply(.init(service: remote ? .custom : .ollama,
                                 baseURL: remote ? "https://models.example/v1" : TerminalAIService.ollama.defaultBaseURL,
                                 model: "test-model"), apiKeyDraft: "")
        let source = provider ?? self.provider
        let store = AIChatStore(database: AIChatPersistence(fileURL: directory.appending(path: "chat.sqlite"))) { _ in source }
        store.toolExecutor = executor
        store.approvalTimeout = .seconds(4)
        await store.start(settings: settings)
        let chat = try XCTUnwrap(store.selected)
        addTeardownBlock { [directory, suite] in
            await store.prepareForTermination()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        return (store, chat)
    }

    private func call(_ tool: AIChatTool, _ id: String = "one", _ json: String = "{}") -> AIChatToolCall {
        .init(id: id, name: tool.rawValue, arguments: json)
    }

    @discardableResult
    private func send(_ store: AIChatStore, _ chat: AIChatSession, _ text: String = "试试看") throws -> Task<Void, Never> {
        store.updateDraft(text, in: chat)
        store.send(chat)
        return try XCTUnwrap(chat.generation?.task, chat.inputError ?? "请求未发起")
    }

    private func card(_ chat: AIChatSession) async throws -> AIChatApproval {
        let deadline = ContinuousClock.now + .seconds(3)
        while chat.approval == nil && chat.info.isGenerating && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(4))
        }
        return try XCTUnwrap(chat.approval, chat.messages.last?.error ?? "未出现授权")
    }

    func testModesSchemaAndStrictArgumentsRejectCoercionAndExtraProperties() throws {
        let tools = AIChatTool.allCases
        XCTAssertEqual(tools.filter(AIChatMode.chat.allows), [])
        let queries: Set<AIChatTool> = [.tasks, .port, .environments, .terminals, .servers, .zipPreview,
            .syncStatus, .syncDetail, .archiveStatus, .archivePreview, .hostsSummary, .environmentSummary, .pathSummary,
            .sleepSettings, .portSummary, .pythonValidate, .taskDetail, .serviceSummary, .serverDetail, .remoteSummary,
            .xenSummary, .hotspotStatus, .translationStatus, .launchpadSummary, .codexSummary, .appLanguages, .inspectionSummary]
        XCTAssertEqual(Set(tools.filter(AIChatMode.readOnly.allows)), queries)
        XCTAssertEqual(tools.filter(AIChatMode.assistant.allows).count, 47)
        XCTAssertEqual(Set(tools.map(\.destination)), Set(ToolSection.allCases.flatMap(\.destinations) + [.workspace]))
        XCTAssertTrue(tools.allSatisfy { !$0.example.isEmpty && !$0.detail.isEmpty })
        let schema = try JSONEncoder().encode(tools.map(\.schema))
        let definitions = try XCTUnwrap(JSONSerialization.jsonObject(with: schema) as? [[String: Any]])
        for (item, tool) in zip(definitions, tools) {
            let function = try XCTUnwrap(item["function"] as? [String: Any])
            XCTAssertEqual(function["name"] as? String, tool.rawValue)
            let parameters = try XCTUnwrap(function["parameters"] as? [String: Any])
            XCTAssertEqual(parameters["additionalProperties"] as? Bool, false)
            XCTAssertEqual(parameters["required"] as? [String], tool == .port ? ["port"] : [])
        }
        for json in ["", "{}", "[]", #"{"port":0}"#, #"{"port":65536}"#, #"{"port":-1}"#,
                     #"{"port":"80"}"#, #"{"port":1.0}"#, #"{"port":true}"#, #"{"port":80,"port":81}"#,
                     #"{"port":80,"host":"x"}"#, #"{"port": 10,}"#] {
            XCTAssertThrowsError(try AIChatToolAction(call: call(.port, "one", json), allowed: tools))
        }
        for tool in tools where tool != .port {
            XCTAssertThrowsError(try AIChatToolAction(call: call(tool, "one", #"{"path":"private"}"#), allowed: tools))
            XCTAssertThrowsError(try AIChatToolAction(call: call(tool), allowed: []))
            XCTAssertNoThrow(try AIChatToolAction(call: call(tool, "one", "\n{ }\t"), allowed: tools))
        }
        let port = try AIChatToolAction(call: call(.port, "one", " { \"port\" : 65535 } \n"), allowed: tools)
        XCTAssertEqual(port.port, 65535)
        XCTAssertThrowsError(try AIChatToolAction(call: .init(id: "i", name: "unknown", arguments: "{}"), allowed: tools))
    }

    func testPlainChatNeverExposesToolsAndTextCannotImpersonateAFunction() async throws {
        let (store, chat) = try await launch()
        XCTAssertEqual(chat.mode, .chat)
        chat.mode = .assistant
        chat.disabledTools = [.connect]
        store.newChat()
        XCTAssertEqual(chat.mode, .chat)
        XCTAssertTrue(chat.disabledTools.isEmpty)
        await (try send(store, chat)).value
        XCTAssertTrue(provider.requests[0].plain)
        XCTAssertNil(chat.messages.last?.answeredWithoutTools)
        XCTAssertEqual(provider.requests[0].messages.first?.content, AIChatContextBuilder.system)
        chat.mode = .readOnly
        chat.disabledTools = [.port]
        provider.queue([.text("```json\n{\"tool_calls\":[{\"name\":\"open_terminal\"}]}\n```")])
        await (try send(store, chat)).value
        XCTAssertEqual(provider.requests.last?.toolCount, 26)
        XCTAssertFalse(provider.requests.last?.messages.first?.content.contains("无法直接操作") == true)
        XCTAssertNil(chat.approval)
        XCTAssertEqual(chat.messages.last?.state, .complete)
        XCTAssertEqual(chat.messages.last?.answeredWithoutTools, true)
        XCTAssertTrue(executor.actions.isEmpty)
    }

    func testReadOnlyModuleSelectionLeavesHiddenOperationPreferencesAlone() async throws {
        let (_, chat) = try await launch()
        chat.mode = .readOnly
        chat.disabledTools = [.syncStatus, .syncRun, .archiveOrganize]
        chat.enableOnly(.fileSync)
        XCTAssertEqual(chat.availableTools, [.syncStatus, .syncDetail])
        chat.mode = .assistant
        XCTAssertFalse(chat.availableTools.contains(.syncRun))
        XCTAssertFalse(chat.availableTools.contains(.archiveOrganize))
        XCTAssertTrue(chat.availableTools.contains(.restartTask))
        chat.enableOnly(.autoArchive)
        XCTAssertEqual(chat.availableTools, [.archiveStatus, .archivePreview, .archiveOrganize, .archiveCancel, .archivePause])
    }

    func testSmallContextKeepsEveryPermittedFunctionAndPortBounds() throws {
        let enabled = AIChatTool.allCases.filter { $0 != .connect }
        var context = try AIChatContextBuilder(question: "检查文件同步和自动归档状态", window: 4096, tools: enabled)
        let encoded = try JSONEncoder().encode(context.schemas)
        let entries = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [[String: Any]])
        let functions = entries.compactMap { $0["function"] as? [String: Any] }
        XCTAssertEqual(functions.compactMap { $0["name"] as? String }, enabled.map(\.rawValue))
        let parameters = functions.compactMap { $0["parameters"] as? [String: Any] }
        XCTAssertEqual(parameters.count, 1)
        let port = try XCTUnwrap(parameters.first?["properties"] as? [String: [String: Any]])
        XCTAssertEqual(port["port"]?["minimum"] as? Int, 1)
        XCTAssertEqual(port["port"]?["maximum"] as? Int, 65535)
        try context.reserve(620)
        XCTAssertThrowsError(try AIChatToolAction(call: call(.archiveOrganize, "one", #"{"folder":"/test"}"#), allowed: enabled))
        XCTAssertThrowsError(try AIChatToolAction(call: call(.connect), allowed: enabled))
    }

    func testArchiveAndSyncNeedAcknowledgementPerTargetThenSeparateSharing() async throws {
        let (store, chat) = try await launch()
        chat.mode = .assistant
        let local = try AIChatToolTarget.Snapshot(id: UUID(), title: "private-target", detail: "private-location",
                                                   configuration: [1], disclosure: "private-archive-endpoint")
        for tool in [AIChatTool.archiveOrganize, .syncRun, .syncResume] {
            executor.options = [tool == .archiveOrganize ? .archive(local, tool: tool) : .sync(local, tool: tool)]
            provider.queue([.calls([call(tool)])])
            provider.queue([.text("已收到反馈")])
            let previous = executor.actions.count
            let run = try send(store, chat, tool.example)
            let approval = try await card(chat)
            XCTAssertNotNil(approval.acknowledgement)
            for _ in 0..<2 {
                await store.loadTargets(for: approval, in: chat)
                XCTAssertFalse(approval.acknowledged)
                approval.target = approval.choices?.first
                XCTAssertFalse(approval.canApprove)
                store.respond(to: approval, in: chat, allow: true)
                XCTAssertTrue(chat.approval === approval)
                XCTAssertEqual(executor.actions.count, previous)
                approval.acknowledged = true
                XCTAssertTrue(approval.canApprove)
            }
            store.respond(to: approval, in: chat, allow: true)
            let share = try await card(chat)
            XCTAssertTrue(share.canApprove)
            XCTAssertNil(share.acknowledgement)
            XCTAssertEqual(share.preview, "仅限工具 \(previous + 1)")
            store.respond(to: share, in: chat, allow: true)
            await run.value
            XCTAssertEqual(executor.actions.count, previous + 1)
            XCTAssertEqual(chat.messages.last?.state, .complete)
        }
        let encoded = try JSONEncoder().encode(provider.requests.map(\.messages))
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("private-"))
        await store.flush()
        let messages = try await store.database.messages(in: chat.id)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(messages), as: UTF8.self).contains("private-"))
    }

    func testMixedBatchCannotIncludeDisabledOrWriteToolsInReadOnlyMode() async throws {
        let (store, chat) = try await launch()
        chat.mode = .readOnly
        chat.disabledTools = [.pathSummary]
        for tool in [AIChatTool.syncRun, .syncResume, .archiveOrganize, .cancelTransfer, .pathSummary, .openFavorite] {
            provider.queue([.calls([call(.syncStatus), call(tool, "second")])])
            await (try send(store, chat)).value
            XCTAssertEqual(chat.messages.last?.state, .failed)
            XCTAssertNil(chat.approval)
            XCTAssertTrue(executor.actions.isEmpty)
        }
    }

    func testFollowUpNeedsFreshReadAndTextOnlyRetryCannotClaimPriorExecution() async throws {
        let (store, chat) = try await launch()
        chat.mode = .readOnly
        for (index, prompt) in ["正在运行的任务有几个？", "再查一次，现在呢？"].enumerated() {
            provider.queue([.calls([call(.tasks)])])
            provider.queue([.text("已查询。")])
            let generation = try send(store, chat, prompt)
            let permission = try await card(chat)
            XCTAssertEqual(permission.action.tool, .tasks)
            XCTAssertEqual(executor.actions.count, index)
            store.respond(to: permission, in: chat, allow: true)
            let share = try await card(chat)
            XCTAssertEqual(share.preview, "仅限工具 \(index + 1)")
            store.respond(to: share, in: chat, allow: true)
            await generation.value
            XCTAssertNil(chat.messages.last?.answeredWithoutTools)
        }
        let records = try XCTUnwrap(chat.messages.last?.toolRecords)
        XCTAssertEqual(records.count, 1)
        provider.queue([.text("有两个任务正在运行。")])
        for mode in [AIChatMode.readOnly, .chat] {
            chat.mode = mode
            store.regenerate(chat)
            await chat.generation?.task?.value
            XCTAssertEqual(chat.messages.last?.state, .complete)
            XCTAssertEqual(chat.messages.last?.answeredWithoutTools, true)
            XCTAssertEqual(chat.messages.last?.toolRecords, records)
            XCTAssertEqual(executor.actions.count, 2)
        }
        await store.flush()
        let saved = try await store.database.messages(in: chat.id)
        XCTAssertNil(saved[1].answeredWithoutTools)
        XCTAssertEqual(saved.last?.answeredWithoutTools, true)
    }

    func testContextReservesSchemaAndEvictsWholePairsForToolExchanges() throws {
        XCTAssertNoThrow(try AIChatContextBuilder(question: "查询", window: 1024))
        XCTAssertThrowsError(try AIChatContextBuilder(question: "查询", window: 1024, tools: AIChatTool.allCases))
        let old = String(repeating: "old", count: 450)
        var context = try AIChatContextBuilder(question: "当前问题", window: 2048, tools: [.tasks])
        context.prepend([.init(sequence: 1, role: .user, content: "旧问题"),
                         .init(sequence: 2, role: .assistant, content: old),
                         .init(sequence: 3, role: .user, content: "近问"),
                         .init(sequence: 4, role: .assistant, content: "近答")])
        XCTAssertFalse(context.trimmed)
        try context.reserve(850)
        XCTAssertTrue(context.trimmed)
        XCTAssertEqual(context.messages.dropFirst().map(\.content), ["近问", "近答", "当前问题"])
        XCTAssertThrowsError(try context.reserve(4096))
        XCTAssertEqual(context.messages.map(\.role), ["system", "user"])
    }

    func testOversizedOutputAndEmbeddedSecretsNeverReachPreviewOrStorage() async throws {
        let (store, chat) = try await launch(remote: true)
        chat.mode = .readOnly
        for output in [String(repeating: "秘", count: 342), "TOKEN=secret-value"] {
            executor.summary = output
            provider.queue([.calls([call(.tasks)])])
            provider.queue([.text("已处理")])
            let task = try send(store, chat)
            let read = try await card(chat)
            store.respond(to: read, in: chat, allow: true)
            let share = try await card(chat)
            let expected = output.utf8.count > 1024 ? AIChatToolError.oversized.localizedDescription : "TOKEN=****"
            XCTAssertEqual(share.preview, expected)
            store.respond(to: share, in: chat, allow: true)
            await task.value
            XCTAssertEqual(provider.requests.last?.messages.last?.content, expected)
            await store.flush()
            let rows = try await store.database.messages(in: chat.id)
            XCTAssertEqual(rows.last?.toolRecords?.last?.summary, expected)
            XCTAssertFalse(String(decoding: try JSONEncoder().encode(rows), as: UTF8.self).contains(output))
        }
    }

    func testSleepQueryStreamRequiresApprovalBeforeReading() async throws {
        try await checkQueryApproval("查看本机的睡眠设置", route: "sleepQuery", tool: .sleepSettings)
    }

    func testTaskQueryStreamRequiresApprovalBeforeReading() async throws {
        try await checkQueryApproval("帮我查询运行中心有多少个任务", route: "taskQuery", tool: .tasks)
    }

    func testKrillFinalMessageRepeatsCallWithoutRepeatingReadOrSharingDeniedResult() async throws {
        let requests = ToolRequestCounter()
        let (store, chat) = try await launchQuery("krill", delegate: requests)
        let task = try send(store, chat, "帮我查询运行中心有多少个任务")
        let read = try await card(chat)
        XCTAssertEqual(read.action.tool, .tasks)
        XCTAssertNil(read.preview)
        XCTAssertTrue(executor.actions.isEmpty)
        store.respond(to: read, in: chat, allow: true)

        let share = try await card(chat)
        XCTAssertEqual(share.recordID, read.recordID)
        XCTAssertEqual(share.preview, "仅限工具 1")
        XCTAssertEqual(executor.actions.map(\.tool), [.tasks])
        XCTAssertEqual(requests.count, 1)
        store.respond(to: share, in: chat, allow: false)
        await task.value

        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(executor.actions.map(\.tool), [.tasks])
        XCTAssertEqual(chat.messages.last?.state, .stopped)
        await store.flush()
        let messages = try await store.database.messages(in: chat.id)
        let records = try XCTUnwrap(messages.last?.toolRecords)
        XCTAssertEqual(records.map(\.id), [read.recordID])
        XCTAssertEqual(records.first?.state, .completed)
        XCTAssertEqual(records.first?.summary, share.preview)
        XCTAssertEqual(records.first?.sharing, .withheld)
    }

    private func launchQuery(_ route: String, delegate: (any URLSessionTaskDelegate)? = nil) async throws
        -> (AIChatStore, AIChatSession) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ChatToolStreamProtocol.self]
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        addTeardownBlock { session.invalidateAndCancel() }
        let endpoint = TerminalAIConfiguration(service: .custom, baseURL: "https://tools.invalid/\(route)", model: "test-model")
        let stream = OpenAICompatibleProvider(configuration: endpoint, apiKey: "", session: session, requiresStreamEnd: true)
        let (store, chat) = try await launch(remote: true, provider: stream)
        chat.mode = .assistant
        return (store, chat)
    }

    private func checkQueryApproval(_ prompt: String, route: String, tool: AIChatTool) async throws {
        let (store, chat) = try await launchQuery(route)
        let task = try send(store, chat, prompt)
        let read = try await card(chat)
        XCTAssertEqual(read.action.tool, tool)
        XCTAssertFalse(read.action.tool.isOperation)
        XCTAssertNil(read.preview)
        XCTAssertTrue(read.canApprove)
        XCTAssertEqual(chat.messages.last?.toolRecords?.map(\.state), [.waiting])
        XCTAssertTrue(executor.actions.isEmpty)
        store.respond(to: read, in: chat, allow: false)
        await task.value
        XCTAssertEqual(chat.messages.last?.toolRecords?.map(\.state), [.denied])
        XCTAssertNil(chat.messages.last?.error)
        XCTAssertTrue(executor.actions.isEmpty)
    }

    func testInvalidFirstToolReplyFailsBeforeApproval() async throws {
        let (store, chat) = try await launch()
        chat.mode = .assistant
        for invalidStream in [true, false] {
            if invalidStream { provider.queue([], error: TerminalAIError.invalidResponse) }
            else { provider.queue([.text(" \n")]) }
            await (try send(store, chat)).value
            XCTAssertEqual(chat.messages.last?.state, .failed)
            XCTAssertEqual(chat.messages.last?.error, AIChatToolError.invalidReply.localizedDescription)
            XCTAssertNil(chat.approval)
            XCTAssertNil(chat.messages.last?.toolRecords)
            XCTAssertTrue(executor.actions.isEmpty)
        }
    }

    func testInvalidBatchReadOnlyDisabledAndLateStreamErrorsNeverReachExecution() async throws {
        let (store, chat) = try await launch()
        chat.mode = .readOnly
        chat.disabledTools = [.servers]
        for batch in [[call(.tasks), call(.connect, "two")], [call(.servers)], [call(.port, "two", "{\"port\":-2}")],
                      [call(.terminals), call(.tasks)], [call(.tasks), call(.tasks, "two")]] {
            provider.queue([.calls(batch)])
            await (try send(store, chat)).value
            XCTAssertNil(chat.approval)
            XCTAssertNil(chat.messages.last?.toolRecords)
            XCTAssertEqual(chat.messages.last?.state, .failed)
        }
        provider.queue([.calls([call(.terminals)])], error: URLError(.networkConnectionLost))
        await (try send(store, chat)).value
        XCTAssertEqual(chat.messages.last?.state, .failed)
        XCTAssertTrue(executor.actions.isEmpty)
        provider.queue([], error: TerminalAIHTTPError(status: 400, detail: "model does not support tools secret-string"))
        await (try send(store, chat)).value
        XCTAssertEqual(chat.messages.last?.error, AIChatToolError.unsupported.localizedDescription)
        chat.mode = .chat
        store.regenerate(chat)
        await chat.generation?.task?.value
        XCTAssertTrue(provider.requests.last?.plain == true)
        XCTAssertEqual(chat.messages.last?.state, .complete)
    }

    func testSequentialApprovalMatchedResultsAndNoToolRowsInFollowUpOrExport() async throws {
        let (store, chat) = try await launch()
        chat.mode = .readOnly
        let calls = [call(.tasks), call(.port, "two", "{\"port\":8080}")]
        provider.queue([.text("先统计。"), .calls(calls)])
        provider.queue([.text("结"), .text("果。")])
        let task = try send(store, chat, "统计")
        let first = try await card(chat)
        XCTAssertEqual(first.action.tool, .tasks)
        XCTAssertTrue(executor.actions.isEmpty)
        store.respond(to: first, in: chat, allow: true)
        store.respond(to: first, in: chat, allow: true)
        let second = try await card(chat)
        XCTAssertEqual(second.action.port, 8080)
        XCTAssertEqual(executor.actions.map(\.tool), [.tasks])
        store.respond(to: second, in: chat, allow: true)
        let share = try await card(chat)
        XCTAssertTrue(share.model.isLocal)
        XCTAssertEqual(share.preview, "仅限工具 1\n\n仅限工具 2")
        store.respond(to: share, in: chat, allow: true)
        await task.value
        XCTAssertEqual(chat.messages.last?.content, "先统计。\n\n结果。")
        XCTAssertEqual(chat.messages.last?.toolRecords?.map(\.state), [.completed, .completed])
        XCTAssertEqual(chat.info.messageCount, 2)
        let sent = try XCTUnwrap(provider.requests.last?.messages)
        XCTAssertEqual(sent.map(\.role), ["system", "user", "assistant", "tool", "tool"])
        XCTAssertEqual(sent.compactMap(\.toolCallID), ["one", "two"])
        XCTAssertEqual(sent[2].toolCalls, calls)
        XCTAssertEqual(sent[2].content, "先统计。")
        XCTAssertEqual(sent.filter { $0.content == "统计" }.count, 1)
        let markdown = try await store.transcript(chat)
        XCTAssertFalse(markdown.contains("仅限工具"))
        provider.queue([.text("完成")])
        await (try send(store, chat, "继续")).value
        XCTAssertEqual(provider.requests.last?.messages.dropFirst().map(\.content), ["统计", "先统计。\n\n结果。", "继续"])
        let stored = try await store.database.messages(in: chat.id)
        XCTAssertEqual(stored[1].toolRecords?.count, 2)
    }

    func testRemoteSharingPreviewsExactResultsIncludingResendsAndNeverSendsDeniedBatch() async throws {
        let (store, chat) = try await launch(remote: true)
        chat.mode = .readOnly
        provider.queue([.calls([call(.tasks)])])
        provider.queue([.calls([call(.servers, "second")])])
        let task = try send(store, chat)
        let first = try await card(chat)
        store.respond(to: first, in: chat, allow: true)
        let share = try await card(chat)
        XCTAssertEqual(share.model.address, "https://models.example/v1")
        XCTAssertEqual(provider.requests.count, 1)
        XCTAssertEqual(share.preview, "仅限工具 1")
        store.respond(to: share, in: chat, allow: true)
        let second = try await card(chat)
        XCTAssertEqual(provider.requests.count, 2)
        XCTAssertEqual(provider.requests[1].messages.last?.content, share.preview)
        store.respond(to: second, in: chat, allow: true)
        let resend = try await card(chat)
        XCTAssertEqual(resend.preview, "仅限工具 1\n\n仅限工具 2")
        store.respond(to: resend, in: chat, allow: false)
        await task.value
        XCTAssertEqual(provider.requests.count, 2)
        XCTAssertEqual(chat.messages.last?.toolRecords?.map(\.sharing), [.permitted, .withheld])
        XCTAssertEqual(chat.messages.last?.state, .stopped)
        chat.mode = .chat
        await (try send(store, chat, "新问题")).value
        XCTAssertEqual(provider.requests.last?.messages.dropFirst().map(\.content), ["新问题"])
        let export = try await store.transcript(chat)
        XCTAssertFalse(export.contains("仅限工具"))
    }

    func testDifferentChatCannotApproveAndRegeneratingNeverReusesConsent() async throws {
        let (store, chat) = try await launch()
        chat.mode = .assistant
        provider.queue([.calls([call(.openTerminal)])])
        provider.queue([.text("已打开。")])
        let task = try send(store, chat)
        let first = try await card(chat)
        store.newChat()
        let other = try XCTUnwrap(store.selected)
        XCTAssertEqual(other.mode, .chat)
        XCTAssertNil(other.approval)
        store.respond(to: first, in: chat, allow: true)
        store.respond(to: first, in: other, allow: true)
        XCTAssertTrue(chat.approval === first)
        XCTAssertTrue(executor.actions.isEmpty)
        store.select(chat)
        XCTAssertEqual(store.choose(try XCTUnwrap(chat.info.model), in: chat), .unavailable)
        store.respond(to: first, in: chat, allow: true)
        let preview = try await card(chat)
        store.respond(to: preview, in: chat, allow: true)
        await task.value
        XCTAssertEqual(executor.actions.count, 1)
        provider.queue([.calls([call(.openTerminal)])])
        store.regenerate(chat)
        let retry = try await card(chat)
        XCTAssertNotEqual(first.requestID, retry.requestID)
        store.respond(to: first, in: chat, allow: true)
        XCTAssertTrue(chat.approval === retry)
        store.respond(to: retry, in: chat, allow: false)
        await chat.generation?.task?.value
        XCTAssertEqual(executor.actions.count, 1)
        XCTAssertEqual(chat.messages.last?.toolRecords?.map(\.state), [.completed, .denied])
        XCTAssertEqual(chat.info.messageCount, 2)
        await store.prepareForTermination()
        let (newStore, restored) = try await launch()
        XCTAssertEqual(restored.mode, .chat)
        XCTAssertEqual(restored.messages.last?.toolRecords?.map(\.state), [.completed, .denied])
        XCTAssertNil(restored.approval)
        XCTAssertEqual(executor.actions.count, 1)
        store.respond(to: retry, in: chat, allow: true)
        XCTAssertEqual(newStore.sessions.filter(\.info.isGenerating).count, 0)
    }

    func testStopDeleteAndShutdownResolvePendingDecisionsWithoutReplay() async throws {
        let (store, chat) = try await launch()
        chat.mode = .readOnly
        for index in 0...2 {
            provider.queue([.calls([call(.terminals)])])
            let task = try send(store, chat)
            let pending = try await card(chat)
            switch index {
            case 0: store.stop(chat)
            case 1:
                await store.prepareForTermination()
                XCTAssertEqual(chat.messages.last?.state, .interrupted)
            default: store.delete(chat)
            }
            await task.value
            store.respond(to: pending, in: chat, allow: true)
            XCTAssertNil(chat.approval)
            XCTAssertTrue(executor.actions.isEmpty)
        }
        await store.flush()
        let deleted = try await store.database.messages(in: chat.id)
        XCTAssertTrue(deleted.isEmpty)
    }

    func testApprovalExpiryAndRunningToolTimeoutIgnoreLateCompletions() async throws {
        let (store, chat) = try await launch()
        chat.mode = .readOnly
        provider.queue([.calls([call(.environments)])])
        store.approvalTimeout = .milliseconds(25)
        await (try send(store, chat)).value
        XCTAssertNil(chat.approval)
        XCTAssertEqual(chat.messages.last?.error, AIChatToolError.timeout.localizedDescription)
        XCTAssertTrue(executor.actions.isEmpty)
        store.approvalTimeout = .seconds(3)
        store.toolTimeout = .milliseconds(25)
        executor.delay = .seconds(2)
        provider.queue([.calls([call(.environments)])])
        let task = try send(store, chat)
        let pending = try await card(chat)
        store.respond(to: pending, in: chat, allow: true)
        await task.value
        XCTAssertEqual(chat.messages.last?.state, .failed)
        XCTAssertEqual(chat.messages.last?.error, AIChatToolError.timeout.localizedDescription)
        XCTAssertEqual(chat.messages.last?.toolRecords?.first?.state, .interrupted)
        XCTAssertEqual(provider.requests.count, 2)
    }

    func testChangedProfileAndRevokedModeFailClosedBeforeExecution() async throws {
        let (store, chat) = try await launch()
        for changeMode in [true, false] {
            chat.mode = .assistant
            provider.queue([.calls([call(.openTerminal)])])
            let task = try send(store, chat)
            let pending = try await card(chat)
            if changeMode { chat.mode = .readOnly }
            else {
                try store.service?.settings.apply(.init(service: .ollama, baseURL: "https://changed.invalid/v1", model: "test"), apiKeyDraft: "")
            }
            store.respond(to: pending, in: chat, allow: true)
            await task.value
            XCTAssertEqual(chat.messages.last?.state, .failed)
            XCTAssertTrue(executor.actions.isEmpty)
        }
    }

    func testMissingFinalAnswerPreservesToolRecordWithoutReplayingTheAction() async throws {
        let (store, chat) = try await launch()
        chat.mode = .assistant
        for invalidStream in [true, false] {
            let count = executor.actions.count
            let requests = provider.requests.count
            provider.queue([.text("将打开终端。"), .calls([call(.openTerminal)])])
            if invalidStream { provider.queue([], error: TerminalAIError.invalidResponse) }
            else { provider.queue([.text(" \n")]) }
            let run = try send(store, chat)
            let operation = try await card(chat)
            store.respond(to: operation, in: chat, allow: true)
            let share = try await card(chat)
            store.respond(to: share, in: chat, allow: true)
            await run.value
            let message = try XCTUnwrap(chat.messages.last)
            XCTAssertEqual(message.state, .failed)
            XCTAssertEqual(message.error, AIChatToolError.incompleteReply.localizedDescription)
            XCTAssertEqual(message.toolRecords?.map(\.state), [.completed])
            XCTAssertEqual(message.toolRecords?.first?.summary, share.preview)
            XCTAssertEqual(executor.actions.count, count + 1)
            XCTAssertEqual(provider.requests.count, requests + 2)
            XCTAssertNil(chat.approval)
            await store.flush()
            let saved = try await store.database.messages(in: chat.id)
            XCTAssertEqual(saved.last?.toolRecords, message.toolRecords)
        }
    }

    func testMaximumRoundsRequireFinalTextAndRepeatedActionIsBlocked() async throws {
        let (store, chat) = try await launch()
        chat.mode = .readOnly
        for port in 1...5 {
            provider.queue([.calls([call(.port, "call\(port)", "{\"port\":\(port)}")])])
        }
        let task = try send(store, chat)
        for _ in 0..<8 {
            let approval = try await card(chat)
            store.respond(to: approval, in: chat, allow: true)
        }
        await task.value
        XCTAssertEqual(provider.requests.last?.toolCount, 0)
        XCTAssertEqual(chat.messages.last?.error, AIChatToolError.limit.localizedDescription)
        XCTAssertEqual(executor.actions.count, 4)
        provider.queue([.calls([call(.tasks)])])
        provider.queue([.calls([call(.tasks, "repeated")])])
        let duplicate = try send(store, chat)
        for _ in 0..<2 {
            let approval = try await card(chat)
            store.respond(to: approval, in: chat, allow: true)
        }
        await duplicate.value
        XCTAssertEqual(executor.actions.count, 5)
        XCTAssertEqual(chat.messages.last?.error, AIChatToolError.limit.localizedDescription)
    }

    func testTaskSelectionIsMandatoryLocalOnlyAndFollowUpUsesOnlyCompletedAnswers() async throws {
        let (store, chat) = try await launch()
        chat.mode = .assistant
        executor.options = [.task(try .init(id: UUID(), title: "private-name", detail: "private-path", configuration: [1]),
                                  tool: .restartTask, state: .running, pid: 12, startedAt: nil)]
        provider.queue([.calls([call(.tasks)])])
        provider.queue([.text("有运行中的任务。")])
        provider.queue([.calls([call(.restartTask)])])
        provider.queue([.text("已提交。")])
        provider.queue([.text("可前往运行中心核实。")])
        for (index, question) in ["查询任务状态", "帮我重启"].enumerated() {
            let task = try send(store, chat, question)
            let approval = try await card(chat)
            if index == 1 {
                XCTAssertFalse(approval.canApprove)
                store.respond(to: approval, in: chat, allow: true)
                XCTAssertTrue(chat.approval === approval)
                await store.loadTargets(for: approval, in: chat)
                approval.target = approval.choices?.first
                XCTAssertTrue(approval.canApprove)
            }
            store.respond(to: approval, in: chat, allow: true)
            let share = try await card(chat)
            XCTAssertFalse(share.preview?.contains("private") == true)
            store.respond(to: share, in: chat, allow: true)
            await task.value
        }
        XCTAssertEqual(chat.messages.last?.toolRecords?.last?.state, .submitted)
        await (try send(store, chat, "下一步？")).value
        let payload = try XCTUnwrap(provider.requests.last?.messages)
        XCTAssertEqual(payload.dropFirst().map(\.content), ["查询任务状态", "有运行中的任务。", "帮我重启", "已提交。", "下一步？"])
        XCTAssertEqual(executor.actions.map(\.tool), [.tasks, .restartTask])
        let persisted = try await store.database.messages(in: chat.id)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(persisted), as: UTF8.self).contains("private"))
    }

    func testRecoveryCancelsWaitAndMarksInFlightAndUnsharedResults() async throws {
        let (store, chat) = try await launch()
        await store.flush()
        var info = chat.info
        info.messageCount = 2
        info.isGenerating = true
        let records = [AIChatToolRecord(tool: .servers, state: .completed, summary: "仅限工具", sharing: .pending),
                       AIChatToolRecord(tool: .openTerminal, state: .running), AIChatToolRecord(tool: .tasks)]
        try await store.database.save(info, messages: [.init(sequence: 1, role: .user, content: "问题"),
            .init(sequence: 2, role: .assistant, content: "", state: .generating, toolRecords: records)])
        await store.database.close()
        let (_, restored) = try await launch()
        XCTAssertEqual(restored.messages.last?.toolRecords?.map(\.state), [.completed, .interrupted, .cancelled])
        XCTAssertEqual(restored.messages.last?.toolRecords?.first?.sharing, .withheld)
        XCTAssertNil(restored.approval)
        XCTAssertTrue(provider.requests.isEmpty)
    }
}

@MainActor private final class RecordingExecutor: AIChatToolExecuting {
    var options: [AIChatToolTarget] = []
    var actions: [AIChatToolAction] = []
    var delay: Duration?
    var summary: String?
    func targets(for tool: AIChatTool) throws -> [AIChatToolTarget] { options }
    func execute(_ action: AIChatToolAction, target: AIChatToolTarget?) async throws -> AIChatToolOutput {
        actions.append(action)
        if let delay { try await Task.sleep(for: delay) }
        return .init(summary ?? "仅限工具 \(actions.count)", submitted: action.tool == .restartTask)
    }
}

private struct NoToolKeys: TerminalAIKeyStore {
    func apiKey(account: String) throws -> String { "" }
    func saveAPIKey(_ key: String, account: String) throws { XCTFail() }
    func deleteAPIKey(account: String) throws { XCTFail() }
}

private nonisolated final class ToolRequestCounter: NSObject, URLSessionTaskDelegate {
    private let created = Mutex(0)
    var count: Int { created.withLock { $0 } }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        created.withLock { $0 += 1 }
    }
}

private nonisolated final class ToolScript: AIChatToolProvider {
    struct Request: Sendable {
        let messages: [TerminalAIProviderMessage]
        let toolCount: Int
        let plain: Bool
    }
    private let recorded = Mutex<[Request]>([])
    private let frames = Mutex<[([AIChatToolEvent], (any Error)?)]>([])
    var requests: [Request] { recorded.withLock { $0 } }

    func queue(_ batch: [AIChatToolEvent], error: (any Error)? = nil) {
        frames.withLock { $0.append((batch, error)) }
    }

    func stream(messages: [TerminalAIProviderMessage]) -> AsyncThrowingStream<String, Error> {
        recorded.withLock { $0.append(Request(messages: messages, toolCount: 0, plain: true)) }
        return AsyncThrowingStream { continuation in
            continuation.yield("普通回答")
            continuation.finish()
        }
    }

    func streamTools(messages: [TerminalAIProviderMessage], tools: [AIChatToolSchema]) -> AsyncThrowingStream<AIChatToolEvent, Error> {
        recorded.withLock { $0.append(Request(messages: messages, toolCount: tools.count, plain: false)) }
        return AsyncThrowingStream { continuation in
            guard let (batch, error) = frames.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) else {
                continuation.finish(throwing: TerminalAIError.invalidResponse)
                return
            }
            for event in batch { continuation.yield(event) }
            continuation.finish(throwing: error)
        }
    }
}

extension AIChatToolRunTests {
    func testZIPPreviewAndCleanRequireSeparateSelectionsAndKeepFinderURLInMemoryOnly() async throws {
        let (store, chat) = try await launch()
        let runner = RunnerPersistence(fileURL: directory.appending(path: "runner.json"))
        let servers = ServerPersistence(fileURL: directory.appending(path: "servers.json"), legacyPersistence: runner)
        let preferences = TerminalPreferences(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        store.toolExecutor = AIChatToolExecutor(
            runner: RunnerStore(persistence: runner), servers: ServerManager(persistence: servers),
            terminal: TerminalTestSupport.makeManager(preferences: preferences, testCase: self),
            python: PythonEnvironmentStore(fileURL: directory.appending(path: "python.json")))

        let folder = directory.appending(path: "private-zip-folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appending(path: "private-archive.zip")
        let entry = "private-entry.txt"
        let payload = "private-file-content"
        try Data(payload.utf8).write(to: folder.appending(path: entry))
        try Data().write(to: folder.appending(path: ".DS_Store"))
        let (status, detail) = try SystemToolCommand.run("/usr/bin/tar", [
            "--no-mac-metadata", "--format", "zip", "-cf", source.path, "-C", folder.path, entry, ".DS_Store"
        ])
        XCTAssertEqual(status, 0, detail)
        let original = try Data(contentsOf: source)

        chat.mode = .assistant
        provider.queue([.calls([call(.zipPreview, "preview")])])
        provider.queue([.calls([call(.zipClean, "clean")])])
        provider.queue([.text("已另存副本。")])
        let task = try send(store, chat, "先预览 ZIP，再清理并保留原件。")
        let preview = "ZIP 共 2 项，可清理的 macOS 元数据有 1 项。"
        let cleaned = "已另存 ZIP 副本，移除 1 项元数据，保留原件。"
        for (index, tool) in [AIChatTool.zipPreview, .zipClean].enumerated() {
            let approval = try await card(chat)
            XCTAssertEqual(approval.action.tool, tool)
            XCTAssertNil(approval.target)
            XCTAssertFalse(approval.canApprove)
            await store.selectZIP(source, for: approval, in: chat)
            XCTAssertEqual(approval.target?.detail, source.path)
            XCTAssertTrue(approval.canApprove)
            XCTAssertTrue(chat.files.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appending(path: "private-archive-cleaned.zip").path))
            store.respond(to: approval, in: chat, allow: true)
            let share = try await card(chat)
            XCTAssertEqual(share.recordID, approval.recordID)
            XCTAssertEqual(share.preview, index == 0 ? preview : preview + "\n\n" + cleaned)
            XCTAssertEqual(provider.requests.count, index + 1)
            store.respond(to: share, in: chat, allow: true)
        }
        await task.value
        XCTAssertEqual(chat.messages.last?.state, .complete)
        let records = try XCTUnwrap(chat.messages.last?.toolRecords)
        XCTAssertEqual(records.map(\.state), [.completed, .completed])
        XCTAssertEqual(records.map(\.sharing), [.permitted, .permitted])
        XCTAssertEqual(chat.files.count, 1)
        let copy = try XCTUnwrap(chat.files[try XCTUnwrap(records.last).id])
        XCTAssertNotEqual(copy, source)
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertEqual(try AIChatZIP(url: copy).preview().matched, 0)
        let (readStatus, content) = try SystemToolCommand.run("/usr/bin/unzip", ["-p", copy.path, entry])
        XCTAssertEqual(readStatus, 0)
        XCTAssertEqual(content, payload)

        let messages = provider.requests.map(\.messages)
        XCTAssertEqual(messages.map { $0.filter { $0.role == "tool" }.map(\.content) }, [[], [preview], [preview, cleaned]])
        XCTAssertEqual(messages.last?.compactMap(\.toolCallID), ["preview", "clean"])
        await store.flush()
        let requests = try JSONEncoder().encode(messages)
        let databases = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("chat.sqlite") }
        XCTAssertFalse(databases.isEmpty)
        for data in [requests] + (try databases.map { try Data(contentsOf: $0) }) {
            for value in [directory.lastPathComponent, folder.lastPathComponent, source.lastPathComponent, copy.lastPathComponent, entry, payload] {
                XCTAssertNil(data.range(of: Data(value.utf8)))
            }
        }
        await store.prepareForTermination()
        let (_, restored) = try await launch()
        XCTAssertEqual(restored.messages.last?.toolRecords, records)
        XCTAssertTrue(restored.files.isEmpty)
        XCTAssertNil(restored.approval)
        XCTAssertEqual(provider.requests.count, 3)
    }
}
