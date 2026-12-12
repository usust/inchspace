import AppKit
import UniformTypeIdentifiers

/// Shared by the Hosts and shell configuration import/export commands.
@MainActor
enum ConfigurationTextFile {
    static func choose() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.prompt = "导入"
        return panel.runModal() == .OK ? panel.url : nil
    }

    nonisolated static func read(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let limit = 2 * 1_024 * 1_024
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit, let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
            throw SystemToolError(message: "请选择不超过 2 MB 的 UTF-8 文本文件。")
        }
        return text
    }

    static func export(_ content: String, filename: String) async throws -> Bool {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = filename
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        try await Task.detached { try (content + "\n").write(to: url, atomically: true, encoding: .utf8) }.value
        return true
    }
}
