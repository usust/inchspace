import XCTest
@testable import inchspace

@MainActor
final class AIChatModelFieldsTests: XCTestCase {
    private final class Keys: TerminalAIKeyStore {
        var failRead = false
        func apiKey(account: String) throws -> String {
            if failRead { throw AIChatError.keychain }
            return ""
        }
        func saveAPIKey(_ key: String, account: String) throws { XCTFail("不应写入密钥") }
        func deleteAPIKey(account: String) throws { XCTFail("不应删除密钥") }
    }

    private let keys = Keys()
    private func launch() throws -> (TerminalAISettings, UserDefaults) {
        let suite = "AIChatModelFields.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let settings = TerminalAISettings(defaults: defaults, keyStore: keys)
        try settings.apply(.init(service: .ollama, baseURL: TerminalAIService.ollama.defaultBaseURL, model: "local-a"), apiKeyDraft: "")
        return (settings, defaults)
    }

    func testProviderSelectionEditingAndNewProfileUseTheSamePersistentStore() async throws {
        let (settings, defaults) = try launch()
        let fields = AIChatModelFields.make(settings: settings)
        func field(_ key: String) throws -> AIConfigField { try XCTUnwrap(fields.first { $0.key == key }) }
        let service = AIChatService(settings: settings)
        let local = try XCTUnwrap(service.activeModel)
        let model = try field("ai.defaultModel")
        let target = try XCTUnwrap(model.targets?().first)
        XCTAssertEqual(try model.read(target.id), .string("local-a"))
        try await model.write(.string("local-b"), target.id)
        XCTAssertEqual(try model.read(target.id), .string("local-b"))
        XCTAssertNotEqual(try model.targets?().first?.version, target.version)
        XCTAssertTrue(service.isAvailable(local))
        let add = try field("ai.addProvider")
        let value = AIConfigValue.string("备用服务|custom|https://ai.example.invalid/v1|remote")
        try add.validate(value)
        try AIChatModelFields.validateSource(value, for: add.key, question: "新增服务 https://ai.example.invalid/v1，使用 remote")
        try await add.write(value, nil)
        XCTAssertEqual(try add.read(nil), value)
        let added = try XCTUnwrap(service.activeModel)
        let name = try field("ai.providerName")
        let selected = try XCTUnwrap(name.targets?().first { $0.name == "备用服务" })
        try await name.write(.string("备用"), selected.id)
        XCTAssertEqual(try name.read(selected.id), .string("备用"))
        let endpoint = try field("ai.providerConfiguration")
        let changed = AIConfigValue.string("https://proxy.example.invalid/v1|remote-b")
        try await endpoint.write(changed, selected.id)
        XCTAssertFalse(service.isAvailable(added))
        XCTAssertEqual(try endpoint.read(selected.id), changed)
        XCTAssertEqual(endpoint.display(changed), "仅本机可见")
        let activate = try field("ai.providerActive")
        XCTAssertThrowsError(try activate.validate(.bool(false)))
        try await activate.write(.bool(true), target.id)
        XCTAssertEqual(try activate.read(target.id), .bool(true))
        XCTAssertEqual(try activate.read(selected.id), .bool(false))
        let restored = TerminalAISettings(defaults: defaults, keyStore: keys)
        XCTAssertEqual(restored.model, "local-b")
        XCTAssertEqual(restored.providerProfiles.first { $0.name == "备用" }?.configuration.model, "remote-b")
        XCTAssertEqual(restored.providerProfiles.first { $0.name == "备用" }?.configuration.baseURL, "https://proxy.example.invalid/v1")
    }

    func testProviderChangesNeverAcceptKeysOrMoveDataToAnInferredEndpoint() async throws {
        let (settings, _) = try launch()
        let fields = AIChatModelFields.make(settings: settings)
        XCTAssertTrue(fields.allSatisfy { $0.risk != nil || $0.key == "ai.sidebarWidth" })
        XCTAssertTrue(fields.filter { $0.kind != .bool && $0.key != "ai.sidebarWidth" }.allSatisfy(\.privateValue))
        let address = try XCTUnwrap(fields.first { $0.key == "ai.providerURL" })
        for url in ["https://user@example.invalid", "https://example.invalid/v1?key=secret",
                    "https://example.invalid/chat/completions", "file:///tmp", "http://remote.invalid/v1",
                    "https://example.invalid/v1#credentials"] {
            XCTAssertThrowsError(try address.validate(.string(url)), url)
        }
        let url = AIConfigValue.string("https://example.invalid/v1")
        for text in ["换成之前的服务", "https://example.invalid/v1/other", "xhttps://example.invalid/v1", "https://example.invalid/v10"] {
            XCTAssertThrowsError(try AIChatModelFields.validateSource(url, for: address.key, question: text))
        }
        try AIChatModelFields.validateSource(url, for: address.key, question: "换成「https://EXAMPLE.invalid/v1/」")
        try AIChatModelFields.validateSource(url, for: address.key, question: "把地址改成https://example.invalid/v1。")
        let add = try XCTUnwrap(fields.first { $0.key == "ai.addProvider" })
        for text in ["备用|custom|https://a.invalid|model|secret", "备用|unknown|https://a.invalid|model",
                     "备用|custom|https://a.invalid|", "备用|custom|https://a.invalid|Bearer testkey"] {
            XCTAssertThrowsError(try add.validate(.string(text)))
        }
        let preset = AIConfigValue.string("我的本机|ollama|http://localhost:11434/v1|local")
        try AIChatModelFields.validateSource(preset, for: add.key, question: "新增我的本机 Ollama，模型 local")
        let previous = settings.providerProfiles
        keys.failRead = true
        do {
            try await add.write(preset, nil)
            XCTFail("钥匙串失败不能保存新配置")
        } catch { XCTAssertEqual(error as? AIChatToolError, .executionFailed) }
        XCTAssertEqual(previous, settings.providerProfiles)
    }

    func testTerminalControlsRespectContextAndRedaction() async throws {
        let (settings, defaults) = try launch()
        let fields = AIChatModelFields.make(settings: settings)
        let context = try XCTUnwrap(fields.first { $0.key == "ai.terminalContext" })
        let output = try XCTUnwrap(fields.first { $0.key == "ai.recentOutput" })
        let width = try XCTUnwrap(fields.first { $0.key == "ai.sidebarWidth" })
        XCTAssertFalse(settings.terminalContextEnabled)
        XCTAssertFalse(settings.recentOutputEnabled)
        XCTAssertEqual(context.reset, .bool(false))
        XCTAssertEqual(output.reset, .bool(false))
        try await output.write(.bool(false), nil)
        try await context.write(.bool(false), nil)
        do {
            try await output.write(.bool(true), nil)
            XCTFail("上下文关闭时不应开启最近输出")
        } catch { XCTAssertEqual(error as? AIChatToolError, .unavailable) }
        settings.secretRedactionEnabled = false
        do {
            try await context.write(.bool(true), nil)
            XCTFail("遮盖关闭时不应扩大上下文访问")
        } catch { XCTAssertEqual(error as? AIChatToolError, .unavailable) }
        XCTAssertThrowsError(try width.validate(.int(900)))
        try await width.write(.int(420), nil)
        let restored = TerminalAISettings(defaults: defaults, keyStore: keys)
        XCTAssertFalse(restored.terminalContextEnabled)
        XCTAssertFalse(restored.recentOutputEnabled)
        XCTAssertEqual(restored.sidebarWidth, 420)
    }
}
