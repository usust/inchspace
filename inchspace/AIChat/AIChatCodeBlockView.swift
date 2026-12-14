import AppKit
import SwiftUI

struct AIChatCodeBlockView: View {
    let language: String
    let text: AttributedString
    @State private var copied = false

    func copyCode(to pasteboard: NSPasteboard) -> Bool {
        guard !text.characters.isEmpty else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(String(text.characters), forType: .string)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "代码" : language)
                    .lineLimit(1).font(.callout.monospaced().weight(.medium))
                Spacer(minLength: AppTokens.inlineGap)
                Button(copied ? "已复制" : "复制代码", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    copied = copyCode(to: .general)
                }
                .buttonStyle(.borderless).font(.callout).fixedSize().disabled(text.characters.isEmpty)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, AppTokens.rowGap).padding(.vertical, AppTokens.inlineGap)
            .background(AppTokens.surfaceInset)
            ScrollView(.horizontal) {
                Text(text).font(.body.monospaced()).lineSpacing(3)
                    .fixedSize().textSelection(.enabled)
                    .padding(AppTokens.rowGap)
            }
        }
        .background(AppTokens.surfaceInset, in: .rect(cornerRadius: AppTokens.radiusCard))
        .clipShape(.rect(cornerRadius: AppTokens.radiusCard))
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copied = false
        }
    }
}

/// A lightweight lexer for common code snippets. Strings and comments get precedence over keywords.
nonisolated enum AIChatCodeSyntax {
    private static let cFamily = pattern(comments: #"//[^\n]*|/\*[\s\S]*?(?:\*/|\z)"#)
    private static let shell = pattern(comments: #"#[^\n]*"#)
    private static let sql = pattern(comments: #"--[^\n]*|/\*[\s\S]*?(?:\*/|\z)"#)

    private static func pattern(comments: String) -> NSRegularExpression? {
        let keywords = [
            "actor|as|async|await|break|case|catch|class|const|continue|defer|default|do|else|enum|export",
            "extension|false|fileprivate|final|for|from|func|function|guard|if|import|in|init|internal|is",
            "let|mutating|new|nil|nonisolated|null|of|open|override|private|protocol|public|return|self",
            "some|static|struct|super|switch|throw|throws|true|try|type|typealias|var|void|where|while",
            "and|assert|def|del|elif|except|finally|lambda|not|or|pass|raise|with|yield|None|True|False",
            "done|echo|fi|then|local|sudo|cd|exit|package|interface|go|fn|impl|pub|use|mut|match|trait",
            "(?i:select|from|insert|update|delete|table|into|as|order|group|by|join|on|where|and|or|null|limit)"
        ].joined(separator: "|")
        let strings = #""(?:\\.|[^"\\\n])*+"?|'(?:\\.|[^'\\\n])*+'?|`(?:\\.|[^`\\])*+`?"#
        let numbers = #"\b(?:0[xX][\da-fA-F]+|\d[\d_]*(?:\.\d+)?(?:[eE][+-]?\d+)?)\b"#
        return try? NSRegularExpression(pattern: #"(\#(comments))|(\#(strings))|\b(\#(keywords))\b|(\#(numbers))|\b[A-Z][\w]*\b"#)
    }

    static func highlight(_ code: String, language: String) -> AttributedString {
        let lexer: NSRegularExpression?
        switch language.lowercased() {
        case "bash", "sh", "zsh", "shell", "python", "py", "ruby", "rb", "yaml", "yml", "toml": lexer = shell
        case "sql", "mysql", "postgresql", "sqlite", "lua": lexer = sql
        case "text", "plaintext", "txt": lexer = nil
        default: lexer = cFamily
        }
        var result = AttributedString(code)
        lexer?.enumerateMatches(in: code, range: NSRange(location: 0, length: code.utf16.count)) { match, _, stop in
            if Task.isCancelled {
                stop.pointee = true
                return
            }
            guard let match, let range = Range(match.range, in: result) else { return }
            let color: Color
            if match.range(at: 1).location != NSNotFound { color = .secondary }
            else if match.range(at: 2).location != NSNotFound { color = .red }
            else if match.range(at: 3).location != NSNotFound { color = .purple }
            else if match.range(at: 4).location != NSNotFound { color = .blue }
            else { color = .teal }
            result[range].foregroundColor = color.mix(with: .primary, by: 0.3)
        }
        return result
    }
}
