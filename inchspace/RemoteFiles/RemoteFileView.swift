import AppKit
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

private extension UTType {
    static let localPaneFiles = UTType(exportedAs: "vip.lylab.inchspace.local-files", conformingTo: .json)
    static let remotePaneFiles = UTType(exportedAs: "vip.lylab.inchspace.remote-files", conformingTo: .json)
}

struct RemoteFileView: WorkspacePage {
    @ObservedObject var model: RemoteFileViewModel
    @ObservedObject var workspace: RemoteFileWorkspace
    @ObservedObject var serverManager: ServerManager
    let openSSH: (RemoteFileViewModel) -> Void
    @State private var localPathInput = ""
    @State private var remotePathInput = ""
    @State private var editsLocalPath = false
    @State private var editsRemotePath = false
    @State private var localDropTargeted = false
    @State private var remoteDropTargeted = false
    @State private var copiedPaths: UUID?
    @State private var previewURL: URL?
    @State private var fileToOpen: FileItem?
    @ObservedObject private var deletion: AppBatchOperation<String>

    init(model: RemoteFileViewModel, workspace: RemoteFileWorkspace, serverManager: ServerManager, openSSH: @escaping (RemoteFileViewModel) -> Void) {
        self.model = model
        self.workspace = workspace
        self.serverManager = serverManager
        self.openSSH = openSSH
        self.deletion = model.deletion
    }

    @FocusState private var tableFocus: Bool?
    @Environment(\.openDestination) private var openDestination
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var pageContent: some View {
        fileDialogs
        .onChange(of: model.showsHiddenFiles) { _, _ in model.refreshLocal(); Task { await model.refreshRemote() } }
        .appCommands {
            AppCommand("新建 SFTP 标签页", key: "t", action: workspace.newTab)
            AppCommand("关闭当前 SFTP 标签页", key: "w", modifiers: [.command, .shift]) { workspace.requestClose(model) }
            AppCommand("上一个 SFTP 标签页", key: "[", modifiers: [.command, .shift]) { workspace.selectRelative(-1) }
            AppCommand("下一个 SFTP 标签页", key: "]", modifiers: [.command, .shift]) { workspace.selectRelative(1) }
            if !model.recentTrash.isEmpty && !deletion.running { AppCommand("撤销移到废纸篓（\(model.recentTrash.count) 项）", action: undoTrash) }
            AppCommand("在终端中打开本地目录", action: openLocalTerminal)
            if canCreateSync { AppCommand("为当前目录创建同步任务…", action: createSync) }
            if !activeItems.isEmpty { AppCommand("复制所选路径列表") { copy(activeItems.map(\.path).joined(separator: "\n")) } }
            AppCommand("编辑路径…", key: "l") { editPath(local: tableFocus ?? model.showsLocalPane) }
            AppCommand("刷新目录", key: "r") { model.refreshLocal(); Task { await model.refreshRemote() } }
            if localActive || model.connectionState != .connected || canUpload {
                AppCommand("新建文件夹…", key: "n") { model.promptForNewDirectory(isLocal: localActive || model.connectionState != .connected) }
            }
            AppCommand("显示或隐藏传输队列", key: "i", modifiers: [.command, .option]) { model.showsTransfers.toggle() }
            AppCommand("显示或隐藏隐藏文件") { model.showsHiddenFiles.toggle() }
            AppCommand("管理服务器…") { openDestination(.servers) }
            if model.connectionState == .connected {
                if let selectedServer, model.sshDirectory != nil {
                    AppCommand("打开 SSH 终端 · \(selectedServer.name)") { openSSH(model) }
                }
                AppCommand("断开连接") { model.requestConnection(to: nil, credential: nil) }
                if canUseSavedServer { AppCommand("上传公钥…", action: choosePublicKey) }
            }
            for server in serverManager.servers {
                AppCommand("连接 · \(server.name)") { connect(server) }
            }
        }
        .onChange(of: model.connectionGeneration) { _, _ in fileToOpen = nil }
        .onChange(of: model.remotePath) { _, _ in fileToOpen = nil }
        .onChange(of: model.requestsRemotePane, initial: true) { _, requested in
            guard requested else { return }
            model.requestsRemotePane = false
            model.showsLocalPane = false
            tableFocus = false
        }
        .onChange(of: model.requestedRemoteFile, initial: true) { _, file in
            guard file != nil else { return }
            model.showsLocalPane = false
            tableFocus = false
        }
        .onChange(of: tableFocus) { _, local in if let local { model.showsLocalPane = local } }
        .onChange(of: deletion.running) { wasRunning, running in
            if wasRunning && !running { tableFocus = deletion.title != "删除远程项目" }
        }
    }

    private var fileDialogs: some View {
        presentedFiles
        .confirmationDialog("当前连接还有未完成的任务", isPresented: Binding(
            get: { model.pendingConnectionChange != nil },
            set: { if !$0 { model.pendingConnectionChange = nil } }
        ), titleVisibility: .visible, presenting: model.pendingConnectionChange) { request in
            Button(request.server == nil ? "断开连接" : "切换服务器") {
                model.confirmConnectionChange(request)
            }
            Button("保持连接", role: .cancel) { model.pendingConnectionChange = nil }
        } message: { request in
            let action = request.server.map { "切换到“\($0.name)”" } ?? "断开连接"
            let edits = request.edits.count
            Text((edits > 0 ? "有 \(edits) 份编辑尚未回传，本地副本会保留。\n" : "") + "\(action)后，可续传的文件将在重连原服务器后自动继续。其他任务会停止，正在替换的文件会继续收尾。")
        }
        .confirmationDialog("永久删除 \(model.pendingRemoteDeletion.count) 个远程项目？", isPresented: Binding(get: { !model.pendingRemoteDeletion.isEmpty }, set: { if !$0 { model.pendingRemoteDeletion = [] } }), titleVisibility: .visible, presenting: model.pendingRemoteDeletion) { targets in
            Button("永久删除", role: .destructive) { delete(targets, local: false) }
            Button("取消", role: .cancel) { model.pendingRemoteDeletion = [] }
        } message: { targets in Text(AppBatchConfirmation.message(names: targets.map(\.name), consequence: "这些项目将从服务器永久删除。")) }
        .confirmationDialog("将 \(model.pendingLocalDeletion.count) 个项目移到废纸篓？", isPresented: Binding(get: { !model.pendingLocalDeletion.isEmpty }, set: { if !$0 { model.pendingLocalDeletion = [] } }), titleVisibility: .visible, presenting: model.pendingLocalDeletion) { targets in
            Button("移到废纸篓", role: .destructive) { delete(targets, local: true) }
            Button("取消", role: .cancel) { model.pendingLocalDeletion = [] }
        } message: { targets in Text(AppBatchConfirmation.message(names: targets.map(\.name), consequence: "可从废纸篓恢复。")) }
    }

