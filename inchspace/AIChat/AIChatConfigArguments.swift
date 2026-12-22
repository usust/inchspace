import CoreFoundation
import Foundation

/// The protocol exposes a bounded list of typed values, never a UserDefaults key or a storage path.
nonisolated struct AIConfigArguments: Hashable, Sendable {
    struct Item: Hashable, Sendable {
        let key: String
        let target: String?
        let value: AIConfigValue?
        let reset: Bool
    }
    var query: String?
    var items: [Item] = []

    init(tool: AIChatTool, json: String) throws {
        let invalid = AIChatToolError.invalidCall
        // JSONSerialization folds duplicate keys and accepts trailing commas. Count members
        // before decoding, skipping quoted strings (including escaped keys and quotes).
        let structure = json.replacingOccurrences(of: #""(?:[^"\\]|\\.)*""#, with: "", options: .regularExpression)
        guard structure.range(of: #",\s*[}\]]"#, options: .regularExpression) == nil,
              let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              object.count == 1 else { throw invalid }
        let members = structure.filter { $0 == ":" }.count
        if tool == .findSettings {
            guard members == 1, let term = object["query"] as? String, Self.validName(term) else { throw invalid }
            query = term
            return
        }
        let writing = tool == .updateSettings
        guard writing || tool == .readSettings,
              let entries = object[writing ? "changes" : "fields"] as? [[String: Any]], (1...12).contains(entries.count),
              members == 1 + entries.reduce(0, { $0 + $1.count }) else { throw invalid }
        var keys = Set<String>()
        for entry in entries {
            guard let key = entry["key"] as? String, key.utf8.count <= 96,
                  key.range(of: #"\A[a-zA-Z][a-zA-Z0-9.]*\z"#, options: .regularExpression) != nil,
                  keys.insert(key).inserted else { throw invalid }
            let target = entry["target"] as? String
            if let target, !Self.validName(target) { throw invalid }
            guard entry.count == 1 + (target == nil ? 0 : 1) + (writing ? 1 : 0) else { throw invalid }
            var value: AIConfigValue?
            if writing {
                if let raw = entry["value"] { value = try Self.scalar(raw) }
                else if let raw = entry["reset"], try Self.scalar(raw) == .bool(true) { value = nil }
                else { throw invalid }
            }
            items.append(.init(key: key, target: target, value: value, reset: writing && value == nil))
        }
    }

    private static func validName(_ text: String) -> Bool {
        (1...128).contains(text.count) && !text.trimmingCharacters(in: .whitespaces).isEmpty &&
            text.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private static func scalar(_ raw: Any) throws -> AIConfigValue {
        if let text = raw as? String { return .string(text) }
        guard let number = raw as? NSNumber else { throw AIChatToolError.invalidCall }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
        guard number.doubleValue.isFinite else { throw AIChatToolError.invalidCall }
        if ["f", "d"].contains(String(cString: number.objCType)) { return .number(number.doubleValue) }
        guard let integer = Int(number.stringValue) else { throw AIChatToolError.invalidCall }
        return .int(integer)
    }
}
