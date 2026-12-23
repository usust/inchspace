import AppKit
import Combine
import Foundation

@MainActor
final class EnvironmentVariableViewModel: ObservableObject {
    struct Draft: Equatable {
        var value: String
        var exportToPath: Bool
    }
    // Keep drafts in this page's memory only. A name can have a definition in more than one file.
    @Published private(set) var drafts: [EnvironmentBatchDefinition: Draft] = [:]
    private var draftSources: [EnvironmentBatchDefinition: EnvironmentWritePreview] = [:]
    @Published private(set) var privateNames: Set<String>
    private var privateAliases: Set<String> = []
    private let defaults: UserDefaults
    private static let privateNamesKey = "environment.privateNames"
    @Published private(set) var variables: [EnvironmentVariable] = []
    @Published private(set) var scanIssues: [EnvironmentScanIssue] = []
    @Published var searchText = "" { didSet { if oldValue != searchText { invalidateReferences() } } }
    @Published var sourceFilter: EnvironmentSourceFilter = .all { didSet { if oldValue != sourceFilter { invalidateReferences() } } }
    @Published var selectedVariable: EnvironmentVariable?
    @Published var selectedRowID: String?
    @Published var editingVariable: EnvironmentVariable?
    @Published var editingSource: EnvironmentVariableSource?
    @Published var showsEditor = false
    @Published var showsPathManager = false
    @Published var pathSource: EnvironmentVariableSource?
    @Published var pendingDeletion: EnvironmentVariable?
    @Published var presentedError: EnvironmentPresentedError?
    @Published var toast: String?
    @Published private(set) var isLoading = false
    @Published private(set) var referenceLookup: EnvironmentReferenceLookup?
    @Published private(set) var referenceRevision = UUID()
    private var fileReferences = EnvironmentReferences()

    let service: EnvironmentVariableService
    @Published private(set) var lastWrittenFile: URL?

    init(service: EnvironmentVariableService, terminalManager: TerminalManager, defaults: UserDefaults = .standard) {
        self.service = service
        self.defaults = defaults
        privateNames = Set(defaults.stringArray(forKey: Self.privateNamesKey) ?? [])
    }

    static func looksSensitive(_ name: String) -> Bool {
        let key = name.uppercased().replacingOccurrences(of: "_", with: "")
        return ["TOKEN", "SECRET", "PASSWORD", "PASSWD", "PASSPHRASE", "APIKEY", "PRIVATEKEY", "ACCESSKEY", "CREDENTIAL"]
            .contains(where: key.contains)
    }

    func automaticallyPrivate(_ name: String) -> Bool { Self.looksSensitive(name) || privateAliases.contains(name) }
    func isPrivate(_ name: String) -> Bool { automaticallyPrivate(name) || privateNames.contains(name) }

    // Shell expansion can put a sensitive value in another variable with an ordinary name.
    private func refreshPrivateAliases() {
        let dependencies = service.dependentNames
        var visited = privateNames.union(dependencies.keys.filter(Self.looksSensitive))
        var pending = Array(visited)
        while let name = pending.popLast() {
            for next in dependencies[name] ?? [] where visited.insert(next).inserted { pending.append(next) }
        }
        privateAliases = visited.subtracting(privateNames)
    }

    func togglePrivate(_ name: String) {
        guard !automaticallyPrivate(name) else { return }
        if !privateNames.insert(name).inserted { privateNames.remove(name) }
        persistPrivateNames()
    }

    private func persistPrivateNames() {
        refreshPrivateAliases()
        defaults.set(privateNames.sorted(), forKey: Self.privateNamesKey)
    }

    func presentationValue(name: String, value: String, revealed: Bool = false) -> String {
        isPrivate(name) && !revealed ? "••••••••" : value
    }

    func updateDraft(_ draft: Draft?, name: String, source: EnvironmentVariableSource) {
        let id = EnvironmentBatchDefinition(name: name, file: source.fileURL)
        let original = Draft(value: source.value, exportToPath: source.isExportedToPath)
        if let draft, draft != original {
            if draftSources[id] == nil { draftSources[id] = writePreview(name: name, destination: source.fileURL) }
            drafts[id] = draft
        } else {
            draftSources[id] = nil
            drafts[id] = nil
        }
    }

