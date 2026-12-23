import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

nonisolated struct QRCodeDetection: Identifiable, Sendable {
    let id: Int
    /// Normalized coordinates from the top left of the displayed image.
    let bounds: CGRect
    let text: String?
}

nonisolated struct QRCodeScan: Sendable {
    let image: CGImage
    let codes: [QRCodeDetection]
}

nonisolated enum QRCodeScanError: LocalizedError {
    case localFile, read, changed, oversized, format, multipleFrames, dimensions, recognition, tooManyCodes

    var errorDescription: String? {
        switch self {
        case .localFile: "请选择已下载到本机的普通图片文件，不支持符号链接。"
        case .read: "无法读取图片，请检查文件位置和读取权限。"
        case .changed: "读取期间图片已发生变化，请重新选择。"
        case .oversized: "图片文件不能超过 64 MiB。"
        case .format: "无法解码图片，请选择完整的 PNG、JPEG 或 HEIC 图片。"
        case .multipleFrames: "不支持多帧图片，请先导出单帧图片。"
        case .dimensions: "图片单边不能超过 16,000 像素，总像素不能超过 2,400 万。"
        case .recognition: "二维码识别失败，请尝试其他图片。"
        case .tooManyCodes: "一张图片最多支持 256 个二维码，请先裁剪图片。"
        }
    }
}

nonisolated enum QRCodeScanner {
    private static let maxCodes = 256

    @concurrent static func scan(_ url: URL) async throws -> QRCodeScan {
        try Task.checkCancellation()
        let image = try decode(read(url))
        try Task.checkCancellation()
        var request = DetectBarcodesRequest()
        request.symbologies = [.qr]
        let observations: [BarcodeObservation]
        do {
            observations = try await request.perform(on: image)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw QRCodeScanError.recognition
        }
        try Task.checkCancellation()
        let codes = try detections(observations.lazy.map { ($0.boundingBox.verticallyFlipped().cgRect, $0.payloadString) })
        try Task.checkCancellation()
        return QRCodeScan(image: image, codes: codes)
    }

    private static func read(_ url: URL) throws -> Data {
        do {
            let data = try LocalFileSnapshot.read(url, maximumSize: 64 << 20)
            guard !data.isEmpty else { throw QRCodeScanError.format }
            return data
        } catch let failure as LocalFileSnapshot.Failure {
            switch failure {
            case .localFile: throw QRCodeScanError.localFile
            case .read: throw QRCodeScanError.read
            case .oversized: throw QRCodeScanError.oversized
            case .changed: throw QRCodeScanError.changed
            }
        }
    }

    private static func decode(_ data: Data) throws -> CGImage {
        try Task.checkCancellation()
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String?,
              [UTType.png.identifier, UTType.jpeg.identifier, UTType.heic.identifier].contains(type),
              CGImageSourceGetStatus(source) == .statusComplete else { throw QRCodeScanError.format }
        guard CGImageSourceGetCount(source) == 1 else { throw QRCodeScanError.multipleFrames }
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { throw QRCodeScanError.format }
        guard width <= 16_000, height <= 16_000, width * height <= 24_000_000 else { throw QRCodeScanError.dimensions }
        try Task.checkCancellation()
        // Decode and orient once so the preview and Vision share the same pixels.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(4096, max(width, height)),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              image.width <= 4096, image.height <= 4096 else { throw QRCodeScanError.format }
        return image
    }

    static func detections(_ observations: some Collection<(CGRect, String?)>) throws -> [QRCodeDetection] {
        guard observations.count <= maxCodes else { throw QRCodeScanError.tooManyCodes }
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        typealias Item = (box: CGRect, text: String?)
        func precedesHorizontally(_ lhs: Item, _ rhs: Item) -> Bool {
            if lhs.box.midX != rhs.box.midX { return lhs.box.midX < rhs.box.midX }
            if lhs.box.midY != rhs.box.midY { return lhs.box.midY < rhs.box.midY }
            if lhs.box.width != rhs.box.width { return lhs.box.width < rhs.box.width }
            if lhs.box.height != rhs.box.height { return lhs.box.height < rhs.box.height }
            return (lhs.text ?? "").utf8.lexicographicallyPrecedes((rhs.text ?? "").utf8)
        }
        let sorted: [Item] = observations.compactMap { rect, text -> Item? in
            guard rect.size.width > 0, rect.size.height > 0, rect.minX.isFinite,
                  rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite else { return nil }
            let box = rect.intersection(unit)
            guard !box.isEmpty else { return nil }
            return (box, text?.isEmpty == true ? nil : text)
        }.sorted { $0.box.midY == $1.box.midY ? precedesHorizontally($0, $1) : $0.box.midY < $1.box.midY }
        var result = [QRCodeDetection]()
        var remaining = sorted[...]
        // Group against the first center in each row. A tolerance inside a sort comparator is not transitive.
        while let first = remaining.first {
            let row = remaining.prefix { $0.box.midY - first.box.midY <= min(first.box.height, $0.box.height) / 4 }
            for item in row.sorted(by: precedesHorizontally) {
                result.append(QRCodeDetection(id: result.count + 1, bounds: item.box, text: item.text))
            }
            remaining = remaining.dropFirst(row.count)
        }
        return result
    }
}
