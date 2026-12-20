import AppKit
import SwiftUI

struct FileSyncView: WorkspacePage {
    @ObservedObject var store: FileSyncStore
    @ObservedObject var manager: ServerManager
    @ObservedObject private var petRoute = PetFileRoute.shared
    @FocusState private var listFocused: Bool
    @State private var editing: FileSyncTask?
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
    private var presentsSheet: Binding<Bool> {
        Binding(get: { store.showsEditor || store.pendingTrust != nil }, set: { value in
            guard !value else { return }
            if store.showsEditor { store.showsEditor = false; editing = nil } else { store.dismissTrust() }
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
                    else if !manager.servers.isEmpty { Button("新建任务…", action: newTask) }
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
                        AppEmptyState("尚无同步任务", symbol: "arrow.triangle.2.circlepath", description: manager.servers.isEmpty ? "先添加服务器，再选择需要同步的目录。" : "选择服务器目录、本地保存位置和同步频率。", actionTitle: manager.servers.isEmpty ? "管理服务器" : "新建任务", action: { if manager.servers.isEmpty { openDestination(.servers) } else { newTask() } })
                    }
                }
                .appSurface(cornerRadius: AppTokens.radiusPanel)
                if selection.isEmpty {
                    Label("关闭窗口后继续同步。退出应用或 Mac 休眠时暂停，恢复后补同步。", systemImage: "clock.arrow.circlepath")
                        .font(.caption).foregroundStyle(.secondary).padding(AppTokens.rowGap)
                } else {
                    AppBatchBar(count: selection.count, clear: { selection.removeAll() }) {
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
            guard let server = manager.servers.first else { store.errorMessage = "请先添加服务器，再创建同步任务。"; return }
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
        .appInspector(isPresented: $inspectorVisible, storageKey: "sync.inspectorWidth", selectionKey: selection) {
            if let task = selected {
                Form {
                    Section(task.name) {
                        LabeledContent("状态") {
                            status(task)
                        }
                        LabeledContent("最近成功") {
                            if let date = task.lastSuccess { AppTableDate(date: date) }
                            else { Text("尚未同步") }
                        }
                    }
                    Section("同步位置") {
                        LabeledContent("服务器", value: manager.servers.first { $0.id == task.serverID }?.name ?? "服务器已移除")
                        LabeledContent("远程目录", value: task.remotePath)
                        LabeledContent("本地目录", value: task.localPath)
                        if task.deletesLocalFiles { AppStatusBadge("跟随远程删除", severity: .warning) }
                    }
                    if task.mode == .realtime {
                        Section("实时监听") {
                            Text(task.enabled ? (store.watchStatus[task.id] ?? "等待建立监听") : "实时监听已暂停")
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
        .appWindowToolbar(.fileSync, subtitle: "\(store.tasks.count) 项任务 · \(store.running.count) 项运行中") {
            Button("检查器", systemImage: "sidebar.right") { inspectorVisible.toggle() }
            Menu("更多操作", systemImage: "ellipsis") {
                Button("全部立即同步（\(store.tasks.count)）…") { confirm(.sync, store.tasks) }.disabled(store.tasks.isEmpty || batch.running)
                Button("全部暂停（\(store.tasks.filter(\.enabled).count)）…") { confirm(.pause, store.tasks.filter(\.enabled)) }.disabled(!store.tasks.contains(where: \.enabled) || batch.running)
                Divider()
                Button("下载监听程序…", action: downloadWatcher)
                Button("管理服务器…") { openDestination(.servers) }
            }
            if !manager.servers.isEmpty { Button("新建任务", systemImage: "plus", action: newTask).appPrimaryToolbarAction() }
        }
        .appCommands {
            if !manager.servers.isEmpty { AppCommand("新建同步任务", key: "n", action: newTask) }
            AppCommand("显示或隐藏检查器", key: "i", modifiers: [.command, .option], action: { inspectorVisible.toggle() })
            if let task = selected { AppCommand("复制同步任务…", key: "d") { duplicate(task) } }
            if !selectedTasks.isEmpty && !batch.running {
                AppCommand("立即同步 \(selection.count) 个任务") { run(.sync, selectedTasks) }
                AppCommand("暂停所选任务") { run(.pause, selectedTasks) }
                AppCommand("启用所选任务") { run(.enable, selectedTasks) }
                AppCommand("删除 \(selection.count) 个同步任务…") { confirm(.delete, selectedTasks) }
            }
            AppCommand("下载监听程序", action: downloadWatcher)
            AppCommand("管理服务器", action: { openDestination(.servers) })
        }
        .sheet(isPresented: presentsSheet, onDismiss: { editing = nil }) {
            if store.showsEditor {
                FileSyncEditor(store: store, manager: manager, task: editing ?? FileSyncTask(serverID: store.requestedServerID ?? manager.servers.first?.id ?? UUID(), remotePath: store.requestedRemotePath), close: { store.showsEditor = false; editing = nil })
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
            case .delete: "将永久移除任务配置，已经同步的本地文件会保留。"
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
        if store.running.contains(task.id) { return AppStatusBadge("同步中", severity: .inProgress) }
        if task.lastFailure != nil { return AppStatusBadge("同步失败", severity: .error) }
        return task.enabled ? AppStatusBadge("已启用", severity: .success) : AppStatusBadge("已暂停", severity: .pending, symbol: "pause.circle.fill")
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
        return HStack(spacing: AppTokens.rowGap) {
            OverviewSyncIcon()
            VStack(alignment: .leading, spacing: 4) {
                Text(task.name).font(.system(size: 15, weight: .medium)).lineLimit(1).truncationMode(.middle).help(task.name)
                Text("服务器 → Mac · \(task.mode.title) · \(task.lastSuccess.map { "最近成功 " + $0.formatted(date: .abbreviated, time: .shortened) } ?? "尚未同步")")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
            status(task).fixedSize()
            Button(action) {
                if running { store.cancel(task.id) } else { store.run(task.id) }
            }
            .buttonStyle(WorkspaceOutlineButtonStyle()).fixedSize()
            .accessibilityLabel("\(action) · \(task.name)")
            Menu("任务操作", systemImage: "ellipsis") { taskActions(task) }
                .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize().help("\(task.name)的操作")
        }.frame(minHeight: 52)
            .alignmentGuide(.listRowSeparatorLeading) { _ in 54 + AppTokens.rowGap }
    }

    @ViewBuilder private func taskActions(_ task: FileSyncTask) -> some View {
        Button("查看详情") { selection = [task.id]; inspectorVisible = true }
        Button("复制任务…", systemImage: "plus.square.on.square") { duplicate(task) }
        Button("编辑任务") { editing = task; store.showsEditor = true }.disabled(store.running.contains(task.id)).help("同步完成后可编辑任务")
        Button(task.enabled ? "暂停自动同步" : "启用自动同步") { store.toggle(task) }
        Button("打开本地目录") { NSWorkspace.shared.open(URL(fileURLWithPath: task.localPath)) }
        Divider()
        Button("删除任务…", role: .destructive) { confirm(.delete, [task]) }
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

    var body: some View {
        Group {
            if showsInstaller, let server = manager.servers.first(where: { $0.id == task.serverID }) {
                FileSyncInstallerView(server: server, credential: manager.credential(for: server), remoteDirectory: task.remotePath, close: { showsInstaller = false }) {
                    task.realtime?.executable = "/usr/local/bin/inchspace-sync-watch"
                }
            } else { editor }
        }
        .confirmationDialog("启用跟随删除？", isPresented: $confirmsDeletion) {
            Button("启用并保存", role: .destructive, action: save)
        } message: { Text("\(task.localPath) 中远程不存在的文件会被删除，请确认这里是任务专用的文件夹。") }
    }

    private var editor: some View {
        AppEditorSheet("同步任务", width: AppTokens.sheetWide, tool: .fileSync) {
            Form {
                Section("同步位置") {
                    TextField("任务名称", text: $task.name)
                    Picker("服务器", selection: $task.serverID) {
                        ForEach(manager.servers) { Text($0.name).tag($0.id) }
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
                            .disabled(!task.remotePath.hasPrefix("/") || !manager.servers.contains(where: { $0.id == task.serverID }))
                            .help("请先选择服务器并输入绝对路径")
                        Text("自动安装 systemd 后台服务，支持开机启动。需要 root 或免密 sudo；也可下载后手动安装。")
                            .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    }
                }
                Section("文件规则") {
                    Text("排除规则（每行一个，例如 *.log、.git/）").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $task.excludes).font(.system(.body, design: .monospaced)).frame(height: 65).border(.secondary.opacity(0.3))
                    Toggle("远程删除文件时，也删除本地对应文件", isOn: $task.deletesLocalFiles)
                    Text("同步会覆盖本地同名文件，请选择专用文件夹。服务器需安装 rsync；暂不支持跳板机。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.formStyle(.grouped).frame(height: 400)
            if let error { Text(error).foregroundStyle(.red).font(.caption) }
        } footer: {
                Button("取消", action: close).keyboardShortcut(.cancelAction)
                Button("保存") {
                    if let issue = task.validationError { error = issue; return }
                    if task.deletesLocalFiles { confirmsDeletion = true } else { save() }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
    }

    private func save() {
        if store.save(task) { close() } else { error = store.errorMessage; store.errorMessage = nil }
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
