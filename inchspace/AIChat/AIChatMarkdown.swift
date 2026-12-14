import Foundation
import SwiftUI

/// Foundation's Markdown parser preserves inline styles and handles open fences while a reply streams.
nonisolated enum AIChatMarkdown {
    struct Block: Sendable {
        enum Content: Sendable {
            case prose(AttributedString, heading: Int?)
            case code(language: String, text: AttributedString)
            case table(Table)
            case divider
        }

        let content: Content
        var marker: String?
        var indent = 0
        var quoted = false
    }

    struct Table: Sendable {
        let id: Int
        let columns: [PresentationIntent.TableColumn]
        var rows: [[AttributedString]] = []

        mutating func add(_ text: AttributedString, row: Int, column: Int) {
            // Empty cells have no runs. Use the parser's row and column coordinates to preserve gaps.
            while rows.count <= row { rows.append(Array(repeating: AttributedString(), count: columns.count)) }
            rows[row][column] = text
        }
    }

    @concurrent static func render(_ source: String) async -> [Block] { parse(source) }

    static func parse(_ source: String) -> [Block] {
        let parsed = (try? AttributedString(markdown: source)) ?? AttributedString(source)
        var blocks: [Block] = []
        var seenItems: Set<Int> = []
        var table: Table?
        for (intent, range) in parsed.runs[\.presentationIntent] {
            if Task.isCancelled { return [] }
            let components = intent?.components ?? []
            let kind = components.first?.kind ?? .paragraph
            let text = parsed[range]
            if case .tableCell(let column) = kind, components.count >= 3,
               case .table(let columns) = components[2].kind, columns.indices.contains(column) {
                let id = components[2].identity
                if table?.id != id {
                    if let table { blocks.append(Block(content: .table(table))) }
                    table = Table(id: id, columns: columns)
                }
                var row = 0
                if case .tableRow(let index) = components[1].kind { row = index }
                table?.add(inline(text), row: row, column: column)
                continue
            }
            if let previous = table {
                blocks.append(Block(content: .table(previous)))
                table = nil
            }

            let content: Block.Content
            switch kind {
            case .codeBlock(let hint):
                let language = hint?.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
                var code = String(text.characters)
                // Foundation appends one line terminator to each code block. Keep all other whitespace.
                if code.last == "\n" { code.removeLast() }
                content = .code(language: language, text: AIChatCodeSyntax.highlight(code, language: language))
            case .thematicBreak: content = .divider
            case .header(let level): content = .prose(inline(text), heading: level)
            default: content = .prose(inline(text), heading: nil)
            }

            var block = Block(content: content)
            block.quoted = components.contains { $0.kind == .blockQuote }
            for (index, component) in components.enumerated() {
                guard case .listItem(let number) = component.kind else { continue }
                if block.indent == 0, seenItems.insert(component.identity).inserted {
                    let ordered = components.dropFirst(index + 1).first?.kind == .orderedList
                    block.marker = ordered ? "\(number)." : "•"
                }
                block.indent += 1
            }
            blocks.append(block)
        }
        if let table { blocks.append(Block(content: .table(table))) }
        return blocks
    }

    private static func inline(_ source: AttributedSubstring) -> AttributedString {
        var text = AttributedString(source)
        text.presentationIntent = nil
        // Replies may contain arbitrary links and images. Keep alt text and allow only web links.
        text.imageURL = nil
        for (url, range) in text.runs[\.link] {
            if let url, !["https", "http"].contains(url.scheme?.lowercased() ?? "") || url.host == nil {
                text[range].link = nil
            }
        }
        for (intent, range) in text.runs[\.inlinePresentationIntent].reversed() {
            let lineBreak = intent?.contains(.inlineHTML) == true &&
                ["<br>", "<br/>", "<br />"].contains(String(text[range].characters).lowercased())
            if intent?.contains(.softBreak) == true || lineBreak {
                text.replaceSubrange(range, with: AttributedString("\n"))
            } else if intent?.contains(.code) == true {
                text[range].backgroundColor = .primary.opacity(0.07)
            }
        }
        return text
    }
}
