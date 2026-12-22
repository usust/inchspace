import SwiftUI
import AppKit

struct FileSyncHistorySettings: View {
    @Binding var policy: FileSyncHistoryPolicy?

    var body: some View {
        Section("本地历史版本") {
            Toggle("覆盖或删除前保护本地文件", isOn: Binding(
                get: { policy != nil }, set: { policy = $0 ? FileSyncHistoryPolicy() : nil }
            ))
            if let settings = Binding($policy) {
                Picker("保留时间", selection: settings.days) {
                    ForEach([7, 14, 30, 60, 90, 180, 365], id: \.self) { Text("\($0) 天").tag($0) }
                }
                Picker("最多保留", selection: settings.versions) {
                    ForEach([1, 5, 10, 20, 50, 100], id: \.self) { Text("\($0) 个版本").tag($0) }
                }
                Picker("空间上限", selection: settings.bytes) {
                    ForEach([500_000_000, 1_000_000_000, 5_000_000_000, 10_000_000_000, 50_000_000_000] as [Int64], id: \.self) { bytes in
                        Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)).tag(bytes)
                    }
                }
                Text("每次先在本机为目录内的普通文件创建临时副本，完成后仅保留受影响的旧文件。遇到符号链接或空间不足时会停止同步。")
                Text("每次成功同步后按上述限制清理。单个最新版本超出空间上限时仍会保留。中断版本请核对后手动清理。")
            } else {
                Text("默认关闭。开启后可将旧文件恢复到独立文件夹。关闭保护或删除任务会保留已有历史版本。")
            }
        }
    }
}

enum FileSyncHistoryScope {
    case all, task(FileSyncTask)
    var id: UUID? { if case .task(let task) = self { task.id } else { nil } }
    var title: String { if case .task(let task) = self { task.name } else { "全部任务，含已删除的任务" } }
}

struct FileSyncHistorySheet: View {
    @ObservedObject var store: FileSyncStore
    let scope: FileSyncHistoryScope
    let close: () -> Void
    @State private var versions: [FileSyncVersion] = []
    @State private var selection: UUID?
    @State private var search = ""
    @State private var loading = true
    @State private var error: String?
    @State private var unreadable: [URL] = []
    @State private var result: URL?
    @State private var pending: Pending?
    private enum Pending {
        case remove(FileSyncVersion)
        case restore(FileSyncVersion, FileSyncVersion.Entry?, URL)
        var title: String {
            switch self {
            case .remove: "永久删除这个历史版本？"
            case .restore: "将旧文件恢复为独立副本？"
            }
        }
        var message: String {
            switch self {
            case .remove(let version): "\(version.name) · \(version.date.formatted()) 的 \(version.entries.count) 个旧文件将无法恢复。当前同步目录不受影响。"
            case .restore(let version, let entry, let destination): "将把 \(entry?.path ?? "全部 \(version.entries.count) 个旧文件") 保存到 \(destination.path) 下的新文件夹，保持原目录结构。不会覆盖现有文件。"
            }
        }
    }
    private var selected: FileSyncVersion? { versions.first { $0.id == selection } }

