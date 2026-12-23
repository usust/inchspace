import AppKit
import Combine
import Foundation

@MainActor
final class RemoteFileViewModel: ObservableObject, Identifiable {
    typealias ServiceFactory = @MainActor (String, SFTPJumpHost?) -> RemoteFileService

    struct ConnectionChange {
        let server: Server?
        let credential: SSHCredential?
        let jumpHost: SFTPJumpHost?
        let directory: String?
        let generation: UUID
        var edits: Set<RemoteFileEditor.PendingEdit>
    }

    let id = UUID()
    weak var workspace: RemoteFileWorkspace?
    weak var serverManager: ServerManager?
    let editor: RemoteFileEditor
    let deletion = AppBatchOperation<String>()
    let transfers: TransferManager
    @Published var localSort: [KeyPathComparator<FileItem>] = []
    @Published var remoteSort: [KeyPathComparator<FileItem>] = []
    @Published var showsLocalPane = true
    @Published var localPath: String
    @Published var remotePath = "."
    @Published var localItems: [FileItem] = []
    @Published var remoteItems: [FileItem] = []
    @Published var selectedLocalIDs: Set<String> = []
    @Published var selectedRemoteIDs: Set<String> = []
    @Published var requestedRemoteFile: String?
    @Published private(set) var selectedServer: Server?
    private(set) var selectedJumpHost: SFTPJumpHost?
    var selectedServerID: UUID? { selectedServer?.id }
    @Published var pendingConnectionChange: ConnectionChange?
    @Published var requestsRemotePane = false
    @Published var connectionState: RemoteConnectionState = .disconnected
    @Published var showsHiddenFiles = false
    @Published var pendingTrust: PendingHostTrust?
    @Published var presentedError: ServerPresentedError?
    @Published private(set) var recentTrash: [LocalTrashReceipt] = []
    @Published var pendingRemoteDeletion: [FileItem] = []
    @Published var pendingLocalDeletion: [FileItem] = []
    @Published var pendingConflict: PendingTransferConflict?
    @Published var fileNamePrompt: FileNamePrompt?
    @Published var showsTransfers = true
    @Published var requestedTransferID: UUID? {
        didSet { if requestedTransferID != nil { showsTransfers = true } }
    }
    @Published private(set) var isRemoteLoading = false
    @Published private(set) var checkingUploads = 0
    private let localService = LocalFileService()
    private var remoteService: RemoteFileService
    private let serviceFactory: ServiceFactory
    private let defaults: UserDefaults
    private var remoteHome: String?
    private var requestedDirectory: String?
    private var remoteRequestID = UUID()
    private var uploadRefresh: Task<Void, Never>?
    @Published private(set) var connectionGeneration = UUID()
    @Published private var conflictQueue: [PendingTransferConflict] = []
    private var conflictSheetActive = false

    func queueConflict(_ conflict: PendingTransferConflict) {
        conflictQueue.append(conflict)
        presentNextConflict()
    }

    private func presentNextConflict() {
        guard !conflictSheetActive, !conflictQueue.isEmpty else { return }
        conflictSheetActive = true
        pendingConflict = conflictQueue.removeFirst()
    }

    func conflictSheetDismissed() {
        // A delayed dismissal from the previous connection cannot dismiss a new conflict.
        guard pendingConflict == nil else { return }
        conflictSheetActive = false
        presentNextConflict()
    }

    private func resetPendingTransfers() {
        requestedRemoteFile = nil
        checkingUploads = 0
        uploadRefresh?.cancel()
        uploadRefresh = nil
        let pending = transfers.invalidate(connectionGeneration: connectionGeneration, preservingTransfers: true) + editor.disconnect()
        let service = remoteService
        remoteService = RemoteFileService()
        let generation = connectionGeneration
        // A cancelled transfer may be awaiting a shared login. Never interrupt a final rename.
        if !pending.isEmpty, !transfers.transfers.contains(where: { $0.connectionGeneration == generation && $0.isPublishing }),
           !editor.documents.contains(where: \.publishing) {
            service.cancelAuthentication()
        }
        let cleanup = pending.isEmpty ? service.disconnectAndWait() : nil
        if cleanup != nil || !pending.isEmpty {
            workspace?.drainingConnections.insert(generation)
            Task { [weak workspace] in
                defer { workspace?.drainingConnections.remove(generation) }
                for task in pending { await task.value }
                await (cleanup ?? service.disconnectAndWait())?.value
            }
        }
        connectionGeneration = UUID()
        conflictQueue.removeAll()
        conflictSheetActive = false
        pendingConflict = nil
    }

