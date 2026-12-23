import SwiftUI

private extension HostEntry {
    var enabledOrder: Int { enabled ? 0 : 1 }
}

struct HostsView: WorkspacePage {
    @StateObject private var model = HostsViewModel()
    @State private var searchRequest = 0
    @SceneStorage("hosts.query") private var query = ""
    @SceneStorage("hosts.filter") private var filter = HostsFilter.all.rawValue
    @SceneStorage("hosts.selection") private var oldSelection: String?
    @SceneSelection<UUID>("hosts.selections") private var selection
    @FocusState private var listFocused: Bool
    @StateObject private var batch = AppBatchOperation<UUID>()
    @SceneStorage("hosts.columns") private var columns = TableColumnCustomization<HostEntry>()
    @State private var sortOrder = [KeyPathComparator(\HostEntry.lineIndex)]
    @State private var confirmsRestore = false
    @State private var showsMappingReview = false

    private var selected: [HostEntry] {
        let ids = selection
        return model.entries.filter { ids.contains($0.id) }
    }

    var pageContent: some View {
        VStack(spacing: 0) {
            if let error = model.presentedError, model.editor == nil && !model.showsBackups {
                AppBanner(error.message, severity: .error, retry: reload).padding(12)
            } else if let success = model.successMessage {
                AppBanner(success, severity: .success).padding(12)
            }
            controls
            Divider()
            list
            Divider()
            AppBatchFeedback(operation: batch)
            if !selection.isEmpty {
                AppBatchBar(count: selection.count, clear: { selection.removeAll() }) {
                    Button("启用") { apply(.enable, to: selected) }
                    Button("禁用") { apply(.disable, to: selected) }
                    Menu("更多") { groupActions(selected) }
                }.disabled(model.isSaving)
            } else {
                Text("显示 \(model.entries.count) / 共 \(model.document.entries.count)")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
        }
        .appWindowToolbar(.developer, subtitle: "/etc/hosts") { toolbarActions }
        .appCommands {
            AppCommand("搜索 Hosts", key: "f", modifiers: .command) { searchRequest += 1 }
            if !model.isSaving {
                if model.hasLoaded {
                    AppCommand("复核 Hosts 重复与多地址…") { showsMappingReview = true }
                }
                AppCommand("新建映射", key: "n", modifiers: .command, action: newEntry)
                AppCommand("刷新 Hosts", key: "r", modifiers: .command, action: reload)
                AppCommand("从剪贴板导入 Hosts 映射…") { importRows(file: false) }
                AppCommand("从文件导入 Hosts 映射…") { importRows(file: true) }
                AppCommand("查看与恢复备份", action: model.loadBackups)
                AppCommand("刷新 DNS", action: model.flushDNS)
            }
            if !selected.isEmpty && !model.isSaving {
                AppCommand("启用所选 \(selected.count) 条映射") { apply(.enable, to: selected) }
                AppCommand("禁用所选 \(selected.count) 条映射") { apply(.disable, to: selected) }
                AppCommand("复制所选 \(selected.count) 条映射", key: "d") { copy(selected) }
                AppCommand("删除所选 \(selected.count) 条映射…") { model.deletion = selected }
            }
            AppCommand("查看原始 Hosts") { model.showsRaw = true }
        }
        .sheet(item: $model.editor) { draft in
            HostEditorSheet(draft: draft, model: model)
        }
        .sheet(isPresented: $model.showsRaw) { rawSheet }
        .sheet(isPresented: $showsMappingReview) {
            let revision = model.isSaving ? nil : model.reviewRevision
            HostsMappingReviewView(document: revision == nil ? nil : model.document).id(revision)
        }
        .sheet(isPresented: $model.showsBackups) { backupsSheet }
        .confirmationDialog("删除 \(model.deletion.count) 条 Hosts 映射？", isPresented: Binding(get: { !model.deletion.isEmpty }, set: { if !$0 { model.deletion = [] } }), titleVisibility: .visible, presenting: model.deletion) { rows in
            Button("删除映射", role: .destructive) { apply(.delete, to: rows) }
            Button("取消", role: .cancel) {}
        } message: { rows in Text(AppBatchConfirmation.message(names: rows.map(\.hostnameText), consequence: "将从 /etc/hosts 移除所选映射并重新解析地址。系统记录会跳过，原内容可从备份恢复。")) }
        .sheet(isPresented: Binding(get: { !model.imported.isEmpty }, set: { if !$0 { model.imported = [] } })) {
            HostsImportSheet(preview: HostsImportPreview(model.imported, document: model.document)) { rows in
                model.imported = []
                let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
                batch.run(groups: [rows.map(\.id)], title: "导入 Hosts 映射", operation: { ids in try await model.importMappings(ids.compactMap { byID[$0] }) }, completion: { _ in })
            }
        }
        .task {
            model.searchText = query; model.filter = HostsFilter(rawValue: filter) ?? .all; reload()
            if selection.isEmpty, let key = oldSelection, let row = model.entries.first(where: { "\($0.lineIndex)|\($0.address)|\($0.hostnameText)" == key }) { selection = [row.id] }
            oldSelection = nil
        }
        .onChange(of: model.searchText) { _, value in query = value }
        .onChange(of: model.filter) { _, value in filter = value.rawValue }
    }

    private func reload() { model.presentedError = nil; model.load() }
    private func newEntry() { model.presentedError = nil; model.newEntry() }

    @ViewBuilder private var toolbarActions: some View {
        if model.isSaving { ProgressView("正在应用 Hosts").controlSize(.small) }
        Menu("更多操作", systemImage: "ellipsis.circle") {
            Button("从剪贴板导入多行…") { importRows(file: false) }.disabled(model.isSaving)
            Button("从文件导入…") { importRows(file: true) }.disabled(model.isSaving)
            Divider()
            Button("刷新", systemImage: "arrow.clockwise", action: reload).disabled(model.isSaving)
                .help(model.isSaving ? "正在写入 Hosts" : "重新读取 Hosts")
            Button("查看原始 Hosts", systemImage: "doc.plaintext") { model.showsRaw = true }
            Button("复核重复与多地址…", systemImage: "list.bullet.rectangle") { showsMappingReview = true }
                .disabled(!model.hasLoaded || model.isSaving)
            Button("查看与恢复备份", systemImage: "clock.arrow.circlepath", action: model.loadBackups).disabled(model.isSaving)
                .help(model.isSaving ? "正在写入 Hosts" : "查看已保存的备份")
            Divider()
            Button("刷新 DNS", systemImage: "arrow.triangle.2.circlepath", action: model.flushDNS)
        }.help("更多 Hosts 操作").accessibilityLabel("更多 Hosts 操作")
        Button("新建映射", systemImage: "plus", action: newEntry).appPrimaryToolbarAction()
            .disabled(model.isSaving).help(model.isSaving ? "正在写入 Hosts" : "新建 Hosts 映射")
            .accessibilityLabel("新建 Hosts 映射")
    }

    private var controls: some View {
        HStack(spacing: 12) {
            LocalToolSearchField(prompt: "搜索 IP、主机名或备注", text: $model.searchText, focusRequest: searchRequest)
            Picker("状态", selection: $model.filter) {
                ForEach(HostsFilter.allCases) { Text($0.title).tag($0) }
            }.pickerStyle(.menu)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
    }

    private var list: some View {
        Table(model.entries.sorted(using: sortOrder), selection: $selection, sortOrder: $sortOrder, columnCustomization: $columns) {
            TableColumn("状态", value: \.enabledOrder) { entry in
                Toggle(entry.enabled ? "启用" : "停用", isOn: Binding(get: { entry.enabled }, set: { _ in model.toggle(entry) }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    .disabled(entry.isSystem || model.isSaving)
                    .help(entry.isSystem ? "系统记录受保护" : (model.isSaving ? "正在写入 Hosts" : "切换此映射"))
                    .accessibilityLabel("启用 \(entry.hostnameText)")
            }.width(min: 44, ideal: 64).customizationID("enabled")
            TableColumn("IP 地址", value: \.address) { Text($0.address).font(.callout.monospaced()).lineLimit(1).help($0.address) }
                .width(min: 80, ideal: 144).customizationID("address")
            TableColumn("主机名", value: \.hostnameText) { entry in
                HStack {
                    Text(entry.hostnameText).lineLimit(1).help(entry.hostnameText)
                    if entry.isSystem { Image(systemName: "lock.fill").foregroundStyle(.secondary).accessibilityLabel("受保护的系统记录") }
                }
            }.width(min: 100, ideal: 200).customizationID("hostname")
            TableColumn("备注", value: \.comment) { Text($0.comment.isEmpty ? "—" : $0.comment).lineLimit(1).foregroundStyle(.secondary).help($0.comment) }
                .customizationID("comment")
        }
        .appTable()
        .accessibilityLabel("Hosts 映射")
        .contextMenu(forSelectionType: UUID.self) { ids in
            let rows = model.entries.filter { ids.contains($0.id) }
            if rows.count == 1, let entry = rows.first {
                Button("编辑映射") { model.edit(entry) }.disabled(model.isSaving || entry.isSystem)
                Button("复制 IP") { model.copy(entry.address) }
                Button("复制主机名") { model.copy(entry.hostnameText) }
            }
            if !rows.isEmpty {
                Button("启用 \(rows.count) 条映射") { apply(.enable, to: rows) }.disabled(model.isSaving)
                Button("禁用 \(rows.count) 条映射") { apply(.disable, to: rows) }.disabled(model.isSaving)
                groupActions(rows)
            } else {
                Button("全选可见映射") { selection = Set(model.entries.map(\.id)) }
                Button("新建映射", action: newEntry).disabled(model.isSaving)
                Button("刷新", action: reload).disabled(model.isSaving)
            }
        } primaryAction: { ids in
            if ids.count == 1, !model.isSaving, let entry = model.entries.first(where: { ids.contains($0.id) }), !entry.isSystem { model.edit(entry) }
        }
        .focused($listFocused)
        .onChange(of: batch.result) { _, result in if result != nil { listFocused = true } }
        .appSelection($selection, visible: model.entries.map(\.id), ready: model.hasLoaded)
        .onDeleteCommand { if !model.isSaving { model.deletion = selected } }
        .overlay {
            if model.entries.isEmpty {
                if !model.searchText.isEmpty || model.filter != .all {
                    AppEmptyState("没有匹配的 Hosts", symbol: "magnifyingglass", description: "更改关键词或状态筛选。", actionTitle: "清除筛选") { model.searchText = ""; model.filter = .all }
                } else {
                    AppEmptyState("暂无 Hosts 映射", symbol: "network", description: "新建映射可为主机名指定 IP 地址。", actionTitle: "新建映射", action: newEntry)
                }
            }
        }
    }

    @ViewBuilder private func groupActions(_ entries: [HostEntry]) -> some View {
        AppCopyButton("复制为 Hosts 行") { HostsParser().export(entries) }
        Button("导出 \(entries.count) 条映射…") { Task {
            do { _ = try await ConfigurationTextFile.export(HostsParser().export(entries), filename: "hosts.txt") }
            catch { model.presentedError = ServerPresentedError(error) }
        } }
        Button("在访达中显示 Hosts") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: "/private/etc/hosts")]) }
        Button("删除 \(entries.count) 条映射…", role: .destructive) { model.deletion = entries }.disabled(model.isSaving)
    }

