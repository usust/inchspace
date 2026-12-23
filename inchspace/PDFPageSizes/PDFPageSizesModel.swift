import Foundation
import Observation
import UniformTypeIdentifiers

@MainActor @Observable final class PDFPageSizesModel {
    typealias Scanner = LocalFileSession<PDFPageSizeReport>.Scanner
    private let session: LocalFileSession<PDFPageSizeReport>

    init(scanner: @escaping Scanner = { try await PDFPageSizeScanner.inspect($0) }) {
        session = LocalFileSession(types: [.pdf], scanner: scanner) { error in
            (error as? PDFPageSizeScanError)?.errorDescription ?? "无法检查这份 PDF，请重新选择。"
        }
    }

    var report: PDFPageSizeReport? { session.output }
    var isBusy: Bool { session.isBusy }
    var isChoosing: Bool { session.isChoosing }
    var errorMessage: String? { session.errorMessage }

    func choosePDF() {
        session.choose(title: "选择要检查页面尺寸的 PDF", prompt: "检查") { [weak self] in self?.load($0) }
    }

    func load(_ url: URL) { session.load(url) }
    func clear() { session.clear() }
    func leave() { clear() }
}
