import Darwin
import Foundation

nonisolated enum ArchiveCleaner {
    enum SaveMode: Sendable { case inPlace, copy }

    struct Result: Sendable {
        let output: URL
        let removedPaths: [String]
    }

    // Info-ZIP matches these against stored paths. Its * also spans directory separators.
    private static let patterns: [String] = {
        let files = [".DS_Store", ".Store", "._*", ".com.apple.timemachine.donotpresent"]
        let folders = ["__MACOSX", ".Spotlight-V100", ".Trashes", ".fseventsd", ".TemporaryItems"]
        return (files + folders.map { "\($0)/*" }).flatMap { [$0, "*/\($0)"] }
    }()

    /// No matching entries means no write, even in copy mode.
    static func clean(_ source: URL, mode: SaveMode = .inPlace) throws -> Result? {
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
        let (status, detail) = try SystemToolCommand.run("/usr/bin/env", [
            "-u", "ZIPOPT", "-u", "ZIP", "/usr/bin/zip", "-q", "-X-", "-s", "0", "-d",
            source.path, "--out", temporary.path
        ] + patterns)
        if status == 12 { return nil } // Info-ZIP's “Nothing to do” status.
        guard status == 0 else {
            throw SystemToolError(message: "无法清理 ZIP 压缩包。\n" + detail.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        let removedPaths = try verifyChanges(from: source, to: temporary)
        let output: URL
        switch mode {
        case .inPlace:
            let current = try manager.attributesOfItem(atPath: source.path)
            guard current[.systemFileNumber] as? UInt64 == original[.systemFileNumber] as? UInt64,
                  current[.modificationDate] as? Date == original[.modificationDate] as? Date,
                  current[.size] as? UInt64 == original[.size] as? UInt64 else {
                throw SystemToolError(message: "原压缩包在清理期间已更改，请重新选择。")
            }
            _ = try manager.replaceItemAt(source, withItemAt: temporary)
            output = source
        case .copy:
            output = try publishCopy(temporary, beside: source)
        }
        return Result(output: output, removedPaths: removedPaths)
    }

    private static func entries(in archive: URL) throws -> [Substring] {
        // libarchive normally hides paired __MACOSX/._ files as resource forks.
        let (status, listing) = try SystemToolCommand.run("/usr/bin/env", [
            "LC_ALL=en_US.UTF-8", "/usr/bin/tar", "--options", "zip:!mac-ext", "-tf", archive.path
        ])
        guard status == 0 else { throw SystemToolError(message: "无法读取 ZIP 文件清单，未保存更改。") }
        return listing.split(separator: "\n")
    }

    private static func verifyChanges(from source: URL, to temporary: URL) throws -> [String] {
        // ZIP permits duplicate paths. Account for each occurrence separately.
        var retained = [Substring: Int]()
        for path in try entries(in: temporary) { retained[path, default: 0] += 1 }
        var files = [String]()
        var directories = [String]()
        for path in try entries(in: source) {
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
        guard retained.isEmpty, !removed.isEmpty,
              removed.allSatisfy({ path in patterns.contains { fnmatch($0, path, 0) == 0 } }) else {
            throw SystemToolError(message: "清理后的 ZIP 文件清单与预期不符，未保存更改。")
        }
        return removed
    }

    private static func publishCopy(_ temporary: URL, beside source: URL) throws -> URL {
        let parent = source.deletingLastPathComponent()
        let stem = source.deletingPathExtension().lastPathComponent + "-cleaned"
        var number = 1
        while true {
            let name = number == 1 ? stem : "\(stem)-\(number)"
            let destination = parent.appendingPathComponent(name).appendingPathExtension("zip")
            // Publish only the complete file, even if two cleanups pick the same name.
            if renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return destination }
            let code = errno
            guard code == EEXIST else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
            number += 1
        }
    }
}