    func uploadURLs(_ urls: [URL], to destination: String, generation: UUID) {
        guard generation == connectionGeneration, connectionState == .connected else { return }
        var items: [FileItem] = []
        for url in urls {
            do { items.append(try localService.item(at: url)) }
            catch { presentedError = ServerPresentedError(error) }
        }
        upload(items, to: destination)
    }

    func uploadPublicKey(at url: URL, to directory: String, generation: UUID) async {
        guard generation == connectionGeneration, connectionState == .connected else { return }
        do {
            let data = try await localService.readSSHPublicKey(at: url)
            guard generation == connectionGeneration else { return }
            let item = FileItem(name: url.lastPathComponent, path: url.path, kind: .file, size: Int64(data.count))
            showsTransfers = true
            await prepareUploads([item], to: directory, generation: generation, contents: data)
        } catch {
            if generation == connectionGeneration { presentedError = ServerPresentedError(error) }
        }
    }

    init(defaults: UserDefaults = .standard, remoteService: RemoteFileService? = nil, transfers: TransferManager? = nil,
         editor: RemoteFileEditor? = nil,
         serviceFactory: @escaping ServiceFactory = { RemoteFileService(controlSuffix: $0, jumpHost: $1) }) {
        self.editor = editor ?? RemoteFileEditor()
        self.defaults = defaults
        self.remoteService = remoteService ?? RemoteFileService()
        self.serviceFactory = serviceFactory
        self.transfers = transfers ?? TransferManager()
        let saved = defaults.string(forKey: "remoteFiles.lastLocalPath") ?? FileManager.default.homeDirectoryForCurrentUser.path
        localPath = LocalFileService.absolutePath(saved)
        if transfers == nil {
            self.transfers.onTransferEnded = { [weak self] transfer in self?.transferEnded(transfer) }
        }
        refreshLocal()
    }

    func transferEnded(_ transfer: FileTransfer) {
        notifyTransferEnded(transfer)
        refreshAfterUpload(transfer)
    }

    var selectedLocalItems: [FileItem] { localItems.filter { selectedLocalIDs.contains($0.id) } }
    var selectedRemoteItems: [FileItem] { remoteItems.filter { selectedRemoteIDs.contains($0.id) } }

    var hasPendingWork: Bool {
        checkingUploads > 0 || pendingConflict != nil || !conflictQueue.isEmpty || editor.hasActiveTransfers
            || editor.documents.contains { $0.pending && !$0.disconnected }
            || transfers.transfers.contains { $0.connectionGeneration == connectionGeneration && ($0.canCancel || $0.hasPartialData) }
    }

    var pendingTransferChecks: Int { checkingUploads + conflictQueue.count + (pendingConflict == nil ? 0 : 1) }

    func currentServer(in manager: ServerManager) -> Server? {
        guard let server = selectedServer?.savedConnection(in: manager.servers), server.jumpHostID == selectedJumpHost?.server.id else { return nil }
        if let jump = selectedJumpHost, jump.server.savedConnection(in: manager.servers) == nil { return nil }
        return server
    }

    private var canWriteRemote: Bool {
        guard connectionState == .connected else { return false }
        guard let serverManager else { return true }
        return currentServer(in: serverManager) != nil
    }

    private var transferRoute: TransferRoute? {
        guard let server = selectedServer, let hostID = remoteService.verifiedTransferHostID else { return nil }
        return TransferRoute(server: server, gateway: selectedJumpHost?.server, hostID: hostID)
    }

    private func restoreTransfers(generation: UUID) {
        guard let route = transferRoute else { return }
        transfers.restoreTransfers(for: route) { [weak self] record in
            guard let self, generation == self.connectionGeneration, route == self.transferRoute, self.canWriteRemote else { return }
            do {
                let plan = try SFTPResumePlan(service: self.remoteService, snapshot: record.plan)
                // A previous "download and open" approval does not extend to another login.
                self.enqueueFile(plan, restoring: record.id)
                self.showsTransfers = true
            } catch { self.presentedError = ServerPresentedError(error) }
        }
    }

