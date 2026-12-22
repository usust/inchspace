import Foundation

nonisolated enum AIChatError: LocalizedError {
    case questionTooLong, historyUnavailable, unavailableModel, keychain

    var errorDescription: String? {
        switch self {
        case .questionTooLong: "问题超出了当前模型的上下文预算，请缩短输入或在模型选择器中调整上下文长度。"
        case .historyUnavailable: "无法读取完整对话。请检查本地存储并重试。"
        case .unavailableModel: "原服务配置已变更或不可用，请重新选择模型。"
        case .keychain: "无法读取钥匙串，请前往 AI 设置检查服务商密钥。"
        }
    }
}

/// Do not replay a chat POST or a credential at a redirection target the user did not choose.
private nonisolated final class AIChatRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
struct AIChatService {
    private static let session = URLSession(configuration: .ephemeral, delegate: AIChatRedirectPolicy(), delegateQueue: nil)
    let settings: TerminalAISettings

    var activeModel: AIChatModel? {
        guard let profile = settings.providerProfiles.first(where: { $0.id == settings.activeProviderID }) else { return nil }
        return AIChatModel(profile: profile)
    }

    func isAvailable(_ model: AIChatModel) -> Bool {
        unavailableReason(for: model) == nil
    }

    /// A conversation keeps its own model ID and budget, even when the default changes.
    /// Never rebind an existing conversation to a replacement profile at the same URL.
    func unavailableReason(for model: AIChatModel?) -> String? {
        guard let model else { return "向 AI 提问需选择模型，本机密码查询可直接使用。" }
        guard let profile = settings.providerProfiles.first(where: { $0.id == model.providerID }) else {
            return "原服务商已移除，请重新选择模型。"
        }
        guard let saved = AIChatModel(profile: profile) else { return "原服务商配置不完整，请检查 AI 设置。" }
        guard saved.configuration.service == model.configuration.service else { return "服务类型已更改，请重新选择模型。" }
        guard saved.address == model.address else { return "服务地址已更改，请重新选择模型。" }
        return nil
    }

    private func key(for model: AIChatModel) throws -> String {
        guard isAvailable(model) else { throw AIChatError.unavailableModel }
        do { return try settings.apiKey(for: model.address) }
        catch { throw AIChatError.keychain }
    }

    func provider(for model: AIChatModel, onResponseModel: @escaping @MainActor @Sendable (String) -> Void) throws -> any TerminalAIProvider {
        try OpenAICompatibleProvider(configuration: model.configuration, apiKey: key(for: model),
                                     session: Self.session, requiresStreamEnd: true, onResponseModel: onResponseModel)
    }

    func fetchModels(for model: AIChatModel) async throws -> [String] {
        try await TerminalAIModelService(session: Self.session).fetchModels(baseURL: model.address, apiKey: key(for: model))
    }

    /// Provider bodies can echo prompts or API keys. Only return known, local descriptions to UI and storage.
    static func errorMessage(_ error: Error, for model: AIChatModel) -> String {
        if let error = error as? AIChatToolError { return error.localizedDescription }
        if let error = error as? AIChatError { return error.localizedDescription }
        if let network = error as? URLError {
            switch network.code {
            case .timedOut: return "等待模型响应超时，请稍后重试或切换模型。"
            case .notConnectedToInternet: return "当前网络不可用，请恢复网络连接后重试。"
            case .networkConnectionLost: return "连接中断，已保留收到的内容。请重试。"
            case .cannotConnectToHost, .cannotFindHost:
                if model.configuration.service == .ollama && model.isLocal { return "无法连接本机 Ollama，请启动 Ollama 并检查服务地址后重试。" }
            default: break
            }
            return "无法连接模型服务，请检查网络和服务地址后重试。"
        }
        let status = (error as? TerminalAIHTTPError)?.status
        let detail = error.localizedDescription.lowercased()
        if status == 401 || status == 403 || detail.contains("api key") || detail.contains("unauthorized") {
            return "认证失败，请前往 AI 设置检查 API Key 和模型访问权限。"
        }
        if status == 429 || detail.contains("rate limit") { return "请求过于频繁或额度不足，请稍后重试或检查服务额度。" }
        if status == 413 || detail.contains("context") || detail.contains("too many tokens") || detail.contains("上下文") {
            return "超出模型上下文限制。请缩短问题、调低历史预算或新建对话。"
        }
        if status == 404 || (detail.contains("model") && (detail.contains("not found") || detail.contains("does not exist"))) {
            return "找不到模型或接口，请检查服务地址并重新选择模型。"
        }
        if let status, (300..<400).contains(status) { return "服务要求重定向，请在 AI 设置中填写最终的服务地址。" }
        if let status { return "模型服务请求失败（HTTP \(status)），请检查配置或稍后重试。" }
        return "未收到有效的流式回答，请检查模型是否支持聊天并重试。"
    }
}