    var body: some View {
        AppEditorSheet("本地历史版本", subtitle: scope.title, width: 730, tool: .fileSync) {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                if versions.isEmpty {
                    if loading { ProgressView().frame(maxWidth: .infinity) }
                    else if error == nil && unreadable.isEmpty {
                        AppEmptyState("暂无历史版本", symbol: "clock.arrow.circlepath", description: "在任务编辑器中开启本地历史版本。首次覆盖或删除本地文件后，将在这里显示旧文件。")
                    } else {
                        Text("没有可显示的历史版本").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    HStack(spacing: AppTokens.rowGap) {
                        List(versions, selection: $selection) { version in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(version.name).font(.headline).lineLimit(1)
                                Text(version.date.formatted(date: .abbreviated, time: .standard)).font(.callout)
                                Text("\(version.entries.count) 项 · \(size(version.bytes))").foregroundStyle(.secondary)
                                if !version.complete { Label("同步中断 · 手动保留", systemImage: "exclamationmark.triangle").font(.callout) }
                            }.tag(version.id).padding(.vertical, 4)
                        }.frame(width: 214).listStyle(.inset).appSurface()
                        if let selected { contents(selected) }
                        else { Text("请选择一个版本").foregroundStyle(.secondary).frame(maxWidth: .infinity) }
                    }
                }
                if !unreadable.isEmpty {
                    HStack {
                        Label("历史存储中有 \(unreadable.count) 个目录无法读取，已保留原文件并暂停自动清理。", systemImage: "exclamationmark.triangle")
                            .font(.callout)
                        Spacer()
                        Button("在访达中显示异常目录") { NSWorkspace.shared.activateFileViewerSelecting(unreadable) }
                    }
                }
                if let error { Text(error).foregroundStyle(.red).textSelection(.enabled).lineLimit(3).help(error) }
                if let result {
                    HStack {
                        Label("副本已恢复", systemImage: "checkmark.circle")
                        Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([result]) }
                    }
                }
            }.frame(height: 336).padding([.horizontal, .bottom], AppTokens.compactMargin)
            .disabled(loading)
        } footer: {
            if let selected {
                Button("删除版本…", role: .destructive) { pending = .remove(selected) }.disabled(loading)
            }
            Button("刷新") { Task { await load() } }.disabled(loading)
            Spacer()
            Button("关闭", role: .cancel, action: close).keyboardShortcut(.cancelAction).disabled(loading)
            if let selected {
                Button("恢复此版本的全部文件…") { choose(selected, entry: nil) }.buttonStyle(.borderedProminent).disabled(loading)
            }
        }
        .interactiveDismissDisabled(loading)
        .task { await load() }
        .confirmationDialog(pending?.title ?? "历史版本", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), titleVisibility: .visible, presenting: pending) { action in
            switch action {
            case .remove: Button("永久删除", role: .destructive) { apply(action) }
            case .restore: Button("恢复副本") { apply(action) }
            }
            Button("取消", role: .cancel) {}
        } message: { action in Text(action.message) }
    }

    private func contents(_ version: FileSyncVersion) -> some View {
        let entries = search.isEmpty ? version.entries : version.entries.filter { $0.path.localizedStandardContains(search) }
        return VStack(alignment: .leading) {
            Text(version.originalDirectory).lineLimit(1).truncationMode(.middle).help(version.originalDirectory)
            HStack {
                LocalToolSearchField(prompt: "搜索此版本中的路径", text: $search, findTitle: "查找历史文件")
                Spacer()
                Text("\(entries.count) 项").foregroundStyle(.secondary)
            }
            List(entries) { entry in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.path).lineLimit(1).truncationMode(.middle).help(entry.path)
                        Text("\(entry.deleted ? "已删除" : version.complete ? "已更改" : "中断前副本") · \(size(entry.bytes))").foregroundStyle(.secondary).font(.callout)
                    }
                    Spacer()
                    Button("恢复…") { choose(version, entry: entry) }.buttonStyle(.bordered).accessibilityLabel("恢复 \(entry.path)")
                }.padding(.vertical, 2)
            }.listStyle(.inset).appSurface().overlay {
                if entries.isEmpty { Button("无匹配文件，清除搜索") { search = "" } }
            }
        }
    }

    private func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    private func choose(_ version: FileSyncVersion, entry: FileSyncVersion.Entry?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.prompt = "选择恢复位置"
        panel.message = "请选择同步目录以外的位置。恢复时会新建独立文件夹。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        pending = .restore(version, entry, url)
    }

    private func load() async {
        loading = true; error = nil; unreadable = []
        defer { loading = false }
        do {
            let inventory = try await store.history.inventory(taskID: scope.id)
            versions = inventory.versions
            unreadable = inventory.unreadable
            if selected == nil { selection = versions.first?.id }
        } catch {
            versions = []
            selection = nil
            self.error = error.localizedDescription
        }
    }

    private func apply(_ action: Pending) {
        loading = true; result = nil; error = nil
        Task {
            defer { loading = false }
            do {
                switch action {
                case .remove(let version):
                    try await store.history.remove(version)
                    await load()
                case .restore(let version, let entry, let url):
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let destinations = store.tasks.flatMap { task in
                        [task.localPath, task.localBookmark.flatMap { try? SecurityScopedBookmarkService.resolve($0).path }].compactMap { $0 }
                    }
                    result = try await store.history.restore(version, only: entry?.id, into: url, excluding: destinations)
                }
            } catch { self.error = error.localizedDescription }
        }
    }
}