    private func copy(_ entries: [HostEntry]) {
        model.copy(HostsParser().export(entries)); model.successMessage = "已复制 \(entries.count) 条映射。"
    }

    private func apply(_ change: HostsService.BatchChange, to entries: [HostEntry]) {
        guard !entries.isEmpty, !model.isSaving else { return }
        let title = change == .delete ? "删除映射" : (change == .enable ? "启用映射" : "禁用映射")
        batch.run(groups: [entries.map(\.id)], title: title, operation: { ids in
            try await model.batchChange(change, ids: ids)
        }, completion: { selection.subtract($0) })
    }

    private func importRows(file: Bool) {
        if file {
            guard let url = ConfigurationTextFile.choose() else { return }
            Task {
                do { model.prepareImport(try await Task.detached { try ConfigurationTextFile.read(url) }.value) }
                catch { model.presentedError = ServerPresentedError(error) }
            }
        } else { model.prepareImport(NSPasteboard.general.string(forType: .string) ?? "") }
    }

    private var rawSheet: some View {
        AppEditorSheet("原始 Hosts", width: 640) {
            ScrollView([.horizontal, .vertical]) {
                Text(model.document.rendered).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading).padding(16)
            }.frame(height: 320)
        } footer: { Button("完成") { model.showsRaw = false }.keyboardShortcut(.cancelAction) }
    }

    private var backupsSheet: some View {
        AppEditorSheet(model.restorePreview == nil ? "Hosts 备份" : "恢复差异预览", width: 640) {
            VStack(spacing: 0) {
                if let error = model.presentedError { AppBanner(error.message, severity: .error) }
                if model.isSaving { ProgressView("正在恢复 Hosts…").controlSize(.small) }
                if model.previewing { ProgressView("正在比较当前 Hosts…").controlSize(.small) }
                else if let preview = model.restorePreview { HostsRestoreComparison(preview: preview) }
                else if model.backups.isEmpty {
                    AppEmptyState("暂无备份", symbol: "clock.arrow.circlepath", description: "下次写入 Hosts 后，可在这里查看备份。")
                } else {
                    List(model.backups, id: \.self) { backup in
                        HStack {
                            AppIconTile(symbol: "doc.text", size: 32)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(backup.lastPathComponent).font(.headline)
                                Text(backup.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            Button("预览差异…") { model.previewRestore(backup) }.disabled(model.isSaving)
                        }.frame(minHeight: 44)
                    }.listStyle(.inset)
                }
            }.frame(height: 350)
        } footer: {
            if let preview = model.restorePreview {
                Button("返回备份列表") { model.restorePreview = nil }.keyboardShortcut(.cancelAction).disabled(model.isSaving)
                Spacer()
                Button("恢复此备份…") { confirmsRestore = true }.disabled(!preview.hasChanges || model.isSaving)
            } else {
                Button("完成") { model.showsBackups = false }.keyboardShortcut(.cancelAction).disabled(model.previewing || model.isSaving)
            }
        }
        .interactiveDismissDisabled(model.isSaving || model.previewing)
        .confirmationDialog("恢复 \(model.restorePreview?.backup.lastPathComponent ?? "备份")？", isPresented: $confirmsRestore, titleVisibility: .visible, presenting: model.restorePreview) { preview in
            Button("恢复备份", role: .destructive) { model.restore(preview) }
            Button("取消", role: .cancel) {}
        } message: { preview in Text("\(preview.summary)\n将先备份当前 /etc/hosts，再用所选备份完整替换，包含注释和系统记录。需要管理员授权。") }
    }
}