    func draftNeedsReview(name: String, preview: EnvironmentWritePreview) -> Bool {
        let id = EnvironmentBatchDefinition(name: name, file: preview.target)
        guard let original = draftSources[id] else { return false }
        return original != preview
    }

    var filteredVariables: [EnvironmentVariable] {
        variables.filter { variable in
            let matchesSource = sources(for: variable).isEmpty == false
            guard matchesSource else { return false }
            guard !searchText.isEmpty else { return true }
            let displayedSources = sources(for: variable)
            return variable.name.localizedCaseInsensitiveContains(searchText)
                || (!isPrivate(variable.name) && displayedSources.contains { $0.value.localizedCaseInsensitiveContains(searchText) })
                || displayedSources.contains { $0.displayName.localizedCaseInsensitiveContains(searchText) }
        }
    }

    var sourceFilters: [EnvironmentSourceFilter] {
        [.all] + service.shellConfigURLs.map(EnvironmentSourceFilter.file)
    }

    func sources(for variable: EnvironmentVariable) -> [EnvironmentVariableSource] {
        switch sourceFilter {
        // The process environment contains implementation details injected by
        // macOS and Xcode. It is still used by the service as the inherited
        // environment, but it is not a user-managed configuration source.
        case .all: variable.sources.filter { !$0.isProcessEnvironment }
        case .process: variable.sources.filter(\.isProcessEnvironment)
        case let .file(url): variable.sources.filter { $0.fileURL?.standardizedFileURL == url.standardizedFileURL }
        }
    }

    func displayedValue(for variable: EnvironmentVariable) -> String {
        switch sourceFilter {
        case .all:
            if variable.variableType == .path { return variable.effectiveValue }
            let displayedSources = sources(for: variable)
            return displayedSources.last(where: \.isEnabled)?.value
                ?? displayedSources.last?.value
                ?? variable.effectiveValue
        case .process, .file:
            let displayed = sources(for: variable)
            return displayed.last(where: \.isEnabled)?.value ?? displayed.last?.value ?? variable.effectiveValue
        }
    }

    func displayedSourceSummary(for variable: EnvironmentVariable) -> String {
        switch sourceFilter {
        case .all: variable.sourceSummary
        case .process, .file: sources(for: variable).last?.displayName ?? variable.sourceSummary
        }
    }

    func displayedStatus(for variable: EnvironmentVariable) -> EnvironmentVariableStatus {
        let displayed = sources(for: variable)
        if !displayed.isEmpty, displayed.allSatisfy({ !$0.isEnabled }) { return .disabled }
        if !displayed.isEmpty, displayed.allSatisfy(\.isProcessEnvironment) { return .readOnly }
        if displayed.contains(where: { $0.isEnabled && $0.isExportedToPath }) { return .exportedToPath }
        return variable.status
    }

    @Published private(set) var hasLoaded = false

    var canOpenReferences: Bool {
        hasLoaded && !isLoading && referenceLookup == nil && !showsEditor && !showsPathManager && pendingDeletion == nil
    }

    func openReferences(for ids: Set<String>, revision: UUID) {
        guard canOpenReferences, revision == referenceRevision, ids.count == 1, let name = ids.first,
              let variable = filteredVariables.first(where: { $0.id == name }),
              sources(for: variable).contains(where: { $0.fileURL != nil && !$0.isProcessEnvironment }),
              EnvironmentVariableService.isValidVariableName(name) else { return }
        let lookup = EnvironmentReferenceLookup(name: name, snapshot: fileReferences)
        referenceRevision = lookup.id
        referenceLookup = lookup
    }

    func invalidateReferences() { referenceRevision = UUID() }

    func closeReferences(_ id: UUID) {
        guard referenceLookup?.id == id else { return }
        referenceLookup = nil
        invalidateReferences()
    }

    func load() {
        defer { hasLoaded = true }
        invalidateReferences()
        isLoading = true
        variables = service.reloadEnvironment()
        // Other service APIs also scan the files. Keep the graph for these exact rows.
        fileReferences = service.fileReferences
        refreshPrivateAliases()
        scanIssues = service.scanIssues
        isLoading = false
    }

    func reload() {
        load()
        showToast("环境变量已重新加载")
    }

    func newVariable() {
        guard referenceLookup == nil else { return }
        editingVariable = nil
        editingSource = nil
        showsEditor = true
    }

