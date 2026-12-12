import AppKit
import Combine
import Foundation

@MainActor
final class EnvironmentVariableViewModel: ObservableObject {
    @Published private(set) var variables: [EnvironmentVariable] = []
    @Published private(set) var scanIssues: [EnvironmentScanIssue] = []
    @Published var searchText = ""
    @Published var sourceFilter: EnvironmentSourceFilter = .all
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

    let service: EnvironmentVariableService
    private let terminalManager: TerminalManager

    init(service: EnvironmentVariableService, terminalManager: TerminalManager) {
        self.service = service
        self.terminalManager = terminalManager
    }

    var filteredVariables: [EnvironmentVariable] {
        variables.filter { variable in
            let matchesSource = sources(for: variable).isEmpty == false
            guard matchesSource else { return false }
            guard !searchText.isEmpty else { return true }
            let displayedSources = sources(for: variable)
            return variable.name.localizedCaseInsensitiveContains(searchText)
                || displayedSources.contains { $0.value.localizedCaseInsensitiveContains(searchText) }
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
        case .process, .file: return sources(for: variable).last?.value ?? variable.effectiveValue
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

    func load() {
        defer { hasLoaded = true }
        isLoading = true
        variables = service.reloadEnvironment()
        scanIssues = service.scanIssues
        isLoading = false
    }

    func reload() {
        load()
        showToast("环境变量已重新加载")
    }

    func newVariable() {
        editingVariable = nil
        editingSource = nil
        showsEditor = true
    }

    func edit(_ variable: EnvironmentVariable, source: EnvironmentVariableSource) {
        guard source.fileURL != nil, source.isEnabled else { return }
        editingVariable = variable
        editingSource = source
        showsEditor = true
    }

    func open(_ variable: EnvironmentVariable) {
        selectedRowID = variable.id
        let pathSources = editableSources(for: variable).filter(\.isEnabled)
        if variable.variableType == .path, pathSources.count == 1 {
            pathSource = pathSources[0]
            showsPathManager = true
        } else {
            selectedVariable = variable
        }
    }

    func save(name: String, value: String, destination: URL?, exportToPath: Bool) {
        do {
            let variable = try service.updateEnvironmentVariable(
                name: name,
                value: value,
                destination: editingSource?.fileURL ?? destination,
                exportToPath: exportToPath
            )
            let savedURL = editingSource?.fileURL
                ?? destination
                ?? variable.sources.last(where: { !$0.isProcessEnvironment && $0.isEnabled })?.fileURL
            let sourced = savedURL.map(terminalManager.sourceEnvironmentFile) ?? false
            showsEditor = false
            load()
            showToast(sourced ? "\(name) 已保存并在当前终端重新加载" : "\(name) 已保存")
        } catch {
            presentedError = EnvironmentPresentedError(error)
        }
    }

    func editableSources(for variable: EnvironmentVariable) -> [EnvironmentVariableSource] {
        sources(for: variable).filter { $0.fileURL != nil }
    }

    func setEnabled(_ enabled: Bool, variable: EnvironmentVariable, source: EnvironmentVariableSource) {
        guard let url = source.fileURL else { return }
        do {
            if enabled { try service.enableEnvironmentVariable(name: variable.name, in: url) }
            else { try service.disableEnvironmentVariable(name: variable.name, in: url) }
            load()
            showToast("\(variable.name) 已\(enabled ? "启用" : "禁用")")
        } catch {
            presentedError = EnvironmentPresentedError(error)
        }
    }

    func delete(_ variable: EnvironmentVariable, sources: [URL]? = nil) {
        do {
            try service.deleteEnvironmentVariable(name: variable.name, from: sources)
            pendingDeletion = nil
            selectedVariable = nil
            load()
            showToast("\(variable.name) 已删除")
        } catch {
            presentedError = EnvironmentPresentedError(error)
        }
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
