import AppKit
import AVFoundation
import Vision

nonisolated enum PetTextTools {
    enum LineOperation: String, CaseIterable {
        case unique = "去重", sorted = "排序", nonempty = "去除空行"
    }

    static func apply(_ operation: LineOperation, to text: String) -> String {
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let ending = text.contains("\r\n") ? "\r\n" : "\n"
        let trailing = text.last?.isNewline == true
        if trailing { lines.removeLast() }
        switch operation {
        case .unique:
            var seen = Set<Substring>()
            lines = lines.filter { seen.insert($0).inserted }
        case .sorted:
            lines.sort { $0.localizedStandardCompare($1) == .orderedAscending }
        case .nonempty:
            lines.removeAll { $0.allSatisfy(\.isWhitespace) }
        }
        return lines.joined(separator: ending) + (trailing && !lines.isEmpty ? ending : "")
    }

    static func looksLikeCode(_ text: String) -> Bool {
        let patterns = [#"(?m)^\s*(?:func|def|class|struct|enum|interface|function|package|import|const|var|let|public|private|async\s+function)\s+[a-zA-Z_$][\w$]*(?:\s*[=:{(.]|\s+\w+\s*\()"#,
                        #"(?m)^\s*(?:if|for|while|switch|catch)\s*\([^\n]*\)\s*\{"#,
                        #"(?m)^\s*(?:print|printf|console\.log|NSLog|println)\s*\("#,
                        #"(?m)^\s*(?:#include\s*[<\"]|```[a-zA-Z]*\s*$|<\?php|<html[ >]|<!DOCTYPE html)"#,
                        #"(?i)\bselect\s+[^\n]+\s+from\s+\w+"#]
        return patterns.contains { text.range(of: $0, options: .regularExpression) != nil }
    }

    /// Local formatting only. No evaluation, language servers, plug-ins or user-supplied commands.
    /// Only indent unambiguous brace-delimited code. Keep literals and line comments intact.
    static func formatted(_ text: String, code: Bool) throws -> String {
        let source = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if PetClipboardValue.looksLikeJSON(source) { return try PetClipboardTools.formattedJSON(source) }
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let normalized = lines.map { line in
            line.lastIndex(where: { !$0.isWhitespace }).map { String(line[...$0]) } ?? ""
        }
        guard code, source.contains("{"), source.contains("}"),
              !["/*", "```", "\"\"\"", "'''", "`"].contains(where: source.contains),
              source.range(of: #"(?m)^\s*(?:(?:async\s+)?def\s+|class\s+\w+[^{}]*:|#\!)"#, options: .regularExpression) == nil else {
            return normalized.joined(separator: "\n")
        }
        var output: [String] = [], current = ""
        var quote: Character?, escaped = false, comment = false, depth = 0, parentheses = 0
        func emit() throws {
            let line = current.trimmingCharacters(in: .whitespaces)
            current = ""
            if line.isEmpty { return }
            guard (0...64).contains(depth), output.count < 16_384 else { throw SystemToolError(message: "代码层级或行数过多。") }
            output.append(String(repeating: "    ", count: depth) + line)
        }
        for character in source {
            if character.isNewline {
                if quote != nil { return text }
                try emit()
                comment = false
            } else if comment {
                current.append(character)
            } else if let marker = quote {
                current.append(character)
                if character == marker && !escaped { quote = nil }
                escaped = !escaped && character == "\\"
            } else if character == "\"" || character == "'" {
                quote = character
                current.append(character)
            } else if character == "/" && current.last == "/" {
                comment = true
                current.append(character)
            } else if character == "{" {
                if !current.isEmpty && current.last?.isWhitespace != true { current += " " }
                current.append(character)
                try emit()
                depth += 1
            } else if character == "}" {
                try emit()
                depth -= 1
                current.append(character)
            } else {
                current.append(character)
                if character == "(" { parentheses += 1 }
                if character == ")" { parentheses -= 1 }
                if character == ";" && parentheses == 0 { try emit() }
            }
        }
        guard depth == 0, quote == nil else { throw SystemToolError(message: "请检查括号和引号是否配对。") }
        try emit()
        return output.joined(separator: "\n") + (text.last?.isNewline == true ? "\n" : "")
    }

    static func read(_ file: PetFile) throws -> String {
        guard file.current, file.bytes > 0, file.bytes <= Int64(PetClipboardValue.textLimit),
              let text = try? String(contentsOf: file.url, encoding: .utf8), !PetClipboardValue.isSensitive(text), file.current else {
            throw SystemToolError(message: "请选择不含敏感信息、大小不超过 64 KB 的 UTF-8 文本文件。")
        }
        return text
    }

    static func recognize(_ image: CGImage) async throws -> String {
        var request = RecognizeDocumentsRequest()
        request.textRecognitionOptions.recognitionLanguages = [.init(identifier: "zh-Hans"), .init(identifier: "en-US")]
        request.barcodeDetectionOptions.enabled = false
        let observations = try await request.perform(on: image)
        let text = observations.map(\.document.text.transcript).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw PetClipboardError.noText }
        return text
    }

    static func qrLinks(_ image: CGImage) async throws -> [URL] {
        var request = DetectBarcodesRequest()
        request.symbologies = [.qr]
        let codes = try await request.perform(on: image)
        var seen = Set<URL>()
        let links: [URL] = codes.compactMap { code in
            guard let text = code.payloadString, case .website(let url) = PetClipboardValue.recognize(text),
                  seen.insert(url).inserted else { return nil }
            return url
        }
        guard !links.isEmpty else { throw SystemToolError(message: "没有识别到可用的网页二维码。") }
        return links
    }
}

@MainActor
enum PetSpeech {
    private static let synthesizer = AVSpeechSynthesizer()
    static func speak(_ text: String) {
        synthesizer.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: text.range(of: #"\p{Han}"#, options: .regularExpression) == nil ? "en-US" : "zh-CN")
        synthesizer.speak(utterance)
    }
    static func stop() { synthesizer.stopSpeaking(at: .immediate) }
}
