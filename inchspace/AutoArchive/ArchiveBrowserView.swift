import Combine
import SwiftUI
import UniformTypeIdentifiers

/// The workspace as Finder shows it: one folder at a time, in a list or as icons, every file and folder with a
/// badge for where autopilot stands with it. A filter or a search lists matching files from all folders.
struct ArchiveBrowserPanel: View {
    @ObservedObject var model: ArchiveViewModel

    @State private var showsLegend = false
    let searchRequest: Int

    var body: some View {
        VStack(spacing: 0) {
            scopeBar
            Divider()
            content
            Divider()
            ArchiveSelectionFooter(model: model) { footer }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)

    }

    private var items: [ArchiveBrowserItem] { model.isBrowsing ? model.browserItems : model.resultItems }

    /// The folder's place in the workspace; each part goes back up to that folder.
    private var pathBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                if model.isBrowsing {
                    let trail = model.browserTrail
                    ForEach(Array(trail.enumerated()), id: \.offset) { index, part in
                        if index > 0 { Image(systemName: "chevron.compact.right").font(.caption).foregroundStyle(.tertiary) }
                        Button { model.showFolder(part.folder) } label: {
                            Label(part.name, systemImage: index == 0 ? "house" : "folder.fill")
                                .labelStyle(.titleAndIcon).lineLimit(1)
                                .font(index == trail.count - 1 ? .callout.weight(.semibold) : .callout)
                                .foregroundStyle(index == trail.count - 1 ? .primary : .secondary)
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    Label(model.searchText.isEmpty ? "筛选：\(model.filter.title)" : "搜索“\(model.searchText)”",
                          systemImage: "line.3.horizontal.decrease.circle")
                        .font(.callout.weight(.semibold)).lineLimit(1)
                }
            }
        }
    }

    private var scopeBar: some View {
        HStack(spacing: AppTokens.inlineGap) {
            let files = items.filter { !$0.isDirectory }
            let counts = files.reduce(into: (waiting: 0, completed: 0, failed: 0)) { totals, file in
                switch file.status {
                case .queued, .processing, .unplaced, nil: totals.waiting += 1
                case .completed: totals.completed += 1
                case .failed: totals.failed += 1
                case .skipped: break
                }
            }
            let description = "文件 \(files.count)，待整理 \(counts.waiting)，已完成 \(counts.completed)，失败 \(counts.failed)"
            ViewThatFits(in: .horizontal) {
                HStack(spacing: AppTokens.inlineGap) {
                    count("文件", files.count, "doc", .secondary)
                    count("待整理", counts.waiting, "clock", counts.waiting > 0 ? .orange : .secondary)
                    count("已完成", counts.completed, "checkmark.circle", counts.completed > 0 ? .green : .secondary)
                    count("失败", counts.failed, "exclamationmark.circle", counts.failed > 0 ? .red : .secondary)
                }.fixedSize()
                Text("文件 \(files.count) · 待整理 \(counts.waiting) · 失败 \(counts.failed)").fixedSize()
                Text("文件 \(files.count)").lineLimit(1)
            }
            .font(.caption).monospacedDigit()
            .accessibilityElement(children: .ignore).accessibilityLabel(description)
            .help("\(description)（不含目录）")
            Spacer(minLength: 0)
            Menu {
                Picker("筛选", selection: $model.filter) {
                    ForEach(ArchiveEntryFilter.allCases) { item in Text(item.title).tag(item) }
                }
            } label: {
                Label(model.filter == .all ? "筛选" : model.filter.title, systemImage: "line.3.horizontal.decrease")
            }
            .fixedSize().help("筛选文件")
            Button("状态图例", systemImage: "info.circle") { showsLegend.toggle() }
                .labelStyle(.iconOnly).buttonStyle(.borderless).help("状态图例")
                .popover(isPresented: $showsLegend) { ArchiveBadgeLegend().padding(AppTokens.cardPadding) }
            LocalToolSearchField(prompt: "搜索文件", text: $model.searchText, focusRequest: searchRequest)
                .frame(minWidth: 105, idealWidth: 150, maxWidth: 210)
        }
        .padding(.horizontal, AppTokens.rowGap).padding(.vertical, AppTokens.inlineGap)
    }

    private func count(_ label: String, _ value: Int, _ symbol: String, _ color: Color) -> some View {
        Label {
            Text("\(label) \(value)")
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
        .font(.caption).monospacedDigit().accessibilityElement(children: .combine)
    }

    @ViewBuilder private var content: some View {
        let rows = items
        Group {
            switch model.browserLayout {
            case .list: ArchiveBrowserTable(model: model, items: rows, showsFolder: !model.isBrowsing)
            case .icons: ArchiveBrowserGrid(model: model, items: rows)
            }
        }
        .overlay {
            if rows.isEmpty {
                if model.workspaceScope == nil {
                    AppEmptyState("无法访问此目录", symbol: "folder.badge.questionmark", description: "重新选择文件夹后即可浏览。")
                } else if model.isBrowsing && !model.listingReady {
                    ProgressView("正在读取文件夹…").controlSize(.small)
                } else if model.isBrowsingExcludedFolder {
                    AppEmptyState("此文件夹已排除", symbol: "folder.badge.minus", description: "内容仅供浏览，新放入的文件也不会自动整理。")
                } else if model.isBrowsing {
                    AppEmptyState(emptyText, symbol: "folder", description: model.canOrganize ? "将文件放入此文件夹后即可整理。" : "当前仅浏览，确认模型和目录授权后即可整理。")
                } else {
                    AppEmptyState(emptyText, symbol: "doc.text.magnifyingglass", description: "更改筛选或搜索条件。", actionTitle: "显示全部文件") {
                        model.searchText = ""
                        model.filter = .all
                    }
                }
            }
        }
    }

    private var emptyText: String {
        if model.isBrowsing { return "此文件夹为空" }
        if model.filter == .live { return model.isRunning ? "正在查找需要整理的文件…" : "本次还没有处理文件" }
        return "没有符合条件的文件"
    }

    private var footer: some View {
        HStack(spacing: AppTokens.inlineGap) {
            ControlGroup {
                Button { model.goBack() } label: { Image(systemName: "chevron.left") }
                    .disabled(!model.canGoBack || !model.isBrowsing).help("返回上一个文件夹").accessibilityLabel("返回上一个文件夹")
                Button { model.goForward() } label: { Image(systemName: "chevron.right") }
                    .disabled(!model.canGoForward || !model.isBrowsing).help("前往下一个文件夹").accessibilityLabel("前往下一个文件夹")
            }
            .controlGroupStyle(.navigation)
            .fixedSize()
            pathBar
            Text("\(items.count) 项").font(.caption).foregroundStyle(.secondary)
            Picker("显示方式", selection: $model.browserLayout) {
                Image(systemName: "list.bullet").tag(ArchiveBrowserLayout.list).help("列表")
                Image(systemName: "square.grid.2x2").tag(ArchiveBrowserLayout.icons).help("图标")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            if !model.isRunning, model.entries.contains(where: \.isLive) {
                Button("清除本次状态") { model.clearFileActivity() }.buttonStyle(.borderless).font(.caption)
                    .help("只清除“本次”标记，处理记录仍然保留")
            }
        }
        .padding(.horizontal, AppTokens.rowGap).padding(.vertical, 4).controlSize(.small)

    }
}

struct ArchiveBrowserTable: View {
    @ObservedObject var model: ArchiveViewModel
    let items: [ArchiveBrowserItem]
    let showsFolder: Bool
    @FocusState private var listFocused: Bool
    @SceneStorage("archive.columns") private var columns = TableColumnCustomization<ArchiveBrowserItem>()
    @State private var sortOrder = [KeyPathComparator(\ArchiveBrowserItem.name, comparator: .localizedStandard)]

    var body: some View {
        Table(items.sorted(using: sortOrder), selection: $model.selectedPaths, sortOrder: $sortOrder, columnCustomization: $columns) {
            TableColumn("名称", value: \.name, comparator: .localizedStandard) { item in
                HStack(spacing: AppTokens.inlineGap) {
                    ArchiveItemIcon(item: item, size: 20)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(item.name).lineLimit(1).truncationMode(.middle)
                        if showsFolder {
                            Text(item.folder.isEmpty ? "工作区根目录" : item.folder)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                    }
                }
                .help(item.path)
            }
            .width(min: ArchiveWorkbenchLayout.tableColumnMinimums[0], ideal: 160).customizationID("name")
            TableColumn("整理状态", value: \.sortStatus) { item in ArchiveStatusCell(item: item, selected: model.selectedPaths.contains(item.path)) }
                .width(min: ArchiveWorkbenchLayout.tableColumnMinimums[1], ideal: 128).customizationID("status")
            TableColumn("主题", value: \.sortTopic) { item in
                Text(item.entry?.topic ?? "—").foregroundStyle(.secondary).lineLimit(1).help(item.entry?.topic ?? "")
            }
            .width(min: 48, ideal: 80).defaultVisibility(.hidden).customizationID("topic")
            TableColumn("大小", value: \.sortSize) { item in
                Text(item.isDirectory ? "--" : ByteCountFormatter.string(fromByteCount: item.size ?? 0, countStyle: .file))
                    .foregroundStyle(.secondary).monospacedDigit()
            }
            .width(min: ArchiveWorkbenchLayout.tableColumnMinimums[2], ideal: 62).customizationID("size")
            TableColumn("种类", value: \.sortKind) { item in Text(item.kind).foregroundStyle(.secondary).lineLimit(1).help(item.kind) }
                .width(min: ArchiveWorkbenchLayout.tableColumnMinimums[3], ideal: 62).customizationID("kind")
            TableColumn("修改日期", value: \.sortModified) { item in
                AppTableDate(date: item.modified).foregroundStyle(.secondary)
            }
            .width(min: ArchiveWorkbenchLayout.tableColumnMinimums[4], ideal: 140).customizationID("date")
        }
        .appTable()
        .contextMenu(forSelectionType: String.self) { paths in
            if paths.count == 1, let item = items.first(where: { paths.contains($0.path) }) {
                ArchiveItemMenu(model: model, item: item, inResults: showsFolder)
            }
            if !paths.isEmpty { ArchiveSelectionMenu(model: model, paths: paths) }
            else { Button("全选可见文件") { model.selectedPaths = Set(items.map(\.id)) } }
        } primaryAction: { paths in
            if paths.count == 1, let item = items.first(where: { paths.contains($0.path) }) { model.open(item) }
        }
        .focused($listFocused)
        .onReceive(model.batch.$result.dropFirst()) { result in if result != nil { listFocused = true } }
        .appSelection($model.selectedPaths, visible: items.map(\.id), ready: !model.isBrowsing || model.listingReady)
        .onKeyPress(.return) {
            guard let item = model.selectedItem else { return .ignored }
            model.open(item); return .handled
        }
    }
}

private struct ArchiveBrowserGrid: View {
    @ObservedObject var model: ArchiveViewModel
    let items: [ArchiveBrowserItem]
    @FocusState private var focus: String?
    @State private var anchor: String?

    var body: some View {
        ScrollView {
            let sorted = items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104, maximum: 128), spacing: 8)], spacing: 12) {
                ForEach(sorted) { item in
                    ArchiveIconCell(item: item, selected: model.selectedPaths.contains(item.path))
                        .onTapGesture(count: 2) { model.open(item) }
                        .onTapGesture {
                            let flags = NSEvent.modifierFlags
                            if flags.contains(.shift), let anchor, let start = sorted.firstIndex(where: { $0.path == anchor }), let end = sorted.firstIndex(where: { $0.id == item.id }) {
                                model.selectedPaths = Set(sorted[min(start, end)...max(start, end)].map(\.path))
                            } else if flags.contains(.command) {
                                if !model.selectedPaths.insert(item.path).inserted { model.selectedPaths.remove(item.path) }; anchor = item.path
                            } else { model.selectedPaths = [item.path]; anchor = item.path }
                            focus = item.path
                        }
                        .focusable().focused($focus, equals: item.path)
                        .onKeyPress(.return) { model.open(item); return .handled }
                        .accessibilityAddTraits(model.selectedPaths.contains(item.path) ? [.isButton, .isSelected] : .isButton)
                        .accessibilityAction { model.open(item) }
                        .contextMenu {
                            let paths = model.selectedPaths.contains(item.path) ? model.selectedPaths : [item.path]
                            if paths.count == 1 { ArchiveItemMenu(model: model, item: item, inResults: !model.isBrowsing) }
                            ArchiveSelectionMenu(model: model, paths: paths)
                        }
                }
            }
            .padding(16)
        }
        .contentShape(Rectangle())
        .appSelection($model.selectedPaths, visible: items.map(\.id), ready: !model.isBrowsing || model.listingReady)
    }
}

