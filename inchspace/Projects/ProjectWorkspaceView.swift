import SwiftUI

struct ProjectResource: Identifiable {
    struct Status {
        let text: String
        let severity: AppSeverity
        var symbol: String?
    }

    let id: ProjectReference
    var entry: WorkspaceEntry
    var status: Status?
    var problem = false

    static func command(_ task: RunnerTask, group: String?, state: RunnerTaskState) -> Self {
        Self(id: .init(kind: .task, objectID: task.id), entry: .command(task, group: group),
             status: .init(text: state.title, severity: state.severity, symbol: state.symbol), problem: state == .failed)
    }

    static func sync(_ task: FileSyncTask, server: String?, active: Bool, awaitingTrust: Bool, hasIssue: Bool) -> Self {
        let failed = !awaitingTrust && !active && task.lastFailure != nil
        let status: Status?
        if awaitingTrust { status = .init(text: "待确认服务器身份", severity: .pending) }
        else if active && hasIssue { status = .init(text: "同步中 · 检查监听", severity: .warning) }
        else if active { status = .init(text: "同步中", severity: .inProgress) }
        else if failed { status = .init(text: "同步失败", severity: .error) }
        else if hasIssue { status = .init(text: "检查监听", severity: .warning) }
        else { status = nil }
        // A live transfer can still have an outstanding watcher issue.
        return Self(id: .init(kind: .sync, objectID: task.id), entry: .sync(task, server: server),
                    status: status, problem: awaitingTrust || failed || hasIssue)
    }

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

private struct ProjectEditorRequest: Identifiable {
    let draft: WorkspaceProject
    var templateName: String?
    var id: UUID { draft.id }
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
    @State private var editing: ProjectEditorRequest?
    @State private var deleting: WorkspaceProject?
    @State private var plan: ProjectLaunchPlan?
    @State private var stopPlan: ProjectStopPlan?
    @State private var comparison: ProjectComparison?
    @State private var usage: ProjectResourceUsageSheet.Request?
    @State private var launchTask: Task<Void, Never>?

    private var reviewing: Bool { comparison != nil || usage != nil }
    private var hasPresentation: Bool { editing != nil || plan != nil || stopPlan != nil || deleting != nil || reviewing }

    private var canManage: Bool {
        !store.loadFailed && !store.isBusy && launchTask == nil && !hasPresentation
    }

    private func compareProject(_ id: UUID) {
        guard canManage else { return }
        comparison = ProjectComparison(sourceID: id, in: store, catalog: catalog)
    }

    private var usageSnapshot: ProjectResourceUsage.Snapshot {
        .init(projects: store.projects, launchpad: launchpad, runner: runner, sync: sync,
              servers: servers, python: python, chat: chat)
    }

    private func showResourceUsage() {
        guard canManage, !store.projects.isEmpty else { return }
        usage = .init(snapshot: usageSnapshot)
    }

    private func createProject() {
        guard canManage else { return }
        editing = .init(draft: WorkspaceProject())
    }

    private func createProject(from id: UUID) {
        guard canManage, store.selectedID == id, let source = store.projects.first(where: { $0.id == id }) else { return }
        let title = WorkspaceProject.displayNames(store.projects)[id] ?? source.name
        editing = .init(draft: source.templateDraft(among: store.projects), templateName: title)
    }

