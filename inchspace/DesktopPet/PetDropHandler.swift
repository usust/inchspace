import AppKit

@MainActor
enum PetDropHandler {
    static func clipboard(sink: PetAlertSink) {
        guard sink.isEnabled(.manual), !sink.quiet else { return }
        Task { [weak sink] in
            guard let sink, sink.isEnabled(.manual) else { return }
            let session = PetClipboardSession(sink: sink)
            await session.check(manual: true)
        }
    }

    @discardableResult
    static func accept(_ board: NSPasteboard, sink: PetAlertSink) -> Bool {
        guard sink.acceptsDrops, let items = board.pasteboardItems,
              !items.isEmpty, items.count <= PetFileBatch.maxItems,
              items.allSatisfy({ PetClipboardReader.allowedItem($0, excluding: sink.excludedApps) }) else { return false }
        let urls: [URL] = items.compactMap { item in
            guard let path = item.string(forType: .fileURL), let url = URL(string: path), url.isFileURL,
                  [nil, "", "localhost"].contains(url.host), url.path.hasPrefix("/"), !url.path.hasPrefix("//"),
                  !url.path.contains("\0"), !PetClipboardValue.isSensitive(url.path) else { return nil }
            return url
        }
        if urls.count == items.count {
            Task { [weak sink] in
                do {
                    let contents = try await Task.detached { try PetDroppedFiles(urls) }.value
                    guard let sink, sink.acceptsDrops else { return }
                    sink.post(contents.alert(sink: sink))
                } catch { sink?.post(PetAlert(kind: .drop, title: "无法处理拖入的文件", detail: error.localizedDescription)) }
            }
            return true
        }
        guard items.count == 1, let item = items.first, !item.types.contains(.fileURL),
              let input = PetClipboardReader.input(item, excluding: sink.excludedApps) else { return false }
        switch input {
        case .text(let text):
            guard !PetClipboardValue.isSensitive(text) else { return false }
            let alert = textAlert(text, sink: sink)
            sink.post(alert)
        case .image:
            guard let type = PetClipboardReader.imageTypes.first(where: item.types.contains),
                  let data = item.data(forType: type), data.count <= 64 * 1024 * 1024 else { return false }
            sink.post(PetDroppedFiles.imageAlert(.data(data), sink: sink))
        }
        return true
    }

    static func textAlert(_ text: String, sink: PetAlertSink) -> PetAlert {
        var actions = PetDropButtons(sink)
        if case .website(let url) = PetClipboardValue.recognize(text) {
            actions.add(.bookmark, "收藏到启动台") { [weak sink] in try sink?.addWebsite(url) }
            actions.add(.qrCode, "复制二维码") { [weak sink] in
                let reservation = PetCopyReservation()
                let code = try await Task.detached { try PetClipboardTools.qrCode(for: url) }.value
                guard let sink, sink.isEnabled(.drop) else { return }
                try reservation.write(NSImage(cgImage: code, size: .zero), sink: sink)
            }
            return actions.alert(title: "拖入了网址", detail: url.host ?? "网页链接", symbol: "link")
        }
        actions.add(.translate, "翻译") { ScreenTranslationController.shared.translate(text: text) }
        actions.add(.read, "朗读") { PetSpeech.speak(text) }
        actions.add(.draft, "AI 草稿…") { [weak sink] in sink?.draftAI(text) }
        return actions.alert(title: "拖入了文字", detail: "共 \(text.count) 个字符。AI 草稿需要确认后发送。", symbol: "text.quote")
    }
}

@MainActor
struct PetDropButtons {
    private let sink: PetAlertSink
    private(set) var actions: [PetAlertAction] = []
    init(_ sink: PetAlertSink) { self.sink = sink }
    mutating func add(_ item: PetDropAction, _ title: String? = nil, run: @escaping @MainActor () async throws -> Void) {
        guard sink.allows(item) else { return }
        actions.append(PetAlertAction(title ?? item.rawValue) { [weak sink] in
            guard let sink, sink.isEnabled(.drop), sink.allows(item) else { return }
            try await run()
        })
    }

    func alert(title: String, detail: String, symbol: String, valid: @escaping @MainActor () -> Bool = { true }) -> PetAlert {
        PetAlert(kind: .drop, title: title, detail: actions.isEmpty ? "所选内容没有可用操作，可在拖放设置中开启。" : detail,
                 symbol: symbol, actions: actions, isValid: valid)
    }
}
