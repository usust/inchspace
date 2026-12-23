import AppKit
import SwiftUI

struct FileSyncView: WorkspacePage {
    @ObservedObject var store: FileSyncStore
    @ObservedObject var manager: ServerManager
    @ObservedObject private var petRoute = PetFileRoute.shared
    @FocusState private var listFocused: Bool
    @State private var editing: FileSyncTask?
    @State private var preview: FileSyncPreviewRequest?
    @State private var history: FileSyncHistoryScope?
    @State private var confirmation: SyncConfirmation?
    @StateObject private var batch = AppBatchOperation<UUID>()
    @Environment(\.openDestination) private var openDestination

    @SceneSelection<UUID>("sync.selection") private var selection
    @SceneStorage("sync.inspector") private var inspectorVisible = false
    private var selectedTasks: [FileSyncTask] {
        let ids = selection
        return store.tasks.filter { ids.contains($0.id) }
    }
    private var selected: FileSyncTask? { selection.count == 1 ? selectedTasks.first : nil }
    private var directServer: Server? { manager.servers.first { $0.jumpHostID == nil } }
    private var subtitle: String {
        let failures = store.tasks.count { $0.lastFailure != nil && !store.running.contains($0.id) }
        return "\(store.tasks.count) 项任务 · \(store.running.count) 项运行中" + (failures > 0 ? " · \(failures) 项失败" : "")
            + (store.watchFailures.isEmpty ? "" : " · \(store.watchFailures.count) 项监听异常")
    }
    private var presentsSheet: Binding<Bool> {
        Binding(get: { store.showsEditor || store.pendingTrust != nil || preview != nil || history != nil }, set: { value in
            guard !value else { return }
            if preview != nil { preview = nil }
            else if history != nil { history = nil }
            else if store.showsEditor { store.showsEditor = false; editing = nil } else { store.dismissTrust() }
        })
    }

