import SwiftUI

/// A deferred tool action must never run until the current editor can be left safely.
@MainActor
struct WorkspaceRoute {
    let destination: SidebarDestination
    var historyDirection: WorkspaceHistory.Direction?
    var target: WorkspaceEntry.Target?
    var isStillValid: (() -> Bool)?
    var perform: (@MainActor () -> Void)?

    init(destination: SidebarDestination, historyDirection: WorkspaceHistory.Direction? = nil,
         perform: (@MainActor () -> Void)? = nil) {
        self.destination = destination
        self.historyDirection = historyDirection
        self.perform = perform
    }

    init(destination: SidebarDestination, historyDirection: WorkspaceHistory.Direction? = nil,
         target: WorkspaceEntry.Target, isStillValid: @escaping () -> Bool, perform: @escaping @MainActor () -> Void) {
        self.destination = destination
        self.historyDirection = historyDirection
        self.target = target
        self.isStillValid = isStillValid
        self.perform = perform
    }

    static func review(_ target: WorkspaceEntry.Target, center: NotificationCenter = .default) {
        center.post(name: .inchspaceGoToTool, object: target)
    }

    static func request(_ destination: SidebarDestination, center: NotificationCenter = .default,
                        perform: @escaping @MainActor () -> Void) {
        let route = WorkspaceRoute(destination: destination, perform: perform)
        center.post(name: .inchspaceGoToTool, object: route)
    }
}

enum WorkspaceChange {
    case open(WorkspaceRoute)
    case close(SidebarDestination)

    func leaves(_ selection: SidebarDestination) -> Bool {
        switch self {
        case .open(let route): route.destination != selection
        case .close(let page): page == selection
        }
    }

    var confirmationTitle: String {
        switch self {
        case .open(let route): "放弃更改并打开\(route.destination.title)"
        case .close: "放弃更改并关闭页面"
        }
    }
}

struct AppNavigationShell<Detail: View>: View {
    @Binding var selection: SidebarDestination
    var routeCenter: NotificationCenter = .default
    var sources: WorkspaceSources? = nil
    @ViewBuilder var detail: (SidebarDestination) -> Detail
    @State private var visibility = NavigationSplitViewVisibility.all
    @State private var searchRequest = 0
    @State private var endSearchRequest = 0
    @State private var reselectRequest = 0
    @State private var hasInlineEdits = false
    @State private var editorPresented = false
    @State private var pendingChange: WorkspaceChange?
    @State private var showsShortcuts = false
    @State private var showsActivity = false
    @State private var customizesOverview = false
    @State private var expiredTarget = false
    @State private var searchIndex = WorkspaceSearchIndex()
    @AppStorage(WorkspaceRecentResources.storageKey) private var viewed = WorkspaceRecentResources()
    @State private var issues: [WorkspaceEntry] = []
    @ObservedObject private var outputInbox = FeatureOutputInbox.shared
    @State private var toolLibrary = OverviewLibraryState()
    @State private var navigation = WorkspaceNavigation()
    @AppStorage(RecentTools.storageKey) private var recent = RecentTools()
    @AppStorage(PinnedTools.storageKey) private var pins = PinnedTools()
    @AppStorage("overview.showFavorites") private var showFavorites = false

    private var searchResults: [WorkspaceEntry] {
        let query = toolLibrary.searchTerm
        guard !query.isEmpty else { return [] }
        let catalog = sources?.searchCatalog ?? OverviewToolLibrary.toolEntries
        return searchIndex.matches(query, entries: catalog, kind: toolLibrary.kind, from: selection, recent: viewed.targets)
    }

    private func valid(_ target: WorkspaceEntry.Target) -> Bool {
        if case .tool = target { return true }
        return sources?.isValid(target) == true
    }

    private func review(_ target: WorkspaceEntry.Target) {
        guard valid(target) else { expiredTarget = true; return }
        request(.open(sources?.route(to: target) ?? WorkspaceRoute(destination: target.page)))
    }

