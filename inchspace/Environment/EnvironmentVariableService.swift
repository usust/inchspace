import Foundation

nonisolated final class EnvironmentVariableService {
    static let managedStartMarker = "# >>> inchspace Environment Variables >>>"
    static let managedEndMarker = "# <<< inchspace Environment Variables <<<"
    static let supportedFileNames = [".profile", ".bash_profile", ".bashrc", ".zprofile", ".zshrc"]
    private static let nameStart = CharacterSet.letters.union(CharacterSet(charactersIn: "_"))
    private static let nameBody = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_"))

    let homeDirectory: URL
    private static let writeLock = NSLock()
    private let fileManager: FileManager
    private let processEnvironment: [String: String]
    private let updatesEnvironmentStore: Bool
    private(set) var scanIssues: [EnvironmentScanIssue] = []
    private(set) var dependentNames: [String: Set<String>] = [:]
    private(set) var fileReferences = EnvironmentReferences()
    private var declaredNames = Set<String>()

    init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default,
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        updatesEnvironmentStore: Bool = true
    ) {
        self.homeDirectory = homeDirectory
        self.fileManager = fileManager
        self.processEnvironment = processEnvironment
        self.updatesEnvironmentStore = updatesEnvironmentStore
    }

    /// An independent instance can write a batch off the UI actor without mutating the active scanner.
    func worker() -> @Sendable () -> EnvironmentVariableService {
        let home = homeDirectory, environment = processEnvironment, updates = updatesEnvironmentStore
        return { EnvironmentVariableService(homeDirectory: home, processEnvironment: environment, updatesEnvironmentStore: updates) }
    }

    static func isValidVariableName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, nameStart.contains(first) else { return false }
        return name.unicodeScalars.dropFirst().allSatisfy(nameBody.contains)
    }

    func listEnvironmentVariables() -> [EnvironmentVariable] {
        scanIssues = []
        dependentNames = [:]
        declaredNames = Set(processEnvironment.keys)
        var grouped: [String: [EnvironmentVariableSource]] = [:]
        var declarations: [String: Set<String>] = [:]
        var pathContributors = Set<String>()
        for (name, value) in processEnvironment {
            grouped[name, default: []].append(EnvironmentVariableSource(
                fileURL: nil,
                displayName: "当前 App",
                value: value,
                isProcessEnvironment: true
            ))
        }

        var inherited = processEnvironment
        for url in shellConfigURLs {
            guard fileManager.fileExists(atPath: url.path) else { continue }
            let content: String
            do {
                content = try read(url)
            } catch {
                scanIssues.append(EnvironmentScanIssue(fileURL: url, message: error.localizedDescription))
                continue
            }
            let parsed = ShellEnvironmentParser.parse(content, inheritedEnvironment: inherited) { dependency, name in
                dependentNames[dependency, default: []].insert(name)
            }
            declaredNames.formUnion(parsed.declaredNames)
            for definition in parsed.definitions {
                // The keys here are exclusively file-backed definitions, even when a
                // variable with the same name also exists in the process environment.
                declarations[definition.name, default: []].formUnion(definition.references)
                if definition.isEnabled, definition.isExportedToPath {
                    dependentNames[definition.name, default: []].insert("PATH")
                    pathContributors.insert(definition.name)
                }
                let source = EnvironmentVariableSource(
                    fileURL: url,
                    displayName: "~/\(url.lastPathComponent)",
                    value: definition.value,
                    line: definition.assignmentLineIndex + 1,
                    isManaged: definition.isManaged,
                    isEnabled: definition.isEnabled,
                    isExportedToPath: definition.isExportedToPath
                )
                grouped[definition.name, default: []].append(source)
            }
            inherit(parsed, into: &inherited)
        }
        fileReferences = EnvironmentReferences(declarations: declarations, pathContributors: pathContributors,
                                               incomplete: !scanIssues.isEmpty)

        let values = grouped.map { name, sources -> EnvironmentVariable in
            let effective = name == "PATH" ? (inherited["PATH"] ?? "")
                : sources.last(where: { !$0.isProcessEnvironment && $0.isEnabled })?.value
                ?? sources.last(where: \.isProcessEnvironment)?.value
                ?? sources.last?.value ?? ""
            let isPath = name == "PATH"
            let hasActiveSource = sources.contains { $0.isProcessEnvironment || $0.isEnabled }
            return EnvironmentVariable(
                name: name,
                effectiveValue: effective,
                sources: sources,
                managedByApp: sources.contains(where: \.isManaged),
                variableType: isPath ? .path : .normal,
                status: hasActiveSource ? status(for: effective, isPath: isPath) : .disabled
            )
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        if updatesEnvironmentStore {
            let activeValues = values.filter { variable in
                variable.sources.contains { $0.isProcessEnvironment || $0.isEnabled }
            }
            var environment = Dictionary(uniqueKeysWithValues: activeValues.map { ($0.name, $0.effectiveValue) })
            if let path = inherited["PATH"] { environment["PATH"] = path }
            AppEnvironmentStore.shared.replaceOverrides(with: environment)
        }
        return values
    }

    func getEnvironmentVariable(_ name: String) -> EnvironmentVariable? {
        listEnvironmentVariables().first { $0.name == name }
    }

    private func inherit(_ parsed: ParsedShellEnvironment, into environment: inout [String: String]) {
        for definition in parsed.definitions where definition.isEnabled { environment[definition.name] = definition.value }
        for definition in parsed.definitions where definition.isEnabled && definition.isExportedToPath {
            environment["PATH"] = prependingPath(definition.value, to: environment["PATH"] ?? "")
        }
    }

    func copyNames(for names: Set<String>) -> [String: String] {
        var reserved = declaredNames.union(names)
        var copies: [String: String] = [:]
        for name in names.sorted() {
            let base = name + "_COPY"
            var candidate = base, suffix = 2
            while !reserved.insert(candidate).inserted {
                candidate = "\(base)_\(suffix)"
                suffix += 1
            }
            copies[name] = candidate
        }
        return copies
    }

    /// Copy the values as literals into the same source. Only names appear in batch feedback.
    func duplicateDeclarations(_ copies: [String: String], in requestedURL: URL) throws -> [String: String] {
        try Self.writeLock.withLock {
            let url = try validatedWritableURL(requestedURL)
            var environment = processEnvironment
            for source in shellConfigURLs.prefix(while: { $0.standardizedFileURL != requestedURL.standardizedFileURL }) {
                if let text = try? read(source) {
                    let parsed = ShellEnvironmentParser.parse(text, inheritedEnvironment: environment)
                    inherit(parsed, into: &environment)
                }
            }
            let original = try read(url)
            let parsed = ShellEnvironmentParser.parse(original, inheritedEnvironment: environment)
            let byName = Dictionary(grouping: parsed.definitions, by: \.name)
            var occupied = parsed.declaredNames.union(processEnvironment.keys)
            var additions: [String] = [], skipped: [String: String] = [:]
            var pathExports: [(name: String, enabled: Bool)] = []
            for (name, copy) in copies.sorted(by: { $0.key < $1.key }) {
                guard Self.isValidVariableName(copy) else { throw EnvironmentServiceError.invalidVariableName }
                guard let definitions = byName[name] else {
                    skipped[name] = "\(name) 在 ~/\(requestedURL.lastPathComponent) 中的声明已移除。"
                    continue
                }
                guard occupied.insert(copy).inserted else {
                    skipped[name] = "\(copy) 已存在，已跳过 ~/\(requestedURL.lastPathComponent) 中的 \(name)。"
                    continue
                }
                var copiedLines = Set<Int>()
                for definition in definitions where copiedLines.insert(definition.assignmentLineIndex).inserted {
                    let prefix = definition.isEnabled ? "" : ShellEnvironmentParser.disabledPrefix
                    additions.append("\(prefix)export \(copy)=\(ShellEnvironmentParser.escapeValue(definition.value))")
                }
                if definitions.contains(where: \.isExportedToPath) {
                    pathExports.append((copy, definitions.contains(where: \.isEnabled)))
                }
            }
            guard !additions.isEmpty else { return skipped }
            var lines = updatingManagedBlock(in: parsed.lines, adding: additions)
            for path in pathExports {
                lines = updatingPathExport(in: lines, name: path.name, enabled: path.enabled, remembersDisabledState: !path.enabled)
            }
            try write(lines.joined(separator: parsed.newline), to: url, replacing: original)
            if updatesEnvironmentStore {
                for (name, copy) in copies where skipped[name] == nil { AppEnvironmentStore.shared.restore(copy) }
            }
            return skipped
        }
    }

    @discardableResult
    func createEnvironmentVariable(
        name: String,
        value: String,
        destination: URL? = nil,
        exportToPath: Bool = false
    ) throws -> EnvironmentVariable {
        try updateEnvironmentVariable(name: name, value: value, destination: destination, exportToPath: exportToPath)
    }

    func writePreview(existing: EnvironmentVariable?, destination: URL?) -> EnvironmentWritePreview {
        let definitions = existing?.sources.filter { $0.fileURL != nil } ?? []
        let active = definitions.filter(\.isEnabled).compactMap(\.fileURL)
        let target = destination ?? active.last ?? homeDirectory.appending(path: ".zprofile")
        let effective = shellConfigURLs.last { active.contains($0) || $0 == target } ?? target
        return EnvironmentWritePreview(target: target, definitions: definitions, effectiveFile: effective)
    }

    /// Only return a literal command for one recognized source. Saving never sends input to a terminal.
    func reloadCommand(for url: URL) -> String? {
        guard url.isFileURL, shellConfigURLs.contains(url), let source = try? validatedWritableURL(url),
              (try? source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              fileManager.isReadableFile(atPath: source.path) else { return nil }
        return "source ~/" + url.lastPathComponent
    }

    @discardableResult
    func updateEnvironmentVariable(
        name: String,
        value: String,
        destination: URL? = nil,
        exportToPath: Bool? = nil,
        expected: EnvironmentWritePreview? = nil
    ) throws -> EnvironmentVariable {
        guard Self.isValidVariableName(name) else { throw EnvironmentServiceError.invalidVariableName }
        let target = try Self.writeLock.withLock {
            let preview = writePreview(existing: getEnvironmentVariable(name), destination: destination)
            if let expected, expected != preview { throw EnvironmentServiceError.changedSource }
            let target = try validatedWritableURL(preview.target)
            let content = try readIfPresent(target)
            try write(upserting(name: name, value: value, exportToPath: exportToPath, in: content), to: target, replacing: content)
            return target
        }
        if updatesEnvironmentStore { AppEnvironmentStore.shared.restore(name) }
        guard let variable = getEnvironmentVariable(name) else { throw EnvironmentServiceError.invalidConfiguration(target) }
        return variable
    }

    private func upserting(name: String, value: String, exportToPath: Bool?, in content: String) throws -> String {
        let parsed = ShellEnvironmentParser.parse(content, inheritedEnvironment: processEnvironment)
        var lines = parsed.lines
        let matches = parsed.definitions.filter { $0.name == name && $0.isEnabled }
        let keepsPathExport = name != "PATH"
            && (exportToPath ?? parsed.definitions.contains { $0.name == name && $0.isExportedToPath })
        if parsed.definitions.contains(where: { $0.name == name && !$0.isEnabled }), matches.isEmpty {
            throw EnvironmentServiceError.disabledSource
        }

        if let first = matches.first {
            lines[first.assignmentLineIndex] = "export \(name)=\(ShellEnvironmentParser.escapeValue(value))"
            for index in Set(matches.map(\.assignmentLineIndex)).subtracting([first.assignmentLineIndex]).sorted(by: >) {
                lines.remove(at: index)
            }
        } else {
            lines = updatingManagedBlock(in: lines, adding: ["export \(name)=\(ShellEnvironmentParser.escapeValue(value))"])
        }
        lines = updatingPathExport(in: lines, name: name, enabled: keepsPathExport)

        return lines.joined(separator: parsed.newline)
    }

    /// One validation and atomic replacement per source, shared by the single and multiple selection commands.
    func change(_ change: EnvironmentBatchChange, names: Set<String>, in requestedURL: URL) throws {
        Self.writeLock.lock()
        defer { Self.writeLock.unlock() }
        let url = try validatedWritableURL(requestedURL)
        let original = try read(url)
        let parsed = ShellEnvironmentParser.parse(original, inheritedEnvironment: processEnvironment)
        let matches = parsed.definitions.filter { names.contains($0.name) && (change == .delete || $0.isEnabled == (change == .disable)) }
        var lines = parsed.lines
        var removals = Set<Int>()
        var assignments = Set<Int>()
        for definition in matches {
            let index = definition.assignmentLineIndex
            if assignments.insert(index).inserted {
                switch change {
                case .delete: removals.insert(index)
                case .disable: lines[index] = ShellEnvironmentParser.disabledPrefix + lines[index]
                case .enable: lines[index] = restoringDisabledLine(lines[index])
                }
            }
            if change != .enable, let export = definition.exportLineIndex {
                lines[export] = removingName(definition.name, fromStandaloneExport: lines[export])
            }
        }
        for index in removals.sorted(by: >) { lines.remove(at: index) }
        let paths = Set(matches.filter(\.isExportedToPath).map(\.name))
        for name in paths.sorted() {
            lines = updatingPathExport(in: lines, name: name, enabled: change == .enable, remembersDisabledState: change == .disable)
        }
        if change == .delete { lines = removingEmptyManagedBlock(from: lines) }
        let updated = lines.joined(separator: parsed.newline)
        if updated != original { try write(updated, to: url, replacing: original) }
        if change == .enable, updatesEnvironmentStore { names.forEach(AppEnvironmentStore.shared.restore) }
    }

    func importDeclarations(_ declarations: [(name: String, value: String)], to requestedURL: URL) throws {
        Self.writeLock.lock()
        defer { Self.writeLock.unlock() }
        let url = try validatedWritableURL(requestedURL)
        let original = try readIfPresent(url)
        let parsed = ShellEnvironmentParser.parse(original, inheritedEnvironment: processEnvironment)
        let existing = Dictionary(grouping: parsed.definitions, by: \.name)
        var lines = parsed.lines
        var redundant = Set<Int>(), seen = Set<String>(), newLines: [String] = []
        for (name, value) in declarations {
            guard Self.isValidVariableName(name), seen.insert(name).inserted else { throw EnvironmentServiceError.invalidVariableName }
            let definition = "export \(name)=\(ShellEnvironmentParser.escapeValue(value))"
            if let entries = existing[name] {
                let active = Set(entries.filter(\.isEnabled).map(\.assignmentLineIndex)).sorted()
                guard let first = active.first else { throw EnvironmentServiceError.disabledSource }
                lines[first] = definition
                redundant.formUnion(active.dropFirst())
            } else { newLines.append(definition) }
        }
        lines = lines.enumerated().compactMap { redundant.contains($0.offset) ? nil : $0.element }
        if !newLines.isEmpty { lines = updatingManagedBlock(in: lines, adding: newLines) }
        try write(lines.joined(separator: parsed.newline), to: url, replacing: original)
        if updatesEnvironmentStore { seen.forEach(AppEnvironmentStore.shared.restore) }
    }

    func deleteEnvironmentVariable(name: String, from sourceURLs: [URL]? = nil) throws {
        let urls = sourceURLs ?? getEnvironmentVariable(name)?.sources.compactMap(\.fileURL) ?? []
        guard !urls.isEmpty else { throw EnvironmentServiceError.sourceNotFound }
        for url in Set(urls) { try change(.delete, names: [name], in: url) }
        _ = reloadEnvironment()
    }

    func disableEnvironmentVariable(name: String, in url: URL) throws {
        guard getEnvironmentVariable(name)?.sources.contains(where: { $0.fileURL == url && $0.isEnabled }) == true else {
            _ = try validatedWritableURL(url); throw EnvironmentServiceError.sourceNotFound
        }
        try change(.disable, names: [name], in: url)
        _ = reloadEnvironment()
    }

    func enableEnvironmentVariable(name: String, in url: URL) throws {
        guard getEnvironmentVariable(name)?.sources.contains(where: { $0.fileURL == url && !$0.isEnabled }) == true else {
            _ = try validatedWritableURL(url); throw EnvironmentServiceError.sourceNotFound
        }
        try change(.enable, names: [name], in: url)
        _ = reloadEnvironment()
    }

    @discardableResult
    func reloadEnvironment() -> [EnvironmentVariable] {
        listEnvironmentVariables()
    }

    func listPathEntries() -> [EnvironmentPathEntry] {
        let value = getEnvironmentVariable("PATH")?.effectiveValue ?? processEnvironment["PATH"] ?? ""
        return pathEntries(from: value)
    }

    func pathEntries(from value: String) -> [EnvironmentPathEntry] {
        var seen = Set<String>()
        return value.split(separator: ":", omittingEmptySubsequences: true).compactMap { part in
            let path = String(part)
            let normalized = normalizePath(path)
            guard seen.insert(normalized).inserted else { return nil }
            var isDirectory: ObjCBool = false
            let exists = fileManager.fileExists(atPath: expandedPath(path), isDirectory: &isDirectory) && isDirectory.boolValue
            return EnvironmentPathEntry(path: path, exists: exists)
        }
    }

    func addPathEntry(_ path: String, to entries: [EnvironmentPathEntry]) throws -> [EnvironmentPathEntry] {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return entries }
        let normalized = normalizePath(trimmed)
        guard !entries.contains(where: { normalizePath($0.path) == normalized }) else {
            throw EnvironmentServiceError.duplicatePath
        }
        var result = entries
        var isDirectory: ObjCBool = false
        let exists = fileManager.fileExists(atPath: expandedPath(trimmed), isDirectory: &isDirectory) && isDirectory.boolValue
        result.append(EnvironmentPathEntry(path: trimmed, exists: exists))
        return result
    }

    func savePathEntries(_ entries: [EnvironmentPathEntry], destination: URL? = nil, expected: EnvironmentWritePreview? = nil) throws {
        var seen = Set<String>()
        let paths = entries.map(\.path).filter { seen.insert(normalizePath($0)).inserted }
        _ = try updateEnvironmentVariable(name: "PATH", value: paths.joined(separator: ":"), destination: destination, expected: expected)
    }

    var shellConfigURLs: [URL] {
        Self.supportedFileNames.map { homeDirectory.appending(path: $0) }
    }

    private func read(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        guard let value = String(data: data, encoding: .utf8) else {
            throw EnvironmentServiceError.unsupportedEncoding(url)
        }
        return value
    }

    private func readIfPresent(_ url: URL) throws -> String {
        fileManager.fileExists(atPath: url.path) ? try read(url) : ""
    }

    private func write(_ content: String, to url: URL, replacing expected: String? = nil) throws {
        let data = Data(content.utf8)
        let validationURL = fileManager.temporaryDirectory.appending(path: "inchspace-env-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: validationURL) }
        try data.write(to: validationURL, options: .atomic)
        guard let validated = try? read(validationURL), validated == content else {
            throw EnvironmentServiceError.invalidConfiguration(url)
        }
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let expected, try !readIfPresent(url).utf8.elementsEqual(expected.utf8) { throw EnvironmentServiceError.changedSource }
        try data.write(to: url, options: .atomic)
    }

    private func updatingManagedBlock(in originalLines: [String], adding definitions: [String]) -> [String] {
        var lines = originalLines
        if lines.count == 1, lines[0].isEmpty { lines = [] }
        if let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == Self.managedStartMarker }),
           let end = lines[(start + 1)...].firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == Self.managedEndMarker }) {
            lines.insert(contentsOf: definitions, at: end)
        } else {
            if let last = lines.last, !last.isEmpty { lines.append("") }
            lines += [Self.managedStartMarker] + definitions + [Self.managedEndMarker, ""]
        }
        return lines
    }

    private func removingEmptyManagedBlock(from originalLines: [String]) -> [String] {
        var lines = originalLines
        guard let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == Self.managedStartMarker }),
              let end = lines[(start + 1)...].firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == Self.managedEndMarker }) else { return lines }
        let body = lines[(start + 1)..<end].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if body.isEmpty { lines.removeSubrange(start...end) }
        return lines
    }

    private func status(for value: String, isPath: Bool) -> EnvironmentVariableStatus {
        guard !value.isEmpty else { return .unavailable }
        if isPath { return .valid }
        guard value.hasPrefix("/") || value.hasPrefix("~/") else { return .valid }
        var directory: ObjCBool = false
        return fileManager.fileExists(atPath: expandedPath(value), isDirectory: &directory) && directory.boolValue
            ? .valid : .missingDirectory
    }

    private func expandedPath(_ path: String) -> String {
        if path == "~" { return homeDirectory.path }
        if path.hasPrefix("~/") { return homeDirectory.path + String(path.dropFirst()) }
        return path
    }

    private func normalizePath(_ path: String) -> String {
        var value = expandedPath(path).trimmingCharacters(in: .whitespacesAndNewlines)
        while value.count > 1, value.hasSuffix("/") { value.removeLast() }
        return URL(fileURLWithPath: value).standardizedFileURL.path
    }

    private func prependingPath(_ entry: String, to path: String) -> String {
        let normalized = normalizePath(entry)
        let existing = path.split(separator: ":", omittingEmptySubsequences: true).map(String.init)
        guard !existing.contains(where: { normalizePath($0) == normalized }) else { return path }
        return path.isEmpty ? entry : "\(entry):\(path)"
    }

    private func updatingPathExport(
        in originalLines: [String],
        name: String,
        enabled: Bool,
        remembersDisabledState: Bool = false
    ) -> [String] {
        var lines = removingPathExport(from: originalLines, name: name)
        if remembersDisabledState {
            if let last = lines.last, !last.isEmpty { lines.append("") }
            lines.append(ShellEnvironmentParser.disabledPathPrefix + name)
            return lines
        }
        guard enabled else { return lines }
        if let last = lines.last, !last.isEmpty { lines.append("") }
        lines += pathExportBlock(name: name)
        return lines
    }

    private func removingPathExport(from originalLines: [String], name: String) -> [String] {
        var lines = originalLines
        let startMarker = "\(ShellEnvironmentParser.pathStartPrefix)\(name)\(ShellEnvironmentParser.pathStartSuffix)"
        let endMarker = "# <<< inchspace PATH: \(name) <<<"
        while let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == startMarker }) {
            if let end = lines[start...].firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == endMarker }) {
                lines.removeSubrange(start...end)
            } else {
                lines.remove(at: start)
            }
        }
        let disabledMarker = ShellEnvironmentParser.disabledPathPrefix + name
        lines.removeAll { $0.trimmingCharacters(in: .whitespaces) == disabledMarker }
        while lines.count > 1, lines.last?.isEmpty == true, lines.dropLast().last?.isEmpty == true { lines.removeLast() }
        return lines
    }

    private func pathExportBlock(name: String) -> [String] {
        [
            "\(ShellEnvironmentParser.pathStartPrefix)\(name)\(ShellEnvironmentParser.pathStartSuffix)",
            "if [ -n \"${\(name):-}\" ]; then",
            "    case \":${PATH:-}:\" in",
            "        *\":${\(name)}:\"*) ;;",
            "        *) export PATH=\"${\(name)}${PATH:+:${PATH}}\" ;;",
            "    esac",
            "fi",
            "# <<< inchspace PATH: \(name) <<<",
            "",
        ]
    }

    private func validatedWritableURL(_ requestedURL: URL) throws -> URL {
        let requested = requestedURL.standardizedFileURL
        let allowed = Set(shellConfigURLs.map { $0.standardizedFileURL.path })
        guard allowed.contains(requested.path) else { throw EnvironmentServiceError.unsafeConfiguration(requestedURL) }
        guard fileManager.fileExists(atPath: requested.path) else { return requested }
        let resolved = requested.resolvingSymlinksInPath().standardizedFileURL
        let resolvedHome = homeDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolved.path == resolvedHome || resolved.path.hasPrefix(resolvedHome + "/") else {
            throw EnvironmentServiceError.unsafeConfiguration(requestedURL)
        }
        return resolved
    }

    private func restoringDisabledLine(_ line: String) -> String {
        guard let range = line.range(of: ShellEnvironmentParser.disabledPrefix) else { return line }
        let original = String(line[range.upperBound...])
        let trimmed = original.trimmingCharacters(in: .whitespaces)
        return trimmed.hasPrefix("export ") || trimmed.hasPrefix("export\t") ? original : "export \(trimmed)"
    }

    private func removingName(_ name: String, fromStandaloneExport line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("export ") || trimmed.hasPrefix("export\t"), !trimmed.contains("=") else { return line }
        let names = trimmed.dropFirst(6).split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            .filter { $0 != name }
        return names.isEmpty ? "" : "export \(names.joined(separator: " "))"
    }
}
