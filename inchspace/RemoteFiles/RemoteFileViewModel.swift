import AppKit
import Combine
import Foundation

@MainActor
final class RemoteFileViewModel: ObservableObject {
    @Published var localPath: String
    @Published var remotePath = "."
    @Published var localItems: [FileItem] = []
    @Published var remoteItems: [FileItem] = []
    @Published var selectedLocalIDs: Set<String> = []
    @Published var selectedRemoteIDs: Set<String> = []
    @Published var selectedServerID: UUID?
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
    @Published private(set) var isRemoteLoading = false
    let transfers = TransferManager()

    private let localService = LocalFileService()
    private var remoteService = RemoteFileService()
    private let defaults = UserDefaults.standard
    private var remoteHome: String?
    private var remoteRequestID = UUID()
    private(set) var connectionGeneration = UUID()
    private var conflictQueue: [PendingTransferConflict] = []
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
        pendingConflict = nil
        conflictSheetActive = false
        presentNextConflict()
    }

    private func resetPendingTransfers() {
        connectionGeneration = UUID()
        conflictQueue.removeAll()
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
            await prepareUpload(item, to: directory, generation: generation, contents: data)
        } catch {
            if generation == connectionGeneration { presentedError = ServerPresentedError(error) }
        }
    }

    init() {
        localPath = UserDefaults.standard.string(forKey: "remoteFiles.lastLocalPath") ?? FileManager.default.homeDirectoryForCurrentUser.path
        refreshLocal()
    }

    var selectedLocalItems: [FileItem] { localItems.filter { selectedLocalIDs.contains($0.id) } }
    var selectedRemoteItems: [FileItem] { remoteItems.filter { selectedRemoteIDs.contains($0.id) } }

    func selectServer(_ server: Server?, credential: SSHCredential?) {
        guard let server else { disconnect(); return }
        disconnect()
        let generation = connectionGeneration
        let service = RemoteFileService(controlSuffix: String(generation.uuidString.prefix(8)))
        remoteService = service
        selectedServerID = server.id
        connectionState = .connecting
        Task {
            do {
                let home = try await service.connect(server: server, credential: credential)
                guard generation == connectionGeneration else { service.disconnect(); return }
                remoteHome = home.hasPrefix("/") ? home : nil
                connectionState = .connected
                remotePath = defaults.string(forKey: "remoteFiles.lastRemotePath.\(server.id)") ?? home
                await refreshRemote()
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

    var syncDraft: FileSyncDraftRequest? {
        guard connectionState == .connected, let selectedServerID else { return nil }
        if remotePath.hasPrefix("/") { return FileSyncDraftRequest(serverID: selectedServerID, remotePath: remotePath) }
        guard let remoteHome else { return nil }
        let absolute = remotePath == "." ? remoteHome : (remoteHome as NSString).appendingPathComponent(remotePath)
        return FileSyncDraftRequest(serverID: selectedServerID, remotePath: absolute)
    }

    func trustAndConnect(_ request: PendingHostTrust, server: Server, credential: SSHCredential?) {
        do { try remoteService.trust(request); pendingTrust = nil; selectServer(server, credential: credential) }
        catch { presentedError = ServerPresentedError(error) }
    }

    func disconnect() {
        remoteHome = nil
        resetPendingTransfers()
        remoteRequestID = UUID()
        isRemoteLoading = false
        remoteService.disconnect()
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
        guard connectionState == .connected else { return }
        let path = remotePath
        let requestID = beginRemoteRequest()
        do {
            let items = try await remoteService.list(path, showsHiddenFiles: showsHiddenFiles)
            guard finishRemoteRequest(requestID) else { return }
            remoteItems = items
            selectedRemoteIDs.formIntersection(remoteItems.map(\.id))
            if let id = selectedServerID { defaults.set(path, forKey: "remoteFiles.lastRemotePath.\(id)") }
        } catch {
            guard finishRemoteRequest(requestID) else { return }
            presentedError = ServerPresentedError(error)
        }
    }

    func navigateLocal(to path: String) {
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
        guard connectionState == .connected else { return }
        let requestID = beginRemoteRequest()
        do {
            let items = try await remoteService.list(path, showsHiddenFiles: showsHiddenFiles)
            guard finishRemoteRequest(requestID) else { return }
            remotePath = path
            remoteItems = items
            selectedRemoteIDs.removeAll()
            if let id = selectedServerID {
                defaults.set(path, forKey: "remoteFiles.lastRemotePath.\(id)")
            }
        } catch {
            guard finishRemoteRequest(requestID) else { return }
            // Keep the current directory and its contents when the destination
            // is a file, is missing, or cannot be read by this account.
            presentedError = ServerPresentedError(error)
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

    func localUp() { let parent = (localPath as NSString).deletingLastPathComponent; guard !parent.isEmpty, parent != localPath else { return }; navigateLocal(to: parent) }
    func remoteUp() { let parent = (remotePath as NSString).deletingLastPathComponent; guard !parent.isEmpty, parent != remotePath else { return }; Task { await navigateRemote(to: parent) } }

    func upload(_ items: [FileItem]? = nil, to directory: String? = nil) {
        let values = items ?? selectedLocalItems
        guard !values.isEmpty, connectionState == .connected else { return }
        showsTransfers = true
        let target = directory ?? remotePath
        let generation = connectionGeneration
        Task {
            for item in values {
                guard generation == connectionGeneration, connectionState == .connected else { return }
                await prepareUpload(item, to: target, generation: generation)
            }
        }
    }

    private func prepareUpload(_ item: FileItem, to directory: String, generation: UUID, contents: Data? = nil) async {
        let destination = join(directory, item.name)
        do {
            let existing = try await remoteService.existingItem(at: destination)
            guard generation == connectionGeneration else { return }
            if let existing {
                queueConflict(PendingTransferConflict(direction: .upload, item: item, destination: destination, existingSize: existing.size, uploadContents: contents))
            } else {
                enqueueUpload(item, destination: destination, contents: contents)
            }
        } catch {
            if generation == connectionGeneration { presentedError = ServerPresentedError(error) }
        }
    }

    func download(_ items: [FileItem]? = nil, opensFile: Bool = false) {
        let values = items ?? selectedRemoteItems
        guard !values.isEmpty, connectionState == .connected else { return }
        showsTransfers = true
        for item in values {
            let destination = URL(fileURLWithPath: localPath).appending(path: item.name).path
            if FileManager.default.fileExists(atPath: destination) {
                let size = Self.localTreeSizeStatic(destination)
                queueConflict(PendingTransferConflict(direction: .download, item: item, destination: destination, existingSize: size, opensFile: opensFile))
            } else {
                if item.kind == .directory {
                    Task { enqueueDownload(item, destination: destination, totalBytes: await remoteService.treeSize(item)) }
                } else {
                    enqueueDownload(item, destination: destination, totalBytes: item.size, opensFile: opensFile)
                }
            }
        }
    }

    func resolveConflict(_ choice: TransferConflictChoice) {
        guard let conflict = pendingConflict else { return }
        pendingConflict = nil
        let generation = connectionGeneration
        switch choice {
        case .cancel: return
        case .replace:
            if conflict.direction == .upload {
                if let contents = conflict.uploadContents {
                    // Publish the staged key with SFTP rename so a failed transfer preserves the original.
                    enqueueUpload(conflict.item, destination: conflict.destination, contents: contents)
                    return
                }
                Task {
                    guard generation == connectionGeneration else { return }
                    do {
                        try await remoteService.delete([FileItem(name: conflict.item.name, path: conflict.destination, kind: conflict.item.kind)])
                        guard generation == connectionGeneration else { return }
                        enqueueUpload(conflict.item, destination: conflict.destination, contents: conflict.uploadContents)
                    } catch { if generation == connectionGeneration { presentedError = ServerPresentedError(error) } }
                }
            }
            else {
                try? FileManager.default.removeItem(atPath: conflict.destination)
                Task {
                    let size = await remoteService.treeSize(conflict.item)
                    guard generation == connectionGeneration else { return }
                    enqueueDownload(conflict.item, destination: conflict.destination, totalBytes: size, opensFile: conflict.opensFile)
                }
            }
        case .keepBoth:
            if conflict.direction == .upload {
                Task {
                    guard generation == connectionGeneration else { return }
                    let destination = await availableRemotePath(conflict.destination)
                    guard generation == connectionGeneration else { return }
                    enqueueUpload(conflict.item, destination: destination, contents: conflict.uploadContents)
                }
            } else {
                let destination = availableLocalPath(conflict.destination)
                Task {
                    let size = await remoteService.treeSize(conflict.item)
                    guard generation == connectionGeneration else { return }
                    enqueueDownload(conflict.item, destination: destination, totalBytes: size, opensFile: conflict.opensFile)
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
                guard generation == connectionGeneration, connectionState == .connected else { throw AppBatchSkip("\(item.name) · 原连接已断开") }
                try await remoteService.delete([item])
            }
        } catch let skip as AppBatchSkip { throw skip }
        catch { throw RemoteFileError.processFailed("\(item.name) · \(error.localizedDescription)") }
    }
    func toggleHidden() { showsHiddenFiles.toggle(); refreshLocal(); Task { await refreshRemote() } }

    func promptForNewDirectory(isLocal: Bool) { fileNamePrompt = FileNamePrompt(kind: .createDirectory, isLocal: isLocal, item: nil, name: "新建文件夹") }
    func promptForRename(_ item: FileItem, isLocal: Bool) { fileNamePrompt = FileNamePrompt(kind: .rename, isLocal: isLocal, item: item, name: item.name) }
    func applyFileNamePrompt(_ prompt: FileNamePrompt) {
        let name = prompt.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/") else { presentedError = ServerPresentedError("名称不能为空或包含 /。"); return }
        fileNamePrompt = nil
        if prompt.isLocal {
            do {
                if prompt.kind == .createDirectory { try localService.createDirectory(named: name, in: localPath) }
                else if let item = prompt.item { try localService.rename(item, to: name) }
                refreshLocal()
            } catch { presentedError = ServerPresentedError(error) }
        } else {
            Task {
                do {
                    if prompt.kind == .createDirectory { try await remoteService.createDirectory(named: name, in: remotePath) }
                    else if let item = prompt.item { try await remoteService.rename(item, to: name) }
                    await refreshRemote()
                } catch { presentedError = ServerPresentedError(error) }
            }
        }
    }

    private func localTreeSize(_ path: String) -> Int64 { Self.localTreeSizeStatic(path) }
    private func enqueueUpload(_ item: FileItem, destination: String, contents: Data? = nil) {
        let service = remoteService
        let generation = connectionGeneration
        let uploadID = UUID()
        let total = contents == nil ? localTreeSize(item.path) : item.size
        transfers.enqueue(direction: .upload, source: item.path, destination: destination, totalBytes: total) { [weak self] in
            guard let self, generation == self.connectionGeneration else { return 0 }
            return await service.remoteSize(service.stagingPath(for: destination, uploadID: uploadID))
        } operation: { [weak self] token in
            guard let self, generation == self.connectionGeneration else { throw CancellationError() }
            if let contents {
                let snapshot = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: snapshot) }
                try contents.write(to: snapshot, options: .atomic)
                try await service.upload(localPath: snapshot.path, remotePath: destination, uploadID: uploadID, cancellation: token)
            } else {
                try await service.upload(localPath: item.path, remotePath: destination, uploadID: uploadID, cancellation: token)
            }
            if generation == self.connectionGeneration { await self.refreshRemote() }
        }
    }

    private func enqueueDownload(_ item: FileItem, destination: String, totalBytes: Int64, opensFile: Bool = false) {
        let generation = connectionGeneration
        let service = remoteService
        transfers.enqueue(direction: .download, source: item.path, destination: destination, totalBytes: totalBytes) {
            Self.localTreeSizeStatic(URL(fileURLWithPath: destination).deletingLastPathComponent().appending(path: ".\(URL(fileURLWithPath: destination).lastPathComponent).inchspace-transfer").path)
        } operation: { [weak self] token in
            guard let self, generation == self.connectionGeneration else { throw CancellationError() }
            try await service.download(remotePath: item.path, localPath: destination, isDirectory: item.kind == .directory, cancellation: token)
            self.refreshLocal()
            if opensFile, generation == self.connectionGeneration { NSWorkspace.shared.open(URL(fileURLWithPath: destination)) }
        }
    }

    private func availableRemotePath(_ original: String) async -> String {
        let url = URL(fileURLWithPath: original); let ext = url.pathExtension; let stem = ext.isEmpty ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent; let parent = (original as NSString).deletingLastPathComponent
        var number = 2
        while true { let name = ext.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ext)"; let candidate = join(parent, name); if !(await remoteService.exists(candidate)) { return candidate }; number += 1 }
    }

    private func availableLocalPath(_ original: String) -> String {
        let url = URL(fileURLWithPath: original); let ext = url.pathExtension; let stem = ext.isEmpty ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
        var number = 2
        while true { let name = ext.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ext)"; let candidate = url.deletingLastPathComponent().appending(path: name).path; if !FileManager.default.fileExists(atPath: candidate) { return candidate }; number += 1 }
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
    nonisolated private static func localTreeSizeStatic(_ path: String) -> Int64 {
        let url = URL(fileURLWithPath: path); let fm = FileManager.default
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]) else { return 0 }
        if values.isDirectory != true { return Int64(values.fileSize ?? 0) }
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let item as URL in enumerator { if let v = try? item.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]), v.isDirectory != true { total += Int64(v.fileSize ?? 0) } }
        return total
    }
    private func join(_ parent: String, _ child: String) -> String { parent == "/" ? "/\(child)" : "\(parent)/\(child)" }
}
