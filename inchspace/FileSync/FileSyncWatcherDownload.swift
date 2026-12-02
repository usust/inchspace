import AppKit
import Foundation

enum FileSyncWatcherDownload {
    static let filename = "inchspace-sync-watch-linux-amd64.tar.gz"

    static var resourceURL: URL? {
        Bundle.main.url(forResource: "inchspace-sync-watch-linux-amd64", withExtension: "tar.gz")
            ?? Bundle.main.url(forResource: "inchspace-sync-watch-linux-amd64", withExtension: "tar.gz", subdirectory: "Downloads")
            ?? Bundle.main.url(forResource: "inchspace-sync-watch-linux-amd64", withExtension: "tar.gz", subdirectory: "FileSync/Downloads")
    }

    static func export(onError: (String) -> Void) {
        guard let resource = resourceURL else { onError("此版本未包含 Linux AMD64 监听程序，请重新构建安装包。"); return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = filename
        panel.title = "保存 Linux AMD64 监听程序"
        panel.message = "包含静态可执行程序、安装说明及 SHA256 校验文件。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try Data(contentsOf: resource).write(to: url, options: .atomic) }
        catch { onError("无法保存监听程序：\(error.localizedDescription)") }
    }
}
