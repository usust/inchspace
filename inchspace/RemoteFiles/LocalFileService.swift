import AppKit
import Foundation
import Darwin

struct LocalFileService: Sendable {
    private let manager = FileManager.default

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

    func item(at url: URL) throws -> FileItem {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
        let kind: FileItemKind = values.isSymbolicLink == true ? .symbolicLink : (values.isDirectory == true ? .directory : .file)
        return FileItem(name: url.lastPathComponent, path: url.path, kind: kind, size: Int64(values.fileSize ?? 0), modifiedAt: values.contentModificationDate)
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

struct LocalTrashReceipt: Identifiable, Sendable {
    var id: String { trashed.path }
    let original: URL
    let trashed: URL
    fileprivate let identity: LocalFileIdentity
    fileprivate let parentID: LocalFileIdentity
}

private struct LocalFileIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let birthSeconds: Int
    let birthNanoseconds: Int

    init(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        device = info.st_dev
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
    }
}

nonisolated extension FileItem {
    static func defaultOrder(_ lhs: FileItem, _ rhs: FileItem) -> Bool {
        if lhs.kind == .directory, rhs.kind != .directory { return true }
        if lhs.kind != .directory, rhs.kind == .directory { return false }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }
}
