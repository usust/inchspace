import AppKit
import Combine
import CryptoKit
import Darwin
import Observation
import UniformTypeIdentifiers

/// Each tab owns its edits. Monitoring must outlive the view when another tab is selected.
@MainActor
final class RemoteFileEditor: ObservableObject {
    private static var copiesRoot: URL {
        URL.applicationSupportDirectory.appending(path: "inchspace/RemoteFiles/Editing", directoryHint: .isDirectory)
    }

    fileprivate struct Connection {
        let generation: UUID
        let service: RemoteFileService
        let isCurrent: @MainActor () -> Bool
        let onUploaded: @MainActor () -> Void

        func check(_ token: CancellableProcess) throws {
            try token.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
        }
    }

    @Observable final class Document: Identifiable {
        let id = UUID()
        let item: FileItem
        let serverID: UUID
        let endpoint: String
        let url: URL
        fileprivate var connection: Connection?
        fileprivate var expected: FileItem?
        fileprivate var baseline: SHA256.Digest?
        fileprivate var localDigest: SHA256.Digest?
        fileprivate var version: LocalTransferVersion?
        fileprivate var token: CancellableProcess?
        fileprivate(set) var task: Task<Void, Never>?
        fileprivate(set) var publishing = false
        fileprivate(set) var pending = false
        fileprivate(set) var deferred = false
        fileprivate(set) var uploaded = false
        fileprivate(set) var matchedServer = false
        fileprivate(set) var message: String?
        fileprivate(set) var comparison: RemoteFileComparison?

        var hasCopy: Bool { baseline != nil }
        var disconnected: Bool { connection == nil }
        var canUpload: Bool { pending && localDigest != nil && task == nil && connection?.isCurrent() == true }

        fileprivate init(item: FileItem, server: Server, root: URL, connection: Connection) {
            self.item = item
            serverID = server.id
            expected = item
            endpoint = server.endpoint
            self.connection = connection
            let host = String(decoding: server.host.utf8.prefix(64), as: UTF8.self).replacingOccurrences(of: "/", with: "-")
            let name = String(decoding: item.name.utf8.prefix(180), as: UTF8.self)
            // A visible, plain-text filename also makes dotfiles recoverable in Finder.
            let visibleName = (name.hasPrefix(".") ? "编辑" : "") + name
            url = root.appending(component: "\(host) - \(id.uuidString)", directoryHint: .isDirectory)
                .appending(component: visibleName.lowercased().hasSuffix(".txt") ? visibleName : visibleName + ".txt")
        }
    }

    @Published private(set) var documents: [Document] = []
    @Published var selection: UUID?
    @Published private(set) var hasPendingChanges = false
    @Published private(set) var hasActiveTransfers = false
    @Published var review: RemoteFileComparison?
    @Published var pendingFinish: Document?
    var selected: Document? { documents.first { $0.id == selection } ?? documents.first }

    struct PendingEdit: Hashable {
        let id: UUID
        let digest: SHA256.Digest?
    }

    func pendingEdits(connectedOnly: Bool) -> Set<PendingEdit> {
        Set(documents.compactMap { document in
            guard document.pending, !connectedOnly || !document.disconnected else { return nil }
            return PendingEdit(id: document.id, digest: document.localDigest)
        })
    }

    private let root: URL
    private let openText: @MainActor (URL) async throws -> Void
    private var monitor: Task<Void, Never>?
    private var leaveCheck: UUID?

