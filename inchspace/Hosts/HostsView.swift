import SwiftUI

struct HostsView: View {
    @StateObject private var model = HostsViewModel()
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            VStack(spacing: 0) {
                controls
                Divider()
                if model.entries.isEmpty {
                    ContentUnavailableView("没有匹配的 Hosts", systemImage: "network", description: Text("更改搜索或筛选条件，或新建一条记录。"))
                        .frame(maxHeight: .infinity)
                } else {
                    list
                }
            }
            .clipShape(.rect(cornerRadius: AppLayout.cardRadius))
            .appSurface()
            .padding(.horizontal, AppLayout.pagePadding)
            .padding(.bottom, AppLayout.pagePadding)
        }
        .sheet(item: $model.editor) { draft in
            HostEditorSheet(draft: draft, errorMessage: model.presentedError?.message, save: model.saveEditor)
        }
        .sheet(isPresented: $model.showsRaw) { rawSheet }
        .sheet(isPresented: $model.showsBackups) { backupsSheet }
        .alert(item: $model.presentedError) { error in Alert(title: Text(error.title), message: Text(error.message), dismissButton: .default(Text("好"))) }
        .alert("操作完成", isPresented: Binding(get: { model.successMessage != nil }, set: { if !$0 { model.successMessage = nil } })) { Button("好") { model.successMessage = nil } } message: { Text(model.successMessage ?? "") }
        .confirmationDialog("删除 \(model.pendingDeletion?.hostnameText ?? "此 Hosts 项")？", isPresented: Binding(get: { model.pendingDeletion != nil }, set: { if !$0 { model.pendingDeletion = nil } }), titleVisibility: .visible) {
            Button("删除", role: .destructive) { model.deleteConfirmed() }; Button("取消", role: .cancel) { model.pendingDeletion = nil }
        } message: { if let entry = model.pendingDeletion { Text("\(entry.address)  \(entry.hostnameText)") } }
        .task { model.load() }
        .onKeyPress(.init("f"), phases: .down) { event in
            guard event.modifiers.contains(.command) else { return .ignored }
            searchFocused = true
            return .handled
        }
        .onKeyPress(.init("n"), phases: .down) { event in
            guard event.modifiers.contains(.command), !model.isSaving else { return .ignored }
            model.newEntry()
            return .handled
        }
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            AppFeatureTitle("Hosts 管理", subtitle: "/etc/hosts")
            Spacer()
            if model.isSaving {
                ProgressView().controlSize(.small).accessibilityLabel("正在应用")
            }
            Button("新建映射", systemImage: "plus") { model.newEntry() }
                .buttonStyle(.glassProminent)
                .disabled(model.isSaving)
            Menu {
                Button("刷新", systemImage: "arrow.clockwise") { model.load() }
                Button("查看原始 Hosts", systemImage: "doc.plaintext") { model.showsRaw = true }
                Button("查看与恢复备份", systemImage: "clock.arrow.circlepath") { model.loadBackups() }
                Divider()
                Button("刷新 DNS", systemImage: "arrow.triangle.2.circlepath") { model.flushDNS() }
            } label: { Label("更多操作", systemImage: "ellipsis").labelStyle(.iconOnly) }
                .menuStyle(.button)
                .buttonStyle(.bordered)
                .accessibilityLabel("更多 Hosts 操作")
                .disabled(model.isSaving)
        }
        .appFeatureHeaderBackground()
    }

    private var controls: some View {
        HStack(spacing: 12) {
            LocalToolSearchField(prompt: "搜索 IP、主机名或备注", text: $model.searchText, focus: $searchFocused)
            Picker("状态", selection: $model.filter) {
                ForEach(HostsFilter.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            Text("\(model.entries.count) 项").font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
    }

    private var list: some View {
        Table(model.entries) {
            TableColumn("状态") { entry in
                Toggle(entry.enabled ? "启用" : "停用", isOn: Binding(
                    get: { entry.enabled }, set: { _ in model.toggle(entry) }
                ))
                .labelsHidden().toggleStyle(.switch).controlSize(.small)
                .disabled(entry.isSystem)
                .accessibilityLabel("启用 \(entry.hostnameText)")
            }.width(56)
            TableColumn("IP 地址") { entry in
                Text(entry.address).font(.body.monospaced()).textSelection(.enabled)
            }.width(min: 100, ideal: 150)
            TableColumn("主机名") { entry in
                HStack {
                    Text(entry.hostnameText).textSelection(.enabled)
                    if entry.isSystem { Image(systemName: "lock.fill").foregroundStyle(.secondary).help("系统记录") }
                }
            }.width(min: 120, ideal: 240)
            TableColumn("备注") { entry in
                Text(entry.comment.isEmpty ? "—" : entry.comment).foregroundStyle(.secondary)
            }
        }
        .scrollContentBackground(.hidden)
        .contextMenu(forSelectionType: UUID.self) { ids in
            if let entry = model.entries.first(where: { ids.contains($0.id) }) {
                Button("编辑") { model.edit(entry) }
                Button(entry.enabled ? "停用" : "启用") { model.toggle(entry) }.disabled(entry.isSystem)
                Divider()
                Button("复制 IP") { model.copy(entry.address) }
                Button("复制主机名") { model.copy(entry.hostnameText) }
                Divider()
                Button("删除", role: .destructive) { model.pendingDeletion = entry }.disabled(entry.isSystem)
            }
        } primaryAction: { ids in
            if !model.isSaving, let entry = model.entries.first(where: { ids.contains($0.id) }) { model.edit(entry) }
        }
        .disabled(model.isSaving)
    }

    private var rawSheet: some View {
        VStack(spacing: 0) {
            HStack {
                AppFeatureTitle("原始 Hosts", subtitle: "/etc/hosts")
                Spacer()
                Button("完成") { model.showsRaw = false }.keyboardShortcut(.cancelAction)
            }
            .appFeatureHeaderBackground()
            ScrollView([.horizontal, .vertical]) {
                Text(model.document.rendered)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                    .padding(16)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .appSurface()
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
        .frame(minWidth: 480, idealWidth: 650, minHeight: 320, idealHeight: 440)
        .background(AppPageBackground())
    }

    private var backupsSheet: some View {
        VStack(spacing: 0) {
            HStack {
                AppFeatureTitle("Hosts 备份")
                Spacer()
                Button("完成") { model.showsBackups = false }.keyboardShortcut(.cancelAction)
            }
            .appFeatureHeaderBackground()
            if model.backups.isEmpty {
                ContentUnavailableView("暂无备份", systemImage: "clock.arrow.circlepath")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(model.backups, id: \.self) { backup in
                    HStack(spacing: 12) {
                        AppIconTile(symbol: "doc.text", size: 32)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(backup.lastPathComponent).fontWeight(.medium)
                            Text(backup.path).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle).help(backup.path)
                        }
                        Spacer(minLength: 8)
                        Button("恢复") { model.restore(backup) }.buttonStyle(.glass).disabled(model.isSaving)
                    }
                    .padding(.vertical, 5)
                }
                .listStyle(.inset).scrollContentBackground(.hidden)
            }
        }
        .frame(minWidth: 480, idealWidth: 650, minHeight: 320, idealHeight: 440)
        .background(AppPageBackground())
    }

}

private struct HostEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var draft: HostEditorDraft
    let errorMessage: String?
    let save: (HostEditorDraft) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            AppFeatureTitle(draft.entry == nil ? "新建 Hosts 映射" : "编辑 Hosts 映射")
                .appFeatureHeaderBackground()
            Form {
                TextField("IP 地址", text: $draft.address)
                TextField("主机名", text: $draft.hostnames, axis: .vertical)
                    .lineLimit(2...4)
                    .help("多个 Hostname 可用空格、逗号或换行分隔。")
                TextField("备注", text: $draft.comment)
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }
            .padding(AppLayout.pagePadding)
            Divider()
            HStack {
                Text("保存需要管理员授权")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存并应用") { save(draft) }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.address.trimmingCharacters(in: .whitespaces).isEmpty || draft.hostnames.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(AppLayout.pagePadding)
        }
        .frame(width: 480)
        .background(AppPageBackground())
    }
}
