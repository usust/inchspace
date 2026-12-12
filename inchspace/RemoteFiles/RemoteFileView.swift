import AppKit
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

struct RemoteFileView: WorkspacePage {
    @ObservedObject var model: RemoteFileViewModel
    @ObservedObject var serverManager: ServerManager
    @State private var localPathInput = ""
    @State private var remotePathInput = ""
    @State private var editsLocalPath = false
    @State private var editsRemotePath = false
    @State private var localDropTargeted = false
    @State private var remoteDropTargeted = false
    @State private var actionFeedback: String?
    @State private var previewURL: URL?
    @State private var fileToOpen: FileItem?
    @StateObject private var deletion = AppBatchOperation<String>()
    @SceneSelection<String>("remoteFiles.localSelection") private var savedLocalSelection
    @SceneSelection<String>("remoteFiles.remoteSelection") private var savedRemoteSelection
    @SceneStorage("remoteFiles.selectionServer") private var savedServer = ""
    @SceneStorage("remoteFiles.localPane") private var showsLocalPane = true
    @State private var localSort = [KeyPathComparator(\FileItem.name, comparator: .localizedStandard)]
    @State private var remoteSort = [KeyPathComparator(\FileItem.name, comparator: .localizedStandard)]
    @FocusState private var tableFocus: Bool?
    @Environment(\.openDestination) private var openDestination
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var pageContent: some View {
        fileDialogs
        .onChange(of: model.showsHiddenFiles) { _, _ in model.refreshLocal(); Task { await model.refreshRemote() } }
        .appCommands {
            if !model.recentTrash.isEmpty && !deletion.running { AppCommand("撤销移到废纸篓（\(model.recentTrash.count) 项）", action: undoTrash) }
            AppCommand("在终端中打开本地目录", action: openLocalTerminal)
            if model.connectionState == .connected { AppCommand("为当前目录创建同步任务…", action: createSync) }
            if !activeItems.isEmpty { AppCommand("复制所选路径列表") { copy(activeItems.map(\.path).joined(separator: "\n")) } }
            AppCommand("编辑路径…", key: "l") { editPath(local: tableFocus ?? showsLocalPane) }
            AppCommand("刷新目录", key: "r") { model.refreshLocal(); Task { await model.refreshRemote() } }
            AppCommand("新建文件夹…", key: "n") { model.promptForNewDirectory(isLocal: (tableFocus ?? showsLocalPane) || model.connectionState != .connected) }
            AppCommand("显示或隐藏传输队列", key: "i", modifiers: [.command, .option]) { model.showsTransfers.toggle() }
            AppCommand("显示或隐藏隐藏文件") { model.showsHiddenFiles.toggle() }
            AppCommand("管理服务器…") { openDestination(.servers) }
            if model.connectionState == .connected {
                AppCommand("断开连接") { model.disconnect() }
                if !model.isRemoteLoading { AppCommand("上传公钥…", action: choosePublicKey) }
            }
            for server in serverManager.servers {
                AppCommand("连接 · \(server.name)") { connect(server) }
            }
        }
        .onChange(of: model.connectionGeneration) { _, _ in fileToOpen = nil }
        .onChange(of: model.remotePath) { _, _ in fileToOpen = nil }
        .onChange(of: tableFocus) { _, local in if let local { showsLocalPane = local } }
    }

    private var fileDialogs: some View {
        presentedFiles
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
        .sheet(item: $model.pendingTrust) { request in trustSheet(request) }
        .sheet(item: $model.pendingConflict, onDismiss: model.conflictSheetDismissed) { conflict in conflictSheet(conflict) }
        .sheet(item: $model.fileNamePrompt) { prompt in fileNameSheet(prompt) }
    }

