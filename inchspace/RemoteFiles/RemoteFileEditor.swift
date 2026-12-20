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
        fileprivate(set) var message: String?

        var hasCopy: Bool { baseline != nil }
        var disconnected: Bool { connection == nil }
        var canUpload: Bool { pending && localDigest != nil && task == nil && connection?.isCurrent() == true }

        fileprivate init(item: FileItem, server: Server, root: URL, connection: Connection) {
            self.item = item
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
    var selected: Document? { documents.first { $0.id == selection } ?? documents.first }

    private let root: URL
    private let openText: @MainActor (URL) async throws -> Void
    private var monitor: Task<Void, Never>?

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

    /// An external editor may save again after this tab closes. Only remove our monitoring state.
    func finish(_ document: Document) {
        guard document.task == nil else { return }
        document.connection = nil
        documents.removeAll { $0.id == document.id }
        if selection == document.id { selection = documents.first(where: \.pending)?.id ?? documents.first?.id }
        if documents.isEmpty { monitor?.cancel(); monitor = nil }
        updateFlags()
    }

    func upload(_ document: Document) {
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
            let (existing, remote) = try await self.readRemote(document, connection, token)
            // SFTP listings only give minute precision. Equal size and date do not imply equal content.
            guard remote.digest == document.baseline else { throw RemoteFileError.destinationChanged }
            try connection.check(token)
            token.onPublishing = {
                document.publishing = true
                self.updateFlags()
            }
            let warning = try await connection.service.upload(
                localPath: temporary.path, remotePath: existing.path, replacing: existing,
                preservePermissions: true, shouldPublish: connection.isCurrent, cancellation: token
            )
            document.baseline = snapshot.digest
            document.pending = false
            document.deferred = false
            document.uploaded = true
            document.message = warning
            document.expected = nil
            if !document.disconnected, connection.isCurrent() {
                connection.onUploaded()
                document.expected = try? await connection.service.existingItem(at: existing.path)
            }
        }
    }

    @discardableResult
    func disconnect() -> [Task<Void, Never>] {
        var jobs: [Task<Void, Never>] = []
        for document in documents where !document.disconnected {
            document.connection = nil
            if let task = document.task {
                if !document.publishing { document.token?.cancel(); task.cancel() }
                jobs.append(task)
            }
        }
        updateFlags()
        return jobs
    }

    private func readRemote(_ document: Document, _ connection: Connection, _ token: CancellableProcess) async throws -> (FileItem, EditSnapshot) {
        try connection.check(token)
        guard let current = try await connection.service.existingItem(at: document.item.path), Self.canEdit(current),
              document.expected == nil || document.expected == current else { throw RemoteFileError.destinationChanged }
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
            } catch is CancellationError {
                document.message = "原连接已失效，已停止传输。"
            } catch RemoteFileError.destinationChanged {
                document.message = "服务器上的文件已更改或移走。请结束本次编辑，重新打开并核对内容。"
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
                document.message = nil
            } catch {
                guard document.version == previous, document.task == nil else { continue }
                document.version = version
                document.localDigest = nil
                document.pending = true
                document.message = error.localizedDescription
            }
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
