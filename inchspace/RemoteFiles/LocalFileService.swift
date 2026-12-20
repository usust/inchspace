import AppKit
import Foundation
import Darwin

struct LocalFileService: Sendable {
    private let manager = FileManager.default

    nonisolated init() {}

    static func absolutePath(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).path
    }

    func list(_ path: String, showsHiddenFiles: Bool) throws -> [FileItem] {
        // Do not force directory URL semantics here. A trailing slash prevents
        // Foundation from traversing some symbolic links that point to folders.
        let requestedURL = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
        let directoryURL = requestedURL.resolvingSymlinksInPath()
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .isHiddenKey]
        return try manager.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: Array(keys), options: showsHiddenFiles ? [] : [.skipsHiddenFiles])
            .map { itemURL in
                let values = try itemURL.resourceValues(forKeys: keys)
                let kind: FileItemKind = values.isSymbolicLink == true ? .symbolicLink : (values.isDirectory == true ? .directory : .file)
                let displayedURL = requestedURL.appending(path: itemURL.lastPathComponent)
                return FileItem(name: itemURL.lastPathComponent, path: displayedURL.path, kind: kind, size: Int64(values.fileSize ?? 0), modifiedAt: values.contentModificationDate)
            }
            .sorted(by: FileItem.defaultOrder)
    }

    nonisolated func item(at url: URL) throws -> FileItem {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
        let kind: FileItemKind = values.isSymbolicLink == true ? .symbolicLink : (values.isDirectory == true ? .directory : .file)
        return FileItem(name: url.lastPathComponent, path: url.path, kind: kind, size: Int64(values.fileSize ?? 0), modifiedAt: values.contentModificationDate)
    }

    nonisolated func existingItem(at path: String) throws -> FileItem? {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return try item(at: URL(fileURLWithPath: path))
    }

    @concurrent static func treeSize(at url: URL) async -> Int64 {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey, .isSymbolicLinkKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return 0 }
        if values.isDirectory != true { return Int64(values.fileSize ?? 0) }
        guard let entries = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys)) else { return 0 }
        var total: Int64 = 0
        while !Task.isCancelled, let item = entries.nextObject() as? URL {
            if let entry = try? item.resourceValues(forKeys: keys), entry.isDirectory != true, entry.isSymbolicLink != true {
                total += Int64(entry.fileSize ?? 0)
            }
        }
        return total
    }

    func isDirectory(_ path: String) -> Bool {
        var isDirectory = ObjCBool(false)
        return manager.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    func readSSHPublicKey(at url: URL) async throws -> Data {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let invalidKey = RemoteFileError.processFailed("请选择包含单个 OpenSSH 公钥的文件，例如 id_ed25519.pub。")
        let maximumSize = 64 * 1024
        guard url.isFileURL, !url.lastPathComponent.contains(where: \.isNewline),
              try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw invalidKey }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: maximumSize + 1), data.count <= maximumSize,
              let text = String(data: data, encoding: .utf8), !text.contains("\0") else { throw invalidKey }
        let lines = text.split(whereSeparator: \.isNewline)
        guard lines.count == 1 else { throw invalidKey }
        let fields = lines[0].split(maxSplits: 2, whereSeparator: \.isWhitespace)
        guard fields.count >= 2, Data(base64Encoded: String(fields[1])) != nil else { throw invalidKey }
        let result = try await OpenSSHProcess.run(executable: "/usr/bin/ssh-keygen", arguments: ["-l", "-f", "-"], input: Data("\(fields[0]) \(fields[1])\n".utf8))
        guard result.status == 0 else { throw invalidKey }
        return data
    }

    func createDirectory(named name: String, in path: String) throws {
        try manager.createDirectory(at: URL(fileURLWithPath: path).appending(path: name), withIntermediateDirectories: false)
    }

    func rename(_ item: FileItem, to name: String) throws {
        try manager.moveItem(atPath: item.path, toPath: URL(fileURLWithPath: item.path).deletingLastPathComponent().appending(path: name).path)
    }

    func moveToTrash(_ item: FileItem, move: (URL) throws -> URL = systemTrash) throws -> LocalTrashReceipt {
        let original = URL(fileURLWithPath: item.path)
        let parent = original.deletingLastPathComponent().resolvingSymlinksInPath()
        let parentID = try LocalFileIdentity(parent)
        let identity = try LocalFileIdentity(original)
        let trashed = try move(original)
        return LocalTrashReceipt(original: original, trashed: trashed, identity: identity, parentID: parentID)
    }

    nonisolated static func systemTrash(_ url: URL) throws -> URL {
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        guard let result else { throw AppBatchSkip("\(url.lastPathComponent) · 已移到废纸篓，系统未返回可撤销的位置。") }
        return result as URL
    }

    func restore(_ receipt: LocalTrashReceipt) throws {
        let name = receipt.original.lastPathComponent
        guard (try? LocalFileIdentity(receipt.trashed)) == receipt.identity else {
            throw RemoteFileError.processFailed("\(name) · 废纸篓中的原项目已移走或被替换。")
        }
        let parent = receipt.original.deletingLastPathComponent().resolvingSymlinksInPath()
        guard (try? LocalFileIdentity(parent)) == receipt.parentID else {
            throw RemoteFileError.processFailed("\(name) · 原文件夹已移走或被替换。")
        }
        guard renamex_np(receipt.trashed.path, receipt.original.path, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            let reason = code == EEXIST ? "原位置已有同名项目。" : NSError(domain: NSPOSIXErrorDomain, code: Int(code)).localizedDescription
            throw RemoteFileError.processFailed("\(name) · \(reason)")
        }
    }

    @MainActor func reveal(_ item: FileItem) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
    }
}

