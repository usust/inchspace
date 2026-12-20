import AppKit
import Darwin
import UniformTypeIdentifiers

nonisolated struct PetFileMove: Sendable {
    let file: PetFile
    let target: URL
    var description: String { "\(file.url.path)\n   → \(target.path)" }
}

nonisolated enum PetFileBatch {
    static let maxItems = 200

    static func rename(_ files: [PetFile], prefix: String) throws -> [PetFileMove] {
        guard !prefix.isEmpty, !prefix.hasPrefix("."), !prefix.hasPrefix("~$"), !prefix.contains("/"), !prefix.contains(":"),
              prefix.rangeOfCharacter(from: .controlCharacters) == nil, prefix.utf8.count <= 180 else {
            throw SystemToolError(message: "名称前缀无效，请避免斜线、冒号、换行或开头的句点。")
        }
        let width = max(2, String(files.count).count)
        let moves = files.enumerated().map { index, file in
            let ext = file.url.pathExtension
            let name = prefix + String(format: "-%0*d", width, index + 1) + (ext.isEmpty ? "" : "." + ext)
            return PetFileMove(file: file, target: file.url.deletingLastPathComponent().appendingPathComponent(name))
        }
        return try validate(moves)
    }

    static func plan(_ files: [PetFile], destination: URL) throws -> [PetFileMove] {
        let moves = files.map { file in
            let category: String
            if file.screenshot { category = "截图" }
            else {
                switch file.format {
                case .image: category = "图片"
                case .pdf, .document: category = "文档"
                case .media: category = "音视频"
                case .archive: category = "压缩包"
                case .diskImage: category = "安装包"
                case .other: category = "其他"
                }
            }
            let target = destination.appendingPathComponent(category, isDirectory: true).appendingPathComponent(file.url.lastPathComponent)
            return PetFileMove(file: file, target: target)
        }
        return try validate(moves)
    }

    static func validate(_ moves: [PetFileMove]) throws -> [PetFileMove] {
        guard !moves.isEmpty, moves.count <= maxItems else { throw SystemToolError(message: "每次请选择 1 到 \(maxItems) 个文件。") }
        var targets = Set<String>(), sources = Set<PetFile.ID>()
        for move in moves {
            guard move.file.current, !move.file.waitingForDownload, sources.insert(move.file.id).inserted else { throw PetFileError.changed }
            let folder = move.target.deletingLastPathComponent()
            var info = stat()
            if lstat(folder.path, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFDIR else { throw SystemToolError(message: "目标目录不可用，请选择普通文件夹。") }
            } else if errno != ENOENT { throw CocoaError(.fileWriteNoPermission) }
            guard targets.insert(move.target.path.lowercased()).inserted, lstat(move.target.path, &info) != 0, errno == ENOENT else {
                throw SystemToolError(message: "「\(move.target.lastPathComponent)」重名或无法访问，已保留原文件。")
            }
        }
        return moves
    }

    /// Confirmed moves never replace an existing file. If an intermediate step fails,
    /// reverse completed moves in reverse order without replacing newly arrived files.
    static func execute(_ moves: [PetFileMove]) throws -> [URL] {
        _ = try validate(moves)
        let manager = FileManager.default
        var completed: [(PetFile, URL)] = []
        do {
            for move in moves {
                try Task.checkCancellation()
                let folder = move.target.deletingLastPathComponent()
                if !manager.fileExists(atPath: folder.path) {
                    try manager.createDirectory(at: folder, withIntermediateDirectories: false)
                }
                _ = try validate([move])
                try Self.move(move.file.url, to: move.target)
                guard let moved = PetFile(move.target) else { throw PetFileError.changed }
                completed.append((moved, move.file.url))
            }
        } catch {
            var left: [URL] = []
            for (file, origin) in completed.reversed() {
                guard file.current, (try? move(file.url, to: origin)) != nil else {
                    left.append(file.url)
                    continue
                }
            }
            if !left.isEmpty { throw SystemToolError(message: "有 \(left.count) 个文件已移动，未能还原。请在访达中查看目标目录。") }
            throw error
        }
        return completed.map { $0.0.url }
    }

    static func stagedResult(_ destination: URL, operation: (URL) throws -> Void) throws {
        let folder = destination.deletingLastPathComponent().appendingPathComponent(".inchspace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(destination.lastPathComponent)
        try operation(file)
        try publish(file, to: destination)
    }

    static func publish(_ file: URL, to destination: URL) throws {
        try Task.checkCancellation()
        try renameExclusively(file, to: destination)
    }

    private static func renameExclusively(_ file: URL, to destination: URL) throws {
        // Even rollback after a cancellation must not replace a newly arrived file.
        guard renamex_np(file.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw SystemToolError(message: "目标文件已存在，请使用新的文件名。") }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    static func move(_ file: URL, to destination: URL) throws {
        do { try renameExclusively(file, to: destination) }
        catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(EXDEV) {
            // Across volumes, FileManager copies before removing the source and refuses collisions.
            try FileManager.default.moveItem(at: file, to: destination)
        }
    }

    static func package(_ files: [PetFile], destination: URL) throws {
        guard !files.isEmpty, files.count <= maxItems,
              Set(files.map { $0.url.lastPathComponent.lowercased() }).count == files.count else {
            throw SystemToolError(message: "请选择名称互不重复的文件。")
        }
        try stagedResult(destination) { temporary in
            guard files.allSatisfy({ $0.current && !$0.waitingForDownload }) else { throw PetFileError.changed }
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/zip")
            process.arguments = ["-q", "-j", "-X", temporary.path, "--"] + files.map(\.url.path)
            process.environment = ["LC_ALL": "en_US.UTF-8"]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0, files.allSatisfy(\.current) else {
                throw SystemToolError(message: "打包失败，文件可能已变化。")
            }
        }
    }

    @MainActor
    static func review(_ moves: [PetFileMove], title: String) async throws {
        guard PetFileUI.preview("\(title) · \(moves.count) 个文件", message: "核对以下变更。确认后会移动或改名，不会覆盖重名文件。",
                                listing: moves.map(\.description).joined(separator: "\n\n"), confirm: "确认\(title)") else { return }
        let urls = try await Task.detached { try execute(moves) }.value
        PetFileUI.reveal(urls)
    }

    @MainActor
    static func organize(_ files: [PetFile], title: String = "整理", folder: URL? = nil) async throws {
        let destination: URL
        if let folder { destination = folder }
        else {
            guard let selected = await PetFileUI.folder("选择整理位置。将按文件类型创建子目录并预览移动方案。") else { return }
            destination = selected
        }
        let moves = try await Task.detached { try plan(files, destination: destination) }.value
        try await review(moves, title: title)
    }

    @MainActor
    static func clutter(_ kind: PetAlertKind, count: Int, folder: URL,
                        valid: @escaping @MainActor () -> Bool) -> PetAlert {
        let name = switch kind {
        case .desktopClutter: "桌面文件"
        case .screenshotClutter: "截图"
        default: "下载目录文件"
        }
        let limit = min(count, maxItems)
        let details = kind == .downloadBacklog ? "可按类型整理最近修改的 \(limit) 个文件。" : "可预览最近 \(limit) 个文件的分类方案。"
        return PetAlert(kind: kind, title: "\(name)已有 \(count) 个", detail: details, actions: [
            PetAlertAction(kind == .downloadBacklog ? "整理近期文件…" : "预览整理方案…") {
                let files = try await Task.detached {
                    try PetFolderScan.recent(folder, screenshotsOnly: kind == .screenshotClutter)
                }.value
                guard valid() else { throw PetFileError.changed }
                try await organize(files)
            },
            PetAlertAction("打开文件夹") { NSWorkspace.shared.open(folder) }
        ], isValid: valid)
    }
}
