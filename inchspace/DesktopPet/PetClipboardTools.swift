import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import UniformTypeIdentifiers

nonisolated enum PetClipboardError: LocalizedError {
    case changed, open, file, image, save, noText, json, qr, ping

    var errorDescription: String? {
        switch self {
        case .changed: "剪贴板内容已更改。"
        case .open: "无法在浏览器中打开此链接。"
        case .file: "路径不存在或无法访问。"
        case .image: "无法读取图片，请尝试体积较小的 PNG 或 JPEG 图片。"
        case .save: "无法保存图片，请检查目标位置。"
        case .noText: "没有识别到文字，请换一张更清晰的图片。"
        case .json: "JSON 校验未通过，请检查语法和嵌套层数。"
        case .qr: "网址太长或无法生成二维码。"
        case .ping: "无法启动 Ping。"
        }
    }
}

nonisolated enum PetClipboardTools {
    static func timeStrings(_ date: Date, zone: TimeZone = .current) -> (String, String) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        let milliseconds = (date.timeIntervalSince1970 * 1000).rounded().truncatingRemainder(dividingBy: 1000) != 0
        formatter.dateFormat = milliseconds ? "yyyy-MM-dd HH:mm:ss.SSS" : "yyyy-MM-dd HH:mm:ss"
        let local = formatter.string(from: date)
        formatter.timeZone = .gmt
        formatter.dateFormat = milliseconds ? "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'" : "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return (local, formatter.string(from: date))
    }

    static func trackingURL(_ number: String) -> URL? {
        guard number.range(of: #"^[A-Z0-9]{10,20}$"#, options: .regularExpression) != nil else { return nil }
        return URL(string: "https://www.kuaidi100.com/chaxun?nu=\(number)")
    }

    /// Validate first, then rewrite whitespace only. Re-encoding a dictionary can drop duplicate keys
    /// or round a large numeric identifier. Ignore structural characters inside quoted strings.
    static func formattedJSON(_ input: String) throws -> String {
        guard input.utf8.count <= PetClipboardValue.textLimit,
              (try? JSONSerialization.jsonObject(with: Data(input.utf8))) != nil else { throw PetClipboardError.json }
        var output = ""
        var quoted = false, escaped = false, depth = 0
        func newline() { output += "\n" + String(repeating: "  ", count: depth) }
        var previous: Unicode.Scalar?
        for scalar in input.unicodeScalars {
            if quoted {
                if !escaped && scalar == "\"" { quoted = false }
                escaped = !escaped && scalar == "\\"
            } else {
                if scalar.properties.isWhitespace { continue }
                let opening = previous == "{" || previous == "["
                if scalar == "}" || scalar == "]" {
                    guard previous != ",", depth > 0 else { throw PetClipboardError.json }
                    depth -= 1
                    if !opening { newline() }
                } else {
                    if previous == "," || opening { newline() }
                    if scalar == "{" || scalar == "[" { depth += 1 }
                    if scalar == "\"" { quoted = true }
                }
            }
            guard depth <= 64, output.utf8.count <= 2_000_000 else { throw PetClipboardError.json }
            output.unicodeScalars.append(scalar)
            if scalar == ":" && !quoted { output += " " }
            previous = scalar
        }
        return output
    }

    static func qrCode(for url: URL) throws -> CGImage {
        guard url.absoluteString.utf8.count <= 2331 else { throw PetClipboardError.qr }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let code = filter.outputImage, !code.extent.isEmpty else { throw PetClipboardError.qr }
        let padded = code.composited(over: CIImage(color: .white)).cropped(to: code.extent.insetBy(dx: -4, dy: -4))
        let scale = max(3, floor(512 / padded.extent.width))
        let scaled = padded.samplingNearest().transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let image = CIContext().createCGImage(scaled, from: scaled.extent) else { throw PetClipboardError.qr }
        return image
    }

    static func image(from data: Data, maxPixels: Int? = nil) throws -> CGImage {
        guard data.count <= 64 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...16000).contains(width), (1...16000).contains(height), width * height <= 24_000_000,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels ?? max(width, height)
              ] as CFDictionary) else { throw PetClipboardError.image }
        return image
    }

    static func save(_ image: CGImage, to url: URL) throws {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw PetClipboardError.save
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw PetClipboardError.save }
        try PetFileBatch.stagedResult(url) { temporary in
            try (data as Data).write(to: temporary, options: .withoutOverwriting)
        }
    }

    @concurrent static func file(at path: String) async throws -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &directory) else { throw PetClipboardError.file }
        return URL(fileURLWithPath: expanded, isDirectory: directory.boolValue)
    }

    /// One explicit echo request to an IP literal. No shell, host lookup or output capture.
    static func ping(_ address: String) async throws -> Bool {
        let process = Process()
        guard PetClipboardValue.isAddress(address) else { throw PetClipboardError.ping }
        process.executableURL = URL(fileURLWithPath: address.contains(":") ? "/sbin/ping6" : "/sbin/ping")
        process.arguments = ["-n", "-c", "1", address]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus == 0) }
            do { try process.run() } catch { continuation.resume(throwing: PetClipboardError.ping); return }
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                if process.isRunning { process.terminate() }
            }
        }
    }
}