private struct HostsRestoreComparison: View {
    let preview: HostsRestorePreview
    @State private var raw = false

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            Text(preview.backup.lastPathComponent).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            HStack {
                Text(preview.summary).font(.headline).monospacedDigit()
                Spacer()
                if !preview.rows.isEmpty {
                    Picker("显示方式", selection: $raw) {
                        Text("域名变化").tag(false)
                        Text("对照原文").tag(true)
                    }.labelsHidden().pickerStyle(.segmented).fixedSize()
                }
            }
            if preview.altersSystem { Label("涉及系统默认映射，请对照原文后再决定。", systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            if raw || preview.rows.isEmpty {
                HStack(alignment: .top) {
                    document("当前 Hosts", preview.current)
                    Divider()
                    document("恢复后", preview.replacement)
                }
            } else {
                List(preview.rows) { row in
                    HStack {
                        Text(row.change.rawValue).foregroundStyle(.secondary).frame(width: 62, alignment: .leading)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(row.id).fontWeight(.medium)
                            Text(row.detail).font(.callout.monospaced())
                        }.textSelection(.enabled)
                    }.padding(.vertical, 3)
                }.listStyle(.inset)
            }
        }.padding(AppTokens.rowGap)
    }
    private func document(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading) {
            Text(title).font(.callout.weight(.medium))
            ScrollView([.horizontal, .vertical]) { Text(verbatim: text).font(.callout.monospaced()).textSelection(.enabled) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct HostEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var draft: HostEditorDraft
    @ObservedObject var model: HostsViewModel

    var body: some View {
        AppEditorSheet(draft.entry == nil ? "新建 Hosts 映射" : "编辑 Hosts 映射", width: 640) {
            Form {
                TextField("IP 地址", text: $draft.address)
                TextField("主机名", text: $draft.hostnames, axis: .vertical).lineLimit(2...4).help("多个主机名用空格、逗号或换行分隔")
                TextField("备注", text: $draft.comment)
                if let error = model.presentedError { AppBanner(error.message, severity: .error) }
            }.formStyle(.grouped).frame(minHeight: 168)
        } footer: {
            Text("保存需要管理员授权").font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            Button("保存并应用") { model.saveEditor(draft) }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(draft.address.trimmingCharacters(in: .whitespaces).isEmpty || draft.hostnames.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help("填写 IP 地址与主机名后可保存")
        }
    }
}

private struct HostsImportSheet: View {
    let preview: HostsImportPreview
    let onApply: ([HostEntry]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var includesConflicts = false
    @State private var includesDuplicates = false

    var body: some View {
        let groups = Dictionary(grouping: preview.rows, by: \.category)
        let selected = preview.selected(includingConflicts: includesConflicts, includingDuplicates: includesDuplicates)
        AppEditorSheet("预览 Hosts 导入", width: AppTokens.sheetWide) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                    ForEach(HostsImportPreview.Category.allCases, id: \.self) { category in
                        if let rows = groups[category] {
                            HStack {
                                Text("\(category.rawValue) · \(rows.count)").font(.headline)
                                Spacer()
                                switch category {
                                case .added: Text("将追加").foregroundStyle(.secondary)
                                case .system: Text("跳过").foregroundStyle(.secondary)
                                case .conflict: Toggle("保留原映射并追加冲突项", isOn: $includesConflicts)
                                case .duplicate: Toggle("也追加重复项", isOn: $includesDuplicates)
                                }
                            }.padding(.top, AppTokens.inlineGap)
                            ForEach(rows) { row in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(HostsParser().export([row.entry])).font(.callout.monospaced()).textSelection(.enabled)
                                    if !row.conflicts.isEmpty {
                                        Label(row.conflicts.joined(separator: "、"), systemImage: "exclamationmark.triangle")
                                            .font(.callout).foregroundStyle(.secondary)
                                    }
                                }
                                Divider()
                            }
                        }
                    }
                }.padding(.horizontal, AppTokens.inlineGap)
            }.frame(height: 280)
            Text("已选 \(selected.count) 条，将按原顺序追加到 /etc/hosts。保留现有映射，应用时需要管理员授权。")
                .font(.callout).foregroundStyle(.secondary)
        } footer: {
            Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            Button("导入并应用") { onApply(selected) }.keyboardShortcut(.defaultAction).disabled(selected.isEmpty)
        }
    }
}
