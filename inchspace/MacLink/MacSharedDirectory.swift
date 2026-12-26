import CryptoKit
import Darwin
import Foundation

/// A local grant. Only its id, name and access level may be advertised to the selected peer.
nonisolated struct MacSharedDirectory: Codable, Sendable, Equatable, Identifiable {
    let id: UUID
    let name: String
    let writable: Bool
    private let path: String
    private let bookmark: Data?
    private let identity: Identity

    private struct Identity: Codable, Equatable {
        let device: dev_t
        let inode: ino_t
        let created, nanos: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            created = info.st_birthtimespec.tv_sec
            nanos = info.st_birthtimespec.tv_nsec
        }
    }

    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK
    private static let unavailable = MacLinkError("共享文件夹已移动、不可访问或授权已失效，请在对方 Mac 上重新选择。")
    private static let changed = MacLinkError("文件或文件夹已变化或不可访问，请刷新后重试。")
    private static let invalid = MacLinkError("文件操作无效或超出共享范围。")
    private static let occupied = MacLinkError("目标名称已存在或不可写，请换一个名称或检查共享目录权限。")

    init(url: URL, writable: Bool) throws {
        let raw = url.path(percentEncoded: true)
        guard url.isFileURL, [nil, "", "localhost"].contains(url.host?.lowercased()), url.user == nil,
              url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              raw.hasPrefix("/"), !raw.hasPrefix("//") else { throw Self.invalid }
        let parts = try raw.split(separator: "/").map { part in
            guard let name = part.removingPercentEncoding, Self.validName(name) else { throw Self.invalid }
            return name
        }
        guard let first = parts.first, let last = parts.last else { throw Self.invalid }
        // Foundation shortens these system aliases. Open the physical path without following other links.
        path = (["var", "tmp", "etc"].contains(first) ? "/private/" : "/") + parts.joined(separator: "/")
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let fd = open(path, Self.directoryFlags)
        guard fd >= 0 else { throw Self.unavailable }
        defer { close(fd) }
        identity = try Self.checkRoot(fd)
        guard faccessat(fd, ".", R_OK | X_OK | (writable ? W_OK : 0), AT_EACCESS) == 0 else { throw Self.unavailable }
        id = UUID()
        name = last
        self.writable = writable
        // A non-sandboxed build may have ordinary filesystem access but no app-scoped bookmark facility.
        bookmark = try? url.bookmarkData(options: writable ? [.withSecurityScope] : [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                         includingResourceValuesForKeys: [.isDirectoryKey], relativeTo: nil)
    }

    static func validName(_ name: String) -> Bool {
        (1...255).contains(name.utf8.count) && name.utf8.first != 46 &&
            name.rangeOfCharacter(from: .controlCharacters.union(.newlines).union(CharacterSet(charactersIn: "/:\\"))) == nil
    }

    /// Compare the kernel path so alternate spellings of the Data volume cannot expose grants or mailboxes.
    private static func checkRoot(_ fd: Int32) throws -> Identity {
        var info = stat(), volume = statfs()
        var storage = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, visible(info),
              fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
              fcntl(fd, F_GETPATH_NOFIRMLINK, &storage) == 0, let path = String(validatingCString: storage) else {
            throw unavailable
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let reserved = [URL.applicationSupportDirectory.appending(path: "vip.lylab.inchspace/MacPeers"),
                        home.appending(path: "Library/Mobile Documents/com~apple~CloudDocs/寸空间互联")]
        guard !reserved.contains(where: { overlaps(path, $0.path) }) else {
            throw MacLinkError("请选择独立的普通文件夹，不能包含寸空间的设备配置或互联目录。")
        }
        return Identity(info)
    }

    static func overlaps(_ first: String, _ second: String) -> Bool {
        func components(_ path: String) -> ArraySlice<Substring> {
            let parts = path.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")).split(separator: "/")
            return parts.starts(with: ["system", "volumes", "data"]) ? parts.dropFirst(3) : parts[...]
        }
        let a = components(first), b = components(second)
        return a.starts(with: b) || b.starts(with: a)
    }

    /// Resolve only a validated descendant of this grant and hand its pinned
    /// directory descriptor to the chunk publication checks.
    private func withChunkFolder<Result>(_ folder: [String], _ body: (Int32) throws -> Result) throws -> Result {
        guard folder.count <= 64, folder.allSatisfy(Self.validName) else { throw Self.invalid }
        let location: URL
        if let bookmark {
            guard let url = try? SecurityScopedBookmarkService.resolve(bookmark) else { throw Self.unavailable }
            location = url
        } else { location = URL(fileURLWithPath: path, isDirectory: true) }
        let access = location.startAccessingSecurityScopedResource()
        defer { if access { location.stopAccessingSecurityScopedResource() } }
        var fd = open(path, Self.directoryFlags)
        guard fd >= 0 else { throw Self.unavailable }
        defer { close(fd) }
        guard try Self.checkRoot(fd) == identity else { throw Self.unavailable }
        for part in folder {
            let child = openat(fd, part, Self.directoryFlags)
            guard child >= 0 else { throw Self.changed }
            close(fd)
            fd = child
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_dev == identity.device, Self.visible(info) else { throw Self.changed }
        }
        let full = folder.isEmpty ? path : path + "/" + folder.joined(separator: "/")
        var root = stat(), current = stat(), opened = stat()
        guard fstatat(AT_FDCWD, path, &root, AT_SYMLINK_NOFOLLOW_ANY) == 0, Identity(root) == identity,
              fstatat(AT_FDCWD, full, &current, AT_SYMLINK_NOFOLLOW_ANY) == 0, fstat(fd, &opened) == 0,
              Identity(current) == Identity(opened), Self.visible(current) else { throw Self.changed }
        return try body(fd)
    }

    func chunkRecoveryState(_ chunk: MacFileChunk, path: [String],
                            name: String) throws -> MacChunkRecoveryState {
        guard MacSharedDirectory.validName(name) else { throw Self.invalid }
        _ = try chunk.size()
        return try withChunkFolder(path) { fd in
            try chunk.recoveryState(in: fd, name: name, shareID: id)
        }
    }

    @discardableResult
    func finishChunkPublication(_ chunk: MacFileChunk, path: [String], name: String) -> Bool {
        guard MacSharedDirectory.validName(name) else { return false }
        return (try? withChunkFolder(path) { fd in
            MacFileChunk.finishPublication(in: fd, name: name, shareID: id,
                                           total: chunk.total, digest: chunk.digest)
        }) == true
    }

    func perform(_ request: MacFileRequest) throws -> MacFileReply {
        try Task.checkCancellation()
        guard request.shareID == id, request.path.count <= 64, request.path.allSatisfy(Self.validName),
              request.chunk == nil || request.action == .upload || request.action == .download,
              request.name.map(Self.validName) != false else { throw Self.invalid }
        if !writable && request.mutating { throw MacLinkError("此共享文件夹仅允许读取。") }
        let location: URL
        if let bookmark {
            guard let url = try? SecurityScopedBookmarkService.resolve(bookmark) else { throw Self.unavailable }
            location = url
        } else { location = URL(fileURLWithPath: path, isDirectory: true) }
        let access = location.startAccessingSecurityScopedResource()
        defer { if access { location.stopAccessingSecurityScopedResource() } }
        let targetsItem = request.action == .download || request.action == .rename || request.action == .delete
        let folder = targetsItem ? request.path.dropLast() : request.path[...]
        var fd = open(path, Self.directoryFlags)
        guard fd >= 0 else { throw Self.unavailable }
        defer { close(fd) }
        guard try Self.checkRoot(fd) == identity else { throw Self.unavailable }
        for part in folder {
            let child = openat(fd, part, Self.directoryFlags)
            guard child >= 0 else { throw Self.changed }
            close(fd)
            fd = child
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_dev == identity.device, Self.visible(info) else { throw Self.changed }
        }
        // Holding a descriptor prevents following a replacement link. Check that the folder still lives in this grant too.
        func checkLocation() throws {
            try Task.checkCancellation()
            var root = stat(), current = stat(), opened = stat()
            let full = folder.isEmpty ? path : path + "/" + folder.joined(separator: "/")
            guard fstatat(AT_FDCWD, path, &root, AT_SYMLINK_NOFOLLOW_ANY) == 0, Identity(root) == identity,
                  fstatat(AT_FDCWD, full, &current, AT_SYMLINK_NOFOLLOW_ANY) == 0, fstat(fd, &opened) == 0,
                  Identity(current) == Identity(opened), Self.visible(current) else { throw Self.changed }
        }
        try checkLocation()
        switch request.action {
        case .list:
            let entries = try list(fd)
            try checkLocation()
            return MacFileReply(entries: entries)
        case .createFolder:
            guard folder.count < 64, let name = request.name else { throw Self.invalid }
            guard mkdirat(fd, name, 0o700) == 0 else { throw Self.occupied }
        case .upload:
            guard folder.count < 64, let name = request.name else { throw Self.invalid }
            if let chunk = request.chunk {
                let offset = try chunk.accept(request.data, checksum: request.checksum, in: fd, name: name,
                                              shareID: id, checkLocation: checkLocation)
                return MacFileReply(received: offset)
            }
            guard let data = request.data else { throw Self.invalid }
            try upload(data, to: fd, name: name, checkLocation: checkLocation)
        case .download:
            guard let name = request.path.last, let revision = request.revision else { throw Self.invalid }
            if let chunk = request.chunk {
                guard let item = entry(in: fd, name: name), !item.directory, item.revision == revision else { throw Self.changed }
                let source = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard source >= 0 else { throw Self.changed }
                defer { close(source) }
                let bytes = try MacFileChunk.read(source, version: revision, chunk: chunk)
                try checkLocation()
                guard entry(in: fd, name: name)?.revision == revision else { throw Self.changed }
                return MacFileReply(data: bytes, checksum: Data(SHA256.hash(data: bytes)))
            }
            let data = try download(from: fd, name: name, revision: revision)
            try checkLocation()
            return MacFileReply(data: data)
        case .rename, .delete:
            guard let name = request.path.last, let revision = request.revision else { throw Self.invalid }
            guard let item = entry(in: fd, name: name), item.revision == revision else { throw Self.changed }
            if request.action == .rename {
                guard let replacement = request.name, name != replacement else { throw Self.invalid }
                guard renameatx_np(fd, name, fd, replacement, UInt32(RENAME_EXCL)) == 0 else { throw Self.occupied }
            } else {
                guard unlinkat(fd, name, item.directory ? AT_REMOVEDIR : 0) == 0 else {
                    throw MacLinkError("无法删除，请检查写入权限。文件夹必须为空。")
                }
            }
        }
        return MacFileReply()
    }

    private static func visible(_ info: stat) -> Bool {
        info.st_flags & UInt32(UF_HIDDEN | SF_DATALESS) == 0
    }

    static func revision(_ info: stat) -> String {
        let stamp = "\(info.st_dev)/\(info.st_ino)/\(info.st_mode)/\(info.st_nlink)/\(info.st_size)" +
            "/\(info.st_mtimespec.tv_sec)/\(info.st_mtimespec.tv_nsec)/\(info.st_ctimespec.tv_sec)/\(info.st_ctimespec.tv_nsec)"
        return Data(SHA256.hash(data: Data(stamp.utf8))).base64EncodedString()
    }

    private func entry(in fd: Int32, name: String) -> MacFileEntry? {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_dev == identity.device, Self.visible(info) else { return nil }
        let directory = info.st_mode & S_IFMT == S_IFDIR
        guard directory || (info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 && info.st_size >= 0) else { return nil }
        let modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        return MacFileEntry(name: name, directory: directory, size: directory ? 0 : info.st_size, modified: modified, revision: Self.revision(info))
    }

    private func list(_ fd: Int32) throws -> [MacFileEntry] {
        let copy = openat(fd, ".", Self.directoryFlags)
        guard copy >= 0 else { throw Self.changed }
        guard let stream = fdopendir(copy) else { close(copy); throw Self.changed }
        defer { closedir(stream) }
        var entries = [MacFileEntry]()
        var visited = 0
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let record = readdir(stream) else {
                if errno != 0 { throw Self.changed }
                break
            }
            visited += 1
            guard visited <= 8192 else { throw MacLinkError("此文件夹的条目过多，请在对方 Mac 上整理后重试。") }
            let count = Int(record.pointee.d_namlen)
            guard let offset = MemoryLayout<dirent>.offset(of: \.d_name), offset + count < Int(record.pointee.d_reclen) else { continue }
            let bytes = UnsafeRawPointer(record).advanced(by: offset).assumingMemoryBound(to: UInt8.self)
            guard let name = String(validating: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self),
                  Self.validName(name), let item = entry(in: fd, name: name) else { continue }
            guard entries.count < 4096 else { throw MacLinkError("此文件夹超过 4096 项，请选择较小的共享目录。") }
            entries.append(item)
        }
        return entries.sorted {
            if $0.directory != $1.directory { return $0.directory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private func download(from fd: Int32, name: String, revision: String) throws -> Data {
        guard let item = entry(in: fd, name: name), !item.directory, item.revision == revision else { throw Self.changed }
        guard item.size <= MacFileRequest.maxBytes else { throw MacLinkError("文件超过单次传输大小限制。") }
        let source = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard source >= 0 else { throw Self.changed }
        defer { close(source) }
        var info = stat()
        guard fstat(source, &info) == 0, Self.revision(info) == revision, Self.visible(info) else { throw Self.changed }
        var data = Data(count: Int(item.size))
        try data.withUnsafeMutableBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                try Task.checkCancellation()
                let count = Darwin.read(source, buffer.baseAddress!.advanced(by: offset), min(buffer.count - offset, 1 << 20))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw Self.changed }
                offset += count
            }
        }
        guard fstat(source, &info) == 0, Self.revision(info) == revision,
              entry(in: fd, name: name)?.revision == revision else { throw Self.changed }
        return data
    }

    private func upload(_ data: Data, to fd: Int32, name: String, checkLocation: () throws -> Void) throws {
        guard data.count <= MacFileRequest.maxBytes else { throw MacLinkError("文件超过单次传输大小限制。") }
        let staging = ".inchspace-\(UUID().uuidString)"
        let output = openat(fd, staging, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw Self.occupied }
        var published = false
        defer {
            if !published { unlinkat(fd, staging, 0) }
            close(output)
        }
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                try Task.checkCancellation()
                let count = Darwin.write(output, buffer.baseAddress!.advanced(by: offset), min(buffer.count - offset, 1 << 20))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw MacLinkError("无法写入文件，请检查对方 Mac 的剩余空间。") }
                offset += count
            }
        }
        try checkLocation()
        var written = stat(), current = stat()
        guard fstat(output, &written) == 0, written.st_nlink == 1, written.st_size == data.count,
              fstatat(fd, staging, &current, AT_SYMLINK_NOFOLLOW) == 0, Self.revision(current) == Self.revision(written) else { throw Self.changed }
        guard renameatx_np(fd, staging, fd, name, UInt32(RENAME_EXCL)) == 0 else { throw Self.occupied }
        published = true
    }
}
