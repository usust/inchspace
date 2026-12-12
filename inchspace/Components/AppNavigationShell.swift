import SwiftUI

struct AppNavigationShell<Detail: View>: View {
    @Binding var selection: SidebarDestination
    @ViewBuilder var detail: (SidebarDestination) -> Detail
    @State private var visibility = NavigationSplitViewVisibility.all
    @State private var searchRequest = 0
    @State private var endSearchRequest = 0
    @State private var launchpadRequest = 0
    @State private var hasInlineEdits = false
    @State private var pendingLaunchpad: LaunchpadNavigation?
    @State private var showsShortcuts = false
    @State private var toolLibrary = OverviewLibraryState()
    @State private var history = WorkspaceHistory()
    @AppStorage(RecentTools.storageKey) private var recent = RecentTools()
    @AppStorage(PinnedTools.storageKey) private var pins = PinnedTools()
    @AppStorage("overview.showFavorites") private var showFavorites = false

    private var sidebarSelection: Binding<SidebarDestination?> {
        Binding(get: { selection }, set: { item in
            guard let item else { return }
            if item == .workspace && selection != .workspace && hasInlineEdits {
                pendingLaunchpad = .direct
            } else if item == selection {
                dismissLibrary()
                // Reopening the launchpad returns to app favorites from any category or group.
                if item == .workspace { launchpadRequest += 1 }
            } else {
                selection = item
            }
        })
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $visibility) {
            AppSidebar(selection: sidebarSelection)
        } detail: {
            GeometryReader { geometry in
                // Browsing tools must not discard the current page's filters, selection, or drafts.
                ZStack(alignment: .topLeading) {
                    detail(selection)
                        .environment(\.workspaceDestination, selection)
                        .environment(\.launchpadRequest, launchpadRequest)
                        .id(selection)
                        .onPreferenceChange(UnsavedInlineEdits.self) { hasInlineEdits = $0 }
                        .disabled(toolLibrary.isVisible)
                        .allowsHitTesting(!toolLibrary.isVisible)
                        .accessibilityHidden(toolLibrary.isVisible)
                    if toolLibrary.isVisible {
                        OverviewToolLibrary(query: toolLibrary.searchTerm, source: selection,
                                            onSelect: { sidebarSelection.wrappedValue = $0 }, close: dismissLibrary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                            .background(Color(nsColor: .windowBackgroundColor))
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
                .clipped()
                .toolbar { workspaceToolbar(width: geometry.size.width) }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onGeometryChange(for: Bool.self) { $0.size.width < AppTokens.sidebarBreakpoint } action: { isCompact in
            visibility = isCompact ? .detailOnly : .all
        }
        .environment(\.openDestination, OpenDestinationAction(selection: sidebarSelection))
        .environment(\.overviewLibrary, $toolLibrary)
        .focusedSceneValue(\.toolSearchContext, ToolSearchContext(destination: selection, libraryVisible: toolLibrary.isVisible))
        .onChange(of: selection) { previous, item in
            history.visit(from: previous, to: item)
            recent.record(item)
            dismissLibrary()
        }
        .onChange(of: toolLibrary.browsing) { _, browsing in
            if browsing { searchRequest += 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: .inchspaceShowToolSearch)) { _ in
            searchRequest += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .inchspaceGoToTool)) { event in
            if let item = event.object as? SidebarDestination { sidebarSelection.wrappedValue = item }
        }
        .onReceive(NotificationCenter.default.publisher(for: .inchspaceSelectTerminal)) { _ in
            sidebarSelection.wrappedValue = .terminal
        }
        .onReceive(NotificationCenter.default.publisher(for: .inchspaceCreateFileSync)) { _ in
            sidebarSelection.wrappedValue = .fileSync
        }
        .onReceive(NotificationCenter.default.publisher(for: .inchspaceShowShortcuts)) { _ in showsShortcuts = true }
        .sheet(isPresented: $showsShortcuts) { ShortcutReferenceView() }
        .confirmationDialog("\(selection.title)中有未保存的更改", isPresented: Binding(
            get: { pendingLaunchpad != nil }, set: { if !$0 { pendingLaunchpad = nil } }
        ), titleVisibility: .visible, presenting: pendingLaunchpad) { request in
            Button("放弃更改并打开启动台", role: .destructive) {
                if let destination = request.confirm(in: &history) { selection = destination }
            }
            Button("继续编辑", role: .cancel) { dismissLibrary() }
        }
    }

    private func dismissLibrary() {
        toolLibrary = OverviewLibraryState()
        endSearchRequest += 1
    }

    @ToolbarContentBuilder private func workspaceToolbar(width: CGFloat) -> some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            historyButton(.back)
            historyButton(.forward)
        }
        AppToolbar(destination: selection, browsing: toolLibrary.isVisible)
        ToolbarSpacer(.flexible, placement: .primaryAction)
        if visibility == .detailOnly && (selection != .workspace || toolLibrary.isVisible) {
            ToolbarItem(id: "workspace-launchpad", placement: .primaryAction) {
                Button("启动台", systemImage: "square.grid.3x3") { sidebarSelection.wrappedValue = .workspace }
                    .accessibilityIdentifier("workspace.launchpad")
                    .help("打开启动台（⇧⌘L）")
            }
        }
        ToolbarItem(id: "overview-search", placement: .primaryAction) {
            toolSearch.frame(width: min(300, max(160, width * 0.40)))
        }.sharedBackgroundVisibility(.hidden)
        if toolLibrary.isVisible {
            ToolbarItem(id: "close-library", placement: .primaryAction) {
                Button("关闭工具库", systemImage: "xmark", action: dismissLibrary).help("返回\(selection.title)（Esc）")
            }
        } else if selection == .overview {
            ToolbarItem(id: "overview-options", placement: .primaryAction) {
                Menu("总览显示选项", systemImage: "slider.horizontal.3") {
                    Picker("工具区域", selection: $showFavorites) {
                        Text("最近使用").tag(false)
                        Text("收藏").tag(true)
                    }
                    .pickerStyle(.inline)
                }.menuIndicator(.hidden).help("选择展示最近使用或收藏的工具")
            }
        } else if selection.section != nil {
            ToolbarItem(id: "workspace-pin", placement: .primaryAction) {
                let pinned = pins.destinations.contains(selection)
                let title = pinned ? "取消固定" : "固定到收藏"
                Button(title, systemImage: pinned ? "pin.fill" : "pin") { pins.toggle(selection) }
                    .foregroundStyle(pinned ? Color.accentColor : .secondary)
                    .accessibilityIdentifier("workspace.pin")
                    .help("\(title) · \(selection.title)")
            }
        } else {
            ToolbarItem(id: "workspace-library", placement: .primaryAction) {
                Button("全部工具", systemImage: "square.grid.2x2") { toolLibrary = OverviewLibraryState(browsing: true) }
                    .help("浏览全部工具")
            }
        }
    }

    private var toolSearch: some View {
        LocalToolSearchField(prompt: "搜索工具", text: $toolLibrary.query, focusRequest: searchRequest,
                             endEditingRequest: endSearchRequest, onCancel: dismissLibrary, onSubmit: {
            let query = toolLibrary.searchTerm
            guard !query.isEmpty, let first = OverviewToolLibrary.matches(query).first else { return }
            sidebarSelection.wrappedValue = first
        })
        .background {
            RoundedRectangle(cornerRadius: 10)
                .fill(AppTokens.surfaceInset)
                .strokeBorder(AppTokens.separator.opacity(0.6), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .trailing) {
            if toolLibrary.query.isEmpty {
                Text(selection == .terminal ? "⇧⌘ P" : "⌘ K").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(AppTokens.surfaceHover, in: .rect(cornerRadius: 5))
                    .padding(.trailing, 8).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }

    private func historyButton(_ direction: WorkspaceHistory.Direction) -> some View {
        let target = toolLibrary.isVisible ? (direction == .back ? selection : nil) : history.destination(direction)
        let title = direction == .back ? "后退" : "前进"
        return Button(title, systemImage: direction == .back ? "chevron.backward" : "chevron.forward") {
            if toolLibrary.isVisible {
                dismissLibrary()
            } else if target == .workspace && hasInlineEdits {
                // Don't move the cursor until the user chooses to leave the editor.
                pendingLaunchpad = .history(direction)
            } else if let item = history.move(direction) {
                sidebarSelection.wrappedValue = item
            }
        }
        .disabled(target == nil)
        .accessibilityIdentifier(direction == .back ? "workspace.history.back" : "workspace.history.forward")
        .help(target.map { "\(title)到\($0.title)" } ?? title)
    }
}

/// Preserve the forward branch when the user confirms a previously deferred Back or Forward action.
enum LaunchpadNavigation {
    case direct
    case history(WorkspaceHistory.Direction)

    func confirm(in history: inout WorkspaceHistory) -> SidebarDestination? {
        switch self {
        case .direct: return .workspace
        case let .history(direction):
            guard history.destination(direction) == .workspace else { return nil }
            return history.move(direction)
        }
    }
}

/// Inline editors do not attach an NSWindow sheet, so the launch shortcut cannot detect them through AppKit.
struct UnsavedInlineEdits: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

extension EnvironmentValues {
    @Entry var overviewLibrary: Binding<OverviewLibraryState> = .constant(OverviewLibraryState())
    @Entry var workspaceDestination: SidebarDestination?
    @Entry var launchpadRequest = 0
}

/// Window navigation includes the overview and launchpad, unlike the persisted recent tools.
struct WorkspaceHistory {
    enum Direction: Int { case back = -1, forward = 1 }
    private var pages: [SidebarDestination] = []
    private var index = 0

    mutating func visit(from old: SidebarDestination, to new: SidebarDestination) {
        if pages.isEmpty { pages = [old] }
        guard pages[index] != new else { return }
        pages.removeSubrange((index + 1)...)
        pages.append(new)
        if pages.count > 64 { pages.removeFirst() }
        index = pages.count - 1
    }

    func destination(_ direction: Direction) -> SidebarDestination? {
        let next = index + direction.rawValue
        return pages.indices.contains(next) ? pages[next] : nil
    }

    mutating func move(_ direction: Direction) -> SidebarDestination? {
        guard let item = destination(direction) else { return nil }
        index += direction.rawValue
        return item
    }
}

protocol WorkspacePage: View {
    associatedtype PageContent: View
    @ViewBuilder var pageContent: PageContent { get }
}

extension WorkspacePage { var body: some View { pageContent } }

extension Notification.Name {
    static let inchspaceShowToolSearch = Notification.Name("inchspace.showToolSearch")
    static let inchspaceGoToTool = Notification.Name("inchspace.goToTool")
    static let inchspaceShowShortcuts = Notification.Name("inchspace.showShortcuts")
}
