import AppKit
import Combine
import CoreGraphics
import Foundation
import Translation
import Vision

struct ScreenTextBlock: Identifiable {
    let id = UUID()
    let source: String
    // Normalized to the image, with the origin at its top left.
    let bounds: CGRect?
    var chinese: String?

    init?(_ text: String, bounds: CGRect? = nil) {
        let source = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard source.range(of: "[A-Za-z]", options: .regularExpression) != nil else { return nil }
        self.source = source
        self.bounds = bounds
    }
}

enum ScreenTextRecognition {
    static func blocks(in image: CGImage) async throws -> [ScreenTextBlock] {
        var request = RecognizeDocumentsRequest()
        request.textRecognitionOptions.recognitionLanguages = [.init(identifier: "en-US"), .init(identifier: "zh-Hans")]
        request.barcodeDetectionOptions.enabled = false
        let observations = try await request.perform(on: image)
        return observations.flatMap { observation in
            var blocks: [ScreenTextBlock] = []
            var text = ""
            var bounds = CGRect.null
            let lines = observation.document.text.lines
            for (index, line) in lines.enumerated() {
                if !text.isEmpty { text += " " }
                text += line.transcript
                bounds = bounds.union(line.boundingBox.verticallyFlipped().cgRect)
                if line.shouldWrapToNextLine != true || index == lines.count - 1 {
                    if let block = ScreenTextBlock(text, bounds: bounds) { blocks.append(block) }
                    text = ""
                    bounds = .null
                }
            }
            return blocks
        }
    }
}

@MainActor
final class ScreenTranslationJob: ObservableObject, Identifiable {
    enum Phase: Equatable {
        case recognizing, translating, ready, failed(String)
    }

    let id = UUID()
    let image: CGImage?
    private(set) var permissionSettings: URL?
    @Published private(set) var blocks: [ScreenTextBlock]
    @Published private(set) var phase: Phase

    convenience init(text: String) {
        self.init(blocks: ScreenTextBlock(text).map { [$0] } ?? [])
    }

    init(blocks: [ScreenTextBlock]) {
        image = nil
        self.blocks = blocks
        phase = blocks.isEmpty ? .failed("没有找到英文，请重新选择或粘贴要翻译的英文。") : .translating
    }

    init(image: CGImage) {
        self.image = image
        blocks = []
        phase = .recognizing
    }

    init(error: String, permissionSettings: URL? = nil) {
        image = nil
        blocks = []
        phase = .failed(error)
        self.permissionSettings = permissionSettings
    }

    var configuration: TranslationSession.Configuration? {
        guard phase == .translating else { return nil }
        return .init(source: .init(identifier: "en"), target: .init(identifier: "zh-Hans"))
    }

    enum CopyFormat: String {
        case original = "原文", translated = "译文", bilingual = "双语对照"
    }

    var translatedText: String { copyText(.translated) ?? "" }

    func copyText(_ format: CopyFormat) -> String? {
        guard !blocks.isEmpty, phase != .recognizing, format == .original || phase == .ready else { return nil }
        var paragraphs: [String] = []
        for block in blocks {
            // ScreenTextBlock validates and trims the original at recognition time.
            if format == .original { paragraphs.append(block.source); continue }
            guard let text = block.chinese, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            paragraphs.append(format == .translated ? text : block.source + "\n" + text)
        }
        return paragraphs.joined(separator: "\n\n")
    }

    func copy(_ format: CopyFormat, to pasteboard: NSPasteboard) -> Bool {
        // Build the whole item before taking ownership of the clipboard. A missing
        // paragraph must leave the user's previous content untouched.
        let item = NSPasteboardItem()
        guard let text = copyText(format), item.setString(text, forType: .string) else { return false }
        let change = pasteboard.clearContents()
        return pasteboard.writeObjects([item]) && pasteboard.changeCount == change
    }

    func recognize() async {
        guard let image, phase == .recognizing else { return }
        do {
            let result = try await ScreenTextRecognition.blocks(in: image)
            try Task.checkCancellation()
            blocks = result
            phase = result.isEmpty ? .failed("图片中没有识别到英文。请框选更清晰的英文区域。") : .translating
        } catch {
            if !Task.isCancelled { phase = .failed("文字识别失败。\(error.localizedDescription)") }
        }
    }

    func translate(using session: TranslationSession) async {
        guard phase == .translating else { return }
        do {
            try await session.prepareTranslation()
            let requests = blocks.map { TranslationSession.Request(sourceText: $0.source, clientIdentifier: $0.id.uuidString) }
            let responses = try await session.translations(from: requests)
            try Task.checkCancellation()
            finish(responses)
        } catch {
            if !Task.isCancelled { phase = .failed("翻译未完成，请确认已下载英语和简体中文语言包。\n\(error.localizedDescription)") }
        }
    }

    func finish(_ responses: [TranslationSession.Response]) {
        guard phase == .translating, !blocks.isEmpty else { return }
        var translations: [String: String] = [:]
        for response in responses {
            if let id = response.clientIdentifier { translations[id] = response.targetText }
        }
        var result = blocks
        for index in result.indices {
            guard let text = translations[result[index].id.uuidString], !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                phase = .failed("部分文字没有返回译文，请重试。")
                return
            }
            result[index].chinese = text
        }
        blocks = result
        phase = .ready
    }

    func retry() {
        if !blocks.isEmpty { phase = .translating }
    }
}
