import Foundation

nonisolated enum ToolboxJSONLines {
    enum Direction: String, CaseIterable, Sendable {
        case toArray = "逐行转数组"
        case toLines = "数组拆为逐行"
    }

    struct Output: Sendable, Equatable {
        let text: String
        let count: Int
        let skipped: Int
    }

    static let recordLimit = 100_000
    private static let bom: [UInt8] = [0xEF, 0xBB, 0xBF]

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static func convert(_ text: String, direction: Direction) throws -> Output {
        try Task.checkCancellation()
        guard text.utf8.count <= DeveloperToolbox.inputLimit else { throw DeveloperToolbox.ConversionError.tooLarge }
        let bytes = Array(text.utf8)
        let input = bytes.dropFirst(bytes.starts(with: bom) ? bom.count : 0)
        switch direction {
        case .toArray: return try array(from: input)
        case .toLines: return try lines(from: input)
        }
    }

    private static func compact(_ bytes: ArraySlice<UInt8>, line: Int? = nil) throws -> String {
        let failure = Failure(line.map { "第 \($0) 行不是有效的 JSON，请确保每行只有一个完整的 JSON 值。" }
                              ?? "无法解析 JSON 数组，请检查括号、引号与分隔符。")
        // Foundation can auto-detect UTF-16 from embedded NULs and silently accept a second BOM.
        guard !bytes.starts(with: bom), !bytes.contains(0) else { throw failure }
        do {
            return try autoreleasepool {
                try DeveloperToolbox.formatJSON(String(decoding: bytes, as: UTF8.self), pretty: false)
            }
        } catch is CancellationError { throw CancellationError() }
        catch { throw failure }
    }

    private static func array(from input: ArraySlice<UInt8>) throws -> Output {
        // One comma per physical separator and two brackets bound the output to input bytes + 2.
        var output = "["
        var start = input.startIndex, line = 0, count = 0, skipped = 0
        while start < input.endIndex {
            try Task.checkCancellation()
            line += 1
            var end = start, blank = true
            while end < input.endIndex, input[end] != 10, input[end] != 13 {
                if end.isMultiple(of: 4096) { try Task.checkCancellation() }
                if input[end] != 32 && input[end] != 9 { blank = false }
                end += 1
            }
            if blank { skipped += 1 }
            else {
                guard count < recordLimit else { throw Failure("第 \(line) 行超出 10 万条记录的限制，请拆分后重试。") }
                if count > 0 { output += "," }
                output += try compact(input[start..<end], line: line)
                count += 1
            }
            guard end < input.endIndex else { break }
            start = end + 1
            if input[end] == 13, start < input.endIndex, input[start] == 10 { start += 1 }
        }
        try Task.checkCancellation()
        output += "]"
        return Output(text: output, count: count, skipped: skipped)
    }

    private static func lines(from input: ArraySlice<UInt8>) throws -> Output {
        let array = try compact(input)
        guard array.utf8.first == UInt8(ascii: "[") else { throw Failure("请粘贴顶层为数组的 JSON，例如 [1, 2]。") }
        var bytes = Array(array.utf8.dropFirst().dropLast())
        var count = bytes.isEmpty ? 0 : 1
        var quoted = false, escaped = false, depth = 0
        // The full array is already valid. Only commas between top-level values become LF.
        for index in bytes.indices {
            if index.isMultiple(of: 4096) { try Task.checkCancellation() }
            let byte = bytes[index]
            if quoted {
                if escaped { escaped = false }
                else if byte == UInt8(ascii: "\\") { escaped = true }
                else if byte == UInt8(ascii: "\"") { quoted = false }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""): quoted = true
            case UInt8(ascii: "["), UInt8(ascii: "{"): depth += 1
            case UInt8(ascii: "]"), UInt8(ascii: "}"): depth -= 1
            case UInt8(ascii: ",") where depth == 0:
                guard count < recordLimit else { throw Failure("数组超过 10 万条记录，请拆分后重试。") }
                bytes[index] = 10
                count += 1
            default: break
            }
        }
        try Task.checkCancellation()
        return Output(text: String(decoding: bytes, as: UTF8.self), count: count, skipped: 0)
    }
}
