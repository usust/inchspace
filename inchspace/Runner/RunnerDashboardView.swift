import SwiftUI

struct RunnerDashboardView: View {
    @ObservedObject var store: RunnerStore
    let addTask: (UUID?) -> Void
    let editTask: (RunnerTask) -> Void
    let showLogs: (UUID) -> Void
    @SceneStorage("runner.favoritesOnly") private var favoritesOnly = false
    @State private var groupDraft: RunnerGroupDraft?
    @State private var deletingGroup: RunnerTaskGroup?
    @State private var collapsedGroups: Set<UUID?> = []

    private let columns = [GridItem(.adaptive(minimum: 266, maximum: 410), spacing: 12, alignment: .top)]

    var body: some View {
        let sections = store.taskSections(favoritesOnly: favoritesOnly)
        ScrollView {
            VStack(alignment: .leading, spacing: AppTokens.cardPadding) {
                HStack(spacing: AppTokens.cardPadding) {
                    machineOverview
                    if store.tasks.contains(where: \.isFavorite) {
                        Toggle("仅看收藏", isOn: $favoritesOnly).toggleStyle(.checkbox).fixedSize()
                    }
                    Button("新建分组", systemImage: "folder.badge.plus") { groupDraft = RunnerGroupDraft() }
                        .buttonStyle(WorkspaceOutlineButtonStyle()).fixedSize()
                }
                if !store.tasks.isEmpty && sections.lazy.flatMap(\.tasks).allSatisfy(hasNeverRun) {
                    Text("首次运行后，可在任务日志中查看输出和退出码。").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(sections) { section in
                    VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                        if !store.taskGroups.isEmpty { sectionHeader(section) }
                        if !section.tasks.isEmpty && (store.taskGroups.isEmpty || !collapsedGroups.contains(section.id)) {
                            taskGrid(section.tasks)
                        }
                    }
                }
                if store.tasks.isEmpty { emptyTasks }
            }
            .padding(.horizontal, AppTokens.compactMargin)
            .padding(.vertical, AppTokens.cardPadding)
            .frame(maxWidth: AppTokens.browserWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .sheet(item: $groupDraft) { draft in
            RunnerGroupEditor(draft: draft, tasks: store.tasks, groups: store.taskGroups) { edited in
                try store.saveGroup(edited)
                if let groupID = edited.groupID { collapsedGroups.remove(groupID) }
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
                collapsedGroups.remove(nil)
            }
        } message: { _ in
            Text("组内任务会移到“未分组”。正在运行的任务会继续运行。")
        }
    }

    private func hasNeverRun(_ task: RunnerTask) -> Bool {
        let snapshot = store.snapshots[task.id]
        return snapshot?.startedAt == nil && snapshot?.lastExitCode == nil
    }

    private func sectionHeader(_ section: RunnerTaskSection) -> some View {
        let collapsed = collapsedGroups.contains(section.id)
        let running = section.tasks.filter { store.snapshots[$0.id]?.state.isActive == true }.count
        return HStack(spacing: AppTokens.inlineGap) {
            Button {
                if section.tasks.isEmpty, let group = section.group {
                    editGroup(group)
                } else if collapsed {
                    collapsedGroups.remove(section.id)
                } else {
                    collapsedGroups.insert(section.id)
                }
            } label: {
                HStack(spacing: AppTokens.inlineGap) {
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary).frame(width: 12)
                        .opacity(section.tasks.isEmpty ? 0 : 1)
                    Image(systemName: section.group == nil ? "tray" : "folder")
                        .foregroundStyle(section.group == nil ? Color.secondary : Color.accentColor)
                    Text(section.title).font(AppTokens.sectionTitle).lineLimit(1).help(section.title)
                    Text(running == 0 ? "\(section.tasks.count) 项任务" : "\(section.tasks.count) 项任务 · \(running) 项运行中")
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit().fixedSize()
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
                    collapsedGroups.remove(group.id)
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
                    move: { groupID in
                        collapsedGroups.remove(groupID)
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
                    delete: { store.delete(task.id) }
                )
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

    @State private var confirmsDeletion = false
    @State private var confirmsStop = false
    @State private var confirmsRestart = false

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            header
            if showsDetails {
                Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 8) {
                    GridRow { info("PID", snapshot.pid.map(String.init) ?? "—"); info("运行时间", RunnerFormat.duration(snapshot.uptime)) }
                    GridRow { info("启动时间", snapshot.startedAt?.formatted(date: .omitted, time: .shortened) ?? "—"); info("最近退出码", snapshot.lastExitCode.map(String.init) ?? "—") }
                }
            }
            HStack(spacing: AppTokens.inlineGap) {
                statusBadge
                Spacer(minLength: 0)
                if let url = snapshot.webURL(for: task) {
                    actionButton("打开网页", systemImage: "safari", iconSize: 16) { openURL(url) }
                }
                actionButton(isActive ? "停止任务" : "启动任务",
                             systemImage: isActive ? "stop.fill" : "play.fill",
                             color: isActive ? .red : .accentColor) {
                    if isActive { confirmsStop = true } else { start() }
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
        .confirmationDialog("删除“\(task.name)”？", isPresented: $confirmsDeletion, titleVisibility: .visible) {
            Button("删除任务", role: .destructive, action: delete)
        } message: { Text("将移除此任务的配置与运行记录，工作目录及文件会保留。") }
        .confirmationDialog("停止“\(task.name)”？", isPresented: $confirmsStop, titleVisibility: .visible) {
            Button("停止任务", role: .destructive, action: stop)
        } message: { Text("任务进程将结束，使用此任务的工作会中断。") }
        .confirmationDialog("重启“\(task.name)”？", isPresented: $confirmsRestart, titleVisibility: .visible) {
            Button("重启任务", action: restart)
        } message: { Text("当前任务进程会先结束，然后重新启动。") }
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
        if isActive {
            Button("重启…") { confirmsRestart = true }
            if snapshot.state != .starting { Button(snapshot.state == .paused ? "继续" : "暂停", action: pause) }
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
        Button("删除任务…", role: .destructive) { confirmsDeletion = true }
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
        case .paused: .pending
        case .stopped: .neutral
        }
    }
}

enum RunnerFormat {
    static func duration(_ interval: TimeInterval) -> String {
        guard interval >= 1 else { return "—" }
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