    func requestConnection(to server: Server?, credential: SSHCredential?, jumpHost: SFTPJumpHost? = nil, directory: String? = nil) {
        guard !transfers.isTerminating else { return }
        if let server {
            do { try SFTPJumpHost.validate(jumpHost, for: server) }
            catch { presentedError = ServerPresentedError(error); return }
            requestsRemotePane = true
            if selectedServer?.savedConnection(in: [server]) != nil, selectedJumpHost?.server.endpoint == jumpHost?.server.endpoint {
                if connectionState == .connected {
                    guard let directory else { return }
                    let destination = SSHWorkingDirectory.resolve(directory, home: remoteHome)
                    let changesDirectory = !destination.utf8.elementsEqual(remotePath.utf8)
                    guard changesDirectory || isRemoteLoading else { return }
                    // Supersede an earlier navigation before it can replace the displayed directory.
                    let requestID = beginRemoteRequest()
                    Task { await loadRemote(destination, clearSelection: changesDirectory, requestID: requestID) }
                    return
                }
                if connectionState == .connecting || pendingTrust != nil {
                    if let directory { requestedDirectory = directory }
                    return
                }
            }
        }
        let generation = connectionGeneration
        editor.checkBeforeLeaving { [weak self] in
            guard let self, generation == self.connectionGeneration, !self.transfers.isTerminating else { return }
            if self.hasPendingWork {
                self.showsTransfers = true
                self.pendingConnectionChange = ConnectionChange(server: server, credential: credential, jumpHost: jumpHost, directory: directory,
                                                                generation: generation, edits: self.editor.pendingEdits(connectedOnly: true))
                return
            }
            self.selectServer(server, credential: credential, jumpHost: jumpHost, directory: directory)
        }
    }

    func confirmConnectionChange(_ request: ConnectionChange) {
        guard connectionGeneration == request.generation, !transfers.isTerminating else { return }
        pendingConnectionChange = nil
        editor.checkBeforeLeaving { [weak self] in
            guard let self, self.connectionGeneration == request.generation, !self.transfers.isTerminating else { return }
            let edits = self.editor.pendingEdits(connectedOnly: true)
            guard edits.isSubset(of: request.edits) else {
                var updated = request
                updated.edits = edits
                self.pendingConnectionChange = updated
                return
            }
            self.selectServer(request.server, credential: request.credential, jumpHost: request.jumpHost, directory: request.directory)
        }
    }

    private func selectServer(_ server: Server?, credential: SSHCredential?, jumpHost: SFTPJumpHost?, directory: String?) {
        guard let server else { disconnect(); return }
        disconnect()
        let generation = connectionGeneration
        let service = serviceFactory(String(generation.uuidString.prefix(8)), jumpHost)
        remoteService = service
        selectedJumpHost = jumpHost
        selectedServer = server
        requestedDirectory = directory
        connectionState = .connecting
        Task {
            guard generation == connectionGeneration else { return }
            do {
                let home = try await service.connect(server: server, credential: credential)
                guard generation == connectionGeneration else { service.disconnect(); return }
                remoteHome = home.hasPrefix("/") ? home : nil
                connectionState = .connected
                remotePath = home
                restoreTransfers(generation: generation)
                let destination = requestedDirectory.map { SSHWorkingDirectory.resolve($0, home: remoteHome) }
                    ?? defaults.string(forKey: "remoteFiles.lastRemotePath.\(server.id)") ?? home
                requestedDirectory = nil
                await loadRemote(destination, clearSelection: true, fallback: home)
            } catch RemoteFileError.hostNotTrusted(let trust) {
                guard generation == connectionGeneration else { return }
                pendingTrust = trust; connectionState = .disconnected
            } catch RemoteFileError.hostKeyChanged(let trust) {
                guard generation == connectionGeneration else { return }
                pendingTrust = trust; connectionState = .failed("Host Key 已改变")
            } catch {
                service.disconnect()
                guard generation == connectionGeneration else { return }
                connectionState = .failed(error.localizedDescription); presentedError = ServerPresentedError(error)
            }
        }
    }