    private var presentedFiles: some View {
        fileWorkspace
        .alert(item: $model.presentedError) { error in Alert(title: Text(error.title), message: Text(error.message), dismissButton: .default(Text("好"))) }
        .confirmationDialog(fileToOpen.map { "下载并打开“\($0.name)”？" } ?? "打开远程文件", isPresented: Binding(get: { fileToOpen != nil }, set: { if !$0 { fileToOpen = nil } }), titleVisibility: .visible, presenting: fileToOpen) { item in
            Button("下载并打开") { model.download([item], opensFile: true) }
        } message: { _ in Text("文件将保存到 \(model.localPath)，下载完成后使用默认应用打开。") }
        .sheet(item: $model.pendingTrust) { request in trustSheet(request).interactiveDismissDisabled() }
        .sheet(item: $model.pendingConflict, onDismiss: model.conflictSheetDismissed) { conflict in TransferConflictSheet(model: model, conflict: conflict).id(conflict.id) }
        .sheet(item: $model.fileNamePrompt) { prompt in fileNameSheet(prompt) }
    }

    private var fileWorkspace: some View {
        filePanes
        .quickLookPreview($previewURL, in: model.selectedLocalItems.map { URL(fileURLWithPath: $0.path) })
        .appSelection(localActive ? $model.selectedLocalIDs : $model.selectedRemoteIDs,
                      visible: (localActive ? model.localItems : model.remoteItems).map(\.id), ready: localActive || !model.isRemoteLoading)
        .appWindowToolbar(.remoteFiles, subtitle: statusDescription) { toolbarActions }
        .overlay(alignment: .top) {
            if let copiedPaths {
                AppBanner("已复制所选路径列表", severity: .success).id(copiedPaths).padding(8)
            }
        }
        .animation(reduceMotion ? nil : AppMotion.feedback, value: copiedPaths)
        .onDisappear { copiedPaths = nil }
        .animation(reduceMotion ? nil : AppMotion.transition, value: model.showsTransfers)
    }

