import SwiftUI

struct ProjectResource: Identifiable {
    let id: ProjectReference
    var entry: WorkspaceEntry
    var status: String?
    var problem = false
    var failed = false

    // Native menus may discard a multi-line SwiftUI label. Keep the distinguishing text in the title.
    var menuTitle: String { "\(entry.title) · \(entry.subtitle)" }

    static func distinguished(_ rows: [Self]) -> [Self] {
        zip(rows, WorkspaceEntry.distinguished(rows.map(\.entry))).map { row, entry in
            var copy = row
            copy.entry = entry
            return copy
        }
    }

    static func replacements(for ref: ProjectReference, in project: WorkspaceProject, catalog: [Self]) -> [Self] {
        catalog.filter { $0.id.kind == ref.kind && !project.resources.contains($0.id) && !($0.id.kind == .shortcut && $0.problem) }
    }
}

struct ProjectWorkspaceView: WorkspacePage {
    @ObservedObject var store: ProjectStore
    @ObservedObject var launchpad: LaunchpadRepository
    @ObservedObject var servers: ServerManager
    @ObservedObject var runner: RunnerStore
    @ObservedObject var sync: FileSyncStore
    @ObservedObject var python: PythonEnvironmentStore
    let chat: AIChatStore
    let settings: TerminalAISettings
    @Environment(\.workspaceActivity) private var activity
    @State private var editing: WorkspaceProject?
    @State private var deleting: WorkspaceProject?
    @State private var plan: ProjectLaunchPlan?
    @State private var launchTask: Task<Void, Never>?