private struct ArchiveIconCell: View {
    let item: ArchiveBrowserItem
    let selected: Bool

    var body: some View {
        let status = ArchiveItemStatus(item)
        VStack(spacing: 4) {
            ArchiveItemIcon(item: item, size: 56)
                .padding(8)
                .background(selected ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: AppTokens.radiusControl, style: .continuous))
            Text(item.name)
                .font(.caption).multilineTextAlignment(.center).lineLimit(2).truncationMode(.middle)
                .padding(.horizontal, 4)
                .foregroundStyle(selected ? Color.accentColor : .primary)
                .background(selected ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: AppTokens.radiusControl, style: .continuous))
            Text(status.title).font(.caption2).foregroundStyle(status.color).lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .help(item.path)
        .accessibilityElement(children: .combine)
    }
}

private struct ArchiveItemMenu: View {
    @ObservedObject var model: ArchiveViewModel
    let item: ArchiveBrowserItem
    let inResults: Bool

    var body: some View {
        Button(item.isDirectory ? "打开文件夹" : "打开") { model.open(item) }
        if inResults { Button("在所在文件夹中显示") { model.showInBrowser(item) } }
        Button("在访达中显示") { model.reveal(item.url) }
        if let entry = item.entry, model.undoableOperation(for: entry) != nil {
            Divider()
            Button("撤销此文件") { Task { await model.undoFile(entry) } }.disabled(model.isRunning)
        }
    }
}

