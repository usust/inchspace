import SwiftUI

/// Shortcuts stay in place while their pages are open, including during favorite reordering.
struct WorkspaceSidebarItems {
    let shortcuts: [SidebarDestination]
    let favorites: [SidebarDestination]

    init(pins: PinnedTools) {
        favorites = pins.destinations
        shortcuts = favorites.contains(.runner) ? [] : [.runner]
    }

    /// Reserve rows for the open-page list, then use only whole rows for favorites.
    func visibleFavorites(height: CGFloat, row: CGFloat, heading: CGFloat, opened: Int) -> Int {
        let headers = (opened > 0 ? heading : 0) + (favorites.isEmpty ? 0 : heading)
        let capacity = max(0, Int((height - headers) / row) - shortcuts.count - min(opened, 4))
        return min(favorites.count, capacity)
    }
}

struct AppSidebar: View {
    static let idealWidth: CGFloat = 230

    @Binding var selection: SidebarDestination?
    let openPages: [SidebarDestination]
    var reselectRequest = 0
    let close: (SidebarDestination) -> Void
    @AppStorage(PinnedTools.storageKey) private var pins = PinnedTools()
    @State private var compact = false
    @State private var organizingPins = false
    @Environment(\.overviewLibrary) private var library
    @Environment(\.openSettings) private var openSettings
    @Environment(\.colorScheme) private var scheme

    private var activeTool: SidebarDestination? {
        library.wrappedValue.browsing ? nil : selection
    }

    private var selectedPage: SidebarDestination? {
        guard let activeTool, openPages.contains(activeTool) else { return nil }
        return activeTool
    }

    private var rowHeight: CGFloat { compact ? 33 : 38 }
    private var headingHeight: CGFloat { compact ? 34 : 46 }

