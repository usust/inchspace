import SwiftUI

@Observable final class DeveloperToolbox {
    enum Mode: String, CaseIterable, Identifiable {
        case json = "JSON", time = "时间戳", url = "URL 编码"
        var id: Self { self }
    }
    enum ConversionError: LocalizedError {
        case invalidJSON(String), invalidURL, invalidDate, tooLarge, outputTooLarge
        var errorDescription: String? {
            switch self {
            case .invalidJSON(let detail): "JSON 格式错误。\(detail)"
            case .invalidURL: "无法解码。请检查百分号转义和 UTF-8 字符。"
            case .invalidDate: "请输入公元 1 至 9999 年的时间戳。毫秒用整数，秒最多保留三位小数。"
            case .tooLarge: "输入超过 2 MiB，请拆分后重试。"
            case .outputTooLarge: "格式化结果超过 16 MiB，请减少嵌套层级或拆分后重试。"
            }
        }
    }

    var mode: Mode = .json {
        didSet {
            guard mode != oldValue else { return }
            editorID = UUID()
            reset()
            if mode == .time, instant == nil, timestampDraft == nil { useDate(.now) }
        }
    }
    var json = ""
    var url = ""
    // A nil draft means both inputs and the copy actions describe the same instant.
    private var instant: ToolboxTimestamp?
    private var timestampDraft: String?
    var milliseconds = true { didSet { reset() } }
    var utc = false
    var date: Date? { timestampDraft == nil ? instant?.date : nil }
    var pickerDate: Date? {
        guard timestampDraft == nil else { return nil }
        return instant?.wholeSecond
    }
    var timestampToCopy: String? { timestampDraft == nil ? instant?.text(milliseconds: milliseconds) : nil }
    var timestamp: String {
        get { timestampDraft ?? timestampToCopy ?? "" }
        set { reset(); timestampDraft = newValue }
    }
    var result = ""
    var error: String?
    var status: String?
    private var operation: Task<Void, Never>?
    private(set) var editorID = UUID()
    var processing: Bool { operation != nil }
    nonisolated static let inputLimit = 2_097_152
    nonisolated static let outputLimit = 16_777_216
    var input: String {
        get { switch mode { case .json: json; case .url: url; case .time: "" } }
        set {
            guard mode != .time else { return }
            reset()
            guard newValue.utf8.count <= Self.inputLimit else {
                // The native text view already applied the paste. Restore the last valid draft.
                editorID = UUID()
                error = ConversionError.tooLarge.localizedDescription
                return
            }
            if mode == .json { json = newValue } else { url = newValue }
        }
    }
    var editorBinding: Binding<String> {
        let id = editorID
        let editorMode = mode
        return Binding(get: { editorMode == .json ? self.json : self.url }, set: { value in
            guard id == self.editorID, editorMode == self.mode else { return }
            self.input = value
        })
    }

    func cancelConversion() {
        guard processing else { return }
        reset()
    }

    func paste(_ text: String?) {
        guard let text, !text.isEmpty else {
            error = "剪贴板中没有可粘贴的文本。"
            status = nil
            return
        }
        input = text
    }

    private func reset() {
        operation?.cancel()
        operation = nil
        result = ""
        error = nil
        status = nil
    }

    /// Validate with Foundation, then only change whitespace outside strings. Avoid rounding
    /// large numbers, reordering keys or dropping duplicate members during a dictionary round trip.
    nonisolated static func formatJSON(_ text: String, pretty: Bool) throws -> String {
        guard text.utf8.count <= inputLimit else { throw ConversionError.tooLarge }
        do { _ = try JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed) }
        catch { throw ConversionError.invalidJSON((error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? "") }
        var result = "", depth = 0, quoted = false, escaped = false
        var last: Unicode.Scalar?
        func newline() throws {
            guard pretty else { return }
            guard result.utf8.count + 1 + 2 * depth <= outputLimit else { throw ConversionError.outputTooLarge }
            result += "\n" + String(repeating: "  ", count: depth)
        }
        for (index, c) in text.unicodeScalars.enumerated() {
            if index.isMultiple(of: 4096) { try Task.checkCancellation() }
            if quoted {
                result.unicodeScalars.append(c)
                if escaped { escaped = false }
                else if c == "\\" { escaped = true }
                else if c == "\"" { quoted = false }
                continue
            }
            if c.properties.isWhitespace { continue }
            let closes = c == "}" || c == "]"
            let opened = last == "{" || last == "["
            if closes {
                guard last != ",", depth > 0 else { throw ConversionError.invalidJSON("检查末尾逗号和括号。") }
                depth -= 1
                if !opened { try newline() }
            } else if opened || last == "," { try newline() }
            if c == "{" || c == "[" { depth += 1 }
            if c == "\"" { quoted = true }
            result.unicodeScalars.append(c)
            if pretty && c == ":" { result.append(" ") }
            last = c
        }
        guard result.utf8.count <= outputLimit else { throw ConversionError.outputTooLarge }
        return result
    }

    nonisolated static func convertURL(_ text: String, encode: Bool) throws -> String {
        guard text.utf8.count <= inputLimit else { throw ConversionError.tooLarge }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let converted = encode ? text.addingPercentEncoding(withAllowedCharacters: allowed) : text.removingPercentEncoding
        else { throw ConversionError.invalidURL }
        return converted
    }

    nonisolated static func parseTime(_ text: String, milliseconds: Bool) throws -> Date {
        try ToolboxTimestamp(text, milliseconds: milliseconds).date
    }

    func useDate(_ newDate: Date) {
        reset()
        instant = try? ToolboxTimestamp(date: newDate)
        timestampDraft = nil
        if instant == nil { error = ConversionError.invalidDate.localizedDescription }
    }

    func editDate(_ selected: Date) {
        useDate(selected.addingTimeInterval(instant?.fraction ?? 0))
    }

    func convertTime() {
        reset()
        do {
            instant = try ToolboxTimestamp(timestamp, milliseconds: milliseconds)
            timestampDraft = nil
        }
        catch { self.error = error.localizedDescription }
    }

    func clearTime() {
        reset()
        instant = nil
        timestampDraft = ""
    }

    func isoDate(in zone: TimeZone) -> String? {
        guard let date else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .iso8601)
        formatter.gregorianStartDate = .distantPast
        formatter.timeZone = zone
        // Lowercase x includes a numeric offset even at UTC. DateFormatter rounds
        // the fractional part instead of truncating floating-point approximations.
        formatter.dateFormat = "uuuu-MM-dd'T'HH:mm:ss.SSSxxxxx"
        return formatter.string(from: date)
    }

    nonisolated enum TextAction: Sendable {
        case validate, minify, format, encode, decode

        @concurrent func apply(_ text: String) async throws -> String {
            try Task.checkCancellation()
            switch self {
            case .validate, .minify, .format:
                let output = try DeveloperToolbox.formatJSON(text, pretty: self == .format)
                return self == .validate ? "" : output
            case .encode, .decode:
                return try DeveloperToolbox.convertURL(text, encode: self == .encode)
            }
        }
    }

    @discardableResult
    func run(_ action: TextAction) -> Task<Void, Never> {
        reset()
        let work = Task { [input] in
            do {
                let output = try await action.apply(input)
                guard !Task.isCancelled else { return }
                result = output
                if action == .validate { status = "JSON 格式有效" }
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            operation = nil
        }
        operation = work
        return work
    }
}
