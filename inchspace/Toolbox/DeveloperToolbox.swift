import SwiftUI

@Observable final class DeveloperToolbox {
    nonisolated enum Mode: String, CaseIterable, Identifiable, Codable, Sendable {
        case json = "JSON", time = "时间戳", url = "URL 编码", comparison = "文本对比"
        case table = "表格转 JSON", lists = "列表运算", inspection = "文本检查", jsonLines = "逐行 JSON"
        case colors = "配色检查", cron = "Cron 预览"
        var id: Self { self }
        var hasSingleTextInput: Bool { self == .json || self == .url || self == .table || self == .inspection || self == .jsonLines }
    }
    enum ConversionError: LocalizedError {
        case invalidJSON(String), invalidURL, invalidDate, invalidISODate, tooLarge, outputTooLarge
        var errorDescription: String? {
            switch self {
            case .invalidJSON(let detail): "JSON 格式错误。\(detail)"
            case .invalidURL: "无法解码。请检查百分号转义和 UTF-8 字符。"
            case .invalidDate: "请输入公元 1 至 9999 年的时间戳。毫秒用整数，秒最多保留三位小数。"
            case .invalidISODate: "请检查日期和时区，例如 2024-02-29T12:34:56.789+08:00。小数秒最多 3 位，偏移不超过 ±14:00。"
            case .tooLarge: "输入超过 2 MiB，请拆分后重试。"
            case .outputTooLarge: "格式化结果超过 16 MiB，请减少嵌套层级或拆分后重试。"
            }
        }
    }

    let comparison = ToolboxComparison()
    let lists = ToolboxLists()
    let colors = ToolboxColors()
    // Use the local time when the preview is first opened, even in a long-lived window.
    @ObservationIgnored private(set) lazy var cron = ToolboxCron()
    var mode: Mode = .json {
        didSet {
            guard mode != oldValue else { return }
            if oldValue == .comparison { comparison.edit() }
            if oldValue == .lists { lists.edit() }
            if oldValue == .colors { colors.detach() }
            if oldValue == .cron { cron.cancel() }
            editorID = UUID()
            reset()
            if mode == .time, instant == nil, timestampDraft == nil, isoDraft == nil { useDate(.now) }
        }
    }
    var json = ""
    var url = ""
    private var table = ""
    private var jsonLines = ""
    var jsonLinesDirection: ToolboxJSONLines.Direction = .toArray {
        didSet { if mode == .jsonLines, oldValue != jsonLinesDirection { reset() } }
    }
    private(set) var jsonLinesSize: (count: Int, skipped: Int)?
    /// The inspection draft and result stay separate from conversion tools so
    /// switching tools never exposes a stale analysis.
    var inspection = ""
    private(set) var inspectionResult: ToolboxTextInspection.Output?
    var tableFormat: ToolboxDelimitedText.Format = .csv {
        didSet { if mode == .table, oldValue != tableFormat { reset() } }
    }
    var firstRowAsKeys = true {
        didSet { if mode == .table, oldValue != firstRowAsKeys { reset() } }
    }
    private(set) var tableSize: (rows: Int, columns: Int)?
    // Editing either field invalidates the shared result. Both drafts survive until
    // an explicit conversion succeeds, including switches of units, zone or tool.
    private var instant: ToolboxTimestamp?
    private var timestampDraft: String?
    private var isoDraft: String?
    var milliseconds = true { didSet { reset() } }
    var utc = false
    var timeZone: TimeZone { utc ? .gmt : .current }
    var displayZone: TimeZone { instant?.displayZone(timeZone) ?? timeZone }
    var date: Date? { instant?.date }
    var pickerDate: Date? {
        guard let date = instant?.wholeSecond, pickerSupports(date) else { return nil }
        return date
    }
    var timestampToCopy: String? { instant?.text(milliseconds: milliseconds) }
    var timestamp: String {
        get { timestampDraft ?? timestampToCopy ?? "" }
        set { reset(); instant = nil; timestampDraft = newValue }
    }
    var isoTime: String {
        get { isoDraft ?? isoDate(in: timeZone) ?? "" }
        set { reset(); instant = nil; isoDraft = newValue }
    }
    var hasBothTimeDrafts: Bool { timestampDraft?.isEmpty == false && isoDraft?.isEmpty == false }
    var result = ""
    var error: String?
    var status: String?
    private var operation: (id: UUID, task: Task<Void, Never>)?
    private(set) var editorID = UUID()
    var processing: Bool { operation != nil }
    nonisolated static let inputLimit = 2_097_152
    nonisolated static let outputLimit = 16_777_216
    nonisolated static let previewLimit = 65_536

    /// A single grapheme can contain arbitrarily many combining marks. Bound the
    /// bytes sent to the layout engine before counting visible characters.
    static func preview(_ text: String) -> (text: String, truncated: Bool) {
        let bytes = text.utf8
        guard bytes.count > previewLimit else { return (text, false) }
        var end = bytes.index(bytes.startIndex, offsetBy: previewLimit)
        while bytes[end] & 0xc0 == 0x80 { bytes.formIndex(before: &end) }
        let prefix = String(decoding: bytes[..<end], as: UTF8.self)
        return (String(prefix.prefix(16_384)), true)
    }

    private func draft(for mode: Mode) -> String {
        switch mode {
        case .json: json
        case .jsonLines: jsonLines
        case .url: url
        case .table: table
        case .inspection: inspection
        case .time, .comparison, .lists, .colors, .cron: ""
        }
    }