    private var catalog: [ProjectResource] {
        let issues = Set(activity.items.map(\.id))
        let unavailable = Set(launchpad.library.items.filter { !$0.isAvailable }.map(\.id))
        let groups = Dictionary(runner.taskGroups.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let hosts = Dictionary(servers.servers.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var rows = launchpad.library.searchCatalog.compactMap { entry -> ProjectResource? in
            guard case let .shortcut(id, _) = entry.id else { return nil }
            let missing = unavailable.contains(id)
            return ProjectResource(id: .init(kind: .shortcut, objectID: id), entry: entry,
                                   status: missing ? "需重新定位" : nil, problem: missing)
        }
        rows += runner.tasks.map { task in
            let state = runner.snapshots[task.id]?.state ?? .stopped
            return ProjectResource(id: .init(kind: .task, objectID: task.id),
                                   entry: .command(task, group: task.groupID.flatMap { groups[$0] }),
                                   status: state.title, problem: state == .failed, failed: state == .failed)
        }
        rows += sync.tasks.map { task in
            let active = sync.running.contains(task.id)
            let trust = sync.isAwaitingTrust(task.id)
            let failed = !trust && !active && task.lastFailure != nil
            let status = trust ? "待确认服务器身份" : active ? "同步中" : failed ? "同步失败" : issues.contains(.sync(task.id)) ? "检查监听" : nil
            return ProjectResource(id: .init(kind: .sync, objectID: task.id),
                                   entry: .sync(task, server: hosts[task.serverID]),
                                   status: status, problem: trust || failed || issues.contains(.sync(task.id)), failed: failed)
        }
        rows += servers.servers.map { server in
            ProjectResource(id: .init(kind: .server, objectID: server.id),
                            entry: .server(server, group: servers.group(for: server)?.name))
        }
        rows += python.environments.map { env in
            ProjectResource(id: .init(kind: .python, objectID: env.id),
                            entry: .init(id: .python(env.id), title: env.name, subtitle: "Python 环境"))
        }
        rows += chat.sortedSessions.filter { !$0.info.isBlank }.map { session in
            ProjectResource(id: .init(kind: .conversation, objectID: session.id),
                            entry: .init(id: .conversation(session.id), title: session.info.title, subtitle: "AI 对话"),
                            status: session.approval == nil ? nil : "等待确认", problem: session.approval != nil)
        }
        return ProjectResource.distinguished(rows)
    }

    var pageContent: some View {
        VStack(spacing: 0) {
            if let notice = store.notice ?? chat.startError { AppBanner(notice, severity: store.loadFailed ? .error : .info).padding(12) }
            if let progress = store.launchProgress {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(progress).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button(store.stopping ? "正在停止…" : "停止后续启动") { store.stopLaunching() }.disabled(store.stopping)
                }.padding(12)
            }
            if store.projects.isEmpty {
                ContentUnavailableView("将常用资源放在一起", systemImage: "folder.badge.plus",
                                       description: Text("新建项目，关联启动台收藏、任务、服务器、Python 环境与对话。"))
            } else {
                let names = WorkspaceProject.displayNames(store.projects)
                HStack(spacing: 0) {
                    List(selection: Binding(get: { store.selectedID }, set: { id in
                        if let id, id != store.selectedID { activity.review(.project(id)) }
                    })) {
                        ForEach(store.projects) { project in
                            let name = names[project.id] ?? project.name
                            Label(name, systemImage: project.pinned ? "pin.fill" : "folder")
                                .lineLimit(1).truncationMode(.middle).tag(project.id).help(name)
                        }
                    }.listStyle(.inset).frame(minWidth: 160, idealWidth: 208, maxWidth: 245)
                    Divider()
                    if let current = store.projects.first(where: { $0.id == store.selectedID }) {
                        detail(current, title: names[current.id] ?? current.name)
                    } else { ContentUnavailableView("选择项目", systemImage: "folder") }
                }
            }
        }
        .appWindowToolbar(.projects, subtitle: "\(store.projects.count) 个项目 · 打开项目只查看状态") {
            Button("新建项目", systemImage: "plus") { editing = WorkspaceProject() }
                .appPrimaryToolbarAction().disabled(store.loadFailed || store.launching != nil)
        }
        .appCommands {
            if !store.loadFailed && store.launching == nil { AppCommand("新建项目", key: "n") { editing = WorkspaceProject() } }
        }
        .task { await chat.start(settings: settings) }
        .onDisappear { launchTask?.cancel() }
        .onChange(of: store.selectedID) { _, _ in launchTask?.cancel() }
        .preference(key: WorkspaceEditorPresented.self, value: editing != nil || plan != nil)
        .sheet(item: $editing) { project in
            ProjectEditor(draft: project, catalog: catalog, save: saveProject)
        }
        .sheet(item: $plan) { current in
            ProjectLaunchReview(plan: current) {
                guard launchTask == nil else { return }
                plan = nil
                launchTask = Task {
                    defer { launchTask = nil }
                    await store.launch(current, resolve: resolve, perform: perform)
                }
            }
        }
        .confirmationDialog("删除“\(deleting?.name ?? "")”？", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting) { project in
            Button("删除项目", role: .destructive) {
                attempt {
                    try store.remove(project.id)
                    if let id = store.selectedID { activity.recordProjectSelection(id) }
                }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("仅移除这个项目及其关联。已保存的资源和正在运行的任务都会保留。") }
    }

    private func detail(_ project: WorkspaceProject, title: String) -> some View {
        let resources = Dictionary(catalog.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let count = project.resources.filter { resources[$0]?.problem != false }.count
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.title2.bold()).lineLimit(1).truncationMode(.middle).help(title)
                    Text("\(project.resources.count) 项资源 · \(count) 项待处理").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("编辑") { editing = project }
                Menu {
                    Button(project.pinned ? "从总览取消固定" : "固定到总览") {
                        var updated = project
                        updated.pinned.toggle()
                        attempt { try store.save(updated) }
                    }
                    Button("删除项目…", role: .destructive) { deleting = project }
                } label: { Image(systemName: "ellipsis") }.menuIndicator(.hidden).fixedSize().accessibilityLabel("更多项目操作")
                if !project.startup.isEmpty {
                    Button("启动 \(project.startup.count) 项…", systemImage: "play.fill") {
                        if let ref = project.resources.first(where: { project.startup.contains($0) && resolve($0) == nil }) {
                            let name = resources[ref]?.entry.title ?? "\(ref.kind.page.title) · 关联失效"
                            let remedy = ref.kind == .task && resources[ref] != nil ? "请检查运行状态、工作目录和 Python 环境。" : "请重新定位或编辑项目中的关联。"
                            store.notice = "无法启动“\(name)”。\(remedy)"
                        } else { attempt { plan = try ProjectLaunchPlan(project: project, resolve: resolve) } }
                    }.buttonStyle(.borderedProminent)
                }
            }.disabled(store.launching != nil)
            Divider()
            if project.resources.isEmpty {
                ContentUnavailableView("还没有关联资源", systemImage: "link", description: Text("点按编辑，从现有工具中选择资源与启动项。"))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(project.resources) { ref in
                            if let row = resources[ref] {
                                Button { activity.review(row.entry.id) } label: {
                                    HStack(spacing: 12) {
                                        OverviewToolIcon(ref.kind.page, size: 32)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(row.entry.title).fontWeight(.medium)
                                            Text(row.entry.subtitle).font(.callout).foregroundStyle(.secondary)
                                        }.lineLimit(1)
                                        Spacer(minLength: 0)
                                        if project.startup.contains(ref) { Image(systemName: "play.circle").help("已加入启动项") }
                                        if let status = row.status {
                                            Text(status).lineLimit(1).fixedSize().foregroundStyle(row.failed ? Color.red : row.problem ? .orange : .secondary)
                                        }
                                        Image(systemName: "chevron.forward").foregroundStyle(.tertiary)
                                    }.padding(12).appSurface()
                                }.buttonStyle(AppCardButtonStyle()).help(row.menuTitle)
                            } else {
                                HStack {
                                    Label("\(ref.kind.page.title) · 关联失效", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                                    Spacer()
                                    Button("重新关联…") { editing = project }.disabled(store.launching != nil)
                                }.padding(12).appSurface()
                            }
                        }
                    }.padding(2)
                }
            }
        }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func resolve(_ ref: ProjectReference) -> ProjectAction? {
        switch ref.kind {
        case .shortcut:
            guard let item = launchpad.item(withID: ref.objectID), item.isAvailable,
                  ProjectPreflight.matchesTarget(item) else { return nil }
            return .launch(item)
        case .task:
            guard runner.snapshots[ref.objectID]?.state.isActive != true, !runner.isStopping(ref.objectID),
                  let task = runner.tasks.first(where: { $0.id == ref.objectID }),
                  ProjectPreflight.canStart(task, runner: runner) else { return nil }
            return .run(task)
        default: return nil
        }
    }

    private func perform(_ action: ProjectAction) async throws {
        switch action {
        case .launch(let item):
            do { _ = try await LaunchpadOpenService.open(item) }
            catch {
                if launchpad.stillTargets(item) { launchpad.markUnavailable(itemID: item.id) }
                throw error
            }
            if launchpad.stillTargets(item) { launchpad.markOpened(itemID: item.id) }
        case .run(let task): try runner.startApproved(task.id)
        }
    }

    private func attempt(_ operation: () throws -> Void) {
        do { try operation() } catch { store.notice = error.localizedDescription }
    }

    private func saveProject(_ draft: WorkspaceProject) throws {
        try store.save(draft)
        // Saving already selected it. Record history without posting a delayed navigation request.
        activity.recordProjectSelection(draft.id)
    }
}

