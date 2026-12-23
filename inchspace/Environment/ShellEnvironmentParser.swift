import Foundation

struct ParsedEnvironmentDefinition: Hashable, Sendable {
    let name: String
    let value: String
    let rawValue: String
    let assignmentLineIndex: Int
    let exportLineIndex: Int?
    let isManaged: Bool
    let isEnabled: Bool
    let isExportedToPath: Bool
    let references: Set<String>
}

struct ParsedShellEnvironment: Sendable {
    let definitions: [ParsedEnvironmentDefinition]
    let declaredNames: Set<String>
    let newline: String
    let lines: [String]
}

nonisolated enum ShellEnvironmentParser {
    static let disabledPrefix = "# [inchspace disabled] "
    static let pathStartPrefix = "# >>> inchspace PATH: "
    static let pathStartSuffix = " >>>"
    static let disabledPathPrefix = "# [inchspace disabled PATH] "
    static func parse(
        _ content: String,
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        managedStartMarker: String = EnvironmentVariableService.managedStartMarker,
        managedEndMarker: String = EnvironmentVariableService.managedEndMarker,
        onReference: (String, String) -> Void = { _, _ in }
    ) -> ParsedShellEnvironment {
        let newline = content.contains("\r\n") ? "\r\n" : "\n"
        let lines = content.components(separatedBy: newline)
        var definitions: [ParsedEnvironmentDefinition] = []
        var declaredNames = Set<String>()
        var pending: [String: (rawValue: String, line: Int, managed: Bool)] = [:]
        var values = inheritedEnvironment
        var insideManagedBlock = false
        var pathExportNames = Set<String>()

        func expand(_ raw: String, for name: String) -> (value: String, references: Set<String>) {
            var references = Set<String>()
            let value = decode(raw, environment: values) { dependency in
                // Privacy propagation also tracks intermediate assignments. Only retain
                // plain variable names on definitions, never a ${NAME:-fallback} expression.
                onReference(dependency, name)
                if EnvironmentVariableService.isValidVariableName(dependency) { references.insert(dependency) }
            }
            return (value, references)
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix(pathStartPrefix), trimmed.hasSuffix(pathStartSuffix) {
                let start = trimmed.index(trimmed.startIndex, offsetBy: pathStartPrefix.count)
                let end = trimmed.index(trimmed.endIndex, offsetBy: -pathStartSuffix.count)
                let name = String(trimmed[start..<end])
                if EnvironmentVariableService.isValidVariableName(name) { pathExportNames.insert(name) }
            } else if trimmed.hasPrefix(disabledPathPrefix) {
                let name = String(trimmed.dropFirst(disabledPathPrefix.count)).trimmingCharacters(in: .whitespaces)
                if EnvironmentVariableService.isValidVariableName(name) { pathExportNames.insert(name) }
            }
        }

        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == managedStartMarker {
                insideManagedBlock = true
                continue
            }
            if trimmed == managedEndMarker {
                insideManagedBlock = false
                continue
            }
            if trimmed.hasPrefix(disabledPrefix) {
                let original = String(trimmed.dropFirst(disabledPrefix.count))
                if let assignment = assignment(in: original) {
                    declaredNames.insert(assignment.name)
                    let expanded = expand(assignment.rawValue, for: assignment.name)
                    definitions.append(ParsedEnvironmentDefinition(
                        name: assignment.name,
                        value: expanded.value,
                        rawValue: assignment.rawValue,
                        assignmentLineIndex: index,
                        exportLineIndex: nil,
                        isManaged: insideManagedBlock,
                        isEnabled: false,
                        isExportedToPath: pathExportNames.contains(assignment.name),
                        references: expanded.references
                    ))
                }
                continue
            }
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }

            if let assignment = assignment(in: line) {
                declaredNames.insert(assignment.name)
                let expanded = expand(assignment.rawValue, for: assignment.name)
                values[assignment.name] = expanded.value
                if assignment.exported {
                    definitions.append(ParsedEnvironmentDefinition(
                        name: assignment.name,
                        value: expanded.value,
                        rawValue: assignment.rawValue,
                        assignmentLineIndex: index,
                        exportLineIndex: nil,
                        isManaged: insideManagedBlock,
                        isEnabled: true,
                        isExportedToPath: pathExportNames.contains(assignment.name),
                        references: expanded.references
                    ))
                } else {
                    pending[assignment.name] = (assignment.rawValue, index, insideManagedBlock)
                }
                continue
            }

            if let names = standaloneExportNames(in: line) {
                declaredNames.formUnion(names)
                for name in names {
                    guard let assignment = pending[name] else { continue }
                    let expanded = expand(assignment.rawValue, for: name)
                    definitions.append(ParsedEnvironmentDefinition(
                        name: name,
                        value: expanded.value,
                        rawValue: assignment.rawValue,
                        assignmentLineIndex: assignment.line,
                        exportLineIndex: index,
                        isManaged: assignment.managed || insideManagedBlock,
                        isEnabled: true,
                        isExportedToPath: pathExportNames.contains(name),
                        references: expanded.references
                    ))
                }
            }
        }
        return ParsedShellEnvironment(definitions: definitions, declaredNames: declaredNames, newline: newline, lines: lines)
    }

    static func escapeValue(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Read .env as literal data. Imported shell expressions are never evaluated or sourced.
    static func declarations(_ text: String) throws -> [(name: String, value: String)] {
        var result: [(name: String, value: String)] = []
        var seen = Set<String>()
        guard text.utf8.count <= 2 * 1_024 * 1_024, !text.contains("\0") else { throw EnvironmentServiceError.invalidImport(1) }
        for (offset, line) in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n").enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            guard let parsed = assignment(in: trimmed), seen.insert(parsed.name).inserted else { throw EnvironmentServiceError.invalidImport(offset + 1) }
            var quote: Character?
            var escaped = false
            for character in parsed.rawValue {
                if escaped { escaped = false; continue }
                if character == "\\", quote != "'" { escaped = true }
                else if character == "'" || character == "\"" { quote = quote == character ? nil : (quote ?? character) }
            }
            guard quote == nil, !escaped else { throw EnvironmentServiceError.invalidImport(offset + 1) }
            result.append((parsed.name, decode(parsed.rawValue, environment: [:], expandsVariables: false)))
        }
        guard !result.isEmpty else { throw EnvironmentServiceError.invalidImport(1) }
        return result
    }

    private static func assignment(in line: String) -> (name: String, rawValue: String, exported: Bool)? {
        var code = removingComment(from: line).trimmingCharacters(in: .whitespaces)
        var exported = false
        if code.hasPrefix("export ") || code.hasPrefix("export\t") {
            exported = true
            code = String(code.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        }
        guard let equals = code.firstIndex(of: "=") else { return nil }
        let name = String(code[..<equals]).trimmingCharacters(in: .whitespaces)
        guard EnvironmentVariableService.isValidVariableName(name) else { return nil }
        let rawValue = String(code[code.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
        return (name, rawValue, exported)
    }

    private static func standaloneExportNames(in line: String) -> [String]? {
        let code = removingComment(from: line).trimmingCharacters(in: .whitespaces)
        guard code.hasPrefix("export ") || code.hasPrefix("export\t"), !code.contains("=") else { return nil }
        return code.dropFirst(6).split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            .filter(EnvironmentVariableService.isValidVariableName)
    }

    private static func removingComment(from line: String) -> String {
        var quote: Character?
        var escaped = false
        for index in line.indices {
            let character = line[index]
            if escaped { escaped = false; continue }
            if character == "\\", quote != "'" { escaped = true; continue }
            if character == "\"" || character == "'" {
                quote = quote == character ? nil : (quote == nil ? character : quote)
            } else if character == "#", quote == nil {
                return String(line[..<index])
            }
        }
        return line
    }

    private static func decode(_ rawValue: String, environment: [String: String], expandsVariables: Bool = true,
                               onReference: (String) -> Void = { _ in }) -> String {
        let input = rawValue.trimmingCharacters(in: .whitespaces)
        var value = ""
        var index = input.startIndex
        var quote: Character?
        while index < input.endIndex {
            let character = input[index]
            if character == "'", quote != "\"" {
                quote = quote == "'" ? nil : "'"
                index = input.index(after: index)
                continue
            }
            if character == "\"", quote != "'" {
                quote = quote == "\"" ? nil : "\""
                index = input.index(after: index)
                continue
            }
            if character == "\\", quote != "'" {
                let next = input.index(after: index)
                if next < input.endIndex { value.append(input[next]); index = input.index(after: next) }
                else { value.append(character); index = next }
                continue
            }
            if character == "$", quote != "'", expandsVariables {
                let next = input.index(after: index)
                if next < input.endIndex, input[next] == "{" {
                    let nameStart = input.index(after: next)
                    if let close = input[nameStart...].firstIndex(of: "}") {
                        let name = String(input[nameStart..<close])
                        onReference(name)
                        value += environment[name] ?? ""
                        index = input.index(after: close)
                        continue
                    }
                }
                var end = next
                while end < input.endIndex,
                      input[end].isLetter || input[end].isNumber || input[end] == "_" {
                    end = input.index(after: end)
                }
                if end > next {
                    let name = String(input[next..<end])
                    onReference(name)
                    value += environment[name] ?? ""
                    index = end
                    continue
                }
            }
            value.append(character)
            index = input.index(after: index)
        }
        guard expandsVariables else { return value }
        if value == "~" { return environment["HOME"] ?? NSHomeDirectory() }
        if value.hasPrefix("~/") {
            return (environment["HOME"] ?? NSHomeDirectory()) + String(value.dropFirst())
        }
        return value
    }
}