private struct ArchiveSelectionFooter<Default: View>: View {
    @ObservedObject var model: ArchiveViewModel
    @ObservedObject var batch: AppBatchOperation<String>
    @ViewBuilder let placeholder: () -> Default
    init(model: ArchiveViewModel, @ViewBuilder placeholder: @escaping () -> Default) {
        self.model = model; self.batch = model.batch; self.placeholder = placeholder
    }
    var body: some View {
        AppBatchFeedback(operation: batch)
        if model.selectedPaths.isEmpty { placeholder() }
        else {
            AppBatchBar(count: model.selectedPaths.count, unit: model.selectedItems.allSatisfy { !$0.isDirectory } ? "个文件" : "项", clear: { model.selectedPaths.removeAll() }) {
                Button("在访达中显示") { model.revealSelection(model.selectedPaths) }
                Menu("文件操作") { ArchiveSelectionMenu(model: model, paths: model.selectedPaths) }
            }.disabled(batch.running)
        }
    }
}

private struct ArchiveSelectionMenu: View {
    @ObservedObject var model: ArchiveViewModel
    let paths: Set<String>
    var body: some View {
        let rows = model.visibleItems.filter { paths.contains($0.path) }
        if paths.count > 1 { Button("在访达中显示 \(paths.count) 项") { model.revealSelection(paths) } }
        AppCopyButton("复制所选路径") { rows.map(\.path).joined(separator: "\n") }
        if rows.contains(where: { $0.entry.flatMap(model.undoableOperation(for:)) != nil }) {
            Button("撤销整理…") { model.request(.undo, paths: paths) }.disabled(model.isRunning)
        }
        if rows.contains(where: { $0.status == .failed }) {
            Button("重试失败项…") { model.request(.retry, paths: paths) }.disabled(model.isRunning)
        }
        if rows.contains(where: { !$0.isDirectory && $0.status != .completed && $0.status != .skipped }) {
            Button("标记跳过…") { model.request(.skip, paths: paths) }.disabled(model.isRunning)
        }
    }
}