    func edit(_ variable: EnvironmentVariable, source: EnvironmentVariableSource) {
        guard referenceLookup == nil, source.fileURL != nil, source.isEnabled else { return }
        editingVariable = variable
        editingSource = source
        showsEditor = true
    }

    func open(_ variable: EnvironmentVariable) {
        guard referenceLookup == nil else { return }
        selectedRowID = variable.id
        let pathSources = editableSources(for: variable).filter(\.isEnabled)
        if variable.variableType == .path, pathSources.count == 1 {
            pathSource = pathSources[0]
            showsPathManager = true
        } else {
            selectedVariable = variable
        }
    }

    func save(name: String, value: String, destination: URL?, exportToPath: Bool, reviewed: EnvironmentWritePreview? = nil) {
        do {
            let preview = writePreview(name: name, destination: destination)
            if let reviewed {
                guard reviewed == preview else { throw EnvironmentServiceError.changedSource }
            } else if draftNeedsReview(name: name, preview: preview) { throw EnvironmentServiceError.changedSource }
            let variable = try service.updateEnvironmentVariable(
                name: name,
                value: value,
                destination: editingSource?.fileURL ?? destination,
                exportToPath: exportToPath,
                expected: preview
            )
            discardDrafts(named: name, in: [preview.target])
            presentedError = nil
            showsEditor = false
            didSave(name: variable.name, to: preview.target)
        } catch {
            presentedError = EnvironmentPresentedError(error)
        }
    }

    func didSave(name: String, to file: URL) {
        lastWrittenFile = file
        load()
        let effective = variables.first { $0.name == name }?.sources.last { $0.isEnabled && $0.fileURL != nil }?.fileURL
        if let effective, effective != file {
            showToast("已写入 ~/\(file.lastPathComponent)，寸空间中由 ~/\(effective.lastPathComponent) 覆盖。")
        } else { showToast("\(name) 已写入 ~/\(file.lastPathComponent)，已打开的终端需手动重载。") }
    }

    func writePreview(name: String, destination: URL?) -> EnvironmentWritePreview {
        let existing = editingVariable?.name == name && showsEditor ? editingVariable : variables.first { $0.name == name }
        return service.writePreview(existing: existing, destination: showsEditor ? editingSource?.fileURL ?? destination : destination)
    }

    func reloadFiles(for rows: [EnvironmentVariable]) -> [URL] {
        let targets: Set<URL>
        if !rows.isEmpty { targets = Set(rows.flatMap { sources(for: $0).filter(\.isEnabled).compactMap(\.fileURL) }) }
        else if case let .file(file) = sourceFilter { targets = [file] }
        else if let lastWrittenFile { targets = [lastWrittenFile] }
        else { targets = Set(variables.flatMap { sources(for: $0).filter(\.isEnabled).compactMap(\.fileURL) }) }
        return service.shellConfigURLs.filter { targets.contains($0) }
    }

    func copyReload(for file: URL) {
        guard let command = service.reloadCommand(for: file) else { presentedError = EnvironmentPresentedError(EnvironmentServiceError.changedSource); return }
        copy(command)
    }

    func editableSources(for variable: EnvironmentVariable) -> [EnvironmentVariableSource] {
        sources(for: variable).filter { $0.fileURL != nil }
    }

    /// Destructive changes are per file, even when the variable appears more than once in one file.
    func deletionFiles(for variable: EnvironmentVariable) -> [URL] {
        let files = Set(editableSources(for: variable).compactMap(\.fileURL))
        return service.shellConfigURLs.filter(files.contains)
    }

    func setEnabled(_ enabled: Bool, variable: EnvironmentVariable, source: EnvironmentVariableSource) {
        guard referenceLookup == nil, let url = source.fileURL else { return }
        do {
            if enabled { try service.enableEnvironmentVariable(name: variable.name, in: url) }
            else { try service.disableEnvironmentVariable(name: variable.name, in: url) }
            load()
            showToast("\(variable.name) 已\(enabled ? "启用" : "禁用")")
        } catch {
            presentedError = EnvironmentPresentedError(error)
        }
    }

