import AppKit
import SwiftUI

struct EnvironmentVariableView: WorkspacePage {
    @StateObject private var model: EnvironmentVariableViewModel
    @State private var searchRequest = 0
    @State private var revealedName: String?
    @SceneSelection<String>("environment.selection") private var selection
    @FocusState private var listFocused: Bool
    @StateObject private var batch = AppBatchOperation<EnvironmentBatchDefinition>()
    @State private var pendingDefinitions: [EnvironmentBatchDefinition] = []
    @State private var remaining: Set<EnvironmentBatchDefinition> = []
    @State private var pendingImport: [(name: String, value: String)] = []
    @State private var preparingImport = false
    @State private var importTarget: URL?
    @SceneStorage("environment.search") private var search = ""
    @SceneStorage("environment.source") private var sourceID = "all"
    @SceneStorage("environment.inspector") private var showsInspector = false
    @SceneStorage("environment.columns") private var columns = TableColumnCustomization<EnvironmentVariableRow>()
    @State private var sortOrder = [KeyPathComparator(\EnvironmentVariableRow.id)]
    private var selectedRows: [EnvironmentVariable] {
        let ids = selection
        return model.filteredVariables.filter { ids.contains($0.id) }
    }
    private var selected: EnvironmentVariable? { selection.count == 1 ? selectedRows.first : nil }
    private var showingReferences: Bool { model.referenceLookup != nil }
    private var canOpenReferences: Bool {
        model.canOpenReferences && !batch.running && !preparingImport && pendingImport.isEmpty && pendingDefinitions.isEmpty
    }
    private var referenceSheet: Binding<EnvironmentReferenceLookup?> {
        let id = model.referenceLookup?.id
        return Binding(get: { model.referenceLookup }, set: { if $0 == nil, let id { model.closeReferences(id) } })
    }
    private var hasSheet: Bool {
        showingReferences || newEditorPresented.wrappedValue || model.showsPathManager || !pendingImport.isEmpty
            || !pendingDefinitions.isEmpty || model.pendingDeletion != nil
    }
    private var importURL: URL { importTarget ?? model.service.homeDirectory.appending(path: ".zprofile") }
    private var newEditorPresented: Binding<Bool> {
        Binding(get: { model.showsEditor && model.editingVariable == nil }, set: { if !$0 { model.showsEditor = false } })
    }

    init(service: EnvironmentVariableService, terminalManager: TerminalManager) {
        _model = StateObject(wrappedValue: EnvironmentVariableViewModel(
            service: service,
            terminalManager: terminalManager
        ))
    }

