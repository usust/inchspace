import SwiftUI

/// Clearing a search returns to the screen where the search started.
struct OverviewLibraryState {
    var browsing = false
    var query = "" {
        didSet { if oldValue != query { selectedID = nil } }
    }
    var kind: WorkspaceSearchKind = .all {
        didSet { if oldValue != kind { selectedID = nil } }
    }
    var selectedID: WorkspaceEntry.Target?

    func selection(in entries: [WorkspaceEntry]) -> WorkspaceEntry? {
        guard let selectedID else { return entries.first }
        return entries.first { $0.id == selectedID }
    }

    mutating func move(_ offset: Int, in entries: [WorkspaceEntry]) -> Bool {
        guard !entries.isEmpty else { return false }
        let current = entries.firstIndex { $0.id == selectedID } ?? 0
        selectedID = entries[min(max(0, current + offset), entries.count - 1)].id
        return true
    }

    var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    var isVisible: Bool { browsing || !searchTerm.isEmpty }
}

struct OverviewToolLibrary: View {
    let query: String
    let source: SidebarDestination
    @Binding var kind: WorkspaceSearchKind
    let browsing: Bool
    let results: [WorkspaceEntry]
    let selectedID: WorkspaceEntry.Target?
    let onSelect: (WorkspaceEntry.Target) -> Void
    let close: () -> Void
    let clear: () -> Void
    @State private var organizingPins = false
    private let columns = [GridItem(.adaptive(minimum: 190), spacing: AppTokens.rowGap)]

    static var toolEntries: [WorkspaceEntry] { matches("").map { WorkspaceEntry.tool($0) } }

    static func matches(_ query: String) -> [SidebarDestination] {
        let tools = SidebarDestination.workspaceItems.filter { $0 != .overview } + ToolSection.allCases.flatMap(\.destinations)
        guard !query.isEmpty else { return tools }
        // Favor names over matches in descriptions and aliases.
        return tools.filter { $0.matches(query) }.sorted {
            $0.title.localizedCaseInsensitiveContains(query) && !$1.title.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: AppTokens.rowGap) {
                if query.isEmpty { AppFeatureTitle("全部工具") }
                else {
                    WorkspaceTypeFilter(kind: $kind, choices: WorkspaceSearchKind.global)
                    Text("\(results.count) 项").font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer()
                if browsing {
                    if query.isEmpty {
                        Button { organizingPins = true } label: {
                            ViewThatFits(in: .horizontal) {
                                Label("整理工具收藏…", systemImage: "pin").fixedSize()
                                Image(systemName: "pin")
                            }
                        }
                        .buttonStyle(WorkspaceOutlineButtonStyle())
                        .accessibilityIdentifier("workspace.library.organizePins")
                        .accessibilityLabel("整理工具收藏").help("整理工具收藏")
                    }
                    Button("返回\(source.title)", action: close)
                        .buttonStyle(WorkspaceOutlineButtonStyle()).keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("workspace.library.close")
                } else {
                    Text("↑ ↓ 选择    ↩ 查看    Esc 取消").font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, AppTokens.cardPadding).frame(height: query.isEmpty ? 60 : 48)
            Divider()
            if !query.isEmpty {
                WorkspaceSearchResults(results: results, selectedID: selectedID, onSelect: onSelect,
                                       clear: { if kind != .all { kind = .all } else { clear() } },
                                       filtered: kind != .all)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: AppTokens.compactMargin) {
                        ForEach(SidebarDestination.workspaceItems.filter { $0 != .overview }) { tool($0) }
                        ForEach(ToolSection.allCases) { section in
                            AppSection(section.title) {
                                LazyVGrid(columns: columns, spacing: AppTokens.inlineGap) {
                                    ForEach(section.destinations) { item in tool(item) }
                                }
                            }
                        }
                    }
                    .padding(AppTokens.compactMargin)
                }
            }
        }
        .frame(maxWidth: AppTokens.browserWidth)
        .frame(maxWidth: .infinity)
        .onExitCommand { if !organizingPins { close() } }
        .sheet(isPresented: $organizingPins) { PinnedToolsEditor() }
    }

    private func tool(_ item: SidebarDestination) -> some View {
        Button { onSelect(.tool(item)) } label: {
            HStack(spacing: AppTokens.rowGap) {
                OverviewToolIcon(item, size: 34)
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title).font(.headline)
                    if item.section == nil {
                        Text(item.summary).font(.callout).foregroundStyle(.secondary)
                    }
                }
                if item.section == nil {
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }
            }
            .padding(.leading, AppTokens.rowGap)
            .padding(.trailing, item.section == nil ? AppTokens.cardPadding : 38)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .appSurface()
        }
        .buttonStyle(AppCardButtonStyle())
        .accessibilityIdentifier("workspace.library.\(item.rawValue)")
        .help(item.summary)
        .overlay(alignment: .trailing) { ToolPinButton(item: item) }
    }
}

