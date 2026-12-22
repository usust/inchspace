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

    func testToolRegistryAndStrictArgumentsRejectCoercionAndExtraProperties() throws {
        let tools = AIChatTool.allCases
        let queries: Set<AIChatTool> = [.tasks, .port, .environments, .terminals, .servers, .zipPreview,
            .syncStatus, .syncDetail, .archiveStatus, .archivePreview, .hostsSummary, .environmentSummary, .pathSummary,
            .sleepSettings, .portSummary, .pythonValidate, .taskDetail, .serviceSummary, .serverDetail, .remoteSummary,
            .xenSummary, .hotspotStatus, .translationStatus, .launchpadSummary, .codexSummary, .appLanguages, .inspectionSummary]
        XCTAssertEqual(Set(tools.filter { !$0.isOperation }), queries)
        XCTAssertEqual(tools.count, 48)
        // 本地项目、工具箱、桌宠和进制计算器不向对话模型提供信息或控制入口。
        let destinations = Set(ToolSection.allCases.flatMap(\.destinations) + [.workspace])
        XCTAssertEqual(Set(tools.map(\.destination)), destinations.subtracting([.desktopPet, .radixCalculator, .projects, .toolbox]))
        XCTAssertTrue(tools.allSatisfy { !$0.example.isEmpty && !$0.detail.isEmpty })
        let schema = try JSONEncoder().encode(tools.map(\.schema))
        let definitions = try XCTUnwrap(JSONSerialization.jsonObject(with: schema) as? [[String: Any]])
        for (item, tool) in zip(definitions, tools) {
            let function = try XCTUnwrap(item["function"] as? [String: Any])
            XCTAssertEqual(function["name"] as? String, tool.rawValue)
            let parameters = try XCTUnwrap(function["parameters"] as? [String: Any])
            XCTAssertEqual(parameters["additionalProperties"] as? Bool, false)
            XCTAssertEqual(parameters["required"] as? [String], tool == .port ? ["port"] : [])
            let properties = try XCTUnwrap(parameters["properties"] as? [String: Any])
            let keys = tool == .port ? ["port"] : tool == .openBitwarden ? ["query"] : []
            XCTAssertEqual(properties.keys.sorted(), keys, tool.rawValue)
            XCTAssertEqual(tool.schema.acceptsEmptyArguments(named: tool.rawValue), tool != .port)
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

    func testAssistantOffersAllToolsByDefaultAndSwitchesToPlainChatAndBack() async throws {
        let (store, chat) = try await launch()
        XCTAssertTrue(chat.assistantEnabled)
        XCTAssertEqual(chat.availableTools, AIChatTool.allCases)
        provider.queue([.text("你好！")])
        await (try send(store, chat, "你好")).value
        XCTAssertEqual(provider.requests.first?.toolCount, AIChatTool.allCases.count)
        XCTAssertEqual(chat.messages.last?.content, "你好！")
        XCTAssertNil(chat.messages.last?.toolRecords)

        chat.assistantEnabled = false
        XCTAssertTrue(chat.availableTools.isEmpty)
        await (try send(store, chat, "继续")).value
        XCTAssertEqual(provider.requests.last?.plain, true)
        XCTAssertEqual(provider.requests.last?.toolCount, 0)
        XCTAssertNil(chat.messages.last?.answeredWithoutTools)
        XCTAssertEqual(provider.requests.last?.messages.first?.content, AIChatContextBuilder.system)

        chat.assistantEnabled = true
        provider.queue([.text("```json\n{\"tool_calls\":[{\"name\":\"open_terminal\"}]}\n```")])
        await (try send(store, chat)).value
        XCTAssertEqual(provider.requests.last?.toolCount, AIChatTool.allCases.count)
        XCTAssertFalse(provider.requests.last?.messages.first?.content.contains("无法直接操作") == true)
        XCTAssertNil(chat.approval)
        XCTAssertEqual(chat.messages.last?.state, .complete)
        XCTAssertEqual(chat.messages.last?.answeredWithoutTools, true)
        XCTAssertTrue(executor.actions.isEmpty)
    }

    func testAssistantSelectionIsPerChatAndResetsForReusedBlankChat() async throws {
        let (store, chat) = try await launch()
        chat.assistantEnabled = false
        store.newChat()
        XCTAssertTrue(store.selected === chat)
        XCTAssertTrue(chat.assistantEnabled)

        store.updateDraft("保留这条草稿", in: chat)
        chat.inputError = AIChatToolError.unavailable.localizedDescription
        chat.assistantEnabled = false
        XCTAssertNil(chat.inputError)
        store.newChat()
        let other = try XCTUnwrap(store.selected)
        XCTAssertFalse(other === chat)
        XCTAssertTrue(other.assistantEnabled)
        store.select(chat)
        XCTAssertFalse(chat.assistantEnabled)
        XCTAssertEqual(chat.info.draft, "保留这条草稿")
        XCTAssertTrue(provider.requests.isEmpty)
    }

    func testInsufficientToolBudgetKeepsDraftUntilUserSwitchesToPlainChat() async throws {
        let (store, chat) = try await launch()
        var model = try XCTUnwrap(chat.info.model)
        model.contextWindow = 1024
        XCTAssertEqual(store.choose(model, in: chat), .applied)
        let prompt = "请解释这段代码。"
        store.updateDraft(prompt, in: chat)
        store.send(chat)
        XCTAssertEqual(chat.inputError, AIChatToolError.insufficientContext.localizedDescription)
        XCTAssertTrue(chat.assistantEnabled)
        XCTAssertEqual(chat.info.draft, prompt)
        XCTAssertTrue(provider.requests.isEmpty)

        chat.assistantEnabled = false
        store.send(chat)
        await chat.generation?.task?.value
        XCTAssertEqual(provider.requests.count, 1)
        XCTAssertEqual(provider.requests.first?.plain, true)
        XCTAssertEqual(provider.requests.first?.messages.last?.content, prompt)
        XCTAssertEqual(chat.messages.last?.state, .complete)
    }

    func testSmallContextKeepsEveryPermittedFunctionAndBothParameterSchemas() throws {
        let enabled = AIChatTool.allCases
        var context = try AIChatContextBuilder(question: "检查文件同步和自动归档状态", window: 4096, tools: enabled)
        let encoded = try JSONEncoder().encode(context.schemas)
        let entries = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [[String: Any]])
        let functions = entries.compactMap { $0["function"] as? [String: Any] }
        XCTAssertEqual(functions.compactMap { $0["name"] as? String }, enabled.map(\.rawValue))
        let parameterized = functions.filter { $0["parameters"] != nil }
        XCTAssertEqual(parameterized.compactMap { $0["name"] as? String }, [AIChatTool.port.rawValue, AIChatTool.openBitwarden.rawValue])
        for function in parameterized {
            let parameters = try XCTUnwrap(function["parameters"] as? [String: Any])
            let properties = try XCTUnwrap(parameters["properties"] as? [String: [String: Any]])
            XCTAssertEqual(parameters["additionalProperties"] as? Bool, false)
            if function["name"] as? String == AIChatTool.port.rawValue {
                XCTAssertEqual(parameters["required"] as? [String], ["port"])
                XCTAssertEqual(properties["port"]?["minimum"] as? Int, 1)
                XCTAssertEqual(properties["port"]?["maximum"] as? Int, 65535)
            } else {
                XCTAssertEqual(parameters["required"] as? [String], [])
                XCTAssertEqual(properties["query"]?["type"] as? String, "string")
                XCTAssertEqual(properties["query"]?["minLength"] as? Int, 1)
                XCTAssertEqual(properties["query"]?["maxLength"] as? Int, 128)
            }
        }
        try context.reserve(512)
        XCTAssertThrowsError(try AIChatToolAction(call: call(.archiveOrganize, "one", #"{"folder":"/test"}"#), allowed: enabled))
        XCTAssertThrowsError(try AIChatToolAction(call: call(.connect), allowed: [.servers]))
    }

    func testArchiveAndSyncNeedAcknowledgementPerTargetThenSeparateSharing() async throws {
        let (store, chat) = try await launch()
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

    func testAssistantRequiresSeparateConsentForQueriesAndOperationsInOneBatch() async throws {
        let (store, chat) = try await launch()
        provider.queue([.calls([call(.terminals), call(.openTerminal, "second")])])
        let task = try send(store, chat, "统计终端会话，再打开一个本地终端。")
        let query = try await card(chat)
        XCTAssertEqual(query.action.tool, .terminals)
        XCTAssertTrue(executor.actions.isEmpty)
        store.respond(to: query, in: chat, allow: true)
        let operation = try await card(chat)
        XCTAssertEqual(operation.action.tool, .openTerminal)
        store.respond(to: operation, in: chat, allow: false)
        await task.value
        XCTAssertEqual(executor.actions.map(\.tool), [.terminals])
        XCTAssertEqual(chat.messages.last?.toolRecords?.map(\.state), [.completed, .denied])
        XCTAssertEqual(chat.messages.last?.toolRecords?.first?.sharing, .withheld)
        XCTAssertEqual(provider.requests.count, 1)
    }

    func testFollowUpNeedsFreshReadAndTextOnlyRetryCannotClaimPriorExecution() async throws {
        let (store, chat) = try await launch()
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
        for enabled in [true, false] {
            chat.assistantEnabled = enabled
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
        return try await launch(remote: true, provider: stream)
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

    func testInvalidBatchesAndLateStreamErrorsNeverReachExecution() async throws {
        let (store, chat) = try await launch()
        let unknown = AIChatToolCall(id: "unknown", name: "unknown_function", arguments: "{}")
        for batch in [[call(.tasks), unknown], [call(.tasks), call(.connect, "two", #"{"id":1}"#)], [call(.port, "two", "{\"port\":-2}")],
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
        chat.assistantEnabled = false
        store.regenerate(chat)
        await chat.generation?.task?.value
        XCTAssertTrue(provider.requests.last?.plain == true)
        XCTAssertEqual(chat.messages.last?.state, .complete)
    }

    func testSequentialApprovalMatchedResultsAndNoToolRowsInFollowUpOrExport() async throws {
        let (store, chat) = try await launch()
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
        chat.assistantEnabled = false
        await (try send(store, chat, "新问题")).value
        XCTAssertEqual(provider.requests.last?.messages.dropFirst().map(\.content), ["新问题"])
        let export = try await store.transcript(chat)
        XCTAssertFalse(export.contains("仅限工具"))
    }

    func testDifferentChatCannotApproveAndRegeneratingNeverReusesConsent() async throws {
        let (store, chat) = try await launch()
        provider.queue([.calls([call(.openTerminal)])])
        provider.queue([.text("已打开。")])
        let task = try send(store, chat)
        let first = try await card(chat)
        store.newChat()
        let other = try XCTUnwrap(store.selected)
        XCTAssertTrue(other.assistantEnabled)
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
        chat.assistantEnabled = false
        await store.prepareForTermination()
        let (newStore, restored) = try await launch()
        XCTAssertTrue(restored.assistantEnabled)
        XCTAssertEqual(restored.messages.last?.toolRecords?.map(\.state), [.completed, .denied])
        XCTAssertNil(restored.approval)
        XCTAssertEqual(executor.actions.count, 1)
        store.respond(to: retry, in: chat, allow: true)
        XCTAssertEqual(newStore.sessions.filter(\.info.isGenerating).count, 0)
    }

    func testStopDeleteAndShutdownResolvePendingDecisionsWithoutReplay() async throws {
        let (store, chat) = try await launch()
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

    func testChangedProfileAndDisabledAssistantFailClosedBeforeExecution() async throws {
        let (store, chat) = try await launch()
        for disableAssistant in [true, false] {
            chat.assistantEnabled = true
            provider.queue([.calls([call(.openTerminal)])])
            let task = try send(store, chat)
            let pending = try await card(chat)
            if disableAssistant { chat.assistantEnabled = false }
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
    private func appExecutor() throws -> AIChatToolExecutor {
        let runner = RunnerPersistence(fileURL: directory.appending(path: "runner.json"))
        let servers = ServerPersistence(fileURL: directory.appending(path: "servers.json"), legacyPersistence: runner)
        let preferences = TerminalPreferences(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        return AIChatToolExecutor(
            runner: RunnerStore(persistence: runner), servers: ServerManager(persistence: servers),
            terminal: TerminalTestSupport.makeManager(preferences: preferences, testCase: self),
            python: PythonEnvironmentStore(fileURL: directory.appending(path: "python.json")))
    }

    func testBitwardenArgumentsAllowOnlyAnOptionalBoundedKeyword() throws {
        func action(_ json: String) throws -> AIChatToolAction {
            try AIChatToolAction(call: call(.openBitwarden, "lookup", json), allowed: [.openBitwarden])
        }
        XCTAssertNil(try action("{}").bitwardenQuery)
        XCTAssertEqual(try action(#"{"query":"Git\u0048ub"}"#).bitwardenQuery, "GitHub")
        let limit = String(repeating: "站", count: 128)
        for keyword in ["GitHub", "example.com", "应用 1", "GitHub-Work", limit] {
            let json = String(decoding: try JSONEncoder().encode(["query": keyword]), as: UTF8.self)
            XCTAssertEqual(try action(json).bitwardenQuery, keyword)
        }
        for json in [#"{"query":""}"#, #"{"query":" "}"#, #"{"query":null}"#, #"{"query":12}"#,
                     #"{"query":["GitHub"]}"#, #"{"query":"GitHub","query":"other"}"#,
                     #"{"query":"GitHub","copy":true}"#, #"{"query":"GitHub","reveal":true}"#,
                     #"{"itemId":"id"}"#, #"{"password":"example"}"#, #"{"query":"name@example.com"}"#,
                     #"{"query":"https://example.com"}"#, #"{"query":"a\nb"}"#, #"{"query":"\#(limit)站"}"#] {
            XCTAssertThrowsError(try action(json), json)
        }
        XCTAssertThrowsError(try AIChatToolAction(call: call(.tasks, "other", #"{"query":"GitHub"}"#), allowed: [.tasks]))
    }

    func testDirectBitwardenLookupRequiresAnExplicitSingleSiteQuestion() {
        for (question, expected) in [
            ("github的密码是什么", "github"), ("GitHub 的密码是什么？", "GitHub"),
            ("github的密码是什么\n", "github"), ("   \tGitHub 的密码是什么？\r\n", "GitHub"),
            ("GitHub 密码", "GitHub"), ("查一下 GitHub 的账号密码", "GitHub"),
            ("能帮我在 Bitwarden 里查一下 GitHub 的密码吗？", "GitHub"), ("我想看看 QQ邮箱 的密码", "QQ邮箱"),
            ("Apple ID 的密码是什么？", "Apple ID"), ("What’s my Apple ID password?", "Apple ID"),
            ("请帮我查一下 gitlab.example.test 的密码", "gitlab.example.test"),
            ("帮我查看知乎的登录密码", "知乎"), ("请问我的淘宝密码是多少？", "淘宝"),
            ("What's my GitHub password?", "GitHub"), ("Show my password for example.test", "example.test")
        ] {
            XCTAssertEqual(BitwardenChatLookup.directSite(in: question), expected, question)
        }
        for question in ["我的密码是什么？", "查一下密码", "我的登录密码", "What's my password?", "reset password",
                         "什么是密码", "随机密码", "重设密码", "删除密码", "set password", "random password", "what is a password?",
                         "不要查github的密码", "别查知乎的密码", "如何修改GitHub的密码", "重置淘宝的密码", "生成新密码",
                         "如何找回密码", "解释 GitHub 的密码是什么", "翻译：github的密码是什么", "‘github的密码是什么’",
                         "github和gitlab的密码", "知乎和淘宝的密码", "github的密码是什么\n还有呢", "`github`的密码",
                         "github\n的密码是什么", "GitHub", "password for", String(repeating: " ", count: 500) + "密码",
                         String(repeating: "a", count: 129) + "的密码"] {
            XCTAssertNil(BitwardenChatLookup.directSite(in: question), question)
        }
    }

    func testUncertainLookupRequiresChoiceInsteadOfAutomaticallySending() {
        for question in ["我的密码是什么", "帮我查查 github 和 gitlab 的密码", "github的密码是什么\n还有呢", "show my passwords",
                         "GitHub 的密码是什么？怎么修改它？", "帮我查 GitHub 密码并解释如何重置", "如何查看我的密码",
                         "Show my passwords and explain how to reset them"] {
            XCTAssertTrue(BitwardenChatLookup.needsChoice(question, assistantEnabled: true), question)
        }
        for question in ["如何修改密码", "怎么重置登录密码", "How do I reset my password?", "正常问答", "GitHub 的密码是什么？\n"] {
            XCTAssertFalse(BitwardenChatLookup.needsChoice(question, assistantEnabled: true), question)
        }
        XCTAssertTrue(BitwardenChatLookup.needsChoice("GitHub 的密码是什么？\n", assistantEnabled: false))
    }

    func testChoosingLocalLookupNeverEnablesToolsOrUsesAnUnconfirmedDraft() async throws {
        let (store, chat) = try await launch(remote: true)
        chat.assistantEnabled = false
        let question = "GitHub的密码是多少？\n"
        store.updateDraft(question, in: chat)
        store.lookupLocally(chat, question: "旧请求", unlockID: nil)
        XCTAssertNil(chat.bitwardenLookup)
        store.lookupLocally(chat, question: question, unlockID: nil)
        XCTAssertEqual(chat.bitwardenLookup?.query, "GitHub")
        XCTAssertEqual(chat.bitwardenLookup?.requiresAssistant, false)
        XCTAssertFalse(chat.assistantEnabled)
        XCTAssertTrue(chat.availableTools.isEmpty)
        XCTAssertTrue(chat.messages.last?.isLocalBitwardenReply == true)
        let ambiguous = "帮我查一下两个站点的密码，并解释怎么修改"
        store.updateDraft(ambiguous, in: chat)
        store.lookupLocally(chat, question: ambiguous, unlockID: nil)
        XCTAssertNotNil(chat.bitwardenLookup)
        XCTAssertNil(chat.bitwardenLookup?.query)
        XCTAssertEqual(chat.info.draft, ambiguous)
        XCTAssertEqual(chat.info.messageCount, 2)
        XCTAssertTrue(provider.requests.isEmpty)
        XCTAssertTrue(executor.actions.isEmpty)
    }

    func testDirectBitwardenQuestionIsLocalAcrossReloadRetryAndFollowUp() async throws {
        let (store, chat) = try await launch(remote: true)
        let prompt = "github的密码是什么"
        let unlockID = UUID()
        let model = chat.info.model
        store.updateDraft(prompt, in: chat)
        store.send(chat, bitwardenUnlockID: unlockID)
        let lookup = try XCTUnwrap(chat.bitwardenLookup)
        XCTAssertEqual(lookup.query, "github")
        XCTAssertEqual(lookup.unlockID, unlockID)
        XCTAssertEqual(chat.messages.last?.toolRecords?.map(\.id), [try XCTUnwrap(lookup.recordID)])
        XCTAssertTrue(chat.messages.last?.isLocalBitwardenReply == true)
        XCTAssertTrue(chat.info.draft.isEmpty)
        XCTAssertEqual(chat.info.model, model)
        XCTAssertEqual(chat.info.messageCount, 2)
        XCTAssertEqual(chat.info.title, prompt)
        XCTAssertEqual(chat.info.preview, prompt)
        XCTAssertFalse(chat.info.isGenerating)
        XCTAssertNil(chat.inputError)
        XCTAssertNil(chat.generation)
        XCTAssertNil(chat.approval)
        XCTAssertTrue(executor.actions.isEmpty)
        XCTAssertTrue(provider.requests.isEmpty)

        await store.prepareForTermination()
        let (reopened, restored) = try await launch(remote: true)
        XCTAssertNil(restored.bitwardenLookup)
        XCTAssertEqual(restored.bitwardenSite(forReply: 2), "github")
        XCTAssertTrue(restored.messages.last?.isLocalBitwardenReply == true)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(restored.messages), as: UTF8.self).contains(unlockID.uuidString))
        reopened.regenerate(restored)
        XCTAssertNil(restored.generation)
        XCTAssertNil(restored.bitwardenLookup)
        XCTAssertTrue(provider.requests.isEmpty)

        provider.queue([.text("普通回答")])
        await (try send(reopened, restored, "普通问题")).value
        XCTAssertEqual(restored.messages.last?.state, .complete)
        XCTAssertEqual(provider.requests.count, 1)
        XCTAssertEqual(provider.requests.first?.messages.map(\.role), ["system", "user"])
        XCTAssertEqual(provider.requests.first?.messages.last?.content, "普通问题")
    }

    func testUnlockedBitwardenStillHonorsAssistantToggleAndModelConfirmation() async throws {
        let (store, chat) = try await launch(remote: true)
        let unlockID = UUID()
        chat.assistantEnabled = false
        store.updateDraft("GitHub 的密码是什么？", in: chat)
        store.send(chat, bitwardenUnlockID: unlockID)
        let plain = try XCTUnwrap(chat.generation?.task)
        await plain.value
        XCTAssertEqual(provider.requests.first?.plain, true)
        XCTAssertEqual(chat.messages.last?.content, "普通回答")
        XCTAssertNil(chat.bitwardenLookup)

        chat.assistantEnabled = true
        provider.queue([.calls([call(.openBitwarden, "lookup", #"{"query":"GitHub"}"#)])])
        store.updateDraft("介绍一下 GitHub", in: chat)
        store.send(chat, bitwardenUnlockID: unlockID)
        let task = try XCTUnwrap(chat.generation?.task)
        let permission = try await card(chat)
        XCTAssertEqual(permission.action.bitwardenQuery, "GitHub")
        XCTAssertNil(chat.bitwardenLookup)
        store.respond(to: permission, in: chat, allow: false)
        await task.value
        XCTAssertNil(chat.bitwardenLookup)
        XCTAssertEqual(provider.requests.count, 2)
        XCTAssertTrue(executor.actions.isEmpty)
    }

    func testBitwardenApprovalCompletesInlineWithoutSharingOrAnotherModelRequest() async throws {
        let (store, chat) = try await launch(remote: true)
        let prompt = "GitHub 的密码是什么？"
        provider.queue([.calls([call(.openBitwarden, "lookup", #"{"query":"GitHub"}"#)])])
        let run = try send(store, chat, prompt)
        let permission = try await card(chat)
        XCTAssertEqual(provider.requests.first?.messages.last?.content, prompt)
        XCTAssertEqual(provider.requests.first?.toolCount, AIChatTool.allCases.count)
        XCTAssertEqual(permission.action.tool, .openBitwarden)
        XCTAssertEqual(permission.action.bitwardenQuery, "GitHub")
        XCTAssertTrue(permission.canApprove)
        XCTAssertNil(permission.target)
        XCTAssertNil(permission.preview)
        XCTAssertNil(chat.bitwardenLookup)
        XCTAssertEqual(chat.messages.last?.toolRecords?.map(\.state), [.waiting])
        store.respond(to: permission, in: chat, allow: true)
        await run.value
        XCTAssertNil(chat.approval)
        XCTAssertTrue(executor.actions.isEmpty)
        XCTAssertEqual(provider.requests.count, 1)
        let lookup = try XCTUnwrap(chat.bitwardenLookup)
        XCTAssertEqual(lookup.query, "GitHub")
        XCTAssertEqual(lookup.recordID, permission.recordID)
        let reply = try XCTUnwrap(chat.messages.last)
        XCTAssertEqual(reply.state, .complete)
        XCTAssertEqual(reply.content, "")
        XCTAssertNil(reply.answeredWithoutTools)
        let records = try XCTUnwrap(reply.toolRecords)
        XCTAssertEqual(records.map(\.id), [permission.recordID])
        XCTAssertEqual(records.first?.tool, .openBitwarden)
        XCTAssertEqual(records.first?.state, .completed)
        XCTAssertNil(records.first?.summary)
        XCTAssertNil(records.first?.sharing)

        // Only the original user question and a status record survive the live card.
        await store.flush()
        let messages = try await store.database.messages(in: chat.id)
        XCTAssertEqual(messages.map(\.content), [prompt, ""])
        XCTAssertEqual(messages.last?.toolRecords, records)
        let storedReply = try JSONEncoder().encode(messages.last)
        XCTAssertNil(storedReply.range(of: Data("GitHub".utf8)))
        let markdown = try await store.transcript(chat)
        XCTAssertTrue(markdown.contains(prompt))
        XCTAssertFalse(markdown.contains(AIChatTool.openBitwarden.rawValue))
        await store.prepareForTermination()
        let (_, restored) = try await launch(remote: true)
        XCTAssertEqual(restored.messages.last?.toolRecords, records)
        XCTAssertNil(restored.bitwardenLookup)
        XCTAssertNil(restored.approval)
        XCTAssertEqual(provider.requests.count, 1)
    }

    func testBitwardenResolvesTheSiteFromTheCurrentQuestionAndClearsOnNavigation() async throws {
        let (store, chat) = try await launch(remote: true)
        let cases: [(String, String, String)] = [
            ("github的密码是什么", #"{"query":"github.com"}"#, "github"),
            ("github的密码是什么", #"{"query":"Git Hub"}"#, "github"),
            ("github的密码是什么", #"{"query":"GitHub"}"#, "github"),
            ("github的密码是什么", #"{"query":"git"}"#, "github"),
            ("github的密码是什么", "{}", "github"),
            ("请帮我查一下 gitlab.example.test 的密码", #"{"query":"model-only-site"}"#, "gitlab.example.test"),
            ("GitHub 的密码是什么？", "{}", "github"),
            ("帮我查看知乎的登录密码", "{}", "知乎"),
            ("What's my password for example.test?", "{}", "example.test"),
            ("What's my GitHub password?", "{}", "github"),
            ("请查一下 GitHub 的密码", #"{"query":"github"}"#, "github"),
            ("我忘了 Apple ID 的密码，能帮我查查吗？", #"{"query":"Apple ID"}"#, "apple id")
        ]
        for (question, arguments, expected) in cases {
            provider.queue([.calls([call(.openBitwarden, "lookup", arguments)])])
            let run = try send(store, chat, question)
            XCTAssertNil(chat.bitwardenLookup)
            let permission = try await card(chat)
            XCTAssertEqual(permission.action.bitwardenQuery?.lowercased(), expected)
            store.respond(to: permission, in: chat, allow: true)
            await run.value
            let lookup = try XCTUnwrap(chat.bitwardenLookup)
            XCTAssertEqual(lookup.query, permission.action.bitwardenQuery)
            XCTAssertEqual(lookup.recordID, permission.recordID)
        }
        XCTAssertEqual(provider.requests.count, cases.count)
        for request in provider.requests {
            XCTAssertEqual(request.messages.map(\.role), ["system", "user"])
            XCTAssertTrue(request.messages.compactMap(\.toolCalls).isEmpty)
        }
        let markdown = try await store.transcript(chat)
        XCTAssertFalse(markdown.contains("model-only-site"))
        let messages = try await store.database.messages(in: chat.id)
        XCTAssertNil(try JSONEncoder().encode(messages).range(of: Data("model-only-site".utf8)))
        store.newChat()
        XCTAssertFalse(store.selected === chat)
        XCTAssertNil(chat.bitwardenLookup)
        XCTAssertNil(store.selected?.bitwardenLookup)
        XCTAssertTrue(executor.actions.isEmpty)
    }

    func testBitwardenAsksForAnUnspecifiedSiteWithoutOpeningAnEmptyLookup() async throws {
        let (store, chat) = try await launch(remote: true)
        let examples = [("我的密码是什么？", "{}"), ("查一下密码", #"{"query":"model-only-site"}"#), ("What's my password?", "{}")]
        for (question, arguments) in examples {
            provider.queue([.calls([call(.openBitwarden, "lookup", arguments)])])
            await (try send(store, chat, question)).value
            XCTAssertEqual(chat.messages.last?.state, .complete)
            XCTAssertTrue(chat.messages.last?.content.contains("网站或应用") == true)
            XCTAssertNil(chat.approval)
            XCTAssertNil(chat.bitwardenLookup)
            XCTAssertNil(chat.messages.last?.toolRecords)
        }
        XCTAssertEqual(provider.requests.count, examples.count)
        XCTAssertTrue(executor.actions.isEmpty)
        let markdown = try await store.transcript(chat)
        XCTAssertFalse(markdown.contains("model-only-site"))
    }

    func testBitwardenDenialAndRegenerationRequireFreshConsent() async throws {
        let (store, chat) = try await launch()
        provider.queue([.calls([call(.openBitwarden)])])
        let denied = try send(store, chat, "GitHub 的密码是什么？")
        let first = try await card(chat)
        store.respond(to: first, in: chat, allow: false)
        await denied.value
        XCTAssertEqual(chat.messages.last?.state, .stopped)
        XCTAssertEqual(chat.messages.last?.toolRecords?.map(\.state), [.denied])
        XCTAssertNil(chat.bitwardenLookup)
        XCTAssertEqual(provider.requests.count, 1)

        provider.queue([.calls([call(.openBitwarden)])])
        store.regenerate(chat)
        let retry = try await card(chat)
        XCTAssertNotEqual(first.recordID, retry.recordID)
        store.respond(to: first, in: chat, allow: true)
        XCTAssertTrue(chat.approval === retry)
        XCTAssertNil(chat.bitwardenLookup)
        store.respond(to: retry, in: chat, allow: true)
        await chat.generation?.task?.value
        XCTAssertEqual(chat.bitwardenLookup?.recordID, retry.recordID)
        XCTAssertEqual(chat.messages.last?.toolRecords?.map(\.state), [.denied, .completed])
        XCTAssertEqual(provider.requests.count, 2)
        XCTAssertTrue(executor.actions.isEmpty)
    }

    func testBitwardenRejectsMixedBatchesAndInvalidArgumentsBeforeApproval() async throws {
        let (store, chat) = try await launch()
        let lookup = call(.openBitwarden, "lookup", #"{"query":"GitHub"}"#)
        let invalid = call(.openBitwarden, "invalid", #"{"query":"GitHub","copy":true}"#)
        for batch in [[call(.tasks), lookup], [lookup, call(.openTerminal)], [invalid]] {
            provider.queue([.calls(batch)])
            await (try send(store, chat, "GitHub 的密码是什么？")).value
            XCTAssertEqual(chat.messages.last?.state, .failed)
            XCTAssertEqual(chat.messages.last?.error, AIChatToolError.invalidCall.localizedDescription)
            XCTAssertNil(chat.messages.last?.toolRecords)
            XCTAssertNil(chat.approval)
            XCTAssertNil(chat.bitwardenLookup)
            XCTAssertTrue(executor.actions.isEmpty)
        }
    }

    func testZIPPreviewAndCleanRequireSeparateSelectionsAndKeepFinderURLInMemoryOnly() async throws {
        let (store, chat) = try await launch()
        store.toolExecutor = try appExecutor()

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