    private var filePanes: some View {
        VStack(spacing: 0) {
            RemoteFileTabs(workspace: workspace, transfers: model.transfers)
            RemoteFileEditorBar(editor: model.editor, hasStaleServer: hasStaleServer)
            if hasStaleServer, let server = model.selectedServer {
                AppBanner("服务器配置已更改，当前仍连接到 \(server.endpoint)。请重新选择服务器后再上传或修改文件。", severity: .warning,
                          actionTitle: "断开连接") { model.requestConnection(to: nil, credential: nil) }.padding(8)
            }
            GeometryReader { geometry in
                if geometry.size.width >= AppTokens.compactWidth {
                    AppSplit(storageKey: "remoteFiles.split", ideal: geometry.size.width / 2, minLeading: 320, minTrailing: 320) {
                        localPane
                    } trailing: { remotePane }
                } else {
                    VStack(spacing: 8) {
                        Picker("文件位置", selection: $model.showsLocalPane) {
                            Label("本机", systemImage: "laptopcomputer").tag(true)
                            Label("服务器", systemImage: "server.rack").tag(false)
                        }
                        .pickerStyle(.segmented).labelsHidden().fixedSize().padding(.top, 8)
                        if model.connectionState == .connected {
                            let target = model.showsLocalPane ? uploadDestination : "下载到 \(model.localPath)"
                            Text(target).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(target)
                                .padding(.horizontal, 12)
                        }
                        if model.showsLocalPane { localPane } else { remotePane }
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                }
            }
            HStack(spacing: AppTokens.inlineGap) {
                AppBatchFeedback(operation: deletion)
                if deletion.result != nil, deletion.title == "移到废纸篓", !deletion.running, !model.recentTrash.isEmpty {
                    Button("撤销移到废纸篓", systemImage: "arrow.uturn.backward", action: undoTrash).padding(.trailing, AppTokens.inlineGap)
                }
            }
            if model.showsTransfers {
                Divider()
                RemoteTransferPanel(transfers: model.transfers, workspace: workspace, serverManager: serverManager,
                                    requestedID: $model.requestedTransferID, checkingUploads: model.checkingUploads)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    private var localActive: Bool { tableFocus ?? model.showsLocalPane }
    private var activeItems: [FileItem] { localActive ? model.selectedLocalItems : model.selectedRemoteItems }

    private func delete(_ items: [FileItem], local: Bool) {
        let targets = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let generation = model.connectionGeneration
        if local { model.beginTrashBatch() }
        deletion.run(ids: items.map(\.id), title: local ? "移到废纸篓" : "删除远程项目", operation: { [weak model] id in
            guard let model, let item = targets[id] else { return }
            try await model.delete(item, local: local, generation: generation)
        }, completion: { [weak model] succeeded in
            guard let model else { return }
            if local { model.selectedLocalIDs.subtract(succeeded); model.refreshLocal() }
            else if generation == model.connectionGeneration {
                model.selectedRemoteIDs.subtract(succeeded)
                Task { await model.refreshRemote() }
            }
        })
    }

    private func undoTrash() {
        let items = model.recentTrash
        let receipts = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        deletion.run(ids: items.map(\.id), title: "撤销移到废纸篓", operation: { [weak model] id in
            if let receipt = receipts[id] { try model?.restore(receipt) }
        }, completion: { [weak model] _ in model?.refreshLocal() })
    }

    private func openLocalTerminal() {
        NotificationCenter.default.post(name: .inchspaceSelectTerminal, object: URL(fileURLWithPath: model.localPath, isDirectory: true))
    }

    private func createSync() {
        guard canCreateSync, let draft = model.syncDraft else {
            model.presentedError = ServerPresentedError("请输入服务器上的绝对目录路径后重试。", title: "无法确定同步目录")
            return
        }
        NotificationCenter.default.post(name: .inchspaceCreateFileSync, object: draft)
    }

    private var selectedServer: Server? { model.currentServer(in: serverManager) }
    private var hasStaleServer: Bool { model.connectionState == .connected && model.selectedServer != nil && selectedServer == nil }
    private var canUseSavedServer: Bool { model.connectionState == .connected && selectedServer != nil && !model.isRemoteLoading }
    private var canCreateSync: Bool { canUseSavedServer && model.selectedJumpHost == nil }
    private var canUpload: Bool { model.connectionState == .connected && !hasStaleServer && !model.isRemoteLoading }
    private var uploadDestination: String {
        guard let server = model.selectedServer else { return "上传到 \(model.remotePath)" }
        return "上传到 \(server.endpoint) · \(model.remotePath)"
    }

    @ViewBuilder
    private var toolbarActions: some View {
        if selectedServer != nil, model.connectionState == .connected {
            Button("打开 SSH 终端", systemImage: "terminal") { openSSH(model) }
                .disabled(model.sshDirectory == nil)
                .help(model.sshDirectory.map { "在 SSH 终端中打开 \($0.path)" } ?? "请等待远程目录载入完成")
        }
        Button("上传公钥…", systemImage: "key", action: choosePublicKey)
            .disabled(!canUseSavedServer)
            .help(canUseSavedServer ? "选择并上传公钥" : model.isRemoteLoading ? "目录载入完成后可上传" : "先连接服务器以选择公钥")
        Button {
            model.showsTransfers.toggle()
        } label: { Label("传输", systemImage: "arrow.up.arrow.down") }
        .foregroundStyle(model.showsTransfers ? Color.accentColor : .primary)
        .help("显示或隐藏传输队列")
        .accessibilityValue(model.showsTransfers ? "队列已展开" : "队列已收起")
        Menu {
            Button("在终端中打开本地目录", systemImage: "terminal", action: openLocalTerminal)
            Button("为当前目录创建同步任务…", systemImage: "arrow.triangle.2.circlepath", action: createSync).disabled(!canCreateSync)
            AppCopyButton("复制所选路径列表") { activeItems.map(\.path).joined(separator: "\n") }.disabled(activeItems.isEmpty)
            Divider()
            Button("在访达中显示编辑副本", systemImage: "folder", action: RemoteFileEditor.revealCopies)
            Toggle("显示隐藏文件", isOn: $model.showsHiddenFiles)
        } label: { Image(systemName: "ellipsis") }
        .menuStyle(.button)
        .help("文件视图选项")
        .accessibilityLabel("文件视图选项")
        if model.connectionState == .connected {
            serverMenu.appPrimaryToolbarAction().help("切换服务器或断开连接")
        } else {
            serverMenu.labelStyle(.titleAndIcon).help("选择要连接的服务器")
        }
    }

    private var statusDescription: String {
        guard let server = selectedServer ?? model.selectedServer else { return model.connectionState.title }
        let route = model.selectedJumpHost.map { " · 经由 \($0.server.name)" } ?? ""
        return "\(server.name)\(route) · \(model.connectionState.title)"
    }

    private func choosePublicKey() {
        guard let selectedServer, model.connectionState == .connected else { return }
        let destination = model.remotePath
        let generation = model.connectionGeneration
        let panel = NSOpenPanel()
        panel.title = "选择 SSH 公钥文件"
        panel.message = "所选公钥将上传到 \(selectedServer.endpoint) 的 \(destination) 目录。"
        panel.prompt = "上传公钥"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        let sshDirectory = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".ssh")
        if FileManager.default.fileExists(atPath: sshDirectory.path) { panel.directoryURL = sshDirectory }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { await model.uploadPublicKey(at: url, to: destination, generation: generation) }
        }
    }

    private var serverMenu: some View {
        Menu {
            ForEach(serverManager.servers) { server in
                let jump = serverManager.servers.first { $0.id == server.jumpHostID }
                let name = jump.map { "\(server.name) · 经由 \($0.name)" } ?? server.name
                Button(name, systemImage: server.jumpHostID == nil ? "server.rack" : "arrow.triangle.branch") { connect(server) }
                    .help(server.endpoint)
            }
            Divider()
            Button("管理服务器…", systemImage: "server.rack") { openDestination(.servers) }
            Button("断开连接", systemImage: "xmark.circle") { model.requestConnection(to: nil, credential: nil) }
                .disabled(model.connectionState == .disconnected)
        } label: { Label(model.connectionState == .connected ? "切换服务器" : "连接服务器", systemImage: "cable.connector") }
        .menuStyle(.button)
    }

    private func connect(_ server: Server) {
        workspace.open(server, in: serverManager)
    }

    private func editPath(local: Bool) {
        let local = local || model.connectionState != .connected
        model.showsLocalPane = local
        if local { localPathInput = model.localPath; editsLocalPath = true; editsRemotePath = false }
        else { remotePathInput = model.remotePath; editsRemotePath = true; editsLocalPath = false }
    }

    private var localPane: some View {
        filePanel(title: "本机", symbol: "laptopcomputer", path: model.localPath, pathInput: $localPathInput, editsPath: $editsLocalPath, items: model.localItems, selection: $model.selectedLocalIDs, isLocal: true)
    }

    @ViewBuilder private var remotePane: some View {
        if model.connectionState == .connected {
            filePanel(title: selectedServer?.name ?? model.selectedServer?.name ?? "服务器", symbol: "server.rack", path: model.remotePath, pathInput: $remotePathInput, editsPath: $editsRemotePath, items: model.remoteItems, selection: $model.selectedRemoteIDs, isLocal: false)
        } else {
            VStack(spacing: AppTokens.rowGap) {
                OverviewToolIcon(.remoteFiles, size: 56)
                if model.connectionState == .connecting {
                    ProgressView("正在连接服务器…").controlSize(.small)
                } else {
                    Text("连接远程目录").font(AppTokens.pageTitle).accessibilityAddTraits(.isHeader)
                    if serverManager.servers.isEmpty {
                        Text("先添加服务器，即可浏览和传输文件。")
                            .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Button("管理服务器", systemImage: "server.rack") { openDestination(.servers) }
                            .buttonStyle(WorkspacePrimaryButtonStyle())
                    } else {
                        serverMenu.buttonStyle(WorkspacePrimaryButtonStyle())
                    }
                }
            }
            .padding(.horizontal, AppTokens.cardPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.background)
        }
    }

    private func filePanel(title: String, symbol: String, path: String, pathInput: Binding<String>, editsPath: Binding<Bool>, items: [FileItem], selection: Binding<Set<String>>, isLocal: Bool) -> some View {
        let order = isLocal ? $model.localSort : $model.remoteSort
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Label(title, systemImage: symbol).font(.headline).lineLimit(1).truncationMode(.middle)
                    .help(isLocal ? path : model.selectedServer?.endpoint ?? path)
                Spacer()
                Button { isLocal ? model.localUp() : model.remoteUp() } label: { Image(systemName: "arrow.up") }.buttonStyle(.borderless).help("上级目录").accessibilityLabel("上级目录")
                Button {
                    if isLocal { model.refreshLocal() }
                    else { Task { await model.refreshRemote() } }
                } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.borderless).help("刷新目录").accessibilityLabel("刷新目录")
                Button { model.promptForNewDirectory(isLocal: isLocal) } label: { Image(systemName: "folder.badge.plus") }.buttonStyle(.borderless).accessibilityLabel("新建文件夹").disabled(!isLocal && !canUpload).help("新建文件夹")
            }.padding(.horizontal, 16).frame(height: 45)
            pathBar(path: path, input: pathInput, edits: editsPath, isLocal: isLocal)
            GeometryReader { bounds in
                ScrollViewReader { proxy in
                    fileTable(items, selection: selection, order: order, isLocal: isLocal, width: bounds.size.width)
                        .onChange(of: model.requestedRemoteFile, initial: true) { _, id in
                            guard !isLocal, let id else { return }
                            model.requestedRemoteFile = nil
                            guard items.contains(where: { $0.id == id }) else { return }
                            selection.wrappedValue = [id]
                            proxy.scrollTo(id, anchor: .center)
                        }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity)
            .focused($tableFocus, equals: isLocal)
            .onKeyPress(.space) {
                let targets = items.filter { selection.wrappedValue.contains($0.id) }
                guard let item = targets.first else { return .ignored }
                if isLocal { previewURL = URL(fileURLWithPath: item.path) }
                else { model.presentedError = ServerPresentedError("请先下载到本机，再按空格预览。", title: "远程文件不支持快速预览") }
                return .handled
            }
            .onKeyPress(.return) {
                guard selection.wrappedValue.count == 1, let item = items.first(where: { selection.wrappedValue.contains($0.id) }) else { return .ignored }
                open(item, local: isLocal); return .handled
            }
            .onDeleteCommand {
                guard !deletion.running, isLocal || !hasStaleServer else { return }
                let targets = items.filter { selection.wrappedValue.contains($0.id) }
                if isLocal { model.pendingLocalDeletion = targets }
                else { model.pendingRemoteDeletion = targets }
            }
            .contextMenu(forSelectionType: String.self) { ids in
                selectionMenu(items.filter { ids.contains($0.id) }, isLocal: isLocal)
            }
            .onDrop(of: isLocal ? [UTType.remotePaneFiles] : [UTType.fileURL, .localPaneFiles], isTargeted: isLocal ? $localDropTargeted : $remoteDropTargeted) { providers in
                receiveDrop(providers, isLocal: isLocal)
            }
            .overlay { if (isLocal ? localDropTargeted : remoteDropTargeted) { RoundedRectangle(cornerRadius: AppTokens.radiusControl).strokeBorder(Color.accentColor, lineWidth: 2).padding(4).allowsHitTesting(false) } }
            .overlay {
                if items.isEmpty && (isLocal || !model.isRemoteLoading) {
                    VStack(spacing: AppTokens.inlineGap) {
                        Image(systemName: "folder").font(.title).foregroundStyle(.tint).accessibilityHidden(true)
                        Text("此目录为空").font(.callout).foregroundStyle(.secondary)
                    }.allowsHitTesting(false)
                } else if !isLocal, model.isRemoteLoading {
                    ProgressView("正在更新目录").controlSize(.small).padding(8).background(AppTokens.surfaceCard, in: Capsule())
                }
            }
            HStack {
                Text("\(items.count) 个项目 · 已选 \(selection.wrappedValue.count)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                if isLocal {
                    Button("上传", systemImage: "arrow.up") { model.upload() }
                        .disabled(model.selectedLocalIDs.isEmpty || !canUpload)
                        .help(model.connectionState == .connected ? uploadDestination : "请先连接服务器")
                } else {
                    Button("下载", systemImage: "arrow.down") { model.download() }
                        .disabled(model.selectedRemoteIDs.isEmpty || model.connectionState != .connected)
                        .help("下载到 \(model.localPath)")
                }
            }.buttonStyle(.borderless).padding(.horizontal, 12).frame(height: 36).background(.quaternary.opacity(0.3))
        }
        .background(.background)
    }