    var pageContent: some View {
        AppPage(.browser) {
            VStack(alignment: .leading, spacing: 0) {
                if let error = store.errorMessage { AppBanner(error, severity: .error) }
                List(selection: $selection) {
                    ForEach(store.tasks) { task in taskRow(task).tag(task.id) }
                }.listStyle(.inset).focused($listFocused)
                .scrollContentBackground(.hidden)
                .contextMenu(forSelectionType: UUID.self) { ids in
                    let targets = store.tasks.filter { ids.contains($0.id) }
                    if targets.count == 1, let task = targets.first { taskActions(task) }
                    else if !targets.isEmpty { batchActions(targets) }
                    else if directServer != nil { Button("新建任务…", action: newTask) }
                    Divider()
                    Button("全选任务") { selection = Set(store.tasks.map(\.id)) }
                    Button("清除选择") { selection.removeAll() }.disabled(selection.isEmpty)
                } primaryAction: { ids in if ids.count == 1 { selection = ids; inspectorVisible = true } }
                .onKeyPress(.return) {
                    guard selection.count == 1 else { return .ignored }
                    inspectorVisible = true; return .handled
                }
                .appSelection($selection, visible: store.tasks.map(\.id))
                .onDeleteCommand { confirm(.delete, selectedTasks) }
                .overlay {
                    if store.tasks.isEmpty {
                        AppEmptyState("尚无同步任务", symbol: "arrow.triangle.2.circlepath",
                                      description: directServer == nil ? "请先添加可直接连接的服务器，文件同步暂不支持跳板机。" : "选择服务器目录、本地保存位置和同步频率。",
                                      actionTitle: directServer == nil ? "管理服务器" : "新建任务",
                                      action: { if directServer == nil { openDestination(.servers) } else { newTask() } })
                    }
                }
                .appSurface(cornerRadius: AppTokens.radiusPanel)
                if selection.isEmpty {
                    Label("关闭窗口后继续同步。退出应用或 Mac 休眠时暂停，恢复后补同步。", systemImage: "clock.arrow.circlepath")
                        .font(.caption).foregroundStyle(.secondary).padding(AppTokens.rowGap)
                } else {
                    AppBatchBar(count: selection.count, clear: { selection.removeAll() }) {
                        if let selected { previewButton(selected) }
                        Button("立即同步") { run(.sync, selectedTasks) }.disabled(batch.running)
                        Menu("更多") { batchActions(selectedTasks) }.disabled(batch.running)
                    }
                }
                AppBatchFeedback(operation: batch)
            }
            .padding(.horizontal, AppTokens.compactMargin).padding(.top, AppTokens.rowGap)
        }
        .onChange(of: petRoute.id(for: .fileSync), initial: true) { _, _ in
            guard let directory = petRoute.take(.fileSync) else { return }
            guard let server = directServer else { store.errorMessage = "请先添加可直连的服务器，再创建同步任务。"; return }
            guard !presentsSheet.wrappedValue else { store.errorMessage = "请先完成当前操作。"; return }
            do {
                var draft = FileSyncTask(name: directory.lastPathComponent, serverID: server.id)
                draft.localBookmark = try SecurityScopedBookmarkService.makeWritableBookmark(for: directory)
                draft.localPath = directory.path
                draft.enabled = false
                editing = draft
                store.showsEditor = true
            } catch { store.errorMessage = error.localizedDescription }
        }
        .onChange(of: store.requestedReview, initial: true) { _, request in
            guard let request else { return }
            store.requestedReview = nil
            guard let task = store.tasks.first(where: { $0.id == request.id }) else { return }
            selection = [task.id]
            inspectorVisible = true
            if request.retry, !store.running.contains(task.id), store.pendingTrust == nil {
                confirm(.sync, [task])
            }
        }
        .appInspector(isPresented: $inspectorVisible, storageKey: "sync.inspectorWidth", selectionKey: selection, minLeading: 580) {
            if let task = selected {
                Form {
                    Section(task.name) {
                        LabeledContent("执行状态") {
                            status(task)
                        }
                        if let reason = task.lastFailure {
                            Text(reason).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                        }
                        LabeledContent("自动计划", value: task.planLabel)
                        if task.enabled {
                            LabeledContent(task.mode == .realtime ? "下次补查" : "下次同步") {
                                if store.isAwaitingTrust(task.id) { Text("等待确认身份") }
                                else if let next = task.nextScheduledSync, next > .now { AppTableDate(date: next) }
                                else { Text(store.running.contains(task.id) ? "本次结束后" : "即将执行") }
                            }
                        }
                        LabeledContent("最近成功") {
                            if let date = task.lastSuccess { AppTableDate(date: date) }
                            else { Text("尚未同步") }
                        }
                        if let duration = task.lastDuration, let count = task.lastChangeCount {
                            LabeledContent("上次成功耗时", value: duration < 0.1 ? "不足 0.1 秒" : "\(duration.formatted(.number.precision(.fractionLength(1)))) 秒")
                            LabeledContent("上次成功变更", value: "\(count) 项")
                        }
                    }
                    Section("同步位置") {
                        LabeledContent("服务器", value: manager.servers.first { $0.id == task.serverID }?.name ?? "服务器已移除")
                        LabeledContent("远程目录", value: task.remotePath)
                        LabeledContent("本地目录", value: task.localPath)
                        if task.deletesLocalFiles { AppStatusBadge("跟随远程删除", severity: .warning) }
                        previewButton(task)
                        LabeledContent("历史版本", value: task.historyPolicy == nil ? "未开启" : "已开启")
                        Button("查看历史版本…") { history = .task(task) }
                    }
                    if task.mode == .realtime {
                        Section("实时监听") {
                            if let failure = store.watchFailures[task.id] {
                                Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled)
                            } else { Text(task.enabled ? (store.watchStatus[task.id] ?? "等待建立监听") : "实时监听已暂停") }
                            Button("切换为定时同步") { var copy = task; copy.mode = .scheduled; _ = store.save(copy) }
                        }
                    }
                    Section("同步日志") {
                        Text(task.log.isEmpty ? "暂无日志" : task.log).font(.callout.monospaced()).textSelection(.enabled)
                    }
                }
                .formStyle(.grouped)
            } else if selection.count > 1 {
                Form { Section("已选 \(selection.count) 个任务") { LabeledContent("已启用", value: "\(selectedTasks.filter(\.enabled).count)"); LabeledContent("最近失败", value: "\(selectedTasks.filter { $0.lastFailure != nil }.count)") } }.formStyle(.grouped)
            } else { AppEmptyState("请选择任务", symbol: "arrow.triangle.2.circlepath", description: "选择任务以查看目录和最近同步记录。") }
        }
        .appWindowToolbar(.fileSync, subtitle: subtitle) {
            Button("检查器", systemImage: "sidebar.right") { inspectorVisible.toggle() }
            Menu("更多操作", systemImage: "ellipsis") {
                Button("全部立即同步（\(store.tasks.count)）…") { confirm(.sync, store.tasks) }.disabled(store.tasks.isEmpty || batch.running)
                Button("全部暂停（\(store.tasks.filter(\.enabled).count)）…") { confirm(.pause, store.tasks.filter(\.enabled)) }.disabled(!store.tasks.contains(where: \.enabled) || batch.running)
                Divider()
                Button("全部历史版本…", systemImage: "clock.arrow.circlepath") { history = .all }
                Button("下载监听程序…", action: downloadWatcher)
                Button("管理服务器…") { openDestination(.servers) }
            }
            if directServer != nil, !store.tasks.isEmpty { Button("新建任务", systemImage: "plus", action: newTask).appPrimaryToolbarAction() }
        }
        .appCommands {
            if directServer != nil { AppCommand("新建同步任务", key: "n", action: newTask) }
            AppCommand("显示或隐藏检查器", key: "i", modifiers: [.command, .option], action: { inspectorVisible.toggle() })
            if let task = selected { AppCommand("复制同步任务…", key: "d") { duplicate(task) } }
            if let task = selected, canPreview(task) { AppCommand("预览同步变更…") { showPreview(task) } }
            if !selectedTasks.isEmpty && !batch.running {
                AppCommand("立即同步 \(selection.count) 个任务") { run(.sync, selectedTasks) }
                AppCommand("暂停所选任务") { run(.pause, selectedTasks) }
                AppCommand("启用所选任务") { run(.enable, selectedTasks) }
                AppCommand("删除 \(selection.count) 个同步任务…") { confirm(.delete, selectedTasks) }
            }
            AppCommand("下载监听程序", action: downloadWatcher)
            AppCommand("查看同步历史版本…") { history = selected.map(FileSyncHistoryScope.task) ?? .all }
            AppCommand("管理服务器", action: { openDestination(.servers) })
        }
        .sheet(isPresented: presentsSheet, onDismiss: { editing = nil }) {
            if let preview {
                FileSyncPreviewSheet(store: store, manager: manager, request: preview, close: {
                    if self.preview?.id == preview.id { self.preview = nil }
                }, run: {
                    guard self.preview?.id == preview.id, store.isReady(for: manager), store.isCurrent(preview) else { return }
                    self.preview = nil
                    store.run(preview.task.id)
                }).id(preview.id)
            } else if let history {
                FileSyncHistorySheet(store: store, scope: history, close: { self.history = nil })
            } else if store.showsEditor {
                FileSyncEditor(store: store, manager: manager, task: editing ?? FileSyncTask(serverID: store.requestedServerID ?? directServer?.id ?? UUID(), remotePath: store.requestedRemotePath), close: { store.showsEditor = false; editing = nil })
            } else if let trust = store.pendingTrust {
                VStack(spacing: 0) {
                    if let error = store.errorMessage { AppBanner(error, severity: .error) }
                    AppTrustSheet(request: trust, confirmTitle: "信任并同步", cancel: store.dismissTrust) {
                        store.acceptTrust(trust)
                    }
                }
            }
        }
        .confirmationDialog(confirmation?.title ?? "同步任务", isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }), titleVisibility: .visible, presenting: confirmation) { item in
            Button(item.action.title, role: item.action == .delete ? .destructive : nil) { run(item.action, item.tasks) }
        } message: { item in Text(AppBatchConfirmation.message(names: item.tasks.map(\.name), consequence: item.consequence)) }
    }

    private struct SyncConfirmation {
        let action: FileSyncStore.BatchAction
        let tasks: [FileSyncTask]
        var title: String { "\(action.title)（\(tasks.count) 个任务）？" }
        var consequence: String {
            switch action {
            case .sync: "将按各任务配置同步文件，包括已有的覆盖和跟随删除规则。"
            case .pause: "将暂停自动同步，并取消这些任务正在进行的同步。"
            case .enable: "将恢复自动同步。"
            case .delete: "将永久移除任务配置，保留本地文件和历史版本。可在「全部历史版本」中恢复或清理。"
            }
        }
    }

    private func confirm(_ action: FileSyncStore.BatchAction, _ targets: [FileSyncTask]) {
        guard !targets.isEmpty, !batch.running else { return }
        confirmation = SyncConfirmation(action: action, tasks: targets)
    }

    private func run(_ action: FileSyncStore.BatchAction, _ tasks: [FileSyncTask]) {
        batch.run(ids: tasks.map(\.id), title: action.title, operation: { id in try await store.perform(action, id: id) }, completion: { selection.subtract($0); listFocused = true })
    }

    @ViewBuilder private func batchActions(_ targets: [FileSyncTask]) -> some View {
        Group {
            Button("立即同步 \(targets.count) 个任务") { run(.sync, targets) }
            Button("暂停自动同步") { run(.pause, targets) }
            Button("启用自动同步") { run(.enable, targets) }
            AppCopyButton("复制任务名称") { targets.map(\.name).joined(separator: "\n") }
            Button("删除 \(targets.count) 个同步任务…", role: .destructive) { confirm(.delete, targets) }
        }.disabled(batch.running)
    }

    private func duplicate(_ task: FileSyncTask) {
        editing = task.duplicateDraft
        store.showsEditor = true
    }

    private func status(_ task: FileSyncTask) -> some View {
        let result = task.resultState(running: store.running.contains(task.id), awaitingTrust: store.isAwaitingTrust(task.id))
        return AppStatusBadge(result.rawValue, severity: result.severity, symbol: result == .waiting ? "clock" : nil)
    }

    private func canPreview(_ task: FileSyncTask) -> Bool {
        !batch.running && !store.running.contains(task.id) && !store.isAwaitingTrust(task.id) &&
        manager.servers.contains(where: { $0.id == task.serverID && $0.jumpHostID == nil })
    }

    private func showPreview(_ task: FileSyncTask) {
        guard canPreview(task), let server = manager.servers.first(where: { $0.id == task.serverID }) else { return }
        preview = FileSyncPreviewRequest(task: task, server: server, saved: task)
    }

    private func previewButton(_ task: FileSyncTask) -> some View {
        Button("预览变更…") { showPreview(task) }.disabled(!canPreview(task))
            .help("比较新增、覆盖和删除项目，预览不会写入本地文件")
    }

    private func downloadWatcher() { FileSyncWatcherDownload.export { store.errorMessage = $0 } }

    private func newTask() {
        editing = nil
        store.requestedServerID = nil
        store.requestedRemotePath = ""
        store.showsEditor = true
    }

    private func taskRow(_ task: FileSyncTask) -> some View {
        let running = store.running.contains(task.id)
        let action = running ? "取消同步" : "立即同步"
        let server = manager.servers.first { $0.id == task.serverID }
        return HStack(spacing: AppTokens.rowGap) {
            OverviewSyncIcon()
            SyncTaskLabel(task: task, server: server, running: running, watchFailure: store.watchFailures[task.id])
            Spacer(minLength: 0)
            Button { selection = [task.id]; inspectorVisible = true } label: { status(task) }
                .buttonStyle(.plain).fixedSize().help(task.lastFailure == nil ? "查看同步详情" : "查看失败原因")
                .accessibilityHint(task.lastFailure == nil ? "查看同步详情" : "查看失败原因")
            Button(action) {
                if running { store.cancel(task.id) } else { store.run(task.id) }
            }
            .buttonStyle(WorkspaceOutlineButtonStyle()).fixedSize()
            .disabled(!running && (server == nil || server?.jumpHostID != nil))
            .accessibilityLabel("\(action) · \(task.name)")
            Menu("任务操作", systemImage: "ellipsis") { taskActions(task) }
                .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize().help("\(task.name)的操作")
        }.frame(minHeight: 64)
            .alignmentGuide(.listRowSeparatorLeading) { _ in 54 + AppTokens.rowGap }
    }

    @ViewBuilder private func taskActions(_ task: FileSyncTask) -> some View {
        Button("查看详情") { selection = [task.id]; inspectorVisible = true }
        previewButton(task)
        Button("查看历史版本…", systemImage: "clock.arrow.circlepath") { history = .task(task) }
        Button("复制任务…", systemImage: "plus.square.on.square") { duplicate(task) }
        Button("编辑任务") { editing = task; store.showsEditor = true }.disabled(store.running.contains(task.id)).help("同步完成后可编辑任务")
        Button(task.enabled ? "暂停自动同步" : "启用自动同步") { store.toggle(task) }
        Button("打开本地目录") { NSWorkspace.shared.open(URL(fileURLWithPath: task.localPath)) }
        Divider()
        Button("删除任务…", role: .destructive) { confirm(.delete, [task]) }
    }
}

