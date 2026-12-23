import Foundation

/// A bounded, read-only inspection of the UTF-8 representation of a text draft.
///
/// `String` values are already valid Unicode, so this tool reports the bytes that
/// Foundation will produce for the draft. It does not infer an original file
/// encoding or inspect bytes that are no longer present in the string.
nonisolated enum ToolboxTextInspection {
    static let inputLimit = 2_097_152
    static let maxExamples = 5
    static let snippetDisplayByteLimit = 512

    enum Category: String, CaseIterable, Hashable, Sendable {
        case lf, crlf, cr
        case trailingSpace, trailingTab, tab
        case zeroWidthSpace, bom, internalFEFF

        var title: String {
            switch self {
            case .lf: "LF（换行）"
            case .crlf: "CRLF（Windows 换行）"
            case .cr: "CR（旧式换行）"
            case .trailingSpace: "行末空格"
            case .trailingTab: "行末 Tab"
            case .tab: "Tab"
            case .zeroWidthSpace: "零宽空格 U+200B"
            case .bom: "开头 BOM U+FEFF"
            case .internalFEFF: "内部 U+FEFF"
            }
        }
    }

    struct Example: Sendable, Equatable {
        let line: Int
        /// One-based offset in the complete UTF-8 byte stream. For a scalar,
        /// this points to its first byte. For CRLF it points to CR.
        let bytePosition: Int
        let snippet: String
    }

    struct Output: Sendable, Equatable {
        let byteCount: Int
        let lineCount: Int
        let lfCount: Int
        let crlfCount: Int
        let crCount: Int
        /// Number of physical lines with at least one trailing ASCII space or
        /// Tab. The byte occurrence totals are exposed separately below.
        let trailingSpaceCount: Int
        let trailingTabCount: Int
        let trailingSpaceByteCount: Int
        let trailingTabByteCount: Int
        let tabCount: Int
        let zeroWidthSpaceCount: Int
        let bomCount: Int
        let internalFEFFCount: Int
        let examples: [Category: [Example]]

        var mixedLineEndings: Bool { [lfCount, crlfCount, crCount].filter { $0 > 0 }.count > 1 }

        func examples(for category: Category) -> [Example] { examples[category] ?? [] }
        func count(for category: Category) -> Int {
            switch category {
            case .lf: lfCount
            case .crlf: crlfCount
            case .cr: crCount
            case .trailingSpace: trailingSpaceCount
            case .trailingTab: trailingTabCount
            case .tab: tabCount
            case .zeroWidthSpace: zeroWidthSpaceCount
            case .bom: bomCount
            case .internalFEFF: internalFEFFCount
            }
        }
    }

    struct Failure: LocalizedError, Sendable, Equatable {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private struct Hit: Sendable {
        let category: Category
        let offset: Int
        let length: Int
        let line: Int
    }

    /// Analyze one in-memory draft. The scan is linear in the UTF-8 byte count.
    static func analyze(_ text: String) throws -> Output {
        try Task.checkCancellation()
        let byteCount = text.utf8.count
        guard byteCount <= inputLimit else {
            throw Failure("输入超过 2 MiB，请拆分后重试。")
        }
        try Task.checkCancellation()
        let bytes = Array(text.utf8)

        var examples = Dictionary(uniqueKeysWithValues: Category.allCases.map { ($0, [Example]()) })
        var reserved = Dictionary(uniqueKeysWithValues: Category.allCases.map { ($0, 0) })
        var pending: [Hit] = []

        func addHit(_ category: Category, offset: Int, length: Int, line: Int) {
            guard reserved[category, default: 0] < maxExamples else { return }
            reserved[category, default: 0] += 1
            pending.append(Hit(category: category, offset: offset, length: length, line: line))
        }

        func finishLine(_ line: Int, start: Int, end: Int) {
            for hit in pending where hit.line == line {
                let snippet = makeSnippet(bytes: bytes, lineStart: start, lineEnd: end,
                                          hitOffset: hit.offset, hitLength: hit.length)
                examples[hit.category, default: []].append(
                    Example(line: hit.line, bytePosition: hit.offset + 1, snippet: snippet)
                )
            }
            pending.removeAll(keepingCapacity: true)
        }

        var line = 1
        var lineStart = 0
        var index = 0
        var lf = 0, crlf = 0, cr = 0
        var trailingSpaceLines = 0, trailingTabLines = 0
        var trailingSpaceBytes = 0, trailingTabBytes = 0, tabs = 0
        var zeroWidthSpaces = 0, bom = 0, internalFEFF = 0
        var runSpaceCount = 0, runTabCount = 0
        var runSpaceOffset: Int?, runTabOffset: Int?
        func finishTrailingRun(_ currentLine: Int) {
            if runSpaceCount > 0 {
                trailingSpaceLines += 1
                trailingSpaceBytes += runSpaceCount
                if let offset = runSpaceOffset { addHit(.trailingSpace, offset: offset, length: 1, line: currentLine) }
            }
            if runTabCount > 0 {
                trailingTabLines += 1
                trailingTabBytes += runTabCount
                if let offset = runTabOffset { addHit(.trailingTab, offset: offset, length: 1, line: currentLine) }
            }
            runSpaceCount = 0
            runTabCount = 0
            runSpaceOffset = nil
            runTabOffset = nil
        }

        var nextCancellation = 4_096
        while index < bytes.count {
            if index >= nextCancellation {
                try Task.checkCancellation()
                nextCancellation += 4_096
            }
            let byte = bytes[index]
            if byte == 0x0D || byte == 0x0A {
                finishTrailingRun(line)
                let length: Int
                let category: Category
                if byte == 0x0D, index + 1 < bytes.count, bytes[index + 1] == 0x0A {
                    length = 2; category = .crlf; crlf += 1
                } else if byte == 0x0D {
                    length = 1; category = .cr; cr += 1
                } else {
                    length = 1; category = .lf; lf += 1
                }
                addHit(category, offset: index, length: length, line: line)
                let end = index + length
                finishLine(line, start: lineStart, end: end)
                index = end
                lineStart = end
                line += 1
                continue
            }

            if byte == 0x20 || byte == 0x09 {
                if byte == 0x20 {
                    if runSpaceCount == 0 { runSpaceOffset = index }
                    runSpaceCount += 1
                } else {
                    tabs += 1
                    addHit(.tab, offset: index, length: 1, line: line)
                    if runTabCount == 0 { runTabOffset = index }
                    runTabCount += 1
                }
                index += 1
                continue
            }

            // Any other scalar terminates a possible trailing ASCII run. The
            // bytes belonging to a scalar can never equal 0x20 or 0x09.
            runSpaceCount = 0; runTabCount = 0
            runSpaceOffset = nil; runTabOffset = nil
            let (scalar, width) = decodeScalar(bytes, at: index)
            if scalar.value == 0x200B {
                zeroWidthSpaces += 1
                addHit(.zeroWidthSpace, offset: index, length: width, line: line)
            } else if scalar.value == 0xFEFF {
                if index == 0 {
                    bom = 1
                    addHit(.bom, offset: index, length: width, line: line)
                } else {
                    internalFEFF += 1
                    addHit(.internalFEFF, offset: index, length: width, line: line)
                }
            }
            index += width
        }

        var lineCount = 0
        if !bytes.isEmpty {
            if lineStart < bytes.count {
                finishTrailingRun(line)
                finishLine(line, start: lineStart, end: bytes.count)
                lineCount = line
            } else {
                // A terminating line ending does not create an additional
                // empty physical line.
                lineCount = line - 1
            }
        }
        try Task.checkCancellation()

        return Output(byteCount: byteCount, lineCount: lineCount,
                      lfCount: lf, crlfCount: crlf, crCount: cr,
                      trailingSpaceCount: trailingSpaceLines, trailingTabCount: trailingTabLines,
                      trailingSpaceByteCount: trailingSpaceBytes, trailingTabByteCount: trailingTabBytes,
                      tabCount: tabs, zeroWidthSpaceCount: zeroWidthSpaces,
                      bomCount: bom, internalFEFFCount: internalFEFF, examples: examples)
    }

    /// Async entry point used by the UI. `@concurrent` keeps the bounded scan off
    /// the main actor while preserving cancellation checks from the caller.
    @concurrent static func apply(_ text: String) async throws -> Output {
        try analyze(text)
    }

    private static func decodeScalar(_ bytes: [UInt8], at index: Int) -> (Unicode.Scalar, Int) {
        let first = bytes[index]
        if first < 0x80 { return (Unicode.Scalar(first), 1) }
        let width: Int
        let initial: UInt32
        if first & 0xE0 == 0xC0 { width = 2; initial = UInt32(first & 0x1F) }
        else if first & 0xF0 == 0xE0 { width = 3; initial = UInt32(first & 0x0F) }
        else { width = 4; initial = UInt32(first & 0x07) }
        var value = initial
        for offset in 1..<width { value = (value << 6) | UInt32(bytes[index + offset] & 0x3F) }
        return (Unicode.Scalar(value)!, width)
    }

    private static func isContinuation(_ byte: UInt8) -> Bool { byte & 0xC0 == 0x80 }

    private static func makeSnippet(bytes: [UInt8], lineStart: Int, lineEnd: Int,
                                    hitOffset: Int, hitLength: Int) -> String {
        // Each source byte expands to at most six bytes (e.g. \u{20}).
        // Reserve 32 bytes for the complete hit, delimiters and both ellipses.
        let context = (snippetDisplayByteLimit - 32) / 12
        let hitEnd = hitOffset + hitLength
        var start = max(lineStart, hitOffset - context)
        var end = min(lineEnd, hitEnd + context)
        while start < hitOffset, isContinuation(bytes[start]) { start += 1 }
        while end < lineEnd, isContinuation(bytes[end]) { end -= 1 }
        var result = start > lineStart ? "…" : ""
        var cursor = start
        while cursor < end {
            if cursor == hitOffset { result += "⟦" }
            let (scalar, width) = decodeScalar(bytes, at: cursor)
            result += escaped(scalar)
            cursor += width
            if cursor == hitEnd { result += "⟧" }
        }
        if end < lineEnd { result += "…" }
        return result
    }

    private static func escaped(_ scalar: Unicode.Scalar) -> String {
        let value = scalar.value
        if value == 0x5C || value == 0x27E6 || value == 0x27E7 ||
            scalar.properties.isBidiControl || scalar.properties.isDefaultIgnorableCodePoint {
            return "\\u{\(String(value, radix: 16, uppercase: true))}"
        }
        switch scalar.properties.generalCategory {
        case .control, .format, .spaceSeparator, .lineSeparator, .paragraphSeparator,
             .nonspacingMark, .enclosingMark, .privateUse, .unassigned, .surrogate:
            return "\\u{\(String(value, radix: 16, uppercase: true))}"
        default:
            return String(scalar)
        }
    }
}
