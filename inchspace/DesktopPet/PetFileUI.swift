import AppKit
import UniformTypeIdentifiers

/// Capture only the generation. A delayed decode must not replace a newer copy.
@MainActor
struct PetCopyReservation {
    private let board: NSPasteboard
    private let change: Int

    init(_ board: NSPasteboard = .general) {
        self.board = board
        change = board.changeCount
    }

    func write(_ value: NSPasteboardWriting, sink: PetAlertSink) throws {
        guard board.changeCount == change else { throw PetClipboardError.changed }
        sink.copyObject(value, to: board)
    }
}

@MainActor
enum PetFileUI {
    static func folder(_ message: String, prompt: String = "选择") async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.message = message
        panel.prompt = prompt
        NSApp.unhide(nil)
        NSApp.activate()
        return await panel.begin() == .OK ? panel.url : nil
    }

    static func destination(name: String, type: UTType) async -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = name
        panel.message = "请指定新文件名，将保留原文件和已有文件。"
        NSApp.unhide(nil)
        NSApp.activate()
        return await panel.begin() == .OK ? panel.url : nil
    }

    static func choose(_ title: String, values: [String]) -> Int? {
        let panel = NSAlert()
        panel.messageText = title
        let options = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26), pullsDown: false)
        options.addItems(withTitles: values)
        panel.accessoryView = options
        panel.addButton(withTitle: "继续")
        panel.addButton(withTitle: "取消")
        NSApp.activate()
        return panel.runModal() == .alertFirstButtonReturn ? options.indexOfSelectedItem : nil
    }

    static func name() -> String? {
        let alert = NSAlert()
        alert.messageText = "批量改名"
        alert.informativeText = "输入名称前缀，文件将按顺序编号，保留各自的扩展名。"
        let field = NSTextField(string: "文件")
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "预览改名")
        alert.addButton(withTitle: "取消")
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    @discardableResult
    static func preview(_ title: String, message: String, listing: String? = nil, confirm: String? = nil) -> Bool {
        let panel = NSAlert()
        panel.messageText = title
        panel.informativeText = message
        if let listing {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 470, height: 230))
            scroll.hasVerticalScroller = true
            scroll.borderType = .bezelBorder
            let content = NSTextView(frame: scroll.contentView.bounds)
            content.textContainer?.widthTracksTextView = true
            content.autoresizingMask = [.width]
            content.isVerticallyResizable = true
            content.isEditable = false
            content.isSelectable = true
            content.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            content.textContainerInset = NSSize(width: 6, height: 6)
            content.string = listing
            scroll.documentView = content
            panel.accessoryView = scroll
        }
        panel.addButton(withTitle: confirm ?? "知道了")
        if confirm != nil { panel.addButton(withTitle: "取消") }
        NSApp.unhide(nil)
        NSApp.activate()
        return panel.runModal() == .alertFirstButtonReturn
    }

    static func reveal(_ urls: [URL]) {
        if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }
}

nonisolated extension PetFile {
    var stem: String { url.deletingPathExtension().lastPathComponent }
    var size: String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    /// Match names, not file contents. Read bytes only when the user asks for a comparison.
    func original(in files: [String: Self]) -> Self? {
        // Safari appends a space and a number, while many other browsers use parentheses.
        let suffix = #"(?i)(?:\s*\([0-9]+\)|\s+(?:copy|副本)(?:\s*[0-9]+)?|\s+(?:[2-9]|[1-9][0-9]{1,2}))$"#
        guard !files.isEmpty, let range = stem.range(of: suffix, options: .regularExpression) else { return nil }
        let name = String(stem[..<range.lowerBound]) + (url.pathExtension.isEmpty ? "" : "." + url.pathExtension)
        guard let original = files[name], original.id != id else { return nil }
        return original
    }

    func difference(from original: Self) throws -> String {
        guard current, original.current else { throw PetFileError.changed }
        let first = try FileHandle(forReadingFrom: original.url)
        defer { try? first.close() }
        let next = try FileHandle(forReadingFrom: url)
        defer { try? next.close() }
        var offset: Int64 = 0
        while offset < min(bytes, original.bytes) {
            try Task.checkCancellation()
            let count = Int(min(1_048_576, min(bytes, original.bytes) - offset))
            guard let a = try first.read(upToCount: count), let b = try next.read(upToCount: count),
                  a.count == count, b.count == count, current, original.current else { throw PetFileError.changed }
            if a != b, let position = a.indices.first(where: { a[$0] != b[$0] }) {
                return "内容不同。第一个差异位于第 \(offset + Int64(position) + 1) 个字节。"
            }
            offset += Int64(count)
        }
        return bytes == original.bytes ? "两个文件的内容逐字节相同。" : "起始部分相同，文件长度相差 \(abs(bytes - original.bytes)) 字节。"
    }

    @MainActor
    func duplicateAlert(original: Self, sink: PetAlertSink, thumbnail: CGImage?) -> PetAlert {
        let base = alert(kind: .duplicates, sink: sink, thumbnail: thumbnail)
        var actions: [PetAlertAction] = [
            PetAlertAction("比较差异") {
                let message = try await Task.detached { try difference(from: original) }.value
                PetFileUI.preview("文件比较", message: message, listing: [original, self].map { file in
                    "\(file.url.lastPathComponent)\n\(file.bytes) 字节 · 修改于 \(Date(timeIntervalSince1970: Double(file.modified)).formatted())"
                }.joined(separator: "\n\n"))
            },
            PetAlertAction("定位原文件") { PetFileUI.reveal([original.url]) }
        ]
        actions += base.actions.filter { !$0.destructive }
        actions.append(PetAlertAction("移除新文件…", destructive: true) {
            guard PetFileUI.preview("将新文件移到废纸篓？", message: "名称相近的文件可能内容不同，将保留原文件。",
                                    listing: "移除  \(url.path)\n保留  \(original.url.path)", confirm: "移到废纸篓") else { return }
            try await Task.detached {
                guard original.current else { throw PetFileError.changed }
                try trash()
            }.value
        })
        return PetAlert(kind: .duplicates, title: "可能重复下载 · \(size)", detail: url.lastPathComponent,
                        thumbnail: base.thumbnail, mood: .parcel, actions: actions, isValid: { current && original.current })
    }

    @MainActor
    func largeAlert(sink: PetAlertSink, thumbnail: CGImage?) -> PetAlert {
        let base = alert(kind: .largeDownloads, sink: sink, thumbnail: thumbnail)
        let move = PetAlertAction("移动到…") {
            guard let directory = await PetFileUI.folder("选择存放「\(url.lastPathComponent)」的文件夹", prompt: "移到这里") else { return }
            try await Task.detached { try archive(in: directory) }.value
        }
        let info = PetAlertAction("查看大小") {
            PetFileUI.preview("文件大小 · \(size)", message: "\(bytes) 字节", listing: url.path)
        }
        return PetAlert(kind: .largeDownloads, title: "大文件下载完成 · \(size)", detail: url.lastPathComponent,
                        thumbnail: base.thumbnail, mood: .parcel,
                        actions: [move, info] + base.actions.filter { $0.title != "归档到…" }, isValid: { current })
    }
}
