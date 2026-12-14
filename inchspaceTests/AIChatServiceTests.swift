import Foundation
import XCTest
@testable import inchspace

nonisolated final class AIChatServiceTests: XCTestCase {
    private let messages = [
        TerminalAIProviderMessage(role: "system", content: "请用中文回答"),
        TerminalAIProviderMessage(role: "user", content: "第一问"),
        TerminalAIProviderMessage(role: "assistant", content: "第一答"),
        TerminalAIProviderMessage(role: "user", content: "追问")
    ]
}

@MainActor
extension AIChatServiceTests {
    func testStreamingRequestPreservesMessageOrderAndAcceptsEitherEndMarker() async throws {
        for route in ["done", "finish"] {
            var provider = provider(route)
            var resolvedModels: [String] = []
            provider.onResponseModel = { resolvedModels.append($0) }
            let request = try provider.chatRequest(messages: messages)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            XCTAssertEqual(body["model"] as? String, "chat-model")
            XCTAssertEqual(body["stream"] as? Bool, true)
            XCTAssertEqual(body["messages"] as? [[String: String]], messages.map { ["role": $0.role, "content": $0.content] })
            var tokens: [String] = []
            for try await token in provider.stream(messages: messages) { tokens.append(token) }
            XCTAssertEqual(tokens, ["你", "好"])
            XCTAssertEqual(resolvedModels, ["chat-model-v2"])
        }
    }

    func testTruncatedAndErrorEventsThrowAfterDeliveringPartialText() async throws {
        for route in ["truncated", "eventError", "empty", "rateLimit"] {
            var tokens: [String] = []
            do {
                for try await token in provider(route).stream(messages: messages) { tokens.append(token) }
                XCTFail("应报告流式响应异常：\(route)")
            } catch {
                switch route {
                case "truncated": XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
                case "eventError": XCTAssertEqual(error.localizedDescription, "provider rejected input")
                case "empty": XCTAssertEqual(error.localizedDescription, TerminalAIError.invalidResponse.localizedDescription)
                default:
                    let http = try XCTUnwrap(error as? TerminalAIHTTPError)
                    XCTAssertEqual(http.status, 429)
                    XCTAssertEqual(http.detail, "limit exceeded")
                }
            }
            XCTAssertEqual(tokens, route == "empty" || route == "rateLimit" ? [] : ["你", "好"])
        }
    }

    func testCancellingConsumerStopsPendingURLSessionTask() async throws {
        let provider = provider("pending")
        var received: [String] = []
        let consumer = Task {
            for try await token in provider.stream(messages: messages) { received.append(token) }
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while received.count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(received, ["你", "好"])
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

    func testErrorMessagesMapStatusAndDoNotEchoProviderDetails() throws {
        let model = try XCTUnwrap(AIChatModel(profile: .preset(.ollama), model: "local"))
        let detail = "Bearer test-only-token / 私人提问内容"
        for (status, hint) in [(401, "认证"), (403, "认证"), (404, "找不到模型"), (413, "上下文"),
                               (429, "额度"), (307, "重定向"), (503, "HTTP 503")] {
            let message = AIChatService.errorMessage(TerminalAIHTTPError(status: status, detail: detail), for: model)
            XCTAssertTrue(message.contains(hint), message)
            XCTAssertFalse(message.contains("test-only-token"))
            XCTAssertFalse(message.contains("私人提问内容"))
        }
        let event = AIChatService.errorMessage(TerminalAIError.provider(detail), for: model)
        XCTAssertFalse(event.contains("test-only-token"))
        XCTAssertFalse(event.contains("私人提问内容"))
        XCTAssertTrue(AIChatService.errorMessage(URLError(.cannotConnectToHost), for: model).contains("本机 Ollama"))
    }

    private func provider(_ route: String) -> OpenAICompatibleProvider {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ChatStreamProtocol.self]
        let session = URLSession(configuration: configuration)
        addTeardownBlock { session.invalidateAndCancel() }
        let endpoint = TerminalAIConfiguration(service: .custom, baseURL: "https://chat.invalid/\(route)", model: "chat-model")
        return OpenAICompatibleProvider(configuration: endpoint, apiKey: "test-only", session: session, requiresStreamEnd: true)
    }
}

/// Registered only on these ephemeral sessions. The path chooses a response without global mutable fixtures.
private nonisolated final class ChatStreamProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let route = url.pathComponents.dropFirst().first,
              url.path == "/\(route)/chat/completions", request.httpMethod == "POST",
              request.value(forHTTPHeaderField: "Accept") == "text/event-stream",
              request.value(forHTTPHeaderField: "Content-Type") == "application/json",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer test-only" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let status = route == "rateLimit" ? 429 : 200
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": status == 200 ? "text/event-stream" : "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        var body = """
            : keepalive

            data: {"model":"chat-model-v2","choices":[{"delta":{"role":"assistant"}}]}

            data: {"model":"chat-model-v2","choices":[{"delta":{"content":"你"},"finish_reason":null}]}

            data: {"choices":[{"delta":{"content":"好"}}]}


            """
        switch route {
        case "done": body += "data: [DONE]\n\n"
        case "finish": body += "data: {\"choices\":[{\"finish_reason\":\"stop\"}]}\n\n"
        case "eventError": body += "data: {\"error\":{\"message\":\"provider rejected input\"}}\n\n"
        case "empty": body = "data: [DONE]\n\n"
        case "rateLimit": body = #"{"error":{"message":"limit exceeded"}}"#
        default: break
        }
        let bytes = Data(body.utf8)
        // Deliberately split a UTF-8 scalar across network callbacks.
        let split = bytes.firstIndex(where: { $0 >= 128 }).map { $0 + 1 } ?? bytes.count / 2
        client?.urlProtocol(self, didLoad: bytes.prefix(split))
        client?.urlProtocol(self, didLoad: bytes.dropFirst(split))
        if route != "pending" { client?.urlProtocolDidFinishLoading(self) }
    }
}