/// Finder's own icon for the file type, with a small badge in the corner for autopilot's status.
struct ArchiveItemIcon: View {
    let item: ArchiveBrowserItem
    let size: CGFloat

    var body: some View {
        Image(nsImage: ArchiveIconCache.icon(for: item))
            .resizable().interpolation(.high).aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
            .opacity(item.entry?.status == .queued ? 0.6 : 1)
            .overlay(alignment: .bottomTrailing) {
                if item.status != nil {
                    ArchiveStatusBadge(status: ArchiveItemStatus(item), size: max(10, size * 0.42))
                        .offset(x: size * 0.1, y: size * 0.06)
                }
            }
    }
}

private enum ArchiveIconCache {
    private static var icons: [String: NSImage] = [:]

    static func icon(for item: ArchiveBrowserItem) -> NSImage {
        let key = item.isDirectory ? "/folder" : (item.name as NSString).pathExtension.lowercased()
        if let icon = icons[key] { return icon }
        let icon = item.isDirectory ? NSWorkspace.shared.icon(for: .folder)
            : NSWorkspace.shared.icon(for: UTType(filenameExtension: key) ?? .data)
        icons[key] = icon
        return icon
    }
}

private struct ArchiveStatusBadge: View {
    let status: ArchiveItemStatus
    let size: CGFloat

