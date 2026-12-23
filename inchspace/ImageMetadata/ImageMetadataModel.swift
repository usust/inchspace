import Foundation
import Observation
import UniformTypeIdentifiers

@MainActor @Observable final class ImageMetadataModel {
    typealias Scanner = LocalFileSession<ImageMetadataReport>.Scanner
    private let session: LocalFileSession<ImageMetadataReport>

    init(scanner: @escaping Scanner = { try await ImageMetadataScanner.inspect($0) }) {
        session = LocalFileSession(types: [.png, .jpeg, .heic], scanner: scanner) { error in
            (error as? ImageMetadataScanError)?.errorDescription ?? "无法检查这张图片，请重新选择。"
        }
    }

    var report: ImageMetadataReport? { session.output }
    var isBusy: Bool { session.isBusy }
    var isChoosing: Bool { session.isChoosing }
    var errorMessage: String? { session.errorMessage }

    func chooseImage() {
        session.choose(title: "选择一张要检查的图片", prompt: "检查") { [weak self] in self?.load($0) }
    }

    func load(_ url: URL) { session.load(url) }
    func clear() { session.clear() }
    func leave() { clear() }
}
