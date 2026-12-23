import Darwin
import Foundation
import UniformTypeIdentifiers

/// Only directory descriptors are opened. File contents and link targets are never read.
nonisolated enum DirectoryScanner {
    typealias Side = DirectoryComparison.Side
    typealias Snapshots = DirectoryComparison.Snapshots

    struct Limits: Sendable {
        var items = 20_000
        var depth = 64
        var pathBytes = 16 << 20
    }

    @concurrent static func scan(_ folder: URL, limits: Limits = .init(),
                                 progress: @escaping @Sendable (Int) -> Void) async throws -> DirectoryComparison.Tree {
        try withRoot(folder, side: nil) { root in
            var scan = Scan(root: root, limits: limits, progress: progress)
            try scan.walk()
            let total = scan.items.count
            if total == 0 || !total.isMultiple(of: 128) { progress(total) }
            try scan.walk(verifying: true)
            try root.check()
            try Task.checkCancellation()
            return scan.items
        }
    }

    @concurrent static func scan(_ a: URL, _ b: URL, progress: @escaping @Sendable (Int) -> Void) async throws -> Snapshots {
        try await scan(a, b, limits: Limits(), progress: progress)
    }

    @concurrent static func scan(_ a: URL, _ b: URL, limits: Limits,
                                 progress: @escaping @Sendable (Int) -> Void) async throws -> Snapshots {
        try Task.checkCancellation()
        return try withRoot(a, side: .a) { left in
            try withRoot(b, side: .b) { right in
                guard !left.overlaps(right) else { throw Failure(.b, "请选择两个不同且不互相包含的本机文件夹。") }
                var first = Scan(root: left, limits: limits, progress: progress)
                try first.walk()
                var second = Scan(root: right, limits: limits, progress: progress, previous: first.items.count)
                try second.walk()
                let total = first.items.count + second.items.count
                if total == 0 || !total.isMultiple(of: 128) { progress(total) }

                // In-place file changes can leave their parent folder's mtime untouched.
                // Recheck every entry after both trees have been collected.
                try first.walk(verifying: true)
                try second.walk(verifying: true)
                try left.check()
                try right.check()
                try Task.checkCancellation()
                return Snapshots(a: first.items, b: second.items)
            }
        }
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?

        init(_ side: Side?, _ reason: String, path: Data = Data()) {
            guard let side else { errorDescription = reason; return }
            let label = path.isEmpty ? "" : "（\(DirectoryComparison.displayPath(path).prefix(120))）"
            errorDescription = "\(side.rawValue) 侧\(label) · \(reason)"
        }
    }

    private struct Stamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let mode: mode_t
        let flags: UInt32
        let size: Int64
        let modified: Int64
        let modifiedNS: Int
        let changed: Int64
        let changedNS: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            mode = info.st_mode
            flags = info.st_flags
            size = info.st_size
            modified = Int64(info.st_mtimespec.tv_sec)
            modifiedNS = info.st_mtimespec.tv_nsec
            changed = Int64(info.st_ctimespec.tv_sec)
            changedNS = info.st_ctimespec.tv_nsec
        }

        func matches(_ fd: Int32) -> Bool {
            var current = stat()
            return fstat(fd, &current) == 0 && Stamp(current) == self
        }
    }

    private struct Root {
        let side: Side?
        let fd: Int32
        let path: String
        let identity: Stamp
        let physicalPath: Data

        func overlaps(_ other: Root) -> Bool {
            if identity.device == other.identity.device && identity.inode == other.identity.inode { return true }
            return physicalPath.starts(with: other.physicalPath) || other.physicalPath.starts(with: physicalPath)
        }

        func check() throws {
            try Task.checkCancellation()
            var current = stat()
            guard identity.matches(fd), fstatat(AT_FDCWD, path, &current, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                  Stamp(current) == identity else { throw Failure(side, "所选文件夹已变化，请重新选择后再扫描。") }
        }
    }

    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC

    private static func withRoot<T>(_ url: URL, side: Side?, body: (Root) throws -> T) throws -> T {
        try Task.checkCancellation()
        let raw = url.path(percentEncoded: true)
        guard url.isFileURL, [nil, "", "localhost"].contains(url.host?.lowercased()),
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              raw.hasPrefix("/"), !raw.hasPrefix("//") else {
            throw Failure(side, "请选择本机文件夹。")
        }
        // Split before decoding so an escaped slash cannot change a path component.
        let parts = try raw.split(separator: "/").map { part in
            guard let name = part.removingPercentEncoding, name != ".", name != "..",
                  !name.utf8.contains(0), !name.utf8.contains(47) else { throw Failure(side, "请选择本机文件夹。") }
            return name
        }
        guard let first = parts.first, let last = parts.last else { throw Failure(side, "不能选择文件系统根目录。") }
        // These standard macOS aliases are the only permitted symlink spellings.
        let path = (["tmp", "var", "etc"].contains(first) ? "/private/" : "/") + parts.joined(separator: "/")
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var initial = stat()
        guard fstatat(AT_FDCWD, path, &initial, AT_SYMLINK_NOFOLLOW_ANY) == 0,
              initial.st_mode & S_IFMT == S_IFDIR else {
            throw Failure(side, "无法读取所选文件夹，请检查权限、位置以及路径中是否有符号链接。")
        }
        if let reason = skippedReason(name: last, info: initial, device: initial.st_dev) {
            throw Failure(side, "不能选择\(reason)，请改选本机普通文件夹。")
        }
        let fd = open(path, directoryFlags)
        guard fd >= 0 else { throw Failure(side, "无法打开所选文件夹，请检查读取权限。") }
        defer { close(fd) }
        var volume = statfs()
        guard fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw Failure(side, "只支持本机磁盘上的文件夹。")
        }
        // Use the kernel's actual spelling, including the Data-volume path behind a firmlink.
        var storage = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH_NOFIRMLINK, &storage) == 0, let length = storage.firstIndex(of: 0), length > 0 else {
            throw Failure(side, "无法核对文件夹的实际位置。")
        }
        var physical = storage.withUnsafeBytes { Data($0.prefix(length)) }
        if physical.last != 47 { physical.append(47) }
        let root = Root(side: side, fd: fd, path: path, identity: Stamp(initial), physicalPath: physical)
        try root.check()
        return try body(root)
    }

    static func skippedReason(name: String, info: stat, device: dev_t) -> String? {
        if info.st_dev != device { return "其他挂载卷" }
        if info.st_flags & UInt32(SF_DATALESS) != 0 { return "未下载的占位项" }
        switch info.st_mode & S_IFMT {
        case S_IFLNK: return "符号链接"
        case S_IFDIR:
            let ext = (name as NSString).pathExtension.lowercased()
            guard !ext.isEmpty, let type = UTType(filenameExtension: ext, conformingTo: .directory) else { return nil }
            return type.conforms(to: .package) || type.conforms(to: .bundle) ? "应用或文档包" : nil
        case S_IFREG: return name.hasPrefix(".") && name.hasSuffix(".icloud") ? "未下载的占位项" : nil
        default: return "特殊文件"
        }
    }

    /// Each open folder owns one directory stream. The stack unwinds on errors and cancellation, too.
    private final class Folder {
        let stream: UnsafeMutablePointer<DIR>
        let fd: Int32
        let name: String
        let path: Data
        let stamp: Stamp

        init(taking descriptor: Int32, side: Side?, name: String, path: Data, stamp: Stamp) throws {
            guard let stream = fdopendir(descriptor) else {
                close(descriptor)
                throw Failure(side, "文件夹不可读，请检查权限。", path: path)
            }
            self.stream = stream
            fd = dirfd(stream)
            self.name = name
            self.path = path
            self.stamp = stamp
            guard stamp.matches(fd) else { throw Failure(side, "文件夹已变化，请重新扫描。", path: path) }
            guard faccessat(fd, ".", R_OK | X_OK, AT_EACCESS) == 0 else {
                throw Failure(side, "没有读取或遍历文件夹的权限。", path: path)
            }
        }

        deinit { closedir(stream) }
    }

    private struct Scan {
        let root: Root
        let limits: Limits
        let progress: @Sendable (Int) -> Void
        var previous = 0
        var items: DirectoryComparison.Tree = [:]
        var stamps: [Data: Stamp] = [:]
        var bytes = 0

        mutating func walk(verifying: Bool = false) throws {
            try root.check()
            // Reopening '.' gives each pass a fresh directory stream and independent offset.
            let fd = openat(root.fd, ".", directoryFlags)
            guard fd >= 0 else { throw Failure(root.side, "无法读取所选文件夹。") }
            var stack = [try Folder(taking: fd, side: root.side, name: "", path: Data(), stamp: root.identity)]
            while let folder = stack.last {
                try Task.checkCancellation()
                errno = 0
                guard let entry = readdir(folder.stream) else {
                    if errno != 0 { throw Failure(root.side, "无法完整读取文件夹。", path: folder.path) }
                    stack.removeLast()
                    guard folder.stamp.matches(folder.fd) else { throw changed(folder.path) }
                    if let parent = stack.last {
                        var current = stat()
                        guard fstatat(parent.fd, folder.name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                              Stamp(current) == folder.stamp else { throw changed(folder.path) }
                    }
                    continue
                }
                guard let next = try record(entry, in: folder.fd, prefix: folder.path, depth: stack.count - 1, verifying: verifying) else { continue }
                try Task.checkCancellation()
                let child = openat(folder.fd, next.name, directoryFlags)
                guard child >= 0 else { throw Failure(root.side, "文件夹已变化或没有读取权限。", path: next.path) }
                stack.append(try Folder(taking: child, side: root.side, name: next.name, path: next.path, stamp: next.stamp))
            }
            if verifying, !stamps.isEmpty { throw changed(Data()) }
        }

        private func changed(_ path: Data) -> Failure {
            Failure(root.side, "扫描期间条目发生变化，请重新扫描。", path: path)
        }

        private mutating func record(_ entry: UnsafeMutablePointer<dirent>, in fd: Int32, prefix: Data,
                                     depth: Int, verifying: Bool) throws -> (name: String, path: Data, stamp: Stamp)? {
            let name = try DirectoryScanner.entryName(entry, side: root.side)
            if name == "." || name == ".." { return nil }
            guard depth < limits.depth else { throw Failure(root.side, "相对路径超过 \(limits.depth) 层。", path: prefix) }
            var path = prefix
            if !path.isEmpty { path.append(47) }
            path.append(contentsOf: name.utf8)
            if !verifying {
                guard items.count < limits.items else { throw Failure(root.side, "超过 \(limits.items) 项，请缩小范围。") }
                bytes += path.count
                guard bytes <= limits.pathBytes else { throw Failure(root.side, "相对路径累计超过 \(limits.pathBytes) 字节，请缩小范围。") }
            }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw Failure(root.side, "无法读取元数据，条目可能已变化或无访问权限。", path: path)
            }
            guard info.st_dev != root.identity.device || info.st_ino == entry.pointee.d_ino else { throw changed(path) }
            let stamp = Stamp(info)
            if verifying {
                guard stamps.removeValue(forKey: path) == stamp else { throw changed(path) }
            } else {
                guard stamps.updateValue(stamp, forKey: path) == nil else { throw changed(path) }
                if let reason = DirectoryScanner.skippedReason(name: name, info: info, device: root.identity.device) {
                    items[path] = .skipped(reason)
                } else if info.st_mode & S_IFMT == S_IFDIR {
                    items[path] = .directory
                } else {
                    items[path] = .file(bytes: stamp.size, seconds: stamp.modified, nanoseconds: stamp.modifiedNS)
                }
                let count = previous + items.count
                if count.isMultiple(of: 128) { progress(count) }
            }
            return items[path] == .directory ? (name, path, stamp) : nil
        }
    }

    private static func entryName(_ entry: UnsafeMutablePointer<dirent>, side: Side?) throws -> String {
        let length = Int(entry.pointee.d_namlen)
        guard let offset = MemoryLayout<dirent>.offset(of: \.d_name), length > 0,
              offset + length < Int(entry.pointee.d_reclen), length < Int(MAXPATHLEN) else {
            throw Failure(side, "目录项名称长度无效。")
        }
        let base = UnsafeRawPointer(entry).advanced(by: offset).assumingMemoryBound(to: UInt8.self)
        return try validatedName(UnsafeBufferPointer(start: base, count: length), side: side)
    }

    static func validatedName(_ bytes: UnsafeBufferPointer<UInt8>, side: Side?) throws -> String {
        guard !bytes.isEmpty, !bytes.contains(0), !bytes.contains(47), let name = String(validating: bytes, as: UTF8.self) else {
            throw Failure(side, "目录含无效的 UTF-8 文件名，无法精确扫描。")
        }
        return name
    }
}