    var body: some View {
        Image(systemName: status.badge)
            .font(.caption2.weight(.bold))
            .foregroundStyle(status.color)
            .frame(width: size, height: size)
            .background(Color(nsColor: .controlBackgroundColor), in: Circle())
            .accessibilityLabel(status.title)
    }
}

/// What the badge and the status column say about one row.
struct ArchiveItemStatus {
    var title: String
    var detail: String?
    var color: Color
    var badge: String

    init(_ item: ArchiveBrowserItem) {
        if item.excluded {
            self.init("已排除", "保留原位置", .secondary, "minus.circle")
            return
        }
        if item.isDirectory {
            let stats = item.stats ?? ArchiveFolderStats()
            switch stats.headline {
            case .processing: self.init("处理中", stats.summary, .blue, "arrow.trianglehead.2.clockwise")
            case .failed: self.init("有失败", stats.summary, .red, "exclamationmark.triangle.fill")
            case .skipped: self.init("有跳过", stats.summary, .secondary, "arrow.uturn.right")
            case .unplaced: self.init("有未归位", stats.summary, .orange, "questionmark")
            case .queued: self.init("等待中", stats.summary, .orange, "clock")
            case .completed: self.init("已整理", stats.summary, .green, "checkmark")
            case nil: self.init("未整理", nil, .secondary, "circle")
            }
            return
        }
        guard let entry = item.entry else {
            self.init("待整理", "下次运行", .orange, "clock")
            return
        }
        switch entry.status {
        case .processing: self.init("处理中", entry.detail, .blue, "arrow.trianglehead.2.clockwise")
        case .queued: self.init("等待中", entry.detail, .orange, "clock")
        case .failed: self.init("失败", entry.detail, .red, "exclamationmark")
        case .skipped: self.init("已跳过", "留在原处", .secondary, "exclamationmark")
        case .unplaced: self.init("未归位", "暂无合适的文件夹", .orange, "questionmark")
        case .completed:
            switch entry.change {
            case .movedAndRenamed(let fromFolder, _, let fromName, _):
                self.init("已移动并改名", "从 \(Self.folderName(fromFolder))，原名 \(fromName)", .green, "arrow.right")
            case .moved(let from, _):
                self.init("已移动", "从 \(Self.folderName(from)) 移入", .green, "arrow.right")
            case .renamed(let from, _):
                self.init("已改名", "原名 \(from)", .green, "pencil")
            case .none:
                self.init("已整理", "保持不变", .green, "checkmark")
            }
        }
    }

    private init(_ title: String, _ detail: String?, _ color: Color, _ badge: String) {
        self.title = title
        self.detail = detail
        self.color = color
        self.badge = badge
    }

    private static func folderName(_ folder: String) -> String { folder.isEmpty ? "工作区根目录" : folder }
}

private struct ArchiveStatusCell: View {
    let item: ArchiveBrowserItem
    let selected: Bool

    var body: some View {
        let status = ArchiveItemStatus(item)
        VStack(alignment: .leading, spacing: 1) {
            Label { Text(status.title) } icon: {
                Image(systemName: status.badge).foregroundStyle(selected ? Color.primary : status.color)
            }.lineLimit(1)
            if let detail = status.detail, !detail.isEmpty {
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
        .help([status.title, status.detail].compactMap { $0 }.joined(separator: " · "))
    }
}

struct ArchiveBadgeLegend: View {
    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            AppStatusBadge("等待整理", severity: .pending)
            AppStatusBadge("处理中", severity: .inProgress)
            AppStatusBadge("移动 · 已更改位置", severity: .success)
            AppStatusBadge("改名 · 已更改名称", severity: .success)
            AppStatusBadge("跳过 · 保留原处", severity: .neutral)
            AppStatusBadge("排除 · 不参与整理", severity: .neutral)
            AppStatusBadge("失败 · 查看详情", severity: .error)
        }
    }
}