    init(root: URL? = nil, openText: (@MainActor (URL) async throws -> Void)? = nil) {
        self.root = root ?? Self.copiesRoot
        self.openText = openText ?? { url in
            let workspace = NSWorkspace.shared
            guard let app = workspace.urlForApplication(toOpen: UTType.plainText)
                    ?? workspace.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") else {
                throw RemoteFileError.processFailed("找不到可打开纯文本文件的编辑器。")
            }
            _ = try await workspace.open([url], withApplicationAt: app, configuration: .init())
        }
    }

    static func canEdit(_ item: FileItem) -> Bool {
        guard item.kind == .file, item.permissions?.first == "-", (0...Int64(EditSnapshot.limit)).contains(item.size) else { return false }
        let name = item.name.lowercased()
        let ext = (name as NSString).pathExtension
        if ext.isEmpty || name.hasPrefix(".env.") { return true }
        return ["conf", "cnf", "cfg", "config", "ini", "env", "properties", "service", "socket", "timer", "rules",
                "yaml", "yml", "toml", "json", "jsonc", "xml", "txt", "log", "md", "sh", "bash", "zsh"].contains(ext)
            || UTType(filenameExtension: ext)?.conforms(to: .text) == true
    }

    static func revealCopies() {
        try? FileManager.default.createDirectory(at: copiesRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        NSWorkspace.shared.open(copiesRoot)
    }

    func open(_ item: FileItem, server: Server, generation: UUID, service: RemoteFileService,
              isCurrent: @escaping @MainActor () -> Bool, onUploaded: @escaping @MainActor () -> Void) {
        guard Self.canEdit(item), isCurrent() else { return }
        if let old = documents.first(where: { $0.connection?.generation == generation && $0.item.path == item.path }) {
            selection = old.id
            if old.task != nil { return }
            if old.hasCopy { reopen(old); return }
            finish(old)
        }
        let connection = Connection(generation: generation, service: service, isCurrent: isCurrent, onUploaded: onUploaded)
        let document = Document(item: item, server: server, root: root, connection: connection)
        documents.append(document)
        selection = document.id
        start(document, connection: connection) { token in
            let folder = document.url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { if !document.hasCopy { try? FileManager.default.removeItem(at: folder) } }
            let (_, snapshot) = try await self.readRemote(document, connection, token)
            try connection.check(token)
            try snapshot.write(to: document.url)
            document.baseline = snapshot.digest
            document.localDigest = snapshot.digest
            document.version = try LocalTransferVersion(document.url.path, staging: true)
            self.startMonitoring()
            try await self.openText(document.url)
        }
    }

    func reopen(_ document: Document) {
        guard document.hasCopy else { return }
        Task {
            do {
                _ = try await EditSnapshot.read(document.url)
                try await openText(document.url)
            } catch { document.message = error.localizedDescription }
        }
    }

    func postpone(_ document: Document) {
        document.deferred = true
        if let next = documents.first(where: { $0.pending && !$0.deferred && !$0.disconnected }) { selection = next.id }
    }

    func requestFinish(_ document: Document) {
        checkBeforeLeaving { [weak self, weak document] in
            guard let self, let document, self.documents.contains(where: { $0 === document }), document.task == nil else { return }
            if document.pending { self.pendingFinish = document }
            else { self.finish(document) }
        }
    }

    /// An external editor may save again after this tab closes. Only remove our monitoring state.
    func finish(_ document: Document) {
        guard document.task == nil else { return }
        if pendingFinish === document { pendingFinish = nil }
        clearReview(document)
        document.connection = nil
        documents.removeAll { $0.id == document.id }
        if selection == document.id { selection = documents.first(where: \.pending)?.id ?? documents.first?.id }
        if documents.isEmpty { monitor?.cancel(); monitor = nil }
        updateFlags()
    }

    private func clearReview(_ document: Document) {
        if review?.documentID == document.id { review = nil }
        document.comparison = nil
    }

    func canReplace(_ comparison: RemoteFileComparison) -> Bool {
        guard let document = documents.first(where: { $0.id == comparison.documentID }) else { return false }
        return document.comparison?.id == comparison.id && document.localDigest == comparison.localDigest && document.canUpload
    }

    func replaceAfterReview(_ comparison: RemoteFileComparison) {
        guard canReplace(comparison), let document = documents.first(where: { $0.id == comparison.documentID }) else { return }
        review = nil
        upload(document, reviewed: comparison)
    }

    /// Preserve the remote snapshot beside the working copy. Never publish or replace a
    /// user-selected file as a side effect of saving either side of a comparison.
    func saveCopy(_ comparison: RemoteFileComparison, remote: Bool, to destination: URL) throws {
        guard documents.contains(where: { $0.id == comparison.documentID && $0.comparison?.id == comparison.id }) else {
            throw RemoteFileError.destinationChanged
        }
        let granted = destination.startAccessingSecurityScopedResource()
        defer { if granted { destination.stopAccessingSecurityScopedResource() } }
        guard destination.isFileURL else { throw CocoaError(.fileWriteUnsupportedScheme) }
        let staging = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                  appropriateFor: destination, create: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let temporary = staging.appending(path: "snapshot")
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw RemoteFileError.processFailed("无法另存副本。请选择可写位置和未使用的文件名。") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o600 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try file.write(contentsOf: remote ? comparison.remote : comparison.local)
        try file.close()
        guard renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw RemoteFileError.processFailed("无法另存副本。请选择可写位置和未使用的文件名。")
        }
    }

    func keepBoth(_ comparison: RemoteFileComparison) throws -> URL {
        guard let document = documents.first(where: { $0.id == comparison.documentID }) else { throw RemoteFileError.destinationChanged }
        let destination = document.url.deletingLastPathComponent().appending(component: "服务器版本-\(UUID().uuidString.prefix(8)).txt")
        try saveCopy(comparison, remote: true, to: destination)
        postpone(document)
        return destination
    }

    func upload(_ document: Document) {
        if let comparison = document.comparison { review = comparison; return }
        upload(document, reviewed: nil)
    }

    /// A second editor may have already published the exact approved bytes. Stop
    /// without a rename, including when this is discovered after staging the upload.
    private struct AlreadyCurrent: Error {
        let item: FileItem
        let digest: SHA256.Digest
    }

    private func upload(_ document: Document, reviewed: RemoteFileComparison?) {
        guard document.canUpload, let connection = document.connection, let confirmed = document.localDigest else { return }
        start(document, connection: connection) { token in
            // Freeze the exact version the user approved. The editor can keep saving to the working copy.
            let snapshot = try await EditSnapshot.read(document.url)
            guard confirmed == snapshot.digest else {
                throw RemoteFileError.processFailed("本地副本又有更改，请重新确认回传。")
            }
            let temporary = document.url.deletingLastPathComponent().appending(component: ".upload-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: temporary) }
            try snapshot.write(to: temporary)
            let (existing, remote) = try await self.readRemote(document, connection, token, allowChanged: true)
            try connection.check(token)
            if remote.digest == snapshot.digest { throw AlreadyCurrent(item: existing, digest: remote.digest) }
            // SFTP listings only give minute precision. Equal size and date do not imply equal content.
            let expected = reviewed?.item ?? document.expected
            let expectedDigest = reviewed?.remoteDigest ?? document.baseline
            guard remote.digest == expectedDigest && (expected == nil || existing == expected) else {
                try await self.compare(document, connection: connection, token: token, local: snapshot, remote: remote, item: existing)
                return
            }
            try connection.check(token)
            let warning = try await connection.service.upload(
                localPath: temporary.path, remotePath: existing.path, replacing: existing,
                preservePermissions: true, shouldPublish: connection.isCurrent,
                verifyReplacement: {
                    let (item, latest) = try await self.readRemote(document, connection, token, allowChanged: true)
                    try connection.check(token)
                    if latest.digest == snapshot.digest { throw AlreadyCurrent(item: item, digest: latest.digest) }
                    guard latest.digest == remote.digest, item == existing else {
                        try await self.compare(document, connection: connection, token: token, local: snapshot, remote: latest, item: item)
                        throw RemoteFileError.destinationChanged
                    }
                    // The comparison download publishes only to local scratch storage.
                    // The next publishing phase is the remote rename that must finish.
                    token.onPublishing = {
                        if reviewed != nil, (try? LocalTransferVersion(document.url.path, staging: true)) != snapshot.version {
                            throw RemoteFileError.processFailed("本地副本又有更改，请重新核对后回传。")
                        }
                        document.publishing = true
                        self.updateFlags()
                    }
                }, cancellation: token
            )
            self.clearReview(document)
            document.baseline = snapshot.digest
            document.pending = false
            document.deferred = false
            document.uploaded = true
            document.matchedServer = false
            document.message = warning
            document.expected = nil
            if !document.disconnected, connection.isCurrent() {
                connection.onUploaded()
                document.expected = try? await connection.service.existingItem(at: existing.path)
            }
        }
    }

    private func compare(_ document: Document, connection: Connection, token: CancellableProcess,
                         local: EditSnapshot, remote: EditSnapshot, item: FileItem) async throws {
        try connection.check(token)
        let difference = try await RemoteTextDifference.compare(remote: remote.bytes, local: local.bytes)
        try connection.check(token)
        let comparison = RemoteFileComparison(documentID: document.id, item: item, local: local.bytes, remote: remote.bytes,
                                              localDigest: local.digest, remoteDigest: remote.digest, difference: difference)
        document.comparison = comparison
        document.message = "服务器文件已变化。请核对差异后再决定是否回传。"
        if review == nil { review = comparison }
    }

    @discardableResult
    func disconnect() -> [Task<Void, Never>] {
        leaveCheck = nil
        var jobs: [Task<Void, Never>] = []
        for document in documents where !document.disconnected {
            clearReview(document)
            document.connection = nil
            if let task = document.task {
                if !document.publishing { document.token?.cancel(); task.cancel() }
                jobs.append(task)
            }
        }
        updateFlags()
        return jobs
    }

    /// Most closes are synchronous. When a copy exists, do not rely on a one-second
    /// poll to see the last atomic save. A newer request supersedes an older check.
    func checkBeforeLeaving(_ proceed: @escaping @MainActor () -> Void) {
        leaveCheck = nil
        guard documents.contains(where: \.hasCopy) else { proceed(); return }
        let request = UUID()
        leaveCheck = request
        Task { [weak self] in
            guard let self else { return }
            await checkForChanges()
            guard leaveCheck == request else { return }
            leaveCheck = nil
            proceed()
        }
    }

    private func readRemote(_ document: Document, _ connection: Connection, _ token: CancellableProcess,
                            allowChanged: Bool = false) async throws -> (FileItem, EditSnapshot) {
        try connection.check(token)
        guard let current = try await connection.service.existingItem(at: document.item.path), Self.canEdit(current),
              allowChanged || document.expected == nil || document.expected == current else { throw RemoteFileError.destinationChanged }
        try connection.check(token)
        let url = document.url.deletingLastPathComponent().appending(component: ".download-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try await connection.service.download(remotePath: current.path, to: LocalDownload(destination: url.path), isDirectory: false, cancellation: token)
        let snapshot = try await EditSnapshot.read(url)
        guard snapshot.bytes.count == current.size else { throw RemoteFileError.destinationChanged }
        return (current, snapshot)
    }

    private func start(_ document: Document, connection: Connection, operation: @escaping @MainActor (CancellableProcess) async throws -> Void) {
        let token = CancellableProcess()
        document.token = token
        document.message = nil
        document.task = Task {
            do {
                try connection.check(token)
                try await operation(token)
            } catch let match as AlreadyCurrent {
                self.clearReview(document)
                document.baseline = match.digest
                document.expected = match.item
                document.pending = false
                document.deferred = false
                document.uploaded = false
                document.matchedServer = true
                document.message = nil
            } catch is CancellationError {
                document.message = "原连接已失效，已停止传输。"
            } catch RemoteFileError.destinationChanged {
                document.message = document.comparison == nil ? "服务器上的文件已更改或移走。请重新打开并核对内容。" : "服务器文件已变化。请重新核对差异。"
            } catch {
                document.message = error.localizedDescription
            }
            token.onPublishing = nil
            document.token = nil
            document.publishing = false
            document.task = nil
            await self.checkForChanges()
            self.updateFlags()
        }
        updateFlags()
    }

    private func updateFlags() {
        let pending = documents.contains(where: \.pending)
        let active = documents.contains { !$0.disconnected && $0.task != nil && !$0.publishing }
        if hasPendingChanges != pending { hasPendingChanges = pending }
        if hasActiveTransfers != active { hasActiveTransfers = active }
    }

    private func startMonitoring() {
        guard monitor == nil else { return }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self else { return }
                await self.checkForChanges()
            }
        }
    }

    /// Check inode and ctime as most editors save atomically by replacing the file.
    func checkForChanges() async {
        for document in documents where document.hasCopy && document.task == nil {
            let version = try? LocalTransferVersion(document.url.path, staging: true)
            guard version != document.version else { continue }
            let previous = document.version
            do {
                let snapshot = try await EditSnapshot.read(document.url)
                guard document.version == previous, document.task == nil else { continue }
                document.version = snapshot.version
                guard document.localDigest != snapshot.digest else { continue }
                document.localDigest = snapshot.digest
                document.pending = snapshot.digest != document.baseline
                document.message = document.comparison != nil && document.pending ? "本地副本又有更改，请重新核对后回传。" : nil
            } catch {
                guard document.version == previous, document.task == nil else { continue }
                document.version = version
                document.localDigest = nil
                document.pending = true
                document.message = error.localizedDescription
            }
            clearReview(document)
            document.deferred = false
            if document.pending, selected?.pending != true || selected?.deferred == true { selection = document.id }
            updateFlags()
        }
    }
}

nonisolated private struct EditSnapshot {
    static let limit = 4 * 1024 * 1024
    let version: LocalTransferVersion
    let bytes: Data
    let digest: SHA256.Digest

    @concurrent static func read(_ url: URL) async throws -> Self {
        let invalid = RemoteFileError.processFailed("仅支持不超过 4 MiB 的 UTF-8 纯文本文件。")
        let unavailable = RemoteFileError.processFailed("无法读取本地副本，请检查文件是否被移走或替换。")
        guard let version = try? LocalTransferVersion(url.path, staging: true) else { throw unavailable }
        guard version.size <= limit else { throw invalid }
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw unavailable }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: limit + 1) ?? Data()
        guard bytes.count == version.size, (try? LocalTransferVersion(url.path, staging: true)) == version else { throw unavailable }
        guard bytes.count <= limit, !bytes.contains(0), String(data: bytes, encoding: .utf8) != nil else { throw invalid }
        return Self(version: version, bytes: bytes, digest: SHA256.hash(data: bytes))
    }

    func write(to url: URL) throws {
        try bytes.write(to: url, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
