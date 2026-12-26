import CryptoKit
import Foundation

/// Uses the same service profiles as the native settings editor. No tool accepts an API key.
@MainActor
enum AIChatModelFields {
    private static let impact = "保存后会启用此服务，影响新对话、终端助手和自动归档。请核对接收方与模型。密钥按服务地址由本机管理。"

    static func make(settings: TerminalAISettings) -> [AIConfigField] {
        typealias Profile = TerminalAIProviderProfile
        func current(_ id: UUID) throws -> Profile {
            let matches = settings.providerProfiles.filter { localID($0) == id }
            guard matches.count == 1, let profile = matches.first else { throw AIChatToolError.staleTarget }
            return profile
        }
        func targets(activeOnly: Bool) throws -> [AIConfigTarget] {
            let profiles = settings.providerProfiles.filter { !activeOnly || $0.id == settings.activeProviderID }
            guard Set(profiles.map(localID)).count == profiles.count else { throw AIChatToolError.unavailable }
            return try profiles.map { profile in
                let config = profile.configuration
                let active = profile.id == settings.activeProviderID ? "已启用" : "未启用"
                let detail = "\(active) · \(config.service.title) · \(config.model)\n\(config.baseURL)"
                let version = try JSONEncoder().encode([settings.activeProviderID, profile.id, profile.name,
                                                        config.service.rawValue, config.baseURL, config.model])
                return .init(id: localID(profile), name: profile.name, detail: TerminalAISecretRedactor.redact(detail),
                             version: Data(SHA256.hash(data: version)).base64EncodedString())
            }
        }
        func save(_ draft: Profile) throws {
            try Task.checkCancellation()
            var profile = draft
            guard let configuration = try? profile.configuration.validated() else { throw AIChatToolError.invalidCall }
            profile.configuration = configuration
            do { try settings.saveProvider(profile, apiKeyDraft: "") }
            catch { throw AIChatToolError.executionFailed }
            guard settings.activeProviderID == profile.id, settings.configuration == profile.configuration,
                  settings.providerProfiles.contains(profile) else { throw AIChatToolError.executionFailed }
        }
        func edit(_ key: String, _ title: String, _ limit: Int, activeOnly: Bool = false,
                  read: @escaping (Profile) -> String,
                  update: @escaping (inout Profile, String) throws -> Void) -> AIConfigField {
            AIConfigField(key, title, .text(limit), risk: impact, privateValue: true, validate: { value in
                var draft = Profile.preset(.custom)
                try update(&draft, text(value, limit: limit))
            }, targets: { try targets(activeOnly: activeOnly) }, read: { id in
                .string(read(try current(id)))
            }, write: { value, id in
                var profile = try current(id)
                guard !activeOnly || profile.id == settings.activeProviderID else { throw AIChatToolError.staleTarget }
                try update(&profile, text(value, limit: limit))
                try save(profile)
            })
        }
        func context(_ key: String, _ title: String, path: ReferenceWritableKeyPath<TerminalAISettings, Bool>) -> AIConfigField {
            AIConfigField(key, title, .bool, reset: .bool(false),
                          risk: "两项终端数据附带开关默认关闭。开启终端上下文会发送会话类型、工作目录、用户名、主机名、上次命令和退出码；开启最近输出还会发送至多 200 行、20,000 字符的终端内容。",
                          read: { .bool(settings[keyPath: path]) }, write: { value in
                guard case .bool(let enabled) = value else { throw AIChatToolError.invalidCall }
                if enabled {
                    guard settings.secretRedactionEnabled else { throw AIChatToolError.unavailable }
                    if path == \.recentOutputEnabled, !settings.terminalContextEnabled { throw AIChatToolError.unavailable }
                }
                settings[keyPath: path] = enabled
            })
        }
        let model: (inout Profile, String) throws -> Void = { $0.configuration.model = try validModel($1) }
        return [
            AIConfigField("ai.providerActive", "AI 服务商是否启用，写入 true 切换到已配置的服务", .bool,
                          risk: impact, validate: { guard $0 == .bool(true) else { throw AIChatToolError.invalidCall } },
                          targets: { try targets(activeOnly: false) }, read: { id in
                .bool(try current(id).id == settings.activeProviderID)
            }, write: { value, id in
                let profile = try current(id)
                guard value == .bool(true), AIChatModel(profile: profile) != nil else { throw AIChatToolError.invalidCall }
                try Task.checkCancellation()
                do { try settings.activateProvider(id: profile.id) }
                catch { throw AIChatToolError.executionFailed }
                guard settings.activeProviderID == profile.id else { throw AIChatToolError.executionFailed }
            }),
            edit("ai.defaultModel", "当前 AI 服务的默认模型 ID", 256, activeOnly: true,
                 read: { $0.configuration.model }, update: model),
            edit("ai.providerModel", "指定 AI 服务商的模型 ID 并启用该服务", 256,
                 read: { $0.configuration.model }, update: model),
            edit("ai.providerName", "AI 服务商名称，保存后启用该服务", 128,
                 read: { $0.name }, update: { $0.name = try component($1, limit: 128) }),
            edit("ai.providerURL", "AI 服务商 Base URL，必须为本次问题中的完整 API 根地址", 512,
                 read: { $0.configuration.baseURL }, update: { $0.configuration.baseURL = try validURL($1) }),
            edit("ai.providerConfiguration", "AI 服务地址和模型，格式为 Base URL|模型 ID，勿填密钥", 769,
                 read: { "\($0.configuration.baseURL)|\($0.configuration.model)" }, update: { draft, text in
                let parts = try split(text, count: 2)
                draft.configuration.baseURL = try validURL(parts[0])
                draft.configuration.model = try validModel(parts[1])
            }),
            AIConfigField("ai.addProvider", "新增并启用 AI 服务，格式为 名称|类型|Base URL|模型 ID，类型选 \(TerminalAIService.allCases.map(\.rawValue).joined(separator: ","))，禁止密钥",
                          .text(920), risk: impact, privateValue: true, validate: { _ = try newProvider($0) }, read: {
                guard let active = settings.providerProfiles.first(where: { $0.id == settings.activeProviderID }) else {
                    throw AIChatToolError.unavailable
                }
                let config = active.configuration
                return .string([active.name, config.service.rawValue, config.baseURL, config.model].joined(separator: "|"))
            }, write: { value in
                let profile = try newProvider(value)
                guard !settings.providerProfiles.contains(where: { $0.name.localizedCaseInsensitiveCompare(profile.name) == .orderedSame }) else {
                    throw AIChatToolError.staleTarget
                }
                try save(profile)
            }),
            context("ai.terminalContext", "终端 AI 附带会话上下文", path: \.terminalContextEnabled),
            context("ai.recentOutput", "终端 AI 附带最近输出（需先开启终端上下文）", path: \.recentOutputEnabled),
            AIConfigField("ai.sidebarWidth", "终端助手侧栏默认宽度（点）", .int(320...520), reset: .int(360),
                          read: { .int(Int(settings.sidebarWidth.rounded())) }, write: { value in
                guard case .int(let points) = value, (320...520).contains(points) else { throw AIChatToolError.invalidCall }
                settings.sidebarWidth = Double(points)
            })
        ]
    }