    private func fileTable(_ items: [FileItem], selection: Binding<Set<String>>, order: Binding<[KeyPathComparator<FileItem>]>, isLocal: Bool, width: CGFloat) -> some View {
        // Both services already sort folders first. Only sort again for an explicit column selection.
        Table(order.wrappedValue.isEmpty ? items : items.sorted(using: order.wrappedValue), selection: selection, sortOrder: order) {
            TableColumn("名称", value: \.name) { item in
                interactiveCell(item, isLocal: isLocal) {
                    HStack(spacing: 8) {
                        Image(systemName: item.symbol).foregroundStyle(item.kind == .directory ? Color.accentColor : .secondary)
                        VStack(alignment: .leading, spacing: 0) { Text(item.name).lineLimit(1).truncationMode(.middle).help(item.path); if let target = item.linkTarget { Text("→ \(target)").font(.caption2).foregroundStyle(.secondary).lineLimit(1) } }
                    }
                    .pointerStyle(.grabIdle)
                    .onDrag {
                        dragProvider(item, selection: selection.wrappedValue, isLocal: isLocal)
                    }
                }
            }.width(min: 100, ideal: 180)
            TableColumn("大小", value: \.size) { item in
                interactiveCell(item, isLocal: isLocal) {
                    Text(item.kind == .directory ? "—" : ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file)).foregroundStyle(.secondary)
                }
            }.width(min: 48, ideal: 64)
            if width >= 360 {
                TableColumn("修改时间", value: \.sortableDate) { item in
                    interactiveCell(item, isLocal: isLocal) {
                        AppTableDate(date: item.modifiedAt).foregroundStyle(.secondary)
                    }
                }.width(min: 116, ideal: 132)
            }
            if !isLocal, width >= 580 {
                TableColumn("权限", value: \.sortablePermissions) { item in
                    interactiveCell(item, isLocal: false) {
                        Text(item.permissions ?? "—").font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                    }
                }.width(92)
            }
        }
        .appTable()
    }

    private func dragProvider(_ item: FileItem, selection: Set<String>, isLocal: Bool) -> NSItemProvider {
        let provider = NSItemProvider()
        let type: UTType = isLocal ? .localPaneFiles : .remotePaneFiles
        let drag = FilePaneDrag(item: item, selection: selection, generation: model.connectionGeneration)
        provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .ownProcess) { completion in
            do { completion(try JSONEncoder().encode(drag), nil) }
            catch { completion(nil, error) }
            return nil
        }
        return provider
    }

    private func receiveDrop(_ providers: [NSItemProvider], isLocal: Bool) -> Bool {
        guard model.connectionState == .connected, isLocal || canUpload else { return false }
        let sourceType: UTType = isLocal ? .remotePaneFiles : .localPaneFiles
        let accepted = providers.filter {
            (!isLocal && $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)) || $0.hasItemConformingToTypeIdentifier(sourceType.identifier)
        }
        guard !accepted.isEmpty else { return false }
        let generation = model.connectionGeneration
        let destination = isLocal ? model.localPath : model.remotePath
        let sourceItems = isLocal ? model.remoteItems : model.localItems
        Task { @MainActor in
            var urls: [URL] = []
            var paths: Set<String> = []
            for provider in accepted {
                do {
                    let type: UTType = provider.hasItemConformingToTypeIdentifier(sourceType.identifier) ? sourceType : .fileURL
                    let data: Data = try await withCheckedThrowingContinuation { continuation in
                        _ = provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, error in
                            if let data { continuation.resume(returning: data) }
                            else { continuation.resume(throwing: error ?? CocoaError(.fileReadCorruptFile)) }
                        }
                    }
                    if type == .fileURL {
                        guard let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
                        urls.append(url)
                    } else {
                        let drag = try JSONDecoder().decode(FilePaneDrag.self, from: data)
                        paths.formUnion(drag.selectedPaths(for: generation))
                    }
                } catch {
                    if generation == model.connectionGeneration { model.presentedError = ServerPresentedError(error) }
                }
            }
            guard generation == model.connectionGeneration, model.connectionState == .connected else { return }
            if isLocal { model.download(sourceItems.filter { paths.contains($0.path) }, to: destination) }
            else if !hasStaleServer {
                urls.append(contentsOf: sourceItems.filter { paths.contains($0.path) }.map { URL(fileURLWithPath: $0.path) })
                var seen = Set<String>()
                model.uploadURLs(urls.filter { seen.insert($0.path).inserted }, to: destination, generation: generation)
            }
        }
        return true
    }

    private func pathBar(path: String, input: Binding<String>, edits: Binding<Bool>, isLocal: Bool) -> some View {
        HStack(spacing: 8) {
            if edits.wrappedValue {
                DirectoryPathEditor(path: input.wrappedValue, submit: { value in
                    edits.wrappedValue = false
                    if isLocal { model.navigateLocal(to: value) } else { Task { await model.navigateRemote(to: value) } }
                }, cancel: { edits.wrappedValue = false })
            } else {
                DirectoryBreadcrumbs(path: path, isLocal: isLocal) { value in
                    if isLocal { model.navigateLocal(to: value) } else { Task { await model.navigateRemote(to: value) } }
                }
                Button("编辑路径", systemImage: "pencil") { editPath(local: isLocal) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("编辑路径（⌘L）")
            }
        }.padding(.horizontal, 12).frame(height: 32).overlay(alignment: .bottom) { Divider() }

    }

    @ViewBuilder private func selectionMenu(_ items: [FileItem], isLocal: Bool) -> some View {
        if !items.isEmpty { AppCopyButton("复制所选路径列表") { items.map(\.path).joined(separator: "\n") } }
        if isLocal { Button("在终端中打开本地目录", systemImage: "terminal", action: openLocalTerminal) }
        else { Button("为当前目录创建同步任务…", systemImage: "arrow.triangle.2.circlepath", action: createSync).disabled(!canCreateSync) }
        if items.isEmpty {
            Button("全选此目录") {
                if isLocal { model.selectedLocalIDs = Set(model.localItems.map(\.id)) }
                else { model.selectedRemoteIDs = Set(model.remoteItems.map(\.id)) }
            }
            Button("新建文件夹…") { model.promptForNewDirectory(isLocal: isLocal) }.disabled(!isLocal && !canUpload)
            Button("刷新目录") { if isLocal { model.refreshLocal() } else { Task { await model.refreshRemote() } } }
        }
        if isLocal {
            if let item = items.first, items.count == 1 {
                Button("打开") { performContextMenuAction { model.openLocal(item) } }
                Button("在 Finder 中显示") { performContextMenuAction { LocalFileService().reveal(item) } }
            }
            Button("上传到服务器") { performContextMenuAction { model.upload(items) } }.disabled(items.isEmpty || !canUpload)
            if let item = items.first, items.count == 1 {
                Button("重命名") { performContextMenuAction { model.promptForRename(item, isLocal: true) } }
            }
            Divider(); Button("移到废纸篓", role: .destructive) { performContextMenuAction { model.pendingLocalDeletion = items } }.disabled(items.isEmpty || deletion.running)
        } else {
            if let item = items.first, items.count == 1 {
                if RemoteFileEditor.canEdit(item) {
                    Button("用文本编辑器编辑…") { performContextMenuAction { model.edit(item, in: serverManager) } }
                        .disabled(hasStaleServer).help("编辑本地副本，保存后回到此标签确认回传")
                }
                if item.kind == .file {
                    Button("下载并打开…") { performContextMenuAction { fileToOpen = item } }
                } else {
                    Button("打开") { performContextMenuAction { model.openRemote(item) } }
                }
            }
            Button("下载") { performContextMenuAction { model.download(items) } }.disabled(items.isEmpty || model.connectionState != .connected)
            if let item = items.first, items.count == 1 {
                Button("重命名") { performContextMenuAction { model.promptForRename(item, isLocal: false) } }.disabled(hasStaleServer)
            }
            Divider(); Button("删除", role: .destructive) { performContextMenuAction { model.pendingRemoteDeletion = items } }.disabled(items.isEmpty || deletion.running || model.connectionState != .connected || hasStaleServer)
        }
    }

    private func trustSheet(_ request: PendingHostTrust) -> some View {
        AppTrustSheet(request: request, confirmTitle: request.changed ? "更新信任并连接" : "信任并连接", cancel: { model.disconnect() }) {
            guard let selectedServer else {
                model.disconnect()
                model.presentedError = ServerPresentedError("服务器配置已更改或移除，请重新选择服务器。")
                return
            }
            model.trustAndConnect(request, server: selectedServer, credential: serverManager.credential(for: selectedServer))
        }
    }

    private func fileNameSheet(_ initial: FileNamePrompt) -> some View {
        FileNameSheet(prompt: initial) { model.applyFileNamePrompt($0) }
    }

    private func open(_ item: FileItem, local: Bool) {
        if local { model.openLocal(item) }
        else if RemoteFileEditor.canEdit(item), !hasStaleServer { model.edit(item, in: serverManager) }
        else if item.kind == .file { fileToOpen = item }
        else { model.openRemote(item) }
    }
    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(value, forType: .string) {
            copiedPaths = UUID()
        } else {
            copiedPaths = nil
            model.presentedError = ServerPresentedError("无法复制所选路径，请重试。")
        }
    }

    private func interactiveCell<Content: View>(_ item: FileItem, isLocal: Bool, @ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                open(item, local: isLocal)
            })
    }

    /// AppKit keeps a contextual menu in its own event-tracking loop. Defer
    /// presentation and model mutations until that loop has closed; otherwise
    /// SwiftUI can discard a sheet/dialog request made by the menu action.
    private func performContextMenuAction(_ action: @escaping () -> Void) {
        DispatchQueue.main.async(execute: action)
    }

}