/// Keep the payload on the destination volume. Only remove a directory we created ourselves.
nonisolated struct LocalDownload: Sendable {
    let destination: URL
    let directory: URL
    var payload: URL { directory.appending(path: "payload") }

    init(destination path: String, stagingID: UUID = UUID()) {
        destination = URL(fileURLWithPath: path)
        directory = destination.deletingLastPathComponent().appending(path: ".inchspace-transfer-\(stagingID.uuidString)", directoryHint: .isDirectory)
    }

    func createStagingDirectory() throws {
        // Set the mode in the creation syscall. A subsequent chmod can fail on a volume that
        // accepted mkdir, leaving an untracked directory before the caller gets its identity.
        guard mkdir(directory.path, 0o700) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }

    struct Ownership: Codable, Equatable, Sendable {
        let directory: LocalFileIdentity
        let payload: LocalFileIdentity
    }

    private func openPrivateDirectory(_ identity: LocalFileIdentity, creating: Bool = false) throws -> Int32 {
        let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else {
            if errno == ELOOP || errno == ENOTDIR { throw SFTPResumeError.partialChanged }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var info = stat()
        guard fstat(folder, &info) == 0 else {
            let code = errno
            close(folder)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        guard LocalFileIdentity(info) == identity else {
            close(folder)
            throw SFTPResumeError.partialChanged
        }
        guard info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            close(folder)
            throw creating ? SFTPResumeError.privateStagingUnavailable : SFTPResumeError.partialChanged
        }
        return folder
    }

    // OpenSSH writes into an existing file in place. Create it exclusively so we can save its
    // identity before the first byte arrives, even if the app exits while get is running.
    func createPartial(inNewDirectory identity: LocalFileIdentity, permissions: String?) throws -> (Ownership, LocalTransferVersion) {
        do {
            // Some volumes silently ignore 0700. Check the effective permissions before creating
            // a payload, rather than weakening the ownership checks for existing checkpoints.
            let folder = try openPrivateDirectory(identity, creating: true)
            defer { close(folder) }
            // Match get's default creation mode, including the process umask. Never copy special bits.
            let rights = (permissions ?? "").dropFirst().prefix(9)
            let mode = rights.count == 9 ? rights.reduce(mode_t(0)) { ($0 << 1) | ("rwxst".contains($1) ? 1 : 0) } : 0
            let file = openat(folder, "payload", O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY | O_CLOEXEC, mode | 0o600)
            guard file >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            defer { close(file) }
            var info = stat()
            guard fstat(file, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            let owner = Ownership(directory: identity, payload: LocalFileIdentity(info))
            do {
                let version = try checkedPartial(in: folder, ownership: owner, maximumSize: 0, checkpoint: nil)
                return (owner, version)
            } catch {
                // A failed first check has no saved checkpoint. Only unlink the empty inode still
                // held by our O_EXCL descriptor, never a different file left at the same name.
                if fstatat(folder, "payload", &info, AT_SYMLINK_NOFOLLOW) == 0,
                   LocalFileIdentity(info) == owner.payload, info.st_mode & S_IFMT == S_IFREG,
                   info.st_nlink == 1, info.st_size == 0 { unlinkat(folder, "payload", 0) }
                if case SFTPResumeError.partialChanged = error { throw SFTPResumeError.privateStagingUnavailable }
                throw error
            }
        } catch {
            if (try? LocalFileIdentity(directory)) == identity { rmdir(directory.path) }
            throw error
        }
    }

    private func checkedPartial(in folder: Int32, ownership: Ownership, maximumSize: Int64,
                                checkpoint: LocalTransferVersion?) throws -> LocalTransferVersion {
        var info = stat()
        guard fstatat(folder, "payload", &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid(),
              info.st_size <= maximumSize, LocalFileIdentity(info) == ownership.payload else {
            throw SFTPResumeError.partialChanged
        }
        let current = LocalTransferVersion(info)
        guard checkpoint == nil || current == checkpoint else { throw SFTPResumeError.partialChanged }
        return current
    }

    func checkedPartial(_ ownership: Ownership, maximumSize: Int64,
                        checkpoint: LocalTransferVersion? = nil) throws -> LocalTransferVersion {
        let folder = try openPrivateDirectory(ownership.directory)
        defer { close(folder) }
        return try checkedPartial(in: folder, ownership: ownership, maximumSize: maximumSize, checkpoint: checkpoint)
    }

    // Only a missing directory or a missing payload in our own empty directory allows a fresh get.
    // Never recycle the old path, even when the original directory has disappeared.
    func existingPartial(_ ownership: Ownership, maximumSize: Int64,
                         checkpoint: LocalTransferVersion?) throws -> LocalTransferVersion? {
        do {
            return try checkedPartial(ownership, maximumSize: maximumSize, checkpoint: checkpoint)
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == ENOENT {
            var info = stat()
            guard lstat(directory.path, &info) == 0 else {
                if errno == ENOENT { return nil }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            guard LocalFileIdentity(info) == ownership.directory, rmdir(directory.path) == 0 else {
                throw SFTPResumeError.partialChanged
            }
            return nil
        }
    }

    @concurrent func partialSize(_ ownership: Ownership, maximumSize: Int64) async -> Int64 {
        (try? checkedPartial(ownership, maximumSize: maximumSize).size) ?? 0
    }

    func discardPartial(_ ownership: Ownership, maximumSize: Int64, checkpoint: LocalTransferVersion?) throws {
        let folder = try openPrivateDirectory(ownership.directory)
        defer { close(folder) }
        // A saved path is not deletion authority. Unlink only our verified file, through the
        // checked directory descriptor. An unrelated entry must never be removed recursively.
        guard try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["payload"] else {
            throw SFTPResumeError.partialChanged
        }
        _ = try checkedPartial(in: folder, ownership: ownership, maximumSize: maximumSize, checkpoint: checkpoint)
        guard unlinkat(folder, "payload", 0) == 0, try LocalFileIdentity(directory) == ownership.directory,
              rmdir(directory.path) == 0 else { throw SFTPResumeError.partialChanged }
    }

    func publish(replacing existing: FileItem?) throws {
        if let existing {
            guard try LocalFileService().existingItem(at: destination.path) == existing else {
                throw RemoteFileError.destinationChanged
            }
        }
        // SWAP also handles nonempty folders. The old item is now in our private staging directory.
        let flags = UInt32(existing == nil ? RENAME_EXCL : RENAME_SWAP)
        guard renamex_np(payload.path, destination.path, flags) == 0 else {
            let code = errno
            if code == EEXIST { throw RemoteFileError.destinationChanged }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
    }

    // Only a successful swap authorizes removal of the old destination. Offline cleanup must
    // never enter this path, since a restarted app cannot know whether the swap took place.
    @concurrent func cleanupPublished(_ owner: Ownership, replaced original: LocalFileIdentity?) async -> String? {
        do {
            guard try LocalFileIdentity(directory) == owner.directory else { throw SFTPResumeError.partialChanged }
            if let original {
                guard try LocalFileIdentity(payload) == original else { throw SFTPResumeError.partialChanged }
                try FileManager.default.removeItem(at: payload)
            }
            guard rmdir(directory.path) == 0 else { throw SFTPResumeError.partialChanged }
            return nil
        } catch { return "未能清理本地暂存目录，请检查 \(directory.path)。" }
    }
}

struct LocalTrashReceipt: Identifiable, Sendable {
    var id: String { trashed.path }
    let original: URL
    let trashed: URL
    fileprivate let identity: LocalFileIdentity
    fileprivate let parentID: LocalFileIdentity
}

nonisolated struct LocalFileIdentity: Codable, Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let birthSeconds: Int
    let birthNanoseconds: Int

    init(_ url: URL, followingLinks: Bool = false) throws {
        var info = stat()
        guard fstatat(AT_FDCWD, url.path, &info, followingLinks ? 0 : AT_SYMLINK_NOFOLLOW) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        self.init(info)
    }

    fileprivate init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
    }
}

/// The source or partial file may be replaced with another file of the same size or modification date.
nonisolated struct LocalTransferVersion: Codable, Equatable, Sendable {
    let size: Int64
    let identity: LocalFileIdentity
    private let changedSeconds: Int
    private let changedNanoseconds: Int

    init(_ path: String, staging: Bool = false) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard info.st_mode & S_IFMT == S_IFREG, !staging || info.st_nlink == 1 else {
            throw staging ? SFTPResumeError.partialChanged : SFTPResumeError.sourceChanged
        }
        self.init(info)
    }

    // A user-approved replacement can also be a directory or a symbolic link.
    init(destination path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        self.init(info)
    }

    fileprivate init(_ info: stat) {
        size = info.st_size
        identity = LocalFileIdentity(info)
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanoseconds = info.st_ctimespec.tv_nsec
    }
}

nonisolated extension FileItem {
    static func defaultOrder(_ lhs: FileItem, _ rhs: FileItem) -> Bool {
        if lhs.kind == .directory, rhs.kind != .directory { return true }
        if lhs.kind != .directory, rhs.kind == .directory { return false }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }
}
