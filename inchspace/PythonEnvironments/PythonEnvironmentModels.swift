import Foundation

nonisolated enum PythonTerminalTarget: String, Codable, CaseIterable, Identifiable, Sendable {
    case builtIn, system
    var id: String { rawValue }
    var title: String { self == .builtIn ? "内置终端" : "系统终端" }
}

nonisolated struct PythonEnvironment: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var name: String
    var path: String
    var workingDirectory: String
    var terminalTarget: PythonTerminalTarget = .builtIn
    var pythonPath: String { URL(fileURLWithPath: path).appendingPathComponent("bin/python").path }
}

nonisolated struct PythonEnvironmentInspection: Sendable {
    let version: String
    let kind: String
}

/// Multi-selection is informational. Only the single-environment inspector runs an interpreter.
nonisolated struct PythonSelectionSummary: Sendable {
    var versions: [String: Int] = [:]
    var missingVersion = 0
    var issues: [String] = []

    init(_ environments: [PythonEnvironment]) throws {
        for item in environments {
            try Task.checkCancellation()
            do {
                try PythonEnvironmentService.validate(item)
                let url = URL(fileURLWithPath: item.path).appendingPathComponent("pyvenv.cfg")
                let metadata = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard metadata.isRegularFile == true, metadata.isSymbolicLink != true else { missingVersion += 1; continue }
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                let contents = String(decoding: try file.read(upToCount: 16_384) ?? Data(), as: UTF8.self)
                let version = contents.split(whereSeparator: \.isNewline).compactMap { line -> String? in
                    let pair = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    guard pair.count == 2, ["version", "version_info"].contains(pair[0]), !pair[1].isEmpty else { return nil }
                    return pair[1]
                }.first
                if let version { versions[version, default: 0] += 1 } else { missingVersion += 1 }
            } catch { issues.append(item.name) }
        }
    }
}

nonisolated struct PythonInstalledPackage: Decodable, Identifiable, Sendable {
    let name: String
    let version: String
    var id: String { name }
}

nonisolated enum PythonEnvironmentError: LocalizedError {
    case invalid(String)
    case process(String)
    case persistence(String)
    var errorDescription: String? {
        switch self {
        case .invalid(let message), .process(let message), .persistence(let message): return message
        }
    }
}
