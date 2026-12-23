import Darwin
import Foundation

nonisolated enum ArchiveCleaner {
    enum SaveMode: Sendable { case inPlace, copy }

    struct Result: Sendable {
        let output: URL
        let removedPaths: [String]
    }

    /// Only allow replacing the exact file shown in the confirmation.
    struct Original: Sendable, Equatable {
        private let device: dev_t
        private let inode: ino_t
        private let length: off_t
        private let modified: Duration
        private let changed: Duration

        init(at source: URL) throws {
            var info = stat()
            guard source.isFileURL, source.pathExtension.lowercased() == "zip",
                  lstat(source.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                throw SystemToolError(message: "请选择可读取的 ZIP 文件。")
            }
            device = info.st_dev
            inode = info.st_ino
            length = info.st_size
            modified = .seconds(info.st_mtimespec.tv_sec) + .nanoseconds(info.st_mtimespec.tv_nsec)
            changed = .seconds(info.st_ctimespec.tv_sec) + .nanoseconds(info.st_ctimespec.tv_nsec)
        }

        func limits(for source: URL) -> Limits {
            Limits(maximumEntries: 500_000, maximumOutputBytes: 64 * 1024 * 1024, deadline: .now + .seconds(300)) {
                guard (try? Original(at: source)) == self else {
                    throw SystemToolError(message: "预览后原包已更改，请重新预览。")
                }
            }
        }
    }

    /// A caller with a one-time file selection can bind each read and the final publish to that selection.
    struct Limits {
        let maximumEntries: Int
        let maximumOutputBytes: Int
        let deadline: ContinuousClock.Instant
        let validateSource: () throws -> Void
    }

    // Info-ZIP matches these against stored paths. Its * also spans directory separators.
    private static let patterns: [String] = {
        let files = [".DS_Store", ".Store", "._*", ".com.apple.timemachine.donotpresent"]
        let folders = ["__MACOSX", ".Spotlight-V100", ".Trashes", ".fseventsd", ".TemporaryItems"]
        return (files + folders.map { "\($0)/*" }).flatMap { [$0, "*/\($0)"] }
    }()

    private static func isMetadata(_ path: String) -> Bool {
        patterns.contains { fnmatch($0, path, 0) == 0 }
    }

    static func preview(_ source: URL, limits: Limits) throws -> (total: Int, matched: Int) {
        try scan(source, limits: limits) { _ in }
    }

    static let sampleByteLimit = 192

    /// Only the local in-place review needs names. Count-only callers do not collect paths.
    static func review(_ source: URL, limits: Limits) throws -> (total: Int, matched: Int, samples: [String]) {
        let limit = 3
        var files: [String] = [], directories: [String] = []
        let counts = try scan(source, limits: limits) { path in
            guard files.count < limit else { return }
            if path.hasSuffix("/") {
                if directories.count < limit { directories.append(sample(path)) }
            } else {
                files.append(sample(path))
            }
        }
        // As in verifyChanges, prefer files over directory records and count duplicates.
        return (counts.total, counts.matched, files + directories.prefix(limit - files.count))
    }

    /// Keep both the enclosing path and file name, without retaining the entire tar listing.
    private static func sample(_ path: String) -> String {
        let bytes = path.utf8
        guard bytes.count > sampleByteLimit else { return path }
        let available = sampleByteLimit - "…".utf8.count
        var left = bytes.index(bytes.startIndex, offsetBy: available / 2)
        var right = bytes.index(bytes.endIndex, offsetBy: -(available - available / 2))
        while bytes[left] & 0xc0 == 0x80 { bytes.formIndex(before: &left) }
        while bytes[right] & 0xc0 == 0x80 { bytes.formIndex(after: &right) }
        return String(decoding: bytes[..<left], as: UTF8.self) + "…" + String(decoding: bytes[right...], as: UTF8.self)
    }

    private static func scan(_ source: URL, limits: Limits, onMatch: (String) -> Void) throws -> (total: Int, matched: Int) {
        let paths = try entries(in: source, limits: limits)
        var matched = 0
        for entry in paths {
            try Task.checkCancellation()
            let path = String(entry)
            if isMetadata(path) {
                matched += 1
                onMatch(path)
            }
        }
        try limits.validateSource()
        return (paths.count, matched)
    }

    /// No matching entries means no write, even in copy mode.
    static func clean(_ source: URL, mode: SaveMode = .copy) throws -> Result? {
        try clean(source, mode: mode, limits: nil)
    }

    static func clean(_ source: URL, mode: SaveMode, limits: Limits?) throws -> Result? {
        try Task.checkCancellation()
        try limits?.validateSource()
        let manager = FileManager.default
        guard source.isFileURL, source.pathExtension.lowercased() == "zip" else {
            throw SystemToolError(message: "请选择 ZIP 压缩文件。")
        }
        let original = try manager.attributesOfItem(atPath: source.path)
        guard original[.type] as? FileAttributeType == .typeRegular else {
            throw SystemToolError(message: "请选择 ZIP 压缩文件。")
        }
        let parent = source.deletingLastPathComponent()
        let staging = parent.appendingPathComponent(".inchspace-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }
        let temporary = staging.appendingPathComponent("clean.zip")
        let (status, detail) = try run([
            "-u", "ZIPOPT", "-u", "ZIP", "/usr/bin/zip", "-q", "-X-", "-s", "0", "-d",
            source.path, "--out", temporary.path
        ] + patterns, limits: limits)
        if status == 12 { return nil } // Info-ZIP's “Nothing to do” status.
        guard status == 0 else {
            throw SystemToolError(message: "无法清理 ZIP 压缩包。\n" + detail.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        let removedPaths = try verifyChanges(from: source, to: temporary, limits: limits)
        let output: URL
        switch mode {
        case .inPlace:
            let current = try manager.attributesOfItem(atPath: source.path)
            guard current[.systemFileNumber] as? UInt64 == original[.systemFileNumber] as? UInt64,
                  current[.modificationDate] as? Date == original[.modificationDate] as? Date,
                  current[.size] as? UInt64 == original[.size] as? UInt64 else {
                throw SystemToolError(message: "原压缩包在清理期间已更改，请重新选择。")
            }
            try limits?.validateSource()
            _ = try manager.replaceItemAt(source, withItemAt: temporary)
            output = source
        case .copy:
            output = try publishCopy(temporary, beside: source, limits: limits)
        }
        return Result(output: output, removedPaths: removedPaths)
    }

    static func entries(in archive: URL, limits: Limits?) throws -> [Substring] {
        // libarchive normally hides paired __MACOSX/._ files as resource forks.
        let (status, listing) = try run([
            "LC_ALL=en_US.UTF-8", "/usr/bin/tar", "--options", "zip:!mac-ext", "-tf", archive.path
        ], limits: limits)
        guard status == 0 else { throw SystemToolError(message: "无法读取 ZIP 文件清单，未保存更改。") }
        let maximum = limits?.maximumEntries ?? Int.max
        let paths = listing.split(separator: "\n", maxSplits: maximum)
        guard paths.count <= maximum else { throw SystemToolError(message: "ZIP 文件条目过多。") }
        return paths
    }

    private static func verifyChanges(from source: URL, to temporary: URL, limits: Limits?) throws -> [String] {
        // ZIP permits duplicate paths. Account for each occurrence separately.
        var retained = [Substring: Int]()
        for path in try entries(in: temporary, limits: limits) { retained[path, default: 0] += 1 }
        var files = [String]()
        var directories = [String]()
        for path in try entries(in: source, limits: limits) {
            try Task.checkCancellation()
            if let count = retained[path] {
                retained[path] = count == 1 ? nil : count - 1
            } else if path.hasSuffix("/") {
                directories.append(String(path))
            } else {
                files.append(String(path))
            }
        }
        // Keep directory records from filling the preview ahead of the files they contained.
        let removed = files + directories
        guard retained.isEmpty, !removed.isEmpty, removed.allSatisfy(isMetadata) else {
            throw SystemToolError(message: "清理后的 ZIP 文件清单与预期不符，未保存更改。")
        }
        return removed
    }

    private static func publishCopy(_ temporary: URL, beside source: URL, limits: Limits?) throws -> URL {
        let parent = source.deletingLastPathComponent()
        let stem = source.deletingPathExtension().lastPathComponent + "-cleaned"
        var number = 1
        while true {
            let name = number == 1 ? stem : "\(stem)-\(number)"
            let destination = parent.appendingPathComponent(name).appendingPathExtension("zip")
            // Publish only the complete file, even if two cleanups pick the same name.
            try limits?.validateSource()
            try Task.checkCancellation()
            if renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return destination }
            let code = errno
            guard code == EEXIST else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
            number += 1
        }
    }

    /// Bound output while reading the pipe. Truncating a completed listing could hide entries from verification.
    private static func run(_ arguments: [String], limits: Limits?) throws -> (Int32, String) {
        guard let limits else { return try SystemToolCommand.run("/usr/bin/env", arguments) }
        try Task.checkCancellation()
        try limits.validateSource()
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = arguments
        process.environment = ["LC_ALL": "en_US.UTF-8"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let reader = pipe.fileHandleForReading
        defer {
            try? reader.close()
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
        }
        var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var data = Data()
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < limits.deadline else { throw SystemToolError(message: "ZIP 处理超时。") }
            let ready = poll(&descriptor, 1, 100)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { throw SystemToolError(message: "无法读取 ZIP 处理结果。") }
            let chunk = reader.availableData
            if chunk.isEmpty { break }
            guard data.count + chunk.count <= limits.maximumOutputBytes else {
                throw SystemToolError(message: "ZIP 清单过大。")
            }
            data.append(chunk)
        }
        process.waitUntilExit()
        try Task.checkCancellation()
        try limits.validateSource()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
