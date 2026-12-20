import Darwin
import Foundation
import NaturalLanguage

/// Classification only. Don't resolve hosts or touch a path (even a mounted network share) here.
nonisolated enum PetClipboardValue: Equatable, Sendable {
    case english(String), website(URL), address(String), path(String), json(String), timestamp(Date)
    case base64(String), color(PetClipboardColor), tracking(String), image

    var type: PetClipboardType {
        switch self {
        case .english: .english
        case .website: .website
        case .address: .address
        case .path: .path
        case .json: .json
        case .timestamp: .timestamp
        case .base64: .base64
        case .color: .color
        case .tracking: .tracking
        case .image: .image
        }
    }

    static let textLimit = 64 * 1024

    static func recognize(_ input: String) -> Self? {
        guard input.utf8.count <= textLimit else { return nil }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isSensitive(text) else { return nil }
        if looksLikeJSON(text) { return .json(text) }
        if let color = PetClipboardColor(text) { return .color(color) }
        if isAddress(text) { return .address(text) }
        if [10, 13].contains(text.utf8.count), text.utf8.allSatisfy({ (48...57).contains($0) }), let value = Double(text) {
            let seconds = text.count == 13 ? value / 1000 : value
            if (1_000_000_000..<4_102_444_800).contains(seconds) { return .timestamp(Date(timeIntervalSince1970: seconds)) }
        }
        if let number = trackingNumber(text) { return .tracking(number) }
        if !text.contains(where: \.isNewline), text.utf8.count <= 4096 {
            if (text.hasPrefix("/") && !text.hasPrefix("//")) || text.hasPrefix("~/") { return .path(text) }
            if text.hasPrefix("file://"), let url = URL(string: text), url.isFileURL,
               [nil, "", "localhost"].contains(url.host), url.path.hasPrefix("/"), !url.path.hasPrefix("//"),
               !isSensitive(url.path) { return .path(url.path) }
            if looksLikeFileName(text) { return nil }
            if let website = websiteURL(text) { return .website(website) }
        }
        if let decoded = decode(text) { return isSensitive(decoded) ? nil : .base64(decoded) }
        guard text.utf8.count <= 4096, !text.contains("://"), !PetTextTools.looksLikeCode(text),
              text.range(of: #"^[a-zA-Z'“\"(][a-zA-Z0-9 ,.!?;:'’“”\"()\-\r\n]+$"#, options: .regularExpression) != nil,
              text.range(of: #"[0-9]{4}"#, options: .regularExpression) == nil else { return nil }
        let words = text.split(whereSeparator: { !$0.isLetter })
        guard words.joined().count >= 4, words.allSatisfy({ $0.count <= 35 }),
              words.count > 1 || text.dropFirst().allSatisfy(\.isLowercase),
              NLLanguageRecognizer.dominantLanguage(for: text) == .english else { return nil }
        return .english(text)
    }

    static func isAddress(_ text: String) -> Bool {
        // inet_pton requires dotted decimal for IPv4. Legacy parsers also accept a single
        // decimal integer and would mistake dates, verification codes and phone numbers for IPs.
        guard text.utf8.count <= 45, !text.utf8.contains(0) else { return false }
        var address = in6_addr()
        return inet_pton(text.contains(":") ? AF_INET6 : AF_INET, text, &address) == 1
    }

    static func looksLikeJSON(_ text: String) -> Bool {
        // Keep malformed arrays/objects eligible for validation, without treating a log
        // prefix, Markdown link, or code block as a JSON object.
        if text.hasPrefix("{"), text.hasSuffix("}") {
            let next = text.dropFirst().first { !$0.isWhitespace }
            return next == "\"" || next == "}"
        }
        guard text.hasPrefix("["), text.hasSuffix("]") else { return false }
        let body = text.dropFirst().drop(while: { $0.isWhitespace })
        guard let first = body.first else { return false }
        return #"[{"]-"#.contains(first) || first.isNumber || ["true", "false", "null"].contains(where: body.hasPrefix)
    }

    static func isSensitive(_ text: String) -> Bool {
        guard !text.contains("\0") else { return true }
        let decoded = text.contains("%") ? text.removingPercentEncoding ?? text : text
        return sensitivePatterns.contains {
            text.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil ||
                (decoded != text && decoded.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil)
        }
    }

    private static let sensitivePatterns = [
        #"(?:https?|ftp)://[^\s/?#]*@"#,
        #"密码|口令|验证码|密钥|助记词|授权码|password|passwd|passphrase|secret|private[ _-]?key|api[ _-]?key|access[ _-]?key"#,
        #"\b(?:bearer|otp|pin|pwd|token|cookie|session|authorization|auth|credentials?|verification code|security code|recovery phrase|one.time code)\b"#,
        #"(?:token|signature|sig|auth|sessionid)[\"']?\s*[:=]|[?&#](?:key|code|ticket|jwt)="#,
        #"\b(?:gh[pousr]_|github_pat_|sk-|xox[baprs]-|AKIA)[\w-]{6,}|\beyJ[\w-]+\.[\w-]+\."#,
        #"(?:^|/)(?:\.ssh|\.env|id_rsa|id_ed25519|\.aws)(?:\b|$)|\.(pem|p12|key|keychain|kdbx)$"#
    ]

    private static func websiteURL(_ text: String) -> URL? {
        guard !text.contains(where: \.isWhitespace), !text.contains("\\"), !text.contains("@"),
              text.contains("://") || text.contains(".") else { return nil }
        let explicit = text.contains("://")
        let target = explicit ? text : "https://" + text
        guard let parts = URLComponents(string: target), ["https", "http"].contains(parts.scheme?.lowercased()),
              let url = parts.url, let host = url.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              explicit || host.range(of: #"^(?:[a-zA-Z0-9-]+\.)+[a-zA-Z]{2,63}$"#, options: .regularExpression) != nil else { return nil }
        return url
    }

    private static func looksLikeFileName(_ text: String) -> Bool {
        !text.contains("/") && !text.contains("?") && !text.contains("#") && !text.lowercased().hasPrefix("www.") &&
            commonFileExtensions.contains((text as NSString).pathExtension.lowercased())
    }

    private static let commonFileExtensions: Set<String> = [
        "swift", "js", "jsx", "ts", "tsx", "py", "cs", "rs", "java", "cpp", "php", "sh", "rb", "css", "html",
        "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pdf", "txt", "md", "rtf", "csv", "plist", "xml", "json",
        "ini", "sql", "log", "yaml", "yml", "png", "jpg", "jpeg", "gif", "svg", "heic", "webp", "mov", "mkv",
        "mpg", "wav", "flac", "zip", "rar", "gz", "tar", "dmg", "pkg", "exe", "appiconset", "xcodeproj"
    ]

    private static func trackingNumber(_ text: String) -> String? {
        guard text.utf8.count <= 80 else { return nil }
        let upper = text.uppercased()
        // Avoid handing arbitrary account, phone or bank card numbers to a tracking site.
        let pattern = #"^(?:(?:SF|JD[VX]?|YT|YTO|JT|ZTO|STO|EMS|DBL|ANE)[0-9]{9,17}|[A-Z]{2}[0-9]{9}[A-Z]{2}|1Z[0-9A-Z]{16}|(?:73|75|77|78|88|98)[0-9]{11,13})$"#
        if upper.range(of: pattern, options: .regularExpression) != nil { return upper }
        if let label = upper.range(of: #"^(?:快递单号|运单号|物流单号|快递单|单号)[：: ]*"#, options: .regularExpression) {
            let number = String(upper[label.upperBound...])
            if number.range(of: #"^[A-Z0-9]{10,20}$"#, options: .regularExpression) != nil { return number }
        }
        return nil
    }

    private static func decode(_ text: String) -> String? {
        guard text.utf8.count >= 8, !text.contains(" "), !text.contains(".") else { return nil }
        var encoded = text.filter { !$0.isNewline }.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: encoded), data.base64EncodedString() == encoded,
              let result = String(data: data, encoding: .utf8), !result.isEmpty,
              result.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) || $0.properties.isWhitespace }) else { return nil }
        return result
    }
}

