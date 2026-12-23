import CoreGraphics
import Foundation

/// The report retains only geometric measurements and one-based page numbers.
nonisolated struct PDFPageSizeReport: Sendable {
    enum Orientation: String, CaseIterable, Sendable {
        case portrait = "纵向", landscape = "横向", square = "正方形"
    }

    /// Rounded, oriented dimensions are the group key. Paper names are labels only.
    struct Size: Hashable, Sendable {
        let widthTenths: Int
        let heightTenths: Int

        var width: Double { Double(widthTenths) / 10 }
        var height: Double { Double(heightTenths) / 10 }
        var label: String { String(format: "%.1f × %.1f 毫米", width, height) }
        var orientation: Orientation {
            if widthTenths == heightTenths { return .square }
            return widthTenths < heightTenths ? .portrait : .landscape
        }

        /// Each side of the rounded size must be within 1 mm, in either orientation.
        var paper: String? {
            let short = min(widthTenths, heightTenths), long = max(widthTenths, heightTenths)
            let formats = [("A3", 2970, 4200), ("A4", 2100, 2970), ("A5", 1480, 2100),
                           ("Letter", 2159, 2794), ("Legal", 2159, 3556)]
            return formats.first { abs(short - $0.1) <= 10 && abs(long - $0.2) <= 10 }?.0
        }
    }

    struct Page: Identifiable, Equatable, Sendable {
        let number: Int
        let size: Size?
        let mediaSize: Size?
        let rotation: Int?
        let isCropped: Bool
        var id: Int { number }
    }

    struct Group: Identifiable, Equatable, Sendable {
        let size: Size
        let pageNumbers: [Int]
        var id: Size { size }
    }

    let id = UUID()
    let pages: [Page]
    let groups: [Group]
    let mainSize: Size?
    let unknownCount: Int
    let croppedCount: Int

    init(pages: [Page]) {
        self.pages = pages
        var numbers: [Size: [Int]] = [:]
        var unknown = 0, cropped = 0
        for page in pages {
            guard let size = page.size else { unknown += 1; continue }
            numbers[size, default: []].append(page.number)
            if page.isCropped { cropped += 1 }
        }
        unknownCount = unknown
        croppedCount = cropped
        groups = numbers.map { Group(size: $0.key, pageNumbers: $0.value) }.sorted {
            if $0.pageNumbers.count != $1.pageNumbers.count { return $0.pageNumbers.count > $1.pageNumbers.count }
            return $0.pageNumbers[0] < $1.pageNumbers[0]
        }
        if let first = groups.first, first.pageNumbers.count != groups.dropFirst().first?.pageNumbers.count {
            mainSize = first.size
        } else {
            mainSize = nil
        }
    }
}

nonisolated enum PDFPageSizeScanError: LocalizedError, Sendable {
    case localFile, read, changed, oversized, format, encrypted, pageCount

    var errorDescription: String? {
        switch self {
        case .localFile: "请选择已下载到本机的普通 PDF 文件，不支持符号链接。"
        case .read: "无法读取 PDF，请检查文件位置和读取权限。"
        case .changed: "读取时 PDF 已发生变化，请重新选择。"
        case .oversized: "PDF 文件不能超过 64 MiB。"
        case .format: "无法读取 PDF 结构，请选择完整的 PDF 文件。"
        case .encrypted: "不支持加密的 PDF，请选择未加密的文件。"
        case .pageCount: "仅支持 1–2,000 页的 PDF。"
        }
    }
}

