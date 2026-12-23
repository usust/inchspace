import SwiftUI

struct RunnerDashboardView: View {
    @ObservedObject var store: RunnerStore
    let addTask: (UUID?) -> Void
    let editTask: (RunnerTask) -> Void
    let showLogs: (UUID) -> Void
    @Binding var revealedID: UUID?
    @Environment(\.workspaceProjects) private var projects
    @Environment(\.workspaceActivity) private var activity
    @SceneStorage("runner.favoritesOnly") private var favoritesOnly = false
    @State private var projectLinks: RunnerTaskProjects?
    @State private var deletingTask: RunnerTaskDeletionRequest?
    @State private var groupDraft: RunnerGroupDraft?
    @State private var deletingGroup: RunnerTaskGroup?
    @State private var collapsedGroups: Set<UUID?> = []
    @State private var filteredCollapsedGroups: Set<UUID?> = []
    @State private var filter = RunnerTaskFilter()
    @State private var showingHistory = false
    @FocusState private var searching: Bool

    private let columns = [GridItem(.adaptive(minimum: 266, maximum: 410), spacing: 12, alignment: .top)]

    var body: some View {
        let results = currentResults
        VStack(spacing: 0) {
            controls(results)
            if let id = revealedID, let name = RunnerHistoryTaskNames(tasks: store.tasks, groups: store.taskGroups)[id] {
                HStack {
                    let prefix = results.extraID == id ? "筛选外临时显示" : "临时定位到"
                    Label("\(prefix)“\(name)”", systemImage: "scope").lineLimit(1).truncationMode(.middle).help(name)
                    Spacer()
                    Button("恢复筛选") { revealedID = nil }.buttonStyle(.link).fixedSize()
                }
                .padding(.horizontal, AppTokens.compactMargin).frame(height: 36).background(.bar)
            }
            Divider()
            taskList(results)
        }
        .frame(maxWidth: AppTokens.browserWidth).frame(maxWidth: .infinity)
        .onChange(of: store.tasks.isEmpty) { _, empty in
            if empty { filter = RunnerTaskFilter() }
        }
        .background {
            // Task metrics and log updates do not require a new project index.
            if let projects, !projects.loadFailed {
                Color.clear.onReceive(projects.$projects) { projectLinks = RunnerTaskProjects($0) }
                    .onDisappear { projectLinks = nil }
            }
        }
        .sheet(isPresented: $showingHistory) { RunnerHistoryView(store: store) }
        .preference(key: WorkspaceEditorPresented.self, value: groupDraft != nil)
        .sheet(item: $groupDraft) { draft in
            RunnerGroupEditor(draft: draft, tasks: store.tasks, groups: store.taskGroups) { edited in
                try store.saveGroup(edited)
                if let groupID = edited.groupID { expand(groupID) }
                if favoritesOnly && !store.tasks.contains(where: { $0.isFavorite && edited.taskIDs.contains($0.id) }) {
                    favoritesOnly = false
                }
            }
        }
        .confirmationDialog(
            deletingGroup.map { "删除分组“\($0.name)”？" } ?? "删除分组？",
            isPresented: Binding(get: { deletingGroup != nil }, set: { if !$0 { deletingGroup = nil } }),
            titleVisibility: .visible, presenting: deletingGroup
        ) { group in
            Button("删除分组", role: .destructive) {
                store.deleteGroup(group.id)
                collapsedGroups.remove(group.id)
                filteredCollapsedGroups.remove(group.id)
                expand(nil)
            }
        } message: { _ in
            Text("组内任务会移到“未分组”。正在运行的任务会继续运行。")
        }
        .confirmationDialog(deletingTask?.title ?? "删除任务？", isPresented: Binding(
            get: { deletingTask != nil }, set: { if !$0 { deletingTask = nil } }
        ), titleVisibility: .visible, presenting: deletingTask) { request in
            Button("删除任务", role: .destructive) { request.confirm(store: store, projects: projects) }
            Button("取消", role: .cancel) {}
        } message: { request in Text(request.message) }
    }

    private var currentResults: RunnerTaskResults {
        filter.results(in: store, favoritesOnly: favoritesOnly, revealing: revealedID)
    }

    private var dialogPresented: Bool {
        showingHistory || groupDraft != nil || deletingTask != nil || deletingGroup != nil || store.presentedError != nil
    }

