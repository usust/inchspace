import Darwin
import Foundation

nonisolated struct FileSyncHistoryPolicy: Codable, Equatable, Sendable {
    var days = 30
    var versions = 20
    var bytes: Int64 = 5_000_000_000
    var valid: Bool { (1...3650).contains(days) && (1...1000).contains(versions) && bytes > 0 }
}

nonisolated struct FileSyncVersion: Codable, Identifiable, Sendable, Equatable {
    struct Identity: Codable, Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let bytes: Int64
        let seconds: Int
        let nanos: Int
        init(_ info: stat) {
            device = info.st_dev; inode = info.st_ino; bytes = info.st_size
            seconds = info.st_ctimespec.tv_sec; nanos = info.st_ctimespec.tv_nsec
        }
    }
    struct Entry: Codable, Identifiable, Sendable, Equatable {
        let id: UUID
        let path: String
        let original: Identity
        let saved: Identity
        var deleted = false
        var bytes: Int64 { saved.bytes }
    }
    let id: UUID
    let taskID: UUID
    let name: String
    let date: Date
    let originalDirectory: String
    var complete = false
    var entries: [Entry]
    var bytes: Int64 { entries.reduce(0) { $0 + $1.bytes } }
}

/// File names from rsync output are for display only. Capture local regular files using
/// opaque names before starting the writer. macOS openrsync's --backup-dir can suppress
/// --delete-after. APFS clones keep the existing pull and exclusion semantics intact.
actor FileSyncHistory {
    nonisolated let root: URL
    private let files = FileManager.default
    private var active = Set<UUID>()
    typealias Version = FileSyncVersion
    private var unsafe: RemoteFileError { .processFailed("历史目录或文件已变化，无法安全操作。请检查路径、文件权限及符号链接。") }

    init(root: URL) { self.root = URL(fileURLWithPath: Self.normalized(root.path), isDirectory: true) }

    nonisolated private static func normalized(_ path: String) -> String {
        path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
    }

    nonisolated static func overlaps(_ first: String, _ second: String) -> Bool {
        func canonical(_ path: String) -> String {
            normalized(URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path)
                .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        }
        let a = canonical(first), b = canonical(second)
        return a == "/" || b == "/" || a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/")
    }

    private func folder(_ id: UUID) -> URL { root.appending(path: id.uuidString, directoryHint: .isDirectory) }
    private func manifest(_ id: UUID) -> URL { folder(id).appending(path: "version.json") }

    private func directory(_ url: URL, requirePrivate: Bool = true) throws -> Int32 {
        let fd = open(Self.normalized(url.path), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        var info = stat()
        guard fd >= 0, fstat(fd, &info) == 0,
              !requirePrivate || (info.st_uid == geteuid() && info.st_mode & 0o077 == 0) else {
            if fd >= 0 { close(fd) }
            throw unsafe
        }
        return fd
    }

    private func regular(_ fd: Int32, privateCopy: Bool = false) throws -> Version.Identity {
        var info = stat()
        guard fd >= 0, fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              !privateCopy || (info.st_uid == geteuid() && info.st_nlink == 1 && info.st_mode & 0o077 == 0) else { throw unsafe }
        return Version.Identity(info)
    }

    private func copy(_ input: Int32, into dir: Int32, as name: String, clone: Bool) throws -> Version.Identity {
        let cloned = clone && fclonefileat(input, dir, name, UInt32(CLONE_NOOWNERCOPY)) == 0
        let flags = (cloned ? O_RDONLY : O_EXCL | O_CREAT | O_WRONLY) | O_NOFOLLOW | O_CLOEXEC
        let output = openat(dir, name, flags, 0o600)
        guard output >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(output) }
        guard fchmod(output, 0o600) == 0,
              cloned || fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_DATA | COPYFILE_XATTR)) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        return try regular(output, privateCopy: true)
    }

    private func capture(_ url: URL, path: String, into dir: Int32) throws -> Version.Entry {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw unsafe }
        defer { close(fd) }
        let original = try regular(fd)
        let id = UUID()
        let saved = try copy(fd, into: dir, as: id.uuidString, clone: true)
        guard original.bytes == saved.bytes, try regular(fd) == original else { throw unsafe }
        return Version.Entry(id: id, path: path, original: original, saved: saved)
    }

    func begin(taskID: UUID, name: String, destination: URL, now: Date = .now) throws -> Version? {
        guard !Self.overlaps(root.path, destination.path) else { throw unsafe }
        let source = URL(fileURLWithPath: Self.normalized(destination.path), isDirectory: true)
        let sourceFD = try directory(source, requirePrivate: false)
        defer { close(sourceFD) }
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let rootFD = try directory(root)
        defer { close(rootFD) }
        let id = UUID()
        guard mkdirat(rootFD, id.uuidString, 0o700) == 0 else { throw unsafe }
        var prepared = false
        // No writer may run until the private manifest has been published.
        defer { if !prepared { try? files.removeItem(at: folder(id)) } }
        let dir = try directory(folder(id))
        defer { close(dir) }
        var problem: Error?
        guard let walker = files.enumerator(at: source, includingPropertiesForKeys: [], errorHandler: { _, error in
            problem = error; return false
        }) else { throw unsafe }
        var entries: [Version.Entry] = []
        let prefix = (source.path + "/").utf8
        for case let item as URL in walker {
            try Task.checkCancellation()
            var info = stat()
            guard item.path.utf8.starts(with: prefix), fstatat(AT_FDCWD, item.path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0 else { throw unsafe }
            if info.st_mode & S_IFMT == S_IFDIR { continue }
            guard info.st_mode & S_IFMT == S_IFREG else { throw unsafe }
            let path = String(decoding: item.path.utf8.dropFirst(prefix.count), as: UTF8.self)
            entries.append(try capture(item, path: path, into: dir))
        }
        if let problem { throw problem }
        guard !entries.isEmpty else { return nil }
        let version = Version(id: id, taskID: taskID, name: name, date: now, originalDirectory: source.path, entries: entries)
        try PrivateFile.writeAtomically(JSONEncoder().encode(version), to: manifest(id))
        prepared = true
        active.insert(id)
        return version
    }

    /// A crash leaves the original, complete pre-transfer manifest available for recovery.
    /// Never discard another revision after a failed/cancelled transfer or a bookkeeping error.
    func finish(_ pending: Version?, taskID: UUID, success: Bool, policy: FileSyncHistoryPolicy, now: Date = .now) throws -> String? {
        if var version = pending {
            guard active.remove(version.id) != nil, version.taskID == taskID else { throw unsafe }
            let dir = try directory(folder(version.id))
            defer { close(dir) }
            var unchanged: [UUID] = []
            version.entries = version.entries.compactMap { entry in
                var info = stat()
                let file = version.originalDirectory + "/" + entry.path
                let status = fstatat(AT_FDCWD, file, &info, AT_SYMLINK_NOFOLLOW_ANY)
                if status == 0, Version.Identity(info) == entry.original { unchanged.append(entry.id); return nil }
                var changed = entry
                changed.deleted = status != 0 && errno == ENOENT
                return changed
            }
            if version.entries.isEmpty {
                try files.removeItem(at: folder(version.id))
            } else {
                version.complete = success
                try PrivateFile.writeAtomically(JSONEncoder().encode(version), to: manifest(version.id))
                for id in unchanged where unlinkat(dir, id.uuidString, 0) != 0 { throw unsafe }
            }
        }
        guard success else { return nil }
        return try prune(taskID: taskID, policy: policy, now: now)
    }

    private func read(_ id: UUID) throws -> Version {
        let dir = try directory(folder(id))
        defer { close(dir) }
        let fd = openat(dir, "version.json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw unsafe }
        defer { close(fd) }
        _ = try regular(fd, privateCopy: true)
        let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
        let version = try JSONDecoder().decode(Version.self, from: data)
        var bytes: Int64 = 0
        var ids = Set<UUID>()
        guard version.id == id, !version.entries.isEmpty, version.entries.allSatisfy({ entry in
            guard entry.bytes >= 0, bytes <= Int64.max - entry.bytes, ids.insert(entry.id).inserted,
                  Self.validPath(entry.path) else { return false }
            bytes += entry.bytes
            return true
        }) else { throw unsafe }
        return version
    }

    nonisolated static func validPath(_ path: String) -> Bool {
        // POSIX treats every slash as a separator, including those followed by
        // a combining scalar that Swift groups into the same Character.
        !path.isEmpty && !path.utf8.contains(0) && path.utf8.split(separator: 47, omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8) }
    }

    struct Inventory: Sendable {
        var versions: [Version] = []
        var unreadable: [URL] = []
    }

    /// A damaged manifest must not prevent recovery from unrelated versions.
    /// Keep unreadable directories untouched and suspend automatic pruning.
    func inventory(taskID: UUID? = nil) throws -> Inventory {
        guard files.fileExists(atPath: root.path) else { return Inventory() }
        let fd = try directory(root)
        defer { close(fd) }
        var result = Inventory()
        for name in try files.contentsOfDirectory(atPath: root.path) {
            guard let id = UUID(uuidString: name), name == id.uuidString, !active.contains(id) else { continue }
            do {
                let version = try read(id)
                if taskID == nil || version.taskID == taskID { result.versions.append(version) }
            } catch { result.unreadable.append(folder(id)) }
        }
        result.versions.sort { $0.date > $1.date }
        return result
    }

    func list(taskID: UUID? = nil) throws -> [Version] { try inventory(taskID: taskID).versions }

    func remove(_ version: Version) throws {
        guard !active.contains(version.id), try read(version.id) == version else { throw unsafe }
        try files.removeItem(at: folder(version.id))
    }

    private func prune(taskID: UUID, policy: FileSyncHistoryPolicy, now: Date) throws -> String? {
        guard policy.valid else { throw unsafe }
        let cutoff = now.addingTimeInterval(-TimeInterval(policy.days) * 86400)
        var remaining = policy.bytes
        var retained = 0
        var warning: String?
        let snapshot = try inventory(taskID: taskID)
        guard snapshot.unreadable.isEmpty else { return "有 \(snapshot.unreadable.count) 个历史目录无法读取，已暂停自动清理。请检查全部历史版本。" }
        for version in snapshot.versions {
            // Interrupted transfers may contain the only copy of a partially deleted tree.
            guard version.complete else { continue }
            if version.date < cutoff || retained >= policy.versions || (retained > 0 && version.bytes > remaining) {
                try remove(version)
                remaining = 0
                continue
            }
            if version.bytes > remaining { warning = "最新版本超过空间上限，已保留该版本。" }
            remaining = max(0, remaining - version.bytes)
            retained += 1
        }
        return warning
    }

    /// Restore only underneath a freshly created directory, never in-place. Each level is
    /// pinned by a descriptor. An existing file or symbolic link is never replaced.
    func restore(_ version: Version, only entryID: UUID?, into parent: URL, excluding destinations: [String]) throws -> URL {
        guard parent.isFileURL, !active.contains(version.id), try read(version.id) == version else { throw unsafe }
        let entries = version.entries.filter { entryID == nil || $0.id == entryID }
        guard !entries.isEmpty else { throw unsafe }
        let output = parent.appending(path: "恢复的文件-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        guard !(destinations + [root.path, version.originalDirectory]).contains(where: { Self.overlaps($0, output.path) }) else {
            throw RemoteFileError.processFailed("请选择同步目录和历史存储以外的文件夹，以免恢复结果被下次同步覆盖。")
        }
        let parentFD = try directory(parent, requirePrivate: false)
        defer { close(parentFD) }
        let inputFD = try directory(folder(version.id))
        defer { close(inputFD) }
        let staging = ".inchspace-restore-\(UUID().uuidString)"
        guard mkdirat(parentFD, staging, 0o700) == 0 else { throw unsafe }
        let outputFD = openat(parentFD, staging, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard outputFD >= 0 else { throw unsafe }
        // Publish the directory only once every file has passed verification. A corrupt
        // or missing file cannot leave a misleading partial restore in the selected folder.
        var published = false
        defer {
            if !published, sameDirectory(outputFD, named: staging, in: parentFD) {
                _ = removefileat(parentFD, staging, nil, removefile_flags_t(REMOVEFILE_RECURSIVE))
            }
            close(outputFD)
        }
        for entry in entries {
            try Task.checkCancellation()
            try restore(entry, from: inputFD, into: outputFD)
        }
        guard sameDirectory(outputFD, named: staging, in: parentFD),
              renameatx_np(parentFD, staging, parentFD, output.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else { throw unsafe }
        published = true
        return output
    }

    private func sameDirectory(_ fd: Int32, named name: String, in parent: Int32) -> Bool {
        var opened = stat(), current = stat()
        return fstat(fd, &opened) == 0 && fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0 &&
            opened.st_dev == current.st_dev && opened.st_ino == current.st_ino && current.st_mode & S_IFMT == S_IFDIR
    }

    private func restore(_ entry: Version.Entry, from input: Int32, into output: Int32) throws {
        let fd = openat(input, entry.id.uuidString, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw unsafe }
        defer { close(fd) }
        guard try regular(fd, privateCopy: true) == entry.saved else { throw unsafe }
        var dir = dup(output)
        guard dir >= 0 else { throw unsafe }
        defer { close(dir) }
        let components = entry.path.utf8.split(separator: 47).map { String(decoding: $0, as: UTF8.self) }
        guard let name = components.last, Self.validPath(entry.path) else { throw unsafe }
        for part in components.dropLast() {
            guard mkdirat(dir, part, 0o700) == 0 || errno == EEXIST else { throw unsafe }
            let next = openat(dir, part, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
            guard next >= 0 else { throw unsafe }
            close(dir); dir = next
        }
        guard try copy(fd, into: dir, as: name, clone: false).bytes == entry.bytes,
              try regular(fd, privateCopy: true) == entry.saved else { throw unsafe }
    }
}
