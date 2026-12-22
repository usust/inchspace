import Foundation

/// A snapshot of the destination, never the credential. A profile may change its endpoint in Settings.
nonisolated struct AIChatModel: Codable, Equatable, Sendable {
    let providerID: String
    let providerName: String
    let configuration: TerminalAIConfiguration
    var contextWindow: Int

    init?(profile: TerminalAIProviderProfile, model: String? = nil, contextWindow: Int? = nil) {
        var configuration = profile.configuration
        if let model { configuration.model = model }
        guard let validated = try? configuration.validated() else { return nil }
        providerID = profile.id
        providerName = profile.name
        self.configuration = validated
        self.contextWindow = contextWindow ?? (validated.service == .ollama ? 4096 : 16384)
    }

    var name: String { configuration.model }
    var address: String { configuration.baseURL }
    var isLocal: Bool {
        let host = URL(string: address)?.host()?.lowercased()
        guard let host, ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host) else { return false }
        // Ollama can proxy hosted models through its loopback server.
        let tag = name.lowercased()
        return !tag.hasSuffix(":cloud") && !tag.hasSuffix("-cloud")
    }
    var label: String { "\(providerName) · \(isLocal ? "本地" : "远程")" }

    func sharesProfile(with other: Self) -> Bool {
        providerID == other.providerID && configuration.service == other.configuration.service && address == other.address
    }

    func sharesDestination(with other: Self) -> Bool { sharesProfile(with: other) && isLocal == other.isLocal }
}

nonisolated struct AIChatConversation: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var title = "新对话"
    var createdAt = Date()
    var updatedAt = Date()
    var model: AIChatModel?
    var draft = ""
    var preview = ""
    var isPinned = false
    var isRenamed = false
    var isGenerating = false
    var messageCount = 0

    var isBlank: Bool { messageCount == 0 && draft.isEmpty && !isPinned && !isRenamed }

    static func title(from text: String) -> String {
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let line = question.prefix(49).prefix { !$0.isNewline }
        let sentence = line.prefix { !"。！？!?".contains($0) }
        let title = (sentence.isEmpty ? line : sentence).trimmingCharacters(in: .whitespacesAndNewlines)
        return title.count > 48 ? String(title.prefix(47)) + "…" : title
    }

    static func preview(from text: String) -> String {
        let prefix = String(text.prefix(120)).replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
        return prefix.split { $0.isWhitespace || $0 == "|" }
            .filter { !$0.allSatisfy { "#>:-".contains($0) } }.joined(separator: " ")
    }
}

nonisolated struct AIChatMessage: Codable, Equatable, Identifiable, Sendable {
    enum Role: String, Codable, Sendable { case user, assistant }
    enum State: String, Codable, Sendable { case complete, generating, stopped, interrupted, failed }

    var id = UUID()
    let sequence: Int
    let role: Role
    var content: String
    var model: String?
    var provider: String?
    var state: State = .complete
    var error: String?
    var historyTrimmed = false
    var createdAt = Date()
    var toolRecords: [AIChatToolRecord]?
    var answeredWithoutTools: Bool?

    /// A local question can be searched again from its card, never retried with a model.
    var isLocalBitwardenReply: Bool {
        role == .assistant && model == nil && provider == nil && toolRecords?.contains {
            $0.tool == .openBitwarden && $0.state == .completed
        } == true
    }

    var isLocalUndo: Bool {
        role == .assistant && model == nil && provider == nil && toolRecords?.first?.tool == .undoSettings
    }

    mutating func interruptTools() {
        guard var records = toolRecords else { return }
        for index in records.indices { records[index].interrupt() }
        toolRecords = records
    }
}