private struct SyncTaskLabel: View {
    let task: FileSyncTask
    let server: Server?
    let running: Bool
    let watchFailure: String?
    @Environment(\.backgroundProminence) private var prominence
    @Environment(\.locale) private var locale

    var body: some View {
        let warning = prominence == .increased ? Color.primary : .orange
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: AppTokens.inlineGap) {
                Text(task.name).font(.system(size: 15, weight: .medium)).lineLimit(1).truncationMode(.middle).help(task.name)
                if task.historyPolicy != nil { Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary).help("已开启历史版本保护").accessibilityLabel("已开启历史版本保护") }
                if task.deletesLocalFiles {
                    Label("跟随删除", systemImage: "exclamationmark.triangle.fill").foregroundStyle(warning)
                        .font(.callout).fixedSize().help("远程不存在的本地文件也会被删除")
                }
            }
            route
            HStack(spacing: AppTokens.inlineGap) {
                Text(task.planLabel).fixedSize().foregroundStyle(.secondary)
                if server == nil || server?.jumpHostID != nil {
                    Text(server == nil ? "请重新选择服务器" : "暂不支持跳板机").foregroundStyle(warning)
                } else if let reason = task.lastFailure, !running {
                    Text(reason).lineLimit(1).help(reason).foregroundStyle(prominence == .increased ? Color.primary : .red)
                } else if let watchFailure {
                    Label("监听异常 · 每分钟补查", systemImage: "exclamationmark.triangle").foregroundStyle(warning).lineLimit(1).help(watchFailure)
                } else if let date = task.lastSuccess {
                    Text("上次成功 \(date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated).locale(locale)))")
                        .foregroundStyle(.secondary).lineLimit(1).help(date.formatted(date: .complete, time: .standard))
                    if let count = task.lastChangeCount { Text("\(count) 项变更").lineLimit(1).foregroundStyle(.secondary) }
                }
            }.font(.callout)
        }
    }

    private var route: some View {
        let name = server?.name ?? "服务器已移除"
        let source = "\(name) · \(task.remotePath)"
        let destination = (task.localPath as NSString).lastPathComponent
        let full = "\(source) → Mac · \(task.localPath)"
        return ViewThatFits(in: .horizontal) {
            Text(full).fixedSize()
            Text("\(source) → Mac · \(destination)").fixedSize()
            HStack(spacing: 4) {
                Text(name).truncationMode(.middle)
                Text("→ Mac ·").fixedSize()
                Text(destination).truncationMode(.middle)
            }
        }
        .font(.callout).foregroundStyle(.secondary).lineLimit(1).help(full)
        .accessibilityElement(children: .ignore).accessibilityLabel(full)
    }
}

