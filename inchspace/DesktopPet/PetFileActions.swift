import AppKit
import ImageIO
import UniformTypeIdentifiers

nonisolated enum PetFileError: LocalizedError {
    case changed, unsupported, tooLarge, rar, samePath

    var errorDescription: String? {
        switch self {
        case .changed: "文件已被移走或替换，请在访达中检查。"
        case .unsupported: "不能打开该文件，请在访达中选择合适的应用。"
        case .tooLarge: "图片过大或无法解码，请用「预览」打开。"
        case .rar: "请先安装支持 RAR 的解压应用，并将其设为默认打开方式。"
        case .samePath: "请选择新的文件名，保留原图。"
        }
    }
}

nonisolated extension PetFile {
    nonisolated enum Format {
        case archive, diskImage, pdf, image, media, document, other
    }

    var format: Format {
        let ext = url.pathExtension.lowercased()
        if ["zip", "rar", "7z", "tar", "tgz", "xz", "bz2", "gz"].contains(ext) { return .archive }
        if ext == "dmg" { return .diskImage }
        if ext == "pdf" { return .pdf }
        if let type = UTType(filenameExtension: ext) {
            if type.conforms(to: .image) { return .image }
            if type.conforms(to: .audiovisualContent) || type.conforms(to: .audio) { return .media }
        }
        if ["mkv", "flac", "webm"].contains(ext) { return .media }
        if ["doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "rtf", "md", "csv", "pages", "numbers", "key", "epub", "odt"].contains(ext) {
            return .document
        }
        return .other
    }

    func thumbnail() -> CGImage? {
        guard format == .image || format == .pdf else { return nil }
        return try? image(maxPixels: 180)
    }

    func image(maxPixels: Int? = nil) throws -> CGImage {
        if format == .pdf { return try pdfImage(maxPixels: maxPixels ?? 4096) }
        guard current, let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { throw PetFileError.unsupported }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
        guard maxPixels != nil || (width > 0 && height > 0 && width <= 48_000_000 / height) else { throw PetFileError.tooLarge }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceShouldCacheImmediately: true,
                                        kCGImageSourceThumbnailMaxPixelSize: maxPixels ?? max(width, height)]
        guard let result = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary), current else {
            throw PetFileError.unsupported
        }
        return result
    }

    /// macOS can save screenshots as single-page PDFs. Render the first page with a bounded canvas.
    private func pdfImage(maxPixels: Int) throws -> CGImage {
        guard current, let document = CGPDFDocument(url as CFURL), !document.isEncrypted,
              let page = document.page(at: 1) else { throw PetFileError.unsupported }
        let box = page.getBoxRect(.cropBox)
        guard box.width > 0, box.height > 0, box.width.isFinite, box.height.isFinite else { throw PetFileError.unsupported }
        let scale = min(2, CGFloat(maxPixels) / max(box.width, box.height))
        let rotated = page.rotationAngle % 180 != 0
        let width = Int(((rotated ? box.height : box.width) * scale).rounded())
        let height = Int(((rotated ? box.width : box.height) * scale).rounded())
        guard width > 0, height > 0, let canvas = CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw PetFileError.tooLarge }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        canvas.setFillColor(CGColor(gray: 1, alpha: 1))
        canvas.fill(rect)
        canvas.concatenate(page.getDrawingTransform(.cropBox, rect: rect, rotate: 0, preserveAspectRatio: true))
        canvas.drawPDFPage(page)
        guard let image = canvas.makeImage(), current else { throw PetFileError.changed }
        return image
    }

    func compressed(to destination: URL) throws {
        guard destination.resolvingSymlinksInPath() != url.resolvingSymlinksInPath(), PetFile(destination)?.id != id else {
            throw PetFileError.samePath
        }
        try PetImageSource.file(self).save(to: destination, type: .jpeg, compress: true)
    }

    func archive(in directory: URL) throws {
        guard current, !waitingForDownload else { throw PetFileError.changed }
        let destination = directory.appendingPathComponent(url.lastPathComponent)
        try PetFileBatch.move(url, to: destination)
    }

    func trash() throws {
        guard current, !waitingForDownload else { throw PetFileError.changed }
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    @MainActor
    func alert(kind: PetAlertKind, sink: PetAlertSink, thumbnail: CGImage?, copyBoard: NSPasteboard? = nil) -> PetAlert {
        let screen = kind == .screenshots
        var actions: [PetAlertAction] = []
        let preview = PetAlertAction("预览") { try await launch(with: "com.apple.Preview") }
        let reveal = PetAlertAction("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        let open = PetAlertAction(format == .media ? "播放" : "打开") {
            guard NSWorkspace.shared.open(url) else { throw PetFileError.unsupported }
        }
        let copy = PetAlertAction("复制") { [weak sink] in
            let reservation = PetCopyReservation(copyBoard ?? .general)
            let image = try await Task.detached { try self.image() }.value
            guard let sink, sink.isEnabled(kind), current else { return }
            try reservation.write(NSImage(cgImage: image, size: .zero), sink: sink)
        }
        let translate = PetAlertAction("翻译") {
            let image = try await Task.detached { try self.image(maxPixels: 5120) }.value
            ScreenTranslationController.shared.translate(image: image)
        }
        let move = PetAlertAction("归档到…") {
            guard let directory = await PetFileUI.folder("选择存放「\(url.lastPathComponent)」的文件夹", prompt: "移到这里") else { return }
            try await Task.detached { try archive(in: directory) }.value
        }
        if screen {
            actions = [copy, translate, preview]
        } else {
            switch format {
            case .diskImage:
                actions = [PetAlertAction("挂载") { try await launch(with: "com.apple.DiskImageMounter") }]
            case .archive:
                actions = [PetAlertAction("解压") { try await unarchive() }]
            case .pdf: actions = [preview, move, open]
            case .image:
                actions = [preview, copy, PetAlertAction("压缩为 JPEG…") {
                    try await PetImageSource.file(self).save(compress: true)
                }, translate, move]
            case .media: actions = [open, move]
            case .document: actions = [open, move]
            case .other: actions = [reveal, move]
            }
        }
        if format != .other { actions.append(reveal) }
        actions.append(PetAlertAction("移到废纸篓", destructive: true) { try await Task.detached { try trash() }.value })
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return PetAlert(kind: kind, title: (screen ? "截图已保存" : "下载完成") + " · " + size,
                        detail: url.lastPathComponent, thumbnail: thumbnail.map { NSImage(cgImage: $0, size: .zero) },
                        mood: screen ? .normal : .parcel, actions: actions, files: [self], isValid: { current })
    }

    @MainActor
    func unarchive() async throws {
        guard current, !waitingForDownload else { throw PetFileError.changed }
        if url.pathExtension.lowercased() == "rar" {
            guard let app = NSWorkspace.shared.urlForApplication(toOpen: url),
                  Bundle(url: app)?.bundleIdentifier != "com.apple.archiveutility" else { throw PetFileError.rar }
            _ = try await NSWorkspace.shared.open([url], withApplicationAt: app, configuration: .init())
        } else { try await launch(with: "com.apple.archiveutility") }
    }

    @MainActor
    private func launch(with bundle: String) async throws {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { throw PetFileError.unsupported }
        _ = try await NSWorkspace.shared.open([url], withApplicationAt: app, configuration: .init())
    }
}
