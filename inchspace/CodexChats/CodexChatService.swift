import AppKit
import Foundation

nonisolated enum CodexChatError: LocalizedError {
    case notInstalled
    case message(String)

    var errorDescription: String? {
        switch self {
        case .notInstalled: "未找到本机 Codex。请安装 Codex 桌面应用或 Codex CLI，然后刷新列表。"
        case .message(let text): text
        }
    }
}

nonisolated struct CodexChat: Identifiable, Decodable, Sendable {
    let id: UUID
    let name: String?
    let preview: String
    let cwd: String
    let updatedAt: TimeInterval
    var isArchived = false

    private enum CodingKeys: String, CodingKey { case id, name, preview, cwd, updatedAt }

    var title: String {
        if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        if let firstLine = preview.split(whereSeparator: \.isNewline).first {
            let text = firstLine.trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { return String(text.prefix(120)) }
        }
        return "未命名对话"
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || [title, cwd, id.uuidString].contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

nonisolated struct CodexChatService: Sendable {
    let executable: URL
    let environment: [String: String]

    @MainActor static func installed(environment: [String: String] = AppEnvironmentStore.shared.environment()) throws -> Self {
        let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex")
        let bundled = ["Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex", "Contents/Resources/codex"]
            .compactMap { app?.appending(path: $0).path }
        let paths = (environment["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") }
        let candidates = bundled + paths.map { "\($0)/codex" } + ["/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
        guard let path = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw CodexChatError.notInstalled
        }
        return Self(executable: URL(fileURLWithPath: path), environment: environment)
    }

    private struct Page: Decodable {
        let data: [CodexChat]
        let nextCursor: String?
    }

    @concurrent func list() async throws -> [CodexChat] {
        let server = try CodexAppServer(executable: executable, environment: environment)
        try server.initialize()
        var chats: [UUID: CodexChat] = [:]
        for archived in [false, true] {
            var params: [String: Any] = [
                "archived": archived, "modelProviders": [String](), "currentAccountOnly": true,
                "sourceKinds": ["cli", "vscode", "appServer", "exec", "unknown"], "sortKey": "updated_at", "limit": 100
            ]
            var seenCursors = Set<String>()
            while true {
                let page: Page = try server.request("thread/list", params: params)
                for var chat in page.data {
                    chat.isArchived = archived
                    chats[chat.id] = chat
                }
                guard let cursor = page.nextCursor else { break }
                guard seenCursors.insert(cursor).inserted else {
                    throw CodexChatError.message("Codex 返回了重复的分页位置，请刷新列表。")
                }
                params["cursor"] = cursor
            }
        }
        return chats.values.sorted {
            if $0.updatedAt == $1.updatedAt { return $0.id.uuidString < $1.id.uuidString }
            return $0.updatedAt > $1.updatedAt
        }
    }

    @concurrent func delete(id: UUID) async throws {
        let server = try CodexAppServer(executable: executable, environment: environment)
        try server.initialize()
        let _: CodexAppServer.EmptyResponse = try server.request("thread/delete", params: ["threadId": id.uuidString.lowercased()])
    }
}