private struct ProjectEditor: View {
    @State var draft: WorkspaceProject
    let catalog: [ProjectResource]
    let save: (WorkspaceProject) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var error: String?

    var body: some View {
        let known = Set(catalog.map(\.id))
        let filtered = catalog.filter { query.isEmpty || $0.entry.title.localizedCaseInsensitiveContains(query) || $0.entry.subtitle.localizedCaseInsensitiveContains(query) }
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("项目设置").font(.title2.bold())
                Spacer()
                Toggle("固定到总览", isOn: $draft.pinned)
            }
            TextField("项目名称", text: $draft.name).textFieldStyle(.roundedBorder)
            TextField("筛选收藏、服务器、任务、环境和对话", text: $query).textFieldStyle(.roundedBorder)
            Text("先关联资源，再勾选需要一起启动的项目。每次启动前都会显示清单。")
                .font(.callout).foregroundStyle(.secondary)
            List {
                ForEach(draft.resources.filter { !known.contains($0) }) { ref in
                    let replacements = ProjectResource.replacements(for: ref, in: draft, catalog: catalog)
                    HStack {
                        Text("\(ref.kind.page.title) · 关联失效").foregroundStyle(.orange)
                        Spacer()
                        if replacements.isEmpty {
                            Text("暂无可关联的同类资源").font(.callout).foregroundStyle(.secondary)
                        } else {
                            Menu("重新关联") {
                                ForEach(replacements) { row in
                                    Button(row.menuTitle) { draft.replace(ref, with: row.id) }
                                }
                            }.fixedSize()
                        }
                        Button("移除") { draft.setLinked(false, ref) }
                    }
                }
                ForEach(filtered) { row in
                    let linked = draft.resources.contains(row.id)
                    HStack(spacing: 8) {
                        Toggle(isOn: Binding(get: { linked }, set: { draft.setLinked($0, row.id) })) {
                            Text(row.entry.title).lineLimit(1)
                        }
                        Text(row.entry.subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                        Spacer()
                        if row.id.kind == .shortcut && row.problem { Text("需重新定位").font(.callout).foregroundStyle(.orange) }
                        if linked && row.id.launchable {
                            Toggle("一起启动", isOn: Binding(get: { draft.startup.contains(row.id) }, set: { on in
                                if on { draft.startup.insert(row.id) } else { draft.startup.remove(row.id) }
                            })).disabled(row.id.kind == .shortcut && row.problem && !draft.startup.contains(row.id))
                        }
                    }.padding(.vertical, 3).help(row.menuTitle)
                }
                if filtered.isEmpty { Text(catalog.isEmpty ? "请先在对应工具中添加资源。" : "没有匹配的资源").foregroundStyle(.secondary) }
            }.listStyle(.inset).frame(height: 245)
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Text("已关联 \(draft.resources.count) 项 · 启动 \(draft.startup.count) 项").foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    do { try save(draft); dismiss() } catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).disabled(!draft.isValid)
            }
        }.padding(22).frame(width: 575)
    }
}

private struct ProjectLaunchReview: View {
    let plan: ProjectLaunchPlan
    let perform: () -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("启动“\(plan.project.name)”").font(.title2.bold()).lineLimit(1)
            Text("将按顺序打开收藏或运行已保存的命令。如有失败，保留已启动的项目并停止后续操作。")
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(plan.actions) { row in
                        Text(row.action.name).font(.headline)
                        Text(row.action.summary).font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        Divider()
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 250)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("确认启动 \(plan.actions.count) 项", action: perform).buttonStyle(.borderedProminent)
            }
        }.padding(24).frame(width: 540)
    }
}
