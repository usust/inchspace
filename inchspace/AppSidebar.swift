import SwiftUI

/// Keep a tool opened from search, a menu, or another page visible even when it isn't pinned.
struct WorkspaceSidebarItems {
    let shortcuts: [SidebarDestination]
    let favorites: [SidebarDestination]
    let current: SidebarDestination?

    init(selection: SidebarDestination?, pins: PinnedTools) {
        let main: [SidebarDestination] = [.runner, .servers, .fileSync, .terminal]
        favorites = pins.destinations
        shortcuts = main.filter { !pins.destinations.contains($0) }
        if let selection, !SidebarDestination.workspaceItems.contains(selection),
           !main.contains(selection), !favorites.contains(selection) {
            current = selection
        } else {
            current = nil
        }
    }
}

struct AppSidebar: View {
    static let idealWidth: CGFloat = 230

    @Binding var selection: SidebarDestination?
    @AppStorage(PinnedTools.storageKey) private var pins = PinnedTools()
    @State private var compact = false
    @Environment(\.overviewLibrary) private var library
    @Environment(\.openSettings) private var openSettings
    @Environment(\.colorScheme) private var scheme

    private var activeTool: SidebarDestination? {
        library.wrappedValue.isVisible ? nil : selection
    }

    private var rowHeight: CGFloat { compact ? 33 : 38 }

    var body: some View {
        let items = WorkspaceSidebarItems(selection: selection, pins: pins)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable().frame(width: 30, height: 30).accessibilityHidden(true)
                Text("inchspace").font(.system(size: 19, weight: .semibold))
            }
            .padding(.horizontal, AppTokens.compactMargin).padding(.vertical, compact ? 9 : AppTokens.cardPadding)
            VStack(spacing: 0) {
                ForEach(SidebarDestination.workspaceItems, content: row)
                navigationButton("全部工具", icon: "square.grid.2x2", selected: library.wrappedValue.isVisible) {
                    library.wrappedValue = OverviewLibraryState(browsing: true)
                }
                .help("搜索或浏览全部工具（⇧⌘P）")
                .accessibilityIdentifier("workspace.sidebar.library")
            }
            .padding(.horizontal, AppTokens.cardPadding)
            ScrollViewReader { scroll in
                List {
                    ForEach(items.shortcuts, content: row)
                    if !items.favorites.isEmpty {
                        heading("收藏")
                        ForEach(items.favorites, content: row)
                            .onMove { offsets, index in pins.move(from: offsets, to: index) }
                    }
                    if let current = items.current {
                        heading("当前工具")
                        row(current)
                    }
                }
                .listStyle(.plain).scrollContentBackground(.hidden)
                .environment(\.defaultMinListRowHeight, rowHeight - 1)
                .padding(.horizontal, 8)
                .onChange(of: activeTool, initial: true) { _, item in
                    if let item, !SidebarDestination.workspaceItems.contains(item) { scroll.scrollTo(item) }
                    else if let first = items.shortcuts.first ?? items.favorites.first { scroll.scrollTo(first, anchor: .top) }
                }
                .onChange(of: pins.rawValue) {
                    if let activeTool, !SidebarDestination.workspaceItems.contains(activeTool) { scroll.scrollTo(activeTool) }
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
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.callout.weight(.medium)).opacity(0.65)
            .padding(.leading, 14).padding(.top, compact ? 6 : 12).frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .top) { Divider().padding(.horizontal, 12) }
            .padding(.top, compact ? 6 : 12).accessibilityAddTraits(.isHeader)
            .listRowSeparator(.hidden)
    }

    private func row(_ item: SidebarDestination) -> some View {
        navigationButton(item.title, icon: rowSymbol(item), selected: activeTool == item,
                         shortcut: item == .workspace ? "⇧⌘L" : nil) {
            selection = item
        }
        .help(item.summary)
        .contextMenu { pinMenu(item) }
        .accessibilityActions { pinMenu(item) }
        .accessibilityIdentifier("workspace.sidebar.\(item.rawValue)")
        .id(item)
    }

    private func navigationButton(_ title: String, icon: String, selected: Bool = false,
                                  shortcut: String? = nil, action: @escaping () -> Void) -> some View {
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
            .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(SidebarButtonStyle(selected: selected)).listRowInsets(EdgeInsets()).listRowSeparator(.hidden)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private func pinMenu(_ item: SidebarDestination) -> some View {
        if item.section != nil {
            if let index = pins.destinations.firstIndex(of: item) {
                Button("取消固定", systemImage: "pin.slash") { pins.unpin(item) }
                if index > 0 { Button("向上移动") { pins.move(from: [index], to: index - 1) } }
                if index + 1 < pins.destinations.count { Button("向下移动") { pins.move(from: [index], to: index + 2) } }
            } else {
                Button("固定到收藏", systemImage: "pin") { pins.pin(item) }
            }
        }
    }

    private func rowSymbol(_ item: SidebarDestination) -> String {
        switch item {
        case .overview: return "house"
        case .runner: return "waveform.path.ecg"
        case .fileSync: return "icloud"
        case .hotspot: return "dot.radiowaves.left.and.right"
        default: return item.systemImage
        }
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