    private func reviewIssue(_ target: WorkspaceEntry.Target) {
        guard let sources else { expiredTarget = true; return }
        if sources.isPending(target) {
            var route = sources.route(to: target)
            route.isStillValid = { sources.isPending(target) }
            openAndMarkRead(route, target: target)
        } else if outputInbox.containsOpen(target), valid(target) {
            openAndMarkRead(sources.route(to: target), target: target)
        } else {
            expiredTarget = true
        }
    }

    private func openAndMarkRead(_ route: WorkspaceRoute, target: WorkspaceEntry.Target) {
        var route = route
        let perform = route.perform
        route.perform = { [outputInbox] in
            perform?()
            outputInbox.markRead(target)
        }
        request(.open(route))
    }

    private var activity: WorkspaceActivity {
        WorkspaceActivity(items: visibleIssues, showAll: { showsActivity = true }, review: review,
                          reviewIssue: reviewIssue, unread: { outputInbox.isUnread($0) },
                          recent: { sources.map { viewed.entries(in: $0) } ?? [] }, recordProjectSelection: { id in
                              guard valid(.project(id)), navigation.recordProject(id, on: selection,
                                      selectedID: sources?.extras?.selectedProjectID()) else { return }
                              viewed.record(.project(id))
                          })
    }

    private var visibleIssues: [WorkspaceEntry] {
        let live = Set(issues.map(\.id))
        return WorkspaceActivity.distinct(issues + outputInbox.workspaceEntries.filter { !live.contains($0.id) })
    }

    private var sidebarSelection: Binding<SidebarDestination?> {
        Binding(get: { selection }, set: { item in
            guard let item else { return }
            request(.open(WorkspaceRoute(destination: item)))
        })
    }

    private func request(_ change: WorkspaceChange) {
        guard pendingChange == nil, !editorPresented else { return }
        if hasInlineEdits && change.leaves(selection) {
            pendingChange = change
        } else { apply(change) }
    }

