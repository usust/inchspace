import Foundation
import Observation
import UniformTypeIdentifiers

@MainActor @Observable final class FileEncodingModel {
    typealias Scanner = LocalFileSession<FileEncodingReport>.Scanner
    private let session: LocalFileSession<FileEncodingReport>

    init(scanner: @escaping Scanner = { try await FileEncodingScanner.inspect($0) }) {
        session = LocalFileSession(types: [.data], scanner: scanner) { error in
            // Only describe known failure categories. Cocoa errors can include
            // the selected file's name, path or details from its contents.
            switch error as? LocalFileSnapshot.Failure {
            case .localFile: "请选择已下载到本机的普通文件，不能使用符号链接。"
            case .read: "无法读取文件，请检查访问权限后重试。"
            case .changed: "文件在读取期间发生变化，请重新选择。"
            case .oversized: "文件超过 4 MiB，请选择较小的文件。"
            case nil: "无法检查文件编码，请重新选择。"
            }
        }
    }

    var report: FileEncodingReport? { session.output }
    var isBusy: Bool { session.isBusy }
    var isChoosing: Bool { session.isChoosing }
    var errorMessage: String? { session.errorMessage }

    func chooseFile() {
        session.choose(title: "选择要检查编码的文件", prompt: "检查") { [weak self] in self?.load($0) }
    }

    func load(_ url: URL) { session.load(url) }
    func clear() { session.clear() }
    func leave() { clear() }
}
