import Foundation

nonisolated struct AIChatSearchMatch: Equatable, Sendable {
    let id: UUID
    let query: String
    // An empty list is a title-only match. Titles inferred from questions shouldn't
    // introduce a duplicate stop when navigating matching messages.
    var sequences: [Int] = []
}

nonisolated struct AIChatSearchExcerpt: Equatable, Sendable {
    let before: String
    let match: String
    let after: String

    init?(text: String, query: String) {
        guard !query.isEmpty, let range = text.range(of: query, options: .caseInsensitive) else { return nil }
        let start = text.index(range.lowerBound, offsetBy: -7, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: 28, limitedBy: text.endIndex) ?? text.endIndex
        func line(_ part: Substring) -> String { String(part.map { $0.isWhitespace ? " " : $0 }) }
        before = (start == text.startIndex ? "" : "…") + line(text[start..<range.lowerBound])
        match = line(text[range].prefix(40))
        after = line(text[range.upperBound..<end]) + (end == text.endIndex ? "" : "…")
    }
}

/// A read-only window, independent of the selected chat and its live transcript.
/// Tool records, local cards and draft text never enter this representation.
nonisolated struct AIChatSearchPage: Identifiable, Sendable {
    struct Line: Sendable {
        let sequence: Int
        let role: AIChatMessage.Role
        let date: Date
        let text: String
    }

    let id = UUID()
    let lines: [Line]
    let sequence: Int?
    private let query: String
    private let text: String
    private(set) var highlight: NSRange?
    private(set) var previous: NSRange?
    private(set) var next: NSRange?

    init(messages: [AIChatMessage], sequence: Int?, query: String, backwards: Bool) throws {
        self.sequence = sequence
        self.query = query
        lines = messages.filter { !$0.isLocalBitwardenReply && !$0.content.isEmpty }.map {
            Line(sequence: $0.sequence, role: $0.role, date: $0.createdAt, text: $0.content)
        }
        guard let sequence else { text = ""; return }
        guard let line = lines.first(where: { $0.sequence == sequence }) else { throw AIChatError.historyUnavailable }
        text = line.text
        let nsText = text as NSString
        let range = nsText.range(of: query, options: backwards ? [.caseInsensitive, .backwards] : .caseInsensitive)
        guard range.location != NSNotFound else { throw AIChatError.historyUnavailable }
        highlight = range
        previous = adjacent(backwards: true)
        next = adjacent(backwards: false)
    }

    /// Keep only adjacent positions for large answers containing thousands of hits.
    private func adjacent(backwards: Bool) -> NSRange? {
        guard let highlight else { return nil }
        let nsText = text as NSString
        let bounds = backwards ? NSRange(location: 0, length: highlight.location)
            : NSRange(location: NSMaxRange(highlight), length: nsText.length - NSMaxRange(highlight))
        let result = nsText.range(of: query, options: backwards ? [.caseInsensitive, .backwards] : .caseInsensitive, range: bounds)
        return result.location == NSNotFound ? nil : result
    }

    mutating func move(backwards: Bool) -> Bool {
        guard let range = backwards ? previous : next else { return false }
        highlight = range
        previous = adjacent(backwards: true)
        next = adjacent(backwards: false)
        return true
    }
}

extension AIChatPersistence {
    func searchExcerpt(for match: AIChatSearchMatch) throws -> AIChatSearchExcerpt? {
        guard let sequence = match.sequences.first else { return nil }
        try Task.checkCancellation()
        let row = try messages(in: match.id, before: sequence + 1, limit: 1).first
        guard let row, row.sequence == sequence, !row.isLocalBitwardenReply else { return nil }
        return AIChatSearchExcerpt(text: row.content, query: match.query)
    }

    func searchPage(for match: AIChatSearchMatch, index: Int, backwards: Bool = false) throws -> AIChatSearchPage {
        try Task.checkCancellation()
        guard match.sequences.indices.contains(index) || (match.sequences.isEmpty && index == 0) else {
            throw AIChatError.historyUnavailable
        }
        let sequence = match.sequences.isEmpty ? nil : match.sequences[index]
        let context = try messages(in: match.id, before: sequence.map { $0 + 3 }, limit: 5)
        return try AIChatSearchPage(messages: context, sequence: sequence, query: match.query, backwards: backwards)
    }
}