    var sshDirectory: SSHWorkingDirectory? {
        guard connectionState == .connected, !isRemoteLoading, remotePath.hasPrefix("/") else { return nil }
        return SSHWorkingDirectory(path: remotePath, home: remoteHome)
    }

    var syncDraft: FileSyncDraftRequest? {
        guard connectionState == .connected, selectedJumpHost == nil, let selectedServerID else { return nil }
        if remotePath.hasPrefix("/") { return FileSyncDraftRequest(serverID: selectedServerID, remotePath: remotePath) }
        guard let remoteHome else { return nil }
        let absolute = remotePath == "." ? remoteHome : (remoteHome as NSString).appendingPathComponent(remotePath)
        return FileSyncDraftRequest(serverID: selectedServerID, remotePath: absolute)
    }

    func trustAndConnect(_ request: PendingHostTrust, server: Server, credential: SSHCredential?) {
        guard pendingTrust?.id == request.id, selectedServer?.savedConnection(in: [server]) != nil,
              serverManager.map({ currentServer(in: $0) != nil }) ?? true else { return }
        do {
            try remoteService.trust(request)
            pendingTrust = nil
            selectServer(server, credential: credential, jumpHost: selectedJumpHost, directory: requestedDirectory)
        }
        catch { presentedError = ServerPresentedError(error) }
    }

    func disconnect() {
        remoteHome = nil
        selectedServer = nil
        selectedJumpHost = nil
        requestedDirectory = nil
        pendingConnectionChange = nil
        pendingRemoteDeletion.removeAll()
        if fileNamePrompt?.isLocal == false { fileNamePrompt = nil }
        resetPendingTransfers()
        remoteRequestID = UUID()
        isRemoteLoading = false
        pendingTrust = nil
        connectionState = .disconnected
        remoteItems = []
        selectedRemoteIDs.removeAll()
    }

    func refreshLocal() {
        do {
            localItems = try localService.list(localPath, showsHiddenFiles: showsHiddenFiles)
            selectedLocalIDs.formIntersection(localItems.map(\.id))
            defaults.set(localPath, forKey: "remoteFiles.lastLocalPath")
        }
        catch { presentedError = ServerPresentedError(error) }
    }

    func refreshRemote() async {
        await loadRemote(remotePath, clearSelection: false)
    }

    func navigateLocal(to path: String) {
        let path = LocalFileService.absolutePath(path)
        do {
            let items = try localService.list(path, showsHiddenFiles: showsHiddenFiles)
            localPath = path
            localItems = items
            selectedLocalIDs.removeAll()
            defaults.set(path, forKey: "remoteFiles.lastLocalPath")
        } catch {
            presentedError = ServerPresentedError(error)
        }
    }

    func navigateRemote(to path: String) async {
        await loadRemote(path, clearSelection: true)
    }

    private func loadRemote(_ path: String, clearSelection: Bool, fallback: String? = nil, unavailablePath: String? = nil,
                            requestID: UUID? = nil) async {
        guard connectionState == .connected else { return }
        let requestID = requestID ?? beginRemoteRequest()
        guard remoteRequestID == requestID else { return }
        do {
            let path = try await remoteService.resolvedDirectory(path)
            guard remoteRequestID == requestID else { return }
            let items = try await remoteService.list(path, showsHiddenFiles: showsHiddenFiles)
            guard finishRemoteRequest(requestID) else { return }
            remotePath = path
            remoteItems = items
            if clearSelection { selectedRemoteIDs.removeAll() }
            else { selectedRemoteIDs.formIntersection(items.map(\.id)) }
            if let id = selectedServerID {
                defaults.set(path, forKey: "remoteFiles.lastRemotePath.\(id)")
            }
            if let unavailablePath {
                presentedError = ServerPresentedError("无法打开 \(unavailablePath)，已切换到 \(path)。上传前请确认目标目录。", title: "已打开服务器主目录")
            }
        } catch {
            guard finishRemoteRequest(requestID) else { return }
            if let fallback, fallback != path {
                await loadRemote(fallback, clearSelection: true, unavailablePath: path)
                return
            }
            // Keep the current directory visible when navigating to an unreadable path.
            presentedError = ServerPresentedError(error)
        }
    }