private struct TransferConflictSheet: View {
    @ObservedObject var model: RemoteFileViewModel
    let conflict: PendingTransferConflict
    @State private var applyToBatch = false

    private func resolve(_ choice: TransferConflictChoice) {
        model.resolveConflict(choice, applyToBatch: applyToBatch, id: conflict.id)
    }

    var body: some View {
        let batch = model.conflicts(inBatchOf: conflict)
        let scope = applyToBatch ? batch : [conflict]
        let folders = scope.filter { $0.existing?.kind == .directory }.count
        let reserved = scope.contains(where: \.isReserved)
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: AppTokens.rowGap) {
                OverviewToolIcon(.remoteFiles, size: 34)
                Text(conflict.isReserved ? "“\(conflict.item.name)”有同名传输" : "“\(conflict.item.name)”已经存在")
                    .font(AppTokens.pageTitle).lineLimit(2).truncationMode(.middle).accessibilityAddTraits(.isHeader)
            }
            Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 8) {
                if let existing = conflict.existing {
                    GridRow { Text("现有项目").foregroundStyle(.secondary); Text(existing.transferDescription) }
                }
                GridRow { Text("新项目").foregroundStyle(.secondary); Text(conflict.item.transferDescription) }
                GridRow { Text(conflict.direction == .upload ? "上传到" : "下载到").foregroundStyle(.secondary); Text(conflict.destination).lineLimit(2).truncationMode(.middle).help(conflict.destination) }
            }
            if batch.count > 1 {
                Toggle("对此次\(conflict.direction == .upload ? "上传" : "下载")的其余 \(batch.count - 1) 个同名项目执行相同操作", isOn: $applyToBatch)
            }
            if reserved {
                Text("本批次或队列中有其他任务使用相同的目标路径。请保留两者或跳过，待任务结束后再替换。")
                    .font(.callout).foregroundStyle(.secondary)
            } else if folders > 0 {
                Label("替换会移除 \(folders) 个原文件夹及其全部内容，不会合并文件夹。", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(AppSeverity.warning.color)
            }
            if scope.contains(where: { $0.item.kind == .directory }) {
                Text("SFTP 递归传输会跳过文件夹内的符号链接。").font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Button(applyToBatch ? "全部跳过" : "跳过") { resolve(.cancel) }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(applyToBatch ? "全部保留两者" : "保留两者") { resolve(.keepBoth) }.keyboardShortcut(.defaultAction)
                Button(applyToBatch ? "替换 \(scope.count) 项" : "替换", role: .destructive) { resolve(.replace) }.disabled(reserved)
            }
        }.padding(24).frame(width: 520)
    }
}