    private var fileWorkspace: some View {
        filePanes
        .quickLookPreview($previewURL, in: model.selectedLocalItems.map { URL(fileURLWithPath: $0.path) })
        .onAppear { model.selectedLocalIDs = savedLocalSelection.intersection(model.localItems.map(\.id)) }
        .onChange(of: model.selectedLocalIDs) { _, ids in savedLocalSelection = ids }
        .onChange(of: model.remoteItems, initial: true) { _, items in
            if model.connectionState == .connected, savedServer == model.selectedServerID?.uuidString {
                model.selectedRemoteIDs.formUnion(savedRemoteSelection.intersection(items.map(\.id)))
            }
        }
        .onChange(of: model.selectedRemoteIDs) { _, ids in
            if model.connectionState == .connected { savedServer = model.selectedServerID?.uuidString ?? ""; savedRemoteSelection = ids }
        }
        .appSelection(localActive ? $model.selectedLocalIDs : $model.selectedRemoteIDs,
                      visible: (localActive ? model.localItems : model.remoteItems).map(\.id), ready: localActive || !model.isRemoteLoading)
        .appWindowToolbar(.remoteFiles, subtitle: statusDescription) { toolbarActions }
        .overlay(alignment: .top) {
            if let actionFeedback {
                AppBanner(actionFeedback, severity: .success).padding(8)
            }
        }
        .animation(reduceMotion ? nil : AppMotion.feedback, value: actionFeedback)
        .animation(reduceMotion ? nil : AppMotion.transition, value: model.showsTransfers)
    }

    private var filePanes: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                if geometry.size.width >= AppTokens.compactWidth {
                    AppSplit(storageKey: "remoteFiles.split", ideal: geometry.size.width / 2, minLeading: 320, minTrailing: 320) {
                        localPane
                    } trailing: { remotePane }
                } else {
                    VStack(spacing: 8) {
                        Picker("文件位置", selection: $showsLocalPane) {
                            Label("本机", systemImage: "laptopcomputer").tag(true)
                            Label("服务器", systemImage: "server.rack").tag(false)
                        }
                        .pickerStyle(.segmented).labelsHidden().fixedSize()
                        if showsLocalPane { localPane } else { remotePane }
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
                RemoteTransferPanel(transfers: model.transfers)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    private var localActive: Bool { tableFocus ?? showsLocalPane }
    private var activeItems: [FileItem] { localActive ? model.selectedLocalItems : model.selectedRemoteItems }

    private func delete(_ items: [FileItem], local: Bool) {
        let targets = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let generation = model.connectionGeneration
        if local { model.beginTrashBatch() }
        deletion.run(ids: items.map(\.id), title: local ? "移到废纸篓" : "删除远程项目", operation: { id in
            guard let item = targets[id] else { return }
            try await model.delete(item, local: local, generation: generation)
        }, completion: { succeeded in
            if local { model.selectedLocalIDs.subtract(succeeded); model.refreshLocal() }
            else if generation == model.connectionGeneration {
                model.selectedRemoteIDs.subtract(succeeded)
                Task { await model.refreshRemote() }
            }
            tableFocus = local
        })
    }

    private func undoTrash() {
        let items = model.recentTrash
        let receipts = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        deletion.run(ids: items.map(\.id), title: "撤销移到废纸篓", operation: { id in
            if let receipt = receipts[id] { try model.restore(receipt) }
        }, completion: { _ in model.refreshLocal(); tableFocus = true })
    }

    private func openLocalTerminal() {
        NotificationCenter.default.post(name: .inchspaceSelectTerminal, object: URL(fileURLWithPath: model.localPath, isDirectory: true))
    }

    private func createSync() {
        guard let draft = model.syncDraft else {
            model.presentedError = ServerPresentedError("请输入服务器上的绝对目录路径后重试。", title: "无法确定同步目录")
            return
        }
        NotificationCenter.default.post(name: .inchspaceCreateFileSync, object: draft)
    }

    private var selectedServer: Server? { serverManager.servers.first { $0.id == model.selectedServerID } }

    @ViewBuilder
    private var toolbarActions: some View {
        Button("上传公钥…", systemImage: "key", action: choosePublicKey)
            .disabled(model.connectionState != .connected || model.isRemoteLoading)
            .help(model.connectionState != .connected ? "先连接服务器以选择公钥" : model.isRemoteLoading ? "目录载入完成后可上传" : "选择并上传公钥")
        Button {
            model.showsTransfers.toggle()
        } label: { Label("传输", systemImage: "arrow.up.arrow.down") }
        .foregroundStyle(model.showsTransfers ? Color.accentColor : .primary)
        .help("显示或隐藏传输队列")
        .accessibilityValue(model.showsTransfers ? "队列已展开" : "队列已收起")
        Menu {
            Button("在终端中打开本地目录", systemImage: "terminal", action: openLocalTerminal)
            Button("为当前目录创建同步任务…", systemImage: "arrow.triangle.2.circlepath", action: createSync).disabled(model.connectionState != .connected)
            AppCopyButton("复制所选路径列表") { activeItems.map(\.path).joined(separator: "\n") }.disabled(activeItems.isEmpty)
            Divider()
            Toggle("显示隐藏文件", isOn: $model.showsHiddenFiles)
        } label: { Image(systemName: "ellipsis") }
        .menuStyle(.button)
        .help("文件视图选项")
        .accessibilityLabel("文件视图选项")
        serverMenu.appPrimaryToolbarAction().help("选择要连接的服务器")
    }

    private var statusDescription: String {
        guard let selectedServer else { return model.connectionState.title }
        return "\(selectedServer.name) · \(model.connectionState.title)"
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
                Button(server.name, systemImage: "server.rack") {
                    connect(server)
                }
            }
            Divider()
            Button("管理服务器…", systemImage: "server.rack") { openDestination(.servers) }
            Button("断开连接", systemImage: "xmark.circle") { model.disconnect() }
                .disabled(model.connectionState == .disconnected)
        } label: { Label("连接服务器", systemImage: "cable.connector") }
        .menuStyle(.button)
    }