    private var catalog: [ProjectResource] {
        let issues = Set(activity.items.map(\.id))
        let unavailable = Set(launchpad.library.items.filter { !$0.isAvailable }.map(\.id))
        let groups = Dictionary(runner.taskGroups.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let hosts = Dictionary(servers.servers.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var rows = launchpad.library.searchCatalog.compactMap { entry -> ProjectResource? in
            guard case let .shortcut(id, _) = entry.id else { return nil }
            let missing = unavailable.contains(id)
            return ProjectResource(id: .init(kind: .shortcut, objectID: id), entry: entry,
                                   status: missing ? .init(text: "需重新定位", severity: .warning) : nil, problem: missing)
        }
        rows += runner.tasks.map { task in
            ProjectResource.command(task, group: task.groupID.flatMap { groups[$0] },
                                    state: runner.snapshots[task.id]?.state ?? .stopped)
        }
        rows += sync.tasks.map { task in
            ProjectResource.sync(task, server: hosts[task.serverID], active: sync.running.contains(task.id),
                                 awaitingTrust: sync.isAwaitingTrust(task.id), hasIssue: issues.contains(.sync(task.id)))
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
                            status: session.approval == nil ? nil : .init(text: "等待确认", severity: .pending),
                            problem: session.approval != nil)
        }
        return ProjectResource.distinguished(rows)
    }

    var pageContent: some View {
        VStack(spacing: 0) {
            if let feedback = store.feedback {
                AppBanner(feedback.text, severity: feedback.severity).padding(12)
            } else if let error = chat.startError {
                AppBanner(error, severity: .error).padding(12)
            }
            if let progress = store.launchProgress {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(progress).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if store.launching != nil {
                        Button(store.stopping ? "正在停止…" : "停止后续启动") { store.stopLaunching() }.disabled(store.stopping)
                    }
                }.padding(12)
            }
            if store.projects.isEmpty {
                ContentUnavailableView("将常用资源放在一起", systemImage: "folder.badge.plus",
                                       description: Text("新建项目，关联启动台收藏、命令任务和 Docker 容器等资源。"))
            } else {
                let names = WorkspaceProject.displayNames(store.projects)
                GeometryReader { geometry in
                    let width = geometry.size.width
                    let sidebarWidth = min(245, max(160, (width * 0.29).rounded()))
                    HStack(spacing: 0) {
                        List(selection: Binding(get: { store.selectedID }, set: { id in
                            if let id, id != store.selectedID { activity.review(.project(id)) }
                        })) {
                            ForEach(store.projects) { project in
                                let name = names[project.id] ?? project.name
                                let running = store.isRunning(project.id)
                                Label(name, systemImage: running ? "play.circle.fill" : project.pinned ? "pin.fill" : "folder")
                                    .lineLimit(1).truncationMode(.middle).tag(project.id)
                                    .accessibilityValue(running ? "有运行项或待停止项" : "")
                                    .help(running ? "\(name) · 有运行项或待停止项" : name)
                            }
                        }.listStyle(.inset).frame(width: sidebarWidth)
                        Divider()
                        if let current = store.projects.first(where: { $0.id == store.selectedID }) {
                            detail(current, title: names[current.id] ?? current.name, compact: width - sidebarWidth < 510)
                        } else { ContentUnavailableView("选择项目", systemImage: "folder") }
                    }
                }
            }
        }
        .disabled(reviewing)
        .appWindowToolbar(.projects, subtitle: "\(store.projects.count) 个项目 · 打开项目只查看状态") {
            Button("资源引用…", systemImage: "link", action: showResourceUsage)
                .labelStyle(.titleAndIcon).disabled(!canManage || store.projects.isEmpty)
                .help("查看哪些项目引用了同一资源，以及各项目的启动顺序")
            Button("新建项目", systemImage: "plus", action: createProject)
                .appPrimaryToolbarAction().disabled(!canManage)
        }
        .appCommands {
            if canManage {
                AppCommand("新建项目", key: "n", action: createProject)
                if !store.projects.isEmpty { AppCommand("资源引用…", action: showResourceUsage) }
                if let id = store.selectedID { AppCommand("项目关联对比…") { compareProject(id) } }
            }
        }
        .task { await chat.start(settings: settings) }
        .onDisappear { launchTask?.cancel(); usage = nil }
        .onChange(of: store.selectedID) { _, _ in launchTask?.cancel() }
        .preference(key: WorkspaceEditorPresented.self, value: hasPresentation)
        .sheet(item: $usage) { request in
            let current = usage?.id == request.id && !store.loadFailed && !store.isBusy &&
                launchTask == nil && request.snapshot == usageSnapshot
            ProjectResourceUsageSheet(request: request, isCurrent: current) {
                if usage?.id == request.id { usage = nil }
            }
            .id(request.id)
        }
        .sheet(item: $comparison) { request in
            ProjectComparisonView(comparison: request, isCurrent: request.isCurrent(in: store, catalog: catalog), select: { id in
                comparison?.select(id, requestID: request.id, in: store, catalog: catalog) == true
            }, close: {
                if comparison?.id == request.id { comparison = nil }
            })
        }
        .sheet(item: $editing) { request in
            ProjectEditor(draft: request.draft, templateName: request.templateName, catalog: catalog,
                          client: store.dockerClient, save: saveProject)
        }
        .sheet(item: $plan) { current in
            ProjectLaunchReview(plan: current, title: WorkspaceProject.displayNames(store.projects)[current.id]) {
                guard launchTask == nil, !reviewing else { return }
                plan = nil
                launchTask = Task {
                    defer { launchTask = nil }
                    await store.launch(current, resolve: resolve) { try await perform($0, projectID: current.id) }
                }
            }
        }
        .sheet(item: $stopPlan) { current in
            ProjectStopReview(plan: current, title: WorkspaceProject.displayNames(store.projects)[current.id]) {
                guard stopPlan == current, !store.isBusy else { return }
                stopPlan = nil
                // Once confirmed, shutdown continues even if the user navigates elsewhere.
                Task { await store.stop(current) }
            }
        }
        .confirmationDialog("删除“\(deleting?.name ?? "")”？", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting) { project in
            Button("删除项目", role: .destructive) {
                guard !reviewing else { return }
                attempt {
                    try store.remove(project.id)
                    if let id = store.selectedID { activity.recordProjectSelection(id) }
                }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("仅移除这个项目及其关联。已保存的资源和正在运行的任务都会保留。") }
    }

    private func detail(_ project: WorkspaceProject, title: String, compact: Bool) -> some View {
        let resources = Dictionary(catalog.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let count = project.resources.filter { resources[$0]?.problem != false }.count
        let startup = project.orderedStartup
        let running = store.isRunning(project.id)
        let numbers = Dictionary(uniqueKeysWithValues: startup.enumerated().map { ($0.element, $0.offset + 1) })
        let header = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: AppTokens.inlineGap)) : AnyLayout(HStackLayout())
        return VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            header {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.title2.bold()).lineLimit(1).truncationMode(.middle).help(title)
                    Text(project.resourceSummary + (count > 0 ? " · \(count) 项待处理" : ""))
                        .font(.callout).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: AppTokens.inlineGap) {
                    Button("编辑") { if canManage { editing = .init(draft: project) } }.fixedSize()
                        .disabled(running).help(running ? "请先停止项目，再编辑启动设置" : "编辑项目")
                    Menu {
                        Button("项目关联对比…", systemImage: "rectangle.split.2x1") { compareProject(project.id) }
                        Button("以此为模板新建…", systemImage: "doc.on.doc") {
                            createProject(from: project.id)
                        }
                        Button(project.pinned ? "从总览取消固定" : "固定到总览") {
                            guard canManage else { return }
                            var updated = project
                            updated.pinned.toggle()
                            attempt { try store.save(updated) }
                        }
                        Divider()
                        Button("删除项目…", role: .destructive) { if canManage { deleting = project } }
                            .disabled(running)
                    } label: { Image(systemName: "ellipsis") }.menuIndicator(.hidden).fixedSize().accessibilityLabel("更多项目操作")
                    if compact { Spacer(minLength: 0) }
                    if running {
                        Button("停止项目…", systemImage: "stop.fill") {
                            if canManage { stopPlan = store.stopPlan(for: project) }
                        }.fixedSize()
                    } else if project.hasStartup {
                        Button(project.dockerContainers.isEmpty ? "启动 \(startup.count) 项…" : "启动项目…", systemImage: "play.fill") {
                            guard canManage else { return }
                            if let index = startup.firstIndex(where: { resolve($0) == nil }) {
                                let ref = startup[index]
                                let name = resources[ref]?.entry.title ?? "\(ref.kind.page.title) · 关联失效"
                                let remedy = ref.kind == .task && resources[ref] != nil ? "请检查运行状态、工作目录和 Python 环境。" : "请重新定位或编辑项目中的关联。"
                                store.showNotice("无法启动第 \(index + 1) 项“\(name)”。\(remedy)", severity: .error)
                            } else { attempt { plan = try ProjectLaunchPlan(project: project, resolve: resolve) } }
                        }.buttonStyle(.borderedProminent).fixedSize()
                    }
                }
            }.disabled(!canManage)
            Divider()
            if project.resources.isEmpty && project.dockerContainers.isEmpty {
                ContentUnavailableView("还没有关联资源", systemImage: "link", description: Text("点按编辑，选择关联资源、启动项或 Docker 容器。"))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if !project.dockerContainers.isEmpty {
                            ProjectDockerSummary(names: project.dockerContainers, client: store.dockerClient,
                                                 busy: store.isBusy, uses: store.stopPlan(for: project)?.containers ?? [])
                                .id(project.id)
                        }
                        ForEach(project.resources) { ref in
                            if let row = resources[ref] {
                                Button { activity.review(row.entry.id) } label: {
                                    HStack(spacing: 12) {
                                        OverviewToolIcon(ref.kind.page, size: 32)
                                        ProjectResourceSummary(reference: ref, resource: row, startupNumber: numbers[ref], compact: compact)
                                        Image(systemName: "chevron.forward").foregroundStyle(.tertiary)
                                    }.padding(12).appSurface()
                                }.buttonStyle(AppCardButtonStyle()).help(row.menuTitle)
                            } else {
                                HStack(spacing: AppTokens.rowGap) {
                                    OverviewToolIcon(ref.kind.page, size: 32)
                                    ProjectResourceSummary(reference: ref, resource: nil, startupNumber: numbers[ref], compact: compact)
                                    Button("重新关联…") { if canManage { editing = .init(draft: project) } }
                                        .fixedSize().disabled(!canManage || running)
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

    private func perform(_ action: ProjectAction, projectID: UUID) async throws {
        switch action {
        case .launch(let item):
            do { _ = try await LaunchpadOpenService.open(item) }
            catch {
                if launchpad.stillTargets(item) { launchpad.markUnavailable(itemID: item.id) }
                throw error
            }
            if launchpad.stillTargets(item) { launchpad.markOpened(itemID: item.id) }
        case .run(let task): try runner.startForProject(task, projectID: projectID)
        }
    }

    private func attempt(_ operation: () throws -> Void) {
        do { try operation() } catch { store.showNotice(error.localizedDescription, severity: .error) }
    }

    private func saveProject(_ draft: WorkspaceProject) throws {
        guard !reviewing else { throw ProjectError.invalid }
        try store.save(draft)
        // Saving already selected it. Record history without posting a delayed navigation request.
        activity.recordProjectSelection(draft.id)
    }
}

private struct ProjectResourceSummary: View {
    let reference: ProjectReference
    let resource: ProjectResource?
    var startupNumber: Int?
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(resource?.entry.title ?? reference.kind.page.title).fontWeight(.medium).truncationMode(.middle)
            if startupNumber != nil || resource != nil {
                HStack(spacing: AppTokens.inlineGap) {
                    if let startupNumber {
                        Text("启动项 \(startupNumber)").fontWeight(.medium).monospacedDigit().fixedSize()
                            .accessibilityLabel("第 \(startupNumber) 个启动项")
                    }
                    if let resource { Text(resource.entry.subtitle).foregroundStyle(.secondary).truncationMode(.middle) }
                }.font(.callout)
            }
            if compact { badge }
        }.lineLimit(1)
        Spacer(minLength: 0)
        if !compact { badge }
    }

    @ViewBuilder private var badge: some View {
        if resource == nil {
            AppStatusBadge("关联失效", severity: .warning).fixedSize()
        } else if let status = resource?.status {
            AppStatusBadge(status.text, severity: status.severity, symbol: status.symbol).fixedSize()
        }
    }
}

struct ProjectEditor: View {
    private enum Page { case resources, docker, startup }

    @State var draft: WorkspaceProject
    var templateName: String?
    let catalog: [ProjectResource]
    let client: any ProjectDockerClient
    let save: (WorkspaceProject) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var page: Page = .resources
    @State private var query = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                if let templateName {
                    Text("从模板新建项目").font(.title2.bold()).fixedSize()
                    Text(templateName).lineLimit(1).truncationMode(.middle).help(templateName).foregroundStyle(.secondary)
                } else {
                    Text("项目设置").font(.title2.bold())
                }
                Spacer()
                Toggle("固定到总览", isOn: $draft.pinned).fixedSize()
            }
            TextField("项目名称", text: $draft.name).textFieldStyle(.roundedBorder)
            HStack {
                Picker("项目设置", selection: $page) {
                    Text("关联资源").tag(Page.resources)
                    Text("Docker 容器").tag(Page.docker)
                    Text("启动顺序（\(draft.startup.count)）").tag(Page.startup)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer(minLength: AppTokens.inlineGap)
                if page == .resources {
                    // Filtering is live. Keep Return in the search field instead of saving the sheet.
                    LocalToolSearchField(prompt: "筛选关联资源", text: $query,
                                         findTitle: "搜索可关联的项目资源",
                                         onCancel: { if query.isEmpty { dismiss() } else { query = "" } }, onSubmit: {})
                }
            }.frame(height: 26)
            Text(instructions).font(.callout).foregroundStyle(.secondary)
            Group {
                if page == .resources {
                    resourceList
                } else if page == .docker {
                    ProjectDockerPicker(selection: $draft.dockerContainers, client: client)
                } else if draft.startup.isEmpty {
                    ContentUnavailableView {
                        Label("还没有收藏或命令启动项", systemImage: "list.number")
                    } description: {
                        Text(draft.dockerContainers.isEmpty ? "关联启动台收藏或命令任务，然后勾选「一起启动」。" : "项目可以只启动 Docker 容器。")
                    } actions: {
                        Button("选择关联资源") { query = ""; page = .resources }
                    }
                } else {
                    ProjectStartupOrder(draft: $draft, catalog: catalog)
                }
            }.frame(maxWidth: .infinity).frame(height: 245)
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Text(draft.dockerContainers.isEmpty ? "已关联 \(draft.resources.count) 项 · 启动 \(draft.startup.count) 项" :
                        "先准备 \(draft.dockerContainers.count) 个容器" + (draft.startup.isEmpty ? "" : " · 再启动 \(draft.startup.count) 项"))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    do { try save(draft); dismiss() } catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).disabled(!draft.isValid)
            }
        }.padding(22).frame(width: 575)
    }

    private var instructions: String {
        if page == .docker { return "勾选本机已有的容器。启动项目时会先等容器就绪。" }
        if page == .startup {
            return draft.dockerContainers.isEmpty ? "按清单顺序发起启动，不等待命令执行结束。可在「关联资源」中更改启动项。"
                : "先等 \(draft.dockerContainers.count) 个 Docker 容器就绪，再按以下顺序启动，不等待命令执行结束。"
        }
        if templateName != nil { return "两个项目共用关联的资源。请重新勾选需要一起启动的收藏、任务和 Docker 容器。" }
        return "先关联资源，再勾选「一起启动」。启动前会显示确认清单。"
    }

    private var resourceList: some View {
        let known = Set(catalog.map(\.id))
        let filtered = catalog.filter { query.isEmpty || $0.entry.title.localizedCaseInsensitiveContains(query) || $0.entry.subtitle.localizedCaseInsensitiveContains(query) }
        return List {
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
                    if row.id.kind == .shortcut && row.problem { AppStatusBadge("需重新定位", severity: .warning).fixedSize() }
                    if linked && row.id.launchable {
                        Toggle("一起启动", isOn: Binding(get: { draft.startup.contains(row.id) }, set: { on in
                            if on { draft.startup.insert(row.id) } else { draft.startup.remove(row.id) }
                        }))
                        .accessibilityLabel("一起启动 · \(row.menuTitle)")
                        .disabled(row.id.kind == .shortcut && row.problem && !draft.startup.contains(row.id))
                    }
                }.padding(.vertical, 3).help(row.menuTitle)
            }
            if filtered.isEmpty { Text(catalog.isEmpty ? "请先在对应工具中添加资源。" : "没有匹配的资源").foregroundStyle(.secondary) }
        }.listStyle(.inset)
    }
}