    private func controls(_ results: RunnerTaskResults) -> some View {
        VStack(spacing: AppTokens.rowGap) {
            HStack(spacing: AppTokens.cardPadding) {
                machineOverview
                Button("运行历史", systemImage: "clock.arrow.circlepath") { showingHistory = true }
                    .buttonStyle(WorkspaceOutlineButtonStyle()).fixedSize()
                Button("新建分组", systemImage: "folder.badge.plus") { groupDraft = RunnerGroupDraft() }
                    .buttonStyle(WorkspaceOutlineButtonStyle()).fixedSize()
            }
            if !store.tasks.isEmpty || filter.active {
                HStack(spacing: AppTokens.inlineGap) {
                    LocalToolSearchField(prompt: "任务名、分组或端口", text: $filter.query, findTitle: "搜索命令任务",
                                         onCancel: clearFilters, onSubmit: {
                        guard !dialogPresented, let id = currentResults.onlyMatch else { return }
                        showLogs(id)
                    }, literalInput: true)
                    .focused($searching)
                    .accessibilityHint("仅有一项匹配时，按回车查看日志")
                    Picker("任务状态", selection: $filter.status) {
                        ForEach(RunnerTaskFilter.Status.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.menu).labelsHidden().fixedSize()
                        .help("活动中包括正在启动、运行中和已暂停的任务")
                    if store.tasks.contains(where: \.isFavorite) {
                        Toggle("仅看收藏", isOn: $favoritesOnly).toggleStyle(.checkbox).fixedSize()
                    }
                    Spacer(minLength: 0)
                    Text("匹配 \(results.count)/\(store.tasks.count)").font(.callout).foregroundStyle(.secondary)
                        .monospacedDigit().fixedSize().accessibilityLabel("匹配 \(results.count) 项任务，共 \(store.tasks.count) 项")
                    Button("清除筛选", action: clearFilters).buttonStyle(.link).fixedSize()
                        // Let the native field and the input method handle Esc while editing.
                        .disabled(filter == .init()).keyboardShortcut(searching ? nil : .cancelAction)
                        .help("清除关键词和状态筛选，保留收藏条件（Esc）")
                }
                .disabled(dialogPresented)
            }
        }
        .padding(.horizontal, AppTokens.compactMargin).padding(.vertical, AppTokens.rowGap)
    }

    private func clearFilters() {
        guard !dialogPresented else { return }
        filter = RunnerTaskFilter()
    }

    private func taskList(_ results: RunnerTaskResults) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: AppTokens.cardPadding) {
                    if let error = store.historyError { AppBanner(error, severity: .error) }
                    if !filter.active && results.count > 0 && results.sections.lazy.flatMap(\.tasks).allSatisfy(hasNeverRun) {
                        Text("首次运行后，可在任务日志中查看输出和退出码。").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(results.sections) { section in
                        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                            if !store.taskGroups.isEmpty { sectionHeader(section, matches: results.matches(in: section)) }
                            if !section.tasks.isEmpty && (store.taskGroups.isEmpty || !collapsed(section)) {
                                taskGrid(section.tasks)
                            }
                        }
                    }
                    if store.tasks.isEmpty { emptyTasks }
                    else if results.sections.isEmpty {
                        AppEmptyState("没有匹配的任务", symbol: "magnifyingglass",
                                      description: "请检查关键词、任务状态和收藏条件。",
                                      actionTitle: "查看全部任务") {
                            clearFilters()
                            favoritesOnly = false
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding(.horizontal, AppTokens.compactMargin)
                .padding(.vertical, AppTokens.cardPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .id("runner.tasks.top")
            }
            .task(id: revealedID) {
                guard let revealedID else { return }
                await Task.yield()
                if !Task.isCancelled { proxy.scrollTo(revealedID, anchor: .center) }
            }
            .onChange(of: filter) { resetPosition(proxy) }
            .onChange(of: favoritesOnly) { resetPosition(proxy) }
        }
    }

    private func resetPosition(_ proxy: ScrollViewProxy) {
        filteredCollapsedGroups = []
        revealedID = nil
        proxy.scrollTo("runner.tasks.top", anchor: .top)
    }

    private func review(_ link: RunnerTaskProjects.Link, for taskID: UUID) {
        guard let target = link.target(for: taskID, store: store, projects: projects) else {
            store.presentedError = RunnerPresentedError(RunnerError.processFailed("任务或项目关联已变更，请重新选择关联项目。"))
            return
        }
        activity.review(target)
    }

    private func requestDeletion(_ task: RunnerTask) {
        guard let request = RunnerTaskDeletionRequest(task: task, store: store, projects: projects) else {
            store.presentedError = RunnerPresentedError(RunnerError.processFailed("任务已变更或仍在运行，请在任务停止后重新核对。"))
            return
        }
        deletingTask = request
    }

    private func hasNeverRun(_ task: RunnerTask) -> Bool {
        let snapshot = store.snapshots[task.id]
        return snapshot?.startedAt == nil && snapshot?.lastExitCode == nil && store.history.runs(task.id).isEmpty
    }

    private func collapsed(_ section: RunnerTaskSection) -> Bool {
        let groups = filter.active ? filteredCollapsedGroups : collapsedGroups
        return groups.contains(section.id) && !section.tasks.contains { $0.id == revealedID }
    }

    private func expand(_ groupID: UUID?) {
        if filter.active { filteredCollapsedGroups.remove(groupID) }
        else { collapsedGroups.remove(groupID) }
    }

    private func sectionHeader(_ section: RunnerTaskSection, matches: [RunnerTask]) -> some View {
        let collapsed = collapsed(section)
        let summary = matches.isEmpty && !section.tasks.isEmpty ? "仅临时定位" : store.statusSummary(for: matches)
        return HStack(spacing: AppTokens.inlineGap) {
            Button {
                if section.tasks.isEmpty, let group = section.group {
                    editGroup(group)
                } else if collapsed {
                    expand(section.id)
                } else {
                    if section.tasks.contains(where: { $0.id == revealedID }) { revealedID = nil }
                    if filter.active { filteredCollapsedGroups.insert(section.id) }
                    else { collapsedGroups.insert(section.id) }
                }
            } label: {
                HStack(spacing: AppTokens.inlineGap) {
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary).frame(width: 12)
                        .opacity(section.tasks.isEmpty ? 0 : 1)
                    Image(systemName: section.group == nil ? "tray" : "folder")
                        .foregroundStyle(section.group == nil ? Color.secondary : Color.accentColor)
                    Text(section.title).font(AppTokens.sectionTitle).lineLimit(1).help(section.title)
                    Text(summary).font(.callout).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).help(summary)
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isHeader)
            .accessibilityValue(section.tasks.isEmpty ? "空分组" : (collapsed ? "已收起" : "已展开"))
            .help(section.tasks.isEmpty ? "编辑分组" : (collapsed ? "展开分组" : "收起分组"))
            if let group = section.group {
                if section.tasks.isEmpty && !store.tasks.isEmpty {
                    Button("选择任务…") { editGroup(group) }.buttonStyle(.link)
                }
                Button("在“\(group.name)”中新建任务", systemImage: "plus") {
                    expand(group.id)
                    addTask(group.id)
                }
                .labelStyle(.iconOnly).buttonStyle(.borderless).frame(width: 28, height: 28)
                .help("在“\(group.name)”中新建任务")
                Menu("管理分组“\(group.name)”", systemImage: "ellipsis") {
                    Button("编辑分组…", systemImage: "pencil") { editGroup(group) }
                    Button("删除分组…", systemImage: "trash", role: .destructive) { deletingGroup = group }
                }
                .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden)
                .frame(width: 32, height: 28).help("管理分组“\(group.name)”")
            }
        }
        .frame(minHeight: 28)
    }

    private func editGroup(_ group: RunnerTaskGroup) {
        groupDraft = RunnerGroupDraft(group: group, tasks: store.tasks)
    }

    private func taskGrid(_ tasks: [RunnerTask]) -> some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: AppTokens.cardPadding) {
            ForEach(tasks) { task in
                RunnerTaskCard(
                    task: task,
                    snapshot: store.snapshots[task.id] ?? RunnerTaskSnapshot(id: task.id),
                    groups: store.taskGroups,
                    projects: projectLinks?[task.id],
                    reviewProject: { review($0, for: task.id) },
                    move: { groupID in
                        expand(groupID)
                        store.moveTask(task.id, to: groupID)
                    },
                    createGroup: { groupDraft = RunnerGroupDraft(taskIDs: [task.id]) },
                    start: { store.start(task.id) },
                    stop: { store.stop(task.id) },
                    restart: { store.restart(task.id) },
                    pause: { store.togglePause(task.id) },
                    logs: { showLogs(task.id) },
                    edit: { editTask(task) },
                    duplicate: { store.duplicate(task) },
                    reveal: { store.revealDirectory(for: task) },
                    favorite: { store.toggleFavorite(task.id) },
                    delete: { requestDeletion(task) }
                )
                .overlay {
                    if task.id == revealedID {
                        RoundedRectangle(cornerRadius: AppTokens.radiusCard).strokeBorder(Color.accentColor, lineWidth: 2)
                    }
                }
                .id(task.id)
            }
        }
    }

    private var machineOverview: some View {
        HStack(spacing: AppTokens.rowGap) {
            Label(Host.current().localizedName ?? "这台 Mac", systemImage: "laptopcomputer")
                .font(.body.weight(.medium)).foregroundStyle(.primary).lineLimit(1)
            Spacer(minLength: 8)
            Text("CPU \(Int(store.cpuPercent))%").fixedSize()
            Text("内存 \(Int(store.memoryPercent))%").fixedSize()
        }
        .font(.callout).foregroundStyle(.secondary).monospacedDigit().accessibilityElement(children: .combine)
    }

    private var emptyTasks: some View {
        AppEmptyState("还没有命令任务", symbol: "terminal", description: "添加常用命令后，可在这里启动任务并查看运行日志。", actionTitle: "新建任务") { addTask(nil) }
    }

}

