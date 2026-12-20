import AppKit
import UniformTypeIdentifiers
import Vision

extension PetClipboardSession {
    func alert(for value: PetClipboardValue, change: Int, kind: PetAlertKind = .clipboard, qr: Bool = false) -> PetAlert {
        // Bind every button to the item that raised it, including menu items left open across a new copy.
        func action(_ title: String, _ run: @escaping @MainActor (PetClipboardSession) async throws -> Void) -> PetAlertAction {
            PetAlertAction(title) { [self] in
                guard isCurrent(change), sink.isEnabled(kind) else { return }
                try await run(self)
            }
        }
        func notice(_ title: String, _ detail: String, _ symbol: String, _ actions: [PetAlertAction], thumbnail: NSImage? = nil) -> PetAlert {
            PetAlert(kind: kind, title: title, detail: detail, symbol: symbol, thumbnail: thumbnail, actions: actions,
                     isValid: { [weak self] in
                         guard let self, isCurrent(change) else { return false }
                         return !qr || kind == .manual || sink.isEnabled(.qr)
                     })
        }
        func copy(_ name: String, _ text: String) -> PetAlertAction {
            action(name) { $0.copy(text, change: change, kind: kind) }
        }
        switch value {
        case .english(let text):
            return notice("复制了英文", "可以翻译成中文或听英文朗读。", "character.bubble", [
                action("翻译") { _ in ScreenTranslationController.shared.translate(text: text) },
                action("朗读") { _ in PetSpeech.speak(text) }
            ])
        case .website(let url):
            return notice("复制了网址", url.host ?? "网页链接", "link", [
                action("打开网页") { _ in guard NSWorkspace.shared.open(url) else { throw PetClipboardError.open } },
                action("收藏到启动台") { try $0.sink.addWebsite(url) },
                action("复制二维码") { monitor in
                    let code = try await Task.detached { try PetClipboardTools.qrCode(for: url) }.value
                    if monitor.isCurrent(change), monitor.sink.isEnabled(kind) {
                        monitor.sink.copyObject(NSImage(cgImage: code, size: .zero), to: monitor.board)
                    }
                }
            ])
        case .address(let ip):
            return notice("复制了 IP 地址", ip, "network", [
                action("Ping") { monitor in
                    let replied = try await PetClipboardTools.ping(ip)
                    if monitor.isCurrent(change) {
                        monitor.sink.post(PetAlert(kind: kind, title: replied ? "收到了 Ping 响应" : "未收到 Ping 响应", detail: ip))
                    }
                },
                action("SSH 连接") { $0.sink.connectSSH(ip) }
            ])
        case .path(let path):
            return notice("复制了本地路径", "可以在访达中定位，或在所在目录打开终端。", "folder", [
                action("在访达中显示") { _ in
                    let url = try await PetClipboardTools.file(at: path)
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                },
                action("打开终端") { monitor in
                    let url = try await PetClipboardTools.file(at: path)
                    let directory = url.hasDirectoryPath ? url : url.deletingLastPathComponent()
                    monitor.sink.openTerminal(in: directory)
                }
            ])
        case .json(let text):
            return notice("复制了 JSON 片段", "在本机校验或格式化。", "curlybraces", [
                action("格式化并复制") { monitor in
                    let output = try await Task.detached { try PetClipboardTools.formattedJSON(text) }.value
                    monitor.copy(output, change: change, kind: kind)
                },
                action("校验") { monitor in
                    _ = try await Task.detached { try PetClipboardTools.formattedJSON(text) }.value
                    if monitor.isCurrent(change) { monitor.sink.post(PetAlert(kind: kind, title: "JSON 格式正确")) }
                }
            ])
        case .timestamp(let date):
            let (local, utc) = PetClipboardTools.timeStrings(date)
            return notice("复制了时间戳", "本地时间 \(local)", "clock", [copy("复制本地时间", local), copy("复制 UTC", utc)])
        case .base64(let decoded):
            return notice("复制了 Base64 文本", "可将解码结果复制到剪贴板。", "textformat.abc", [copy("解码并复制", decoded)])
        case .color(let color):
            let swatch = NSImage(size: NSSize(width: 40, height: 40), flipped: false) { rect in
                NSColor(srgbRed: CGFloat(color.red) / 255, green: CGFloat(color.green) / 255,
                        blue: CGFloat(color.blue) / 255, alpha: CGFloat(color.alpha) / 255).setFill()
                let sample = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
                sample.fill()
                NSColor.separatorColor.setStroke()
                sample.stroke()
                return true
            }
            return notice("复制了颜色值", "\(color.hex) · \(color.rgb)", "paintpalette", [
                copy("复制 HEX", color.hex), copy("复制 RGB", color.rgb)
            ], thumbnail: swatch)
        case .tracking(let number):
            return notice("可能是快递单号", "点击查询后，浏览器会将单号发送给快递100。", "shippingbox", [
                action("查快递") { _ in
                    guard let url = PetClipboardTools.trackingURL(number), NSWorkspace.shared.open(url) else { throw PetClipboardError.open }
                }
            ])
        case .image:
            let readQR = action("识别二维码") { monitor in
                let image = try await monitor.image(change: change)
                let links = try await PetTextTools.qrLinks(image)
                guard monitor.isCurrent(change), monitor.sink.isEnabled(kind),
                      kind == .manual || monitor.sink.isEnabled(.qr) else { return }
                let link = links[0]
                let resultKind: PetAlertKind = kind == .manual ? .manual : .qr
                var buttons = [PetAlertAction("复制链接") {
                    monitor.copy(link.absoluteString, change: change, kind: resultKind)
                }]
                if links.count > 1 {
                    buttons.append(PetAlertAction("复制全部链接") {
                        monitor.copy(links.map(\.absoluteString).joined(separator: "\n"), change: change, kind: resultKind)
                    })
                }
                monitor.sink.post(PetAlert(kind: resultKind,
                    title: "识别到 \(links.count) 个网页二维码", detail: link.host ?? "网页链接", actions: buttons,
                    isValid: { [weak monitor] in monitor?.isCurrent(change) == true }))
            }
            if kind == .qr { return notice("复制了图片", "点击后在本机识别网页二维码。", "qrcode", [readQR]) }
            var buttons = [
                action("提取并复制文字") { monitor in
                    let image = try await monitor.image(change: change)
                    let text = try await PetTextTools.recognize(image)
                    monitor.copy(text, change: change, kind: kind)
                },
                action("翻译图片") { monitor in
                    let image = try await monitor.image(change: change)
                    ScreenTranslationController.shared.translate(image: image)
                },
                action("保存图片…") { monitor in
                    let image = try await monitor.image(change: change)
                    guard let url = await PetFileUI.destination(name: "剪贴板图片.png", type: .png) else { return }
                    try await Task.detached { try PetClipboardTools.save(image, to: url) }.value
                }
            ]
            if qr { buttons.insert(readQR, at: 1) }
            return notice("复制了图片", qr ? "可识别网页二维码、提取文字、翻译或另存。" : "可以提取文字、翻译英文或另存为 PNG。", "photo", buttons)
        }
    }