    /// When the destination is supplied by the model, require a complete URL from this turn,
    /// never a prefix, an address from tool output, or a value inferred from chat history.
    static func validateSource(_ value: AIConfigValue, for key: String, question: String) throws {
        let url: String
        switch key {
        case "ai.providerURL": url = try validURL(text(value, limit: 512))
        case "ai.providerConfiguration": url = try validURL(split(text(value, limit: 769), count: 2)[0])
        case "ai.addProvider":
            let config = try newProvider(value).configuration
            if config.baseURL == config.service.defaultBaseURL { return }
            url = config.baseURL
        default: return
        }
        let delimiters = CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: "`\"'<>，。；、：？！「」‘’“”（）《》"))
        guard question.components(separatedBy: delimiters).contains(where: { part in
            // Chinese text often runs directly into the URL with no intervening space.
            guard let scheme = part.range(of: #"(?i)(?<![a-z0-9_+.:/-])https?://"#, options: .regularExpression) else { return false }
            return (try? TerminalAIConfiguration.normalizedBaseURL(String(part[scheme.lowerBound...])).absoluteString) == url
        }) else { throw AIChatToolError.invalidCall }
    }

    // Presets have textual IDs, user profiles have UUIDs. Both need stable, local picker IDs.
    private static func localID(_ profile: TerminalAIProviderProfile) -> UUID {
        NSUUID(uuidBytes: Array(SHA256.hash(data: Data(profile.id.utf8)).prefix(16))) as UUID
    }

    private static func newProvider(_ value: AIConfigValue) throws -> TerminalAIProviderProfile {
        let parts = try split(text(value, limit: 920), count: 4)
        guard let service = TerminalAIService(rawValue: parts[1]) else { throw AIChatToolError.invalidCall }
        return try .init(name: component(parts[0], limit: 128), configuration: .init(
            service: service, baseURL: validURL(parts[2]), model: validModel(parts[3])))
    }

    private static func text(_ value: AIConfigValue, limit: Int) throws -> String {
        guard case .string(let text) = value, AIConfigKind.text(limit).accepts(value),
              TerminalAISecretRedactor.redact(text) == text,
              text.range(of: #"(?i)\bsk-[a-z0-9_-]{12,}"#, options: .regularExpression) == nil else {
            throw AIChatToolError.invalidCall
        }
        return text
    }

    private static func component(_ text: String, limit: Int) throws -> String {
        guard (1...limit).contains(text.count), text == text.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.contains("|") else { throw AIChatToolError.invalidCall }
        return text
    }

    private static func split(_ value: String, count: Int) throws -> [String] {
        let parts = value.components(separatedBy: "|")
        guard parts.count == count else { throw AIChatToolError.invalidCall }
        return parts
    }

    private static func validModel(_ text: String) throws -> String {
        guard !text.contains("://") else { throw AIChatToolError.invalidCall }
        return try component(text, limit: 256)
    }

    private static func validURL(_ text: String) throws -> String {
        guard text.count <= 512, let url = try? TerminalAIConfiguration.normalizedBaseURL(text),
              url.absoluteString == text, url.scheme == "https" || ["localhost", "127.0.0.1", "[::1]", "::1"].contains(url.host) else {
            throw AIChatToolError.invalidCall
        }
        return text
    }
}