    var pageContent: some View {
        let revision = model.referenceRevision
        AppPage(.browser) {
            VStack(spacing: 0) {
                if let issue = model.scanIssues.first {
                    AppBanner("\(issue.fileURL.lastPathComponent) 读取失败：\(issue.message)", severity: .warning, retry: model.reload)
                }
                if !model.showsEditor, let error = model.presentedError { AppBanner(error.message, severity: .error, retry: { model.presentedError = nil; model.reload() }) }
                if let toast = model.toast { AppBanner(toast, severity: .success) }
                filters.frame(maxWidth: .infinity, alignment: .leading).padding(AppTokens.rowGap)
                Divider()
                variableTable
                Divider()
                AppBatchFeedback(operation: batch)
                if selection.isEmpty {
                    Text("显示 \(model.filteredVariables.count) / 共 \(model.variables.filter { $0.sources.contains { !$0.isProcessEnvironment } }.count)")
                        .monospacedDigit().font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(AppTokens.rowGap)
                } else {
                    AppBatchBar(count: selection.count, clear: { selection.removeAll() }) {
                        AppCopyButton("复制 export 行") { model.export(selectedRows, shell: true) }
                        Menu("变量操作") { if let selected { contextMenu(for: selected, ids: selection) }; groupActions(selectedRows) }
                    }.disabled(batch.running)
                }
            }
        }
        .appInspector(isPresented: $showsInspector, storageKey: "environment.inspectorWidth", selectionKey: selection) { inspector }
        .appWindowToolbar(.environmentVariables, subtitle: "Shell 配置与 PATH") { toolbarActions }
        .disabled(showingReferences)
        .appCommands {
            if canOpenReferences, let name = selected?.name {
                AppCommand("查看引用关系…") {
                    guard selection == [name] else { return }
                    openReferences([name], revision: revision)
                }
            }
            if !showingReferences, !selection.isEmpty {
                AppCommand("为所选 \(selection.count) 个变量创建副本", key: "d") { duplicate(selectedRows) }
                AppCommand("复制 \(selection.count) 个变量为 export 行") {
                    guard !showingReferences else { return }
                    model.copy(model.export(selectedRows, shell: true))
                }
                AppCommand("删除所选 \(selection.count) 个变量…") { requestDeletion(selection) }
                AppCommand("启用所选 \(selection.count) 个变量") { execute(.enable, ids: selection) }
                AppCommand("禁用所选 \(selection.count) 个变量") { execute(.disable, ids: selection) }
            }
            if !showingReferences {
                AppCommand("从剪贴板导入变量…") { prepareImport(file: false) }
                AppCommand("从 .env 文件导入…") { prepareImport(file: true) }
                AppCommand("新建变量", key: "n", action: model.newVariable)
                AppCommand("搜索变量", key: "f") { if !showingReferences { searchRequest += 1 } }
                AppCommand("重新加载", key: "r") { if !showingReferences { model.reload() } }
                AppCommand("显示或隐藏检查器", key: "i", modifiers: [.command, .option]) { if !showingReferences { showsInspector.toggle() } }
                if let file = reloadFiles.first, reloadFiles.count == 1 {
                    AppCommand("复制重新加载命令 · ~/\(file.lastPathComponent)") { if !showingReferences { model.copyReload(for: file) } }
                }
            }
        }
        .task {
            model.searchText = search
            model.sourceFilter = model.sourceFilters.first { $0.id == sourceID } ?? .all
            model.load()
        }
        .onChange(of: model.searchText) { _, value in search = value }
        .onChange(of: model.sourceFilter) { _, value in sourceID = value.id; revealedName = nil; model.showsEditor = false }
        .onChange(of: selection) { _, _ in
            model.invalidateReferences()
            revealedName = nil
            if model.editingVariable?.id != selected?.id, model.editingVariable != nil { model.showsEditor = false }
        }
        .onChange(of: showsInspector) { _, visible in if !visible { revealedName = nil } }
        .onChange(of: model.variables) { _, _ in revealedName = nil }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in revealedName = nil }
        .onDisappear {
            revealedName = nil
            if let id = model.referenceLookup?.id { model.closeReferences(id) }
        }
        .task(id: revealedName) {
            guard revealedName != nil else { return }
            do { try await Task.sleep(for: .seconds(15)); revealedName = nil } catch { }
        }
        .preference(key: UnsavedInlineEdits.self, value: !model.drafts.isEmpty)
        .preference(key: WorkspaceEditorPresented.self, value: hasSheet)
        .sheet(item: referenceSheet) { lookup in
            EnvironmentReferencesView(lookup: lookup, isCurrent: model.referenceRevision == lookup.id,
                                      close: { model.closeReferences(lookup.id) })
        }
        .sheet(isPresented: newEditorPresented) { environmentEditor }
        .sheet(isPresented: $model.showsPathManager) {
            if let source = model.pathSource {
                EnvironmentPathManagerView(service: model.service, source: source, isPrivate: model.isPrivate("PATH"),
                    preview: model.service.writePreview(existing: model.variables.first { $0.name == "PATH" }, destination: source.fileURL)) {
                    if let file = source.fileURL { model.didSave(name: "PATH", to: file) }
                }
            }
        }