private struct ToolPinButton: View {
    let item: SidebarDestination
    @AppStorage(PinnedTools.storageKey) private var pins = PinnedTools()

    var body: some View {
        if item.section != nil {
            let pinned = pins.destinations.contains(item)
            let action = pinned ? "取消固定" : "固定到收藏"
            Button {
                pins.toggle(item)
            } label: {
                Image(systemName: pinned ? "pin.fill" : "pin")
                    .foregroundStyle(pinned ? Color.accentColor : Color.secondary)
                    .frame(width: 32, height: AppTokens.minRowHeight).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(action) · \(item.title)").help(action)
            .padding(.trailing, 4)
        }
    }
}

struct WorkspaceTypeFilter: View {
    @Binding var kind: WorkspaceSearchKind
    let choices: [WorkspaceSearchKind]
    var body: some View {
        Picker("筛选类型", selection: $kind) {
            ForEach(choices) { type in Text(type.rawValue).tag(type) }
        }
        .labelsHidden().fixedSize().help("按资源类型筛选").accessibilityLabel("筛选类型")
    }
}

struct WorkspaceSearchResults: View {
    let results: [WorkspaceEntry]
    let selectedID: WorkspaceEntry.Target?
    let onSelect: (WorkspaceEntry.Target) -> Void
    var clear: (() -> Void)? = nil
    var filtered = false
    var launchpad: LaunchpadRepository? = nil
    var repair: ((LaunchItem) -> Void)? = nil

    var body: some View {
        if results.isEmpty {
            ContentUnavailableView {
                Label("没有匹配项", systemImage: "magnifyingglass")
            } actions: {
                if let clear { Button(filtered ? "显示全部类型" : "清除搜索", action: clear) }
            }
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(results) { entry in
                            result(entry).id(entry.id)
                        }
                    }.padding(8)
                }
                .onChange(of: selectedID, initial: true) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
        }
    }

    @ViewBuilder private func result(_ entry: WorkspaceEntry) -> some View {
        let selected = selectedID == entry.id
        let item = localItem(for: entry)
        let unavailable = item?.isAvailable == false
        HStack(spacing: 0) {
            Button { onSelect(entry.id) } label: {
                HStack(spacing: AppTokens.rowGap) {
                    // Searching across categories must not fetch an unrelated website's icon.
                    if let item, item.category != .website {
                        LaunchpadIconImage(item: item, size: 34).saturation(unavailable ? 0 : 1)
                    } else if case .shortcut(_, let category) = entry.id {
                        AppIconTile(symbol: category.librarySymbol)
                    } else {
                        OverviewToolIcon(entry.id.page, size: 32)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.title).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                        Text(entry.subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    if selected {
                        if case .shortcut = entry.id, launchpad == nil {
                            Text("在启动台查看").font(.callout).foregroundStyle(.secondary)
                        }
                        Image(systemName: "return").foregroundStyle(Color.accentColor)
                            .accessibilityLabel(launchpad == nil ? "回车查看" : "回车打开")
                    }
                }.padding(.horizontal, AppTokens.rowGap).frame(height: 54).contentShape(Rectangle())
            }
            .buttonStyle(AppCardButtonStyle()).help("\(entry.title) · \(entry.subtitle)")
            .accessibilityAddTraits(selected ? .isSelected : [])
            if case .tool(let tool) = entry.id { ToolPinButton(item: tool) }
            if let item, unavailable, let repair {
                Button(item.category == .website ? "编辑网站…" : "重新定位…") { repair(item) }
                    .padding(.trailing, 8)
            }
        }
        .background(selected ? Color.accentColor.opacity(0.12) : .clear, in: .rect(cornerRadius: AppTokens.radiusCard))
    }

    private func localItem(for entry: WorkspaceEntry) -> LaunchItem? {
        guard case .shortcut(let id, _) = entry.id else { return nil }
        return launchpad?.item(withID: id)
    }
}