private struct FileSyncEditor: View {
    @ObservedObject var store: FileSyncStore
    @ObservedObject var manager: ServerManager
    @State var task: FileSyncTask
    let close: () -> Void
    @State private var error: String?
    @State private var confirmsDeletion = false
    @State private var showsInstaller = false
    @State private var preview: FileSyncPreviewRequest?
    private var server: Server? { manager.servers.first { $0.id == task.serverID } }
    private var canConnect: Bool { server != nil && server?.jumpHostID == nil }

    var body: some View {
        Group {
            if showsInstaller, let server = manager.servers.first(where: { $0.id == task.serverID }) {
                FileSyncInstallerView(server: server, credential: manager.credential(for: server), remoteDirectory: task.remotePath, close: { showsInstaller = false }) {
                    task.realtime?.executable = "/usr/local/bin/inchspace-sync-watch"
                }
            } else { editor }
        }
        .confirmationDialog("启用跟随删除？", isPresented: $confirmsDeletion) {
            Button("先预览变更…", action: showPreview)
            Button("启用并保存", role: .destructive, action: save)
        } message: { Text("\(task.localPath) 中远程不存在的文件会被删除，请确认这里是任务专用的文件夹。") }
        .sheet(item: $preview) { request in
            FileSyncPreviewSheet(store: store, manager: manager, request: request, close: {
                if preview?.id == request.id { preview = nil }
            })
        }
    }

