import Foundation

nonisolated enum ToolboxDelimitedText {
    enum Format: String, CaseIterable, Sendable {
        case csv = "CSV（逗号）", tsv = "TSV（制表符）"
    }

    struct Output: Sendable {
        let json: String
        let rowCount: Int
        let columnCount: Int
    }

    static let cellLimit = 100_000

    private struct Failure: LocalizedError {
        let errorDescription: String?

        init(_ message: String) { errorDescription = message }

        init(_ line: Int, _ column: Int, _ message: String) {
            errorDescription = "第 \(line) 行第 \(column) 列\(message)"
        }
    }

    static func convert(_ text: String, format: Format, firstRowAsKeys: Bool) throws -> Output {
        try Task.checkCancellation()
        guard text.utf8.count <= DeveloperToolbox.inputLimit else {
            throw Failure("输入超过 2 MiB，请拆分表格后重试。")
        }
        var reader = Reader(text, format: format)
        guard reader.hasMore else { throw Failure(1, 1, "没有内容，请粘贴表格文本。") }

        // Encode individual strings so object members follow the header order. Bound each
        // append before repeating an arbitrarily long key across thousands of records.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        var keys: [String] = []
        var names: Set<String> = []
        var json = "["
        func append(_ fragment: String) throws {
            guard json.utf8.count + fragment.utf8.count <= DeveloperToolbox.outputLimit else {
                throw Failure("JSON 结果超过 16 MiB，请缩短表头或拆分表格后重试。")
            }
            json += fragment
        }

        var rows = 0, columns = 0, cells = 0
        while reader.hasMore {
            let header = firstRowAsKeys && columns == 0
            let rowStart = reader.line
            if !header {
                try append(rows == 0 ? "\n  " : ",\n  ")
                try append(firstRowAsKeys ? "{" : "[")
            }
            var column = 0
            repeat {
                column += 1
                cells += 1
                let line = reader.line
                guard cells <= cellLimit else { throw Failure(line, column, "超出 10 万个单元格的限制，请拆分表格。") }
                guard columns == 0 || column <= columns else {
                    throw Failure(line, column, "超出首行的 \(columns) 列，请检查分隔符或用双引号包住含分隔符的字段。")
                }
                let value = try reader.field(column: column)
                let encoded = String(decoding: try encoder.encode(value), as: UTF8.self)
                if header {
                    guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw Failure(line, column, "的字段名为空，请填写字段名或取消勾选「首行作为字段名」。")
                    }
                    guard names.insert(value).inserted else {
                        throw Failure(line, column, "的字段名重复，请改为唯一名称或取消勾选「首行作为字段名」。")
                    }
                    keys.append(encoded)
                } else {
                    if column > 1 { try append(", ") }
                    if firstRowAsKeys {
                        try append(keys[column - 1])
                        try append(": ")
                    }
                    try append(encoded)
                }
            } while reader.take(reader.separator)

            if columns == 0 { columns = column }
            guard column == columns else {
                throw Failure(rowStart, column + 1, "缺少字段，请补齐到 \(columns) 列。空字段也要保留分隔符。")
            }
            if !header {
                try append(firstRowAsKeys ? "}" : "]")
                rows += 1
            }
            reader.endRecord()
        }
        try Task.checkCancellation()
        try append(rows == 0 ? "]" : "\n]")
        return Output(json: json, rowCount: rows, columnCount: columns)
    }

    /// ASCII delimiters can be scanned directly in UTF-8. Count physical lines for errors,
    /// preserving both bytes of CRLF inside a quoted field.
    private struct Reader {
        private static let quote = UInt8(ascii: "\"")
        private static let cr = UInt8(ascii: "\r")
        private static let lf = UInt8(ascii: "\n")
        let separator: UInt8
        private let bytes: [UInt8]
        private var index = 0
        private(set) var line = 1

        init(_ text: String, format: Format) {
            separator = format == .csv ? UInt8(ascii: ",") : UInt8(ascii: "\t")
            bytes = Array(text.utf8)
            if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { index = 3 }
        }

        var hasMore: Bool { index < bytes.count }
        private var fieldEnded: Bool { !hasMore || bytes[index] == separator || bytes[index] == Self.cr || bytes[index] == Self.lf }

        mutating func take(_ byte: UInt8) -> Bool {
            guard hasMore, bytes[index] == byte else { return false }
            index += 1
            return true
        }

        mutating func endRecord() {
            if !hasMore { return }
            _ = take(Self.cr)
            _ = take(Self.lf)
            line += 1
        }

        mutating func field(column: Int) throws -> String {
            try Task.checkCancellation()
            let start = line
            let quoted = take(Self.quote)
            var value: [UInt8] = []
            while hasMore && (quoted || !fieldEnded) {
                if value.count.isMultiple(of: 4096) { try Task.checkCancellation() }
                let byte = bytes[index]
                index += 1
                if byte == Self.quote {
                    guard quoted else { throw Failure(line, column, "含意外的双引号，请用双引号包住整个字段并将内部双引号写两次。") }
                    if !take(Self.quote) {
                        guard fieldEnded else { throw Failure(line, column, "的结束引号后有多余字符，请移除字符或将其移入引号内。") }
                        return String(decoding: value, as: UTF8.self)
                    }
                }
                if byte == Self.cr || (byte == Self.lf && value.last != Self.cr) { line += 1 }
                value.append(byte)
            }
            if quoted { throw Failure(start, column, "的双引号未闭合，请补上结束双引号。") }
            return String(decoding: value, as: UTF8.self)
        }
    }
}
