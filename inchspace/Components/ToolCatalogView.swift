import SwiftUI

struct ToolCatalogView: View {
    @State private var query = ""
    @State private var section: ToolSection?
    @AppStorage(PinnedTools.storageKey) private var pins = PinnedTools()
    @Environment(\.openDestination) private var open

    private var sections: [ToolSection] {
        section.map { [$0] } ?? ToolSection.allCases
    }

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack { AppFeatureTitle("工具目录"); Spacer(minLength: 16); searchField.frame(width: 245) }
                VStack(alignment: .leading, spacing: 10) { AppFeatureTitle("工具目录"); searchField }
            }
            .appFeatureHeaderBackground()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Picker("工具分类", selection: $section) {
                        Text("全部").tag(nil as ToolSection?)
                        ForEach(ToolSection.allCases) { Text($0.title).tag(Optional($0)) }
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()

                    if sections.allSatisfy({ matches(in: $0).isEmpty }) {
                        ContentUnavailableView.search(text: query).frame(maxWidth: .infinity, minHeight: 220)
                    } else {
                        ForEach(sections) { group in
                            let tools = matches(in: group)
                            if !tools.isEmpty {
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(group.title).font(.headline).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
                                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 228), spacing: 12)], alignment: .leading, spacing: 10) {
                                        ForEach(tools, content: toolCard)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(AppLayout.pagePadding)
                .frame(maxWidth: AppLayout.contentMaxWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func toolCard(_ item: SidebarDestination) -> some View {
        let isPinned = pins.destinations.contains(item)
        let pinAction = isPinned ? "取消固定" : "固定到侧栏"
        return HStack(spacing: 0) {
            Button { open(item) } label: {
                ToolSummaryRow(item: item, showsChevron: false)
                    .padding(.leading, 12).padding(.vertical, 12)
            }
            .buttonStyle(AppCardButtonStyle())
            .draggable(item)

            Button {
                if isPinned { pins.unpin(item) } else { pins.pin(item) }
            } label: {
                Image(systemName: isPinned ? "pin.fill" : "pin")
                    .foregroundStyle(isPinned ? AppPalette.pine : .secondary)
                    .frame(width: 32, height: 32).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(pinAction)
            .accessibilityLabel("\(item.title)，\(pinAction)")
            .padding(.trailing, 5)
        }
        .appSurface()
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("名称或关键词", text: $query).textFieldStyle(.plain)
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 11).frame(height: 32)
        .background(.primary.opacity(0.055), in: Capsule())
    }

    private func matches(in group: ToolSection) -> [SidebarDestination] {
        group.destinations.filter { $0.matches(query) }
    }
}

private struct ToolSummaryRow: View {
    let item: SidebarDestination
    var size: CGFloat = 36
    var showsChevron = true

    var body: some View {
        HStack(spacing: 11) {
            AppIconTile(symbol: item.systemImage, color: item.color, size: size)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(AppPalette.ink)
                Text(item.summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if showsChevron {
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
    }
}

struct ToolSearchView: View {
    let recent: [SidebarDestination]
    let navigate: (SidebarDestination) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var highlighted: SidebarDestination?
    @FocusState private var focused: Bool

    private var isSearching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var results: [SidebarDestination] {
        if isSearching { return SidebarDestination.allCases.filter { $0.matches(query) } }
        return recent.isEmpty ? SidebarDestination.quickTools + [.workspace, .catalog] : recent
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 13) {
                Image(systemName: "magnifyingglass").font(.title3).foregroundStyle(AppPalette.pine)
                TextField("搜索工具或功能", text: $query)
                    .font(.title3).textFieldStyle(.plain).focused($focused)
                    .onSubmit { if let target = highlighted ?? results.first { navigate(target) } }
                    .onKeyPress(.upArrow) { move(by: -1); return .handled }
                    .onKeyPress(.downArrow) { move(by: 1); return .handled }
                Button { dismiss() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .keyboardShortcut(.cancelAction).accessibilityLabel("关闭搜索")
            }
            .padding(.horizontal, 20).frame(height: 64)
            Divider()
            if results.isEmpty {
                ContentUnavailableView.search(text: query).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text(isSearching ? "搜索结果" : (recent.isEmpty ? "常用工具" : "最近使用"))
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal, 20).padding(.top, 13).padding(.bottom, 6)
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(results) { item in
                                Button { navigate(item) } label: {
                                    ToolSummaryRow(item: item, size: 32)
                                        .padding(.horizontal, 9).padding(.vertical, 6)
                                        .background(highlighted == item ? AppPalette.pine.opacity(0.11) : .clear, in: .rect(cornerRadius: 10))
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(highlighted == item ? .isSelected : [])
                                .id(item)
                            }
                        }
                        .padding(.horizontal, 10).padding(.bottom, 10)
                    }
                    .onChange(of: highlighted) { _, value in if let value { reader.scrollTo(value) } }
                }
            }
        }
        .background(AppPageBackground())
        .frame(width: 480, height: 350)
        .onAppear { highlighted = results.first; focused = true }
        .onChange(of: query) { _, _ in highlighted = results.first }
    }

    private func move(by delta: Int) {
        guard !results.isEmpty else { return }
        let index = highlighted.flatMap { results.firstIndex(of: $0) } ?? 0
        highlighted = results[min(max(0, index + delta), results.count - 1)]
    }
}
