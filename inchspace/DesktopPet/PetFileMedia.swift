import AppKit
import AVFoundation
import PDFKit
import UniformTypeIdentifiers

nonisolated enum PetImageSource: Sendable {
    case file(PetFile)
    case data(Data)

    var name: String {
        switch self {
        case .file(let file): file.stem
        case .data: "拖入的图片"
        }
    }

    var current: Bool {
        switch self {
        case .file(let file): file.current
        case .data: true
        }
    }

    func read(compress: Bool = false) throws -> CGImage {
        switch self {
        case .file(let file): return try file.image(maxPixels: compress ? 2560 : nil)
        case .data(let data): return try PetClipboardTools.image(from: data, maxPixels: compress ? 2560 : nil)
        }
    }

    func save(to destination: URL, type: UTType, compress: Bool) throws {
        guard [.png, .jpeg, .heic].contains(type) else { throw PetFileError.unsupported }
        try PetFileBatch.stagedResult(destination) { temporary in
            let image = try read(compress: compress)
            guard let output = CGImageDestinationCreateWithURL(temporary as CFURL, type.identifier as CFString, 1, nil) else {
                throw PetClipboardError.save
            }
            let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: compress ? 0.76 : 0.93]
            CGImageDestinationAddImage(output, image, options as CFDictionary)
            guard CGImageDestinationFinalize(output), current else { throw PetClipboardError.save }
        }
    }

    @MainActor
    func save(compress: Bool) async throws {
        let type: UTType
        if compress { type = .jpeg }
        else {
            guard let index = PetFileUI.choose("选择图片格式", values: ["PNG", "JPEG", "HEIC"]) else { return }
            type = [UTType.png, .jpeg, .heic][index]
        }
        let filename = name + (compress ? "-压缩." : "-转换.") + (type.preferredFilenameExtension ?? "jpg")
        guard let url = await PetFileUI.destination(name: filename, type: type) else { return }
        try await Task.detached { try save(to: url, type: type, compress: compress) }.value
        PetFileUI.reveal([url])
    }
}