    var body: some View {
        let items = WorkspaceSidebarItems(pins: pins)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable().frame(width: 30, height: 30).accessibilityHidden(true)
                Text("inchspace").font(.system(size: 19, weight: .semibold))
            }
            .padding(.horizontal, AppTokens.compactMargin).padding(.vertical, compact ? 9 : AppTokens.cardPadding)
            VStack(spacing: 0) {
                ForEach(SidebarDestination.workspaceItems) { row($0) }
                navigationButton("全部工具", icon: "square.grid.2x2", selected: library.wrappedValue.browsing) {
                    library.wrappedValue = OverviewLibraryState(browsing: true)
                }
                .help("搜索或浏览全部工具（⇧⌘P）")
                .accessibilityIdentifier("workspace.sidebar.library")
            }
            .padding(.horizontal, AppTokens.cardPadding)
            GeometryReader { region in
                let count = items.visibleFavorites(height: region.size.height, row: rowHeight, heading: headingHeight, opened: openPages.count)
                let visible = Array(items.favorites.prefix(count))
                let quickHeight = CGFloat(items.shortcuts.count + count) * rowHeight + (items.favorites.isEmpty ? 0 : headingHeight)
                VStack(spacing: 0) {
                    List {
                        ForEach(items.shortcuts) { row($0) }
                        if !items.favorites.isEmpty {
                            heading("收藏")
                                .overlay(alignment: .bottomTrailing) {
                                    if count < items.favorites.count { moreFavorites(Array(items.favorites.dropFirst(count))) }
                                }
                            ForEach(visible) { row($0) }
                                .onMove { offsets, index in pins.move(from: offsets, to: index, in: visible) }
                        }
                    }
                    .listStyle(.plain).scrollContentBackground(.hidden)
                    .environment(\.defaultMinListRowHeight, rowHeight - 1)
                    .contentMargins(.vertical, 0, for: .scrollContent)
                    .padding(.horizontal, 8)
                    .frame(height: quickHeight)
                    if !openPages.isEmpty {
                        heading("已打开", count: openPages.count).padding(.horizontal, AppTokens.cardPadding)
                        let available = region.size.height - quickHeight - headingHeight
                        openPageList.frame(height: max(0, floor(available / rowHeight) * rowHeight))
                    }
                }
            }
            navigationButton("设置", icon: "gearshape") { openSettings() }
                .help("打开设置（⌘,）").padding(.horizontal, AppTokens.cardPadding).padding(.vertical, compact ? 5 : 10)
        }
        .onGeometryChange(for: Bool.self) { $0.size.height < 650 } action: { compact = $0 }
        .foregroundStyle(scheme == .dark ? Color.white.opacity(0.93) : Color.black.opacity(0.86))
        .background {
            LinearGradient(colors: [.indigo.opacity(0.045), .blue.opacity(0.07), .indigo.opacity(0.035)],
                           startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea()
        }
        .navigationSplitViewColumnWidth(min: 200, ideal: Self.idealWidth, max: 300)
        .sheet(isPresented: $organizingPins) { PinnedToolsEditor() }
    }

    private func moreFavorites(_ remaining: [SidebarDestination]) -> some View {
        Menu("更多 \(remaining.count) 项") {
            Button("整理工具收藏…", systemImage: "list.bullet") { organizingPins = true }
                .accessibilityIdentifier("workspace.sidebar.organizePins")
            Divider()
            ForEach(remaining) { item in
                Button(item.title, systemImage: rowSymbol(item)) { selection = item }
            }
            Divider()
            Menu("调整单项") {
                ForEach(remaining) { item in
                    Menu(item.title) {
                        Button("移到首位") { pins.move(item, .first) }
                        pinMenu(item)
                    }
                }
            }
        }
        .menuStyle(.borderlessButton).fixedSize().font(.callout)
        .padding(.trailing, 10).padding(.bottom, 2)
        .accessibilityLabel("显示其余 \(remaining.count) 个收藏")
    }

    private var openPageList: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(openPages) { row($0, opened: true).id($0) }
                }
                .padding(.horizontal, AppTokens.cardPadding)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: selectedPage, initial: true) { _, page in
                if let page { scroll.scrollTo(page) }
            }
            .onChange(of: reselectRequest) {
                if let selectedPage { scroll.scrollTo(selectedPage) }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { _ in
                if let selectedPage { scroll.scrollTo(selectedPage) }
            }
        }
    }

    private func heading(_ title: String, count: Int? = nil) -> some View {
        HStack {
            Text(title)
            Spacer()
            if let count { Text("\(count)").monospacedDigit() }
        }
        .font(.callout.weight(.medium)).opacity(0.65)
        .padding(.horizontal, 14).padding(.bottom, 4).frame(height: headingHeight, alignment: .bottom)
        .overlay(alignment: .top) { Divider().padding(.horizontal, 12).padding(.top, compact ? 6 : 12) }
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
        .listRowInsets(EdgeInsets()).listRowSeparator(.hidden)
    }

    private func row(_ item: SidebarDestination, opened: Bool = false) -> some View {
        let selected = opened ? selectedPage == item : activeTool == item && selectedPage == nil
        let id = opened ? "workspace.sidebar.open.\(item.rawValue)" : "workspace.sidebar.\(item.rawValue)"
        return navigationButton(item.title, icon: rowSymbol(item), selected: selected,
                                shortcut: !opened && item == .workspace ? "⇧⌘L" : nil,
                                trailingInset: opened ? 36 : 12) {
            selection = item
        }
        .help(item.summary)
        .contextMenu { pinMenu(item) }
        .accessibilityActions { pinMenu(item) }
        .accessibilityIdentifier(id)
        .overlay(alignment: .trailing) {
            if opened {
                SidebarCloseButton(page: item, selected: selected) { close(item) }
                    .padding(.trailing, 6)
            }
        }
    }

    private func navigationButton(_ title: String, icon: String, selected: Bool = false,
                                  shortcut: String? = nil, trailingInset: CGFloat = 12,
                                  action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).frame(width: 20).font(.system(size: 17)).accessibilityHidden(true)
                Text(title).font(.system(size: 15, weight: selected ? .semibold : .medium)).lineLimit(1)
                if let shortcut {
                    Spacer(minLength: 0)
                    Text(shortcut).font(.callout.weight(.medium)).fixedSize()
                        .opacity(selected ? 0.9 : 0.65).accessibilityHidden(true)
                }
            }
            .foregroundStyle(selected ? .white : scheme == .dark ? Color.white.opacity(0.93) : Color.black.opacity(0.86))
            .padding(.leading, 12).padding(.trailing, trailingInset)
            .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(SidebarButtonStyle(selected: selected)).listRowInsets(EdgeInsets()).listRowSeparator(.hidden)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private func pinMenu(_ item: SidebarDestination) -> some View {
        if item.section != nil {
            if let index = pins.destinations.firstIndex(of: item) {
                Button("取消固定", systemImage: "pin.slash") { pins.unpin(item) }
                if index > 0 { Button("向上移动") { pins.move(item, .up) } }
                if index + 1 < pins.destinations.count { Button("向下移动") { pins.move(item, .down) } }
            } else {
                Button("固定到收藏", systemImage: "pin") { pins.pin(item) }
            }
        }
    }

    private func rowSymbol(_ item: SidebarDestination) -> String {
        switch item {
        case .overview: return "house"
        case .hotspot: return "dot.radiowaves.left.and.right"
        default: return item.systemImage
        }
    }
}

private struct SidebarCloseButton: View {
    let page: SidebarDestination
    let selected: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var hovered = false

    var body: some View {
        let label = "关闭\(page.title)页面"
        let tint: Color = selected || scheme == .dark ? .white : .black
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint.opacity(hovered || selected ? 1 : 0.63))
                .frame(width: 24, height: 24)
                .background(tint.opacity(hovered ? 0.16 : 0), in: .rect(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovered = $0 }
        .accessibilityIdentifier("workspace.sidebar.close.\(page.rawValue)")
        .accessibilityLabel(label).help(label)
    }
}

private struct SidebarButtonStyle: ButtonStyle {
    let selected: Bool
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(selected ? Color.accentColor : (hovered ? AppTokens.surfaceHover : .clear),
                        in: .rect(cornerRadius: AppTokens.radiusControl))
            .opacity(configuration.isPressed ? 0.74 : 1)
            .onHover { hovered = $0 }
    }
}
