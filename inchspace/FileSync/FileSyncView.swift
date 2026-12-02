import AppKit
import SwiftUI

struct FileSyncView: View {
    @ObservedObject var store: FileSyncStore
    @ObservedObject var manager: ServerManager
    @State private var editing: FileSyncTask?
    @State private var deleting: FileSyncTask?
    @Environment(\.openDestination) private var openDestination

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                AppFeatureTitle("文件同步", subtitle: "服务器 → 这台 Mac")
                Spacer(minLength: 8)
                Menu {
                    Button("下载 Linux AMD64 监听程序…", systemImage: "arrow.down.circle") {
                        FileSyncWatcherDownload.export { store.errorMessage = $0 }
                    }
                    Button("管理服务器…", systemImage: "server.rack") { openDestination(.servers) }
                } label: { Label("工具", systemImage: "wrench.and.screwdriver") }
                .buttonStyle(.glass)
                if !manager.servers.isEmpty {
                    Button("新建任务", systemImage: "plus", action: newTask)
                        .buttonStyle(.glassProminent)
                }
            }
            .appFeatureHeaderBackground()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text("同步任务").font(.title3.weight(.semibold))
                        Text("\(store.tasks.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Spacer()
                        if !store.running.isEmpty {
                            Label("\(store.running.count) 项进行中", systemImage: "arrow.triangle.2.circlepath")
                                .font(.caption).foregroundStyle(Color.accentColor)
                        }
                    }
                    if store.tasks.isEmpty {
                        VStack(alignment: .leading, spacing: 14) {
                            AppIconTile(symbol: "arrow.down.to.line.compact", size: 46)
                            Text(manager.servers.isEmpty ? "选择文件的来源" : "创建第一个同步任务").font(.headline)
                            Text(manager.servers.isEmpty ? "添加服务器后，即可将远程目录同步到 Mac。" : "选择服务器目录和本地保存位置，再设置同步频率。")
                                .foregroundStyle(.secondary)
                            Button(manager.servers.isEmpty ? "管理服务器" : "新建任务", systemImage: manager.servers.isEmpty ? "server.rack" : "plus") {
                                if manager.servers.isEmpty { openDestination(.servers) }
                                else { newTask() }
                            }
                            .buttonStyle(.glass)
                        }
                        .padding(22)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .appSurface()
                    } else {
                        ForEach(store.tasks) { task in taskRow(task) }
                    }
                    Label("关闭窗口后继续同步。退出应用或 Mac 休眠时暂停，恢复后补同步。", systemImage: "clock.arrow.circlepath")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                }
                .padding(AppLayout.pagePadding)
                .frame(maxWidth: AppLayout.contentMaxWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
        .sheet(isPresented: $store.showsEditor, onDismiss: { editing = nil }) {
            FileSyncEditor(store: store, manager: manager,
                task: editing ?? FileSyncTask(serverID: store.requestedServerID ?? manager.servers.first?.id ?? UUID()))
        }
        .alert("文件同步", isPresented: Binding(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
            Button("好") { store.errorMessage = nil }
        } message: { Text(store.errorMessage ?? "") }
        .confirmationDialog("删除同步任务？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("删除任务", role: .destructive) { if let deleting { store.delete(deleting) }; deleting = nil }
        } message: { Text("只删除任务配置，已经同步的本地文件会保留。") }
        .sheet(item: $store.pendingTrust, onDismiss: { store.dismissTrust() }) { trust in
            VStack(alignment: .leading, spacing: 16) {
                Text(trust.changed ? "服务器身份已改变" : "确认服务器身份").font(.title2.bold())
                Text("\(trust.host) · \(trust.algorithm)")
                Text(trust.fingerprint).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                Text(trust.changed ? "指纹与之前记录不同，请核实服务器是否更换密钥。确认后将更新已保存的记录。" : "请核对服务器指纹，确认后开始同步。")
                HStack {
                    Spacer()
                    Button("取消") { store.dismissTrust() }
                    Button("信任并同步") { store.acceptTrust() }.buttonStyle(.borderedProminent)
                }
            }.padding(24).frame(width: 520)
        }
    }

    private func newTask() {
        editing = nil
        store.requestedServerID = nil
        store.showsEditor = true
    }

    private func taskRow(_ task: FileSyncTask) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if store.running.contains(task.id) { ProgressView().controlSize(.small) }
                Text(task.name).font(.headline).lineLimit(1)
                Text(task.enabled ? "自动同步" : "已暂停").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("立即同步", systemImage: "arrow.triangle.2.circlepath") { store.run(task.id) }
                    .buttonStyle(.glass).controlSize(.small).disabled(store.running.contains(task.id))
                if store.running.contains(task.id) { Button("取消") { store.cancel(task.id) } }
                Menu {
                    Button(task.enabled ? "暂停自动同步" : "启用自动同步") { store.toggle(task) }
                    Button("编辑") { editing = task; store.showsEditor = true }.disabled(store.running.contains(task.id))
                    Button("在 Finder 中打开") { NSWorkspace.shared.open(URL(fileURLWithPath: task.localPath)) }
                    Divider()
                    Button("删除任务", role: .destructive) { deleting = task }
                } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
            }
            VStack(alignment: .leading, spacing: 7) {
                Label("\(manager.servers.first(where: { $0.id == task.serverID })?.name ?? "服务器已删除") · \(task.remotePath)", systemImage: "server.rack")
                Label(task.localPath, systemImage: "folder")
            }
            .font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            Divider()
            HStack {
                Text(task.mode == .realtime ? "实时同步 · 每分钟补查" : "定时同步 · 每 \(Int(task.interval / 60)) 分钟")
                if let date = task.lastSuccess { Text("最近成功：\(date.formatted())") }
                if task.deletesLocalFiles { Text("跟随远程删除").foregroundStyle(.orange) }
            }.font(.caption).foregroundStyle(.secondary)
            if task.mode == .realtime {
                Text(task.enabled ? (store.watchStatus[task.id] ?? "等待建立监听") : "实时监听已暂停")
                    .font(.caption).foregroundStyle(.secondary)
                Button("切换为定时同步") {
                    var updated = task
                    updated.mode = .scheduled
                    _ = store.save(updated)
                }.buttonStyle(.link).font(.caption)
            }
            DisclosureGroup("同步日志") {
                ScrollView { Text(task.log).font(.system(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 180)
            }
        }
        .padding(18)
        .appSurface()
    }
}

