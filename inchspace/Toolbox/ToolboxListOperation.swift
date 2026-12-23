import Foundation

nonisolated enum ToolboxListOperation: String, CaseIterable, Sendable {
    case onlyA = "仅 A", onlyB = "仅 B", intersection = "两边都有", union = "合并去重"

    struct Stats: Sendable, Equatable {
        let count: Int
        let duplicates: Int
    }

    struct Output: Sendable {
        let text: String
        let count: Int
        let a: Stats
        let b: Stats
    }

    static let lineLimit = 100_000

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static func checkInput(_ input: String, side: String) throws {
        guard input.utf8.count <= DeveloperToolbox.inputLimit else {
            throw Failure("列表 \(side) 超过 2 MiB，请拆分后重试。")
        }
    }

    @concurrent func apply(_ a: String, _ b: String) async throws -> Output {
        try Task.checkCancellation()
        try Self.checkInput(a, side: "A")
        try Self.checkInput(b, side: "B")
        var bytes: [UInt8] = []
        var count = 0
        func emit(_ line: Line) {
            if count > 0 { bytes.append(10) }
            bytes.append(contentsOf: line)
            count += 1
        }

        // Scan the reference side first, then emit in first-seen order on the other
        // side. Even a disjoint union is bounded by both input sizes plus one LF.
        let statsA: Stats, statsB: Stats
        switch self {
        case .onlyA, .intersection:
            let reference = try Self.scan(b, side: "B")
            statsB = reference.stats
            statsA = try Self.scan(a, side: "A") { line in
                if reference.lines.contains(line) == (self == .intersection) { emit(line) }
            }.stats
        case .onlyB, .union:
            let reference = try Self.scan(a, side: "A") { line in
                if self == .union { emit(line) }
            }
            statsA = reference.stats
            statsB = try Self.scan(b, side: "B") { line in
                if !reference.lines.contains(line) { emit(line) }
            }.stats
        }
        try Task.checkCancellation()
        guard statsA.count > 0 || statsB.count > 0 else {
            throw Failure("两个列表都没有非空行，请在 A 或 B 中输入至少一行内容。")
        }
        return Output(text: String(decoding: bytes, as: UTF8.self), count: count, a: statsA, b: statsB)
    }

    // Slices share one buffer per side and compare raw UTF-8, including canonically
    // equivalent Unicode spellings. Empty lines count toward the limit only.
    private typealias Line = ArraySlice<UInt8>

    private static func scan(_ text: String, side: String, onUnique: (Line) -> Void = { _ in }) throws
        -> (stats: Stats, lines: Set<Line>) {
        let bytes = Array(text.utf8)
        var lines = Set<Line>()
        var start = 0, physical = 0, count = 0
        while start < bytes.count {
            try Task.checkCancellation()
            physical += 1
            guard physical <= lineLimit else {
                throw Failure("列表 \(side) 超过 10 万行（含空行），请拆分后重试。")
            }
            var end = start
            while end < bytes.count, bytes[end] != 10, bytes[end] != 13 {
                if end.isMultiple(of: 4096) { try Task.checkCancellation() }
                end += 1
            }
            if end > start {
                count += 1
                let line = bytes[start..<end]
                if lines.insert(line).inserted { onUnique(line) }
            }
            guard end < bytes.count else { break }
            start = end + 1
            if bytes[end] == 13, start < bytes.count, bytes[start] == 10 { start += 1 }
        }
        return (Stats(count: count, duplicates: count - lines.count), lines)
    }
}