    var input: String {
        get { draft(for: mode) }
        set {
            guard mode.hasSingleTextInput else { return }
            reset()
            guard newValue.utf8.count <= Self.inputLimit else {
                // The native text view already applied the paste. Restore the last valid draft.
                editorID = UUID()
                error = ConversionError.tooLarge.localizedDescription
                return
            }
            switch mode {
            case .json: json = newValue
            case .jsonLines: jsonLines = newValue
            case .url: url = newValue
            case .table: table = newValue
            case .inspection: inspection = newValue
            case .time, .comparison, .lists, .colors, .cron: break
            }
        }
    }
    var editorBinding: Binding<String> {
        guard mode.hasSingleTextInput else { return .constant("") }
        let id = editorID
        let editorMode = mode
        return Binding(get: { self.draft(for: editorMode) }, set: { value in
            guard id == self.editorID, editorMode == self.mode else { return }
            self.input = value
        })
    }

    func cancelConversion() {
        guard processing else { return }
        reset()
    }

    func paste(_ text: String?) {
        guard mode.hasSingleTextInput else { return }
        guard let text, !text.isEmpty else {
            reset()
            error = "剪贴板中没有可粘贴的文本。"
            return
        }
        editorID = UUID()
        input = text
    }

    func clearInput() {
        guard mode.hasSingleTextInput else { return }
        editorID = UUID()
        input = ""
    }

    private func reset() {
        operation?.task.cancel()
        operation = nil
        result = ""
        tableSize = nil
        jsonLinesSize = nil
        inspectionResult = nil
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
        setTime { try ToolboxTimestamp(date: newDate) }
    }

    // NSDatePicker's calendar uses the Julian calendar before 1582-10-15.
    private func pickerSupports(_ date: Date) -> Bool {
        date.timeIntervalSince1970 + Double(displayZone.secondsFromGMT(for: date)) >= -12_219_292_800
    }

    func editDate(_ selected: Date) {
        guard let instant else { return }
        guard pickerSupports(selected) else {
            error = "1582 年 10 月 15 日前的日期请直接编辑 ISO 8601。"
            return
        }
        useDate(selected.addingTimeInterval(instant.fraction))
    }

    func convertTime() {
        setTime { try ToolboxTimestamp(timestamp, milliseconds: milliseconds) }
    }

    func convertISOTime() {
        setTime { try ToolboxTimestamp(iso8601: isoTime) }
    }

    private func setTime(_ parse: () throws -> ToolboxTimestamp) {
        reset()
        do {
            instant = try parse()
            timestampDraft = nil
            isoDraft = nil
        } catch {
            instant = nil
            self.error = error.localizedDescription
        }
    }

    func clearTime() {
        reset()
        instant = nil
        timestampDraft = ""
        isoDraft = nil
    }

    func isoDate(in zone: TimeZone) -> String? {
        instant?.isoDate(in: zone)
    }

    nonisolated enum TextOutput: Sendable {
        case valid, text(String), table(ToolboxDelimitedText.Output)
        case jsonLines(ToolboxJSONLines.Output)
    }

    nonisolated enum TextAction: Sendable, Equatable {
        case validate, minify, format, encode, decode
        case table(ToolboxDelimitedText.Format, firstRowAsKeys: Bool)
        case jsonLines(ToolboxJSONLines.Direction)

        @concurrent func apply(_ text: String) async throws -> TextOutput {
            try Task.checkCancellation()
            switch self {
            case .validate, .minify, .format:
                let output = try DeveloperToolbox.formatJSON(text, pretty: self == .format)
                return self == .validate ? .valid : .text(output)
            case .encode, .decode:
                return .text(try DeveloperToolbox.convertURL(text, encode: self == .encode))
            case .table(let format, let firstRowAsKeys):
                return .table(try ToolboxDelimitedText.convert(text, format: format, firstRowAsKeys: firstRowAsKeys))
            case .jsonLines(let direction):
                return .jsonLines(try ToolboxJSONLines.convert(text, direction: direction))
            }
        }
    }

    @discardableResult
    func convertTable() -> Task<Void, Never> {
        guard mode == .table, !input.isEmpty else { return Task {} }
        return run(.table(tableFormat, firstRowAsKeys: firstRowAsKeys))
    }

    @discardableResult
    func convertJSONLines() -> Task<Void, Never> {
        guard mode == .jsonLines, !input.isEmpty else { return Task {} }
        return run(.jsonLines(jsonLinesDirection))
    }

    @discardableResult
    func inspectText() -> Task<Void, Never> {
        guard mode == .inspection else { return Task {} }
        reset()
        let id = UUID()
        let draftID = editorID
        let work = Task { [inspection] in
            defer { if operation?.id == id { operation = nil } }
            do {
                let output = try await ToolboxTextInspection.apply(inspection)
                guard !Task.isCancelled, mode == .inspection, editorID == draftID,
                      operation?.id == id else { return }
                inspectionResult = output
            } catch {
                guard !Task.isCancelled, mode == .inspection, editorID == draftID,
                      operation?.id == id else { return }
                self.error = error.localizedDescription
            }
        }
        operation = (id, work)
        return work
    }

    @discardableResult
    func run(_ action: TextAction) -> Task<Void, Never> {
        reset()
        let id = UUID()
        let work = Task { [input] in
            defer { if operation?.id == id { operation = nil } }
            do {
                let output = try await action.apply(input)
                guard !Task.isCancelled, operation?.id == id else { return }
                switch output {
                case .valid: status = "JSON 格式有效"
                case .text(let text): result = text
                case .table(let value):
                    result = value.json
                    tableSize = (value.rowCount, value.columnCount)
                case .jsonLines(let value):
                    result = value.text
                    jsonLinesSize = (value.count, value.skipped)
                }
            } catch {
                guard !Task.isCancelled, operation?.id == id else { return }
                self.error = error.localizedDescription
            }
        }
        operation = (id, work)
        return work
    }
}