    // Coalesce a batch into one refresh. A user navigation always takes priority.
    private func refreshAfterUpload(_ transfer: FileTransfer) {
        guard transfer.state == .completed, transfer.direction == .upload,
              transfer.connectionGeneration == connectionGeneration else { return }
        scheduleRefresh(afterUploadTo: transfer.destination, generation: connectionGeneration)
    }

    private func scheduleRefresh(afterUploadTo path: String, generation: UUID) {
        let parent = (path as NSString).deletingLastPathComponent
        guard generation == connectionGeneration, remotePath == parent else { return }
        uploadRefresh?.cancel()
        uploadRefresh = Task { [weak self] in
            repeat {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard let self, self.connectionGeneration == generation, self.remotePath == parent else { return }
            } while self?.isRemoteLoading == true
            await self?.refreshRemote()
        }
    }

    func openLocal(_ item: FileItem) {
        if item.kind == .directory || (item.kind == .symbolicLink && localService.isDirectory(item.path)) { navigateLocal(to: item.path) }
        else { NSWorkspace.shared.open(URL(fileURLWithPath: item.path)) }
    }

    func openRemote(_ item: FileItem) {
        guard item.kind == .directory || item.kind == .symbolicLink else { return }
        Task { await navigateRemote(to: item.path) }
    }

    func edit(_ item: FileItem, in manager: ServerManager) {
        guard connectionState == .connected, let server = currentServer(in: manager) else { return }
        let generation = connectionGeneration
        editor.open(item, server: server, generation: generation, service: remoteService, isCurrent: { [weak self, weak manager] in
            guard let self, let manager else { return false }
            return generation == self.connectionGeneration && self.connectionState == .connected && self.currentServer(in: manager) != nil
        }, onUploaded: { [weak self] in
            self?.scheduleRefresh(afterUploadTo: item.path, generation: generation)
        })
    }

    func revealTransfer(_ transfer: FileTransfer) {
        guard transfer.state == .completed else { return }
        let path = transfer.destination
        if transfer.direction == .download {
            guard FileManager.default.fileExists(atPath: path) else {
                presentedError = ServerPresentedError("下载的项目已移动或删除。")
                return
            }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            return
        }
        Task {
            guard transfer.connectionGeneration == connectionGeneration, connectionState == .connected else { return }
            let parent = (path as NSString).deletingLastPathComponent
            await navigateRemote(to: parent)
            guard transfer.connectionGeneration == connectionGeneration, parent == remotePath, !isRemoteLoading else { return }
            guard let item = remoteItems.first(where: { $0.path == path }) else {
                presentedError = ServerPresentedError("未找到目标文件，请检查隐藏文件选项或刷新目录。")
                return
            }
            selectedRemoteIDs = [item.id]
            requestedRemoteFile = item.id
        }
    }

    func localUp() { let parent = (localPath as NSString).deletingLastPathComponent; guard !parent.isEmpty, parent != localPath else { return }; navigateLocal(to: parent) }
    func remoteUp() { let parent = (remotePath as NSString).deletingLastPathComponent; guard !parent.isEmpty, parent != remotePath else { return }; Task { await navigateRemote(to: parent) } }

    func upload(_ items: [FileItem]? = nil, to directory: String? = nil) {
        let values = items ?? selectedLocalItems
        guard !values.isEmpty, connectionState == .connected else { return }
        showsTransfers = true
        let target = directory ?? remotePath
        let generation = connectionGeneration
        Task { await prepareUploads(values, to: target, generation: generation) }
    }

