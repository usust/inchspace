import Foundation
import ImageIO
import UniformTypeIdentifiers

/// This is the entire public projection. No metadata dictionaries, file URLs or image data leave the scan.
nonisolated struct ImageMetadataReport: Equatable, Sendable {
    enum Format: String, Sendable { case png = "PNG", jpeg = "JPEG", heic = "HEIC" }

    enum Category: String, CaseIterable, Identifiable, Sendable {
        case location = "定位", dateTime = "日期时间", device = "设备", author = "作者与版权", description = "说明与注释"
        var id: Self { self }
    }

    enum Status: String, Sendable { case found = "已发现", notFound = "未发现", unknown = "无法判定" }

    let format: Format
    /// Display dimensions after applying the orientation tag.
    let width: Int
    let height: Int
    let byteCount: Int
    let statuses: [Category: Status]

    func status(_ category: Category) -> Status { statuses[category] ?? .unknown }
}

nonisolated enum ImageMetadataScanError: LocalizedError, Sendable {
    case localFile, read, changed, oversized, format, multipleFrames, dimensions

    var errorDescription: String? {
        switch self {
        case .localFile: "请选择已下载到本机的普通图片文件，不支持符号链接。"
        case .read: "无法读取图片，请检查文件位置和读取权限。"
        case .changed: "读取时图片已发生变化，请重新选择。"
        case .oversized: "图片文件不能超过 64 MiB。"
        case .format: "无法检查图片，请选择完整的 PNG、JPEG 或 HEIC 图片。"
        case .multipleFrames: "不支持多帧图片，请先导出单帧图片。"
        case .dimensions: "图片单边不能超过 16,000 像素，总像素不能超过 2,400 万。"
        }
    }
}