private struct FileNameSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var prompt: FileNamePrompt
    let apply: (FileNamePrompt) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            AppFeatureTitle(prompt.kind == .createDirectory ? "新建文件夹" : "重命名", tool: .remoteFiles)
            VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                TextField("名称", text: $prompt.name).textFieldStyle(.roundedBorder).controlSize(.large)
                if let error = prompt.validationError {
                    Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.red)
                } else if let notice = prompt.notice {
                    Text(notice).font(.callout).foregroundStyle(.secondary)
                }
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("完成") { apply(prompt) }.buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction).disabled(prompt.validationError != nil)
            }
        }.padding(24).frame(width: 420)
    }
}

private struct RemoteTransferPanel: View {
    @ObservedObject var transfers: TransferManager
    @ObservedObject var workspace: RemoteFileWorkspace
    @ObservedObject var serverManager: ServerManager
    @Binding var requestedID: UUID?
    let checkingUploads: Int
    @State private var highlightedID: UUID?
    @State private var confirmsClear = false
    @State private var discarding: FileTransfer?
    @State private var replacingDirectory: FileTransfer?

    private var summary: String {
        let rows = transfers.transfers
        if checkingUploads > 0 { return "正在检查 \(checkingUploads) 个上传项目是否重名…" }
        guard !rows.isEmpty else { return "暂无任务" }
        let active = rows.filter { $0.state == .transferring || $0.state == .waiting }.count
        let offline = rows.filter(\.awaitingConnection).count
        let paused = rows.filter { $0.state == .paused && !$0.awaitingConnection }.count
        let failed = rows.filter { $0.state == .failed }.count
        var parts = ["共 \(rows.count) 项"]
        if active > 0 { parts.append("未完成 \(active)") }
        if offline > 0 { parts.append("待重连 \(offline)") }
        if paused > 0 { parts.append("已暂停 \(paused)") }
        if failed > 0 { parts.append("失败 \(failed)") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Label("传输队列", systemImage: "arrow.up.arrow.down").font(.callout.weight(.semibold))
                Text(summary).font(.caption).monospacedDigit().foregroundStyle(.secondary).lineLimit(1).help(summary)
                Spacer()
                if transfers.hasClearableTransfers {
                    Button("清除记录") {
                        if transfers.transfers.contains(where: { $0.state == .failed && $0.hasPartialData }) { confirmsClear = true }
                        else { transfers.clearCompleted() }
                    }.buttonStyle(.borderless)
                        .help("清除所有标签的已完成、已取消和可清除的失败记录，保留暂停和待重连任务")
                        .confirmationDialog("清除所有标签的记录和失败任务的断点？", isPresented: $confirmsClear, titleVisibility: .visible) {
                            Button("清除记录和断点", role: .destructive) { transfers.clearCompleted() }
                            Button("取消", role: .cancel) {}
                        } message: { Text("失败任务将无法续传。传输中、排队、暂停和待重连的任务会保留。") }
                }
            }
            .padding(.horizontal, 16).frame(height: 38)
            if let warning = transfers.recoveryWarning {
                Label(warning, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    .lineLimit(2).help(warning).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.bottom, 8)
            }
            if !transfers.transfers.isEmpty {
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(transfers.transfers) { transfer in
                                transferRow(transfer)
                                    .background(transfer.id == highlightedID ? Color.accentColor.opacity(0.12) : Color.clear)
                                    .id(transfer.id)
                                Divider().padding(.leading, 40)
                            }
                        }
                    }
                    .frame(maxHeight: 150)
                    .onChange(of: requestedID, initial: true) { _, id in
                        guard let id else { return }
                        requestedID = nil
                        highlightedID = id
                        proxy.scrollTo(id, anchor: .center)
                    }
                    .task(id: highlightedID) {
                        guard highlightedID != nil else { return }
                        do { try await Task.sleep(for: .seconds(2)) } catch { return }
                        highlightedID = nil
                    }
                }
            }
        }
        .background(.background)
        .confirmationDialog("继续传输并替换整个文件夹？", isPresented: Binding(
            get: { replacingDirectory != nil }, set: { if !$0 { replacingDirectory = nil } }
        ), titleVisibility: .visible, presenting: replacingDirectory) { row in
            Button("替换文件夹并继续", role: .destructive) {
                transfers.resume(row.id, confirmingDirectoryFor: row.attemptID)
            }
            Button("保持暂停", role: .cancel) {}
        } message: { row in
            Text("\(row.destination) 内的文件可能在断开期间发生过变化。继续会删除该文件夹及其全部内容。")
        }
        .confirmationDialog("放弃已传输的部分？", isPresented: Binding(
            get: { discarding != nil }, set: { if !$0 { discarding = nil } }
        ), titleVisibility: .visible, presenting: discarding) { row in
            Button("取消任务并清除断点", role: .destructive) {
                guard transfers.transfers.contains(where: { $0.attemptID == row.attemptID && $0.state == row.state }) else { return }
                transfers.cancel(row.id)
            }
            Button("保留进度", role: .cancel) {}
        } message: { row in
            if row.awaitingConnection, row.direction == .upload, let path = transfers.record(for: row.id)?.plan.stagingPath {
                Text("“\(row.filename)”将无法续传。服务器未连接，需自行清理远程暂存文件 \(path)。")
            } else {
                Text("“\(row.filename)”再次传输时将从头开始。")
            }
        }
    }

    private func transferRow(_ transfer: FileTransfer) -> some View {
        let name = (transfer.destination as NSString).lastPathComponent
        let direction = transfer.direction == .upload ? "上传" : "下载"
        let owner = workspace.owner(of: transfer)
        return HStack(spacing: 12) {
            Image(systemName: transfer.direction.symbol).foregroundStyle(Color.accentColor).frame(width: 24).accessibilityLabel(direction)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    if let server = transfer.serverName {
                        if let owner, owner !== workspace.active {
                            Button(server) { workspace.select(owner); owner.showsTransfers = true }
                                .buttonStyle(.borderless).help("转到 \(owner.selectedServer?.endpoint ?? server) 的标签页")
                                .font(.caption).lineLimit(1).frame(maxWidth: 130, alignment: .leading)
                        } else {
                            Text(server).font(.caption).foregroundStyle(.secondary).lineLimit(1).frame(maxWidth: 130, alignment: .leading)
                        }
                    }
                    Text(name).lineLimit(1).truncationMode(.middle).help("\(direction)\n\(transfer.source) → \(transfer.destination)")
                    Spacer()
                    AppStatusBadge(status(transfer), severity: transfer.awaitingConnection || transfer.requiresDirectoryConfirmation ? .pending : transfer.state.severity,
                                   symbol: transfer.canResume && !transfer.requiresDirectoryConfirmation ? "pause.circle.fill" : nil)
                }
                if transfer.state == .transferring && (!transfer.hasByteProgress || transfer.isPublishing) {
                    ProgressView().progressViewStyle(.linear)
                } else {
                    ProgressView(value: transfer.progress)
                }
                HStack {
                    if transfer.state == .paused && transfer.hasPartialData && transfer.transferredBytes == 0 {
                        Text("待核对进度 · 共 \(bytes(transfer.totalBytes))")
                    } else if transfer.hasByteProgress {
                        Text("\(bytes(transfer.transferredBytes)) / \(bytes(transfer.totalBytes))")
                    } else if transfer.totalBytes > 0 {
                        Text("文件夹 · 共 \(bytes(transfer.totalBytes))")
                    } else if transfer.transferredBytes > 0 {
                        Text("已传输 \(bytes(transfer.transferredBytes))")
                    } else {
                        Text(transfer.destination).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    if transfer.awaitingConnection, let record = transfers.record(for: transfer.id) {
                        if record.plan.existing?.kind == .directory { Text("重连后需确认替换") }
                        else if record.phase == .automatic { Text("重连后自动继续") }
                        else { Text("重连后手动继续") }
                    }
                    if transfer.bytesPerSecond > 0 { Text("\(bytes(Int64(transfer.bytesPerSecond)))/s") }
                    if let eta = transfer.eta { Text("剩余 \(Duration.seconds(eta).formatted(.units(allowed: [.minutes, .seconds], width: .abbreviated)))") }
                }.font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                if let error = transfer.error, transfer.state == .failed {
                    Text(error).font(.caption2).foregroundStyle(.red).lineLimit(2).help(error).textSelection(.enabled)
                }
                if let warning = transfer.warning {
                    Text(warning).font(.caption2).foregroundStyle(.orange).lineLimit(2).help(warning).textSelection(.enabled)
                }
            }
            transferActions(transfer, owner: owner).labelStyle(.iconOnly).buttonStyle(.borderless)
        }.padding(.horizontal, 16).padding(.vertical, 8)
    }

    private func status(_ row: FileTransfer) -> String {
        if row.awaitingConnection { return "待重连" }
        if row.requiresDirectoryConfirmation { return "待确认替换" }
        return row.isPublishing ? "正在完成" : row.state.title
    }

    @ViewBuilder private func transferActions(_ row: FileTransfer, owner: RemoteFileViewModel?) -> some View {
        let stale = owner?.currentServer(in: serverManager) == nil
        if row.awaitingConnection {
            Button("重连") { workspace.reconnect(row, in: serverManager) }
                .help("连接原服务器，自动继续之前传输中和排队的文件。已暂停或失败的任务需手动继续。")
                .accessibilityLabel("重新连接\(row.serverName ?? "原服务器")")
        } else if row.canPause {
            Button("暂停传输", systemImage: "pause.circle") { transfers.pause(row.id) }.help("暂停并保留进度")
        } else if row.canResume {
            Button("继续传输", systemImage: "play.circle") {
                if row.requiresDirectoryConfirmation { replacingDirectory = row }
                else { transfers.resume(row.id) }
            }
                .disabled(stale).help(stale ? "服务器配置已更改" : "从断点继续传输")
        } else if transfers.canRetry(row.id) {
            let label = row.hasPartialData ? (row.transferredBytes > 0 ? "从断点继续传输" : "检查断点并重试") : "从头重新传输"
            Button(label, systemImage: row.hasPartialData ? "play.circle" : "arrow.clockwise.circle") { transfers.retry(row.id) }
                .disabled(stale).help(stale ? "服务器配置已更改" : label)
        } else if row.state == .completed, row.direction == .download || owner != nil {
            let label = row.direction == .download ? "在访达中显示" : "在服务器上定位"
            Button(label, systemImage: "magnifyingglass") {
                if row.direction == .upload, let owner { workspace.select(owner) }
                (owner ?? workspace.active).revealTransfer(row)
            }.help(label)
        }
        if row.canCancel || (row.state == .failed && row.hasPartialData) {
            Button("取消传输", systemImage: "xmark.circle") {
                if row.hasPartialData || row.state == .paused || (row.isResumable && row.transferredBytes > 0) { discarding = row }
                else { transfers.cancel(row.id) }
            }.help(row.isResumable ? "取消传输并清除断点" : "取消传输")
        }
    }

    private func bytes(_ size: Int64) -> String {
        size == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

private extension TransferState {
    var severity: AppSeverity {
        switch self {
        case .waiting: .pending
        case .paused: .neutral
        case .transferring: .inProgress
        case .completed: .success
        case .failed: .error
        case .cancelled: .neutral
        }
    }
}

private struct DirectoryBreadcrumbs: View {
    let path: String
    let isLocal: Bool
    let navigate: (String) -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovered: String?

    private var directories: [String] {
        var prefix = ""
        return (path as NSString).pathComponents.compactMap { component in
            guard component != "/" || prefix.isEmpty else { return nil }
            prefix = (prefix as NSString).appendingPathComponent(component)
            return prefix
        }
    }

    var body: some View {
        let paths = directories
        let parents = paths.dropLast().drop(while: { $0 == "/" })
        HStack(spacing: 1) {
            if paths.first == "/", paths.count > 1 {
                component("/")
                separator
            }
            if let parent = parents.last {
                ViewThatFits(in: .horizontal) {
                    ancestors(parents, showIcons: true)
                    ancestors(parents, showIcons: false)
                    if parents.count > 1 {
                        HStack(spacing: 1) {
                            overflow(parents.dropLast())
                            separator
                            component(parent, showIcon: false)
                        }
                    }
                    overflow(parents)
                }
                separator
            }
            if let current = paths.last {
                component(current, current: true).layoutPriority(1)
            }
        }
        .font(.callout).lineLimit(1)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain).accessibilityLabel("目录路径")
        .help(path)
    }

    private var separator: some View {
        Image(systemName: "chevron.forward").font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.tertiary).accessibilityHidden(true)
    }

    private func ancestors(_ parents: ArraySlice<String>, showIcons: Bool) -> some View {
        HStack(spacing: 1) {
            ForEach(parents, id: \.self) { parent in
                if parent != parents.first { separator }
                component(parent, showIcon: showIcons)
            }
        }
    }

    private func overflow(_ parents: ArraySlice<String>) -> some View {
        Menu {
            ForEach(parents, id: \.self) { parent in
                Button(parent) { navigate(parent) }
            }
        } label: {
            Image(systemName: "ellipsis").foregroundStyle(.secondary).frame(width: 24, height: 24)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("显示上级目录").help("显示上级目录")
    }

    private func component(_ destination: String, current: Bool = false, showIcon: Bool = true) -> some View {
        let root = destination == "/"
        return Button { navigate(destination) } label: {
            HStack(spacing: 4) {
                if root {
                    Image(systemName: isLocal ? "internaldrive.fill" : "server.rack")
                        .foregroundStyle(current ? Color.accentColor : .secondary)
                } else if showIcon {
                    Image(systemName: "folder.fill").foregroundStyle(Color.accentColor.gradient)
                        .opacity(current ? 1 : (colorScheme == .dark ? 0.8 : 0.55))
                }
                if !root || current {
                    Text(verbatim: (destination as NSString).lastPathComponent)
                        .fontWeight(current ? .semibold : .regular)
                        .foregroundStyle(current ? .primary : .secondary).truncationMode(.middle)
                }
            }
            .padding(.horizontal, 4).frame(height: 24).contentShape(Rectangle())
            .background(hovered == destination ? AppTokens.surfaceHover : .clear, in: .rect(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hovered = destination }
            else if hovered == destination { hovered = nil }
        }
        .accessibilityLabel(root ? "根目录" : destination).help(destination)
    }
}

private struct DirectoryPathEditor: NSViewRepresentable {
    let path: String
    let submit: (String) -> Void
    let cancel: () -> Void

    final class Coordinator: NSObject, NSTextFieldDelegate {
        let parent: DirectoryPathEditor
        private var finished = false
        init(_ parent: DirectoryPathEditor) { self.parent = parent }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !finished else { return false }
            if selector == #selector(NSResponder.insertNewline(_:)) { finished = true; parent.submit(control.stringValue); return true }
            if selector == #selector(NSResponder.cancelOperation(_:)) { finished = true; parent.cancel(); return true }
            return false
        }
        func controlTextDidEndEditing(_ notification: Notification) {
            guard !finished else { return }
            finished = true
            DispatchQueue.main.async { self.parent.cancel() }
        }
    }

    final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let window else { return }
                if window.makeFirstResponder(self) { currentEditor()?.selectAll(nil) }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSTextField {
        let field = Field()
        field.stringValue = path
        field.delegate = context.coordinator
        field.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        field.setAccessibilityLabel("输入目录路径")
        return field
    }
    func updateNSView(_ field: NSTextField, context: Context) {}
}

private extension FileItem {
    var sortableDate: Date { modifiedAt ?? .distantPast }
    var sortablePermissions: String { permissions ?? "" }
    var transferDescription: String {
        let detail = switch kind {
        case .file: ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        case .directory: "文件夹"
        case .symbolicLink: "符号链接"
        }
        guard let modifiedAt else { return detail }
        return "\(detail) · \(modifiedAt.formatted(date: .abbreviated, time: .shortened))"
    }
}