    private func prepareUploads(_ items: [FileItem], to directory: String, generation: UUID, contents: Data? = nil) async {
        guard generation == connectionGeneration, canWriteRemote else { return }
        checkingUploads += items.count
        defer { if generation == connectionGeneration { checkingUploads -= items.count } }
        do {
            // Use one listing for the batch. The service rechecks the target before publishing.
            let current = try await remoteService.list(directory, showsHiddenFiles: true)
            guard generation == connectionGeneration, canWriteRemote else { return }
            let batchID = UUID()
            let byName = Dictionary(current.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            var reserved = reservedDestinations(for: .upload)
            for item in items {
                let destination = join(directory, item.name)
                let existing = byName[item.name]
                let occupied = !reserved.insert(destination).inserted
                if existing != nil || occupied {
                    queueConflict(PendingTransferConflict(batchID: batchID, direction: .upload, item: item, destination: destination,
                                                        existingSize: existing?.size ?? 0, existing: existing, isReserved: occupied, uploadContents: contents))
                } else {
                    enqueueUpload(item, destination: destination, contents: contents)
                }
            }
        } catch {
            if generation == connectionGeneration { presentedError = ServerPresentedError(error) }
        }
    }

    func download(_ items: [FileItem]? = nil, to directory: String? = nil, opensFile: Bool = false) {
        let values = items ?? selectedRemoteItems
        guard !values.isEmpty, connectionState == .connected else { return }
        showsTransfers = true
        let batchID = UUID()
        var reserved = reservedDestinations(for: .download)
        for item in values {
            let destination = URL(fileURLWithPath: directory ?? localPath).appending(path: item.name).path
            do {
                let existing = try localService.existingItem(at: destination)
                let occupied = !reserved.insert(destination).inserted
                if existing != nil || occupied {
                    queueConflict(PendingTransferConflict(batchID: batchID, direction: .download, item: item, destination: destination,
                                                        existingSize: existing?.size ?? 0, existing: existing, isReserved: occupied, opensFile: opensFile))
                } else {
                    enqueueDownload(item, destination: destination, opensFile: opensFile)
                }
            } catch { presentedError = ServerPresentedError(error) }
        }
    }

    func conflicts(inBatchOf conflict: PendingTransferConflict) -> [PendingTransferConflict] {
        [conflict] + conflictQueue.filter { $0.batchID == conflict.batchID && $0.direction == conflict.direction }
    }

    func resolveConflict(_ choice: TransferConflictChoice, applyToBatch: Bool = false, id: UUID? = nil) {
        guard let first = pendingConflict, id == nil || first.id == id else { return }
        let conflicts = applyToBatch ? conflicts(inBatchOf: first) : [first]
        guard choice != .replace || !conflicts.contains(where: \.isReserved) else { return }
        if applyToBatch { conflictQueue.removeAll { $0.batchID == first.batchID && $0.direction == first.direction } }
        pendingConflict = nil
        guard choice == .cancel || first.direction == .download || canWriteRemote else { return }
        switch choice {
        case .cancel: return
        case .replace:
            for conflict in conflicts {
                if conflict.direction == .upload {
                    enqueueUpload(conflict.item, destination: conflict.destination, replacing: conflict.existing, contents: conflict.uploadContents)
                } else {
                    enqueueDownload(conflict.item, destination: conflict.destination, replacing: conflict.existing, opensFile: conflict.opensFile)
                }
            }
        case .keepBoth:
            if first.direction == .upload {
                let generation = connectionGeneration
                checkingUploads += conflicts.count
                Task {
                    defer { if generation == connectionGeneration { checkingUploads -= conflicts.count } }
                    guard generation == connectionGeneration else { return }
                    do {
                        let parent = (first.destination as NSString).deletingLastPathComponent
                        let items = try await remoteService.list(parent, showsHiddenFiles: true)
                        guard generation == connectionGeneration, canWriteRemote else { return }
                        let paths = Set(items.map(\.path))
                        var reserved = reservedDestinations(for: .upload)
                        for conflict in conflicts {
                            let destination = try availablePath(for: conflict, reserving: &reserved, exists: paths.contains)
                            enqueueUpload(conflict.item, destination: destination, contents: conflict.uploadContents)
                        }
                    } catch { if generation == connectionGeneration { presentedError = ServerPresentedError(error) } }
                }
            } else {
                var reserved = reservedDestinations(for: .download)
                for conflict in conflicts {
                    do {
                        let destination = try availablePath(for: conflict, reserving: &reserved) { try localService.existingItem(at: $0) != nil }
                        enqueueDownload(conflict.item, destination: destination, opensFile: conflict.opensFile)
                    } catch { presentedError = ServerPresentedError(error) }
                }
            }
        }
    }

    func beginTrashBatch() { recentTrash.removeAll() }

    func restore(_ item: LocalTrashReceipt) throws {
        try localService.restore(item)
        recentTrash.removeAll { $0.id == item.id }
    }

    func delete(_ item: FileItem, local: Bool, generation: UUID) async throws {
        do {
            if local { recentTrash.append(try localService.moveToTrash(item)) }
            else {
                guard generation == connectionGeneration, canWriteRemote else { throw AppBatchSkip("\(item.name) · 原连接已断开或配置已更改") }
                try await remoteService.delete([item])
            }
        } catch let skip as AppBatchSkip { throw skip }
        catch { throw RemoteFileError.processFailed("\(item.name) · \(error.localizedDescription)") }
    }
    func toggleHidden() { showsHiddenFiles.toggle(); refreshLocal(); Task { await refreshRemote() } }

    func promptForNewDirectory(isLocal: Bool) { fileNamePrompt = FileNamePrompt(kind: .createDirectory, isLocal: isLocal, item: nil, name: "新建文件夹") }
    func promptForRename(_ item: FileItem, isLocal: Bool) { fileNamePrompt = FileNamePrompt(kind: .rename, isLocal: isLocal, item: item, name: item.name) }
    func applyFileNamePrompt(_ prompt: FileNamePrompt) {
        guard fileNamePrompt?.id == prompt.id, prompt.validationError == nil else { return }
        let name = prompt.name
        fileNamePrompt = nil
        if prompt.isLocal {
            do {
                if prompt.kind == .createDirectory { try localService.createDirectory(named: name, in: localPath) }
                else if let item = prompt.item { try localService.rename(item, to: name) }
                refreshLocal()
            } catch { presentedError = ServerPresentedError(error) }
        } else {
            let generation = connectionGeneration
            let directory = remotePath
            Task {
                guard generation == connectionGeneration, canWriteRemote else { return }
                do {
                    if prompt.kind == .createDirectory { try await remoteService.createDirectory(named: name, in: directory) }
                    else if let item = prompt.item { try await remoteService.rename(item, to: name) }
                    if generation == connectionGeneration, directory == remotePath { await refreshRemote() }
                } catch { if generation == connectionGeneration { presentedError = ServerPresentedError(error) } }
            }
        }
    }

    private func enqueueFile(_ plan: SFTPResumePlan, restoring id: UUID? = nil, opensFile: Bool = false) {
        let file = plan.snapshot
        let generation = connectionGeneration
        transfers.enqueue(direction: file.direction, source: file.source.path, destination: file.destination, totalBytes: file.source.size,
                          connectionGeneration: generation, serverName: selectedServer?.name, resumePlan: plan,
                          route: transferRoute, restoring: id) {
            await plan.progressSize()
        } operation: { [weak self] token in
            guard let self, generation == self.connectionGeneration else { throw CancellationError() }
            guard self.canWriteRemote else { throw RemoteFileError.processFailed("服务器配置已更改，请重新连接。") }
            token.publishWarning = try await plan.transfer(cancellation: token) {
                generation == self.connectionGeneration && self.canWriteRemote
            }
            if file.direction == .download, generation == self.connectionGeneration, !Task.isCancelled {
                self.downloadFinished(at: file.destination, opensFile: opensFile)
            }
        }
    }

    private func enqueueUpload(_ item: FileItem, destination: String, replacing existing: FileItem? = nil, contents: Data? = nil) {
        let service = remoteService
        if contents == nil, let plan = service.resumePlan(for: item, direction: .upload, destination: destination, replacing: existing) {
            enqueueFile(plan)
            return
        }
        let generation = connectionGeneration
        let isDirectory = item.kind == .directory
        var stagingPath: String?
        var estimate: (@MainActor () async -> Int64)?
        if isDirectory { estimate = { await LocalFileService.treeSize(at: URL(fileURLWithPath: item.path)) } }
        transfers.enqueue(direction: .upload, source: item.path, destination: destination, totalBytes: isDirectory ? 0 : item.size,
                          connectionGeneration: generation, serverName: selectedServer?.name, isDirectory: isDirectory, estimateTotalBytes: estimate) {
            guard let stagingPath else { return 0 }
            return await service.remoteSize(stagingPath)
        } operation: { [weak self] token in
            guard let self, generation == self.connectionGeneration else { throw CancellationError() }
            guard self.canWriteRemote else { throw RemoteFileError.processFailed("服务器配置已更改，请重新连接。") }
            let current = { @MainActor in generation == self.connectionGeneration && self.canWriteRemote }
            let uploadID = UUID()
            stagingPath = service.stagingPath(for: destination, uploadID: uploadID)
            if let contents {
                let snapshot = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: snapshot) }
                try contents.write(to: snapshot, options: .atomic)
                token.publishWarning = try await service.upload(localPath: snapshot.path, remotePath: destination, uploadID: uploadID,
                                                                replacing: existing, shouldPublish: current, cancellation: token)
            } else {
                token.publishWarning = try await service.upload(localPath: item.path, remotePath: destination, uploadID: uploadID,
                                                                replacing: existing, shouldPublish: current, cancellation: token)
            }
        }
    }

    private func enqueueDownload(_ item: FileItem, destination: String, replacing existing: FileItem? = nil, opensFile: Bool = false) {
        let generation = connectionGeneration
        let service = remoteService
        if let plan = service.resumePlan(for: item, direction: .download, destination: destination, replacing: existing) {
            enqueueFile(plan, opensFile: opensFile)
            return
        }
        let isDirectory = item.kind == .directory
        var payload: URL?
        var estimate: (@MainActor () async -> Int64)?
        if isDirectory { estimate = { await service.treeSize(item) } }
        transfers.enqueue(direction: .download, source: item.path, destination: destination, totalBytes: isDirectory ? 0 : item.size,
                          connectionGeneration: generation, serverName: selectedServer?.name, isDirectory: isDirectory, estimateTotalBytes: estimate) {
            guard let payload else { return 0 }
            return await LocalFileService.treeSize(at: payload)
        } operation: { [weak self] token in
            guard let self, generation == self.connectionGeneration else { throw CancellationError() }
            let target = LocalDownload(destination: destination)
            payload = target.payload
            try await service.download(remotePath: item.path, to: target, isDirectory: isDirectory, replacing: existing, cancellation: token)
            guard generation == self.connectionGeneration, !Task.isCancelled else { return }
            self.downloadFinished(at: destination, opensFile: opensFile)
        }
    }

    private func downloadFinished(at destination: String, opensFile: Bool) {
        let url = URL(fileURLWithPath: destination)
        if localPath == url.deletingLastPathComponent().path { refreshLocal() }
        if opensFile { NSWorkspace.shared.open(url) }
    }

    private func reservedDestinations(for direction: TransferDirection) -> Set<String> {
        let route = transferRoute
        return Set(transfers.transfers.lazy.filter {
            $0.direction == direction && (direction == .download || $0.connectionGeneration == self.connectionGeneration
                || (route != nil && self.transfers.record(for: $0.id)?.route == route))
                && ($0.canCancel || $0.isPublishing || $0.hasPartialData)
        }.map(\.destination))
    }

    private func availablePath(for conflict: PendingTransferConflict, reserving reserved: inout Set<String>,
                               exists: (String) throws -> Bool) throws -> String {
        let original = conflict.destination as NSString
        let ext = conflict.item.kind == .directory ? "" : original.pathExtension
        let stem = ext.isEmpty ? original.lastPathComponent : (original.deletingPathExtension as NSString).lastPathComponent
        for number in 2...9999 {
            let name = ext.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ext)"
            let candidate = join(original.deletingLastPathComponent, name)
            if !reserved.contains(candidate), try !exists(candidate) {
                reserved.insert(candidate)
                return candidate
            }
        }
        throw RemoteFileError.processFailed("无法为“\(conflict.item.name)”找到可用名称。请先重命名文件，再重试传输。")
    }

    private func beginRemoteRequest() -> UUID {
        let requestID = UUID()
        remoteRequestID = requestID
        isRemoteLoading = true
        return requestID
    }
    private func finishRemoteRequest(_ requestID: UUID) -> Bool {
        guard remoteRequestID == requestID else { return false }
        isRemoteLoading = false
        return true
    }
    private func join(_ parent: String, _ child: String) -> String { (parent as NSString).appendingPathComponent(child) }
}