nonisolated enum PetFileMedia {
    static func compressedImages(_ files: [PetFile], to destination: URL) throws {
        try PetFileBatch.stagedResult(destination) { folder in
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            for (index, file) in files.enumerated() {
                try Task.checkCancellation()
                let name = String(format: "%03d-", index + 1) + file.stem + ".jpg"
                try autoreleasepool {
                    try PetImageSource.file(file).save(to: folder.appendingPathComponent(name), type: .jpeg, compress: true)
                }
            }
        }
    }

    static func imagesPDF(_ files: [PetFile], to destination: URL) throws {
        try PetFileBatch.stagedResult(destination) { temporary in
            guard let pdf = CGContext(temporary as CFURL, mediaBox: nil, nil) else { throw PetClipboardError.save }
            defer { pdf.closePDF() }
            for file in files {
                try Task.checkCancellation()
                try autoreleasepool {
                    let image = try file.image(maxPixels: 4096)
                    var rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
                    let box = Data(bytes: &rect, count: MemoryLayout<CGRect>.size)
                    pdf.beginPDFPage([kCGPDFContextMediaBox: box] as CFDictionary)
                    pdf.draw(image, in: rect)
                    pdf.endPDFPage()
                }
            }
        }
    }

    private static func pdf(_ file: PetFile) throws -> PDFDocument {
        guard file.current, let document = PDFDocument(url: file.url), !document.isEncrypted, !document.isLocked,
              document.pageCount > 0, document.pageCount <= 2_000 else {
            throw SystemToolError(message: "请使用未加密且不超过 2,000 页的 PDF。")
        }
        return document
    }

    static func compressedPDF(_ file: PetFile, to destination: URL) throws {
        try PetFileBatch.stagedResult(destination) { temporary in
            let document = try pdf(file)
            guard document.write(to: temporary, withOptions: [.saveImagesAsJPEGOption: true, .optimizeImagesForScreenOption: true]),
                  file.current else { throw PetClipboardError.save }
        }
    }

    static func mergePDF(_ files: [PetFile], to destination: URL) throws {
        try PetFileBatch.stagedResult(destination) { temporary in
            let merged = PDFDocument()
            let documents = try files.map(pdf)
            guard documents.reduce(0, { $0 + $1.pageCount }) <= 2_000 else {
                throw SystemToolError(message: "合并后的页数不能超过 2,000 页。")
            }
            for source in documents {
                for index in 0..<source.pageCount {
                    try Task.checkCancellation()
                    guard let page = source.page(at: index)?.copy() as? PDFPage else { throw PetFileError.unsupported }
                    merged.insert(page, at: merged.pageCount)
                }
            }
            guard merged.write(to: temporary), files.allSatisfy(\.current) else { throw PetClipboardError.save }
        }
    }

    static func splitPDF(_ file: PetFile, to destination: URL) throws {
        let source = try pdf(file)
        try PetFileBatch.stagedResult(destination) { folder in
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            for index in 0..<source.pageCount {
                try Task.checkCancellation()
                try autoreleasepool {
                    let output = PDFDocument()
                    guard let page = source.page(at: index)?.copy() as? PDFPage else { throw PetFileError.unsupported }
                    output.insert(page, at: 0)
                    let name = String(format: "%04d.pdf", index + 1)
                    guard output.write(to: folder.appendingPathComponent(name)), file.current else { throw PetClipboardError.save }
                }
            }
        }
    }

    static func pdfText(_ file: PetFile) throws -> String {
        let source = try pdf(file)
        var text = ""
        for i in 0..<source.pageCount {
            try Task.checkCancellation()
            if let part = source.page(at: i)?.string { text += part + "\n" }
            guard text.utf8.count <= 4 * 1024 * 1024 else { throw SystemToolError(message: "正文过长，请先拆分 PDF。") }
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, file.current else { throw PetClipboardError.noText }
        return text
    }

    enum MovieOperation: Sendable { case shrink, audio, mp4, mov }

    @concurrent static func exportVideo(_ file: PetFile, operation: MovieOperation, destination: URL) async throws {
        guard file.current else { throw PetFileError.changed }
        let asset = AVURLAsset(url: file.url)
        let preset: String, type: AVFileType
        switch operation {
        case .audio:
            guard try await !asset.loadTracks(withMediaType: .audio).isEmpty else {
                throw SystemToolError(message: "这个视频没有可提取的音轨。")
            }
            preset = AVAssetExportPresetAppleM4A
            type = .m4a
        case .shrink:
            preset = AVAssetExportPresetMediumQuality
            type = .mp4
        case .mp4, .mov:
            preset = AVAssetExportPresetHighestQuality
            type = operation == .mov ? .mov : .mp4
        }
        guard let exporter = AVAssetExportSession(asset: asset, presetName: preset), exporter.supportedFileTypes.contains(type) else {
            throw SystemToolError(message: "本机不支持将这个视频转换到所选格式。")
        }
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".inchspace-\(UUID().uuidString).\(destination.pathExtension)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try await exporter.export(to: temporary, as: type)
        guard file.current else { throw PetFileError.changed }
        try PetFileBatch.publish(temporary, to: destination)
    }

    @MainActor
    static func export(_ file: PetFile, operation: MovieOperation, sink: PetAlertSink) async throws {
        let type: UTType = operation == .audio ? .mpeg4Audio : (operation == .mov ? .quickTimeMovie : .mpeg4Movie)
        let suffix = (operation == .audio ? "-音频" : (operation == .shrink ? "-压缩" : "-转换"))
        guard let destination = await PetFileUI.destination(name: file.stem + suffix + "." + (type.preferredFilenameExtension ?? "mp4"), type: type) else { return }
        let id = UUID().uuidString
        sink.setActivity(.drop, id: id, title: "正在导出视频或音频")
        defer { sink.setActivity(.drop, id: id, title: nil) }
        try await exportVideo(file, operation: operation, destination: destination)
        PetFileUI.reveal([destination])
    }
}