private struct RunnerTaskCard: View {
    private static let controlSize: CGFloat = 28
    @Environment(\.openURL) private var openURL
    @FocusState private var isFocused: Bool
    @State private var showsDetails = false
    let task: RunnerTask
    let snapshot: RunnerTaskSnapshot
    let groups: [RunnerTaskGroup]
    let projects: [RunnerTaskProjects.Link]?
    let reviewProject: (RunnerTaskProjects.Link) -> Void
    let move: (UUID?) -> Void
    let createGroup: () -> Void
    let start: () -> Void
    let stop: () -> Void
    let restart: () -> Void
    let pause: () -> Void
    let logs: () -> Void
    let edit: () -> Void
    let duplicate: () -> Void
    let reveal: () -> Void
    let favorite: () -> Void
    let delete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            header
            if showsDetails {
                Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 8) {
                    GridRow {
                        info("PID", snapshot.pid.map(String.init) ?? "—")
                        if snapshot.startedAt != nil, snapshot.finishedAt == nil {
                            TimelineView(.periodic(from: .now, by: 1)) { _ in info("运行时间", RunnerFormat.duration(snapshot.uptime)) }
                        } else {
                            info("运行时间", snapshot.startedAt == nil ? "—" : RunnerFormat.duration(snapshot.uptime))
                        }
                    }
                    GridRow { info("启动时间", snapshot.startedAt?.formatted(date: .omitted, time: .shortened) ?? "—"); info("最近退出码", snapshot.lastExitCode.map(String.init) ?? "—") }
                }
            }
            HStack(spacing: AppTokens.inlineGap) {
                statusBadge
                Spacer(minLength: 0)
                if let url = snapshot.webURL(for: task) {
                    actionButton("打开网页", systemImage: "safari", iconSize: 16) { openURL(url) }
                }
                if isActive {
                    actionButton("重启任务", systemImage: "arrow.clockwise", iconSize: 14, action: restart)
                    actionButton("停止任务", systemImage: "stop.fill", color: .red, action: stop)
                } else {
                    actionButton("启动任务", systemImage: "play.fill", action: start)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(AppTokens.cardPadding)
        .background(isFocused ? Color.accentColor.opacity(0.10) : AppTokens.surfaceInset,
                    in: .rect(cornerRadius: AppTokens.radiusCard))
        .contentShape(Rectangle())
        .focusable()
        .focused($isFocused)
        .focusEffectDisabled()
        .onKeyPress(.return) { logs(); return .handled }
        .onTapGesture(count: 2, perform: logs)
        .contextMenu { actions }
        .accessibilityHint("按回车或双击查看任务日志")
    }

    private var header: some View {
        HStack(spacing: AppTokens.inlineGap) {
            WorkspaceTaskIcon(task: task, size: 32)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(task.name).font(.system(size: 15, weight: .medium))
                        .lineLimit(1).truncationMode(.middle).help(task.name)
                    if task.isFavorite {
                        Image(systemName: "star.fill").font(.caption).foregroundStyle(.orange).accessibilityLabel("已收藏")
                    }
                }
                if !runtimeSummary.isEmpty {
                    Text(runtimeSummary).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        .lineLimit(1).help(runtimeSummary)
                }
            }
            Spacer(minLength: 0)
            Menu("任务操作", systemImage: "ellipsis") { actions }
                .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden)
                .frame(width: 32, height: 32).help("\(task.name)的操作")
        }
        .frame(minHeight: 36)
    }

    private var statusBadge: some View {
        let state = snapshot.state
        return HStack(spacing: 6) {
            Image(systemName: state.symbol).foregroundStyle(state.severity.color).accessibilityHidden(true)
            Text(state.title)
        }
        .font(.callout.weight(.medium))
        .padding(.horizontal, 10)
        .frame(height: Self.controlSize)
        .background(state.severity.color.opacity(0.12), in: Capsule())
    }

    private func actionButton(_ title: String, systemImage: String, iconSize: CGFloat = 12,
                              color: Color = .accentColor, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: .medium))
                .foregroundStyle(color)
                .frame(width: Self.controlSize, height: Self.controlSize)
                .background(color.opacity(0.12), in: Circle())
                .frame(width: 32, height: 32).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title) · \(task.name)")
        .help("\(title) · \(task.name)")
    }

    @ViewBuilder private var actions: some View {
        Button("查看日志", systemImage: "doc.text", action: logs)
        Button(showsDetails ? "收起详情" : "运行详情", systemImage: "info.circle") { showsDetails.toggle() }
        if let projects, !projects.isEmpty {
            Menu("关联项目（\(projects.count)）", systemImage: "folder") {
                ForEach(projects) { project in
                    Button(project.title) { reviewProject(project) }
                }
            }
        } else {
            Text(projects == nil ? "关联项目不可用" : "暂无关联项目")
        }
        if isActive && snapshot.state != .starting {
            Button(snapshot.state == .paused ? "继续" : "暂停", action: pause)
        }
        Button("运行一次", systemImage: "play", action: start).disabled(isActive)
        Button("在访达中显示工作目录", systemImage: "folder", action: reveal)
        AppCopyButton("复制完整命令") { task.command }
        Divider()
        Button("复制任务", systemImage: "plus.square.on.square", action: duplicate)
        Button("编辑…", systemImage: "pencil", action: edit)
        Menu("移到分组", systemImage: "folder") {
            if !groups.isEmpty {
                RunnerGroupPicker(groups: groups, selection: Binding(get: { task.groupID }, set: move))
                    .pickerStyle(.inline)
                Divider()
            }
            Button("新建分组…", systemImage: "folder.badge.plus", action: createGroup)
        }
        Button(task.isFavorite ? "取消收藏" : "收藏", systemImage: "star", action: favorite)
        Button("删除任务…", role: .destructive, action: delete).disabled(isActive)
    }

    private var isActive: Bool { snapshot.state.isActive }

    private var runtimeSummary: String {
        let detail: String? = switch snapshot.state {
        case .running, .paused:
            "CPU \(snapshot.cpuPercent.formatted(.number.precision(.fractionLength(1))))% · \(RunnerFormat.bytes(snapshot.memoryBytes))"
        case .starting:
            "正在启动…"
        case .stopped, .failed:
            snapshot.lastExitCode.map { "最近退出码 \($0)" }
        }
        return [detail, task.port.map { "端口 \($0)" }].compactMap { $0 }.joined(separator: " · ")
    }

    private func info(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption2).foregroundStyle(.tertiary)
            Text(value).font(.caption.weight(.medium)).lineLimit(1)
        }
    }
}

extension RunnerTaskState {
    var symbol: String { self == .paused ? "pause.circle.fill" : severity.symbol }

    var severity: AppSeverity {
        switch self {
        case .running: .success
        case .starting: .inProgress
        case .failed: .error
        case .paused, .stopped: .neutral
        }
    }
}

enum RunnerFormat {
    static func duration(_ interval: TimeInterval) -> String {
        guard interval >= 1 else { return "不到 1 秒" }
        let seconds = Int(interval)
        if seconds < 60 { return "\(seconds)秒" }
        if seconds < 3600 { return "\(seconds / 60)分钟" }
        return "\(seconds / 3600)小时\((seconds % 3600) / 60)分钟"
    }

    static func bytes(_ bytes: UInt64) -> String {
        guard bytes > 0 else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory)
    }
}