    private func connect(_ server: Server) {
        model.selectServer(server, credential: serverManager.credential(for: server))
        showsLocalPane = false
    }

    private func editPath(local: Bool) {
        let local = local || model.connectionState != .connected
        showsLocalPane = local
        if local { localPathInput = model.localPath; editsLocalPath = true; editsRemotePath = false }
        else { remotePathInput = model.remotePath; editsRemotePath = true; editsLocalPath = false }
    }

    private var localPane: some View {
        filePanel(title: "本机", symbol: "laptopcomputer", path: model.localPath, pathInput: $localPathInput, editsPath: $editsLocalPath, items: model.localItems, selection: $model.selectedLocalIDs, isLocal: true)
    }

    @ViewBuilder private var remotePane: some View {
        if model.connectionState == .connected {
            filePanel(title: selectedServer?.name ?? "服务器", symbol: "server.rack", path: model.remotePath, pathInput: $remotePathInput, editsPath: $editsRemotePath, items: model.remoteItems, selection: $model.selectedRemoteIDs, isLocal: false)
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
        let order = isLocal ? $localSort : $remoteSort
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Label(title, systemImage: symbol).font(.headline)
                Spacer()
                Button { isLocal ? model.localUp() : model.remoteUp() } label: { Image(systemName: "arrow.up") }.buttonStyle(.borderless).help("上级目录").accessibilityLabel("上级目录")
                Button {
                    if isLocal { model.refreshLocal() }
                    else { Task { await model.refreshRemote() } }
                } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.borderless).help("刷新目录").accessibilityLabel("刷新目录")
                Button { model.promptForNewDirectory(isLocal: isLocal) } label: { Image(systemName: "folder.badge.plus") }.buttonStyle(.borderless).accessibilityLabel("新建文件夹").disabled(!isLocal && model.connectionState != .connected).help("新建文件夹")
            }.padding(.horizontal, 16).frame(height: 45)
            pathBar(path: path, input: pathInput, edits: editsPath, isLocal: isLocal)
            GeometryReader { bounds in
                fileTable(items, selection: selection, order: order, isLocal: isLocal, width: bounds.size.width)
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
                guard !deletion.running else { return }
                let targets = items.filter { selection.wrappedValue.contains($0.id) }
                if isLocal { model.pendingLocalDeletion = targets }
                else { model.pendingRemoteDeletion = targets }
            }
            .contextMenu(forSelectionType: String.self) { ids in
                selectionMenu(items.filter { ids.contains($0.id) }, isLocal: isLocal)
            }
            .onDrop(of: isLocal ? [UTType.text] : [UTType.fileURL, UTType.text], isTargeted: isLocal ? $localDropTargeted : $remoteDropTargeted) { providers in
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
                if isLocal { Button("上传", systemImage: "arrow.up") { model.upload() }.disabled(model.selectedLocalIDs.isEmpty || model.connectionState != .connected) }
                else { Button("下载", systemImage: "arrow.down") { model.download() }.disabled(model.selectedRemoteIDs.isEmpty || model.connectionState != .connected) }
            }.buttonStyle(.borderless).padding(.horizontal, 12).frame(height: 36).background(.quaternary.opacity(0.3))
        }
        .background(.background)
    }

    private func fileTable(_ items: [FileItem], selection: Binding<Set<String>>, order: Binding<[KeyPathComparator<FileItem>]>, isLocal: Bool, width: CGFloat) -> some View {
        Table(items.sorted(using: order.wrappedValue), selection: selection, sortOrder: order) {
            TableColumn("名称", value: \.name) { item in
                interactiveCell(item, isLocal: isLocal) {
                    HStack(spacing: 8) {
                        Image(systemName: item.symbol).foregroundStyle(item.kind == .directory ? Color.accentColor : .secondary)
                        VStack(alignment: .leading, spacing: 0) { Text(item.name).lineLimit(1).truncationMode(.middle).help(item.path); if let target = item.linkTarget { Text("→ \(target)").font(.caption2).foregroundStyle(.secondary).lineLimit(1) } }
                    }
                    .pointerStyle(.grabIdle)
                    .draggable("\(isLocal ? "inchspace-local:" : "inchspace-remote:")\(item.path)")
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

    private func receiveDrop(_ providers: [NSItemProvider], isLocal: Bool) -> Bool {
        guard model.connectionState == .connected else { return false }
        let accepted = providers.filter {
            (!isLocal && $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)) || $0.canLoadObject(ofClass: NSString.self)
        }
        guard !accepted.isEmpty else { return false }
        let generation = model.connectionGeneration
        let destination = model.remotePath
        let sourceItems = isLocal ? model.remoteItems : model.localItems
        Task { @MainActor in
            var urls: [URL] = []
            var paths: Set<String> = []
            for provider in accepted {
                do {
                    if !isLocal, provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                        let data: Data = try await withCheckedThrowingContinuation { continuation in
                            _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, error in
                                if let data { continuation.resume(returning: data) }
                                else { continuation.resume(throwing: error ?? CocoaError(.fileReadCorruptFile)) }
                            }
                        }
                        guard let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
                        urls.append(url)
                    } else {
                        let value: String = try await withCheckedThrowingContinuation { continuation in
                            _ = provider.loadObject(ofClass: NSString.self) { value, error in
                                if let value = value as? String { continuation.resume(returning: value) }
                                else { continuation.resume(throwing: error ?? CocoaError(.fileReadCorruptFile)) }
                            }
                        }
                        let prefix = isLocal ? "inchspace-remote:" : "inchspace-local:"
                        if value.hasPrefix(prefix) { paths.insert(String(value.dropFirst(prefix.count))) }
                    }
                } catch {
                    if generation == model.connectionGeneration { model.presentedError = ServerPresentedError(error) }
                }
            }
            guard generation == model.connectionGeneration, model.connectionState == .connected else { return }
            if isLocal { model.download(sourceItems.filter { paths.contains($0.path) }) }
            else {
                urls.append(contentsOf: sourceItems.filter { paths.contains($0.path) }.map { URL(fileURLWithPath: $0.path) })
                model.uploadURLs(urls, to: destination, generation: generation)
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
                DirectoryBreadcrumbs(path: path, navigate: { value in
                    if isLocal { model.navigateLocal(to: value) } else { Task { await model.navigateRemote(to: value) } }
                })
                Button("编辑路径", systemImage: "pencil") { editPath(local: isLocal) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("编辑路径（⌘L）")
            }
        }.padding(.horizontal, 12).frame(height: 32).overlay(alignment: .bottom) { Divider() }

    }

    @ViewBuilder private func selectionMenu(_ items: [FileItem], isLocal: Bool) -> some View {
        if !items.isEmpty { AppCopyButton("复制所选路径列表") { items.map(\.path).joined(separator: "\n") } }
        if isLocal { Button("在终端中打开本地目录", systemImage: "terminal", action: openLocalTerminal) }
        else { Button("为当前目录创建同步任务…", systemImage: "arrow.triangle.2.circlepath", action: createSync) }
        if items.isEmpty {
            Button("全选此目录") {
                if isLocal { model.selectedLocalIDs = Set(model.localItems.map(\.id)) }
                else { model.selectedRemoteIDs = Set(model.remoteItems.map(\.id)) }
            }
            Button("新建文件夹…") { model.promptForNewDirectory(isLocal: isLocal) }
            Button("刷新目录") { if isLocal { model.refreshLocal() } else { Task { await model.refreshRemote() } } }
        }
        if isLocal {
            if let item = items.first, items.count == 1 {
                Button("打开") { performContextMenuAction { model.openLocal(item) } }
                Button("在 Finder 中显示") { performContextMenuAction { LocalFileService().reveal(item) } }
            }
            Button("上传到服务器") { performContextMenuAction { model.upload(items); showFeedback("已加入上传队列") } }.disabled(items.isEmpty || model.connectionState != .connected)
            if let item = items.first, items.count == 1 {
                Button("重命名") { performContextMenuAction { model.promptForRename(item, isLocal: true) } }
            }
            Divider(); Button("移到废纸篓", role: .destructive) { performContextMenuAction { model.pendingLocalDeletion = items } }.disabled(items.isEmpty || deletion.running)
        } else {
            if let item = items.first, items.count == 1 {
                Button("打开") { performContextMenuAction { open(item, local: false) } }
            }
            Button("下载") { performContextMenuAction { model.download(items); showFeedback("已加入下载队列") } }.disabled(items.isEmpty || model.connectionState != .connected)
            if let item = items.first, items.count == 1 {
                Button("重命名") { performContextMenuAction { model.promptForRename(item, isLocal: false) } }
            }
            Divider(); Button("删除", role: .destructive) { performContextMenuAction { model.pendingRemoteDeletion = items } }.disabled(items.isEmpty || deletion.running || model.connectionState != .connected)
        }
    }

    private func trustSheet(_ request: PendingHostTrust) -> some View {
        AppTrustSheet(request: request, confirmTitle: request.changed ? "更新信任并连接" : "信任并连接", cancel: { model.pendingTrust = nil }) {
            if let selectedServer { model.trustAndConnect(request, server: selectedServer, credential: serverManager.credential(for: selectedServer)) }
        }
    }

    private func conflictSheet(_ conflict: PendingTransferConflict) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: AppTokens.rowGap) {
                OverviewToolIcon(.remoteFiles, size: 34)
                Text("“\(conflict.item.name)”已经存在").font(AppTokens.pageTitle).accessibilityAddTraits(.isHeader)
            }
            Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 8) {
                GridRow { Text("现有项目").foregroundStyle(.secondary); Text(ByteCountFormatter.string(fromByteCount: conflict.existingSize, countStyle: .file)) }
                GridRow { Text("新项目").foregroundStyle(.secondary); Text(ByteCountFormatter.string(fromByteCount: conflict.item.size, countStyle: .file)) }
                GridRow { Text("目标").foregroundStyle(.secondary); Text(conflict.destination).lineLimit(2).truncationMode(.middle) }
            }
            HStack { Button("取消") { model.resolveConflict(.cancel) }; Spacer(); Button("保留两者") { model.resolveConflict(.keepBoth) }; Button("替换") { model.resolveConflict(.replace) }.buttonStyle(.borderedProminent) }
        }.padding(24).frame(width: 520)
    }

    private func fileNameSheet(_ initial: FileNamePrompt) -> some View {
        FileNameSheet(prompt: initial) { model.applyFileNamePrompt($0) }
    }

    private func open(_ item: FileItem, local: Bool) {
        if local { model.openLocal(item) }
        else if item.kind == .file { fileToOpen = item }
        else { model.openRemote(item) }
    }
    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        showFeedback("已复制路径")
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

    private func showFeedback(_ message: String) {
        actionFeedback = message
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            if actionFeedback == message { actionFeedback = nil }
        }
    }
}

