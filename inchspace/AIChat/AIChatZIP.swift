import Darwin
import Foundation

/// A local selection, never a path supplied by the model. Only counts leave this adapter for tool messages.
nonisolated struct AIChatZIP: Sendable, Equatable {
    let url: URL
    private let identity: Identity

    init(url: URL) throws {
        try Task.checkCancellation()
        guard url.isFileURL, (url.host ?? "").isEmpty, url.pathExtension.lowercased() == "zip",
              !url.pathComponents.contains(".."), !url.path.utf8.contains(0) else { throw Failure.invalid }
        self.url = url
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true else { throw Failure.invalid }
        identity = try Identity(url)
    }

    func preview() throws -> (total: Int, matched: Int) {
        try withSelection { try ArchiveCleaner.preview(url, limits: $0) }
    }

    func cleanCopy() throws -> ArchiveCleaner.Result? {
        try withSelection { limits in
            // Do not create even a staging directory if there is nothing to remove.
            guard try ArchiveCleaner.preview(url, limits: limits).matched > 0 else { return nil }
            return try ArchiveCleaner.clean(url, mode: .copy, limits: limits)
        }
    }

    private func withSelection<T>(_ body: (ArchiveCleaner.Limits) throws -> T) throws -> T {
        try Task.checkCancellation()
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let deadline = ContinuousClock.now + .seconds(30)
        let limits = ArchiveCleaner.Limits(maximumEntries: 50_000, maximumOutputBytes: 8 * 1_024 * 1_024,
                                           deadline: deadline) {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw Failure.timeout }
            guard (try? Identity(url)) == identity else { throw Failure.changed }
        }
        do {
            try limits.validateSource()
            // tar detects multiple formats. Reject mislabeled archives before asking it for a ZIP listing.
            let descriptor = open(Self.path(url), O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
            guard descriptor >= 0 else { throw Failure.invalid }
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_dev == identity.device, info.st_ino == identity.inode else {
                throw Failure.changed
            }
            let header = try file.read(upToCount: 4)
            guard header == Data([0x50, 0x4b, 0x03, 0x04]) || header == Data([0x50, 0x4b, 0x05, 0x06]) else {
                throw Failure.invalid
            }
            return try body(limits)
        } catch is CancellationError { throw CancellationError() }
        catch let error as Failure { throw error }
        catch {
            // Foundation and command errors can contain the original path or names from the ZIP.
            throw ContinuousClock.now >= deadline ? Failure.timeout : Failure.processing
        }
    }

    // These standard macOS aliases are common in temporary file URLs. Reject all other symlinks.
    private static func path(_ url: URL) -> String {
        let path = url.path
        return path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
    }

    private struct Identity: Sendable, Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modified: Duration
        let changed: Duration

        init(_ url: URL) throws {
            var info = stat()
            guard fstatat(AT_FDCWD, AIChatZIP.path(url), &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw Failure.invalid }
            guard info.st_size <= 256 * 1_024 * 1_024 else { throw Failure.oversized }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modified = .seconds(info.st_mtimespec.tv_sec) + .nanoseconds(info.st_mtimespec.tv_nsec)
            changed = .seconds(info.st_ctimespec.tv_sec) + .nanoseconds(info.st_ctimespec.tv_nsec)
        }
    }

    enum Failure: LocalizedError {
        case invalid, changed, oversized, timeout, processing

        var errorDescription: String? {
            switch self {
            case .invalid: "请选择可读取的本地 ZIP 文件，不能使用链接。"
            case .changed: "所选 ZIP 已更改，请重新选择。"
            case .oversized: "AI 对话仅处理不超过 256 MiB 的 ZIP。"
            case .timeout: "ZIP 处理超时，未保存副本。"
            case .processing: "无法处理 ZIP。请检查文件和权限，清单最多支持 50,000 项和 8 MiB。"
            }
        }
    }
}