    func textNotice(_ text: String, change: Int, kind: PetAlertKind, code: Bool, lines: Bool) -> PetAlert {
        var actions: [PetAlertAction] = []
        if code {
            actions.append(PetAlertAction("格式化并复制") { [self] in
                let output = try await Task.detached { try PetTextTools.formatted(text, code: true) }.value
                copy(output, change: change, kind: kind)
            })
            actions.append(PetAlertAction("解释代码…") { [self] in sink.draftAI("请解释以下代码的用途和运行逻辑。\n\n" + text) })
            actions.append(PetAlertAction("AI 草稿…") { [self] in sink.draftAI(text) })
        }
        if lines {
            for operation in PetTextTools.LineOperation.allCases {
                actions.append(PetAlertAction(operation.rawValue + "并复制") { [self] in
                    let output = await Task.detached { PetTextTools.apply(operation, to: text) }.value
                    guard !output.isEmpty else { throw SystemToolError(message: "处理结果为空，已保留原内容。") }
                    if kind == .manual || sink.isEnabled(.multiline) { copy(output, change: change, kind: kind) }
                })
            }
        }
        if kind == .manual && !code {
            actions.append(PetAlertAction("翻译") { ScreenTranslationController.shared.translate(text: text) })
            actions.append(PetAlertAction("朗读") { PetSpeech.speak(text) })
            actions.append(PetAlertAction("AI 草稿…") { [self] in sink.draftAI(text) })
        }
        return PetAlert(kind: kind, title: code ? "复制了代码" : (lines ? "复制了多行文字" : "剪贴板文字"),
                        detail: code ? "可在本机格式化，或在 AI 对话中核对草稿。" : "可选择处理方式。",
                        actions: actions, isValid: { [self] in
                            isCurrent(change) && (!lines || kind == .manual || sink.isEnabled(.multiline))
                        })
    }

    private func image(change: Int) async throws -> CGImage {
        guard let type = board.availableType(from: PetClipboardReader.imageTypes),
              let data = board.data(forType: type), isCurrent(change) else { throw PetClipboardError.image }
        let image = try await Task.detached { try PetClipboardTools.image(from: data) }.value
        guard isCurrent(change) else { throw PetClipboardError.changed }
        return image
    }
}