nonisolated struct PetClipboardColor: Equatable, Sendable {
    let red, green, blue, alpha: Int

    init?(_ input: String) {
        guard input.count <= 64 else { return nil }
        let value = input.lowercased()
        if value.first == "#" {
            var hex = String(value.dropFirst())
            guard [3, 4, 6, 8].contains(hex.count), hex.allSatisfy(\.isHexDigit) else { return nil }
            if hex.count <= 4 { hex = hex.map { "\($0)\($0)" }.joined() }
            if hex.count == 6 { hex += "ff" }
            guard let bytes = Int(hex, radix: 16) else { return nil }
            (red, green, blue, alpha) = (bytes >> 24, bytes >> 16 & 255, bytes >> 8 & 255, bytes & 255)
        } else {
            let rgba = value.hasPrefix("rgba(")
            guard rgba || value.hasPrefix("rgb("), value.hasSuffix(")") else { return nil }
            let fields = value.dropFirst(rgba ? 5 : 4).dropLast().split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count == (rgba ? 4 : 3), let r = Int(fields[0]), let g = Int(fields[1]), let b = Int(fields[2]),
                  [r, g, b].allSatisfy({ (0...255).contains($0) }), let a = Double(rgba ? fields[3] : "1"), (0...1).contains(a) else { return nil }
            (red, green, blue, alpha) = (r, g, b, Int((a * 255).rounded()))
        }
    }

    var hex: String {
        String(format: "#%02X%02X%02X", red, green, blue) + (alpha == 255 ? "" : String(format: "%02X", alpha))
    }

    var rgb: String {
        let channels = "\(red), \(green), \(blue)"
        if alpha == 255 { return "rgb(\(channels))" }
        let opacity = String(format: "%.3f", Double(alpha) / 255)
        return "rgba(\(channels), \(opacity))"
    }
}
