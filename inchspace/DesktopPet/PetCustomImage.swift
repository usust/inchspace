import Foundation
import ImageIO
import UniformTypeIdentifiers

nonisolated struct PetCustomRecord: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let title: String
    let animated: Bool
}

private nonisolated enum PetSheetFormat {
    case single, codex, standard, extended, full

    init(_ image: CGImage) {
        switch (image.width, image.height) {
        case (960, 416): self = .standard
        case (960, 624): self = .extended
        case (768, 832): self = .full
        case (1536, 1872), (1536, 2288): self = .codex
        default: self = .single
        }
    }

    var packed: Bool { self != .single && self != .codex }
    // Single images and Codex imports are normalized to a 5 × 2 sheet.
    var columns: Int { self == .full ? 4 : 5 }
    var rows: Int {
        switch self {
        case .full: 4
        case .extended: 3
        default: 2
        }
    }
}

/// Preserve image identity when only the sprite's transform or accessories change.
nonisolated final class PetFrameSheet: Sendable {
    private let frames: [CGImage?]
    var supportsRest: Bool { frames.count >= 15 }
    var supportsLean: Bool { frames.count == 16 }

    init(_ image: CGImage) {
        let format = PetSheetFormat(image)
        guard format.packed else { frames = []; return }
        let columns = format.columns
        frames = (0..<(format.rows * columns)).map { index in
            image.cropping(to: CGRect(x: index % columns * 192, y: index / columns * 208, width: 192, height: 208))
        }
    }

    func frame(_ index: Int) -> CGImage? {
        frames.indices.contains(index) ? frames[index] : nil
    }
}

/// Only decoded, re-rendered pixels are retained. Filenames are generated locally.
/// The source URL and its metadata never become part of the saved character.
nonisolated struct PetCustomImage: Sendable {
    let record: PetCustomRecord
    let sheet: CGImage
    private let frames: PetFrameSheet

    init(record: PetCustomRecord, sheet: CGImage) {
        self.record = record
        self.sheet = sheet
        self.frames = PetFrameSheet(sheet)
    }

    var supportsRest: Bool { frames.supportsRest }
    var supportsLean: Bool { frames.supportsLean }
    func frame(_ index: Int) -> CGImage? { frames.frame(index) }
}

nonisolated enum PetCustomError: LocalizedError {
    case tooLarge, format, blank, write
    var errorDescription: String? {
        switch self {
        case .tooLarge: "请选择不超过 16 MB、长边不超过 4096 像素的图片。"
        case .format: "请使用单张 PNG、WebP 或支持的角色图集。"
        case .blank: "图片完全透明，或角色图集中有空白动作帧。"
        case .write: "无法保存角色，请检查本机的可用空间。"
        }
    }
}

nonisolated struct PetCustomLibrary: Sendable {
    let directory: URL
    private static let byteLimit = 16 * 1024 * 1024

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "vip.lylab.inchspace/DesktopPet")) {
        self.directory = directory
    }

    private func localURL(for record: PetCustomRecord) -> URL {
        directory.appendingPathComponent(record.id.uuidString).appendingPathExtension("png")
    }

    func remove(_ record: PetCustomRecord) throws {
        let url = localURL(for: record)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    func load(_ record: PetCustomRecord) throws -> PetCustomImage {
        let image = try Self.decode(localURL(for: record))
        let format = PetSheetFormat(image)
        guard format.packed else { throw PetCustomError.format }
        return PetCustomImage(record: record, sheet: try Self.render(image, format: format))
    }

    func add(_ url: URL) throws -> PetCustomImage {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let image = try Self.decode(url)
        let result = try Self.normalize(image, title: url.deletingPathExtension().lastPathComponent)
        let output = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)
        else { throw PetCustomError.write }
        CGImageDestinationAddImage(writer, result.sheet, nil)
        guard CGImageDestinationFinalize(writer) else { throw PetCustomError.write }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try (output as Data).write(to: localURL(for: result.record), options: [.withoutOverwriting])
        return result
    }

    private static func decode(_ url: URL) throws -> CGImage {
        guard url.isFileURL else { throw PetCustomError.format }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true else { throw PetCustomError.format }
        guard let size = info.fileSize, size <= byteLimit else { throw PetCustomError.tooLarge }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: byteLimit + 1), data.count <= byteLimit,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?, [UTType.png.identifier, UTType.webP.identifier].contains(type),
              CGImageSourceGetCount(source) == 1,
              let attributes = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = attributes[kCGImagePropertyPixelWidth] as? Int,
              let height = attributes[kCGImagePropertyPixelHeight] as? Int else { throw PetCustomError.format }
        guard (1...4096).contains(width), (1...4096).contains(height) else { throw PetCustomError.tooLarge }
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: max(width, height)] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { throw PetCustomError.format }
        return image
    }

    /// Indices 10...14 hold crouch, sit, seated blink, lie down and sleep. Index 15 adds a forward lean.
    /// Codex sheets only supply idle and greeting frames from rows 1 and 4.
    static func normalize(_ image: CGImage, title: String) throws -> PetCustomImage {
        let format = PetSheetFormat(image)
        let name = String(title.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(30))
        let record = PetCustomRecord(id: UUID(), title: name.isEmpty ? "自定义角色" : name, animated: format != .single)
        return PetCustomImage(record: record, sheet: try render(image, format: format))
    }

    private static func render(_ image: CGImage, format: PetSheetFormat) throws -> CGImage {
        let columns = format.columns
        let width = columns * 192, height = format.rows * 208
        guard let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let pixels = canvas.data?.assumingMemoryBound(to: UInt8.self) else { throw PetCustomError.write }
        canvas.interpolationQuality = .high
        if format.packed {
            canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        } else {
            let scale = min(176 / CGFloat(image.width), 188 / CGFloat(image.height))
            let width = CGFloat(image.width) * scale
            for index in 0..<10 {
                let x = index % 5 * 192, y = (1 - index / 5) * 208
                if format == .codex {
                    let source = CGRect(x: index % 6 * 192, y: index < 6 ? 0 : 3 * 208, width: 192, height: 208)
                    guard let cell = image.cropping(to: source) else { throw PetCustomError.format }
                    canvas.draw(cell, in: CGRect(x: x, y: y, width: 192, height: 208))
                } else {
                    canvas.draw(image, in: CGRect(x: CGFloat(x) + (192 - width) / 2, y: CGFloat(y + 6),
                                                  width: width, height: CGFloat(image.height) * scale))
                }
            }
        }
        // Quartz writes top-down bytes even though the drawing coordinates start at bottom left.
        for index in 0..<(format.rows * columns) {
            let cellX = index % columns * 192
            let start = index / columns * 208
            let visible = (start..<(start + 208)).contains { y in
                let row = (y * width + cellX) * 4 + 3
                return (0..<192).contains { x in pixels[row + x * 4] > 8 }
            }
            guard visible else { throw PetCustomError.blank }
        }
        guard let sheet = canvas.makeImage() else { throw PetCustomError.write }
        return sheet
    }
}