    private var editor: some View {
        AppEditorSheet("同步任务", width: AppTokens.sheetWide, tool: .fileSync) {
            Form {
                Section("同步位置") {
                    TextField("任务名称", text: $task.name)
                    Picker("服务器", selection: $task.serverID) {
                        if server == nil { Text("请选择服务器").tag(task.serverID).disabled(true) }
                        ForEach(manager.servers) { item in
                            Text(item.jumpHostID == nil ? item.name : "\(item.name)（暂不支持跳板机）")
                                .tag(item.id).disabled(item.jumpHostID != nil)
                        }
                    }
                    if !canConnect {
                        Label("请选择可直接连接的服务器，文件同步暂不支持跳板机。", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange).font(.callout)
                    }
                    TextField("远程目录（绝对路径）", text: $task.remotePath)
                    LabeledContent("Mac 保存目录") {
                        Text(task.localPath.isEmpty ? "请选择专用文件夹" : task.localPath).lineLimit(2).truncationMode(.middle)
                        Button("选择…", action: chooseDirectory).buttonStyle(WorkspaceOutlineButtonStyle())
                    }
                }
                Section("同步计划") {
                    Toggle("自动同步", isOn: $task.enabled)
                    Picker("同步模式", selection: $task.mode) {
                        ForEach(FileSyncMode.allCases) { Text($0.title).tag($0) }
                    }
                    if task.mode == .scheduled {
                        Picker("同步间隔", selection: $task.interval) {
                            Text("1 分钟").tag(60.0)
                            Text("5 分钟").tag(300.0)
                            Text("15 分钟").tag(900.0)
                            Text("30 分钟").tag(1800.0)
                            Text("1 小时").tag(3600.0)
                        }
                    } else {
                        TextField("远程监听程序路径", text: Binding(
                            get: { task.realtime?.executable ?? "" },
                            set: { task.realtime?.executable = $0 }
                        ))
                        Text("监听到变更后约 1 秒触发，断线自动重连，每分钟补查。实际完成时间取决于文件大小和网络。")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("下载 Linux AMD64 监听程序…") { FileSyncWatcherDownload.export { error = $0 } }
                        Button("安装到服务器…") { showsInstaller = true }
                            .disabled(!task.remotePath.hasPrefix("/") || !canConnect)
                            .help("请先选择服务器并输入绝对路径")
                        Text("自动安装 systemd 后台服务，支持开机启动。需要 root 或免密 sudo；也可下载后手动安装。")
                            .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    }
                }
                FileSyncHistorySettings(policy: $task.historyPolicy)
                Section("文件规则") {
                    Text("排除规则（每行一个，例如 *.log、.git/）").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $task.excludes).font(.system(.body, design: .monospaced)).frame(height: 65).border(.secondary.opacity(0.3))
                    Toggle("远程删除文件时，也删除本地对应文件", isOn: $task.deletesLocalFiles)
                    Text("同步会覆盖本地同名文件，请选择专用文件夹。服务器需安装 rsync。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.formStyle(.grouped).frame(height: 400)
            if let error { Text(error).foregroundStyle(.red).font(.caption) }
        } footer: {
                Button("预览变更…", action: showPreview).disabled(!canConnect || store.running.contains(task.id))
                    .help("按当前设置进行只读比较，不会保存任务或启动同步")
                Spacer()
                Button("取消", action: close).keyboardShortcut(.cancelAction)
                Button("保存") {
                    if let issue = task.validationError { error = issue; return }
                    if task.deletesLocalFiles { confirmsDeletion = true } else { save() }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!canConnect)
        }
    }

    private func save() {
        guard canConnect else { error = "请选择可直接连接的服务器。"; return }
        if store.save(task) { close() } else { error = store.errorMessage; store.errorMessage = nil }
    }

    private func showPreview() {
        guard let server, canConnect else { error = "请选择可直接连接的服务器。"; return }
        if let issue = task.validationError { error = issue; return }
        error = nil
        // A manual edit has its own scope. Never replace a saved approval with
        // the draft or authorize an actual transfer while previewing it.
        var draft = task
        draft.approvedTarget = nil
        preview = FileSyncPreviewRequest(task: draft, server: server, saved: store.tasks.first { $0.id == task.id })
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.canCreateDirectories = true; panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            task.localBookmark = try SecurityScopedBookmarkService.makeWritableBookmark(for: url)
            task.localPath = url.path
        } catch { self.error = error.localizedDescription }
    }
}
