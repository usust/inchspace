import Foundation
import XCTest
@testable import inchspace

nonisolated final class AIChatToolProviderTests: XCTestCase {
    private let tools = [
        AIChatToolSchema(name: "local_port_status", description: "查询端口", takesPort: true),
        AIChatToolSchema(name: "runner_status", description: "统计任务", takesPort: false)
    ]
    private let taskCall = AIChatToolCall(id: "call_b", name: "runner_status", arguments: "{}")
    private let finish = #"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#

    func testRequestIncludesSchemasAndMatchedResultsOnlyWhenRequested() throws {
        let configuration = TerminalAIConfiguration(service: .custom, baseURL: "https://example.invalid/v1", model: "sample")
        let provider = OpenAICompatibleProvider(configuration: configuration, apiKey: "test-only")
        let messages: [TerminalAIProviderMessage] = [
            .init(role: "user", content: "统计任务"),
            .init(role: "assistant", content: "", toolCalls: [taskCall]),
            .init(role: "tool", content: "共 3 个任务，1 个运行中", toolCallID: taskCall.id)
        ]
        let request = try provider.chatRequest(messages: messages, tools: tools)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["tool_choice"] as? String, "auto")
        let schema = try XCTUnwrap(body["tools"] as? NSArray)
        XCTAssertEqual(schema, try JSONSerialization.jsonObject(with: JSONEncoder().encode(tools)) as? NSArray)
        let sent = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(sent.compactMap { $0["role"] as? String }, ["user", "assistant", "tool"])
        let call = try XCTUnwrap((sent[1]["tool_calls"] as? [[String: Any]])?.first)
        XCTAssertEqual(call["type"] as? String, "function")
        XCTAssertEqual(call["id"] as? String, taskCall.id)
        XCTAssertEqual(call["function"] as? [String: String], ["name": taskCall.name, "arguments": taskCall.arguments])
        XCTAssertEqual(sent[2]["tool_call_id"] as? String, taskCall.id)
        XCTAssertEqual(sent[2]["content"] as? String, messages[2].content)

        let plain = try provider.chatRequest(messages: [messages[0]])
        let textBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(plain.httpBody)) as? [String: Any])
        XCTAssertEqual(Set(textBody.keys), ["messages", "stream", "model"])
        XCTAssertEqual(textBody["messages"] as? [[String: String]], [["role": "user", "content": "统计任务"]])
    }

    func testNoArgumentVariantsAreNormalizedOnlyForAdvertisedParameterlessFunctions() throws {
        func frame(_ name: String, _ field: String) -> String {
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_b","type":"function","function":{"name":"\#(name)"\#(field)}}]}}]}"#
        }
        for field in ["", #","arguments":null"#, #","arguments":"""#, #","arguments":" \n""#, #","arguments":{}"#] {
            XCTAssertEqual(try decode([frame("runner_status", field), finish]), [taskCall])
        }
        for name in ["local_port_status", "sleep_settings", "unknown"] {
            XCTAssertThrowsError(try decode([frame(name, ""), finish]))
        }
        for field in [#","arguments":{"path":"private"}"#, #","arguments":[]"#, #","arguments":"{""#, #","arguments":"\u00a0""#] {
            XCTAssertThrowsError(try decode([frame("runner_status", field), finish]))
        }
        let compact = AIChatToolSchema(name: "runner_status", description: "统计任务", takesPort: false, compact: true)
        var response = AIChatToolResponse()
        _ = try response.receive(frame("runner_status", ""))
        _ = try response.receive(finish)
        XCTAssertEqual(try response.completedCalls(done: true, previousIDs: [], tools: [compact]), [taskCall])
        XCTAssertThrowsError(try decode([frame("runner_status", "")]))
    }

    func testUnindexedFragmentsCanOnlyDescribeOneCall() throws {
        let start = #"{"choices":[{"delta":{"tool_calls":[{"id":"call_b","function":{"name":"runner_status","arguments":"{"}}]},"finish_reason":""}]}"#
        let end = #"{"choices":[{"delta":{"tool_calls":[{"function":{"arguments":"}"}}]}}]}"#
        XCTAssertEqual(try decode([start, end, finish]), [taskCall])
        let placeholders = #"{"choices":[{"delta":{"tool_calls":[{"id":"","function":{"name":"","arguments":"}"}}]}}]}"#
        XCTAssertEqual(try decode([start, placeholders, finish]), [taskCall])
        XCTAssertThrowsError(try decode([start, end]))
        let newID = #"{"choices":[{"delta":{"tool_calls":[{"id":"other_call","function":{"arguments":"}"}}]}}]}"#
        XCTAssertThrowsError(try decode([start, newID, finish]))
        let indexed = #"{"choices":[{"delta":{"tool_calls":[{"index":1,"id":"c","type":"function","function":{"name":"sleep_settings","arguments":"{}"}}]}}]}"#
        XCTAssertThrowsError(try decode([start, end, indexed, finish]))
        XCTAssertThrowsError(try decode([indexed, start, end, finish]))
    }

    func testEmptyTypeIsOnlyAnArgumentContinuation() throws {
        let start = #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_b","type":"function","function":{"name":"runner_status","arguments":""}}]}}]}"#
        let args = #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"","type":"","function":{"name":"","arguments":"{}"}}]}}]}"#
        XCTAssertEqual(try decode([start, args, finish]), [taskCall])
        XCTAssertThrowsError(try decode([start, args]))
        XCTAssertThrowsError(try decode([start.replacingOccurrences(of: #""type":"function""#, with: #""type":"""#), args, finish]))
        for change in [(#""type":"""#, #""type":"custom""#), (#""id":"""#, #""id":"b""#),
                       (#""name":"""#, #""name":"other""#), (#""index":0"#, #""index":1"#)] {
            XCTAssertThrowsError(try decode([start, args.replacingOccurrences(of: change.0, with: change.1), finish]))
        }
    }

    func testFinalToolMessageCanConfirmButNeverChangeTheStreamedCall() throws {
        let call = #"{"index":0,"id":"call_b","type":"function","function":{"name":"runner_status","arguments":"{}"}}"#
        let delta = #"{"choices":[{"delta":{"tool_calls":[\#(call)]}}]}"#
        let summary = #"{"choices":[{"message":{"role":"assistant","tool_calls":[\#(call)]},"finish_reason":"tool_calls"}]}"#
        XCTAssertEqual(try decode([delta, summary]), [taskCall])
        XCTAssertEqual(try decode([delta, finish, summary]), [taskCall])
        XCTAssertThrowsError(try decode([summary]))
        XCTAssertThrowsError(try decode([delta, summary, summary]))
        for change in [("call_b", "other"), ("runner_status", "sleep_settings"), ("{}", #"{\"port\":80}"#),
                       (#""index":0"#, #""index":1"#), ("assistant", "user"), (call, call + "," + call),
                       (#""role":"assistant""#, #""role":"assistant","refusal":"拒绝""#)] {
            XCTAssertThrowsError(try decode([delta, summary.replacingOccurrences(of: change.0, with: change.1)]))
            XCTAssertThrowsError(try decode([delta, finish, summary.replacingOccurrences(of: change.0, with: change.1)]))
        }
    }

    func testCompleteMessageRequiresExplicitEnvelopeAndCannotExtendAStream() throws {
        let call = #"{"id":"call_b","type":"function","function":{"name":"runner_status","arguments":"{}"}}"#
        let envelope = #"{"object":"chat.completion","choices":[{"message":{"role":"assistant","tool_calls":[\#(call)]},"finish_reason":"tool_calls"}]}"#
        XCTAssertEqual(try decode([envelope]), [taskCall])
        XCTAssertThrowsError(try decode([envelope, envelope]))
        XCTAssertThrowsError(try decode([envelope], previous: [taskCall.id]))
        XCTAssertThrowsError(try decode([#"{"choices":[{"delta":{"content":"仅文本"}}]}"#, envelope]))
        for change in [("chat.completion", "chat.completion.chunk"), ("assistant", "user"),
                       (#""type":"function""#, #""type":"custom""#), (#""finish_reason":"tool_calls""#, #""finish_reason":"length""#),
                       (call, call + "," + call), (#""role":"assistant""#, #""role":"assistant","refusal":"拒绝""#)] {
            XCTAssertThrowsError(try decode([envelope.replacingOccurrences(of: change.0, with: change.1)]))
        }
    }

    func testMalformedBatchesAreRejectedAtomically() {
        let first = #"{"index":0,"id":"a","type":"function","function":{"name":"runner_status","arguments":"{}"}}"#
        let duplicateID = first.replacingOccurrences(of: "\"index\":0", with: "\"index\":1")
        let second = #"{"index":1,"id":"b","type":"function","function":{"name":"sleep_settings","arguments":"{}"}}"#
        func frame(_ calls: String) -> String { #"{"choices":[{"delta":{"tool_calls":[\#(calls)]}}]}"# }
        let incomplete = first.replacingOccurrences(of: "{}", with: "{")
        let valid = frame(first)
        let invalid = [
            [frame(first + "," + duplicateID)], [frame(first + "," + first)], [frame(duplicateID)],
            [frame(first.replacingOccurrences(of: "\"index\":0", with: "\"index\":4"))],
            [frame(first.replacingOccurrences(of: "\"index\":0", with: "\"index\":false"))],
            [frame(first.replacingOccurrences(of: "\"index\":0,", with: "") + "," + second)],
            [frame(first.replacingOccurrences(of: "\"id\":\"a\",", with: ""))],
            [frame(first.replacingOccurrences(of: "\"a\"", with: "\" \""))],
            [frame(first.replacingOccurrences(of: "\"function\"", with: "\"custom\""))],
            [frame(first.replacingOccurrences(of: "runner_status", with: ""))],
            [frame(first.replacingOccurrences(of: "{}", with: "[]"))], [frame(incomplete)],
            [valid, #"{"choices":[{"delta":{}},{"delta":{}}]}"#],
            [valid, #"{"choices":[{"index":1,"delta":{}}]}"#],
            [valid, #"{"choices":[{"delta":{"role":"user"}}]}"#],
            [valid, #"{"choices":[{"delta":{"refusal":"拒绝"}}]}"#],
            [valid, #"{"choices":[{"delta":{"tool_calls":false}}]}"#],
            [valid, #"{"choices":[{"delta":{"function_call":{}}}]}"#],
            [valid, #"{"choices":[{"finish_reason":"content_filter"}]}"#],
            [valid, #"{"choices":[{"finish_reason":"length"}]}"#],
            [valid, "malformed"], [valid, finish, valid], []
        ]
        for chunks in invalid {
            XCTAssertThrowsError(try decode(chunks + [finish]), chunks.description)
        }
        XCTAssertThrowsError(try decode([valid, finish], previous: ["a"]))
        XCTAssertThrowsError(try decode([valid]))
        XCTAssertThrowsError(try decode([valid], done: false))
    }

    func testFourCallAndUTF8ArgumentBoundaries() throws {
        func frame(_ index: Int, padding: String) -> String {
            #"{"choices":[{"delta":{"tool_calls":[{"index":\#(index),"id":"c\#(index)","type":"function","function":{"name":"sample","arguments":"{\"k\":\"\#(padding)\"}"}}]}}]}"#
        }
        let padding = String(repeating: "测", count: 1362) + "ab"
        let frames = (0..<4).map { frame($0, padding: padding) }
        let calls = try decode(frames + [finish])
        XCTAssertEqual(calls.map(\.id), ["c0", "c1", "c2", "c3"])
        XCTAssertEqual(calls.first?.arguments.utf8.count, 4096)
        XCTAssertThrowsError(try decode([frame(0, padding: padding + "c"), finish]))
        XCTAssertThrowsError(try decode(frames + [frame(4, padding: ""), finish]))
    }

    private func decode(_ chunks: [String], done: Bool = true, previous: Set<String> = []) throws -> [AIChatToolCall] {
        var response = AIChatToolResponse()
        for chunk in chunks { _ = try response.receive(chunk) }
        return try response.completedCalls(done: done, previousIDs: previous, tools: tools)
    }
}

@MainActor
extension AIChatToolProviderTests {
    func testInterleavedCallsYieldOneOrderedBatchOnlyAfterSuccessfulEnd() async throws {
        var provider = provider("parallel")
        var models: [String] = []
        provider.onResponseModel = { models.append($0) }
        var batches = [[AIChatToolCall]]()
        var text = ""
        for try await event in provider.streamTools(messages: [], tools: tools) {
            switch event {
            case .text(let fragment):
                XCTAssertTrue(batches.isEmpty)
                text += fragment
            case .calls(let calls): batches.append(calls)
            }
        }
        XCTAssertEqual(models, ["resolved-model"])
        XCTAssertEqual(text, "先查询")
        XCTAssertEqual(batches, [[.init(id: "call_a", name: "local_port_status", arguments: #"{"port":3000}"#), taskCall]])
    }

    func testOllamaStopWithPureToolRequestAndTextOnlyResponse() async throws {
        for route in ["ollama", "text"] {
            var batches = [[AIChatToolCall]]()
            var text = ""
            for try await event in provider(route).streamTools(messages: [], tools: tools) {
                switch event {
                case .text(let fragment): text += fragment
                case .calls(let calls): batches.append(calls)
                }
            }
            XCTAssertEqual(batches, route == "ollama" ? [[taskCall]] : [])
            XCTAssertEqual(text, route == "text" ? #"```json {"tool_calls":[]} ```"# : "")
        }
    }

    func testGatewayMetadataAndNonStreamingCompletionsEmitOnlyOneResult() async throws {
        for route in ["metadata", "document", "finalText"] {
            var calls: [[AIChatToolCall]] = []
            var reply = ""
            for try await event in provider(route).streamTools(messages: [], tools: tools) {
                switch event {
                case .calls(let batch): calls.append(batch)
                case .text(let fragment): reply += fragment
                }
            }
            XCTAssertEqual(calls, route == "finalText" ? [] : [[taskCall]], route)
            XCTAssertEqual(reply, route == "finalText" ? "共 5 个任务" : "", route)
        }
    }

    func testNoCallsEscapeTruncationErrorsOrDisabledTools() async {
        for route in ["truncated", "doneOnly", "lateError", "lateData", "http", "disabled", "eventError", "empty", "multipleDocuments", "rawDelta"] {
            let schemas = route == "disabled" ? [] : tools
            do {
                for try await event in provider(route).streamTools(messages: [], tools: schemas) {
                    if case .calls = event { XCTFail("未完成的请求不应调用工具，\(route)") }
                }
                XCTFail("应报告流式工具响应错误，\(route)")
            } catch {
                switch route {
                case "truncated", "doneOnly": XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
                case "http":
                    XCTAssertEqual((error as? TerminalAIHTTPError)?.status, 400)
                    XCTAssertEqual((error as? TerminalAIHTTPError)?.detail, "tools unsupported")
                case "lateError": XCTAssertEqual(error.localizedDescription, "stream failed")
                default: XCTAssertTrue(error is TerminalAIError)
                }
            }
        }
    }

    func testCancellationWhileWaitingForEndDoesNotReleasePendingCalls() async throws {
        let provider = provider("pending")
        var text = ""
        let consumer = Task {
            for try await event in provider.streamTools(messages: [], tools: tools) {
                switch event {
                case .text(let fragment): text += fragment
                case .calls: XCTFail("取消请求后不应收到调用")
                }
            }
        }
        defer { consumer.cancel() }
        let deadline = ContinuousClock.now + .seconds(3)
        while text.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(text, "等待")
        let active = await provider.session.allTasks
        XCTAssertEqual(active.count, 1)
        consumer.cancel()
        _ = await consumer.result
        while !(await provider.session.allTasks).isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let remaining = await provider.session.allTasks
        XCTAssertTrue(remaining.isEmpty)
    }

    private func provider(_ route: String) -> OpenAICompatibleProvider {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ChatToolStreamProtocol.self]
        let session = URLSession(configuration: configuration)
        addTeardownBlock { session.invalidateAndCancel() }
        let endpoint = TerminalAIConfiguration(service: .custom, baseURL: "https://tools.invalid/\(route)", model: "sample")
        return OpenAICompatibleProvider(configuration: endpoint, apiKey: "test-only", session: session, requiresStreamEnd: true)
    }
}

nonisolated final class ChatToolStreamProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let route = url.pathComponents.dropFirst().first else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let document = ["document", "multipleDocuments", "rawDelta"].contains(route)
        let response = HTTPURLResponse(url: url, statusCode: route == "http" ? 400 : 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": document ? "application/json" : "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let call = #"{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_b","type":"function","function":{"name":"runner_status","arguments":"{}"}}]}}]}"#
        let finish = #"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#
        var frames = [call, finish, "[DONE]"]
        switch route {
        // Krill sends empty identity/type placeholders with the arguments, then a complete message.
        case "krill": frames = [
            #"{"object":"chat.completion.chunk","choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}]}"#,
            #"{"object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"","tool_calls":[{"index":0,"id":"call_b","type":"function","function":{"name":"runner_status","arguments":""}}]},"finish_reason":null}]}"#,
            #"{"object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"","tool_calls":[{"index":0,"id":"","type":"","function":{"name":"","arguments":"{}"}}]},"finish_reason":null}]}"#,
            #"{"object":"chat.completion","choices":[{"index":0,"message":{"role":"assistant","content":"","tool_calls":[{"index":0,"id":"call_b","type":"function","function":{"name":"runner_status","arguments":"{}"}}]},"finish_reason":"tool_calls"}],"usage":{"total_tokens":75}}"#,
            "[DONE]"
        ]
        case "sleepQuery": frames = [
            #"{"choices":[{"delta":{"tool_calls":[{"id":"call_sleep","type":"function","function":{"name":"sleep_settings","arguments":""}}]}}]}"#,
            finish, "[DONE]"
        ]
        case "taskQuery": frames = [
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_b","function":{"name":"runner_status","arguments":{}}}]},"finish_reason":""}]}"#,
            finish, "[DONE]"
        ]
        case "parallel": frames = [
            #"{"model":"resolved-model","choices":[{"index":0,"delta":{"role":"assistant","content":"先查询"}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":1,"id":"call_b","type":"function","function":{"name":"runner_status","arguments":"{"}},{"index":0,"id":"call_","type":"function","function":{"name":"local_","arguments":"{\"port\":"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"port_status","arguments":"3000}"}},{"index":1,"function":{"arguments":"}"}}]}}]}"#,
            finish, #"{"model":"resolved-model","choices":[],"usage":{"total_tokens":32}}"#, "[DONE]"
        ]
        case "ollama": frames = [call, #"{"choices":[{"finish_reason":"stop"}]}"#]
        case "empty": frames = [#"{"choices":[{"delta":{},"finish_reason":"stop"}]}"#, "[DONE]"]
        case "finalText": frames = [#"{"choices":[{"message":{"role":"assistant","content":"共 5 个任务"},"finish_reason":"stop"}]}"#, "[DONE]"]
        case "text": frames = [#"{"choices":[{"delta":{"content":"```json {\"tool_calls\":[]} ```"}}]}"#, "[DONE]"]
        case "truncated": frames = [call]
        case "pending": frames = [#"{"choices":[{"delta":{"content":"等待"}}]}"#, call, finish]
        case "doneOnly": frames = [call, "[DONE]"]
        case "lateError": frames = [call, finish, #"{"error":{"message":"stream failed"}}"#, "[DONE]"]
        case "lateData": frames = [call, finish, call, "[DONE]"]
        default: break
        }
        var body = route == "http" ? #"{"error":{"message":"tools unsupported"}}"# : ": keepalive\n\n" + frames.map { "data: \($0)\n\n" }.joined()
        if route == "metadata" { body = "event: message\nid: 42\nretry: 5000\ndata: \n\n" + body }
        if route == "eventError" { body = "event: error\n" + body }
        if document {
            body = "{\n" + #""object":"chat.completion","choices":[{"message":{"role":"assistant","tool_calls":[{"id":"call_b","type":"function","function":{"name":"runner_status","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}"#
            if route == "multipleDocuments" { body += "\n" + body }
            if route == "rawDelta" { body = call }
        }
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        if route != "pending" { client?.urlProtocolDidFinishLoading(self) }
    }
}