    func delete(_ variable: EnvironmentVariable, sources: [URL]) {
        do {
            guard !sources.isEmpty, Set(sources).isSubset(of: deletionFiles(for: variable)) else { throw EnvironmentServiceError.changedSource }
            try service.deleteEnvironmentVariable(name: variable.name, from: sources)
            discardDrafts(named: variable.name, in: sources)
            presentedError = nil
            pendingDeletion = nil
            selectedVariable = nil
            load()
            showToast("\(variable.name) 已删除")
        } catch {
            presentedError = EnvironmentPresentedError(error)
        }
    }

    func discardDrafts(named name: String, in files: [URL]?) {
        drafts = drafts.filter { key, _ in
            guard key.name == name else { return true }
            guard let file = key.file, let files else { return false }
            return !files.contains(file)
        }
        draftSources = draftSources.filter { drafts[$0.key] != nil }
    }

    func definitions(for ids: Set<String>, change: EnvironmentBatchChange) -> [EnvironmentBatchDefinition] {
        let definitions = filteredVariables.filter { ids.contains($0.name) }.flatMap { variable in
            editableSources(for: variable).compactMap { source -> EnvironmentBatchDefinition? in
                guard let file = source.fileURL, change == .delete || source.isEnabled == (change == .disable) else { return nil }
                return EnvironmentBatchDefinition(name: variable.name, file: file)
            }
        }
        return Array(Set(definitions)).sorted { ($0.file?.path ?? "", $0.name) < ($1.file?.path ?? "", $1.name) }
    }

    func change(_ action: EnvironmentBatchChange, definitions: [EnvironmentBatchDefinition]) async throws {
        guard let file = definitions.first?.file, definitions.allSatisfy({ $0.file == file }) else { throw EnvironmentServiceError.sourceNotFound }
        let worker = service.worker(), names = Set(definitions.map(\.name))
        try await Task.detached { try worker().change(action, names: names, in: file) }.value
    }

    func copyDefinitions(for rows: [EnvironmentVariable]) -> [EnvironmentBatchDefinition] {
        rows.flatMap { variable in
            let files = Set(editableSources(for: variable).compactMap(\.fileURL))
            if files.isEmpty { return [EnvironmentBatchDefinition(name: variable.name, file: nil)] }
            return files.map { EnvironmentBatchDefinition(name: variable.name, file: $0) }
        }
    }

    func duplicate(_ group: [EnvironmentBatchDefinition], names: [String: String]) async throws -> [EnvironmentBatchDefinition: AppBatchOutcome] {
        guard let file = group.first?.file else {
            return Dictionary(uniqueKeysWithValues: group.map { ($0, .skipped("\($0.name) 的当前 App 来源只读，已跳过。")) })
        }
        guard group.allSatisfy({ $0.file == file }) else { throw EnvironmentServiceError.sourceNotFound }
        let requested = Set(group.map(\.name)), worker = service.worker()
        let copies = names.filter { requested.contains($0.key) }
        let skipped = try await Task.detached { try worker().duplicateDeclarations(copies, in: file) }.value
        let protectedCopies = copies.compactMap { source, copy in
            skipped[source] == nil && isPrivate(source) && !isPrivate(copy) ? copy : nil
        }
        if !protectedCopies.isEmpty {
            privateNames.formUnion(protectedCopies)
            persistPrivateNames()
        }
        return Dictionary(uniqueKeysWithValues: group.compactMap { item in skipped[item.name].map { (item, .skipped($0)) } })
    }

    func export(_ variables: [EnvironmentVariable], shell: Bool) -> String {
        variables.map { variable in
            (shell ? "export " : "") + variable.name + "=" + ShellEnvironmentParser.escapeValue(displayedValue(for: variable))
        }.joined(separator: "\n")
    }

    func importValues(_ declarations: [(name: String, value: String)], to url: URL) async throws {
        let worker = service.worker()
        try await Task.detached { try worker().importDeclarations(declarations, to: url) }.value
        load()
    }

    func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        showToast("已复制")
    }

    func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func showToast(_ message: String) {
        toast = message
        Task {
            try? await Task.sleep(for: .seconds(2.2))
            if toast == message { toast = nil }
        }
    }
}

struct EnvironmentPresentedError: Identifiable {
    let id = UUID()
    let title: String
    let message: String

    init(_ error: Error, title: String = "操作失败") {
        self.title = title
        message = error.localizedDescription
    }
}