private struct FileNameSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var prompt: FileNamePrompt
    let apply: (FileNamePrompt) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            AppFeatureTitle(prompt.kind == .createDirectory ? "新建文件夹" : "重命名", tool: .remoteFiles)
            TextField("名称", text: $prompt.name).textFieldStyle(.roundedBorder).controlSize(.large).onSubmit { apply(prompt); dismiss() }
            HStack { Spacer(); Button("取消") { dismiss() }; Button("完成") { apply(prompt); dismiss() }.buttonStyle(.borderedProminent).disabled(prompt.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
        }.padding(24).frame(width: 420)
    }
}

private struct RemoteTransferPanel: View {
    @ObservedObject var transfers: TransferManager

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Label("传输队列", systemImage: "arrow.up.arrow.down").font(.callout.weight(.semibold))
                Text(transfers.transfers.isEmpty ? "暂无任务" : "\(transfers.transfers.count) 个任务")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if transfers.transfers.contains(where: { $0.state == .completed || $0.state == .cancelled }) {
                    Button("清除已完成") { transfers.clearCompleted() }.buttonStyle(.borderless)
                }
            }
            .padding(.horizontal, 16).frame(height: 38)
            if !transfers.transfers.isEmpty {
                Divider()
                ScrollView { LazyVStack(spacing: 0) { ForEach(transfers.transfers) { transfer in transferRow(transfer); Divider().padding(.leading, 40) } } }.frame(maxHeight: 150)
            }
        }
        .background(.background)
    }

    private func transferRow(_ transfer: FileTransfer) -> some View {
        HStack(spacing: 12) {
            Image(systemName: transfer.direction.symbol).foregroundStyle(Color.accentColor).frame(width: 24)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(transfer.filename).lineLimit(1).help(transfer.filename)
                    Spacer()
                    AppStatusBadge(transfer.state.title, severity: transfer.state.severity)
                }
                ProgressView(value: transfer.progress)
                HStack { Text("\(ByteCountFormatter.string(fromByteCount: transfer.transferredBytes, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: transfer.totalBytes, countStyle: .file))"); Spacer(); if transfer.bytesPerSecond > 0 { Text("\(ByteCountFormatter.string(fromByteCount: Int64(transfer.bytesPerSecond), countStyle: .file))/s") }; if let eta = transfer.eta { Text("剩余 \(Duration.seconds(eta).formatted(.units(allowed: [.minutes, .seconds], width: .abbreviated)))") } }.font(.caption2).foregroundStyle(.secondary)
                if let error = transfer.error, transfer.state == .failed {
                    Text(error).font(.caption2).foregroundStyle(.red).lineLimit(2)
                }
            }
            if transfer.state == .transferring || transfer.state == .waiting { Button("取消传输", systemImage: "xmark.circle") { transfers.cancel(transfer.id) }.labelStyle(.iconOnly).buttonStyle(.borderless).help("取消传输") }
            else if transfer.state == .failed { Button("重试传输", systemImage: "arrow.clockwise.circle") { transfers.retry(transfer.id) }.labelStyle(.iconOnly).buttonStyle(.borderless).help("重试传输") }
        }.padding(.horizontal, 16).padding(.vertical, 8)
    }

}