    private func apply(_ change: WorkspaceChange) {
        switch change {
        case .close(let page):
            let next = navigation.close(page, selection: selection)
            if next != selection {
                ToolSettingsRequest.shared.action = nil
                PetSettingsRequest.shared.query = nil
                selection = next
            }
        case .open(let route):
            guard route.isStillValid?() != false else {
                dismissLibrary()
                expiredTarget = true
                return
            }
            if let direction = route.historyDirection {
                let expected = route.target ?? .tool(route.destination)
                guard navigation.history.target(direction, valid: valid) == expected else { expiredTarget = true; return }
                _ = navigation.history.moveTarget(direction, valid: valid)
            } else if let target = route.target {
                navigation.history.visit(from: selection, target: target, selectedProjectID: sources?.extras?.selectedProjectID())
            }
            if let target = route.target, target.canRemember { viewed.record(target) }
            dismissLibrary()
            ToolSettingsRequest.shared.action = nil
            PetSettingsRequest.shared.query = nil
            if selection == route.destination { reselectRequest += 1 }
            else { selection = route.destination }
            route.perform?()
        }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $visibility) {
            AppSidebar(selection: sidebarSelection, openPages: navigation.openPages, reselectRequest: reselectRequest) {
                request(.close($0))
            }
        } detail: {
            GeometryReader { geometry in
                // Browsing tools must not discard the current page's filters, selection, or drafts.
                ZStack(alignment: .topLeading) {
                    detail(selection)
                        .environment(\.workspaceDestination, selection)
                        .environment(\.compactToolHeader, geometry.size.height < 650)
                        .environment(\.workspaceActivity, activity)
                        .environment(\.launchpadRequest, reselectRequest)
                        .id(selection)
                        .onPreferenceChange(UnsavedInlineEdits.self) { hasInlineEdits = $0 }
                        .onPreferenceChange(WorkspaceEditorPresented.self) { editorPresented = $0 }
                        .disabled(toolLibrary.isVisible)
                        .allowsHitTesting(!toolLibrary.isVisible)
                        .accessibilityHidden(toolLibrary.isVisible)
                    if toolLibrary.isVisible { libraryOverlay }
                }
                .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
                .clipped()
                .toolbar { workspaceToolbar(width: geometry.size.width) }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .background {
            if let sources {
                WorkspaceActivityMonitor(runner: sources.runner, sync: sources.sync, remote: sources.remote, chat: sources.chat)
                    .onPreferenceChange(WorkspaceActivityItems.self) { items in
                        let live = WorkspaceActivity.distinct(items)
                        issues = live
                        outputInbox.reconcileWorkspace(live)
                    }
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < AppTokens.sidebarBreakpoint } action: { isCompact in
            visibility = isCompact ? .detailOnly : .all
        }
        .environment(\.openDestination, OpenDestinationAction(selection: sidebarSelection))
        .environment(\.overviewLibrary, $toolLibrary)
        .focusedSceneValue(\.toolSearchContext, ToolSearchContext(destination: selection, libraryVisible: toolLibrary.isVisible))
        .onChange(of: selection, initial: true) { previous, item in
            navigation.visit(from: previous, to: item, selectedProjectID: sources?.extras?.selectedProjectID())
            if previous != item { recent.record(item) }
        }
        .onChange(of: toolLibrary.browsing) { _, browsing in
            if browsing { searchRequest += 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: .inchspaceShowToolSearch)) { _ in
            guard !editorPresented else { return }
            searchRequest += 1
        }
        .onReceive(routeCenter.publisher(for: .inchspaceGoToTool)) { event in
            if let target = event.object as? WorkspaceEntry.Target { review(target) }
            else if let route = event.object as? WorkspaceRoute { request(.open(route)) }
            else if let item = event.object as? SidebarDestination { sidebarSelection.wrappedValue = item }
        }
        .onReceive(NotificationCenter.default.publisher(for: .inchspaceShowShortcuts)) { _ in showsShortcuts = true }
        .onChange(of: ToolSettingsRequest.shared.action, initial: true) { _, action in
            guard action == .overviewLayout, selection == .overview else { return }
            ToolSettingsRequest.shared.action = nil
            customizesOverview = true
        }
        .sheet(isPresented: $showsShortcuts) { ShortcutReferenceView() }
        .sheet(isPresented: $customizesOverview) { OverviewModuleEditor() }
        .alert("此项目已移除或事项已处理", isPresented: $expiredTarget) {
            Button("好") {}
        } message: { Text("已保留当前页面，请重新选择。") }
        .confirmationDialog("\(selection.title)中有未保存的更改", isPresented: Binding(
            get: { pendingChange != nil }, set: { if !$0 { pendingChange = nil } }
        ), titleVisibility: .visible, presenting: pendingChange) { change in
            Button(change.confirmationTitle, role: .destructive) { apply(change) }
            Button("继续编辑", role: .cancel) { dismissLibrary() }
        }
    }

    @ViewBuilder private var libraryOverlay: some View {
        let results = searchResults
        let library = OverviewToolLibrary(query: toolLibrary.searchTerm, source: selection, kind: $toolLibrary.kind,
                                          browsing: toolLibrary.browsing, results: results,
                                          selectedID: toolLibrary.selection(in: results)?.id,
                                          onSelect: review, close: dismissLibrary, clear: { toolLibrary.query = "" })
        if toolLibrary.browsing {
            library.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(Color(nsColor: .windowBackgroundColor))
        } else {
            ZStack(alignment: .topTrailing) {
                Color.black.opacity(0.08).onTapGesture(perform: dismissLibrary).accessibilityHidden(true)
                library
                    .frame(maxWidth: 510, maxHeight: results.isEmpty ? 225 : 67 + CGFloat(min(results.count, 7)) * 54)
                    .appSurface(cornerRadius: AppTokens.radiusPanel)
                    .shadow(color: .black.opacity(0.14), radius: 14, y: 5)
                    .padding(.top, 8).padding(.horizontal, AppTokens.compactMargin).padding(.bottom, 12)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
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
        AppToolbar(destination: selection, browsing: toolLibrary.browsing)
        ToolbarSpacer(.flexible, placement: .primaryAction)
        if visibility == .detailOnly && (selection != .workspace || toolLibrary.isVisible) {
            ToolbarItem(id: "workspace-launchpad", placement: .primaryAction) {
                Button("启动台", systemImage: "square.grid.3x3") { sidebarSelection.wrappedValue = .workspace }
                    .accessibilityIdentifier("workspace.launchpad")
                    .help("打开启动台（⇧⌘L）")
            }
        }
        if sources != nil {
            ToolbarItem(id: "workspace-ask-ai", placement: .primaryAction) {
                Button("问 AI", systemImage: "sparkles") {
                    NotificationCenter.default.post(name: .inchspaceAskAI, object: selection)
                }
                .accessibilityIdentifier("workspace.askAI")
                .help("从当前功能向 AI 提问")
            }
            ToolbarItem(id: "workspace-activity", placement: .primaryAction) {
                WorkspaceActivityMenu(items: visibleIssues, review: reviewIssue,
                                      unread: { outputInbox.isUnread($0) }, showing: $showsActivity)
            }
        }
        ToolbarItem(id: "overview-search", placement: .primaryAction) {
            toolSearch.frame(width: min(300, max(160, width * 0.36)))
        }.sharedBackgroundVisibility(.hidden)
        if toolLibrary.isVisible {
            ToolbarItem(id: "close-library", placement: .primaryAction) {
                Button("关闭工具库", systemImage: "xmark", action: dismissLibrary).help("返回\(selection.title)（Esc）")
            }
        } else if selection == .overview {
            ToolbarItem(id: "overview-options", placement: .primaryAction) {
                Menu("总览显示选项", systemImage: "slider.horizontal.3") {
                    Picker("工具区域", selection: $showFavorites) {
                        Text(OverviewShortcuts.recentTitle(recent)).tag(false)
                        Text("收藏").tag(true)
                    }.pickerStyle(.inline)
                    Divider()
                    Button("自定义总览…", systemImage: "rectangle.3.group") { customizesOverview = true }
                    Button("在全部工具中管理收藏…") { toolLibrary = OverviewLibraryState(browsing: true) }
                }.menuIndicator(.hidden).help("选择总览显示的工具或管理收藏")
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
        LocalToolSearchField(prompt: "搜索工具和资源", text: $toolLibrary.query, focusRequest: searchRequest,
                             endEditingRequest: endSearchRequest, onCancel: dismissLibrary, onSubmit: {
            if let entry = toolLibrary.selection(in: searchResults) { review(entry.id) }
        }, onMove: { step in
            let results = searchResults
            return toolLibrary.move(step, in: results)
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
        let target = toolLibrary.isVisible ? (direction == .back ? WorkspaceEntry.Target.tool(selection) : nil)
            : navigation.history.target(direction, valid: valid)
        let title = direction == .back ? "后退" : "前进"
        return Button(title, systemImage: direction == .back ? "chevron.backward" : "chevron.forward") {
            if toolLibrary.isVisible {
                dismissLibrary()
            } else if let target {
                var route = sources?.route(to: target) ?? WorkspaceRoute(destination: target.page)
                route.historyDirection = direction
                request(.open(route))
            }
        }
        .disabled(target == nil)
        .accessibilityIdentifier(direction == .back ? "workspace.history.back" : "workspace.history.forward")
        .help(target.map { "\(title)到\($0.page.title)" } ?? title)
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

/// Menu commands and notifications can still arrive while a sheet owns an unsaved draft.
struct WorkspaceEditorPresented: PreferenceKey {
    static var defaultValue: Bool { false }
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = nextValue() || value }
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

/// Open pages belong to this window. Revisiting a page moves the history cursor, never its row.
struct WorkspaceNavigation {
    private(set) var openPages: [SidebarDestination] = []
    var history = WorkspaceHistory()

    /// A save may finish after the user already selected another project or left this page.
    /// It may update history for the current selection but must never navigate by itself.
    mutating func recordProject(_ id: UUID, on page: SidebarDestination, selectedID: UUID?) -> Bool {
        guard page == .projects, selectedID == id else { return false }
        history.visit(from: .projects, target: .project(id), selectedProjectID: id)
        return true
    }

    mutating func visit(from previous: SidebarDestination, to page: SidebarDestination, selectedProjectID: UUID? = nil) {
        history.visit(from: previous, to: page)
        if page == .projects { history.captureSelectedProject(selectedProjectID) }
        if page != .overview && !openPages.contains(page) { openPages.append(page) }
    }

    mutating func close(_ page: SidebarDestination, selection: SidebarDestination) -> SidebarDestination {
        guard let index = openPages.firstIndex(of: page) else { return selection }
        openPages.remove(at: index)
        let neighbor = openPages.indices.contains(index) ? openPages[index] : openPages.last ?? .overview
        let next = page == selection ? neighbor : selection
        history.remove(page, selecting: next)
        return next
    }
}

/// Window navigation includes the overview and launchpad, unlike the persisted recent tools.
struct WorkspaceHistory {
    enum Direction: Int { case back = -1, forward = 1 }
    private var pages: [WorkspaceEntry.Target] = []
    private var index = 0

    mutating func visit(from old: SidebarDestination, to new: SidebarDestination) {
        if pages.isEmpty { pages = [.tool(old)] }
        // A selection change echoes a resource visit already recorded by apply().
        guard pages[index].page != new else { return }
        visit(from: old, target: .tool(new))
    }

    /// A sidebar visit and a restored window select the default project without a resource route.
    /// Capture it in place so Back from another project restores the actual selection.
    mutating func captureSelectedProject(_ id: UUID?) {
        guard let id, pages.indices.contains(index), pages[index] == .tool(.projects) else { return }
        pages[index] = .project(id)
    }

    mutating func visit(from old: SidebarDestination, target: WorkspaceEntry.Target, selectedProjectID: UUID? = nil) {
        if pages.isEmpty { pages = [.tool(old)] }
        captureSelectedProject(selectedProjectID)
        let destination = target == .tool(.projects) ? selectedProjectID.map(WorkspaceEntry.Target.project) ?? target : target
        guard pages[index] != destination else { return }
        pages.removeSubrange((index + 1)...)
        pages.append(destination)
        if pages.count > 64 { pages.removeFirst() }
        index = pages.count - 1
    }

    private func position(_ direction: Direction, valid: (WorkspaceEntry.Target) -> Bool) -> Int? {
        var next = index + direction.rawValue
        while pages.indices.contains(next) {
            if valid(pages[next]) && pages[next] != pages[index] { return next }
            next += direction.rawValue
        }
        return nil
    }

    func target(_ direction: Direction, valid: (WorkspaceEntry.Target) -> Bool) -> WorkspaceEntry.Target? {
        position(direction, valid: valid).map { pages[$0] }
    }

    func destination(_ direction: Direction) -> SidebarDestination? {
        target(direction, valid: { _ in true })?.page
    }

    mutating func moveTarget(_ direction: Direction, valid: (WorkspaceEntry.Target) -> Bool) -> WorkspaceEntry.Target? {
        guard let next = position(direction, valid: valid) else { return nil }
        index = next
        return pages[index]
    }

    mutating func move(_ direction: Direction) -> SidebarDestination? {
        moveTarget(direction, valid: { _ in true })?.page
    }

    mutating func remove(_ closed: SidebarDestination, selecting selection: SidebarDestination) {
        var remaining: [WorkspaceEntry.Target] = []
        var cursor = 0
        for (position, page) in pages.enumerated() {
            let item = position == index && page.page == closed ? .tool(selection) : page
            guard item.page != closed else { continue }
            if remaining.last != item { remaining.append(item) }
            if position == index { cursor = remaining.count - 1 }
        }
        pages = remaining
        index = cursor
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
    static let inchspaceAskAI = Notification.Name("inchspace.askAI")
}
