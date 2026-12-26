import CryptoKit
import Darwin
import Foundation

nonisolated struct MacCloudFileStamp: Codable, Equatable, Sendable {
    let device: Int64
    let inode: UInt64
    let mode: UInt16
    let owner: UInt32
    let links: UInt16
    let size: Int64
    let modifiedSeconds: Int64
    let modifiedNanoseconds: Int64
    let changedSeconds: Int64
    let changedNanoseconds: Int64
    let dataless: Bool

    fileprivate init(_ info: stat) {
        device = Int64(info.st_dev)
        inode = UInt64(info.st_ino)
        mode = UInt16(info.st_mode)
        owner = info.st_uid
        links = UInt16(info.st_nlink)
        size = info.st_size
        modifiedSeconds = Int64(info.st_mtimespec.tv_sec)
        modifiedNanoseconds = Int64(info.st_mtimespec.tv_nsec)
        changedSeconds = Int64(info.st_ctimespec.tv_sec)
        changedNanoseconds = Int64(info.st_ctimespec.tv_nsec)
        dataless = info.st_flags & UInt32(SF_DATALESS) != 0
    }

    fileprivate var isRegularSingleLink: Bool {
        mode & UInt16(S_IFMT) == UInt16(S_IFREG) && owner == geteuid() && links == 1 && !dataless
    }

    fileprivate func isOlder(than seconds: TimeInterval, at date: Date) -> Bool {
        let modified = Double(modifiedSeconds) + Double(modifiedNanoseconds) / 1_000_000_000
        return date.timeIntervalSince1970 - modified > seconds
    }
}

nonisolated struct MacCloudReadSnapshot: Equatable, Sendable {
    let data: Data
    let stamp: MacCloudFileStamp
}

nonisolated struct MacCloudDriveUploadStatus: Equatable, Sendable {
    let state: MacCloudUploadState
    let message: String?
    let checkedAt: Date
    let lastPublished: Date?
}