private struct FileSyncEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: FileSyncStore
    @ObservedObject var manager: ServerManager
    @State var task: FileSyncTask
    @State private var error: String?
    @State private var confirmsDeletion = false
    @State private var showsInstaller = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            AppFeatureTitle("同步任务")
            Form {
                Section("同步位置") {
                    TextField("任务名称", text: $task.name)
                    Picker("服务器", selection: $task.serverID) {
                        ForEach(manager.servers) { Text($0.name).tag($0.id) }
                    }
                    TextField("远程目录（绝对路径）", text: $task.remotePath)
                    LabeledContent("Mac 保存目录") {
                        Text(task.localPath.isEmpty ? "请选择专用文件夹" : task.localPath).lineLimit(2).truncationMode(.middle)
                        Button("选择…", action: chooseDirectory)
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
            }.formStyle(.grouped).scrollContentBackground(.hidden)
            if let error { Text(error).foregroundStyle(.red).font(.caption) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存") {
                    if let issue = task.validationError { error = issue; return }
                    if task.deletesLocalFiles { confirmsDeletion = true } else { save() }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 580, height: 510)
        .background(AppPageBackground())
        .sheet(isPresented: $showsInstaller) {
            if let server = manager.servers.first(where: { $0.id == task.serverID }) {
                FileSyncInstallerView(server: server, credential: manager.credential(for: server), remoteDirectory: task.remotePath) {
                    task.realtime?.executable = "/usr/local/bin/inchspace-sync-watch"
                }
            }
        }
        .confirmationDialog("启用跟随删除？", isPresented: $confirmsDeletion) {
            Button("启用并保存", role: .destructive, action: save)
        } message: { Text("本地保存目录中远程不存在的文件会被删除。请确认这里是该任务专用的文件夹。") }
    }

    private func save() {
        if store.save(task) { dismiss() } else { error = store.errorMessage; store.errorMessage = nil }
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
