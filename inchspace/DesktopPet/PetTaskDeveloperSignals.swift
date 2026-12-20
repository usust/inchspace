import AppKit
import Combine
import Foundation

/// Only recognize single-command dependency jobs. Do not retain commands or their arguments.
nonisolated enum PetDeveloperSignals {
    static func isDependencyInstall(_ input: String) -> Bool {
        guard input.utf8.count <= 4096 else { return false }
        let command = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.contains(where: { $0.isNewline || ";&|`$<>()".contains($0) }) else { return false }
        let tokens = command.split(whereSeparator: \.isWhitespace)
        guard !tokens.contains(where: { ["--dry-run", "--help", "-h", "--version"].contains($0) }) else { return false }
        var words = tokens.prefix(5).map(String.init)
        guard let first = words.first else { return false }
        words[0] = (first as NSString).lastPathComponent
        switch words[0] {
        case "npm", "pnpm", "bun": return words.count >= 2 && ["ci", "install", "i", "add"].contains(words[1])
        case "yarn": return words.count == 1 || ["install", "add"].contains(words[1])
        case "pip", "pip3", "poetry", "pdm", "bundle", "composer", "pod": return words.dropFirst().first == "install"
        case "python", "python3": return words.starts(with: [words[0], "-m", "pip", "install"])
        case "uv": return words.starts(with: ["uv", "pip", "install"]) || words.starts(with: ["uv", "sync"])
        case "go": return words.starts(with: ["go", "mod", "download"])
        case "swift": return words.starts(with: ["swift", "package", "resolve"])
        case "cargo": return words.starts(with: ["cargo", "fetch"])
        default: return false
        }
    }

    /// An error from an existing, failed Runner job is the only source. Never poll ports from the pet.
    static func portConflict(_ message: String, configured: Int? = nil) -> Int? {
        guard message.utf8.count <= 16_384 else { return nil }
        let line = message.replacing(#/\x1B\[[0-?]*[ -\/]*[@-~]/#, with: "").lowercased()
        guard line.contains("eaddrinuse") || line.contains("address already in use") ||
              line.contains(#/\bport\s+\d{1,5}\s+(?:is |was )?(?:already )?in use\b/#) ||
              line.contains(#/端口\s*\d{1,5}\s*(?:已|被|已被)?占用/#) else { return nil }
        guard !line.contains("trying another"), !line.contains("trying next") else { return nil }
        // Avoid interpreting a log timestamp, source location, or errno as a port.
        let named = line.firstMatch(of: #/(?:\bport\s*[=:]?\s*|端口\s*)(\d{1,5})(?!\d)/#)
        let endpoint = line.firstMatch(of: #/(?:\blocalhost|(?:\d{1,3}\.){3}\d{1,3}|\[[a-f0-9:]+\]|::|\s|^):(\d{1,5})(?!\d|[.:]\d)/#)
        let port = named.flatMap { Int($0.1) } ?? endpoint.flatMap { Int($0.1) } ?? configured
        guard let port, (1...65535).contains(port) else { return nil }
        return port
    }
}

/// The regular port inspector handles viewing. Nothing is stopped by a pet action.
@MainActor
final class PetPortSelection: ObservableObject {
    static let shared = PetPortSelection()
    @Published var port: Int?
}

extension RunnerStore {
    func notifyServiceReady(_ id: UUID, url: URL, sink: PetAlertSink) {
        guard sink.isEnabled(.serviceReady), let task = tasks.first(where: { $0.id == id }),
              let started = snapshots[id]?.startedAt, let host = url.host,
              ["localhost", "127.0.0.1", "[::1]"].contains(host.lowercased()),
              RunnerWebAddress.httpURL(url.absoluteString) != nil else { return }
        let valid: @MainActor () -> Bool = { [weak self] in
            guard let self, self.isCurrentRun(task, startedAt: started, state: .running) else { return false }
            return self.snapshots[id]?.detectedWebURL == url
        }
        let address = host + (url.port.map { ":\($0)" } ?? "")
        sink.post(PetAlert(kind: .serviceReady, title: "本机服务已就绪", detail: "\(task.name) · \(address)", mood: .success,
                           actions: [PetAlertAction("打开网页") {
            guard valid() else { return }
            if !NSWorkspace.shared.open(url) { throw SystemToolError(message: "请从运行中心打开服务网页。") }
        }, logAction(id, sink: sink)], isValid: valid))
    }
}

extension PythonEnvironmentStore {
    func notifyPythonCreated(_ environment: PythonEnvironment, sink: PetAlertSink) {
        guard sink.isEnabled(.pythonReady) else { return }
        let valid: @MainActor () -> Bool = { [weak self] in self?.environments.contains(environment) == true }
        sink.post(PetAlert(kind: .pythonReady, title: "Python 环境已创建", detail: environment.name, mood: .success,
                           actions: [PetAlertAction("查看环境") { [weak self, weak sink] in
            sink?.open(.pythonEnvironments) { if valid() { self?.requestedEnvironment = environment.id } }
        }, PetAlertAction("在访达中显示") {
            guard valid(), FileManager.default.fileExists(atPath: environment.path) else { throw CocoaError(.fileNoSuchFile) }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: environment.path)])
        }], isValid: valid))
    }
}