private extension TransferState {
    var severity: AppSeverity {
        switch self {
        case .waiting: .pending
        case .transferring: .inProgress
        case .completed: .success
        case .failed: .error
        case .cancelled: .neutral
        }
    }
}

private struct DirectoryBreadcrumbs: NSViewRepresentable {
    let path: String
    let navigate: (String) -> Void

    final class Coordinator: NSObject {
        var navigate: (String) -> Void
        var paths = [String]()
        init(_ navigate: @escaping (String) -> Void) { self.navigate = navigate }
        @objc func open(_ sender: NSPathControl) {
            guard let item = sender.clickedPathItem, let index = sender.pathItems.firstIndex(of: item), paths.indices.contains(index) else { return }
            navigate(paths[index])
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(navigate) }
    func makeNSView(context: Context) -> NSPathControl {
        let control = NSPathControl()
        control.pathStyle = .standard
        control.isEditable = false
        control.target = context.coordinator
        control.action = #selector(Coordinator.open(_:))
        control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        control.setAccessibilityLabel("目录路径")
        return control
    }
    func updateNSView(_ control: NSPathControl, context: Context) {
        let components = (path as NSString).pathComponents
        var prefix = ""
        context.coordinator.navigate = navigate
        context.coordinator.paths = components.map { component in
            prefix = (prefix as NSString).appendingPathComponent(component)
            return prefix
        }
        control.pathItems = components.map { component in
            let item = NSPathControlItem()
            item.title = component
            item.image = NSImage(systemSymbolName: component == "/" ? "internaldrive" : "folder", accessibilityDescription: nil)
            return item
        }
        control.toolTip = path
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
}