nonisolated enum PDFPageSizeScanner {
    private typealias Page = PDFPageSizeReport.Page
    private typealias Size = PDFPageSizeReport.Size

    @concurrent static func inspect(_ url: URL) async throws -> PDFPageSizeReport {
        let data: Data
        do {
            data = try LocalFileSnapshot.read(url, maximumSize: 64 << 20)
        } catch let failure as LocalFileSnapshot.Failure {
            switch failure {
            case .localFile: throw PDFPageSizeScanError.localFile
            case .read: throw PDFPageSizeScanError.read
            case .changed: throw PDFPageSizeScanError.changed
            case .oversized: throw PDFPageSizeScanError.oversized
            }
        }

        try Task.checkCancellation()
        // Quartz can recover truncated files. Check the basic envelope without
        // interpreting content streams or attempting a full integrity check.
        guard data.starts(with: "%PDF-".utf8),
              let end = data.suffix(1024).lastIndex(where: { ![0, 9, 10, 12, 13, 32].contains($0) }),
              data[...end].suffix(5).elementsEqual("%%EOF".utf8),
              let provider = CGDataProvider(data: data as CFData),
              let document = CGPDFDocument(provider) else { throw PDFPageSizeScanError.format }
        guard !document.isEncrypted else { throw PDFPageSizeScanError.encrypted }
        let count = document.numberOfPages
        guard (1...2_000).contains(count) else { throw PDFPageSizeScanError.pageCount }

        var pages: [Page] = []
        pages.reserveCapacity(count)
        for number in 1...count {
            try Task.checkCancellation()
            let measured = document.page(at: number).flatMap { measure($0, number: number) }
            pages.append(measured ?? Page(number: number, size: nil, mediaSize: nil, rotation: nil, isCropped: false))
        }
        let report = PDFPageSizeReport(pages: pages)
        try Task.checkCancellation()
        return report
    }

    // getBoxRect and rotationAngle can silently substitute defaults for malformed
    // values. Resolve each inheritable key independently, including explicit nulls.
    private static func measure(_ page: CGPDFPage, number: Int) -> Page? {
        guard let leaf = page.dictionary else { return nil }
        // The dictionary and its ancestors are borrowed Core Graphics pointers.
        defer { withExtendedLifetime(page) {} }
        var node = leaf
        var visited = Set<CGPDFDictionaryRef>()
        var mediaBox: CGRect?, cropBox: CGRect?, angle: Int?
        while true {
            guard visited.count < 64, visited.insert(node).inserted else { return nil }
            if mediaBox == nil, CGPDFDictionaryGetObject(node, "MediaBox", nil) {
                guard let box = rectangle(node, "MediaBox") else { return nil }
                mediaBox = box
            }
            if cropBox == nil, CGPDFDictionaryGetObject(node, "CropBox", nil) {
                guard let box = rectangle(node, "CropBox") else { return nil }
                cropBox = box
            }
            if angle == nil, CGPDFDictionaryGetObject(node, "Rotate", nil) {
                var degrees: CGPDFInteger = 0
                guard CGPDFDictionaryGetInteger(node, "Rotate", &degrees), degrees.isMultiple(of: 90) else { return nil }
                angle = (degrees % 360 + 360) % 360
            }
            guard CGPDFDictionaryGetObject(node, "Parent", nil) else { break }
            var parent: CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(node, "Parent", &parent), let parent else { return nil }
            node = parent
        }
        guard let media = mediaBox else { return nil }
        let visible = media.intersection(cropBox ?? media)
        guard !visible.isNull, !visible.isEmpty else { return nil }

        // UserUnit is local to the page. One default user space unit is 1/72 inch.
        var unit: CGPDFReal = 1
        if CGPDFDictionaryGetObject(leaf, "UserUnit", nil) {
            guard CGPDFDictionaryGetNumber(leaf, "UserUnit", &unit), unit.isFinite, unit > 0 else { return nil }
        }
        let rotation = angle ?? 0
        func tenths(_ points: CGFloat) -> Int? {
            let value = (points * unit * 254 / 72).rounded()
            // Preserve resolution below one tenth of a millimetre, even after
            // converting a group key back to display units. Reject huge scales.
            guard value > 0, value.ulp < 1 else { return nil }
            return Int(exactly: value)
        }
        func size(_ rect: CGRect) -> Size? {
            guard let w = tenths(rect.width), let h = tenths(rect.height) else { return nil }
            if rotation == 90 || rotation == 270 { return Size(widthTenths: h, heightTenths: w) }
            return Size(widthTenths: w, heightTenths: h)
        }
        guard let outer = size(media), let inner = size(visible) else { return nil }
        return Page(number: number, size: inner, mediaSize: outer, rotation: rotation, isCropped: visible != media)
    }

    private static func rectangle(_ node: CGPDFDictionaryRef, _ key: String) -> CGRect? {
        var array: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(node, key, &array), let array, CGPDFArrayGetCount(array) == 4 else { return nil }
        var points = [CGPDFReal](repeating: 0, count: 4)
        for index in points.indices {
            guard CGPDFArrayGetNumber(array, index, &points[index]), points[index].isFinite else { return nil }
        }
        let width = abs(points[2] - points[0]), height = abs(points[3] - points[1])
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        return CGRect(x: min(points[0], points[2]), y: min(points[1], points[3]), width: width, height: height)
    }
}