        .sheet(isPresented: Binding(get: { !pendingImport.isEmpty }, set: { if !$0 { pendingImport = [] } })) { importSheet }
        .confirmationDialog("删除 \(Set(pendingDefinitions.map(\.name)).count) 个环境变量？", isPresented: Binding(get: { !pendingDefinitions.isEmpty }, set: { if !$0 { pendingDefinitions = [] } }), titleVisibility: .visible, presenting: pendingDefinitions) { definitions in
            Button("删除定义", role: .destructive) { run(.delete, definitions) }
            Button("取消", role: .cancel) {}
        } message: { definitions in
            Text(batchDeletionMessage(definitions))
        }
        .confirmationDialog(
            deletionTitle,
            isPresented: Binding(get: { model.pendingDeletion != nil }, set: { if !$0 { model.pendingDeletion = nil } }),
            titleVisibility: .visible
        ) {
            deletionActions
        } message: {
            Text(deletionMessage)
        }
    }

    private var errorBinding: Binding<EnvironmentPresentedError?> {
        Binding(get: { model.showsEditor ? model.presentedError : nil }, set: { model.presentedError = $0 })
    }

    private var environmentEditor: some View {
        EnvironmentEditorView(variable: model.editingVariable, source: model.editingSource,
                              model: model, onCancel: { model.showsEditor = false }) {
            model.save(name: $0, value: $1, destination: $2, exportToPath: $3, reviewed: $4)
        }
        .alert(item: errorBinding) { error in Alert(title: Text(error.title), message: Text(error.message), dismissButton: .default(Text("好"))) }
    }

    @ViewBuilder private var inspector: some View {
        if let selected {
            if model.showsEditor, model.editingVariable?.id == selected.id {
                environmentEditor.id(EnvironmentBatchDefinition(name: selected.name, file: model.editingSource?.fileURL))
            } else {
                Form {
                    Section(selected.name) {
                        LabeledContent("状态") {
                            AppStatusBadge(model.displayedStatus(for: selected).title, severity: model.displayedStatus(for: selected).severity)
                        }
                        let effective = selected.sources.last { !$0.isProcessEnvironment && $0.isEnabled }
                        if let effective {
                            LabeledContent("生效来源", value: effective.displayName)
                            LabeledContent("寸空间生效值") { valueText(selected.effectiveValue, name: selected.name) }
                        } else {
                            Text("配置文件中没有已启用的定义。").font(.callout).foregroundStyle(.secondary)
                        }
                        Text("同名变量按配置文件读取顺序由后覆盖前。外部终端以对应 Shell 的启动脚本为准。")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if model.isPrivate(selected.name) {
                            let visible = revealedName == selected.name
                            Button(visible ? "隐藏变量值" : "显示 15 秒", systemImage: visible ? "eye.slash" : "eye") {
                                revealedName = visible ? nil : selected.name
                            }
                        }
                    }
                    ForEach(model.sources(for: selected)) { source in
                        Section(source.displayName) {
                            LabeledContent("位置", value: source.line.map { "第 \($0) 行" } ?? "当前 App")
                            if !source.isEnabled { Text("已停用").foregroundStyle(.secondary) }
                            else if let latest = selected.sources.last(where: { !$0.isProcessEnvironment && $0.isEnabled }) {
                                if latest.id == source.id { Label("当前生效", systemImage: "checkmark.circle") }
                                else { Text("被 \(latest.displayName) 第 \(latest.line ?? 0) 行覆盖").foregroundStyle(.secondary) }
                            }
                            valueText(source.value, name: selected.name)
                            if model.drafts[EnvironmentBatchDefinition(name: selected.name, file: source.fileURL)] != nil {
                                Button("继续编辑草稿") { edit(selected, source: source) }.disabled(!source.isEnabled)
                                Button("放弃草稿", role: .destructive) { model.updateDraft(nil, name: selected.name, source: source) }
                            }
                            if let url = source.fileURL {
                                Button("在访达中显示") { model.reveal(url) }
                                Button("复制此文件的重载命令") { model.copyReload(for: url) }
                            }
                        }
                    }
                    Section("操作") { Menu("变量操作") { contextMenu(for: selected, ids: selection) } }
                }
                .formStyle(.grouped)
            }
        } else if selection.count > 1 {
            Form {
                Section("已选择 \(selection.count) 个变量") {
                    ForEach(Set(selectedRows.flatMap { model.editableSources(for: $0).map(\.displayName) }).sorted(), id: \.self) { source in Text(source) }
                }
            }.formStyle(.grouped)
        } else { AppEmptyState("请选择变量", symbol: "curlybraces", description: "在表格中选择一个变量以查看来源及当前值。") }
    }

    private func valueText(_ value: String, name: String) -> some View {
        Text(model.presentationValue(name: name, value: value, revealed: revealedName == name))
            .font(.callout.monospaced()).textSelection(.enabled)
    }

    private var reloadFiles: [URL] { model.reloadFiles(for: selectedRows) }

    @ViewBuilder
    private var toolbarActions: some View {
        Button("检查器", systemImage: "sidebar.right") { showsInspector.toggle() }
            .help("显示或隐藏变量详情")
        Menu {
            Button("从剪贴板导入变量…") { prepareImport(file: false) }
            Button("从 .env 文件导入…") { prepareImport(file: true) }
            Divider()
            Button("重新加载", systemImage: "arrow.clockwise") { model.reload() }
            if reloadFiles.count == 1, let file = reloadFiles.first {
                Button("复制重载命令 · ~/\(file.lastPathComponent)", systemImage: "doc.on.doc") { model.copyReload(for: file) }
            } else {
                Menu("复制重载命令") {
                    ForEach(reloadFiles, id: \.self) { file in
                        Button("~/\(file.lastPathComponent)") { model.copyReload(for: file) }
                    }
                }.disabled(reloadFiles.isEmpty)
            }
        } label: {
            Label("更多操作", systemImage: "ellipsis").labelStyle(.iconOnly)
        }
        .menuStyle(.button)
        .help("更多操作")
        Button("新建变量", systemImage: "plus") { model.newVariable() }.appPrimaryToolbarAction()
            .help("新建 Shell 环境变量")
    }

    private var filters: some View {
        HStack(spacing: AppTokens.rowGap) {
            LocalToolSearchField(prompt: "搜索名称、值或来源", text: $model.searchText, focusRequest: searchRequest)
            Picker("来源", selection: $model.sourceFilter) {
                ForEach(model.sourceFilters) { filter in Text(filter.title).tag(filter) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .help("按配置文件筛选")
            .frame(maxWidth: 180)
        }
    }

    private var variableTable: some View {
        let drafted = Set(model.drafts.keys.map(\.name))
        let rows = model.filteredVariables.map { variable in
            EnvironmentVariableRow(id: variable.id, value: displayValue(for: variable), source: model.displayedSourceSummary(for: variable), status: model.displayedStatus(for: variable).title, severity: model.displayedStatus(for: variable).severity)
        }.sorted(using: sortOrder)
        return Table(rows, selection: $selection, sortOrder: $sortOrder, columnCustomization: $columns) {
            TableColumn("名称", value: \.id) { row in
                HStack(spacing: 4) {
                    Text(row.id).font(.callout.monospaced()).lineLimit(1).help(row.id)
                    if drafted.contains(row.id) { Image(systemName: "pencil").accessibilityLabel("有草稿").help("有未保存的草稿") }
                }
            }.customizationID("name")
            TableColumn("值", value: \.value) { Text($0.value).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle).help($0.value) }.customizationID("value")
            TableColumn("来源", value: \.source) { Text($0.source).lineLimit(1).help($0.source) }.customizationID("source")
            TableColumn("状态", value: \.status) { row in
                AppStatusBadge(row.status, severity: row.severity)
            }.customizationID("status")
        }
        .appTable()
        .contextMenu(forSelectionType: String.self) { ids in
            let rows = model.filteredVariables.filter { ids.contains($0.id) }
            if ids.count == 1, let variable = rows.first {
                Button("查看详情") { selection = [variable.id]; showsInspector = true }
                contextMenu(for: variable, ids: ids)
            }
            if !rows.isEmpty { groupActions(rows) }
            else {
                Button("全选可见变量") { selection = Set(model.filteredVariables.map(\.id)) }
                Button("新建变量", action: model.newVariable)
                Button("重新加载", action: model.reload)
            }
        } primaryAction: { ids in if !showingReferences, ids.count == 1 { selection = ids; showsInspector = true } }
        .focused($listFocused)
        .onChange(of: batch.result) { _, result in if result != nil { listFocused = true } }
        .appSelection($selection, visible: rows.map(\.id), ready: model.hasLoaded, enabled: !showingReferences)
        .onKeyPress(.return) { guard !showingReferences, selected != nil else { return .ignored }; showsInspector = true; return .handled }
        .onDeleteCommand { requestDeletion(selection) }
        .overlay {
            if rows.isEmpty {
                if model.isLoading { ProgressView("正在读取 Shell 配置…") }
                else if !model.searchText.isEmpty || model.sourceFilter != .all {
                    AppEmptyState("没有匹配的环境变量", symbol: "magnifyingglass", description: "更改关键词或来源。", actionTitle: "清除筛选") {
                        model.searchText = ""
                        model.sourceFilter = .all
                    }
                } else { AppEmptyState("尚无环境变量", symbol: "curlybraces", description: "新建变量，或从文件中导入。", actionTitle: "新建变量", action: model.newVariable) }
            }
        }
    }

    private func edit(_ variable: EnvironmentVariable, source: EnvironmentVariableSource) {
        guard !showingReferences else { return }
        revealedName = nil
        selection = [variable.id]
        showsInspector = true
        model.edit(variable, source: source)
    }

    private func openReferences(_ ids: Set<String>, revision: UUID) {
        guard canOpenReferences, model.referenceRevision == revision else { return }
        revealedName = nil
        model.openReferences(for: ids, revision: revision)
    }

    @ViewBuilder
    private func contextMenu(for variable: EnvironmentVariable, ids: Set<String>) -> some View {
        let sources = model.editableSources(for: variable)
        if ids.count == 1, !sources.isEmpty {
            let revision = model.referenceRevision
            Button("查看引用关系…", systemImage: "arrow.triangle.branch") {
                openReferences(ids, revision: revision)
            }.disabled(!canOpenReferences)
        }
        if variable.variableType == .path {
            ForEach(sources.filter(\.isEnabled)) { source in
                Button("管理 PATH · \(source.displayName)") { model.pathSource = source; model.showsPathManager = true }
            }
        }
        if sources.count == 1, let source = sources.first {
            if source.isEnabled {
                Button("编辑", systemImage: "pencil") { edit(variable, source: source) }
                Button("禁用", systemImage: "pause.circle") { model.setEnabled(false, variable: variable, source: source) }
            } else {
                Button("启用", systemImage: "play.circle") { model.setEnabled(true, variable: variable, source: source) }
            }
        } else if sources.count > 1 {
            Menu("按来源操作", systemImage: "doc.on.doc") {
                ForEach(sources) { source in
                    Menu(source.displayName) {
                        if source.isEnabled {
                            Button("编辑", systemImage: "pencil") { edit(variable, source: source) }
                            Button("禁用", systemImage: "pause.circle") { model.setEnabled(false, variable: variable, source: source) }
                        } else {
                            Button("启用", systemImage: "play.circle") { model.setEnabled(true, variable: variable, source: source) }
                        }
                    }
                }
            }
        } else {
            Text("当前 App 来源为只读")
        }
        Divider()
        Button("复制变量名", systemImage: "doc.on.doc") { model.copy(variable.name) }
        Button("复制变量值", systemImage: "doc.on.doc") { model.copy(model.displayedValue(for: variable)) }
        if !model.automaticallyPrivate(variable.name) {
            Button(model.isPrivate(variable.name) ? "取消敏感标记" : "标记为敏感变量", systemImage: "eye.slash") {
                revealedName = nil
                model.togglePrivate(variable.name)
            }
        }
        if let source = sources.last?.fileURL {
            Button("在访达中显示来源", systemImage: "folder") { model.reveal(source) }
        }
        if !sources.isEmpty {
            Divider()
            Button("删除", role: .destructive) { model.pendingDeletion = variable }
        }
    }

    @ViewBuilder private func groupActions(_ rows: [EnvironmentVariable]) -> some View {
        let ids = Set(rows.map(\.id))
        Button("为所选 \(rows.count) 个变量创建副本", systemImage: "plus.square.on.square") { duplicate(rows) }.disabled(batch.running)
        AppCopyButton("复制为 export 行") { model.export(rows, shell: true) }
        Button("导出为 .env…") { export(rows, shell: false) }
        Button("导出为 export 行…") { export(rows, shell: true) }
        if rows.count > 1 {
            Button("在访达中显示来源") { NSWorkspace.shared.activateFileViewerSelecting(Array(Set(rows.flatMap { model.editableSources(for: $0).compactMap(\.fileURL) }))) }
            Button("启用 \(rows.count) 个变量") { execute(.enable, ids: ids) }
            Button("禁用 \(rows.count) 个变量") { execute(.disable, ids: ids) }
            Button("删除 \(rows.count) 个变量…", role: .destructive) { requestDeletion(ids) }
        }
    }

    private func requestDeletion(_ ids: Set<String>) {
        guard !showingReferences else { return }
        if ids.count == 1, let row = model.filteredVariables.first(where: { ids.contains($0.id) }) { model.pendingDeletion = row }
        else { pendingDefinitions = model.definitions(for: ids, change: .delete) }
    }

    private func batchDeletionMessage(_ definitions: [EnvironmentBatchDefinition]) -> String {
        let files = Set(definitions.compactMap { $0.file?.lastPathComponent })
        let summary = files.sorted().map { "~/" + $0 }.joined(separator: "、")
        return AppBatchConfirmation.message(names: Set(definitions.map(\.name)).sorted(), consequence: "将永久修改 \(summary)，无法撤销。")
    }

    private func execute(_ change: EnvironmentBatchChange, ids: Set<String>) {
        guard !showingReferences else { return }
        let definitions = model.definitions(for: ids, change: change)
        if definitions.isEmpty { model.showToast("所选变量已经处于目标状态"); return }
        run(change, definitions)
    }

    private func run(_ change: EnvironmentBatchChange, _ definitions: [EnvironmentBatchDefinition]) {
        guard !showingReferences, !batch.running else { return }
        let groups = sourceGroups(definitions)
        remaining = Set(definitions)
        let title = change == .delete ? "删除变量" : (change == .enable ? "启用变量" : "禁用变量")
        batch.run(groups: groups, title: title, operation: { group in try await model.change(change, definitions: group); return [:] }, completion: { completed in
            if change == .delete {
                for entry in completed { model.discardDrafts(named: entry.name, in: entry.file.map { [$0] }) }
            }
            remaining.subtract(completed)
            selection.subtract(Set(completed.map(\.name)).subtracting(remaining.map(\.name)))
            model.load()
        })
    }

    private func sourceGroups(_ definitions: [EnvironmentBatchDefinition]) -> [[EnvironmentBatchDefinition]] {
        Dictionary(grouping: definitions, by: \.file).sorted { ($0.key?.path ?? "") < ($1.key?.path ?? "") }.map(\.value)
    }

    private func duplicate(_ rows: [EnvironmentVariable]) {
        guard !showingReferences, !batch.running, !rows.isEmpty else { return }
        let definitions = model.copyDefinitions(for: rows)
        let names = model.service.copyNames(for: Set(rows.map(\.name)))
        remaining = Set(definitions)
        batch.run(groups: sourceGroups(definitions), title: "创建变量副本", operation: { group in
            try await model.duplicate(group, names: names)
        }, completion: { completed in
            remaining.subtract(completed)
            let originals = Set(completed.map(\.name))
            model.load()
            selection.subtract(originals.subtracting(remaining.map(\.name)))
        })
    }

    private func export(_ rows: [EnvironmentVariable], shell: Bool) {
        Task { do { _ = try await ConfigurationTextFile.export(model.export(rows, shell: shell), filename: shell ? "environment.sh" : ".env") }
            catch { model.presentedError = EnvironmentPresentedError(error) } }
    }

    private func prepareImport(file: Bool) {
        guard !showingReferences, !preparingImport else { return }
        let url = file ? ConfigurationTextFile.choose() : nil
        if file && url == nil { return }
        let paste = file ? "" : (NSPasteboard.general.string(forType: .string) ?? "")
        preparingImport = true
        Task {
            defer { preparingImport = false }
            do {
                pendingImport = try await Task.detached { try ShellEnvironmentParser.declarations(url.map(ConfigurationTextFile.read) ?? paste) }.value
                if case .file(let selected) = model.sourceFilter { importTarget = selected } else { importTarget = nil }
            } catch { model.presentedError = EnvironmentPresentedError(error) }
        }
    }

    private var importSheet: some View {
        AppEditorSheet("导入 \(pendingImport.count) 个环境变量", width: 480) {
            Form {
                Picker("写入文件", selection: Binding(get: { importURL }, set: { importTarget = $0 })) {
                    ForEach(model.service.shellConfigURLs, id: \.self) { url in Text("~/" + url.lastPathComponent).tag(url) }
                }
                Text(AppBatchConfirmation.message(names: pendingImport.map(\.name), consequence: "已有的同名定义将更新，其他配置会保留。"))
            }.formStyle(.grouped)
        } footer: {
            Button("取消", role: .cancel) { pendingImport = [] }.keyboardShortcut(.cancelAction)
            Button("导入") {
                let values = pendingImport, url = importURL
                let declarations = Dictionary(uniqueKeysWithValues: values.map { ($0.name, $0.value) })
                let group = values.map { EnvironmentBatchDefinition(name: $0.name, file: url) }
                pendingImport = []
                batch.run(groups: [group], title: "导入变量", operation: { ids in
                    try await model.importValues(ids.compactMap { item in declarations[item.name].map { (item.name, $0) } }, to: url); return [:]
                }, completion: { _ in })
            }.keyboardShortcut(.defaultAction)
        }
    }

    private func displayValue(for variable: EnvironmentVariable) -> String {
        let value = model.displayedValue(for: variable)
        return variable.variableType == .path
            ? "\(Set(value.split(separator: ":").map(String.init)).count) 个目录"
            : model.presentationValue(name: variable.name, value: value)
    }

    private var deletionTitle: String {
        guard let variable = model.pendingDeletion else { return "删除环境变量？" }
        return "删除 1 个环境变量 · \(variable.name)？"
    }

    private var deletionMessage: String {
        guard let variable = model.pendingDeletion else { return "" }
        let files = model.deletionFiles(for: variable)
        return files.count > 1
            ? "请选择要移除定义的文件。所选文件中所有同名定义都会删除，无法撤销。"
            : "将从 ~/\(files.first?.lastPathComponent ?? "配置文件") 永久移除 \(model.editableSources(for: variable).count) 条同名定义，其他文件保持不变。"
    }

    @ViewBuilder
    private var deletionActions: some View {
        if let variable = model.pendingDeletion {
            let files = model.deletionFiles(for: variable)
            ForEach(files, id: \.self) { file in
                Button("删除 ~/\(file.lastPathComponent) 中的定义", role: .destructive) { model.delete(variable, sources: [file]) }
            }
            if files.count > 1 {
                Button("删除这 \(files.count) 个文件中的定义", role: .destructive) { model.delete(variable, sources: files) }
            }
            Button("取消", role: .cancel) {}
        }
    }
}

nonisolated struct EnvironmentVariableRow: Identifiable {
    let id: String
    let value: String
    let source: String
    let status: String
    var severity: AppSeverity = .unknown
}

private extension EnvironmentVariableStatus {
    var title: String {
        switch self {
        case .valid: "有效"
        case .disabled: "已禁用"
        case .readOnly: "只读"
        case .exportedToPath: "已加入 PATH"
        case .missingDirectory: "目录不存在"
        case .unavailable: "无值"
        }
    }

    var severity: AppSeverity {
        switch self {
        case .valid: .success
        case .disabled: .neutral
        case .missingDirectory: .warning
        case .readOnly, .unavailable: .unknown
        case .exportedToPath: .info
        }
    }
}