/// Only this directory in the user's own Drive contains transport files. Never create a
/// local replacement for a missing iCloud Drive, or follow a replacement folder elsewhere.
nonisolated struct MacCloudDrive: Sendable {
    let root: URL
    let account: String
    let privateRoot: URL
    private let current: @Sendable () throws -> String
    private let usesCloud: Bool
    private let temporaryPrefix: String
    private let uploadState: (@Sendable (URL) -> MacCloudUploadState)?
    static let unavailable = MacLinkError("请在系统设置中登录 Apple 账户并开启 iCloud 云盘，允许寸空间访问后重试。", kind: .driveUnavailable)
    static let changed = MacLinkError("iCloud 账户已变更，互联已暂停。请确认账户后重新开启。", kind: .accountChanged)
    static let invalid = MacLinkError("无法安全访问「寸空间互联」文件夹。请确保它位于个人 iCloud 云盘中且未与其他人共享。")
    private static let transportLifetime: TimeInterval = 600

    /// Compare the opaque OS token by equality, never by archive byte order. Only a local
    /// random identifier is used for preferences, file names and Keychain item lookup.
    static func binding(for token: NSObject, in directory: URL, expected: String?) throws -> String {
        let file = directory.appending(path: "accounts.plist")
        var archived: [String: Data] = [:]
        if FileManager.default.fileExists(atPath: file.path) {
            archived = try PropertyListDecoder().decode([String: Data].self, from: Data(contentsOf: file))
        }
        for (id, data) in archived where UUID(uuidString: id) != nil {
            if let other = try? NSKeyedUnarchiver.unarchivedObject(ofClasses: [type(of: token)], from: data), token.isEqual(other) {
                guard expected == nil || expected == id else { throw changed }
                return id
            }
        }
        guard expected == nil else { throw changed }
        guard (type(of: token) as? NSSecureCoding.Type)?.supportsSecureCoding == true else { throw unavailable }
        let id = UUID().uuidString
        archived[id] = try NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try PrivateFile.writeAtomically(try PropertyListEncoder().encode(archived), to: file)
        return id
    }

    private struct AccountToken: @unchecked Sendable {
        let value: NSObject // immutable opaque copy from FileManager
        func verify() throws {
            guard let token = FileManager.default.ubiquityIdentityToken else { throw MacCloudDrive.unavailable }
            guard value.isEqual(token) else { throw MacCloudDrive.changed }
        }
    }

    static func personal(expected: String?) throws -> Self {
        let manager = FileManager.default
        let drive = manager.homeDirectoryForCurrentUser.appending(path: "Library/Mobile Documents/com~apple~CloudDocs", directoryHint: .isDirectory)
        guard let value = manager.ubiquityIdentityToken as? NSObject, manager.isUbiquitousItem(at: drive) else { throw unavailable }
        let token = AccountToken(value: value)
        let base = URL.applicationSupportDirectory.appending(path: "vip.lylab.inchspace/MacPeers", directoryHint: .isDirectory)
        let account = try binding(for: value, in: base, expected: expected)
        let root = drive.appending(path: "寸空间互联", directoryHint: .isDirectory)
        let config = base.appending(path: account, directoryHint: .isDirectory)
        return Self(root: root, account: account, privateRoot: config, current: { try token.verify(); return account }, usesCloud: true)
    }

    init(root: URL, account: String, privateRoot: URL, current: @escaping @Sendable () throws -> String,
         usesCloud: Bool = false, uploadState: (@Sendable (URL) -> MacCloudUploadState)? = nil) {
        self.root = root
        self.account = account
        self.privateRoot = privateRoot
        self.current = current
        self.usesCloud = usesCloud
        temporaryPrefix = Self.temporaryPrefix(for: account)
        self.uploadState = uploadState
    }

    func prepare() throws {
        guard try current() == account else { throw Self.changed }
        if mkdir(root.path, 0o700) != 0 && errno != EEXIST { throw Self.unavailable }
        try check()
        try FileManager.default.createDirectory(at: privateRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    func check() throws {
        guard try current() == account else { throw Self.changed }
        var info = stat()
        guard fstatat(AT_FDCWD, root.path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
              info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else { throw Self.invalid }
        if usesCloud {
            let location = URL(fileURLWithPath: root.path, isDirectory: true)
            guard FileManager.default.isUbiquitousItem(at: root.deletingLastPathComponent()),
                  let values = try? location.resourceValues(forKeys: [.ubiquitousItemIsSharedKey]),
                  values.ubiquitousItemIsShared != true else { throw Self.invalid }
        }
    }

    func uploadStatus(for file: String, at date: Date = Date()) -> MacCloudDriveUploadStatus {
        let modified = fileStamp(file).map {
            Date(timeIntervalSince1970: Double($0.modifiedSeconds) + Double($0.modifiedNanoseconds) / 1_000_000_000)
        }
        guard Self.isLeaf(file) else {
            return .init(state: .unknown, message: "无法检查互联信息的云盘同步状态。", checkedAt: date, lastPublished: nil)
        }
        guard usesCloud else { return .init(state: .unavailable, message: nil, checkedAt: date, lastPublished: modified) }
        let url = root.appendingPathComponent(file)
        let state = uploadState?(url) ?? Self.cloudUploadState(for: url, file: file, root: root)
        switch state {
        case .waiting:
            return .init(state: state, message: "本机信息正在等待 iCloud 云盘上传。", checkedAt: date, lastPublished: modified)
        case .failed:
            return .init(state: state, message: "iCloud 上传失败，请检查网络和云盘可用空间。", checkedAt: date, lastPublished: modified)
        case .unknown:
            return .init(state: state, message: "暂时无法读取 iCloud 云盘同步状态。", checkedAt: date, lastPublished: modified)
        case .unavailable, .uploaded:
            return .init(state: state, message: nil, checkedAt: date, lastPublished: modified)
        }
    }

    func syncState(for file: String, at date: Date = Date()) -> MacCloudUploadState {
        uploadStatus(for: file, at: date).state
    }

    func syncNotice(for file: String) -> String? {
        let status = uploadStatus(for: file)
        return status.state == .waiting || status.state == .failed || status.state == .unknown ? status.message : nil
    }

    private static func cloudUploadState(for url: URL, file: String, root: URL) -> MacCloudUploadState {
        let placeholder = root.appendingPathComponent("." + file + ".icloud")
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path) || manager.fileExists(atPath: placeholder.path) else {
            return .unknown
        }
        guard let values = try? url.resourceValues(
            forKeys: [.ubiquitousItemUploadingErrorKey, .ubiquitousItemIsUploadedKey]) else { return .unknown }
        if values.ubiquitousItemUploadingError != nil { return .failed }
        if values.ubiquitousItemIsUploaded == false || manager.fileExists(atPath: placeholder.path) { return .waiting }
        return values.ubiquitousItemIsUploaded == true ? .uploaded : .unknown
    }

    func names() throws -> [String] {
        let items = try FileManager.default.contentsOfDirectory(atPath: root.path)
        guard items.count <= 2048 else { throw MacLinkError("互联目录中的文件过多。请检查云盘同步是否正常。") }
        return items.map { name in
            // Older iCloud implementations can expose a .<file>.icloud placeholder.
            name.hasPrefix(".") && name.hasSuffix(".icloud") ? String(name.dropFirst().dropLast(7)) : name
        }
    }

    func read(_ name: String, limit: Int) throws -> Data? {
        try readSnapshot(name, limit: limit)?.data
    }

    /// Return bytes and the exact inode metadata observed before and after the read.
    /// Callers can cache authenticated parsing by `stamp` while detecting atomic replacements.
    func readSnapshot(_ name: String, limit: Int) throws -> MacCloudReadSnapshot? {
        guard Self.isLeaf(name) else { throw Self.invalid }
        let url = root.appendingPathComponent(name)
        let directory = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard directory >= 0 else { return nil }
        defer { close(directory) }
        var info = stat()
        let found = fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0
        if !found || info.st_flags & UInt32(SF_DATALESS) != 0 {
            if usesCloud && (found || FileManager.default.isUbiquitousItem(at: url)
                || FileManager.default.fileExists(atPath: root.appendingPathComponent("." + name + ".icloud").path)) {
                try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            }
            return nil
        }
        let expected = MacCloudFileStamp(info)
        guard expected.isRegularSingleLink, expected.size > 0, expected.size <= Int64(limit) else { return nil }
        let fd = openat(directory, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var opened = stat()
        guard fstat(fd, &opened) == 0, MacCloudFileStamp(opened) == expected,
              let data = try? file.read(upToCount: Int(expected.size) + 1), data.count == expected.size else { return nil }
        var closed = stat()
        guard fstat(fd, &closed) == 0, MacCloudFileStamp(closed) == expected else { return nil }
        return MacCloudReadSnapshot(data: data, stamp: expected)
    }

    /// Metadata-only cache probe. Only usable, owned, single-link regular files are returned.
    func fileStamp(_ name: String, limit: Int? = nil) -> MacCloudFileStamp? {
        guard Self.isComponent(name) else { return nil }
        let directory = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard directory >= 0 else { return nil }
        defer { close(directory) }
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0 else { return nil }
        let stamp = MacCloudFileStamp(info)
        guard stamp.isRegularSingleLink, stamp.size > 0, limit.map({ stamp.size <= Int64($0) }) != false else { return nil }
        return stamp
    }

    func publish(_ data: Data, as name: String) throws {
        guard Self.isLeaf(name) else { throw Self.invalid }
        try check()
        let dir = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard dir >= 0 else { throw Self.invalid }
        defer { close(dir) }
        let temporary = temporaryPrefix + UUID().uuidString
        let fd = openat(dir, temporary, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Self.unavailable }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try file.write(contentsOf: data)
            try file.close()
            try Task.checkCancellation()
            guard renameat(dir, temporary, dir, name) == 0 else { throw Self.unavailable }
        } catch {
            unlinkat(dir, temporary, 0)
            throw error
        }
    }

    func remove(_ name: String) {
        guard Self.isLeaf(name), (try? check()) != nil else { return }
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { close(fd) }
        unlinkat(fd, name, 0)
    }

    private static func isLeaf(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.utf8.contains(0) && !name.contains("/")
    }

    private static func isComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.utf8.contains(0) && !name.contains("/")
    }

    static func temporaryPrefix(for account: String) -> String {
        let token = SHA256.hash(data: Data(account.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return ".inchspace-tmp-\(token)-"
    }

    /// Remove abandoned atomic-write temporary files. Legacy bare `.<UUID>` files
    /// have no trustworthy owner marker and are intentionally left untouched.
    func cleanTemporaryFiles(olderThan age: TimeInterval = 600, at date: Date = Date()) -> [String] {
        guard age >= 0, let items = try? FileManager.default.contentsOfDirectory(atPath: root.path), items.count <= 2048 else {
            return []
        }
        var removed = [String]()
        for name in items where Self.isOwnedTemporary(name, prefix: temporaryPrefix) {
            guard let stamp = fileStamp(name), stamp.isOlder(than: age, at: date),
                  removeIfUnchanged(name, expected: stamp, olderThan: age, at: date) else { continue }
            removed.append(name)
        }
        return removed
    }

    /// Remove transport mail addressed to this device after rechecking the same
    /// owner, inode and metadata observed before deletion.
    func cleanExpiredTransportFiles(localID: String, at date: Date = Date(),
                                    olderThan age: TimeInterval = 600) -> [String] {
        guard MacNearbyChannel.serviceName(localID) != nil, age >= 0,
              let items = try? FileManager.default.contentsOfDirectory(atPath: root.path), items.count <= 2048 else {
            return []
        }
        var removed = [String]()
        for name in items where Self.isTransportFile(name, localID: localID) {
            guard let stamp = fileStamp(name), stamp.isOlder(than: age, at: date),
                  removeIfUnchanged(name, expected: stamp, olderThan: age, at: date) else { continue }
            removed.append(name)
        }
        return removed
    }

    /// Call only after authenticating an expired `.inchpeer`. The exact verified
    /// stamp must still match, so a path swapped after verification is left alone.
    func removeExpiredAnnouncement(_ name: String, verified stamp: MacCloudFileStamp,
                                   at date: Date = Date(), olderThan age: TimeInterval = 30 * 86400) -> Bool {
        guard Self.peerID(name) != nil, age >= 0 else { return false }
        return removeIfUnchanged(name, expected: stamp, olderThan: age, at: date)
    }

    func removeIfUnchanged(_ name: String, expected: MacCloudFileStamp,
                           olderThan age: TimeInterval? = nil, at date: Date = Date()) -> Bool {
        guard Self.isComponent(name), age.map({ $0 >= 0 }) != false, expected.isRegularSingleLink,
              (try? check()) != nil else { return false }
        let directory = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard directory >= 0 else { return false }
        defer { close(directory) }
        var current = stat()
        guard fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW_ANY) == 0 else { return false }
        let observed = MacCloudFileStamp(current)
        guard observed == expected, observed.isRegularSingleLink,
              age.map({ observed.isOlder(than: $0, at: date) }) != false else { return false }
        return unlinkat(directory, name, 0) == 0
    }

    private static func isOwnedTemporary(_ name: String, prefix: String) -> Bool {
        guard name.hasPrefix(prefix) else { return false }
        let suffix = String(name.dropFirst(prefix.count))
        guard let id = UUID(uuidString: suffix) else { return false }
        return id.uuidString == suffix
    }

    private static func peerID(_ name: String) -> String? {
        guard name.hasSuffix(".inchpeer") else { return nil }
        let id = String(name.dropLast(".inchpeer".count))
        return MacNearbyChannel.serviceName(id) == nil ? nil : id
    }

    private static func isTransportFile(_ name: String, localID: String) -> Bool {
        let dot = name.lastIndex(of: ".")
        guard let dot else { return false }
        let suffix = name[name.index(after: dot)...]
        guard ["inchreq", "inchres", "inchqry", "inchsts"].contains(String(suffix)) else { return false }
        let stem = name[..<dot]
        guard stem.hasPrefix(localID + "_") else { return false }
        let rawID = String(stem.dropFirst(localID.count + 1))
        guard let id = UUID(uuidString: rawID) else { return false }
        return id.uuidString == rawID
    }

    /// Expire only files addressed to this device. An incomplete write or interrupted
    /// download must not leave an unbounded encrypted archive in Drive.
    func expired(_ name: String, at date: Date) -> Bool {
        fileStamp(name)?.isOlder(than: Self.transportLifetime, at: date) == true
    }
}