nonisolated enum ImageMetadataScanner {
    typealias Category = ImageMetadataReport.Category
    typealias Status = ImageMetadataReport.Status

    @concurrent static func inspect(_ url: URL) async throws -> ImageMetadataReport {
        let data: Data
        do {
            data = try LocalFileSnapshot.read(url, maximumSize: 64 << 20)
        } catch let failure as LocalFileSnapshot.Failure {
            switch failure {
            case .localFile: throw ImageMetadataScanError.localFile
            case .read: throw ImageMetadataScanError.read
            case .changed: throw ImageMetadataScanError.changed
            case .oversized: throw ImageMetadataScanError.oversized
            }
        }

        try Task.checkCancellation()
        let format = try containerFormat(data)
        let expected: UTType = switch format {
        case .png: .png
        case .jpeg: .jpeg
        case .heic: .heic
        }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              CGImageSourceGetType(source) as String? == expected.identifier,
              CGImageSourceGetStatus(source) == .statusComplete else { throw ImageMetadataScanError.format }
        let frames = CGImageSourceGetCount(source)
        guard frames > 0 else { throw ImageMetadataScanError.format }
        guard frames == 1 else { throw ImageMetadataScanError.multipleFrames }
        try Task.checkCancellation()
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else {
            throw ImageMetadataScanError.format
        }
        guard width <= 16_000, height <= 16_000, width * height <= 24_000_000 else {
            throw ImageMetadataScanError.dimensions
        }
        let orientation = properties[kCGImagePropertyOrientation] ?? 1
        guard let value = orientation as? Int, (1...8).contains(value) else { throw ImageMetadataScanError.format }
        let detected = statuses(in: properties)
        try Task.checkCancellation()
        return ImageMetadataReport(format: format, width: value >= 5 ? height : width, height: value >= 5 ? width : height,
                                   byteCount: data.count, statuses: detected)
    }

    // ImageIO may report a complete source after reading only the header. Catch obvious truncation
    // without decoding pixels or claiming to verify the integrity of the compressed image.
    private static func containerFormat(_ data: Data) throws -> ImageMetadataReport.Format {
        if data.starts(with: [0xFF, 0xD8, 0xFF]), data.suffix(2).elementsEqual([0xFF, 0xD9]) { return .jpeg }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
           data.suffix(12).elementsEqual([0, 0, 0, 0, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82]) { return .png }
        guard data.dropFirst(4).starts(with: "ftyp".utf8) else { throw ImageMetadataScanError.format }

        // HEIC uses ISO BMFF boxes. Only check top-level boundaries, including extended sizes.
        try data.withUnsafeBytes { bytes in
            var start = 0, hasMetadata = false, hasMedia = false
            while start < bytes.count {
                try Task.checkCancellation()
                let remaining = bytes.count - start
                guard remaining >= 8 else { throw ImageMetadataScanError.format }
                let size = UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: start, as: UInt32.self))
                let type = bytes[(start + 4)..<(start + 8)]
                let length: UInt64
                switch size {
                case 0: length = UInt64(remaining)  // The last box may extend to the end of the file.
                case 1:
                    guard remaining >= 16 else { throw ImageMetadataScanError.format }
                    length = UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: start + 8, as: UInt64.self))
                default: length = UInt64(size)
                }
                let header = size == 1 ? 16 : 8
                guard length >= header, length <= remaining else { throw ImageMetadataScanError.format }
                if length > header {
                    if type.elementsEqual("meta".utf8) { hasMetadata = true }
                    if type.elementsEqual("mdat".utf8) { hasMedia = true }
                }
                start += Int(length)
            }
            guard hasMetadata, hasMedia else { throw ImageMetadataScanError.format }
        }
        return .heic
    }

    /// Only selected, common ImageIO properties are covered. Missing keys make no statement about
    /// unknown namespaces, embedded resources, sidecars or information visible in the picture itself.
    static func statuses(in properties: [CFString: Any]) -> [Category: Status] {
        var result = Dictionary(uniqueKeysWithValues: Category.allCases.map { ($0, Status.notFound) })
        func check(_ group: CFString, _ category: Category, _ keys: [CFString],
                   containsData: (Any) -> Bool = ImageMetadataScanner.hasText) {
            guard result[category] != .found, let raw = properties[group] else { return }
            guard let fields = raw as? NSDictionary else {
                result[category] = .unknown
                return
            }
            for key in keys {
                guard let value = fields[key] else { continue }
                let found = containsData(value)
                result[category] = found ? .found : .unknown
                if found { return }
            }
        }

        check(kCGImagePropertyGPSDictionary, .location, [kCGImagePropertyGPSLatitude, kCGImagePropertyGPSDestLatitude]) {
            coordinate($0, limit: 90)
        }
        check(kCGImagePropertyGPSDictionary, .location, [kCGImagePropertyGPSLongitude, kCGImagePropertyGPSDestLongitude]) {
            coordinate($0, limit: 180)
        }
        check(kCGImagePropertyGPSDictionary, .location, [kCGImagePropertyGPSAltitude]) { coordinate($0) }
        // A direction or reference without its corresponding coordinate is inconclusive.
        check(kCGImagePropertyGPSDictionary, .location, [kCGImagePropertyGPSLatitudeRef, kCGImagePropertyGPSLongitudeRef,
              kCGImagePropertyGPSDestLatitudeRef, kCGImagePropertyGPSDestLongitudeRef, kCGImagePropertyGPSAltitudeRef]) { _ in false }
        check(kCGImagePropertyGPSDictionary, .location, [kCGImagePropertyGPSAreaInformation])
        check(kCGImagePropertyIPTCDictionary, .location, [kCGImagePropertyIPTCCity, kCGImagePropertyIPTCSubLocation,
              kCGImagePropertyIPTCProvinceState, kCGImagePropertyIPTCCountryPrimaryLocationName,
              kCGImagePropertyIPTCCountryPrimaryLocationCode, kCGImagePropertyIPTCContentLocationName,
              kCGImagePropertyIPTCContentLocationCode])
        check(kCGImagePropertyIPTCDictionary, .location,
              [kCGImagePropertyIPTCExtLocationCreated, kCGImagePropertyIPTCExtLocationShown], containsData: hasPlace)

        check(kCGImagePropertyGPSDictionary, .dateTime, [kCGImagePropertyGPSDateStamp, kCGImagePropertyGPSTimeStamp])
        check(kCGImagePropertyExifDictionary, .dateTime, [kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifDateTimeDigitized])
        check(kCGImagePropertyTIFFDictionary, .dateTime, [kCGImagePropertyTIFFDateTime])
        check(kCGImagePropertyPNGDictionary, .dateTime, [kCGImagePropertyPNGCreationTime, kCGImagePropertyPNGModificationTime])
        check(kCGImagePropertyIPTCDictionary, .dateTime, [kCGImagePropertyIPTCDateCreated, kCGImagePropertyIPTCTimeCreated,
              kCGImagePropertyIPTCDigitalCreationDate, kCGImagePropertyIPTCDigitalCreationTime])

        check(kCGImagePropertyTIFFDictionary, .device, [kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel, kCGImagePropertyTIFFHostComputer])
        check(kCGImagePropertyExifDictionary, .device, [kCGImagePropertyExifBodySerialNumber, kCGImagePropertyExifLensMake,
              kCGImagePropertyExifLensModel, kCGImagePropertyExifLensSerialNumber])
        check(kCGImagePropertyExifAuxDictionary, .device, [kCGImagePropertyExifAuxLensModel, kCGImagePropertyExifAuxSerialNumber,
              kCGImagePropertyExifAuxLensSerialNumber])

        check(kCGImagePropertyTIFFDictionary, .author, [kCGImagePropertyTIFFArtist, kCGImagePropertyTIFFCopyright])
        check(kCGImagePropertyExifDictionary, .author, [kCGImagePropertyExifCameraOwnerName])
        check(kCGImagePropertyExifAuxDictionary, .author, [kCGImagePropertyExifAuxOwnerName])
        check(kCGImagePropertyPNGDictionary, .author, [kCGImagePropertyPNGAuthor, kCGImagePropertyPNGCopyright])
        check(kCGImagePropertyIPTCDictionary, .author, [kCGImagePropertyIPTCByline, kCGImagePropertyIPTCCopyrightNotice,
              kCGImagePropertyIPTCCredit, kCGImagePropertyIPTCWriterEditor])
        check(kCGImagePropertyIPTCDictionary, .author, [kCGImagePropertyIPTCCreatorContactInfo]) { value in
            guard let contact = value as? NSDictionary else { return false }
            return [kCGImagePropertyIPTCContactInfoAddress, kCGImagePropertyIPTCContactInfoCity,
                    kCGImagePropertyIPTCContactInfoStateProvince, kCGImagePropertyIPTCContactInfoCountry,
                    kCGImagePropertyIPTCContactInfoPostalCode, kCGImagePropertyIPTCContactInfoEmails,
                    kCGImagePropertyIPTCContactInfoPhones, kCGImagePropertyIPTCContactInfoWebURLs].contains {
                contact[$0].map(hasText) == true
            }
        }

        check(kCGImagePropertyExifDictionary, .description, [kCGImagePropertyExifUserComment])
        check(kCGImagePropertyTIFFDictionary, .description, [kCGImagePropertyTIFFImageDescription, kCGImagePropertyTIFFDocumentName])
        check(kCGImagePropertyPNGDictionary, .description, [kCGImagePropertyPNGComment, kCGImagePropertyPNGDescription, kCGImagePropertyPNGTitle])
        check(kCGImagePropertyIPTCDictionary, .description, [kCGImagePropertyIPTCCaptionAbstract, kCGImagePropertyIPTCHeadline,
              kCGImagePropertyIPTCKeywords, kCGImagePropertyIPTCObjectName])
        return result
    }

    private static func hasText(_ value: Any) -> Bool {
        func nonblank(_ field: Any) -> Bool {
            guard let text = field as? String else { return false }
            return text.unicodeScalars.prefix(1024).contains {
                !$0.properties.isWhitespace && !$0.properties.isDefaultIgnorableCodePoint && $0.properties.generalCategory != .control
            }
        }
        // IPTC bylines, keywords and place names can be repeatable text fields.
        if let list = value as? NSArray { return list.prefix(64).contains(where: nonblank) }
        return nonblank(value)
    }

    private static func coordinate(_ value: Any, limit: Double = .greatestFiniteMagnitude) -> Bool {
        // Latitude and longitude zero are valid. Bridged booleans are not coordinates.
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
        return abs(number.doubleValue) <= limit
    }

    private static func hasPlace(_ value: Any) -> Bool {
        func knownPlace(_ item: Any) -> Bool {
            guard let place = item as? NSDictionary else { return false }
            let names = [kCGImagePropertyIPTCExtLocationCity, kCGImagePropertyIPTCExtLocationSublocation,
                         kCGImagePropertyIPTCExtLocationProvinceState, kCGImagePropertyIPTCExtLocationCountryName,
                         kCGImagePropertyIPTCExtLocationCountryCode, kCGImagePropertyIPTCExtLocationWorldRegion,
                         kCGImagePropertyIPTCExtLocationLocationName]
            return names.contains { place[$0].map(hasText) == true }
                || place[kCGImagePropertyIPTCExtLocationGPSLatitude].map { coordinate($0, limit: 90) } == true
                || place[kCGImagePropertyIPTCExtLocationGPSLongitude].map { coordinate($0, limit: 180) } == true
                || place[kCGImagePropertyIPTCExtLocationGPSAltitude].map { coordinate($0) } == true
        }
        if let list = value as? NSArray { return list.prefix(64).contains(where: knownPlace) }
        return knownPlace(value)
    }
}