private struct ProjectStartupOrder: View {
    private struct Move: Hashable {
        let reference: ProjectReference
        let offset: Int
    }

    @Binding var draft: WorkspaceProject
    let catalog: [ProjectResource]
    @FocusState private var focus: Move?
    @State private var moved: ProjectReference?

    var body: some View {
        let startup = draft.orderedStartup
        let resources = Dictionary(catalog.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        ScrollViewReader { proxy in
            List {
                ForEach(startup.enumerated(), id: \.element.id) { index, ref in
                    let row = resources[ref]
                    let name = row?.menuTitle ?? "\(ref.kind.page.title) · 关联失效"
                    HStack(spacing: AppTokens.inlineGap) {
                        Text("\(index + 1)").font(.headline).monospacedDigit().frame(minWidth: 24, alignment: .trailing)
                            .accessibilityLabel("第 \(index + 1) 项")
                        ProjectResourceSummary(reference: ref, resource: row)
                        moveButton(ref, name: name, index: index, count: startup.count, by: -1)
                        moveButton(ref, name: name, index: index, count: startup.count, by: 1)
                    }
                    .frame(minHeight: AppTokens.minRowHeight)
                    .alignmentGuide(.listRowSeparatorLeading) { _ in 24 + AppTokens.inlineGap }
                    .help(name).id(ref)
                }
            }
            .listStyle(.inset)
            .onChange(of: startup) { _, _ in
                if let moved { proxy.scrollTo(moved) }
            }
        }
    }

    private func moveButton(_ ref: ProjectReference, name: String, index: Int, count: Int, by offset: Int) -> some View {
        let title = offset < 0 ? "上移" : "下移"
        let move = Move(reference: ref, offset: offset)
        let destination = index + offset
        return Button {
            let wasFocused = focus == move
            moved = ref
            draft.moveStartup(ref, by: offset)
            if wasFocused {
                let next = (0..<count).contains(destination + offset) ? offset : -offset
                focus = Move(reference: ref, offset: next)
            }
            AccessibilityNotification.Announcement("\(name)已移至第 \(destination + 1) 项，共 \(count) 项").post()
        } label: {
            Label("\(title) · \(name)", systemImage: offset < 0 ? "chevron.up" : "chevron.down")
                .labelStyle(.iconOnly).frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.borderless).focused($focus, equals: move)
        .disabled(!(0..<count).contains(destination)).help(title)
    }
}

struct ProjectLaunchReview: View {
    let plan: ProjectLaunchPlan
    var title: String?
    let perform: () -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("启动“\(title ?? plan.project.name)”").font(.title2.bold()).lineLimit(1).truncationMode(.middle)
            if plan.project.dockerContainers.isEmpty {
                Text("按清单顺序发起启动，不等待命令执行结束。某项未能启动时，保留已启动的项目并停止后续操作。")
                    .foregroundStyle(.secondary)
            } else {
                Text("复用正在运行的容器，启动其余容器。有健康检查时会等检查通过。停止项目时只停由项目启动且不再共用的容器。")
                    .foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !plan.project.dockerContainers.isEmpty {
                        Label("Docker 容器（\(plan.project.dockerContainers.count)）", systemImage: "shippingbox").font(.headline)
                        ForEach(plan.project.dockerContainers, id: \.self) { name in
                            Text(name).font(.body.monospaced()).textSelection(.enabled)
                        }
                        if !plan.actions.isEmpty {
                            Divider()
                            Text("容器全部就绪后依次启动").font(.headline)
                        }
                    }
                    ForEach(plan.actions.enumerated(), id: \.element.id) { index, row in
                        Text("\(index + 1). \(row.action.name)").font(.headline).monospacedDigit().textSelection(.enabled)
                        Text(row.action.summary).font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        Divider()
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 250)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(plan.project.dockerContainers.isEmpty ? "确认启动 \(plan.actions.count) 项" : "确认启动项目", action: perform)
                    .buttonStyle(.borderedProminent)
            }
        }.padding(24).frame(width: 540)
    }
}
