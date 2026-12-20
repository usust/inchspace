import AppKit
import Darwin
import UniformTypeIdentifiers

nonisolated enum PetDroppedFiles: Sendable {
    case files([PetFile])
    case folder(URL, PetFile.ID, Bool)

    private static func folderID(_ url: URL) -> PetFile.ID? {
        var status = stat()
        guard lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR,
              status.st_flags & UInt32(UF_HIDDEN | SF_DATALESS) == 0 else { return nil }
        return PetFile.ID(device: status.st_dev, inode: status.st_ino, created: status.st_birthtimespec.tv_sec,
                          nanos: status.st_birthtimespec.tv_nsec)
    }

    init(_ urls: [URL]) throws {
        guard !urls.isEmpty, urls.count <= PetFileBatch.maxItems,
              urls.allSatisfy({ $0.isFileURL && ($0.host ?? "").isEmpty && $0.path != "/" && !$0.pathComponents.contains("..") }) else {
            throw PetFileError.unsupported
        }
        if urls.count == 1, let url = urls.first, let identity = Self.folderID(url) {
            let app = url.pathExtension.lowercased() == "app"
            guard app || (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) != true else {
                throw SystemToolError(message: "不支持整理应用或文档包的内部文件。")
            }
            self = .folder(url, identity, app)
            return
        }
        var ids = Set<PetFile.ID>()
        let files = try urls.map { url in
            guard let file = PetFile(url), !file.waitingForDownload, ids.insert(file.id).inserted else {
                throw SystemToolError(message: "请拖入单个目录或多个不同的普通文件。未完成下载、链接和占位文件会跳过。")
            }
            return file
        }
        self = .files(files)
    }

    @MainActor
    func alert(sink: PetAlertSink) -> PetAlert {
        switch self {
        case .folder(let url, let identity, let app):
            var actions = PetDropButtons(sink)
            if app {
                actions.add(.language, "修改语言…") { [weak sink] in
                    sink?.open(.appLanguage) { PetFileRoute.prepare(url, for: .appLanguage) }
                }
                actions.add(.inspect, "检查启动问题") { [weak sink] in
                    sink?.open(.appRepair) { PetFileRoute.prepare(url, for: .appRepair) }
                }
            } else {
                actions.add(.terminal) { [weak sink] in sink?.openTerminal(in: url) }
                actions.add(.archive, "自动归档…") {
                    let files = try await Task.detached {
                        try PetFolderScan.recent(url, screenshotsOnly: false)
                    }.value
                    guard !files.isEmpty else { throw SystemToolError(message: "此目录第一层没有可整理的文件。") }
                    guard Self.folderID(url) == identity else { throw PetFileError.changed }
                    try await PetFileBatch.organize(files, title: "归档", folder: url)
                }
                actions.add(.sync, "创建同步任务…") { [weak sink] in
                    sink?.open(.fileSync) { PetFileRoute.prepare(url, for: .fileSync) }
                }
            }
            actions.add(.reveal) { PetFileUI.reveal([url]) }
            return actions.alert(title: app ? "拖入了应用" : "拖入了文件夹", detail: url.lastPathComponent,
                                 symbol: app ? "app" : "folder", valid: { Self.folderID(url) == identity })
        case .files(let files):
            return Self.filesAlert(files, sink: sink)
        }
    }

    @MainActor
    static func imageAlert(_ source: PetImageSource, sink: PetAlertSink) -> PetAlert {
        var actions = PetDropButtons(sink)
        actions.add(.compress, "压缩…") { try await source.save(compress: true) }
        actions.add(.convert, "转换格式…") { try await source.save(compress: false) }
        actions.add(.ocr, "提取并复制文字") { [weak sink] in
            let reservation = PetCopyReservation()
            let image = try await Task.detached { try source.read() }.value
            let text = try await PetTextTools.recognize(image)
            guard let sink, sink.isEnabled(.drop), source.current else { return }
            try reservation.write(text as NSString, sink: sink)
        }
        actions.add(.translateImage, "翻译") {
            let image = try await Task.detached { try source.read() }.value
            ScreenTranslationController.shared.translate(image: image)
        }
        if case .file(let file) = source { actions.add(.reveal) { PetFileUI.reveal([file.url]) } }
        return actions.alert(title: "拖入了图片", detail: source.name, symbol: "photo", valid: { source.current })
    }

    @MainActor
    private static func filesAlert(_ files: [PetFile], sink: PetAlertSink) -> PetAlert {
        var actions = PetDropButtons(sink)
        let file = files[0]
        if files.count == 1 {
            if file.format == .image { return imageAlert(.file(file), sink: sink) }
            if file.format == .pdf { pdfButtons(file, sink: sink, actions: &actions) }
            if file.format == .archive { archiveButtons(file, actions: &actions) }
            if file.isPlainText { textButtons(file, sink: sink, actions: &actions) }
            if file.isVideo { videoButtons(file, sink: sink, actions: &actions) }
        } else {
            if files.allSatisfy({ $0.format == .image }) {
                actions.add(.compressBatch, "批量压缩…") {
                    guard let parent = await PetFileUI.folder("选择保存位置。将在「压缩图片」文件夹创建 JPEG 副本。") else { return }
                    let output = parent.appendingPathComponent("压缩图片", isDirectory: true)
                    try await Task.detached { try PetFileMedia.compressedImages(files, to: output) }.value
                    PetFileUI.reveal([output])
                }
                actions.add(.imagesPDF, "合并为 PDF…") {
                    guard let destination = await PetFileUI.destination(name: "图片合集.pdf", type: .pdf) else { return }
                    try await Task.detached { try PetFileMedia.imagesPDF(files, to: destination) }.value
                    PetFileUI.reveal([destination])
                }
            }
            if files.allSatisfy({ $0.format == .pdf }) {
                actions.add(.mergePDF, "合并 PDF…") {
                    guard let destination = await PetFileUI.destination(name: "合并.pdf", type: .pdf) else { return }
                    try await Task.detached { try PetFileMedia.mergePDF(files, to: destination) }.value
                    PetFileUI.reveal([destination])
                }
            }
            actions.add(.rename, "批量改名…") {
                guard let prefix = PetFileUI.name() else { return }
                let plan = try await Task.detached { try PetFileBatch.rename(files, prefix: prefix) }.value
                try await PetFileBatch.review(plan, title: "改名")
            }
            actions.add(.package, "打包 ZIP…") {
                guard let destination = await PetFileUI.destination(name: "文件合集.zip", type: .zip) else { return }
                try await Task.detached { try PetFileBatch.package(files, destination: destination) }.value
                PetFileUI.reveal([destination])
            }
        }
        actions.add(.organize, "分类整理…") { try await PetFileBatch.organize(files) }
        actions.add(.reveal) { PetFileUI.reveal(files.map(\.url)) }
        let title = files.count == 1 ? "拖入了文件 · \(file.size)" : "拖入了 \(files.count) 个文件"
        let detail = files.count == 1 ? file.url.lastPathComponent : "按拖入顺序处理，改名和整理前可预览。"
        return actions.alert(title: title, detail: detail, symbol: files.count == 1 ? "doc" : "doc.on.doc",
                             valid: { files.allSatisfy(\.current) })
    }

    @MainActor
    private static func pdfButtons(_ file: PetFile, sink: PetAlertSink, actions: inout PetDropButtons) {
        actions.add(.compressPDF, "压缩 PDF…") {
            guard let url = await PetFileUI.destination(name: file.stem + "-压缩.pdf", type: .pdf) else { return }
            try await Task.detached { try PetFileMedia.compressedPDF(file, to: url) }.value
            PetFileUI.reveal([url])
        }
        actions.add(.splitPDF, "按页拆分…") {
            guard let folder = await PetFileUI.folder("选择保存位置。将在新文件夹中为 PDF 的每一页生成独立文件。") else { return }
            let output = folder.appendingPathComponent(file.stem + "-拆分", isDirectory: true)
            try await Task.detached { try PetFileMedia.splitPDF(file, to: output) }.value
            PetFileUI.reveal([output])
        }
        actions.add(.extractPDF, "提取并复制文字") { [weak sink] in
            let reservation = PetCopyReservation()
            let text = try await Task.detached { try PetFileMedia.pdfText(file) }.value
            guard let sink, sink.isEnabled(.drop), file.current else { return }
            try reservation.write(text as NSString, sink: sink)
        }
    }

    @MainActor
    private static func archiveButtons(_ file: PetFile, actions: inout PetDropButtons) {
        actions.add(.unzip) { try await file.unarchive() }
        guard file.url.pathExtension.lowercased() == "zip" else { return }
        actions.add(.browseZIP, "查看内容") {
            let listing = try await Task.detached {
                try ArchiveCleaner.entries(in: file.url, limits: file.zipLimits()).map(String.init)
            }.value
            PetFileUI.preview("\(listing.count) 个 ZIP 条目", message: file.url.lastPathComponent, listing: listing.joined(separator: "\n"))
        }
        actions.add(.cleanZIP, "清理 Mac 隐藏文件…") {
            let preview = try await Task.detached { try ArchiveCleaner.preview(file.url, limits: file.zipLimits()) }.value
            guard preview.matched > 0 else {
                PetFileUI.preview("无需清理", message: "没有发现需要移除的 Mac 隐藏文件。")
                return
            }
            guard PetFileUI.preview("清理 ZIP 副本", message: "共 \(preview.total) 个条目，预计移除 \(preview.matched) 个隐藏条目。原文件将保留。",
                                    confirm: "创建清理副本") else { return }
            let cleaned = try await Task.detached { try ArchiveCleaner.clean(file.url, mode: .copy, limits: file.zipLimits()) }.value
            if let cleaned { PetFileUI.reveal([cleaned.output]) }
        }
    }

    @MainActor
    private static func textButtons(_ file: PetFile, sink: PetAlertSink, actions: inout PetDropButtons) {
        actions.add(.textTranslation, "翻译") {
            let text = try await Task.detached { try PetTextTools.read(file) }.value
            ScreenTranslationController.shared.translate(text: text)
        }
        actions.add(.summarize, "总结草稿…") { [weak sink] in
            let text = try await Task.detached { try PetTextTools.read(file) }.value
            sink?.draftAI("请总结以下文本，提取要点和待办事项。\n\n" + text)
        }
        actions.add(.textFormat, "格式化并复制") { [weak sink] in
            let reservation = PetCopyReservation()
            let content = try await Task.detached {
                let text = try PetTextTools.read(file)
                return try PetTextTools.formatted(text, code: PetTextTools.looksLikeCode(text))
            }.value
            guard let sink, sink.isEnabled(.drop), file.current else { return }
            try reservation.write(content as NSString, sink: sink)
        }
    }

    @MainActor
    private static func videoButtons(_ file: PetFile, sink: PetAlertSink, actions: inout PetDropButtons) {
        actions.add(.videoCompress, "压缩视频…") { [weak sink] in
            if let sink { try await PetFileMedia.export(file, operation: .shrink, sink: sink) }
        }
        actions.add(.audio, "提取音频…") { [weak sink] in
            if let sink { try await PetFileMedia.export(file, operation: .audio, sink: sink) }
        }
        actions.add(.videoConvert, "转换格式…") { [weak sink] in
            guard let sink, let index = PetFileUI.choose("选择视频输出格式", values: ["MP4", "MOV"]) else { return }
            try await PetFileMedia.export(file, operation: index == 0 ? .mp4 : .mov, sink: sink)
        }
    }
}

nonisolated extension PetFile {
    var isPlainText: Bool {
        if UTType(filenameExtension: url.pathExtension)?.conforms(to: .plainText) == true { return true }
        return ["txt", "json", "md", "csv", "xml", "sql", "yml", "yaml", "swift", "py", "kt", "js", "ts", "java", "go", "rs", "log", "sh"].contains(url.pathExtension.lowercased())
    }

    var isVideo: Bool {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true || ["mkv", "webm"].contains(url.pathExtension.lowercased())
    }

    func zipLimits() -> ArchiveCleaner.Limits {
        ArchiveCleaner.Limits(maximumEntries: 20_000, maximumOutputBytes: 2 * 1024 * 1024, deadline: .now + .seconds(90), validateSource: {
            guard current else { throw PetFileError.changed }
        })
    }
}
