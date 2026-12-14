import SwiftUI

/// Clearing a search returns to the screen where the search started.
struct OverviewLibraryState {
    var browsing = false
    var query = ""
    var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    var isVisible: Bool { browsing || !searchTerm.isEmpty }
}

struct OverviewToolLibrary: View {
    let query: String
    let source: SidebarDestination
    let onSelect: (SidebarDestination) -> Void
    let close: () -> Void
    @AppStorage(PinnedTools.storageKey) private var pins = PinnedTools()
    private let columns = [GridItem(.adaptive(minimum: 190), spacing: AppTokens.rowGap)]

    static func matches(_ query: String) -> [SidebarDestination] {
        let tools = SidebarDestination.workspaceItems.filter { $0 != .overview } + ToolSection.allCases.flatMap(\.destinations)
        guard !query.isEmpty else { return tools }
        // Return opens the first result. Favor names over matches in descriptions and aliases.
        return tools.filter { $0.matches(query) }.sorted {
            $0.title.localizedCaseInsensitiveContains(query) && !$1.title.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        let results = Self.matches(query)
        VStack(spacing: 0) {
            HStack(spacing: AppTokens.cardPadding) {
                AppFeatureTitle(query.isEmpty ? "全部工具" : "搜索结果")
                if !query.isEmpty { Text("\(results.count) 项").foregroundStyle(.secondary) }
                Spacer()
                Button("返回\(source.title)", action: close)
                    .buttonStyle(WorkspaceOutlineButtonStyle()).keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("workspace.library.close")
            }
            .padding(AppTokens.compactMargin)
            Divider()
            if results.isEmpty {
                ContentUnavailableView.search(text: query)
            } else if !query.isEmpty {
                ScrollView {
                    LazyVStack(spacing: AppTokens.inlineGap) {
                        ForEach(results) { item in
                            tool(item, opensOnReturn: item == results.first)
                        }
                    }
                    .padding(AppTokens.compactMargin)
                }
                .id(query)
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
        .onExitCommand(perform: close)
    }

    private func tool(_ item: SidebarDestination, opensOnReturn: Bool = false) -> some View {
        Button { onSelect(item) } label: {
            HStack(spacing: AppTokens.rowGap) {
                OverviewToolIcon(item, size: query.isEmpty ? 34 : 44)
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title).font(.headline)
                    if !query.isEmpty || item.section == nil {
                        Text(item.summary).font(.callout).foregroundStyle(.secondary)
                    }
                }
                if opensOnReturn {
                    Spacer()
                    Label("回车打开", systemImage: "return").font(.callout).foregroundStyle(Color.accentColor)
                        .padding(.trailing, 12)
                } else if item.section == nil {
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }
            }
            .padding(.leading, AppTokens.rowGap)
            .padding(.trailing, item.section == nil ? AppTokens.cardPadding : 38)
            .frame(maxWidth: .infinity, minHeight: query.isEmpty ? 56 : 72, alignment: .leading)
            .appSurface()
            .overlay {
                if opensOnReturn {
                    RoundedRectangle(cornerRadius: AppTokens.radiusCard)
                        .strokeBorder(Color.accentColor.opacity(0.4)).allowsHitTesting(false)
                }
            }
        }
        .buttonStyle(AppCardButtonStyle())
        .accessibilityIdentifier("workspace.library.\(item.rawValue)")
        .help(item.summary)
        .overlay(alignment: .trailing) {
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
}
